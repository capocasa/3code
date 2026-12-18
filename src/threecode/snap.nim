## The goal-mode snapshot store, the turn-boundary arming gate and the
## post-bash fold. The capture primitive itself — the policy walk, the
## stat signature, before-bytes materialization into the goal baseline
## mirror and the strict complete-copy mode for workspaces — lives in
## `capture.nim` and is re-exported here, so importers of `snap` see the
## same names as before.
##
## Goal mode arms by copying the worktree — every walked path except
## ignored content — into the goal store's baseline mirror, mirroring
## the walked set on the same volume, under the caps documented in
## `capture.nim`: over the per-file or per-arm byte caps the store keeps
## detection (the manifest signature) without before-bytes — the honesty
## marker floor.
##
## The fold re-walks after every bash run and folds moved, new, and
## gone paths into the change log: a moved path's original is its
## arm-time copy; a deletion renders a real minus-diff from the stored
## bytes; a gone path and a created path sharing `(mtime, size, inode)`
## are one rename. The honesty markers (`shellTouched`) survive only
## for paths over the store caps — the documented floor.
##
## Incremental re-arm: entries whose `(mtime, size, inode)` are
## unchanged since the last observation (and never mutated this
## session) keep their copies; only the delta is copied again, so
## re-arms after the first are near-free. Disarm deletes the store
## with the manifest.
##
## Exclusions run through the ignore cascade (`ignore.nim`): global
## defaults, per-directory `.gitignore` files read as plain data, and
## `.3code/ignore` as the override point. Nested git worktrees (a `.git`
## gitfile pointing at another checkout's gitdir) are pruned by the same
## walk, like ignored content: another tree's bytes never enter the
## manifest or the store. Everything here is armed
## only while a harness mode runs (`syncManifest` from the turn loop):
## no mode, no walk, no copy, no diff.

import std/[algorithm, os, sets, strutils, tables, times]
import types, ignore, dirsettings, capture

export capture

const
  SnapshotDirName* = "snapshot"
    ## The legacy arm mirror's directory name (`<root>/.3code/snapshot/`).
    ## The current mirror lives in the goal store — see `snapshotDir`.

proc armManifest*(cache: ReadCache; root: string): bool =
  ## The plain arm: no cancel probe, no limit reporting. Same contract as
  ## `armManifestEx` for the boolean result.
  var outcome: SnapshotOutcome
  var warn: bool
  result = armManifestEx(cache, root, outcome, warn)

proc syncManifest*(cache: ReadCache; root, modeFile: string;
                   modeActive: bool) =
  ## The turn-boundary arming gate, called once per turn start: disarm
  ## when no mode is active, arm when one is and the baseline is stale —
  ## never armed yet, or (file modes) armed before the mode file was
  ## last written (a retire-and-rearm without a turn in between must
  ## not keep the old baseline). A transcript mode passes no file:
  ## armed state alone decides, and the fresh baseline comes from the
  ## explicit `armManifest` at the kickoff. This is what keeps every
  ## diffing cost inside an active mode.
  if cache == nil: return
  if not modeActive or (modeFile.len > 0 and not fileExists(modeFile)):
    cache.snapshotRefused = false
    if cache.manifestArmed:
      # Disarm deletes the goal baseline with the manifest; nothing else
      # in the goal store (the prompt) is ours to delete.
      if cache.manifestRoot.len > 0:
        discard removeGoalBaseline(cache.manifestRoot)
      cache.manifestArmed = false
      cache.manifest.clear()
      cache.manifestRoot = ""
      cache.manifestPolicy = ""
    return
  if cache.snapshotRefused: return
  var stale = not cache.manifestArmed
  if not stale and modeFile.len > 0:
    let m = localSig(modeFile)
    if m.size < 0 or m[0] > cache.manifestTime: stale = true
  if stale: discard armManifest(cache, root)

proc foldManifest*(cache: ReadCache) =
  ## Post-bash re-walk: compare the tree against the last observation
  ## and fold every moved, new, or gone path into the change log —
  ## detection by tree state, not by parsing the command line, so
  ## `python rewrite.py` records like `write` would. Before-bytes come
  ## from the snapshot store: a first-seen shell mutation diffs against
  ## its arm-time copy, a deletion renders a real minus-diff, and a
  ## gone+created pair sharing an inode is one rename. Paths over the
  ## caps keep detection but degrade to the marker floor. The walk
  ## becomes the new baseline on the way out, so each fold reports only
  ## what changed since the last one.
  if cache == nil or not cache.manifestArmed: return
  if not dirExists(cache.manifestRoot): return
  # Nested worktrees (other checkouts) are pruned here like at arm:
  # a tree born mid-session is not a session mutation. The walk replays
  # the policy persisted with the manifest, so it selects the same paths
  # the arm did.
  var policy =
    if cache.manifestPolicy.len > 0: parsePolicyText(cache.manifestPolicy)
    else: loadPolicy(cache.manifestRoot)
  let now = walkTree(cache.manifestRoot, policy)
  let snap = snapshotDir(cache.manifestRoot)
  let legacySnap = legacySnapshotDir(cache.manifestRoot)
  # Legacy reads survive the store move. Inside a snap workspace the old
  # path is the snap's own merge base, not a goal mirror: never read it
  # as before-bytes there.
  let readLegacy = legacySnap != snap and
    not dirsettings.insideSnapWorkspace(cache.manifestRoot)
  proc snapPath(p: string): string =
    snap / p.substr(cache.manifestRoot.len + 1)
  proc legacySnapPath(p: string): string =
    legacySnap / p.substr(cache.manifestRoot.len + 1)
  proc hasSnap(p: string): bool =
    try:
      fileExists(snapPath(p)) or
        (readLegacy and fileExists(legacySnapPath(p)))
    except CatchableError: false
  proc snapBytes(p: string): string =
    try:
      if fileExists(snapPath(p)): readFile(snapPath(p))
      elif readLegacy and fileExists(legacySnapPath(p)):
        readFile(legacySnapPath(p))
      else: ""
    except CatchableError: ""
  var moved, gone, created: seq[string]
  for p in now.keys:
    if p in cache.manifest and cache.manifest[p] == now[p]: continue
    moved.add p
    if p notin cache.manifest: created.add p
  for p in cache.manifest.keys:
    if p notin now: gone.add p
  moved.sort
  gone.sort
  created.sort
  # Rename matching: a gone path and a created path carrying the same
  # (mtime, size, inode) are one moved inode, not a delete+create pair.
  var renameOf: Table[string, string]
  var taken: HashSet[string]
  for n in created:
    # A destination the bash scraper already recorded as a creation
    # (before == "") can still be the rename's new name; a path with its
    # own recorded original is not.
    if n in cache.changes and cache.changes[n].before.len > 0: continue
    for g in gone:
      if g in taken: continue
      if now[n] == cache.manifest[g]:
        renameOf[n] = g
        taken.incl g
        break
  var budget = FoldBudgetCap
  for p in moved:
    let size = now[p][1]
    if p in renameOf:
      let g = renameOf[p]
      var orig = ""
      var haveOrig = false
      if g in cache.changes:
        orig = cache.changes[g].before
        haveOrig = true
        cache.changes.del(g)
      elif hasSnap(g):
        orig = snapBytes(g)
        haveOrig = true
      var after = ""
      if size <= FoldFileCap and size <= budget:
        try:
          after = readFile(p)
          budget -= size
        except CatchableError: discard
      cache.renamedFrom[p] = g
      if not haveOrig:
        cache.shellTouched.incl p
      cache.changes[p] = (orig, after)
      continue
    if p in cache.changes:
      # Executor-tracked (write/patch/earlier observed bash target):
      # refresh the latest bytes; the true first-touch original stands.
      if size <= FoldFileCap and size <= budget:
        try:
          cache.changes[p].after = readFile(p)
          budget -= size
        except CatchableError: discard
      continue
    let stored = p in cache.manifest  # existed at arm: the store owes bytes
    let orig = if stored and hasSnap(p): snapBytes(p) else: ""
    if size > FoldFileCap or size > budget:
      # Name-only: never silent, never a memory balloon.
      cache.shellTouched.incl p
      cache.changes[p] = (orig, "")
      continue
    var after = ""
    try:
      after = readFile(p)
      budget -= size
    except CatchableError:
      cache.shellTouched.incl p
      cache.changes[p] = (orig, "")
      continue
    if stored and not hasSnap(p):
      # Existed at arm but the store holds no copy (over the caps, or
      # the arm-time copy failed): the marker floor.
      cache.shellTouched.incl p
    cache.changes[p] = (orig, after)
  for p in gone:
    if p in taken: continue
    if p in cache.changes:
      cache.changes[p].after = ""
    elif hasSnap(p):
      # A real deletion: minus-diff from the stored before-bytes.
      cache.changes[p] = (snapBytes(p), "")
    else:
      cache.shellTouched.incl p
      cache.changes[p] = ("", "")
  cache.manifest = now
