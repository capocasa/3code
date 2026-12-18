## The goal-mode capture primitive: the arm walk under the resolved
## selection policy (`ignore.nim`), the store budgets and the
## before-bytes materialization into the goal baseline mirror.
##
## The shared pieces — the policy walk (`walkTree`), the stat signature
## (`localSig`), before-bytes copying (`copyBeforeBytes`) and the strict
## complete-copy mode workspaces are built from (`captureComplete`) —
## live in `workspace.nim`, which also owns the workspace naming,
## manifest and publish rules; they are re-exported here so importers of
## `capture` (and of `snap`, which exports this module) keep every name.
## The goal arm (`armManifestEx`) walks the tree and copies the walked
## set into the goal baseline mirror, under the store budgets that
## degrade to the marker floor past the caps. The workspace arm
## (`captureComplete`) copies every selected file's bytes into a
## destination's own merge base with no budget-based omission at all: a
## file the walk selected is either in the store byte for byte or the
## capture fails with `coIncomplete` and the partial store is removed.
##
## Detection stays the cheap stat walk (the manifest, `(mtime, size,
## inode)` per path); capture is the plain portable byte copy — never a
## hardlink, so editing the copy, the source or the parent touches only
## that one file. What this buys: every session mutation — tool writes,
## opaque shell (`python rewrite.py`, builds, `tar xf`), deletions,
## renames — has real before-bytes at fold/merge time, read back from the
## store instead of captured only when a harness tool happened to be
## watching.
##
## Exclusions run through the snapshot selection policy: base globals,
## nested `.ignore`/`.gitignore` rules, an alternate ignore file and the
## `.3code/snap` overrides. `.3code/` is excluded at every depth by the
## evaluator, and links are never followed. Nested git worktrees (a `.git`
## gitfile pointing at another checkout's gitdir) are pruned by the same
## walk: another tree's bytes never enter the manifest or the store.
## Everything here is armed only while a harness mode or a workspace runs:
## no mode, no walk, no copy, no diff.

import std/[algorithm, os, sequtils, tables, times]
import types, ignore, dirsettings, workspace

from workspace import ManifestMaxEntries, SnapshotRefuseFiles, localSig,
  walkTree, copyBeforeBytes, CaptureOutcome, CompleteCapture, captureComplete
export ManifestMaxEntries, SnapshotRefuseFiles, localSig, walkTree,
  copyBeforeBytes, CaptureOutcome, CompleteCapture, captureComplete

const
  FoldFileCap* = 1024 * 1024
    ## Per-path content ceiling for the fold: bigger mutations record a
    ## name-only entry instead of holding bytes that would never render.
  FoldBudgetCap* = 4 * 1024 * 1024
    ## Total content the fold reads per bash run, so one command that
    ## rewrites the world cannot balloon memory.
  SnapshotFileCap* = FoldFileCap
    ## Per-path store ceiling, aligned with the fold cap: a file over
    ## the render caps was going to degrade to a name-only line anyway —
    ## don't store what won't render.
  SnapshotBudgetCap* = 64 * 1024 * 1024
    ## Total bytes the store copies per arm. Past it, remaining paths
    ## keep detection (the manifest signature) but not before-bytes:
    ## the marker floor.
  SnapshotWarnBytes* = 64 * 1024 * 1024
    ## Total walked bytes above which the arm says so up front: the
    ## ephemeral status line reads "this might take a while" past it.
  SnapshotRefuseBytes* = 512 * 1024 * 1024
    ## Total walked bytes above which goal mode refuses to arm at all:
    ## a tree this size cannot be copied inside a turn, and the diffing
    ## it would buy is past the capped feeds' reach. Detection degrades
    ## to the executor-observed change log.

type SnapshotOutcome* = enum
  ## How an arm ended: done, refused by a limit (which one), or cancelled
  ## by the user mid-copy.
  soArmed, soTooManyFiles, soTooManyBytes, soCancelled

proc snapshotDir*(root: string): string =
  ## The goal-mode arm mirror: `<store>/goal/baseline/`. It follows the
  ## directory settings store (`<root>/.3code`, or the per-directory
  ## store under the config root when `dirconfig = "user"`), so it never
  ## collides with the goal prompt (`<store>/goal/prompt`) and never
  ## shares a path with a snap workspace's own merge base. The store is
  ## excluded from every walk by the cascade's defaults.
  dirsettings.goalBaselineDirFor(root)

proc legacySnapshotDir*(root: string): string =
  ## The pre-goal-store arm mirror `<root>/.3code/snapshot/`. Read-only
  ## fallback and migration source; a snap workspace's merge base may
  ## live at this path, so goal machinery never deletes or relocates it
  ## inside a snap workspace.
  dirsettings.legacyGoalSnapshotDirFor(root)

proc removeGoalBaseline*(root: string): bool =
  ## Delete exactly the goal baseline (`<store>/goal/baseline/`). The
  ## goal prompt, the goal store directory itself and every other
  ## directory — a snap's merge base included — are not ours to delete.
  let dst = snapshotDir(root)
  if dst.lastPathPart != dirsettings.GoalBaselineDirName or
     dst.parentDir.lastPathPart != dirsettings.GoalStoreDirName:
    return false
  if not dirExists(dst): return true
  try:
    removeDir(dst)
    result = true
  except CatchableError:
    result = false

proc armManifestEx*(cache: ReadCache; root: string;
                    outcome: var SnapshotOutcome; warn: var bool;
                    cancelled: proc (): bool {.gcsafe.} = nil): bool =
  ## Arm the store: one stat walk (the manifest, the detection layer)
  ## plus materialization of the walked set under the goal store's
  ## baseline mirror (the before-bytes layer). Re-arm while still armed copies only the
  ## delta: entries whose signature is unchanged since the last
  ## observation and that were never mutated this session keep their
  ## copies. Returns `false` when the root cannot be walked, the tree is
  ## over the refuse caps (outcome says which; a refused arming latches
  ## `snapshotRefused` so later turn starts skip the re-walk), or the
  ## `cancelled` probe fired mid-arm (the partial store is deleted;
  ## soCancelled). `warn` comes back true when the walked set is over
  ## SnapshotWarnBytes — the arm will work but take a while.
  outcome = soArmed
  warn = false
  if cache == nil: return false
  if cache.snapshotRefused:
    # Latched refusal for this mode run: the tree does not get more
    # workable by re-walking it every turn start.
    outcome = soTooManyBytes
    return false
  let base = absolutePath(root)
  if not dirExists(base): return false
  # Arm-upgrade: a legacy `<store>/goal` prompt file moves into the goal
  # store before the baseline needs `<store>/goal/` to be a directory.
  discard dirsettings.migrateGoalPrompt(base)
  let snap = snapshotDir(base)
  var prev: Table[string, ManifestSig]
  let fresh = not (cache.manifestArmed and cache.manifestRoot == base)
  if fresh:
    # A fresh arming (first arm, or a different root) builds the store
    # from scratch: bytes left over by a dead session are not a baseline.
    # Only the goal baseline goes; the prompt and any snap merge base
    # are not ours to delete.
    discard removeGoalBaseline(base)
  else:
    # A re-arm keeps the delta; a legacy mirror still in the old
    # location (an upgrade mid-session) moves into the goal store first.
    discard dirsettings.migrateGoalBaseline(base)
    prev = cache.manifest
  # The resolved policy is persisted with the manifest: every later walk
  # (fold, and diff/apply off the same manifest) replays exactly this
  # selection, whatever happens to `.3code/snap` or an alternate ignore
  # file in the meantime.
  var policy = loadPolicy(base)
  let walked = walkTree(base, policy, cancelled)
  # The walk pinned every directory's own `.ignore`/`.gitignore` rules
  # into the policy; persist the resolved form with the manifest.
  cache.manifestPolicy = policyText(policy)
  if cancelled != nil and cancelled():
    outcome = soCancelled
    return false
  cache.manifest = walked
  var totalBytes = 0'i64
  for sig in cache.manifest.values: totalBytes += sig.size
  warn = totalBytes > SnapshotWarnBytes
  if walked.len >= SnapshotRefuseFiles:
    outcome = soTooManyFiles
    cache.snapshotRefused = true
    cache.manifest = initTable[string, ManifestSig]()
    return false
  if totalBytes > SnapshotRefuseBytes:
    outcome = soTooManyBytes
    cache.snapshotRefused = true
    cache.manifest = initTable[string, ManifestSig]()
    return false
  cache.manifestRoot = base
  cache.manifestTime = getTime()
  var budget = SnapshotBudgetCap
  for p in toSeq(cache.manifest.keys).sorted:
    if cancelled != nil and cancelled():
      # The user said stop: leave nothing half-copied behind. Clear the armed
      # flag as well so the next arm starts fresh (even on a re-arm).
      discard removeGoalBaseline(base)
      cache.manifest.clear()
      cache.manifestArmed = false
      outcome = soCancelled
      return false
    let sig = cache.manifest[p]
    if sig.size > SnapshotFileCap: continue
    let dst = snap / p.substr(base.len + 1)
    if p in prev and prev[p] == sig and p notin cache.changes:
      try:
        if fileExists(dst) and getFileSize(dst) == sig.size: continue
      except CatchableError: discard
    if sig.size > budget: continue  # marker floor: detection without bytes
    if copyBeforeBytes(p, dst):
      budget -= sig.size
  for p in prev.keys:
    if p notin cache.manifest:
      try: removeFile(snap / p.substr(base.len + 1))
      except CatchableError: discard
  cache.manifestArmed = true
  if fresh:
    # The new baseline is complete: the legacy mirror copy is no longer
    # the only record, so the old location retires. Never inside a snap
    # workspace, where that path may be the snap's own merge base.
    discard dirsettings.retireLegacyGoalMirror(base)
  true
