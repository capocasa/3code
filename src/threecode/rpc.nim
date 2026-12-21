## Local HTTP/TSV RPC frontend and interactive RPC host.
##
## Two entry modes share the same hardened plain-text/TSV wire protocol:
##   1. Headless `3code --rpc[=PORT] [--resume[=ID]] [--continue] [--cwd=DIR]`
##   2. Embedded background listener inside interactive `3code` (`startInteractiveRpc`)
##
## Security (safe to run by default for every local session):
##   - Binds loopback `127.0.0.1` only.
##   - Writes `~/.local/share/3code/rpc/<pid>` inside a `0700` dir with `0600`
##     permissions, carrying a per-instance 256-bit random hex bearer token.
##   - Rejects any request carrying an `Origin` header (403, kills browser CSRF)
##     or non-loopback `Host` header (403, kills DNS rebinding).
##   - Requires `Authorization: Bearer <token>` with constant-time comparison
##     on every endpoint (401 otherwise).
##
## Wire format (plain text / TSV; cells escape `\`, `\t`, `\r`, `\n`):
##   GET    /id                   pid cwd model busy version sessionid error
##                                state mode clients
##   GET    /events?after=N       long-poll (<= 25s) TSV rows: seq kind text
##                                optional `&cid=CID` refreshes client liveness
##   GET    /scrollback           TSV rows: role text
##   POST   /prompt               body: prompt text (empty = continue)
##   POST   /cancel               interrupt active turn -> ok | idle
##   POST   /reply                body: ask_id \t answer -> ok | no_pending_ask
##   POST   /clients/register     body: client_kind -> client_id
##   DELETE /clients/<cid>        unregister viewer -> ok
##   POST   /handoff              ?force=1&mode=headless|promote -> ok
##   POST   /session/new?dir=DIR  headless only: reopen session in DIR

import std/[asynchttpserver, asyncdispatch, atomics, exitprocs, httpcore, json,
            locks, os, options, parseopt, strformat, strutils, sysrand, tables,
            times]
when defined(posix):
  import std/posix except SocketHandle
import types, util, session, display, config, library, buildversion,
       api, fatprompt, sandboxcmd, sandbox, cliargs

const
  EventKeep = 2000
  PollBudgetMs = 25_000
  PollSliceMs = 60
  MaxClients = 64
  ClientTtlSecs = 60'i64
  PromptQueueCap = 16

type
  SharedBuf = object
    data: cstring
    len: int

  SharedEventSlot = object
    seqNum: int64
    kind: SharedBuf
    text: SharedBuf

  SharedClientSlot = object
    active: bool
    id: int
    kind: SharedBuf
    lastSeen: int64

  SharedPromptSlot = object
    text: SharedBuf
    isContinue: bool

  SharedEventRing = object
    slots: array[EventKeep, SharedEventSlot]
    head: int
    count: int
    nextSeq: int64

  SharedClientTable = object
    slots: array[MaxClients, SharedClientSlot]
    nextId: int

  SharedBridge = object
    ## Strictly ORC-free cross-thread bridge: every string crossing threads
    ## lives in `allocShared0` buffers guarded by `gate`.
    gate: Lock
    active: Atomic[bool]
    shutdown: Atomic[bool]
    port: Atomic[int]
    busy: Atomic[bool]
    waitingAsk: Atomic[bool]
    retrying: Atomic[bool]
    handoffRequested: Atomic[bool]
    handoffForce: Atomic[bool]
    cancelRequested: Atomic[bool]
    isInteractive: bool
    token: SharedBuf
    cwd: SharedBuf
    model: SharedBuf
    sessionId: SharedBuf
    initError: SharedBuf
    scrollback: SharedBuf
    handoffMode: SharedBuf
    pendingAskId: SharedBuf
    events: SharedEventRing
    clients: SharedClientTable
    prompts: array[PromptQueueCap, SharedPromptSlot]
    promptHead: int
    promptCount: int

  RpcJob = object
    stPtr: ptr RpcStateObj
    textBuf: cstring
    textLen: int

  RpcStateObj = object
    s: AgentSession
    sessionId: string
    initError: string
    model: string
    debug: bool
    cwd: string
    worker: Thread[RpcJob]
    workerStarted: bool
    bridge: ptr SharedBridge

  RpcState = ref RpcStateObj

var
  interactiveBridge: SharedBridge
  interactiveBridgeInited = false
  interactiveThread: Thread[ptr SharedBridge]
  interactiveThreadStarted = false

# ---------- shared-heap buffer helpers ----------

proc freeBuf(b: var SharedBuf) {.gcsafe.} =
  if b.data != nil:
    deallocShared(b.data)
    b.data = nil
    b.len = 0

proc setBuf(b: var SharedBuf; s: string) {.gcsafe.} =
  freeBuf(b)
  if s.len > 0:
    b.data = cast[cstring](allocShared0(s.len + 1))
    copyMem(b.data, unsafeAddr s[0], s.len)
    b.len = s.len

proc getBuf(b: SharedBuf): string {.gcsafe.} =
  if b.len <= 0 or b.data == nil:
    return ""
  result = newString(b.len)
  copyMem(addr result[0], b.data, b.len)

# ---------- security helpers ----------

proc generateHexToken*(numBytes = 32): string =
  ## Generate `numBytes` cryptographically random bytes encoded as lowercase hex.
  var buf = newSeq[byte](numBytes)
  if not urandom(buf):
    raise newException(OSError, "sysrand.urandom failed")
  const hexDigits = "0123456789abcdef"
  result = newStringOfCap(numBytes * 2)
  for b in buf:
    result.add hexDigits[int(b shr 4)]
    result.add hexDigits[int(b and 0x0f)]

func constTimeEq*(a, b: string): bool =
  ## Constant-time byte equality for secret token verification.
  if a.len != b.len:
    return false
  var diff = 0'u8
  for i in 0 ..< a.len:
    diff = diff or (uint8(a[i]) xor uint8(b[i]))
  diff == 0'u8

proc chmodOwnerOnlyDir*(path: string) =
  when defined(posix):
    discard posix.chmod(path.cstring, Mode(0o700))

proc chmodOwnerOnlyFile*(path: string) =
  when defined(posix):
    discard posix.chmod(path.cstring, Mode(0o600))

func isAllowedLoopbackHost*(hostHeader: string): bool =
  let h = hostHeader.strip.toLowerAscii
  if h.len == 0:
    return true
  if h.startsWith("[::1]"):
    let rest = h[5 .. ^1]
    return rest.len == 0 or (rest[0] == ':' and rest.len > 1 and
      rest[1 .. ^1].allCharsInSet(Digits))
  let colon = h.find(':')
  let name = if colon >= 0: h[0 ..< colon] else: h
  if colon >= 0:
    let portPart = h[colon + 1 .. ^1]
    if portPart.len == 0 or not portPart.allCharsInSet(Digits):
      return false
  name in ["127.0.0.1", "localhost"]

proc headerFirst(hdrs: HttpHeaders; key: string): tuple[found: bool, val: string] =
  if hdrs == nil:
    return (false, "")
  if hdrs.hasKey(key):
    return (true, $hdrs[key])
  let low = key.toLowerAscii
  for k, v in hdrs.pairs:
    if k.toLowerAscii == low:
      return (true, v)
  (false, "")

proc checkLocalAuth*(req: Request; expectedToken: string): tuple[ok: bool, code: HttpCode, msg: string] =
  ## Enforce Origin rejection, loopback Host check, and Bearer token auth.
  if headerFirst(req.headers, "origin").found:
    return (false, Http403, "forbidden: origin header\n")
  let hostHdr = headerFirst(req.headers, "host")
  if hostHdr.found and not isAllowedLoopbackHost(hostHdr.val):
    return (false, Http403, "forbidden: host\n")
  if expectedToken.len > 0:
    let authHdr = headerFirst(req.headers, "authorization")
    if not authHdr.found:
      return (false, Http401, "unauthorized\n")
    let raw = authHdr.val.strip
    if not raw.startsWith("Bearer "):
      return (false, Http401, "unauthorized\n")
    let got = raw[7 .. ^1].strip
    if not constTimeEq(got, expectedToken):
      return (false, Http401, "unauthorized\n")
  (true, Http200, "")

# ---------- TSV cell escaping ----------

proc esc*(s: string): string =
  ## TSV text-cell escaping (see module doc). Exported: clients decode
  ## with the mirror-image rule (`rpcclient.unescTsv`).
  s.multiReplace(("\\", "\\\\"), ("\t", "\\t"), ("\r", "\\r"), ("\n", "\\n"))

proc jget(n: JsonNode; key: string): JsonNode =
  let v = n{key}
  if v == nil: newJNull() else: v

proc unpercent(s: string): string =
  const hex = {'0'..'9', 'a'..'f', 'A'..'F'}
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len and s[i + 1] in hex and s[i + 2] in hex:
      result.add chr(fromHex[int](s[i + 1 .. i + 2]))
      inc i, 3
    else:
      result.add s[i]
      inc i

# ---------- shared bridge operations ----------

proc bridgePushEvent(b: ptr SharedBridge; kind, text: string) {.gcsafe.} =
  withLock b[].gate:
    inc b[].events.nextSeq
    let idx =
      if b[].events.count < EventKeep:
        let pos = (b[].events.head + b[].events.count) mod EventKeep
        inc b[].events.count
        pos
      else:
        let pos = b[].events.head
        b[].events.head = (b[].events.head + 1) mod EventKeep
        pos
    b[].events.slots[idx].seqNum = b[].events.nextSeq
    setBuf(b[].events.slots[idx].kind, kind)
    setBuf(b[].events.slots[idx].text, text)

proc bridgeLatestSeq(b: ptr SharedBridge): int64 {.gcsafe.} =
  withLock b[].gate:
    result = b[].events.nextSeq

proc bridgeRowsAfter(b: ptr SharedBridge; after: int64): string {.gcsafe.} =
  withLock b[].gate:
    for offset in 0 ..< b[].events.count:
      let idx = (b[].events.head + offset) mod EventKeep
      let seqNum = b[].events.slots[idx].seqNum
      if seqNum > after:
        let kind = getBuf(b[].events.slots[idx].kind)
        let text = getBuf(b[].events.slots[idx].text)
        result.add $seqNum & "\t" & kind & "\t" & esc(text) & "\n"

proc bridgePruneClientsLocked(b: ptr SharedBridge; nowSec: int64) {.gcsafe.} =
  for i in 0 ..< MaxClients:
    if b[].clients.slots[i].active and
        nowSec - b[].clients.slots[i].lastSeen > ClientTtlSecs:
      b[].clients.slots[i].active = false
      freeBuf(b[].clients.slots[i].kind)

proc bridgeRegisterClient(b: ptr SharedBridge; kind: string): string {.gcsafe.} =
  let nowSec = toUnix(getTime())
  withLock b[].gate:
    bridgePruneClientsLocked(b, nowSec)
    var slotIdx = -1
    var oldestIdx = 0
    var oldestTime = high(int64)
    for i in 0 ..< MaxClients:
      if not b[].clients.slots[i].active:
        slotIdx = i
        break
      if b[].clients.slots[i].lastSeen < oldestTime:
        oldestTime = b[].clients.slots[i].lastSeen
        oldestIdx = i
    if slotIdx < 0:
      slotIdx = oldestIdx
      freeBuf(b[].clients.slots[slotIdx].kind)
    inc b[].clients.nextId
    let cid = b[].clients.nextId
    b[].clients.slots[slotIdx].active = true
    b[].clients.slots[slotIdx].id = cid
    b[].clients.slots[slotIdx].lastSeen = nowSec
    setBuf(b[].clients.slots[slotIdx].kind, if kind.len > 0: kind else: "unknown")
    result = "c" & $cid

proc bridgeTouchClient(b: ptr SharedBridge; cidStr: string) {.gcsafe.} =
  if not cidStr.startsWith("c") or cidStr.len < 2: return
  let cid =
    try: parseInt(cidStr[1 .. ^1])
    except ValueError: return
  let nowSec = toUnix(getTime())
  withLock b[].gate:
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active and b[].clients.slots[i].id == cid:
        b[].clients.slots[i].lastSeen = nowSec
        break

proc bridgeUnregisterClient(b: ptr SharedBridge; cidStr: string) {.gcsafe.} =
  if not cidStr.startsWith("c") or cidStr.len < 2: return
  let cid =
    try: parseInt(cidStr[1 .. ^1])
    except ValueError: return
  withLock b[].gate:
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active and b[].clients.slots[i].id == cid:
        b[].clients.slots[i].active = false
        freeBuf(b[].clients.slots[i].kind)
        break

proc bridgeActiveClientCount(b: ptr SharedBridge): int {.gcsafe.} =
  let nowSec = toUnix(getTime())
  withLock b[].gate:
    bridgePruneClientsLocked(b, nowSec)
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active:
        inc result

proc bridgePickLocalTtyClient(b: ptr SharedBridge): string {.gcsafe.} =
  let nowSec = toUnix(getTime())
  withLock b[].gate:
    bridgePruneClientsLocked(b, nowSec)
    var bestId = -1
    var bestSeen = -1'i64
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active and
          getBuf(b[].clients.slots[i].kind) == "local-tty":
        if b[].clients.slots[i].lastSeen >= bestSeen:
          bestSeen = b[].clients.slots[i].lastSeen
          bestId = b[].clients.slots[i].id
    if bestId > 0:
      result = "c" & $bestId

proc bridgeStateStr(b: ptr SharedBridge; initErr: string): string {.gcsafe.} =
  if initErr.len > 0: "error"
  elif b[].waitingAsk.load(moAcquire): "waiting_ask"
  elif b[].retrying.load(moAcquire): "retrying"
  elif b[].busy.load(moAcquire): "running"
  else: "idle"

proc bridgePushPrompt(b: ptr SharedBridge; text: string; isContinue: bool): bool {.gcsafe.} =
  withLock b[].gate:
    if b[].promptCount >= PromptQueueCap:
      return false
    let pos = (b[].promptHead + b[].promptCount) mod PromptQueueCap
    setBuf(b[].prompts[pos].text, text)
    b[].prompts[pos].isContinue = isContinue
    inc b[].promptCount
    result = true

proc bridgePopPrompt(b: ptr SharedBridge; text: var string; isContinue: var bool): bool {.gcsafe.} =
  withLock b[].gate:
    if b[].promptCount <= 0:
      return false
    let pos = b[].promptHead
    text = getBuf(b[].prompts[pos].text)
    isContinue = b[].prompts[pos].isContinue
    freeBuf(b[].prompts[pos].text)
    b[].promptHead = (b[].promptHead + 1) mod PromptQueueCap
    dec b[].promptCount
    result = true

# ---------- registry ----------

proc rpcDir*(): string = userDataRoot() / "rpc"

proc writeRegistry*(port: int; cwd, sessionId, mode, token: string) =
  let dir = rpcDir()
  createDir(dir)
  chmodOwnerOnlyDir(dir)
  let pid = getCurrentProcessId()
  let dst = dir / $pid
  let tmp = dst & ".tmp." & $pid
  let row = &"{port}\t{pid}\t{esc(cwd)}\t{toUnix(getTime())}\t" &
            &"{esc(sessionId)}\t{esc(mode)}\t{esc(token)}\n"
  writeFile(tmp, row)
  chmodOwnerOnlyFile(tmp)
  moveFile(tmp, dst)
  chmodOwnerOnlyFile(dst)

proc removeRegistry*() {.gcsafe.} =
  let path = rpcDir() / $getCurrentProcessId()
  if fileExists(path):
    try: removeFile(path)
    except OSError: discard

proc sweepStaleRpcEntries*() =
  when defined(posix):
    let dir = rpcDir()
    if not dirExists(dir): return
    for f in walkFiles(dir / "*"):
      let name = f.splitFile.name
      if name.len > 0 and name.allCharsInSet(Digits):
        let pid =
          try: parseInt(name)
          except ValueError: -1
        if pid > 0 and pid != getCurrentProcessId() and
            kill(Pid(pid), 0) == -1 and errno == ESRCH:
          try: removeFile(f)
          except OSError: discard

# ---------- transcript / scrollback helpers ----------

proc removeBlock(text, openTag, closeTag: string): string =
  result = text
  while true:
    let a = result.find(openTag)
    if a < 0: break
    let b = result.find(closeTag, a + openTag.len)
    if b < 0: break
    result = result[0 ..< a] & result[b + closeTag.len .. ^1]

proc replayUserText(content: string): string =
  result = removeBlock(content, "<session_context>", "</session_context>")
  result = removeBlock(result, "<project_notes>", "</project_notes>")
  if result.startsWith("<session_context>"):
    let endNotes = result.rfind("</project_notes>")
    if endNotes >= 0:
      result = result[endNotes + "</project_notes>".len .. ^1]
  result = result.strip

proc formatScrollbackTsv*(messages: JsonNode): string =
  ## Format stored conversation as TSV `role \t text` rows.
  if messages == nil or messages.kind != JArray:
    return ""
  for m in messages:
    let role = jget(m, "role").getStr
    var content = stripCheckpointMarkers(jget(m, "content").getStr("")).strip
    if role == "user": content = replayUserText(content)
    if content.len == 0 or role notin ["user", "assistant"]: continue
    result.add role & "\t" & esc(content) & "\n"

# ---------- ask reply delivery ----------

proc deliverSandboxReply(answerStr: string): bool {.gcsafe.} =
  ## Translate a plain-text RPC reply answer into a `fatprompt` ask-gate decision.
  let a = answerStr.strip.toLowerAscii
  if not askGateArmed():
    return false
  case a
  of "allow", "a", "yes", "y":
    postAskAnswer(saAllow)
    true
  of "allow-dir", "allowdir", "dir", "ad", "f":
    postAskAnswer(saAllowDir)
    true
  of "deny", "d", "no", "n":
    postAskAnswer(saDeny)
    true
  of "cancel", "c", "esc":
    postAskCancel()
    true
  else:
    false

# ---------- HTTP handler (shared by headless & interactive modes) ----------

proc textResp(req: Request; code: HttpCode; body: string): Future[void] {.async, gcsafe.} =
  await req.respond(code, body,
    newHttpHeaders({"Content-Type": "text/plain; charset=utf-8"}))

proc parseQueryParams(rawQuery: string): Table[string, string] =
  result = initTable[string, string]()
  for pair in rawQuery.split('&'):
    if pair.len == 0: continue
    let eq = pair.find('=')
    if eq < 0: result[pair] = ""
    else: result[unpercent(pair[0 ..< eq])] = unpercent(pair[eq + 1 .. ^1])

proc handleBridgeCommon(b: ptr SharedBridge; req: Request; path: string;
                        q: Table[string, string]): Future[bool] {.async, gcsafe.} =
  ## Handle endpoints shared identically by headless and interactive modes.
  ## Returns true when handled.
  case req.reqMethod
  of HttpGet:
    case path
    of "/id":
      var cwd, model, sid, initErr: string
      withLock b[].gate:
        cwd = getBuf(b[].cwd)
        model = getBuf(b[].model)
        sid = getBuf(b[].sessionId)
        initErr = getBuf(b[].initError)
      let busyStr = if b[].busy.load(moAcquire): "1" else: "0"
      let state = bridgeStateStr(b, initErr)
      let mode = if b[].isInteractive: "interactive" else: "headless"
      let nClients = bridgeActiveClientCount(b)
      await textResp(req, Http200,
        &"{getCurrentProcessId()}\t{esc(cwd)}\t{esc(model)}\t{busyStr}\t" &
        &"{buildversion.version()}\t{esc(sid)}\t{esc(initErr)}\t" &
        &"{state}\t{mode}\t{nClients}\n")
      return true
    of "/events":
      let cid = q.getOrDefault("cid", "")
      if cid.len > 0:
        bridgeTouchClient(b, cid)
      if q.getOrDefault("seq", "") == "1":
        await textResp(req, Http200, $bridgeLatestSeq(b) & "\n")
        return true
      var after = 0'i64
      try:
        if q.getOrDefault("after", "") == "now":
          after = bridgeLatestSeq(b)
        else:
          after = parseBiggestInt(q.getOrDefault("after", "0"))
      except ValueError: discard
      let deadline = getTime() + initDuration(milliseconds = PollBudgetMs)
      while true:
        let rows = bridgeRowsAfter(b, after)
        if rows.len > 0 or getTime() >= deadline or b[].shutdown.load(moAcquire):
          await textResp(req, Http200, rows)
          break
        await sleepAsync(PollSliceMs)
      return true
    else:
      return false
  of HttpPost:
    if path == "/clients/register":
      let kind = req.body.strip
      let cid = bridgeRegisterClient(b, kind)
      await textResp(req, Http200, cid & "\n")
      return true
    elif path == "/reply":
      let raw = req.body.strip(chars = {'\r', '\n'})
      let tab = raw.find('\t')
      let askId = if tab >= 0: raw[0 ..< tab] else: ""
      let ans = if tab >= 0: raw[tab + 1 .. ^1] else: raw
      if ans.len == 0:
        await textResp(req, Http400, "error: empty reply\n")
        return true
      let delivered = deliverSandboxReply(ans)
      if delivered:
        bridgePushEvent(b, "ask_resolved", askId & "\t" & ans)
        b[].waitingAsk.store(false, moRelease)
        await textResp(req, Http200, "ok\n")
      else:
        await textResp(req, Http404, "no_pending_ask\n")
      return true
    elif path == "/handoff":
      let force = q.getOrDefault("force", "") in ["1", "true", "yes"]
      let mode = q.getOrDefault("mode", "")
      withLock b[].gate:
        setBuf(b[].handoffMode, mode)
      b[].handoffForce.store(force, moRelease)
      b[].handoffRequested.store(true, moRelease)
      if force and b[].isInteractive and b[].busy.load(moAcquire):
        # Forced handoff interrupts the running turn now; the controller
        # sees the pending handoff once the turn unwinds.
        requestTurnInterrupt("rpc-handoff")
      await textResp(req, Http200, "ok\n")
      return true
    return false
  of HttpDelete:
    if path.startsWith("/clients/"):
      let cid = unpercent(path[9 .. ^1])
      bridgeUnregisterClient(b, cid)
      await textResp(req, Http200, "ok\n")
      return true
    return false
  else:
    return false

# ---------- Interactive embedded RPC host ----------

proc interactiveServerThread(b: ptr SharedBridge) {.thread.} =
  {.cast(gcsafe).}:
    let server = newAsyncHttpServer()
    try:
      server.listen(Port(0), "127.0.0.1")
    except CatchableError:
      b[].port.store(-1, moRelease)
      return
    let bound = server.getPort().int
    b[].port.store(bound, moRelease)
    b[].active.store(true, moRelease)

    proc handleInteractive(req: Request): Future[void] {.async, gcsafe.} =
      var expectedTok: string
      withLock b[].gate:
        expectedTok = getBuf(b[].token)
      let auth = checkLocalAuth(req, expectedTok)
      if not auth.ok:
        await textResp(req, auth.code, auth.msg)
        return
      let path = req.url.path.toLowerAscii
      let q = parseQueryParams(req.url.query)
      if await handleBridgeCommon(b, req, path, q):
        return
      case req.reqMethod
      of HttpGet:
        if path == "/scrollback":
          var snap: string
          withLock b[].gate:
            snap = getBuf(b[].scrollback)
          await textResp(req, Http200, snap)
        else:
          await textResp(req, Http404, "no such endpoint\n")
      of HttpPost:
        case path
        of "/prompt":
          let body = req.body.strip
          if b[].busy.load(moAcquire):
            await textResp(req, Http409, "busy\n")
          elif body.len == 0 and not allowEmptyPromptEnabled:
            await textResp(req, Http400, "error: empty prompt\n")
          elif bridgePushPrompt(b, body, body.len == 0):
            await textResp(req, Http200, "started\n")
          else:
            await textResp(req, Http409, "queue full\n")
        of "/cancel":
          if b[].busy.load(moAcquire):
            b[].cancelRequested.store(true, moRelease)
            requestTurnInterrupt("rpc-cancel")
            await textResp(req, Http200, "ok\n")
          else:
            await textResp(req, Http200, "idle\n")
        of "/session/new":
          await textResp(req, Http409, "error: interactive session cannot switch dir\n")
        else:
          await textResp(req, Http404, "no such endpoint\n")
      else:
        await textResp(req, Http405, "method not allowed\n")

    proc acceptLoop() {.async, gcsafe.} =
      while not b[].shutdown.load(moAcquire):
        try:
          if server.shouldAcceptRequest():
            let f = server.acceptRequest(handleInteractive)
            while not f.finished:
              if b[].shutdown.load(moAcquire): break
              await sleepAsync(25)
            if b[].shutdown.load(moAcquire): break
            await f
          else:
            await sleepAsync(25)
        except CatchableError:
          if b[].shutdown.load(moAcquire):
            break
          await sleepAsync(25)
      try: server.close()
      except CatchableError: discard

    try:
      waitFor acceptLoop()
    except CatchableError:
      discard
    b[].active.store(false, moRelease)

proc ensureInteractiveBridgeInit() =
  if not interactiveBridgeInited:
    initLock(interactiveBridge.gate)
    interactiveBridgeInited = true

proc startInteractiveRpc*(cwd, model, sessionId: string;
                          scrollbackTsv = ""): int =
  ## Start the hardened loopback RPC listener thread for an interactive CLI
  ## session. Returns the bound port, or 0 if startup failed.
  ensureInteractiveBridgeInit()
  if interactiveBridge.active.load(moAcquire):
    return interactiveBridge.port.load(moAcquire)
  sweepStaleRpcEntries()
  let tok = generateHexToken(32)
  interactiveBridge.isInteractive = true
  interactiveBridge.shutdown.store(false, moRelease)
  interactiveBridge.port.store(0, moRelease)
  interactiveBridge.busy.store(false, moRelease)
  interactiveBridge.waitingAsk.store(false, moRelease)
  interactiveBridge.retrying.store(false, moRelease)
  interactiveBridge.handoffRequested.store(false, moRelease)
  interactiveBridge.handoffForce.store(false, moRelease)
  interactiveBridge.cancelRequested.store(false, moRelease)
  withLock interactiveBridge.gate:
    setBuf(interactiveBridge.token, tok)
    setBuf(interactiveBridge.cwd, cwd)
    setBuf(interactiveBridge.model, model)
    setBuf(interactiveBridge.sessionId, sessionId)
    setBuf(interactiveBridge.initError, "")
    setBuf(interactiveBridge.scrollback, scrollbackTsv)
  createThread(interactiveThread, interactiveServerThread, addr interactiveBridge)
  interactiveThreadStarted = true
  # Wait up to 2s for the server thread to bind.
  for _ in 0 ..< 200:
    let p = interactiveBridge.port.load(moAcquire)
    if p != 0:
      if p > 0:
        writeRegistry(p, cwd, sessionId, "interactive", tok)
        addExitProc(proc() {.noconv.} =
          try: removeRegistry()
          except CatchableError: discard)
        return p
      return 0
    sleep 10
  0

proc stopInteractiveRpc*() =
  if not interactiveBridgeInited: return
  interactiveBridge.shutdown.store(true, moRelease)
  if interactiveThreadStarted:
    try: joinThread(interactiveThread)
    except CatchableError: discard
    interactiveThreadStarted = false
  removeRegistry()

proc interactiveRpcPort*(): int =
  if not interactiveBridgeInited: return 0
  let p = interactiveBridge.port.load(moAcquire)
  if p > 0: p else: 0

proc interactiveRpcToken*(): string =
  if not interactiveBridgeInited: return ""
  withLock interactiveBridge.gate:
    result = getBuf(interactiveBridge.token)

proc interactiveRpcUpdateMeta*(cwd, model, sessionId: string;
                               busy, waitingAsk, retrying: bool;
                               scrollbackTsv = "";
                               updateScrollback = false) =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  interactiveBridge.busy.store(busy, moRelease)
  interactiveBridge.waitingAsk.store(waitingAsk, moRelease)
  interactiveBridge.retrying.store(retrying, moRelease)
  var tok: string
  var sidChanged = false
  withLock interactiveBridge.gate:
    if getBuf(interactiveBridge.sessionId) != sessionId:
      sidChanged = true
    setBuf(interactiveBridge.cwd, cwd)
    setBuf(interactiveBridge.model, model)
    setBuf(interactiveBridge.sessionId, sessionId)
    if updateScrollback:
      setBuf(interactiveBridge.scrollback, scrollbackTsv)
    tok = getBuf(interactiveBridge.token)
  if sidChanged:
    let p = interactiveBridge.port.load(moAcquire)
    if p > 0:
      try: writeRegistry(p, cwd, sessionId, "interactive", tok)
      except CatchableError: discard

proc interactiveRpcPushEvent*(kind, text: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
      return
    bridgePushEvent(addr interactiveBridge, kind, text)

proc interactiveRpcPopPrompt*(text: var string; isContinue: var bool): bool =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return false
  bridgePopPrompt(addr interactiveBridge, text, isContinue)

proc interactiveRpcRequestHandoff*(force: bool; mode = "") =
  ## Ask the interactive controller to detach (from a typed `:detach` or the
  ## command hook). Safe to call from the input thread: atomics + locked
  ## shared buffer only.
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  withLock interactiveBridge.gate:
    setBuf(interactiveBridge.handoffMode, mode)
  interactiveBridge.handoffForce.store(force, moRelease)
  interactiveBridge.handoffRequested.store(true, moRelease)

proc interactiveRpcHandoffPending*(): bool =
  if not interactiveBridgeInited: return false
  interactiveBridge.handoffRequested.load(moAcquire)

proc interactiveRpcConsumeHandoff*(force: var bool; mode: var string): bool =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return false
  if not interactiveBridge.handoffRequested.exchange(false, moAcquire):
    return false
  force = interactiveBridge.handoffForce.load(moAcquire)
  withLock interactiveBridge.gate:
    mode = getBuf(interactiveBridge.handoffMode)
  true

proc interactiveRpcPickLocalTtyClient*(): string =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return ""
  bridgePickLocalTtyClient(addr interactiveBridge)

proc interactiveRpcActiveClients*(): int =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return 0
  bridgeActiveClientCount(addr interactiveBridge)

proc interactiveRpcSetWaitingAsk*(v: bool) =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  interactiveBridge.waitingAsk.store(v, moRelease)

proc interactiveRpcAskResolved*(gen: int) =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  if interactiveBridge.waitingAsk.exchange(false, moAcquire):
    bridgePushEvent(addr interactiveBridge, "ask_resolved",
                    $gen & "\tresolved")

proc interactiveRpcEmitHandoff*(sessionId: string; promoteClientId = "") =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  if promoteClientId.len > 0:
    bridgePushEvent(addr interactiveBridge, "promote",
                    promoteClientId & "\t" & sessionId)
  bridgePushEvent(addr interactiveBridge, "handoff", sessionId)

# ---------- Headless `3code --rpc` frontend ----------

var
  headlessBridge: SharedBridge
  headlessBoundPort = 0
  headlessToken = ""

proc syncHeadlessMeta(st: RpcState) =
  let model = if st.s != nil: st.s.profile.model else: st.model
  let scroll = if st.s != nil: formatScrollbackTsv(st.s.messages) else: ""
  withLock st.bridge[].gate:
    setBuf(st.bridge[].cwd, st.cwd)
    setBuf(st.bridge[].model, model)
    setBuf(st.bridge[].sessionId, st.sessionId)
    setBuf(st.bridge[].initError, st.initError)
    setBuf(st.bridge[].scrollback, scroll)

proc openSession(st: RpcState; dir: string;
                 resume = false; resumeId = "") =
  if st.workerStarted:
    joinThread(st.worker)
    st.workerStarted = false
  let old = st.s
  st.s = nil
  st.sessionId = ""
  let wanted = if dir.len > 0: dir else: safeCwd()
  try:
    if old != nil: old.close()
    st.s = initAgentSession(AgentOptions(
      cwd: dir, model: st.model, debug: st.debug,
      resume: resume, resumeId: resumeId))
  except CatchableError as e:
    st.initError = e.msg
    st.cwd = wanted
    syncHeadlessMeta(st)
    raise
  st.initError = ""
  st.sessionId = sessionIdFromPath(st.s.state.savePath)
  st.cwd = wanted
  syncHeadlessMeta(st)

proc runRpcTurn(job: RpcJob) =
  let st = job.stPtr
  let b = st[].bridge
  var promptText = ""
  if job.textLen > 0 and job.textBuf != nil:
    promptText = newString(job.textLen)
    copyMem(addr promptText[0], job.textBuf, job.textLen)
  if job.textBuf != nil:
    deallocShared(job.textBuf)
  if promptText.strip.len > 0:
    bridgePushEvent(b, "user", promptText)
  let sPtr = addr st[].s[]
  sPtr[].onEvent = proc(ev: AgentEvent) =
    case ev.kind
    of aevDelta:
      b[].retrying.store(false, moRelease)
      bridgePushEvent(b, "delta", ev.text)
    of aevReasoning:
      bridgePushEvent(b, "reasoning", ev.text)
    of aevTool:
      if ev.text.startsWith("● ") or ev.text.startsWith("❯ ") or
          isEmptyReplyMsg(ev.text):
        return
      if ev.text.startsWith("» ") or ev.text.startsWith("⚑ "):
        bridgePushEvent(b, "notice", ev.text)
        return
      bridgePushEvent(b, "tool", ev.text)
    of aevDone:
      let window = sPtr[].profile.params.contextWindow
      let w = if window.isSome: $window.get else: "-"
      bridgePushEvent(b, "usage", &"prompt={ev.usage.promptTokens} " &
                        &"completion={ev.usage.completionTokens} " &
                        &"window={w} elapsed={ev.elapsed}")
    of aevRetry:
      b[].retrying.store(true, moRelease)
      bridgePushEvent(b, "retry", ev.text)
    of aevNotice:
      bridgePushEvent(b, "notice", ev.text)
    of aevError:
      bridgePushEvent(b, "error", ev.text)
  try:
    discard promptPtr(sPtr, promptText)
    bridgePushEvent(b, "end", "end_turn")
  except AgentError as e:
    if isInterruptedMsg(e.msg):
      bridgePushEvent(b, "end", "cancelled")
    else:
      bridgePushEvent(b, "error", e.msg)
      bridgePushEvent(b, "end", "error")
  except CatchableError as e:
    bridgePushEvent(b, "error", e.msg)
    bridgePushEvent(b, "end", "error")
  finally:
    sPtr[].onEvent = nil
    b[].retrying.store(false, moRelease)
    # Refresh committed scrollback snapshot before releasing busy.
    let scroll = formatScrollbackTsv(sPtr[].messages)
    withLock b[].gate:
      setBuf(b[].scrollback, scroll)
    b[].busy.store(false, moRelease)

proc rpcTurnThread(job: RpcJob) {.thread.} =
  {.cast(gcsafe).}:
    runRpcTurn(job)

proc startTurn(st: RpcState; text: string): bool =
  if st.bridge[].busy.exchange(true): return false
  if st.workerStarted:
    joinThread(st.worker)
    st.workerStarted = false
  var buf: cstring = nil
  if text.len > 0:
    buf = cast[cstring](allocShared0(text.len + 1))
    copyMem(buf, unsafeAddr text[0], text.len)
  try:
    createThread(st.worker, rpcTurnThread,
                 RpcJob(stPtr: addr st[], textBuf: buf, textLen: text.len))
  except CatchableError:
    if buf != nil: deallocShared(buf)
    st.bridge[].busy.store(false, moRelease)
    raise
  st.workerStarted = true
  true

proc handleHeadless(st: RpcState; req: Request): Future[void] {.async, gcsafe.} =
  let b = st.bridge
  var expectedTok: string
  withLock b[].gate:
    expectedTok = getBuf(b[].token)
  let auth = checkLocalAuth(req, expectedTok)
  if not auth.ok:
    await textResp(req, auth.code, auth.msg)
    return
  let path = req.url.path.toLowerAscii
  let q = parseQueryParams(req.url.query)
  if await handleBridgeCommon(b, req, path, q):
    if path == "/handoff" and b[].handoffRequested.load(moAcquire):
      # If forced while busy, interrupt active turn so handoff completes fast.
      if b[].handoffForce.load(moAcquire) and st.s != nil and b[].busy.load(moAcquire):
        st.s.interrupt()
    return
  case req.reqMethod
  of HttpGet:
    if path == "/scrollback":
      if b[].busy.load(moAcquire):
        await textResp(req, Http409, "busy\n")
      else:
        var snap: string
        withLock b[].gate:
          snap = getBuf(b[].scrollback)
        await textResp(req, Http200, snap)
    else:
      await textResp(req, Http404, "no such endpoint\n")
  of HttpPost:
    case path
    of "/prompt":
      let body = req.body.strip
      if st.s == nil:
        await textResp(req, Http500, "error: " & st.initError & "\n")
      elif body.len == 0 and not allowEmptyPromptEnabled:
        await textResp(req, Http400, "error: empty prompt\n")
      elif b[].busy.load(moAcquire):
        await textResp(req, Http409, "busy\n")
      else:
        try:
          if startTurn(st, body):
            await textResp(req, Http200, "started\n")
          else:
            await textResp(req, Http409, "busy\n")
        except CatchableError as e:
          await textResp(req, Http500, "error: " & e.msg & "\n")
    of "/cancel":
      if st.s != nil and b[].busy.load(moAcquire):
        st.s.interrupt()
        await textResp(req, Http200, "ok\n")
      else:
        await textResp(req, Http200, "idle\n")
    of "/session/new":
      if b[].busy.load(moAcquire):
        await textResp(req, Http409, "busy\n")
      else:
        let dir = unpercent(q.getOrDefault("dir", ""))
        try:
          {.cast(gcsafe).}:
            openSession(st, dir)
            writeRegistry(headlessBoundPort, st.cwd, st.sessionId, "headless",
                          expectedTok)
          await textResp(req, Http200, st.sessionId & "\n")
        except CatchableError as e:
          try:
            {.cast(gcsafe).}:
              writeRegistry(headlessBoundPort, st.cwd, "", "headless",
                            expectedTok)
          except CatchableError: discard
          await textResp(req, Http500, "error: " & e.msg & "\n")
    else:
      await textResp(req, Http404, "no such endpoint\n")
  else:
    await textResp(req, Http405, "method not allowed\n")

proc rpcMain*(args: seq[string]): int =
  ## `3code --rpc[=PORT] [--resume[=ID]] [--continue] [--cwd=DIR]` entry.
  var port = 0
  var model = ""
  var debug = false
  var resume = false
  var resumeId = ""
  var doContinue = false
  var targetCwd = ""
  var rest: seq[string]
  if args.len > 0:
    if args[0] == "--rpc":
      rest = args[1 .. ^1]
    elif args[0].startsWith("--rpc="):
      try: port = parseInt(args[0][6 .. ^1])
      except ValueError:
        stderr.writeLine "3code --rpc: bad port: " & args[0][6 .. ^1]
        return 2
      rest = args[1 .. ^1]
    else:
      rest = args
  if rest.len > 0:
    var configs: seq[string]
    var configClear = false
    var pending = ""
    var p = initOptParser(expandShortClusters(rest, {'m', 'r', 'c', 'C'},
                                              {'x'}),
      shortNoVal = {'x'},
      longNoVal = @["debug", "experimental", "continue"])
    for kind, key, val in p.getopt():
      case kind
      of cmdLongOption, cmdShortOption:
        case key
        of "model", "m":
          if val != "": model = val
          else: pending = "model"
        of "resume", "r":
          resume = true
          if val != "": resumeId = val
          else: pending = "resume"
        of "continue":
          doContinue = true
        of "cwd":
          if val != "": targetCwd = val
          else: pending = "cwd"
        of "config", "c":
          if val != "": configs.add val
          else: pending = "config"
        of "config-clear", "C":
          configClear = true
          configs = @[]
          if val != "": configs.add val
          else: pending = "config-clear"
        of "debug": debug = true
        of "experimental": types.experimentalEnabled = true
        else:
          stderr.writeLine "3code --rpc: unknown option: " & key
          return 2
      of cmdArgument:
        case pending
        of "model": model = key; pending = ""
        of "resume": resumeId = key; pending = ""
        of "cwd": targetCwd = key; pending = ""
        of "config": configs.add key; pending = ""
        of "config-clear":
          configClear = true
          configs = @[key]
          pending = ""
        else:
          stderr.writeLine "3code --rpc: unexpected argument: " & key
          return 2
      of cmdEnd: discard
    if pending in ["config", "model", "cwd"]:
      stderr.writeLine "3code --rpc: option --" & pending & " requires a value"
      return 2
    configLayers = configs
    configCleared = configClear

  if targetCwd.len > 0:
    try: setCurrentDir(targetCwd)
    except OSError as e:
      stderr.writeLine "3code --rpc: cannot chdir to " & targetCwd & ": " & e.msg
      return 1

  requireLiveCwd()
  initLock(headlessBridge.gate)
  headlessBridge.isInteractive = false
  headlessBridge.shutdown.store(false, moRelease)
  headlessBridge.busy.store(false, moRelease)
  headlessBridge.waitingAsk.store(false, moRelease)
  headlessBridge.retrying.store(false, moRelease)
  headlessBridge.handoffRequested.store(false, moRelease)
  headlessBridge.handoffForce.store(false, moRelease)
  headlessToken = generateHexToken(32)
  withLock headlessBridge.gate:
    setBuf(headlessBridge.token, headlessToken)

  let st = RpcState(model: model, debug: debug, bridge: addr headlessBridge)
  try:
    openSession(st, targetCwd, resume = resume, resumeId = resumeId)
  except AgentError as e:
    st.initError = e.msg
    syncHeadlessMeta(st)
  if st.cwd.len == 0:
    st.cwd = safeCwd()
    syncHeadlessMeta(st)
  if st.s != nil and st.s.state.savePath.len > 0:
    let sidecarPath = st.s.state.savePath & ".handoff"
    if fileExists(sidecarPath):
      var scContinue = false
      var scRateUntil = 0'i64
      var scGrants: seq[string]
      try:
        for line in readFile(sidecarPath).splitLines():
          let eq = line.find('=')
          if eq <= 0: continue
          let k = line[0 ..< eq].strip
          let v = line[eq + 1 .. ^1].strip
          case k
          of "continue_turn": scContinue = v in ["1", "true"]
          of "rate_limit_until":
            try: scRateUntil = parseBiggestInt(v)
            except ValueError: discard
          of "grant":
            if v.len > 0:
              var dec = newStringOfCap(v.len)
              var i = 0
              while i < v.len:
                if v[i] == '\\' and i + 1 < v.len:
                  case v[i + 1]
                  of '\\': dec.add '\\'
                  of 't': dec.add '\t'
                  of 'r': dec.add '\r'
                  of 'n': dec.add '\n'
                  else:
                    dec.add '\\'
                    dec.add v[i + 1]
                  inc i, 2
                else:
                  dec.add v[i]
                  inc i
              scGrants.add dec
          else: discard
      except CatchableError: discard
      finally:
        try: removeFile(sidecarPath)
        except OSError: discard
      if scContinue:
        doContinue = true
      if scRateUntil > 0:
        api.restoreRateLimitDeadline(scRateUntil)
      for g in scGrants:
        discard sandbox.applySessionGrantRule(g)

  sweepStaleRpcEntries()
  let server = newAsyncHttpServer()
  try:
    server.listen(Port(port), "127.0.0.1")
  except OSError as e:
    stderr.writeLine &"3code --rpc: cannot bind 127.0.0.1:{port}: {e.msg}"
    return 1
  headlessBoundPort = server.getPort().int
  writeRegistry(headlessBoundPort, st.cwd, st.sessionId, "headless",
                headlessToken)
  addExitProc(proc() {.noconv.} =
    try: removeRegistry()
    except CatchableError: discard)
  echo &"3code rpc listening on 127.0.0.1:{headlessBoundPort} " &
       &"cwd={safeCwd()}" &
       (if st.s == nil: " (no session: " & st.initError & ")" else: "")
  stdout.flushFile()

  if doContinue and st.s != nil and st.s.messages.len > 1:
    try: discard startTurn(st, "")
    except CatchableError: discard

  proc cb(req: Request) {.async, gcsafe.} = await handleHeadless(st, req)
  proc acceptLoop() {.async, gcsafe.} =
    var handoffDeadline = 0.0
    var handoffEmitted = false
    while true:
      if headlessBridge.handoffRequested.load(moAcquire) and
          not headlessBridge.busy.load(moAcquire):
        if not handoffEmitted:
          bridgePushEvent(addr headlessBridge, "handoff", st.sessionId)
          handoffEmitted = true
          handoffDeadline = epochTime() + 0.25
        elif epochTime() >= handoffDeadline:
          try: server.close()
          except CatchableError: discard
          break
      try:
        if server.shouldAcceptRequest():
          # Accept without blocking past a pending handoff: the accept
          # future keeps running on the event loop while we poll the flag,
          # so an idle listener still exits promptly with no new request.
          let f = server.acceptRequest(cb)
          while not f.finished:
            if handoffEmitted and epochTime() >= handoffDeadline:
              break
            if not handoffEmitted and
                headlessBridge.handoffRequested.load(moAcquire) and
                not headlessBridge.busy.load(moAcquire):
              bridgePushEvent(addr headlessBridge, "handoff", st.sessionId)
              handoffEmitted = true
              handoffDeadline = epochTime() + 0.25
            await sleepAsync(25)
          if handoffEmitted and epochTime() >= handoffDeadline:
            try: server.close()
            except CatchableError: discard
            break
          await f
        else:
          await sleepAsync(25)
      except CatchableError:
        await sleepAsync(25)
  waitFor acceptLoop()
  if st.workerStarted:
    joinThread(st.worker)
    st.workerStarted = false
  if st.s != nil:
    try: st.s.close()
    except CatchableError: discard
    st.s = nil
  removeRegistry()
  0
