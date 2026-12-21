## Session detach, handoff sidecar persistence, and detached headless spawning.
##
## Supports both:
##   - In-session `:detach` / `:detach!` (called from the interactive REPL)
##   - CLI `3code detach [target] [--force] [--headless]`
##
## When detaching a direct interactive session:
##   - On POSIX, if a `local-tty` attached viewer is connected (and `--headless`
##     was not requested), the main session promotes that local viewer via
##     `promote\t<cid>\t<sid>` so the viewer `execv`s itself in-place as the
##     new direct interactive session.
##   - Otherwise (no local viewer, `--headless`, or Windows), it hands off to
##     the local orchestrator (if running) or directly spawns a detached
##     `3code --rpc --resume=<sid>` process.

import std/[options, os, strformat, strutils, uri]
when defined(posix):
  import std/posix except SocketHandle
else:
  import std/osproc
import util, types, rpc, rpcclient

type
  HandoffState* = object
    continueTurn*: bool
    rateLimitUntil*: int64
    promotedFromPid*: int
    grants*: seq[string]

  LocalOrchInfo* = object
    endpoint*: string
    token*: string
    pid*: int

# ---------- Handoff sidecar (RAM-only state across handoff/resume) ----------

proc handoffSidecarPath*(sessionPath: string): string =
  sessionPath & ".handoff"

proc saveHandoffSidecar*(sessionPath: string; state: HandoffState) =
  if sessionPath.len == 0: return
  let path = handoffSidecarPath(sessionPath)
  createDir(path.parentDir)
  var body =
    &"continue_turn={(if state.continueTurn: 1 else: 0)}\n" &
    &"rate_limit_until={state.rateLimitUntil}\n" &
    &"promoted_from={state.promotedFromPid}\n"
  for g in state.grants:
    body.add "grant=" & escTsv(g) & "\n"
  writeFile(path, body)
  chmodOwnerOnlyFile(path)

proc loadAndClearHandoffSidecar*(sessionPath: string): Option[HandoffState] =
  if sessionPath.len == 0: return none(HandoffState)
  let path = handoffSidecarPath(sessionPath)
  if not fileExists(path):
    return none(HandoffState)
  var st: HandoffState
  try:
    for line in readFile(path).splitLines():
      let eq = line.find('=')
      if eq <= 0: continue
      let k = line[0 ..< eq].strip
      let v = line[eq + 1 .. ^1].strip
      case k
      of "continue_turn": st.continueTurn = v in ["1", "true"]
      of "rate_limit_until":
        try: st.rateLimitUntil = parseBiggestInt(v)
        except ValueError: discard
      of "promoted_from":
        try: st.promotedFromPid = parseInt(v)
        except ValueError: discard
      of "grant":
        if v.len > 0: st.grants.add unescTsv(v)
      else: discard
  except CatchableError:
    return none(HandoffState)
  finally:
    try: removeFile(path)
    except OSError: discard
  some(st)

# ---------- Local orchestrator discovery ----------

proc orchestratorDataDir*(): string =
  userDataRoot() / "orchestrator"

proc readLocalOrchestrator*(): Option[LocalOrchInfo] =
  let path = orchestratorDataDir() / "local"
  if not fileExists(path):
    return none(LocalOrchInfo)
  try:
    let line = readFile(path).strip(chars = {'\r', '\n'})
    let cells = line.split('\t')
    if cells.len < 3:
      return none(LocalOrchInfo)
    let pid = parseInt(cells[2])
    if not pidAlive(pid):
      return none(LocalOrchInfo)
    some(LocalOrchInfo(
      endpoint: unescTsv(cells[0]),
      token: unescTsv(cells[1]),
      pid: pid,
    ))
  except CatchableError:
    none(LocalOrchInfo)

proc notifyOrchestratorAdopt*(cwd, sessionId, model: string;
                              doContinue: bool;
                              autoResume = true): bool =
  let orchOpt = readLocalOrchestrator()
  if orchOpt.isNone:
    return false
  let orch = orchOpt.get
  var path = "/sessions/" & encodeUrl(sessionId, usePlus = false) & "/adopt?" &
    "cwd=" & encodeUrl(cwd, usePlus = false) &
    "&continue=" & (if doContinue: "1" else: "0") &
    "&auto_resume=" & (if autoResume: "1" else: "0")
  if model.len > 0:
    path.add "&model=" & encodeUrl(model, usePlus = false)
  let r = rpcRequest(orch.endpoint, orch.token, "POST", path, timeoutMs = 4000)
  r.ok and r.code == 200

# ---------- Detached headless spawning ----------

proc spawnDetachedHeadless*(cwd, sessionId, model: string;
                            doContinue: bool;
                            extraArgs: openArray[string] = @[]): int =
  ## Spawn a fully detached `3code --rpc=0` process that survives parent exit,
  ## terminal close (`SIGHUP`), and orchestrator restarts. Returns child PID
  ## (> 0) on success, or -1 on failure.
  let exe = getAppFilename()
  var args = @["--rpc=0"]
  if sessionId.len > 0:
    args.add "--resume=" & sessionId
  if cwd.len > 0:
    args.add "--cwd=" & cwd
  # Resume restores the saved provider profile; only pass a model when it
  # is a qualified `provider.model` spec (a bare model name cannot resolve
  # without its provider and used to leave the successor sessionless).
  if model.len > 0 and (sessionId.len == 0 or '.' in model):
    args.add "--model=" & model
  if doContinue:
    args.add "--continue"
  for a in extraArgs:
    args.add a

  when defined(posix):
    let pid = fork()
    if pid < 0:
      return -1
    if pid == 0:
      # Child: detach from controlling tty and parent session.
      discard setsid()
      if cwd.len > 0:
        discard chdir(cwd.cstring)
      let devNull = posix.open("/dev/null", O_RDWR)
      if devNull >= 0:
        discard dup2(devNull, 0)
        discard dup2(devNull, 1)
        discard dup2(devNull, 2)
        if devNull > 2:
          discard posix.close(devNull)
      let argv = allocCStringArray(@[exe] & args)
      discard execv(exe.cstring, argv)
      deallocCStringArray(argv)
      posix.exitnow(127)
    return int(pid)
  else:
    try:
      let p = startProcess(exe, workingDir = (if cwd.len > 0: cwd else: safeCwd()),
                           args = args, options = {poDaemon})
      let pid = p.processID
      p.close()
      return pid
    except CatchableError:
      return -1

# ---------- CLI `3code detach` ----------

proc detachUsage(): string =
  "usage: 3code detach [target] [--force] [--headless]\n" &
  "  Detach a running interactive 3code session (promotes a local attached\n" &
  "  terminal on POSIX, or hands off to a detached headless session)."

proc detachMain*(args: seq[string]): int =
  var target = ""
  var force = false
  var headless = false
  for a in args:
    case a
    of "-h", "--help":
      echo detachUsage()
      return 0
    of "-f", "--force":
      force = true
    of "--headless":
      headless = true
    else:
      if a.startsWith("-"):
        stderr.writeLine "3code detach: unknown option: " & a
        return ExitUsage
      if target.len > 0:
        stderr.writeLine "3code detach: expected at most one target"
        return ExitUsage
      target = a

  let sessions = probeLocalSessions(sweepStale = true,
                                    excludePid = getCurrentProcessId())
  let m = matchSession(sessions, target, safeCwd())
  case m.kind
  of smkNone:
    stderr.writeLine "3code detach: no matching running session"
    return 1
  of smkMultiple:
    stderr.writeLine "3code detach: multiple sessions match; specify one:"
    for s in m.matches:
      stderr.writeLine &"  {s.id.sessionId}  pid={s.id.pid}  {s.id.cwd}"
    return 1
  of smkOne:
    let s = m.session
    let mode = if headless: "headless" else: ""
    let r = rpcPostHandoff(s.baseUrl, s.token, force = force, mode = mode)
    if not r.ok or r.code != 200:
      stderr.writeLine "3code detach: failed (" &
        (if r.err.len > 0: r.err else: r.body.strip) & ")"
      return 1
    echo &"detached {s.id.sessionId}"
    return 0
