## Reversible working-directory transitions.
##
## One process, one cwd: the snapshot workspace lifecycle moves the live
## session in and out of `.3code/snaps/<name>/` instead of spawning a
## second session, so the move has to carry every piece of cwd-derived
## runtime state along and leave the process exactly as it was when a step
## fails.
##
## Lock ordering is the point of the whole routine: the destination
## directory lock is taken BEFORE the source lock is released, so no
## instant exists where this process owns neither directory — a second
## process can never slip into the directory this one is leaving or
## entering. Those are the *directory* locks (`session.acquireDirLock` /
## `releaseDirLock`), independent of the chat-file (session) lock and the
## transcript: `Session.savePath` never moves, so the conversation
## continues in the same `.3log` with the same history.
##
## What a transition refreshes, all of it derived from the cwd:
##   * directory settings: the store cascade's security switches
##     (`dirsettings.applyDirConfig`, run by `applyDirSettingsOverlay`)
##     and every other `[settings]` key, plus the project config layer;
##   * the sandbox/tool root: the active policy file, the guard paths and
##     the root `./` targets resolve against (`sandbox.retargetRoot`), and
##     the process cwd the tools resolve relative paths against;
##   * session paths: `Session.cwd`, the pending pre-first-turn draft
##     (`pendingDraftPathFor`), history routing (the cwd session index)
##     and the prompt preamble's cwd (it reads `safeCwd()`).
##
## Any failure puts the destination lock back, restores the cwd and the
## settings it had already applied, and leaves the source lock held.

import std/[os, strutils, tables, times]
import types, session, config, sandbox, workspace, util, sessionprocs

type
  CwdInitPhase* = enum
    cipDirSettings  ## directory settings, project config layer
    cipSandbox      ## sandbox policy re-anchored at the destination
    cipSessionPaths ## session cwd, history routing, pending draft

  CwdTransition* = object
    ok*: bool         ## the process now runs in `toCwd`
    fromCwd*: string  ## source, absolute canonical
    toCwd*: string    ## destination, absolute canonical
    error*: string    ## why it failed ("" on success)
    lockPath*: string ## dir lock this process now holds for `toCwd`

  CwdWorkerGuard* = object
    name*: string
    idle*: proc (): bool {.gcsafe.}

var cwdInitFaultHook*: proc (phase: CwdInitPhase) {.gcsafe, raises: [CatchableError].}
  ## Test seam for the initialization rollback: the portable failure
  ## points ordinary fixtures cannot reach. Throwing at a phase makes
  ## `switchCwd` unwind every step it had already taken.

var cwdWorkerGuards: seq[CwdWorkerGuard]

proc registerCwdWorkerGuard*(name: string; idle: proc (): bool {.gcsafe.}) =
  ## Declare a background worker that depends on the process cwd. A
  ## transition waits (bounded) for every registered worker to report
  ## idle before it touches a lock or the cwd: work that is still running
  ## would otherwise finish against the wrong tree. Idempotent per name.
  for i in 0 ..< cwdWorkerGuards.len:
    if cwdWorkerGuards[i].name == name:
      cwdWorkerGuards[i].idle = idle
      return
  cwdWorkerGuards.add CwdWorkerGuard(name: name, idle: idle)

proc unregisterCwdWorkerGuard*(name: string) =
  ## Drop a guard (tests unregister their own; registered app workers stay).
  for i in countdown(cwdWorkerGuards.len - 1, 0):
    if cwdWorkerGuards[i].name == name:
      cwdWorkerGuards.delete(i)

proc cwdWorkerGuardNames*(): seq[string] =
  ## Registered guard names, in registration order.
  for g in cwdWorkerGuards: result.add g.name

proc quiesceCwdWorkers*(timeoutMs = 10_000): tuple[ok: bool, blocker: string] =
  ## Wait, bounded by `timeoutMs`, until every registered cwd-dependent
  ## worker reports idle. A worker still running at the deadline blocks
  ## the transition by name — the caller refuses rather than moving the
  ## ground out from under it.
  let deadline = epochTime() + float(timeoutMs) / 1000.0
  while true:
    var blocker = ""
    for g in cwdWorkerGuards:
      if g.idle != nil and not g.idle():
        blocker = g.name
        break
    if blocker.len == 0: return (true, "")
    if epochTime() >= deadline: return (false, blocker)
    sleep(5)

proc initFault(phase: CwdInitPhase) =
  if cwdInitFaultHook != nil: cwdInitFaultHook(phase)

proc refreshDirEnvironment(dest: string) =
  ## Recompute the cwd-derived configuration for `dest`: the store
  ## cascade's settings (the overlay runs `dirsettings.applyDirConfig`
  ## first, then the remaining `[settings]` keys), the project config
  ## layer the prompt and tool settings read, and the sandbox root.
  initFault(cipDirSettings)
  config.applyDirSettingsOverlay(dest)
  config.projectLayer = config.discoverProjectConfig(dest)
  initFault(cipSandbox)
  sandbox.retargetRoot(dest)

proc refreshSessionPaths(session: var Session; dest: string) =
  ## Point the live session at `dest` while keeping its chat identity:
  ## `savePath` (the transcript and its lock) stays put, `cwd` follows the
  ## transition, history routing records the conversation under the new
  ## directory so a resume there finds it, and the pending pre-first-turn
  ## draft moves to the new cwd's key so a half-typed prompt survives.
  initFault(cipSessionPaths)
  let saved = session.cwd
  session.cwd = dest
  if hasSavedSession(session.savePath):
    # Route history to the new directory. The index is append-only, so a
    # session entering and leaving one directory repeatedly would
    # otherwise grow duplicate lines: skip when the id is already latest.
    let id = sessionIdFromPath(session.savePath)
    let ids = indexIdsAt(sessionPathIndexDir(), dest)
    if ids.len == 0 or ids[0] != id:
      discard appendSessionIndex(dest, id)
  # Last: a draft move that fails leaves nothing half-applied.
  let oldDraft = pendingDraftPathFor(saved)
  let newDraft = pendingDraftPathFor(dest)
  if oldDraft != newDraft and fileExists(oldDraft) and not fileExists(newDraft):
    createDir(newDraft.parentDir)
    moveFile(oldDraft, newDraft)

proc switchCwd*(session: var Session; dest: string;
                quiesceTimeoutMs = 10_000): CwdTransition =
  ## Enter `dest` for the live session, or leave everything as it was.
  ##
  ## Order: snapshot the source and destination as absolute canonical
  ## paths, quiesce cwd-dependent workers, take the destination directory
  ## lock, `setCurrentDir`, refresh settings/sandbox/session paths, and
  ## only then release the source lock. A busy destination, a failed
  ## chdir or an initialization failure rolls back the lock, the cwd and
  ## every setting already applied, and keeps the source lock held.
  let fromAbs = canonicalPath(safeCwd())
  let toAbs = canonicalPath(dest)
  if dest.strip.len == 0 or toAbs.len == 0:
    return CwdTransition(ok: false, fromCwd: fromAbs,
                         error: "destination is empty")
  if not dirExists(toAbs):
    return CwdTransition(ok: false, fromCwd: fromAbs, toCwd: toAbs,
                         error: "destination is not a directory: " & toAbs)

  let quiesced = quiesceCwdWorkers(quiesceTimeoutMs)
  if not quiesced.ok:
    return CwdTransition(ok: false, fromCwd: fromAbs, toCwd: toAbs,
      error: "cwd-dependent worker still running: " & quiesced.blocker)

  let sameDir = toAbs == fromAbs
  var moved = false
  var heldDest = false
  if not sameDir:
    try:
      # Before releasing the source: never own neither directory.
      acquireDirLock(toAbs, session.savePath)
      heldDest = true
      setCurrentDir(toAbs)
      moved = true
    except DirLocked as e:
      return CwdTransition(ok: false, fromCwd: fromAbs, toCwd: toAbs,
                           error: e.msg)
    except CatchableError as e:
      if heldDest: releaseDirLock(toAbs)
      return CwdTransition(ok: false, fromCwd: fromAbs, toCwd: toAbs,
                           error: "cannot enter " & toAbs & ": " & e.msg)

  let settingsBefore = config.snapshotSettings()
  let sessionCwdBefore = session.cwd
  try:
    refreshDirEnvironment(toAbs)
    refreshSessionPaths(session, toAbs)
  except CatchableError as e:
    let reason = e.msg
    config.restoreSettings(settingsBefore)
    sandbox.retargetRoot(fromAbs)
    session.cwd = sessionCwdBefore
    if moved:
      try: setCurrentDir(fromAbs)
      except CatchableError: discard
    if heldDest: releaseDirLock(toAbs)
    return CwdTransition(ok: false, fromCwd: fromAbs, toCwd: toAbs,
      error: "initializing " & toAbs & " failed: " & reason)

  # The destination is live; only now does the source lock go. Releasing
  # is idempotent and cannot fail, so nothing is left to roll back.
  if not sameDir:
    releaseDirLock(fromAbs)
  CwdTransition(ok: true, fromCwd: fromAbs, toCwd: toAbs,
                lockPath: activeDirLockPath())

proc revertTransition*(session: var Session; t: CwdTransition;
                       quiesceTimeoutMs = 10_000): CwdTransition =
  ## Undo a transition by the same rules (lock ordering, settings,
  ## session continuity), returning the same conversation to `t.fromCwd`.
  ## A transition that did not succeed is a no-op failure.
  if not t.ok or t.fromCwd.len == 0:
    return CwdTransition(ok: false, fromCwd: t.toCwd, toCwd: t.fromCwd,
                         error: "no transition to revert")
  switchCwd(session, t.fromCwd, quiesceTimeoutMs)

type
  SnapEnterResult* = object
    ## Outcome of creating a workspace and moving the live session in.
    ok*: bool
    name*: string   ## the workspace that was created (`` when it failed)
    title*: string
    path*: string   ## the workspace root the session now runs in
    error*: string

proc createSnapForSession*(session: var Session; parentRoot, name, title: string;
                           explicit: bool; honourGitignore = true;
                           alternateIgnoreFile = "";
                           cancelled: proc (): bool {.gcsafe.} = nil):
                           SnapEnterResult =
  ## Create the workspace `name` under `parentRoot` and move the live
  ## session into it. The workspace is staged and published complete
  ## before the cwd moves (`openSnapWorkspace`), and the transition keeps
  ## the session's chat identity (`switchCwd`). A workspace that cannot be
  ## created or entered leaves the session in `parentRoot` and reports
  ## why: `explicit` names are never adapted to a colliding entry, auto
  ## names step to the next free one. `cancelled` aborts the capture and
  ## drops the staging tree without touching the parent or moving cwd.
  let base = absoluteRoot(parentRoot)
  let entry = SnapEntry(name: name, path: snapsDirFor(base) / name,
                        kind: sekCreate, explicit: explicit)
  var res: SnapOpenResult
  try:
    res = openSnapWorkspace(base, entry, title = title,
                            cancelled = cancelled,
                            honourGitignore = honourGitignore,
                            alternateIgnoreFile = alternateIgnoreFile)
  except ValueError as e:
    return SnapEnterResult(ok: false, error: e.msg)
  if not res.ok:
    var err = "could not create snap '" & res.name & "'"
    if res.nameTaken:
      err = "snap '" & res.name & "' already exists"
    else:
      case res.outcome
      of coCancelled: err = "creation cancelled"
      of coTooManyFiles: err = "tree has too many files to snapshot"
      else: discard
    return SnapEnterResult(ok: false, name: res.name, error: err)
  let t = switchCwd(session, res.path)
  if not t.ok:
    return SnapEnterResult(ok: false, name: res.name, path: res.path,
                           error: t.error)
  SnapEnterResult(ok: true, name: res.name, title: res.manifest.title,
                  path: res.path)

# ---------------------------------------------------------------------------
# Snapshot retirement (:snap drop; shared with :snap apply)
# ---------------------------------------------------------------------------

const
  RetireParentLockWaitMs* = 1000
    ## How long `:snap drop` waits for a busy parent directory lock before
    ## giving up and leaving the session safely in the snapshot.
  RetireLockPollMs = 25

type
  RetireBox = ref object
    session: Session

proc retireSnapForSession*(session: var Session; dir: string;
                           parentLockWaitMs = RetireParentLockWaitMs;
                           quiesceTimeoutMs = 10_000;
                           parentLockHeld = false):
                           workspace.SnapRetireResult =
  ## Retire the snapshot workspace containing `dir` and return the live
  ## session to its parent (the shared path `:snap drop` and `:snap apply` use).
  ##
  ## The parent directory lock is taken before anything else changes; a
  ## busy parent waits a short bounded time and then returns with the
  ## session safely in the snapshot, the snapshot lock still held and
  ## nothing modified. Once locked, session-owned child processes are
  ## stopped and reaped, workspace handles are closed (the snapshot's
  ## directory lock released and cached file signatures under the tree
  ## dropped), the process moves to the parent with its settings,
  ## sandbox root and session paths refreshed, and finally only the
  ## validated workspace directory is removed. The parent lock stays
  ## held afterwards (the session owns the parent it returned to). A
  ## deletion failure reports the retained cleanup path. `parentLockHeld`
  ## is true when the caller (`:snap apply`) already owns the parent lock and
  ## retains it across the transition.
  var box = RetireBox(session: session)
  let preHeld = parentLockHeld
  var acquiredParent = false
  var snapLockReleased = false

  let quiesced = quiesceCwdWorkers(quiesceTimeoutMs)
  if not quiesced.ok:
    return workspace.SnapRetireResult(
      error: "cwd-dependent worker still running: " & quiesced.blocker,
      stayedInSnap: true)

  var hooks: workspace.SnapRetireHooks
  hooks.acquireParentLock = proc (parent: string):
      tuple[ok: bool; error: string] =
    if preHeld: return (true, "")
    let deadline = epochTime() + float(parentLockWaitMs) / 1000.0
    while true:
      try:
        acquireDirLock(parent, box.session.savePath)
        acquiredParent = true
        return (true, "")
      except DirLocked as e:
        if epochTime() >= deadline:
          return (false, "parent directory is busy: " & e.msg)
        sleep(RetireLockPollMs)
      except CatchableError as e:
        return (false, "cannot lock parent directory: " & e.msg)
  hooks.releaseParentLock = proc (parent: string) =
    if acquiredParent:
      releaseDirLock(parent)
      acquiredParent = false
  hooks.stopChildren = proc ():
      tuple[ok: bool; stopped: int; remaining: int; error: string] =
    let r = stopSessionChildren()
    (r.ok, r.stopped, r.remaining, r.error)
  hooks.closeHandles = proc (ws: string):
      tuple[ok: bool; error: string] =
    releaseDirLock(ws)
    snapLockReleased = true
    if box.session.readCache != nil:
      var drop: seq[string] = @[]
      for k in box.session.readCache.state.keys:
        if k.len > 0 and isInsideTree(ws, k): drop.add k
      for k in drop:
        box.session.readCache.state.del k
    (true, "")
  hooks.chdirOut = proc (ws, parent: string):
      tuple[ok: bool; error: string] =
    let settingsBefore = config.snapshotSettings()
    let cwdBefore = box.session.cwd
    try:
      setCurrentDir(parent)
      refreshDirEnvironment(parent)
      refreshSessionPaths(box.session, parent)
    except CatchableError as e:
      let reason = e.msg
      config.restoreSettings(settingsBefore)
      try: sandbox.retargetRoot(ws)
      except CatchableError: discard
      box.session.cwd = cwdBefore
      try: setCurrentDir(ws)
      except CatchableError: discard
      if snapLockReleased:
        try:
          acquireDirLock(ws, box.session.savePath)
          snapLockReleased = false
        except CatchableError: discard
      return (false, "returning to " & parent & " failed: " & reason)
    (true, "")
  result = workspace.retireSnapWorkspace(dir, hooks)
  session = box.session
