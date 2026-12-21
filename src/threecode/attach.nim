## `3code attach` (`3code a`) — thin streaming RPC viewer & POSIX promoter.
##
## Works with zero orchestrator (discovers live local sessions directly from
## `~/.local/share/3code/rpc/`) and also merges remote peer sessions when a
## local orchestrator is running (`machine:session`).
##
## Lifecycle:
##   - Registers as `local-tty` (direct local socket) or `remote-tty` (peer).
##   - Replays `/scrollback` at this terminal's own width, then long-polls
##     `/events?after=N&cid=CID` on a background thread while the main thread
##     reads prompts and `:commands` (`:q`, `:detach`, `:cancel`, `:a`/`:d`).
##   - On `handoff`: polls by `session_id` and seamlessly reconnects to the
##     new backing process (headless or newly promoted).
##   - On `promote` (matching our `client_id`, POSIX only): cleanly closes the
##     viewer and `execv`s `3code --resume=<sid> --promoted` in-place inside
##     this terminal, becoming the new direct interactive session.

import std/[atomics, locks, options, os, strformat, strutils, terminal, times,
            unicode, uri]
when defined(posix):
  import std/posix except SocketHandle
import util, types, rpcclient, detach, session
import threecode/unicodewidth

type
  SharedStr = object
    data: cstring
    len: int

  AttachState = object
    gate: Lock
    stop: Atomic[bool]
    promoted: Atomic[bool]
    disconnected: Atomic[bool]
    busy: Atomic[bool]
    waitingAsk: Atomic[bool]
    ownerPid: Atomic[int]
    isRemote: bool
    baseUrl: SharedStr
    token: SharedStr
    clientId: SharedStr
    sessionId: SharedStr
    cwd: SharedStr
    machine: SharedStr
    orchEndpoint: SharedStr
    orchToken: SharedStr
    pendingAskId: SharedStr
    lastSeq: Atomic[int64]

proc freeSS(s: var SharedStr) {.gcsafe.} =
  if s.data != nil:
    deallocShared(s.data)
    s.data = nil
    s.len = 0

proc setSS(s: var SharedStr; v: string) {.gcsafe.} =
  freeSS(s)
  if v.len > 0:
    s.data = cast[cstring](allocShared0(v.len + 1))
    copyMem(s.data, unsafeAddr v[0], v.len)
    s.len = v.len

proc getSS(s: SharedStr): string {.gcsafe.} =
  if s.len <= 0 or s.data == nil: return ""
  result = newString(s.len)
  copyMem(addr result[0], s.data, s.len)

# ---------- Discovery (local + optional orchestrator fleet) ----------

proc probeOrchestratorRemoteSessions*(): seq[LocalSession] =
  ## If a local orchestrator is running, fetch remote peer sessions from
  ## `GET /sessions?all=1`. Local sessions stay directly connected via
  ## `probeLocalSessions` so local attach never depends on the orchestrator.
  let orchOpt = readLocalOrchestrator()
  if orchOpt.isNone:
    return @[]
  let orch = orchOpt.get
  let r = rpcRequest(orch.endpoint, orch.token, "GET", "/sessions?all=1",
                     timeoutMs = 3000)
  if not r.ok or r.code != 200:
    return @[]
  for line in r.body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    # Row: machine \t session_id \t pid \t cwd \t model \t state \t mode \t clients \t proxy_path
    if c.len < 9: continue
    let mach = unescTsv(c[0])
    if mach.len == 0:
      continue  # local sessions already probed directly
    let sid = unescTsv(c[1])
    let pid =
      try: parseInt(c[2])
      except ValueError: 0
    let cwd = unescTsv(c[3])
    let model = unescTsv(c[4])
    let state = unescTsv(c[5])
    let mode = unescTsv(c[6])
    let clients =
      try: parseInt(c[7])
      except ValueError: 0
    let proxyPath = unescTsv(c[8])
    let cleanOrch = orch.endpoint.strip(leading = false, trailing = true, {'/'})
    result.add LocalSession(
      id: RpcIdentity(
        pid: pid, cwd: cwd, model: model,
        busy: state == "running",
        sessionId: sid, state: state, mode: mode, clients: clients,
      ),
      baseUrl: cleanOrch & proxyPath,
      token: orch.token,
      machine: mach,
    )

proc discoverAllSessions*(excludePid = 0): seq[LocalSession] =
  result = probeLocalSessions(sweepStale = true, excludePid = excludePid)
  let remote = probeOrchestratorRemoteSessions()
  for rs in remote:
    result.add rs

proc sessionLabel(s: LocalSession): string =
  let prefix = if s.machine.len > 0: s.machine & ":" else: ""
  prefix & s.id.sessionId

proc printSessionList(sessions: openArray[LocalSession]; numbered = false) =
  if sessions.len == 0:
    echo "no running sessions"
    return
  for i, s in sessions:
    let num = if numbered: &"[{i + 1}] " else: ""
    let tag = sessionLabel(s)
    let dirName = lastPathPart(s.id.cwd.strip(leading = false, trailing = true, {'/', '\\'}))
    let showDir = if dirName.len > 0: dirName else: s.id.cwd
    echo &"{num}{tag}  {s.id.mode}  {s.id.state}  {showDir}  ({s.id.cwd})"

# ---------- Rendering & background event poller ----------

when defined(posix):
  var viewerSigint: Atomic[bool]

  proc attachSigintHandler(sig: cint) {.noconv.} =
    viewerSigint.store(true, moRelaxed)

proc lineCellWidth(s: string): int =
  for r in s.runes:
    result += max(1, runeCellWidth(r))

proc splitCells(word: string; limit: int): seq[string] =
  let lim = max(1, limit)
  var chunk = ""
  var cw = 0
  for r in word.runes:
    let w = max(1, runeCellWidth(r))
    if cw + w > lim and chunk.len > 0:
      result.add chunk
      chunk = ""
      cw = 0
    chunk.add $r
    cw += w
  if chunk.len > 0:
    result.add chunk

proc wrapOneLine(line: string; width: int): seq[string] =
  var indent = ""
  while indent.len < line.len and line[indent.len] == ' ':
    indent.add ' '
  let rest = line[indent.len .. ^1]
  if lineCellWidth(line) <= width or rest.len == 0:
    return @[line]
  var cur = indent
  var curW = indent.len
  var first = true
  var i = 0
  while i < rest.len:
    var sep = ""
    while i < rest.len and rest[i] == ' ':
      sep.add rest[i]
      inc i
    if i >= rest.len:
      if not first: cur.add sep
      break
    var j = i
    while j < rest.len and rest[j] != ' ':
      inc j
    let word = rest[i ..< j]
    i = j
    let wordW = lineCellWidth(word)
    if first:
      if indent.len + wordW > width:
        let pieces = splitCells(word, width - indent.len)
        for k in 0 ..< pieces.len - 1:
          result.add indent & pieces[k]
        cur = indent & pieces[^1]
        curW = lineCellWidth(cur)
      else:
        cur.add word
        curW += wordW
        first = false
      continue
    if curW + sep.len + wordW <= width:
      cur.add sep
      cur.add word
      curW += sep.len + wordW
    else:
      result.add cur
      if indent.len + wordW > width:
        let pieces = splitCells(word, width - indent.len)
        for k in 0 ..< pieces.len - 1:
          result.add indent & pieces[k]
        cur = indent & pieces[^1]
        curW = lineCellWidth(cur)
      else:
        cur = indent & word
        curW = indent.len + wordW
  result.add cur

proc wrapForTerminal*(text: string; width: int): string =
  ## Hard-wrap `text` to the viewer's terminal width, preserving existing
  ## newlines and preferring the last space before the limit. Continuation
  ## rows keep the line's leading indentation.
  let w = if width > 0: width else: 80
  var outLines: seq[string]
  for line in text.splitLines():
    outLines.add wrapOneLine(line, w)
  outLines.join("\n")

proc viewerTerminalWidth(): int =
  try: terminalWidth()
  except CatchableError: 80

proc renderScrollback(rows: openArray[RpcScrollRow]) =
  let w = viewerTerminalWidth()
  for r in rows:
    let body = wrapForTerminal(r.text, max(10, w - 2))
    if r.role == "user":
      stdout.writeLine "\n❯ " & body
    elif r.role == "assistant":
      stdout.writeLine "\n" & body
  stdout.flushFile()

proc tryReconnect(st: ptr AttachState; oldPid: int): bool {.gcsafe.} =
  var sid, mach, orchUrl, orchTok: string
  withLock st[].gate:
    sid = getSS(st[].sessionId)
    mach = getSS(st[].machine)
    orchUrl = getSS(st[].orchEndpoint)
    orchTok = getSS(st[].orchToken)
  if sid.len == 0:
    return false
  let deadline = epochTime() + 10.0
  while epochTime() < deadline and not st[].stop.load(moAcquire):
    if mach.len == 0:
      let found = findLocalBySessionId(sid, excludePid = oldPid)
      if found.isSome:
        let ns = found.get
        let newCid = rpcRegisterClient(ns.baseUrl, ns.token, "local-tty", timeoutMs = 2000)
        withLock st[].gate:
          setSS(st[].baseUrl, ns.baseUrl)
          setSS(st[].token, ns.token)
          setSS(st[].clientId, newCid)
          setSS(st[].cwd, ns.id.cwd)
        st[].ownerPid.store(ns.id.pid, moRelease)
        st[].lastSeq.store(0, moRelease)
        return true
    elif orchUrl.len > 0:
      let proxyBase = orchUrl.strip(leading = false, trailing = true, {'/'}) &
        "/peers/" & encodeUrl(mach, usePlus = false) &
        "/sessions/" & encodeUrl(sid, usePlus = false)
      let idOpt = rpcGetId(proxyBase, orchTok, timeoutMs = 1500)
      if idOpt.isSome:
        let newCid = rpcRegisterClient(proxyBase, orchTok, "remote-tty", timeoutMs = 2000)
        withLock st[].gate:
          setSS(st[].baseUrl, proxyBase)
          setSS(st[].token, orchTok)
          setSS(st[].clientId, newCid)
        st[].lastSeq.store(0, moRelease)
        return true
    sleep 150
  false

proc pollThreadProc(st: ptr AttachState) {.thread.} =
  {.cast(gcsafe).}:
    var inDelta = false
    var consecutiveFails = 0
    while not st[].stop.load(moAcquire):
      var baseUrl, token, cid: string
      withLock st[].gate:
        baseUrl = getSS(st[].baseUrl)
        token = getSS(st[].token)
        cid = getSS(st[].clientId)
      let after = st[].lastSeq.load(moAcquire)
      let polled = rpcPollEvents(baseUrl, token, after, clientId = cid, timeoutMs = 28000)
      if not polled.ok:
        if st[].stop.load(moAcquire):
          break
        inc consecutiveFails
        if consecutiveFails >= 2:
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stdout.writeLine "● reconnecting..."
          stdout.flushFile()
          if tryReconnect(st, st[].ownerPid.load(moAcquire)):
            consecutiveFails = 0
            stdout.writeLine "● reconnected"
            stdout.flushFile()
            continue
          stdout.writeLine "● session ended"
          stdout.flushFile()
          st[].disconnected.store(true, moRelease)
          st[].stop.store(true, moRelease)
          break
        sleep 200
        continue
      consecutiveFails = 0
      for ev in polled.events:
        st[].lastSeq.store(ev.seqNum, moRelease)
        case ev.kind
        of "user":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          st[].busy.store(true, moRelease)
          stdout.writeLine "\n❯ " & wrapForTerminal(ev.text, max(10, viewerTerminalWidth() - 2))
          stdout.flushFile()
        of "delta":
          st[].busy.store(true, moRelease)
          stdout.write ev.text
          stdout.flushFile()
          inDelta = true
        of "reasoning":
          discard
        of "tool":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stdout.writeLine "  " & wrapForTerminal(ev.text, max(10, viewerTerminalWidth() - 2))
          stdout.flushFile()
        of "notice", "retry":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stdout.writeLine "● " & wrapForTerminal(ev.text, max(10, viewerTerminalWidth() - 2))
          stdout.flushFile()
        of "error":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stderr.writeLine "error: " & ev.text
          stderr.flushFile()
        of "usage":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stdout.writeLine "  · " & ev.text
          stdout.flushFile()
        of "ask":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          let tab = ev.text.find('\t')
          let askId = if tab >= 0: ev.text[0 ..< tab] else: ""
          let askText = if tab >= 0: ev.text[tab + 1 .. ^1] else: ev.text
          withLock st[].gate:
            setSS(st[].pendingAskId, askId)
          st[].waitingAsk.store(true, moRelease)
          stdout.writeLine "\n? " & askText & "  (:a allow | :f dir | :d deny | :c cancel)"
          stdout.flushFile()
        of "ask_resolved":
          st[].waitingAsk.store(false, moRelease)
          withLock st[].gate:
            setSS(st[].pendingAskId, "")
          stdout.writeLine "● ask resolved: " & ev.text.replace("\t", " ")
          stdout.flushFile()
        of "end":
          if inDelta:
            stdout.write "\n"
            inDelta = false
          st[].busy.store(false, moRelease)
          if ev.text != "end_turn":
            stdout.writeLine "● " & ev.text
            stdout.flushFile()
        of "promote":
          # Format: <target_client_id>\t<session_id>
          let tab = ev.text.find('\t')
          let targetCid = if tab >= 0: ev.text[0 ..< tab] else: ev.text
          var myCid: string
          withLock st[].gate:
            myCid = getSS(st[].clientId)
          when defined(posix):
            if not st[].isRemote and myCid.len > 0 and targetCid == myCid:
              if inDelta:
                stdout.write "\n"
                inDelta = false
              st[].promoted.store(true, moRelease)
              st[].stop.store(true, moRelease)
              break
        of "handoff":
          if st[].promoted.load(moAcquire):
            break
          if inDelta:
            stdout.write "\n"
            inDelta = false
          stdout.writeLine "● session handing off, reconnecting..."
          stdout.flushFile()
          sleep 200
          if tryReconnect(st, st[].ownerPid.load(moAcquire)):
            stdout.writeLine "● reconnected"
            stdout.flushFile()
          else:
            stdout.writeLine "● handoff target not found"
            stdout.flushFile()
            st[].disconnected.store(true, moRelease)
            st[].stop.store(true, moRelease)
            break
        else:
          discard

proc execPromoteSelf(cwd, sessionId: string) =
  ## Replace the current local viewer process in-place with a direct
  ## interactive `3code --resume=<sid> --promoted` session (POSIX only).
  when defined(posix):
    # Wait up to 3s for the previous direct owner to finish saving & unlock.
    let deadline = epochTime() + 3.0
    while epochTime() < deadline:
      if probeDirLockHeld(cwd) == "":
        break
      sleep 50
    let exe = getAppFilename()
    if cwd.len > 0:
      try: setCurrentDir(cwd)
      except OSError: discard
    let args = @[exe, "--resume=" & sessionId, "--promoted"]
    let argv = allocCStringArray(args)
    discard execv(exe.cstring, argv)
    deallocCStringArray(argv)
    stderr.writeLine "3code attach: execv promotion failed"

proc runAttachViewer(target: LocalSession; replayScrollback = true): int =
  let clientKind = if target.machine.len == 0: "local-tty" else: "remote-tty"
  let cid = rpcRegisterClient(target.baseUrl, target.token, clientKind)
  if cid.len == 0:
    stderr.writeLine "3code attach: failed to connect to " & sessionLabel(target)
    return 1

  # Allocate AttachState on the shared heap so returning from `runAttachViewer`
  # before a blocked long-poll thread exits never triggers a stack use-after-free.
  let st = cast[ptr AttachState](allocShared0(sizeof(AttachState)))
  initLock(st[].gate)
  st[].stop.store(false, moRelease)
  st[].promoted.store(false, moRelease)
  st[].disconnected.store(false, moRelease)
  st[].busy.store(target.id.busy, moRelease)
  st[].waitingAsk.store(target.id.state == "waiting_ask", moRelease)
  st[].ownerPid.store(target.id.pid, moRelease)
  st[].isRemote = target.machine.len > 0
  setSS(st[].baseUrl, target.baseUrl)
  setSS(st[].token, target.token)
  setSS(st[].clientId, cid)
  setSS(st[].sessionId, target.id.sessionId)
  setSS(st[].cwd, target.id.cwd)
  setSS(st[].machine, target.machine)
  let orchOpt = readLocalOrchestrator()
  if orchOpt.isSome:
    setSS(st[].orchEndpoint, orchOpt.get.endpoint)
    setSS(st[].orchToken, orchOpt.get.token)

  stdout.writeLine &"● attached to {sessionLabel(target)} ({target.id.cwd}) — :q/:detach to leave"
  if replayScrollback:
    let sb = rpcGetScrollback(target.baseUrl, target.token)
    if sb.ok and sb.rows.len > 0:
      renderScrollback(sb.rows)

  # Capture current event tail in 0ms so replayed scrollback isn't duplicated.
  let seqResp = rpcRequest(target.baseUrl, target.token, "GET",
                           "/events?seq=1&cid=" & encodeUrl(cid, usePlus = false),
                           timeoutMs = 2000)
  if seqResp.ok and seqResp.code == 200:
    try: st[].lastSeq.store(parseBiggestInt(seqResp.body.strip), moRelease)
    except ValueError: discard
  if target.id.state == "waiting_ask":
    stdout.writeLine "\n? sandbox permission pending  (:a allow | :f dir | :d deny | :c cancel)"
  stdout.flushFile()

  var poller: Thread[ptr AttachState]
  createThread(poller, pollThreadProc, st)

  when defined(posix):
    viewerSigint.store(false, moRelease)
    let oldSigint = signal(SIGINT, attachSigintHandler)
  try:
    var line = ""
    while not st[].stop.load(moAcquire):
      var baseUrl, token: string
      withLock st[].gate:
        baseUrl = getSS(st[].baseUrl)
        token = getSS(st[].token)
      # Ctrl-C during a turn cancels the remote turn instead of killing the
      # viewer, so the user keeps watching its winding-down output.
      when defined(posix):
        if viewerSigint.exchange(false, moAcquire):
          stdout.writeLine "\n● cancel requested"
          stdout.flushFile()
          discard rpcPostCancel(baseUrl, token)
          continue
      # Check promotion/disconnect before blocking on stdin (on POSIX use poll
      # so promotion interrupts stdin wait promptly without needing Enter!).
      when defined(posix):
        var pfd = TPollfd(fd: STDIN_FILENO.cint, events: POLLIN)
        let pr = poll(addr pfd, 1.Tnfds, 100.cint)
        if st[].stop.load(moAcquire):
          break
        if pr == 0:
          continue
        if pr < 0:
          if errno == EINTR: continue
          break
        if (pfd.revents and (POLLHUP or POLLERR or POLLNVAL)) != 0 and
            (pfd.revents and POLLIN) == 0:
          break
      if not stdin.readLine(line):
        when defined(posix):
          if viewerSigint.exchange(false, moAcquire):
            stdout.writeLine "\n● cancel requested"
            stdout.flushFile()
            discard rpcPostCancel(baseUrl, token)
            continue
        break
      if st[].stop.load(moAcquire):
        break
      let trimmed = line.strip
      if trimmed in [":q", ":quit", ":exit", ":detach", ":d!"]:
        break
      if trimmed == ":cancel":
        discard rpcPostCancel(baseUrl, token)
        continue
      if st[].waitingAsk.load(moAcquire) and trimmed.toLowerAscii in [
          ":a", ":allow", "allow", ":ad", ":f", ":allow-dir", "allow-dir",
          ":d", ":deny", "deny", ":c", ":cancel", "cancel"]:
        var askId: string
        withLock st[].gate:
          askId = getSS(st[].pendingAskId)
        let ans = trimmed.strip(chars = {':'})
        discard rpcPostReply(baseUrl, token, askId, ans)
        continue
      let r = rpcPostPrompt(baseUrl, token, line)
      if not r.ok:
        stderr.writeLine "3code attach: send failed: " & r.err
      elif r.code != 200:
        stderr.writeLine "3code attach: " & r.body.strip
  finally:
    when defined(posix):
      discard signal(SIGINT, oldSigint)
    let wasPromoted = st[].promoted.load(moAcquire)
    st[].stop.store(true, moRelease)
    var baseUrl, token, finalCid, finalCwd, finalSid: string
    withLock st[].gate:
      baseUrl = getSS(st[].baseUrl)
      token = getSS(st[].token)
      finalCid = getSS(st[].clientId)
      finalCwd = getSS(st[].cwd)
      finalSid = getSS(st[].sessionId)
    rpcUnregisterClient(baseUrl, token, finalCid)
    # Give poller a moment to notice stop (it may be inside a long poll; on
    # promotion or clean disconnect we don't block 25s waiting for poll timeout).
    if wasPromoted:
      execPromoteSelf(finalCwd, finalSid)
      return 1
  0

proc parsePickerChoice*(choice: string; count: int): int =
  ## Parse a 1-based picker selection into a 0-based index; -1 when invalid.
  try:
    let n = parseInt(choice.strip)
    if n >= 1 and n <= count:
      return n - 1
  except ValueError:
    discard
  -1

proc attachUsage(): string =
  "usage: 3code attach [target] [-l|--list] [--no-replay]\n" &
  "  Attach to a running local 3code session (or peer session via orchestrator).\n" &
  "  Short form: `3code a`."

proc attachMain*(args: seq[string]): int =
  var listOnly = false
  var noReplay = false
  var target = ""
  for a in args:
    case a
    of "-h", "--help":
      echo attachUsage()
      return 0
    of "-l", "--list":
      listOnly = true
    of "--no-replay":
      noReplay = true
    else:
      if a.startsWith("-"):
        stderr.writeLine "3code attach: unknown option: " & a
        return ExitUsage
      if target.len > 0:
        stderr.writeLine "3code attach: expected at most one target"
        return ExitUsage
      target = a

  let sessions = discoverAllSessions(excludePid = getCurrentProcessId())
  if listOnly:
    printSessionList(sessions)
    return 0

  let m = matchSession(sessions, target, safeCwd())
  case m.kind
  of smkNone:
    stderr.writeLine "3code attach: no running sessions found"
    return 1
  of smkOne:
    return runAttachViewer(m.session, replayScrollback = not noReplay)
  of smkMultiple:
    printSessionList(m.matches, numbered = true)
    stdout.write &"select [1..{m.matches.len}]: "
    stdout.flushFile()
    var choice = ""
    if not stdin.readLine(choice):
      return 0
    let idx = parsePickerChoice(choice, m.matches.len)
    if idx < 0:
      stderr.writeLine "3code attach: invalid selection"
      return 1
    return runAttachViewer(m.matches[idx], replayScrollback = not noReplay)
