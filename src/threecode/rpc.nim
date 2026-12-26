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
##   GET    /capabilities         key/value contract, caps and limits document
##   GET    /session/summary      key/value live summary (incarnation,
##                                first_prompt, activity, pending asks)
##   GET    /events?after=N       long-poll (<= 25s) TSV rows: seq kind text
##                                optional `&cid=CID` refreshes client liveness
##                                v2 semantic rows ride as `row` / `row_delta`
##                                kinds beside the v1 kinds (docs/remote-frontend.md §9)
##                                `?ext=2&after=&inc=` adds cursor_v2: 409
##                                `expired_cursor` on an evicted gap, 409
##                                `stale_target` on a wrong incarnation or a
##                                cursor ahead of the watermark, 400
##                                `invalid_input` for a malformed cursor
##                                (docs/remote-frontend.md §5.3)
##   GET    /scrollback           frozen v1 shape for `attach.nim` (`role \t text`);
##                                never extended — v2 clients use `/snapshot`
##   GET    /snapshot             one consistent point: bounded row history,
##                                in-flight partial text, state, outstanding
##                                interactions, incarnation and watermark
##                                (docs/remote-frontend.md §7)
##   POST   /prompt               body: prompt text (empty = continue)
##   POST   /cancel               interrupt active turn -> ok | idle
##   POST   /reply                body: ask_id \t answer -> ok | no_pending_ask
##   POST   /clients/register     body: client_kind -> client_id
##   DELETE /clients/<cid>        unregister viewer -> ok
##   POST   /handoff              ?force=1&mode=headless|promote -> ok
##   POST   /session/new?dir=DIR  headless only: reopen session in DIR

import std/[asynchttpserver, asyncdispatch, atomics, exitprocs, httpcore, json,
            locks, os, options, parseopt, re, strformat, strutils, sysrand,
            tables, times]
when defined(posix):
  import std/posix except SocketHandle
import types, util, prompts, session, display, config, library, buildversion,
       api, fatprompt, minline, sandboxcmd, sandbox, turns, ui, cliargs
from unicode import runeLen

const
  EventKeep* = 2000
  PollBudgetMs* = 25_000
  PollSliceMs = 60
  MaxClients* = 64
  ClientTtlSecs* = 60'i64
  PromptQueueCap* = 16
  OpDedupCap* = 128
  OpDedupWindowSecs* = 300
  RemoteContractVersion* = 2
  ## Integer the phone compares against its minimum. Absent on the wire is 0,
  ## which is every session binary from before this field existed.
  OrchVersion* = 1
  FirstPromptMaxBytes = 512
  SnapshotRowKeep* = 2000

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
    op: SharedBuf          ## v2 op id, kept so a dropped queue entry can be rejected by op
    isContinue: bool
    literal: bool         ## deliver as a literal prompt, never a command
    modal: bool           ## remote ckModal command: run through interactions

  SharedOpSlot = object
    ## One bounded `POST /prompt?ext=2&op=` dedup record: the ack fields for
    ## an accepted submission, or the stored rejection body for a rejected
    ## one. Recording is first-write-wins for the lifetime of the window.
    used: bool
    op: SharedBuf
    accepted: bool
    status: int
    queuePos: int
    turn: int64
    seq: int64
    body: SharedBuf
    ts: int64

  SharedEventRing = object
    slots: array[EventKeep, SharedEventSlot]
    head: int
    count: int
    nextSeq: int64

  SharedRowSlot = object
    ## One visible history row (`GET /snapshot`, contract §7.1): the record
    ## is kept in the same critical section as the `row` / `row_delta` event
    ## that carries it, so a snapshot at any boundary publishes exactly what
    ## the event stream has already assigned a `seq` to.
    used: bool
    rowId: SharedBuf
    family: SharedBuf
    state: SharedBuf
    text: SharedBuf
    opt: SharedBuf        ## inner-escaped `key=value` cells, fixed order
    updatedSeq: int64

  SharedRowRing = object
    slots: array[SnapshotRowKeep, SharedRowSlot]
    head: int
    count: int
    dropped: bool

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
    terminateRequested: Atomic[bool]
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
    pendingAskText: SharedBuf
    pendingAskOp: SharedBuf
    pendingAskTarget: SharedBuf
    pendingAskScope: SharedBuf
    pendingAskWideScope: SharedBuf
    pendingAskGen: int
    pendingAskWideOffered: bool
    pendingAskReadOnly: bool
    # Generic structured interaction (choice/confirm/text): one outstanding
    # at a time, answered from either frontend (terminal input or HTTP).
    cmdActive: Atomic[bool]
    cmdIid: SharedBuf
    cmdKind: SharedBuf
    cmdPrompt: SharedBuf
    cmdDefault: SharedBuf
    cmdRequired: bool
    cmdCommand: SharedBuf
    cmdMaxLen: int
    cmdMultiline: bool
    cmdYesLabel: SharedBuf
    cmdNoLabel: SharedBuf
    cmdValidate: SharedBuf
    cmdLastError: SharedBuf
    cmdOptions: SharedBuf   ## escaped opt_id/opt_label cells, TAB-joined
    cmdRowId: SharedBuf
    cmdResIid: SharedBuf
    cmdResOutcome: SharedBuf
    cmdResAnswer: SharedBuf
    cmdResBy: SharedBuf
    incarnation: SharedBuf
    lastState: SharedBuf
    firstPrompt: SharedBuf
    firstPromptTruncated: Atomic[bool]
    lastActivitySeq: int64
    lastActivityTs: int64
    events: SharedEventRing
    rows: SharedRowRing
    clients: SharedClientTable
    prompts: array[PromptQueueCap, SharedPromptSlot]
    promptHead: int
    promptCount: int
    ops: array[OpDedupCap, SharedOpSlot]
    turn: int64
    turnStartedMs: int64
    lastTurnElapsedMs: int64
    nextRowId: int64
    nextCallId: int64
    openAssistantRow: SharedBuf
    openAssistantText: SharedBuf
    openReasoningRow: SharedBuf
    openReasoningText: SharedBuf
    openAskRow: SharedBuf
    openAskIid: SharedBuf
    openCallModelId: SharedBuf
    openCallId: SharedBuf
    askIidSeed: uint64
    askIidCounter: uint64
    lastAskIid: SharedBuf
    lastAskOutcome: SharedBuf

  RpcJob = object
    stPtr: ptr RpcStateObj
    textBuf: cstring
    textLen: int
    workerCommand: bool

  RpcStateObj = object
    s: AgentSession
    sessionId: string
    initError: string
    model: string
    debug: bool
    experimental: bool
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

proc bridgePushEvent(b: ptr SharedBridge; kind, text: string) {.gcsafe.}
  ## The implementation lives with the semantic row publisher below, which
  ## needs the transcript helpers; every caller here only needs the name.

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

proc bridgeCursorCheck(b: ptr SharedBridge; after: int64):
    tuple[ok: bool, code: HttpCode, body: string] {.gcsafe.} =
  ## Validate a v2 cursor against the retained ring under one lock hold
  ## (docs/remote-frontend.md §5.3 rules 3 and 4). `after` is the last seq the
  ## client applied; the ring keeps a contiguous suffix so the smallest seq
  ## still retained is `watermark - count + 1`.
  withLock b[].gate:
    let watermark = b[].events.nextSeq
    let count = b[].events.count
    let oldest = if count > 0: watermark - count + 1 else: watermark + 1
    if after > watermark:
      result = (false, Http409,
        &"error\tstale_target\tmessage=cursor ahead\treason=cursor_ahead\t" &
        &"current_watermark={watermark}\n")
    elif after + 1 < oldest and after < watermark:
      result = (false, Http409,
        &"error\texpired_cursor\tmessage=cursor expired\t" &
        &"oldest_seq={oldest}\tlatest_seq={watermark}\n")
    else:
      result = (true, Http200, "")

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

proc bridgePromptPushLocked(b: ptr SharedBridge; text: string;
                            isContinue, literal, modal: bool;
                            queuePos: var int; op = ""): bool {.gcsafe.} =
  ## Push one hand-off entry under `b[].gate` and report the v2 `queue_pos`:
  ## 0 when it will be picked up immediately (idle, empty queue), otherwise
  ## its 1-based position behind the active turn / already queued entries.
  if b[].promptCount >= PromptQueueCap:
    return false
  let wasBusy = b[].busy.load(moAcquire)
  let preCount = b[].promptCount
  let pos = (b[].promptHead + b[].promptCount) mod PromptQueueCap
  setBuf(b[].prompts[pos].text, text)
  setBuf(b[].prompts[pos].op, op)
  b[].prompts[pos].isContinue = isContinue
  b[].prompts[pos].literal = literal
  b[].prompts[pos].modal = modal
  inc b[].promptCount
  queuePos = if not wasBusy and preCount == 0: 0 else: preCount + 1
  result = true

proc bridgePopPrompt(b: ptr SharedBridge; text: var string;
                     isContinue: var bool; literal: var bool;
                     modal: var bool): bool {.gcsafe.} =
  withLock b[].gate:
    if b[].promptCount <= 0:
      return false
    let pos = b[].promptHead
    text = getBuf(b[].prompts[pos].text)
    isContinue = b[].prompts[pos].isContinue
    literal = b[].prompts[pos].literal
    modal = b[].prompts[pos].modal
    b[].prompts[pos].literal = false
    b[].prompts[pos].modal = false
    freeBuf(b[].prompts[pos].text)
    freeBuf(b[].prompts[pos].op)
    b[].promptHead = (b[].promptHead + 1) mod PromptQueueCap
    dec b[].promptCount
    result = true

# ---------- input operation dedup (`POST /prompt?ext=2&op=`) ----------

proc opDedupPurgeLocked(b: ptr SharedBridge; now: int64) {.gcsafe.} =
  for i in 0 ..< OpDedupCap:
    if b[].ops[i].used and now - b[].ops[i].ts > OpDedupWindowSecs:
      b[].ops[i].used = false
      freeBuf(b[].ops[i].op)
      freeBuf(b[].ops[i].body)

proc opDedupFindLocked(b: ptr SharedBridge; op: string; now: int64): int {.gcsafe.} =
  ## Index of the live record for `op`, or -1 after purging expired entries.
  opDedupPurgeLocked(b, now)
  for i in 0 ..< OpDedupCap:
    if b[].ops[i].used and getBuf(b[].ops[i].op) == op:
      return i
  -1

proc opDedupRecordLocked(b: ptr SharedBridge; op: string; accepted: bool;
                         status: int; body: string; queuePos: int;
                         turn, seq, now: int64) {.gcsafe.} =
  ## Store one outcome under `op`: reuse the first free slot, else evict the
  ## oldest record, keeping the table bounded to `OpDedupCap` entries.
  opDedupPurgeLocked(b, now)
  var freeIdx = -1
  var oldestIdx = -1
  var oldestTs = high(int64)
  for i in 0 ..< OpDedupCap:
    if not b[].ops[i].used:
      if freeIdx < 0: freeIdx = i
      continue
    if b[].ops[i].ts < oldestTs:
      oldestTs = b[].ops[i].ts
      oldestIdx = i
  let idx = if freeIdx >= 0: freeIdx else: oldestIdx
  if idx < 0: return
  if b[].ops[idx].used:
    b[].ops[idx].used = false
    freeBuf(b[].ops[idx].op)
    freeBuf(b[].ops[idx].body)
  b[].ops[idx].used = true
  setBuf(b[].ops[idx].op, op)
  b[].ops[idx].accepted = accepted
  b[].ops[idx].status = status
  setBuf(b[].ops[idx].body, if accepted: "" else: body)
  b[].ops[idx].queuePos = queuePos
  b[].ops[idx].turn = turn
  b[].ops[idx].seq = seq
  b[].ops[idx].ts = now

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

# ---------- semantic rows (v2 `row` / `row_delta`, contract §9) ----------
#
# Both hosts publish the same semantic rows for the same turn: every v1
# event that carries authoritative visible text (`user`, `delta`,
# `reasoning`, `notice`, `usage`, `end`, `ask`, `ask_resolved`) maps onto
# row families here, and the tool pair comes from the structured turn
# hooks (`mirrorToolCallHook` / `mirrorToolResultHook`), never from the
# rendered transcript lines the legacy `tool` kind carries. Row text is
# the visible data itself (`replayUserText` applied to prompts), never
# terminal layout and never the hidden system/instruction context.

proc bridgePushEventLocked(b: ptr SharedBridge; kind, text: string) {.gcsafe.}
proc replayUserText(content: string): string {.gcsafe.}
proc unescCell(s: string): string {.gcsafe.}

proc bufEq(sb: SharedBuf; s: string): bool {.gcsafe.} =
  ## Compare a shared buffer with a string without materialising the buffer.
  sb.len == s.len and
    (sb.len == 0 or
     equalMem(cast[pointer](sb.data), cast[pointer](unsafeAddr s[0]), s.len))

proc rowRingClearLocked(b: ptr SharedBridge) {.gcsafe.} =
  for i in 0 ..< SnapshotRowKeep:
    if b[].rows.slots[i].used:
      freeBuf(b[].rows.slots[i].rowId)
      freeBuf(b[].rows.slots[i].family)
      freeBuf(b[].rows.slots[i].state)
      freeBuf(b[].rows.slots[i].text)
      freeBuf(b[].rows.slots[i].opt)
      b[].rows.slots[i].used = false
  b[].rows.head = 0
  b[].rows.count = 0
  b[].rows.dropped = false

proc rowSlotLocked(b: ptr SharedBridge; rowId: string): ptr SharedRowSlot
                  {.gcsafe.} =
  ## Newest first: an updated row is almost always a recent one.
  var offset = b[].rows.count - 1
  while offset >= 0:
    let idx = (b[].rows.head + offset) mod SnapshotRowKeep
    if b[].rows.slots[idx].used and bufEq(b[].rows.slots[idx].rowId, rowId):
      return addr b[].rows.slots[idx]
    dec offset
  nil

proc putRowLocked(b: ptr SharedBridge; rowId, family, state, text, opt: string;
                  seqNum: int64) {.gcsafe.} =
  ## A `row` with a known id replaces that record in place (its creation
  ## position is kept); an unseen id appends, evicting the oldest row once the
  ## retained history bound is reached.
  let existing = rowSlotLocked(b, rowId)
  if existing != nil:
    setBuf(existing[].family, family)
    setBuf(existing[].state, state)
    setBuf(existing[].text, text)
    setBuf(existing[].opt, opt)
    existing[].updatedSeq = seqNum
    return
  var idx: int
  if b[].rows.count < SnapshotRowKeep:
    idx = (b[].rows.head + b[].rows.count) mod SnapshotRowKeep
    inc b[].rows.count
  else:
    idx = b[].rows.head
    b[].rows.head = (b[].rows.head + 1) mod SnapshotRowKeep
    b[].rows.dropped = true
  let slot = addr b[].rows.slots[idx]
  slot[].used = true
  setBuf(slot[].rowId, rowId)
  setBuf(slot[].family, family)
  setBuf(slot[].state, state)
  setBuf(slot[].text, text)
  setBuf(slot[].opt, opt)
  slot[].updatedSeq = seqNum

proc appendRowTextLocked(b: ptr SharedBridge; rowId, chunk: string;
                         seqNum: int64) {.gcsafe.} =
  let slot = rowSlotLocked(b, rowId)
  if slot == nil: return
  setBuf(slot[].text, getBuf(slot[].text) & chunk)
  slot[].updatedSeq = seqNum

proc turnLabel(b: ptr SharedBridge): string {.gcsafe.} =
  if b[].turn > 0: $b[].turn else: ""

proc newRowIdLocked(b: ptr SharedBridge): string {.gcsafe.} =
  inc b[].nextRowId
  "r" & $b[].nextRowId

proc newCallIdLocked(b: ptr SharedBridge): string {.gcsafe.} =
  inc b[].nextCallId
  "t" & $b[].nextCallId

proc formatAskIid(v: uint64): string =
  const HexDigits = "0123456789abcdef"
  result = newString(16)
  for i in 0 ..< 16:
    result[15 - i] = HexDigits[int((v shr (i * 4)) and 0xF'u64)]

proc mintAskIidLocked(b: ptr SharedBridge): string {.gcsafe.} =
  ## A fresh interaction id: 16 lowercase hex, never reused inside the
  ## incarnation and seeded randomly per incarnation, so an ask id from a
  ## previous process can never come back even though the terminal ask
  ## gate restarts its generation count at 1 after a restart.
  inc b[].askIidCounter
  var v = b[].askIidSeed + b[].askIidCounter * 0x9E3779B97F4A7C15'u64
  v = v xor (v shr 30)
  v = v * 0xBF58476D1CE4E5B9'u64
  v = v xor (v shr 27)
  formatAskIid(v)

proc emitRowLocked(b: ptr SharedBridge; rowId, family, state, text: string;
                   turn = ""; callId = ""; name = ""; args = ""; ok = "";
                   code = ""; command = ""; iid = ""; kind = "";
                   outcome = ""; answer = ""; by = ""; lastError = "";
                   operation = ""; target = ""; scope = "")
                  {.gcsafe.} =
  ## One `row` event: `key=value` cells joined by literal TAB, each value
  ## inner-escaped once (the ring escapes the whole payload again on the
  ## wire: contract §6.1). The history record for the snapshot is committed
  ## in the same critical section as that event, at the event's own seq, so a
  ## snapshot taken at any boundary (streaming chunk, tool call/result, idle,
  ## permission wait) publishes the in-flight state at its watermark.
  var opt = ""
  template optCell(key, value: string) =
    if value.len > 0:
      if opt.len > 0: opt.add "\t"
      opt.add key & "=" & esc(value)
  optCell("turn", turn)
  optCell("call_id", callId)
  optCell("name", name)
  optCell("args", args)
  optCell("ok", ok)
  optCell("code", code)
  optCell("command", command)
  optCell("iid", iid)
  optCell("kind", kind)
  optCell("outcome", outcome)
  optCell("answer", answer)
  optCell("by", by)
  optCell("last_error", lastError)
  optCell("operation", operation)
  optCell("target", target)
  optCell("scope", scope)
  var payload = "row_id=" & esc(rowId) & "\tfamily=" & esc(family) &
    "\tstate=" & esc(state) & "\ttext=" & esc(text)
  if opt.len > 0: payload.add "\t" & opt
  bridgePushEventLocked(b, "row", payload)
  # A `row` event publishes no nested row, so `nextSeq` is its own seq.
  putRowLocked(b, rowId, family, state, text, opt, b[].events.nextSeq)

proc emitRowDeltaLocked(b: ptr SharedBridge; rowId, chunk: string)
                       {.gcsafe.} =
  bridgePushEventLocked(b, "row_delta",
    "row_id=" & esc(rowId) & "\ttext=" & esc(chunk))
  appendRowTextLocked(b, rowId, chunk, b[].events.nextSeq)

proc finalizeAssistantLocked(b: ptr SharedBridge) {.gcsafe.} =
  let rowId = getBuf(b[].openAssistantRow)
  if rowId.len == 0: return
  let full = getBuf(b[].openAssistantText)
  setBuf(b[].openAssistantRow, "")
  setBuf(b[].openAssistantText, "")
  emitRowLocked(b, rowId, "assistant", "final", full, turn = turnLabel(b))

proc finalizeReasoningLocked(b: ptr SharedBridge) {.gcsafe.} =
  let rowId = getBuf(b[].openReasoningRow)
  if rowId.len == 0: return
  let full = getBuf(b[].openReasoningText)
  setBuf(b[].openReasoningRow, "")
  setBuf(b[].openReasoningText, "")
  emitRowLocked(b, rowId, "reasoning", "final", full, turn = turnLabel(b))

proc semanticUserLocked(b: ptr SharedBridge; text: string) {.gcsafe.} =
  finalizeAssistantLocked(b)
  finalizeReasoningLocked(b)
  inc b[].turn
  let clean = replayUserText(text)
  if clean.len == 0: return
  emitRowLocked(b, newRowIdLocked(b), "user", "final", clean,
                turn = turnLabel(b))

proc semanticDeltaLocked(b: ptr SharedBridge; chunk: string) {.gcsafe.} =
  if chunk.len == 0: return
  let openRow = getBuf(b[].openAssistantRow)
  if openRow.len == 0:
    let rowId = newRowIdLocked(b)
    setBuf(b[].openAssistantRow, rowId)
    setBuf(b[].openAssistantText, chunk)
    emitRowLocked(b, rowId, "assistant", "open", chunk, turn = turnLabel(b))
  else:
    setBuf(b[].openAssistantText, getBuf(b[].openAssistantText) & chunk)
    emitRowDeltaLocked(b, openRow, chunk)

proc semanticReasoningLocked(b: ptr SharedBridge; full: string) {.gcsafe.} =
  # Both hosts hand the accumulated visible reasoning trace, not a delta.
  if full.len == 0: return
  var rowId = getBuf(b[].openReasoningRow)
  if rowId.len == 0:
    rowId = newRowIdLocked(b)
    setBuf(b[].openReasoningRow, rowId)
  setBuf(b[].openReasoningText, full)
  emitRowLocked(b, rowId, "reasoning", "open", full, turn = turnLabel(b))

proc semanticNoticeLocked(b: ptr SharedBridge; text: string) {.gcsafe.} =
  let clean = text.strip
  if clean.len == 0: return
  emitRowLocked(b, newRowIdLocked(b), "notice", "final", clean,
                turn = turnLabel(b))

proc semanticErrorLocked(b: ptr SharedBridge; code, text: string) {.gcsafe.} =
  let clean = text.strip
  if clean.len == 0: return
  emitRowLocked(b, newRowIdLocked(b), "error", "final", clean,
                turn = turnLabel(b), code = code)

proc semanticToolCallLocked(b: ptr SharedBridge; modelId, name, args: string)
                           {.gcsafe.} =
  finalizeAssistantLocked(b)
  finalizeReasoningLocked(b)
  # A fresh call id supersedes any invocation that never got a result, so a
  # result can never pair two calls.
  let callId = newCallIdLocked(b)
  setBuf(b[].openCallModelId, modelId)
  setBuf(b[].openCallId, callId)
  let text = if args.len > 0: name & " " & args else: name
  emitRowLocked(b, newRowIdLocked(b), "tool_call", "final", text,
                turn = turnLabel(b), callId = callId, name = name, args = args)

proc semanticToolResultLocked(b: ptr SharedBridge; modelId: string; ok: bool;
                              output: string) {.gcsafe.} =
  var callId: string
  if modelId.len > 0 and getBuf(b[].openCallModelId) == modelId:
    callId = getBuf(b[].openCallId)
    setBuf(b[].openCallModelId, "")
    setBuf(b[].openCallId, "")
  else:
    # No matching invocation on record: the result keeps its own id instead
    # of being merged into an unrelated call.
    callId = newCallIdLocked(b)
  emitRowLocked(b, newRowIdLocked(b), "tool_result", "final", output,
                turn = turnLabel(b), callId = callId,
                ok = (if ok: "1" else: "0"))

proc semanticAskLocked(b: ptr SharedBridge; iid, text: string) {.gcsafe.} =
  if iid.len == 0: return
  let rowId = newRowIdLocked(b)
  setBuf(b[].openAskRow, rowId)
  setBuf(b[].openAskIid, iid)
  emitRowLocked(b, rowId, "interaction", "open", text, iid = iid,
                kind = "permission", operation = getBuf(b[].pendingAskOp),
                target = getBuf(b[].pendingAskTarget),
                scope = getBuf(b[].pendingAskScope))

proc semanticAskResolvedLocked(b: ptr SharedBridge; outcome, answer, by: string)
                              {.gcsafe.} =
  let rowId = getBuf(b[].openAskRow)
  if rowId.len == 0: return
  let iid = getBuf(b[].openAskIid)
  setBuf(b[].openAskRow, "")
  setBuf(b[].openAskIid, "")
  # The scope the resolution actually applied: `allow` grants the
  # descriptor's `scope`, `allow-dir` its `wide_scope`, and a denial, cancel
  # or expiry grants nothing.
  let appliedScope =
    if answer == "allow-dir": getBuf(b[].pendingAskWideScope)
    elif answer == "allow": getBuf(b[].pendingAskScope)
    else: ""
  emitRowLocked(b, rowId, "interaction", "final", "", iid = iid,
                kind = "permission", outcome = outcome, answer = answer,
                by = by, operation = getBuf(b[].pendingAskOp),
                target = getBuf(b[].pendingAskTarget), scope = appliedScope)

proc bridgeResetSemanticLocked(b: ptr SharedBridge) {.gcsafe.} =
  ## A fresh incarnation starts its own row, call and turn numbering.
  b[].turn = 0
  setBuf(b[].lastState, "")
  b[].turnStartedMs = 0
  b[].lastTurnElapsedMs = 0
  b[].nextRowId = 0
  b[].nextCallId = 0
  setBuf(b[].openAssistantRow, "")
  setBuf(b[].openAssistantText, "")
  setBuf(b[].openReasoningRow, "")
  setBuf(b[].openReasoningText, "")
  setBuf(b[].openAskRow, "")
  setBuf(b[].openAskIid, "")
  setBuf(b[].openCallModelId, "")
  setBuf(b[].openCallId, "")
  setBuf(b[].pendingAskText, "")
  setBuf(b[].pendingAskOp, "")
  setBuf(b[].pendingAskTarget, "")
  setBuf(b[].pendingAskScope, "")
  setBuf(b[].pendingAskWideScope, "")
  b[].pendingAskGen = 0
  b[].pendingAskWideOffered = false
  b[].pendingAskReadOnly = false
  b[].cmdActive.store(false, moRelease)
  setBuf(b[].cmdIid, "")
  setBuf(b[].cmdKind, "")
  setBuf(b[].cmdPrompt, "")
  setBuf(b[].cmdDefault, "")
  b[].cmdRequired = false
  setBuf(b[].cmdCommand, "")
  b[].cmdMaxLen = 0
  b[].cmdMultiline = false
  setBuf(b[].cmdYesLabel, "")
  setBuf(b[].cmdNoLabel, "")
  setBuf(b[].cmdValidate, "")
  setBuf(b[].cmdLastError, "")
  setBuf(b[].cmdOptions, "")
  setBuf(b[].cmdRowId, "")
  setBuf(b[].cmdResIid, "")
  setBuf(b[].cmdResOutcome, "")
  setBuf(b[].cmdResAnswer, "")
  setBuf(b[].cmdResBy, "")
  b[].askIidCounter = 0
  var seedBytes: array[8, byte]
  var seed = 0'u64
  if urandom(seedBytes):
    for i in 0 ..< 8:
      seed = (seed shl 8) or uint64(seedBytes[i])
  else:
    seed = uint64(toUnix(getTime())) xor 0x9E3779B97F4A7C15'u64
  b[].askIidSeed = seed
  setBuf(b[].lastAskIid, "")
  setBuf(b[].lastAskOutcome, "")
  for i in 0 ..< OpDedupCap:
    if b[].ops[i].used:
      b[].ops[i].used = false
      freeBuf(b[].ops[i].op)
      freeBuf(b[].ops[i].body)
  rowRingClearLocked(b)

proc bridgePushEventLocked(b: ptr SharedBridge; kind, text: string) {.gcsafe.} =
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
  b[].lastActivitySeq = b[].events.nextSeq
  b[].lastActivityTs = toUnix(getTime())
  # Turn timing is measured here, at the event that opens and closes the
  # turn, so a poller never has to reconstruct it from event arrival times.
  if kind == "user":
    b[].turnStartedMs = int64(epochTime() * 1000.0)
  elif kind == "end":
    if b[].turnStartedMs > 0:
      let elapsed = int64(epochTime() * 1000.0) - b[].turnStartedMs
      b[].lastTurnElapsedMs = if elapsed > 0: elapsed else: 0
      b[].turnStartedMs = 0
  # Ask identity + liveness derive from the event stream itself so the
  # interactive and headless hosts stay in sync without a second channel.
  var askIid = ""
  var askText = ""
  var resolvedOutcome = "answered"
  var resolvedAnswer = ""
  var resolvedBy = ""
  if kind == "ask":
    let tab = text.find('\t')
    askIid = if tab >= 0: text[0 ..< tab].strip else: text.strip
    askText = if tab >= 0: text[tab + 1 .. ^1].strip else: ""
    setBuf(b[].pendingAskId, askIid)
    setBuf(b[].pendingAskText, askText)
    b[].waitingAsk.store(true, moRelease)
  elif kind == "ask_resolved":
    # Structured resolution record: inner-escaped `key=value` cells (`iid`,
    # `outcome`, `answer`, `by`, `operation`, `target`, `scope`,
    # `actual_scope`, `wide_scope`, `gen`), published once to every client
    # of the session and relayed verbatim by the orchestrator-wide feed.
    if '=' in text:
      for cell in text.split('\t'):
        let eq = cell.find('=')
        if eq <= 0: continue
        let val = unescCell(cell[eq + 1 .. ^1])
        case cell[0 ..< eq]
        of "iid": askIid = val
        of "outcome": resolvedOutcome = val
        of "answer": resolvedAnswer = val
        of "by": resolvedBy = val
        else: discard
    else:
      # Positional legacy form (`<iid> \t <outcome> \t <answer> \t <by>`)
      # tolerated so a hand-rolled push still clears the pending ask.
      var cells: seq[string]
      for cell in text.split('\t'): cells.add unescCell(cell).strip
      if cells.len >= 1: askIid = cells[0]
      if cells.len >= 2: resolvedOutcome = cells[1]
      if cells.len >= 3: resolvedAnswer = cells[2]
      if cells.len >= 4: resolvedBy = cells[3]
    if resolvedOutcome.len == 0: resolvedOutcome = "answered"
    setBuf(b[].lastAskIid, askIid)
    setBuf(b[].lastAskOutcome, resolvedOutcome)
    setBuf(b[].pendingAskId, "")
    setBuf(b[].pendingAskText, "")
    b[].waitingAsk.store(false, moRelease)
  # Semantic rows: the v1 kinds stay on the wire beside them (contract
  # §6.2), and only the kinds carrying authoritative visible text publish.
  case kind
  of "user": semanticUserLocked(b, text)
  of "delta": semanticDeltaLocked(b, text)
  of "reasoning": semanticReasoningLocked(b, text)
  of "notice": semanticNoticeLocked(b, text)
  of "ask": semanticAskLocked(b, askIid, askText)
  of "ask_resolved":
    semanticAskResolvedLocked(b, resolvedOutcome, resolvedAnswer, resolvedBy)
  of "usage":
    # A model call finished: the streaming rows it opened are final.
    finalizeAssistantLocked(b)
    finalizeReasoningLocked(b)
  of "end":
    finalizeAssistantLocked(b)
    finalizeReasoningLocked(b)
  else: discard

proc bridgePublishStateLocked(b: ptr SharedBridge) {.gcsafe.} =
  ## Emit `session_state` when the published state actually changes. The
  ## first observation after an incarnation reset is the baseline (no event),
  ## so a fresh idle session does not manufacture activity.
  let state = bridgeStateStr(b, getBuf(b[].initError))
  if getBuf(b[].lastState).len == 0:
    setBuf(b[].lastState, state)
    return
  if getBuf(b[].lastState) == state: return
  setBuf(b[].lastState, state)
  let payload = "state=" & esc(state) & "\tturn=" & $b[].turn &
    "\tinc=" & esc(getBuf(b[].incarnation))
  bridgePushEventLocked(b, "session_state", payload)

proc bridgePublishState*(b: ptr SharedBridge) {.gcsafe.} =
  withLock b[].gate:
    bridgePublishStateLocked(b)

proc bridgeDrainQueueRejectedLocked(b: ptr SharedBridge; reason, detail: string)
                                   {.gcsafe.} =
  ## Drop accepted-but-never-run queue entries and announce each with its
  ## v2 `op`, so cancellation/termination never discards accepted input
  ## silently (docs/remote-frontend.md §12 rule 2).
  while b[].promptCount > 0:
    let pos = b[].promptHead
    let op = getBuf(b[].prompts[pos].op)
    freeBuf(b[].prompts[pos].text)
    freeBuf(b[].prompts[pos].op)
    b[].prompts[pos].literal = false
    b[].prompts[pos].modal = false
    b[].promptHead = (b[].promptHead + 1) mod PromptQueueCap
    dec b[].promptCount
    if op.len > 0:
      bridgePushEventLocked(b, "input_rejected",
        "op=" & esc(op) & "\treason=" & esc(reason) &
        "\tdetail=" & esc(detail))

proc bridgePushEvent(b: ptr SharedBridge; kind, text: string) {.gcsafe.} =
  withLock b[].gate:
    bridgePushEventLocked(b, kind, text)

proc bridgePushError(b: ptr SharedBridge; code, text: string) {.gcsafe.} =
  ## The v1 `error` kind carries no classification, so the host that owns
  ## the error reports the code token the `error` row publishes.
  withLock b[].gate:
    bridgePushEventLocked(b, "error", text)
    semanticErrorLocked(b, code, text)

proc semanticToolCall(b: ptr SharedBridge; modelId, name, args: string)
                     {.gcsafe.} =
  withLock b[].gate:
    semanticToolCallLocked(b, modelId, name, args)

proc semanticToolResult(b: ptr SharedBridge; modelId: string; ok: bool;
                        output: string) {.gcsafe.} =
  withLock b[].gate:
    semanticToolResultLocked(b, modelId, ok, output)

proc installSemanticToolHooks(b: ptr SharedBridge) {.gcsafe.} =
  ## Route the turn loop's structured tool calls to this bridge. Installed
  ## when a host starts, so both hosts publish identical tool pairs.
  {.cast(gcsafe).}:
    turns.mirrorToolCallHook = proc(callId, name, args: string) {.gcsafe.} =
      semanticToolCall(b, callId, name, args)
    turns.mirrorToolResultHook = proc(callId: string; ok: bool;
                                      output: string) {.gcsafe.} =
      semanticToolResult(b, callId, ok, output)

proc semanticCommandOutput(b: ptr SharedBridge; command: string; ok: bool;
                           text: string) {.gcsafe.} =
  withLock b[].gate:
    emitRowLocked(b, newRowIdLocked(b), "command_output", "final", text,
                  command = command, ok = (if ok: "1" else: "0"))

proc publishCommandOutput(b: ptr SharedBridge; command: string; ok: bool;
                          text: string) {.gcsafe.} =
  ## One `command_output` row from a dispatcher body, cleaned the same way
  ## on both hosts (ANSI stripped, CRLF normalized, trimmed).
  let clean = stripAnsi(text).replace("\r\n", "\n").replace('\r', '\n').strip
  semanticCommandOutput(b, command.strip, ok, clean)

# ---------- transcript / scrollback helpers ----------

proc removeBlock(text, openTag, closeTag: string): string {.gcsafe.} =
  result = text
  while true:
    let a = result.find(openTag)
    if a < 0: break
    let b = result.find(closeTag, a + openTag.len)
    if b < 0: break
    result = result[0 ..< a] & result[b + closeTag.len .. ^1]

proc replayUserText(content: string): string {.gcsafe.} =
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

proc unescCell(s: string): string =
  ## Inverse of `esc` for one TSV cell.
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of '\\': result.add '\\'
      of 't': result.add '\t'
      of 'r': result.add '\r'
      of 'n': result.add '\n'
      else:
        result.add '\\'
        result.add s[i + 1]
      inc i, 2
    else:
      result.add s[i]
      inc i

proc firstUserPromptFromMessages(messages: JsonNode): string =
  ## First *actual user* prompt in a transcript: the stored preamble
  ## (`<session_context>` / `<project_notes>` injected by `buildUserMessage`)
  ## is excluded via `replayUserText`, exactly as `formatScrollbackTsv` does.
  if messages == nil or messages.kind != JArray:
    return ""
  for m in messages:
    if m.kind != JObject or jget(m, "role").getStr != "user": continue
    let content = replayUserText(stripCheckpointMarkers(jget(m, "content").getStr("")))
    if content.len > 0: return content
  ""

proc firstUserPromptFromScrollback(tsv: string): string =
  ## First user row of a `formatScrollbackTsv` snapshot (already stripped).
  for line in tsv.splitLines():
    let tab = line.find('\t')
    if tab <= 0 or line[0 ..< tab] != "user": continue
    let text = unescCell(line[tab + 1 .. ^1]).strip
    if text.len > 0: return text
  ""

proc boundFirstPrompt(s: string): tuple[text: string, truncated: bool] =
  ## UTF-8-safe byte bound for the published first prompt.
  let cut = utf8ByteCut(s, FirstPromptMaxBytes)
  (cut, cut.len < s.len)

proc bridgeSetFirstPrompt(b: ptr SharedBridge; candidate: string) {.gcsafe.} =
  ## Record the session's first actual user prompt once; later prompts never
  ## replace it. Bounded so a multi-megabyte paste cannot bloat every row.
  let cleaned = replayUserText(candidate)
  if cleaned.len == 0: return
  withLock b[].gate:
    if b[].firstPrompt.len > 0: return
    let (text, truncated) = boundFirstPrompt(cleaned)
    setBuf(b[].firstPrompt, text)
    b[].firstPromptTruncated.store(truncated, moRelease)

proc bridgeReplaceFirstPrompt(b: ptr SharedBridge; candidate: string)
                           {.gcsafe.} =
  ## The session's first actual user prompt, replaced rather than kept: a
  ## headless `:resume <id>` swaps the whole conversation (and its session id)
  ## for another transcript, so the reported topic must follow it.
  let cleaned = replayUserText(candidate)
  withLock b[].gate:
    if cleaned.len == 0:
      setBuf(b[].firstPrompt, "")
      b[].firstPromptTruncated.store(false, moRelease)
      return
    let (text, truncated) = boundFirstPrompt(cleaned)
    setBuf(b[].firstPrompt, text)
    b[].firstPromptTruncated.store(truncated, moRelease)

proc bridgeReplayHistoryRows(b: ptr SharedBridge; messages: JsonNode)
                            {.gcsafe.} =
  ## Publish a swapped-in transcript as semantic rows (`user`/`assistant`),
  ## the row-stream twin of the terminal controller's resumed-history replay.
  ## Sourced from `formatScrollbackTsv`, the same visible data `/scrollback`
  ## serves, so the row history and the scrollback can never disagree.
  var lines: seq[string]
  for line in formatScrollbackTsv(messages).splitLines():
    if line.len > 0: lines.add line
  withLock b[].gate:
    for line in lines:
      let tab = line.find('\t')
      if tab <= 0: continue
      let role = line[0 ..< tab]
      let text = unescCell(line[tab + 1 .. ^1])
      if text.len == 0: continue
      if role == "user": inc b[].turn
      emitRowLocked(b, newRowIdLocked(b), role, "final", text,
                    turn = turnLabel(b))

# ---------- ask reply delivery ----------

proc canonicalAskAnswer(answerStr: string):
    tuple[ok: bool, token: string] {.gcsafe.} =
  ## Map a submitted answer text to its canonical contract token (§11.1):
  ## case-insensitive, the legacy aliases stay accepted, and `Allow` /
  ## `Folder` / `Disallow` mean `allow` / `allow-dir` / `deny`.
  case answerStr.strip.toLowerAscii
  of "allow", "a", "yes", "y": (true, "allow")
  of "allow-dir", "allowdir", "dir", "ad", "folder", "f": (true, "allow-dir")
  of "deny", "d", "no", "n", "disallow": (true, "deny")
  of "cancel", "c", "esc": (true, "cancel")
  else: (false, "")

proc postAskDecision(token: string; gen: int): bool {.gcsafe.} =
  ## Post the gate decision for `token`, stamped with the generation of the
  ## ask it was validated against. The waiting owner accepts a submission
  ## only for its own generation, so a decision taken for an ask that is
  ## gone can never answer the next one, and the gate's single slot keeps
  ## the first answer posted (terminal or remote) as the only one applied.
  if token.len == 0 or not askGateArmed():
    return false
  case token
  of "allow": postAskAnswer(saAllow, gen, via = "remote")
  of "allow-dir": postAskAnswer(saAllowDir, gen, via = "remote")
  of "deny": postAskAnswer(saDeny, gen, via = "remote")
  of "cancel": postAskCancel(gen, via = "remote")
  else: return false
  true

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

proc bridgeCapabilitiesTsv(b: ptr SharedBridge): string {.gcsafe.} =
  ## `GET /capabilities` (session scope): additive contract/caps/limits document.
  var incarnation: string
  withLock b[].gate:
    incarnation = getBuf(b[].incarnation)
  let mode = if b[].isInteractive: "interactive" else: "headless"
  let askRemote = if b[].isInteractive and askGateAvailable(): "1" else: "0"
  result = "contract\t" & $RemoteContractVersion & "\n" &
    "min_contract\t1\n" &
    "server\t" & esc(buildversion.version()) & "\n" &
    "orch_version\t" & $OrchVersion & "\n" &
    "scope\tsession\n" &
    "incarnation\t" & esc(incarnation) & "\n" &
    "mode\t" & mode & "\n" &
    "ask_remote\t" & askRemote & "\n" &
    "caps\tcapabilities,id_ext,snapshot,cursor_v2,prompt_ack,semantic_rows,interactions,ask_identity,lifecycle_v2\n" &
    "limits\t" & &"event_keep={EventKeep},poll_budget_ms={PollBudgetMs}," &
      &"prompt_queue_cap={PromptQueueCap},op_dedup_cap={OpDedupCap}," &
      &"op_dedup_window_s={OpDedupWindowSecs},max_clients={MaxClients}," &
      &"client_ttl_s={ClientTtlSecs},snapshot_rows={SnapshotRowKeep}\n"

proc bridgeSummaryTsv(b: ptr SharedBridge): string {.gcsafe.} =
  ## `GET /session/summary`: live discovery fields for `/sessions?ext=2`.
  ## Values are escaped once; the orchestrator re-emits the cells verbatim.
  var incarnation, initErr, firstPrompt, pendingAskId, genericId: string
  var lastSeq, lastTs, turn, turnElapsedMs: int64
  var clients = 0
  var truncated: bool
  withLock b[].gate:
    bridgePruneClientsLocked(b, toUnix(getTime()))
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active: inc clients
    incarnation = getBuf(b[].incarnation)
    initErr = getBuf(b[].initError)
    firstPrompt = getBuf(b[].firstPrompt)
    pendingAskId = getBuf(b[].pendingAskId)
    if b[].cmdActive.load(moAcquire): genericId = getBuf(b[].cmdIid)
    lastSeq = b[].lastActivitySeq
    lastTs = b[].lastActivityTs
    turn = b[].turn
    turnElapsedMs = b[].lastTurnElapsedMs
    truncated = b[].firstPromptTruncated.load(moAcquire)
  let mode = if b[].isInteractive: "interactive" else: "headless"
  var pendingIds: seq[string]
  for id in [pendingAskId, genericId]:
    if id.len > 0 and
        id.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '_', '-', '.'}):
      pendingIds.add id
  var pending = ""
  for i, id in pendingIds:
    if i > 0: pending.add ";"
    pending.add "interaction:" & id
  var pendingCount = pendingIds.len
  if pendingCount == 0 and b[].waitingAsk.load(moAcquire):
    pendingCount = 1
  result = "incarnation\t" & esc(incarnation) & "\n" &
    "contract\t" & $RemoteContractVersion & "\n" &
    "orch_version\t" & $OrchVersion & "\n" &
    "state\t" & bridgeStateStr(b, initErr) & "\n" &
    "mode\t" & mode & "\n" &
    "first_prompt\t" & esc(firstPrompt) & "\n" &
    "first_prompt_truncated\t" & (if truncated: "1" else: "0") & "\n" &
    "last_activity_seq\t" & $lastSeq & "\n" &
    "last_activity_ts\t" & $lastTs & "\n" &
    "turn\t" & $turn & "\n" &
    "last_turn_elapsed_ms\t" & $turnElapsedMs & "\n" &
    "clients\t" & $clients & "\n" &
    "pending_interactions\t" & pending & "\n" &
    "pending_count\t" & $pendingCount & "\n"

const
  SnapshotOptOrder = ["turn", "call_id", "name", "args", "ok", "code",
                      "command", "iid", "kind", "outcome", "answer", "by",
                      "last_error", "operation", "target", "scope"]

proc snapshotRowLine(slot: SharedRowSlot): string {.gcsafe.} =
  ## One snapshot `row` record (contract §7.1): tag plus 21 fixed cells, each
  ## single-level escaped. Optional fields are kept in `SnapshotOptOrder`, so
  ## the positional layout is filled by key and gaps stay empty.
  var cells: array[16, string]
  let opt = getBuf(slot.opt)
  if opt.len > 0:
    for cell in opt.split('\t'):
      let eq = cell.find('=')
      if eq <= 0: continue
      let key = cell[0 ..< eq]
      for i, name in SnapshotOptOrder:
        if name == key:
          cells[i] = cell[eq + 1 .. ^1]   # already escaped once
          break
  result = "row\t" & esc(getBuf(slot.rowId)) & "\t" & esc(getBuf(slot.family)) &
    "\t" & esc(getBuf(slot.state)) & "\t" & $slot.updatedSeq & "\t" &
    esc(getBuf(slot.text))
  for c in cells: result.add "\t" & c

proc interactionCells(kind, iid, prompt, default, required, command,
                      operation, target, scope, wideScope, wideOffered,
                      readOnly, gen, expiresMs, maxLen, multiline,
                      yesLabel, noLabel, validate, lastError: string;
                      optionsEscaped = ""): seq[string] {.gcsafe.} =
  ## The positional 20-cell descriptor of contract §10.1. Each cell is
  ## escaped once; option pairs (already escaped) append for `choice`.
  result = @[
    esc(iid), esc(kind), esc(prompt), esc(default),
    esc(required), esc(command), esc(operation), esc(target),
    esc(scope), esc(wideScope), esc(wideOffered), esc(readOnly),
    esc(gen), esc(expiresMs), esc(maxLen), esc(multiline),
    esc(yesLabel), esc(noLabel), esc(validate), esc(lastError)]
  if optionsEscaped.len > 0:
    for c in optionsEscaped.split('\t'):
      if c.len > 0: result.add c

proc permissionInteractionCellsLocked(b: ptr SharedBridge): seq[string]
                                     {.gcsafe.} =
  ## The permission descriptor filled from the armed ask (task 8 fields).
  let iid = getBuf(b[].pendingAskId)
  if iid.len == 0: return @[]
  var leftMs = 0'i64
  let gateDeadline = askGateDeadlineMs()
  if gateDeadline > 0:
    leftMs = gateDeadline - int64(epochTime() * 1000.0)
    if leftMs < 0: leftMs = 0
  interactionCells(
    kind = "permission", iid = iid, prompt = getBuf(b[].pendingAskText),
    default = "deny", required = "0", command = "",
    operation = getBuf(b[].pendingAskOp),
    target = getBuf(b[].pendingAskTarget),
    scope = getBuf(b[].pendingAskScope),
    wideScope = getBuf(b[].pendingAskWideScope),
    wideOffered = (if b[].pendingAskWideOffered: "1" else: "0"),
    readOnly = (if b[].pendingAskReadOnly: "1" else: "0"),
    gen = $b[].pendingAskGen, expiresMs = $leftMs,
    maxLen = "", multiline = "", yesLabel = "", noLabel = "",
    validate = "", lastError = "")

proc genericInteractionCellsLocked(b: ptr SharedBridge): seq[string]
                                  {.gcsafe.} =
  let kind = getBuf(b[].cmdKind)
  var defaultCell = getBuf(b[].cmdDefault)
  if defaultCell.len == 0: defaultCell = "-"
  var yesLabel = getBuf(b[].cmdYesLabel)
  var noLabel = getBuf(b[].cmdNoLabel)
  if kind == "confirm":
    if yesLabel.len == 0: yesLabel = "Yes"
    if noLabel.len == 0: noLabel = "No"
  interactionCells(
    kind = kind, iid = getBuf(b[].cmdIid), prompt = getBuf(b[].cmdPrompt),
    default = defaultCell,
    required = (if b[].cmdRequired: "1" else: "0"),
    command = getBuf(b[].cmdCommand), operation = "", target = "",
    scope = "", wideScope = "", wideOffered = "0", readOnly = "0",
    gen = "0", expiresMs = "0", maxLen = $b[].cmdMaxLen,
    multiline = (if b[].cmdMultiline: "1" else: "0"),
    yesLabel = yesLabel, noLabel = noLabel,
    validate = getBuf(b[].cmdValidate),
    lastError = getBuf(b[].cmdLastError),
    optionsEscaped = getBuf(b[].cmdOptions))

proc emitPermissionInteractionEventLocked(b: ptr SharedBridge) {.gcsafe.} =
  let cells = permissionInteractionCellsLocked(b)
  if cells.len == 0: return
  bridgePushEventLocked(b, "interaction", cells.join("\t"))

proc snapshotInteractionLinesLocked(b: ptr SharedBridge): string {.gcsafe.} =
  ## All outstanding interaction descriptors (contract §10.1): permission
  ## first when armed, then the generic command interaction.
  let perm = permissionInteractionCellsLocked(b)
  if perm.len > 0:
    result.add "interaction\t" & perm.join("\t") & "\n"
  if b[].cmdActive.load(moAcquire):
    let gen = genericInteractionCellsLocked(b)
    if gen.len > 0:
      result.add "interaction\t" & gen.join("\t") & "\n"

type
  GenericInteractionSpec* = object
    ## Input to `openGenericInteraction`: one structured question.
    kind*: string
    prompt*: string
    default*: string
    required*: bool
    maxLen*: int
    multiline*: bool
    yesLabel*: string
    noLabel*: string
    validate*: string
    options*: seq[tuple[id, label: string]]

proc openGenericInteractionLocked(b: ptr SharedBridge;
                                 spec: GenericInteractionSpec;
                                 command: string): string {.gcsafe.} =
  if b[].cmdActive.load(moAcquire): return ""
  let iid = mintAskIidLocked(b)
  setBuf(b[].cmdIid, iid)
  setBuf(b[].cmdKind, spec.kind)
  setBuf(b[].cmdPrompt, spec.prompt)
  setBuf(b[].cmdDefault, spec.default)
  b[].cmdRequired = spec.required
  setBuf(b[].cmdCommand, command)
  b[].cmdMaxLen = spec.maxLen
  b[].cmdMultiline = spec.multiline
  setBuf(b[].cmdYesLabel, spec.yesLabel)
  setBuf(b[].cmdNoLabel, spec.noLabel)
  setBuf(b[].cmdValidate, spec.validate)
  setBuf(b[].cmdLastError, "")
  var opts = ""
  for opt in spec.options:
    if opts.len > 0: opts.add "\t"
    opts.add esc(opt.id)
    opts.add "\t"
    opts.add esc(opt.label)
  setBuf(b[].cmdOptions, opts)
  # Keep the last resolved identity so a late answer to the previous
  # interaction is diagnosed as `resolved` even after the next field opened.
  setBuf(b[].cmdResOutcome, "")
  setBuf(b[].cmdResAnswer, "")
  setBuf(b[].cmdResBy, "")
  let rowId = newRowIdLocked(b)
  setBuf(b[].cmdRowId, rowId)
  b[].cmdActive.store(true, moRelease)
  emitRowLocked(b, rowId, "interaction", "open", spec.prompt,
                iid = iid, kind = spec.kind, command = command)
  let cells = genericInteractionCellsLocked(b)
  bridgePushEventLocked(b, "interaction", cells.join("\t"))
  iid

proc openGenericInteraction(b: ptr SharedBridge; spec: GenericInteractionSpec;
                            command: string): string {.gcsafe.} =
  var iid = ""
  withLock b[].gate:
    iid = openGenericInteractionLocked(b, spec, command)
  iid

proc resolveGenericInteractionLocked(b: ptr SharedBridge; outcome, answer,
                                     by: string): string {.gcsafe.} =
  let iid = getBuf(b[].cmdIid)
  if iid.len == 0: return ""
  let rowId = getBuf(b[].cmdRowId)
  let kind = getBuf(b[].cmdKind)
  let command = getBuf(b[].cmdCommand)
  setBuf(b[].cmdResIid, iid)
  setBuf(b[].cmdResOutcome, outcome)
  setBuf(b[].cmdResAnswer, answer)
  setBuf(b[].cmdResBy, by)
  b[].cmdActive.store(false, moRelease)
  emitRowLocked(b, rowId, "interaction", "final", "", iid = iid,
                kind = kind, outcome = outcome, answer = answer, by = by,
                command = command)
  iid

proc republishGenericInteractionLocked(b: ptr SharedBridge;
                                       lastError: string) {.gcsafe.} =
  setBuf(b[].cmdLastError, lastError)
  let rowId = getBuf(b[].cmdRowId)
  emitRowLocked(b, rowId, "interaction", "open", getBuf(b[].cmdPrompt),
                iid = getBuf(b[].cmdIid), kind = getBuf(b[].cmdKind),
                command = getBuf(b[].cmdCommand), lastError = lastError)
  let cells = genericInteractionCellsLocked(b)
  bridgePushEventLocked(b, "interaction", cells.join("\t"))

proc interactionOptionIds(optionsEscaped: string): seq[string] {.gcsafe.} =
  if optionsEscaped.len == 0: return @[]
  let cells = optionsEscaped.split('\t')
  var i = 0
  while i + 1 < cells.len:
    result.add unescCell(cells[i])
    i += 2

proc submitGenericInteractionAnswer*(b: ptr SharedBridge; iid, rawAnswer,
    by: string; cancel = false): tuple[status: int, body: string] {.gcsafe.} =
  ## Validate and apply one answer for the outstanding generic interaction.
  ## Exact identity match against the outstanding `iid`; the first valid
  ## answer wins, an invalid one leaves the same interaction outstanding
  ## (descriptor cell 20 `last_error` updated) so a retry is possible.
  withLock b[].gate:
    let cur = getBuf(b[].cmdIid)
    if not b[].cmdActive.load(moAcquire):
      let resIid = getBuf(b[].cmdResIid)
      var reason = "unknown"
      if resIid.len > 0 and resIid == iid:
        reason = if getBuf(b[].cmdResOutcome) == "expired": "expired"
                 else: "resolved"
      result.status = 409
      result.body = &"error\tstale_target\tmessage=no pending interaction\t" &
        &"reason={esc(reason)}\tiid={esc(iid)}\n"
      return
    if iid != cur:
      let resIid = getBuf(b[].cmdResIid)
      if resIid.len > 0 and resIid == iid:
        let reason =
          if getBuf(b[].cmdResOutcome) == "expired": "expired" else: "resolved"
        result.status = 409
        result.body = &"error\tstale_target\tmessage=interaction already resolved\t" &
          &"reason={esc(reason)}\tiid={esc(iid)}\tcurrent={esc(cur)}\n"
        return
      result.status = 409
      result.body = &"error\tstale_target\tmessage=stale interaction\t" &
        &"reason=unknown\tiid={esc(iid)}\tcurrent={esc(cur)}\n"
      return
    let kind = getBuf(b[].cmdKind)
    if cancel:
      let doneIid = resolveGenericInteractionLocked(b, "cancelled", "cancel", by)
      result.status = 200
      result.body = &"cancelled\tiid={esc(doneIid)}\toutcome=cancelled\n"
      return
    var candidate = rawAnswer
    let def = getBuf(b[].cmdDefault)
    let hasDefault = def.len > 0 and def != "-"
    if candidate.len == 0 and hasDefault:
      candidate = def
    var canonical = candidate
    var failReason = ""
    var failMsg = ""
    if kind == "choice":
      let trimmed = candidate.strip
      if trimmed.len == 0:
        if b[].cmdRequired:
          failReason = "empty"; failMsg = "answer required"
        else:
          canonical = ""
      else:
        var found = false
        for optId in interactionOptionIds(getBuf(b[].cmdOptions)):
          if optId == trimmed:
            found = true; break
        if not found:
          failReason = "out_of_range"; failMsg = "choice out of range"
        else:
          canonical = trimmed
    elif kind == "confirm":
      let trimmed = candidate.strip.toLowerAscii
      if trimmed.len == 0:
        failReason = "empty"; failMsg = "answer required"
      elif trimmed == "yes" or trimmed == "no":
        canonical = trimmed
      else:
        failReason = "validation_failed"; failMsg = "answer must be yes or no"
    else:
      # text: raw UTF-8, never trimmed by the server
      if candidate.len == 0 and b[].cmdRequired:
        failReason = "empty"; failMsg = "answer required"
      else:
        if b[].cmdMaxLen > 0 and runeLen(candidate) > b[].cmdMaxLen:
          failReason = "too_long"; failMsg = "answer too long"
        else:
          let validate = getBuf(b[].cmdValidate)
          if validate == "nonempty":
            if candidate.len == 0:
              failReason = "validation_failed"
              failMsg = "answer must not be empty"
          elif validate.startsWith("regex:"):
            let pat = validate[6 .. ^1]
            var matched = false
            try:
              let rx = re("^(?:" & pat & ")$")
              matched = candidate.contains(rx)
            except CatchableError:
              matched = false
            if not matched:
              failReason = "validation_failed"
              failMsg = "answer does not match validation"
          canonical = candidate
    if failReason.len > 0:
      republishGenericInteractionLocked(b, failReason)
      result.status = 400
      result.body = &"error\tinvalid_input\tmessage={esc(failMsg)}\t" &
        &"reason={esc(failReason)}\tiid={esc(cur)}\n"
      return
    let doneIid = resolveGenericInteractionLocked(b, "answered", canonical, by)
    result.status = 200
    result.body = &"answered\tiid={esc(doneIid)}\tanswer={esc(canonical)}\t" &
      &"outcome=answered\n"

proc cancelGenericInteraction*(b: ptr SharedBridge; by: string): bool {.gcsafe.} =
  var iid = ""
  withLock b[].gate:
    if b[].cmdActive.load(moAcquire):
      iid = getBuf(b[].cmdIid)
  if iid.len == 0: return false
  discard submitGenericInteractionAnswer(b, iid, "", by, cancel = true)
  true

proc bridgeInteractionsTsv*(b: ptr SharedBridge): string {.gcsafe.} =
  var outText = ""
  withLock b[].gate:
    outText = snapshotInteractionLinesLocked(b)
  outText

proc specFromUiRequest(req: ui.WizardInteractionRequest): GenericInteractionSpec =
  result.kind = req.kind
  result.prompt = req.prompt
  result.default = req.default
  result.required = req.required
  result.maxLen = req.maxLen
  result.multiline = req.multiline
  result.yesLabel = req.yesLabel
  result.noLabel = req.noLabel
  result.validate = req.validate
  for o in req.options:
    result.options.add((o.id, o.label))

proc waitGenericInteraction(b: ptr SharedBridge; iid: string;
                            interactive: bool): string =
  ## Block until the outstanding interaction resolves. In an interactive
  ## session the terminal stays a live answer path: a submitted line is
  ## routed to the same gate as a remote `POST /interactions/<iid>`, so a
  ## terminal/remote race still applies exactly the first valid answer.
  var done = false
  var outcome = ""
  var answer = ""
  while not done:
    var cancelShutdown = false
    withLock b[].gate:
      if getBuf(b[].cmdResIid) == iid:
        outcome = getBuf(b[].cmdResOutcome)
        answer = getBuf(b[].cmdResAnswer)
        done = true
      elif b[].shutdown.load(moAcquire):
        cancelShutdown = true
    if done: break
    if cancelShutdown:
      discard submitGenericInteractionAnswer(b, iid, "", "remote",
                                             cancel = true)
      continue
    if interactive:
      let ev = fatprompt.pollInputEvent()
      case ev.kind
      of ieLine, ieCommand:
        discard submitGenericInteractionAnswer(b, iid, ev.text, "terminal")
      of ieInterrupt, ieQuit:
        discard submitGenericInteractionAnswer(b, iid, "", "terminal",
                                               cancel = true)
      of ieNone:
        discard
    sleep(5)
  if outcome == "answered": return answer
  raise newException(minline.InputCancelled, "interaction cancelled")

proc waitTerminalInteraction(b: ptr SharedBridge; iid: string): string =
  ## Terminal poll variant kept non-gcsafe (it drains the input-thread
  ## event queue), used from the interactive controller thread.
  waitGenericInteraction(b, iid, interactive = true)

proc interactiveRpcInteractionPrompt*(req: ui.WizardInteractionRequest;
                                      command: string): string =
  ## One wizard field on an interactive session driven from the RPC side:
  ## publish the descriptor, wait for a terminal or remote answer, return
  ## the accepted value (raises InputCancelled on cancellation).
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    raise newException(minline.InputCancelled, "rpc inactive")
  let iid = openGenericInteraction(addr interactiveBridge,
                                   specFromUiRequest(req), command)
  if iid.len == 0:
    raise newException(minline.InputCancelled, "interaction busy")
  waitTerminalInteraction(addr interactiveBridge, iid)

proc interactiveRpcModalBegin*() =
  if interactiveBridgeInited:
    interactiveBridge.busy.store(true, moRelease)
    bridgePublishState(addr interactiveBridge)

proc interactiveRpcModalEnd*() =
  if interactiveBridgeInited:
    interactiveBridge.busy.store(false, moRelease)
    bridgePublishState(addr interactiveBridge)

proc interactiveRpcCancelInteraction*(by = "terminal"): bool =
  if not interactiveBridgeInited: return false
  cancelGenericInteraction(addr interactiveBridge, by)

proc headlessInteractionHook(b: ptr SharedBridge;
                             command: string): ui.WizardInteractionHook =
  let bridge = b
  let cmd = command
  result = proc(req: ui.WizardInteractionRequest): string =
    let iid = openGenericInteraction(bridge, specFromUiRequest(req), cmd)
    if iid.len == 0:
      raise newException(minline.InputCancelled, "interaction busy")
    waitGenericInteraction(bridge, iid, interactive = false)

proc bridgeSnapshotTsv(b: ptr SharedBridge): string {.gcsafe.} =
  ## `GET /snapshot`: one consistent point (contract §7.1). Every field, the
  ## watermark and the retained row records are read under the bridge lock,
  ## and a row record is committed in the same critical section as the
  ## `row` / `row_delta` event that carries it. Applying events with
  ## `seq > watermark` after this document therefore neither duplicates nor
  ## loses a row at any boundary: mid-stream, during a tool call, while idle,
  ## or while a permission ask is outstanding (which shows up both as an open
  ## `interaction` row and as its answerable descriptor).
  let nowSec = toUnix(getTime())
  withLock b[].gate:
    bridgePruneClientsLocked(b, nowSec)
    var clientCount = 0
    for i in 0 ..< MaxClients:
      if b[].clients.slots[i].active: inc clientCount
    let watermark = b[].events.nextSeq
    let initErr = getBuf(b[].initError)
    let truncated = b[].rows.dropped and b[].rows.count > 0
    var rowLines = ""
    var omittedBefore = "-"
    for offset in 0 ..< b[].rows.count:
      let idx = (b[].rows.head + offset) mod SnapshotRowKeep
      let slot = addr b[].rows.slots[idx]
      if not slot[].used: continue
      if offset == 0: omittedBefore = getBuf(slot[].rowId)
      rowLines.add snapshotRowLine(slot[]) & "\n"
    let interactionLines = snapshotInteractionLinesLocked(b)
    result = "snapshot\t" & $RemoteContractVersion & "\n" &
      "incarnation\t" & esc(getBuf(b[].incarnation)) & "\n" &
      "session_id\t" & esc(getBuf(b[].sessionId)) & "\n" &
      "cwd\t" & esc(getBuf(b[].cwd)) & "\n" &
      "model\t" & esc(getBuf(b[].model)) & "\n" &
      "mode\t" & (if b[].isInteractive: "interactive" else: "headless") & "\n" &
      "state\t" & bridgeStateStr(b, initErr) & "\n" &
      "turn\t" & $b[].turn & "\n" &
      "watermark\t" & $watermark & "\n" &
      "client_count\t" & $clientCount & "\n" &
      "rows_truncated\t" & (if truncated: "1" else: "0") & "\n" &
      "omitted_before\t" & esc(if truncated: omittedBefore else: "-") & "\n" &
      rowLines & interactionLines & "end_snapshot\t" & $watermark & "\n"

proc snapshotExtSupported(q: Table[string, string]): bool =
  ## `/snapshot` has one shape; an `ext` above the contract version is
  ## rejected, absent/`1`/`2` (and unparseable, as in v1) is accepted.
  let raw = q.getOrDefault("ext", "")
  if raw.len == 0: return true
  try: parseInt(raw) <= RemoteContractVersion
  except ValueError: true

proc parseExtQuery(q: Table[string, string]): tuple[ok: bool, ext2: bool] =
  ## `ext=2` opts into the v2 addition; absent/`1`/unparseable stays v1,
  ## a larger integer is rejected (same rule as the orchestrator's `parseExt`).
  let raw = q.getOrDefault("ext", "")
  if raw.len == 0: return (true, false)
  try:
    let v = parseInt(raw)
    if v > RemoteContractVersion: return (false, false)
    (true, v == RemoteContractVersion)
  except ValueError:
    (true, false)

type
  PromptPlan = object
    ## Result of one `POST /prompt` submission, shared by both hosts.
    status: HttpCode
    body: string
    op: string
    text: string          ## interpreted prompt/command text to deliver
    startHeadless: bool   ## headless accepted: caller starts the turn thread
    runCommand: bool      ## headless command accepted: caller dispatches it
    startWorker: bool      ## headless command the caller runs on the worker thread
    command: string
    v2: bool

  InterpretedInput = object
    ok: bool
    text: string
    isCommand: bool
    literal: bool         ## escaped command-like text: deliver as prompt
    kind: string          ## prompt | command
    commandName: string
    modal: bool           ## supported ckModal command executed via interactions
    worker: bool          ## headless command that runs a turn/model call on the worker
    reason: string
    unsupported: bool
    message: string

proc commandTokenName(c: string): string {.gcsafe.} =
  let sp = c.find(Whitespace)
  if sp < 0: c else: c[0 ..< sp]

proc commandCanonName(name: string): string {.gcsafe.} =
  var n = name
  if not n.startsWith(":!") and n.endsWith("!"): n = n[0 ..< ^1]
  {.cast(gcsafe).}:
    result = canonicalCommandName(n).canon

proc commandModalSupported(c, name: string; ck: CommandKind): bool {.gcsafe.} =
  ## ckModal commands with a meaningful remote equivalent: the provider
  ## wizards, whose fields become structured interactions. Anything else
  ## classified modal stays an explicit terminal-only error.
  if ck != ckModal: return false
  let canon = commandCanonName(name)
  let sp = c.find(Whitespace)
  let arg = if sp < 0: "" else: c[sp + 1 .. ^1].strip
  let parts = arg.splitWhitespace()
  case canon
  of ":provider":
    parts.len >= 1 and parts[0] in ["add", "edit", "update", "new", "pull"]
  else:
    false

proc commandTerminalOnly(c, name: string): bool {.gcsafe.} =
  ## Command forms whose effect needs an interactive terminal: the verbs that
  ## hand the screen to `$VISUAL/$EDITOR` over a mode, command-log or policy
  ## file. A remote frontend has no equivalent, so they stay explicit
  ## `not_supported` errors instead of a false success.
  let canon = commandCanonName(name)
  let sp = c.find(Whitespace)
  let arg = if sp < 0: "" else: c[sp + 1 .. ^1].strip
  let parts = arg.splitWhitespace()
  case canon
  of ":goal", ":cyber": parts.len > 0 and parts[0] == "edit"
  of ":cmd": parts.len > 0 and parts[^1] == "edit"
  of ":sandbox", ":sb": parts.len > 0 and parts[0] == "edit"
  else: false

proc commandRunsOnWorker(c, name: string; ck: CommandKind): bool {.gcsafe.} =
  ## Headless commands that run a turn or a model call of their own (a
  ## goal/cyber arm and its kickoff turn, `:clear <text>`, a `:btw` side
  ## question, `:summarize`, a bare `:retry`, `:resume <id>`) execute on the
  ## RPC worker thread so the HTTP event loop keeps serving control routes,
  ## snapshot reads and interaction answers while they run.
  let canon = commandCanonName(name)
  let sp = c.find(Whitespace)
  let arg = if sp < 0: "" else: c[sp + 1 .. ^1].strip
  let parts = arg.splitWhitespace()
  case canon
  of ":goal", ":cyber": ck == ckMutating
  of ":clear": arg.len > 0
  of ":btw": arg.len > 0
  of ":summarize": true
  of ":retry": parts.len == 0
  of ":resume": parts.len > 0
  else: false

proc commandNeedsController(c, name: string; ck: CommandKind): bool {.gcsafe.} =
  ## Headless forms whose remote equivalent is a route rather than a command:
  ## a typed `:detach` is the handoff (`POST /handoff`, lifecycle task).
  commandCanonName(name) == ":detach"

proc interpretRemoteInput(body: string; v2, headless: bool): InterpretedInput {.gcsafe.} =
  ## Remote input is interpreted exactly where a terminal line is: a
  ## `:command` line is classified with `ui.classifyCommand` and never
  ## forwarded to the model when unknown; everything else is a prompt. In
  ## v2 a single leading backslash escapes command-like text (`\:text` ->
  ## literal prompt `:text`) and the body is already verbatim.
  result.kind = "prompt"
  result.text = body
  if v2 and body.startsWith("\\:"):
    result.ok = true
    result.literal = true
    result.text = body[1 .. ^1]
    return
  var c = ""
  {.cast(gcsafe).}:
    c = colonForm(body).strip
  if c.len > 0 and c[0] == ':':
    var ck: CommandKind
    {.cast(gcsafe).}:
      ck = classifyCommand(body)
    let name = commandTokenName(c)
    result.isCommand = true
    result.kind = "command"
    result.commandName = name
    if ck == ckUnknown:
      result.ok = false
      result.unsupported = false
      result.reason = "unknown_command"
      result.message = "unknown command: " & c
      return
    if name.startsWith(":!"):
      result.ok = false
      result.unsupported = true
      result.reason = "shell"
      result.message = "shell commands are not available remotely"
      return
    if ck == ckQuit:
      result.ok = false
      result.unsupported = true
      result.reason = "terminal_only"
      result.message = "command exits the terminal: " & c
      return
    if ck == ckModal:
      if not commandModalSupported(c, name, ck):
        result.ok = false
        result.unsupported = true
        result.reason = "terminal_only"
        result.message = "command requires an interactive terminal: " & c
        return
      result.modal = true
    if name == ":computer" and not computerUseBuild:
      result.ok = false
      result.unsupported = true
      result.reason = "build_gated"
      result.message = "command is not compiled in: " & c
      return
    if headless and commandTerminalOnly(c, name):
      result.ok = false
      result.unsupported = true
      result.reason = "terminal_only"
      result.message = "command requires an interactive terminal: " & c
      return
    if headless and commandNeedsController(c, name, ck):
      result.ok = false
      result.unsupported = true
      result.reason = "controller_required"
      result.message = "command requires the interactive controller: " & c
      return
    result.ok = true
    result.worker = commandRunsOnWorker(c, name, ck)
    result.text = body
    return
  result.ok = true
  result.text = body

proc rejectPromptLocked(b: ptr SharedBridge; plan: var PromptPlan; op: string;
                        status: int; code, message, reason, extra: string;
                        now: int64) {.gcsafe.} =
  ## Record a v2 rejection under `op` (a retry replays it), publish the
  ## `input_rejected` event, and fill the response.
  var body = "error\t" & code & "\tmessage=" & esc(message) &
    "\treason=" & esc(reason)
  if extra.len > 0: body.add "\t" & extra
  if op.len > 0: body.add "\top=" & esc(op)
  body.add "\n"
  if op.len > 0:
    opDedupRecordLocked(b, op, false, status, body, 0, 0, 0, now)
    let payload = "op=" & esc(op) & "\treason=" & esc(reason) &
      "\tdetail=" & esc(message)
    bridgePushEventLocked(b, "input_rejected", payload)
  plan.status = HttpCode(status)
  plan.body = body

proc submitRemoteInput(b: ptr SharedBridge; headless, hasSession: bool;
                       initErr, rawBody: string;
                       q: Table[string, string]): PromptPlan {.gcsafe.} =
  ## Shared `POST /prompt` interpretation for the interactive and headless
  ## hosts. v1 (no `ext=2`) keeps the legacy bodies and ordering with the one
  ## hard-constraint fix that unknown colon commands are rejected; v2 adds
  ## verbatim bodies, command detection, operation ids, queue positions,
  ## bounded dedup and the `input_accepted` / `input_rejected` events.
  let ex = parseExtQuery(q)
  if not ex.ok:
    result.status = Http400
    result.body = "error\tnot_supported\tmessage=ext unsupported\treason=ext\n"
    return
  result.v2 = ex.ext2
  let v2 = ex.ext2
  let now = toUnix(getTime())
  var op = ""
  if v2:
    let rawOp = q.getOrDefault("op", "")
    if rawOp.len > 0:
      if rawOp.len > 64 or not rawOp.allCharsInSet(
          {'A'..'Z', 'a'..'z', '0'..'9', '_', '.', '-'}):
        result.status = Http400
        result.body = "error\tinvalid_input\tmessage=invalid op id\treason=op_id\n"
        return
      op = rawOp
    else:
      op = "op-" & generateHexToken(8)
    result.op = op
    var dupIdx = -1
    withLock b[].gate:
      dupIdx = opDedupFindLocked(b, op, now)
      if dupIdx >= 0:
        if b[].ops[dupIdx].accepted:
          result.status = Http200
          result.body = &"duplicate\top={esc(op)}\t" &
            &"queue_pos={b[].ops[dupIdx].queuePos}\t" &
            &"turn={b[].ops[dupIdx].turn}\tseq={b[].ops[dupIdx].seq}\n"
        else:
          result.status = HttpCode(b[].ops[dupIdx].status)
          result.body = getBuf(b[].ops[dupIdx].body)
        return

  if not v2:
    # ---- v1: legacy bodies and ordering, minus unknown-command forwarding ----
    let body = rawBody.strip
    if headless:
      if not hasSession:
        result.status = Http500
        result.body = "error: " & initErr & "\n"
        return
      if body.len == 0 and not allowEmptyPromptEnabled:
        result.status = Http400
        result.body = "error: empty prompt\n"
        return
      if b[].busy.load(moAcquire):
        result.status = Http409
        result.body = "busy\n"
        return
      let interp = interpretRemoteInput(body, v2 = false, headless = true)
      if not interp.ok:
        result.status = if interp.unsupported: Http501 else: Http400
        result.body = "error: " & interp.message & "\n"
        return
      if interp.isCommand:
        if interp.modal or interp.worker:
          if b[].busy.exchange(true):
            result.status = Http409
            result.body = "busy\n"
            return
          result.status = Http200
          result.body = "started\n"
          result.startWorker = true
          result.command = interp.text
          return
        result.status = Http200
        result.body = "started\n"
        result.runCommand = true
        result.command = interp.text
        return
      withLock b[].gate:
        if b[].busy.exchange(true):
          result.status = Http409
          result.body = "busy\n"
          return
      result.status = Http200
      result.body = "started\n"
      result.text = interp.text
      result.startHeadless = true
      return
    # interactive v1
    if b[].busy.load(moAcquire):
      result.status = Http409
      result.body = "busy\n"
      return
    if body.len == 0 and not allowEmptyPromptEnabled:
      result.status = Http400
      result.body = "error: empty prompt\n"
      return
    let interp = interpretRemoteInput(body, v2 = false, headless = false)
    if not interp.ok:
      result.status = if interp.unsupported: Http501 else: Http400
      result.body = "error: " & interp.message & "\n"
      return
    withLock b[].gate:
      var qp = 0
      if not bridgePromptPushLocked(b, interp.text, body.len == 0, false, interp.modal, qp):
        result.status = Http409
        result.body = "queue full\n"
        return
    result.status = Http200
    result.body = "started\n"
    return

  # ---- v2 ----
  withLock b[].gate:
    if headless and not hasSession:
      rejectPromptLocked(b, result, op, 500, "internal_error",
        "no session: " & initErr, "init_error",
        "detail=" & esc(initErr), now)
      return
    if rawBody.len == 0:
      rejectPromptLocked(b, result, op, 400, "invalid_input",
        "empty prompt", "empty", "", now)
      return
  let interp = interpretRemoteInput(rawBody, v2 = true, headless = headless)
  if not interp.ok:
    withLock b[].gate:
      if interp.reason == "unknown_command":
        rejectPromptLocked(b, result, op, 400, "invalid_input",
          interp.message, "unknown_command",
          "command=" & esc(interp.commandName), now)
      else:
        rejectPromptLocked(b, result, op, 501, "not_supported",
          interp.message, interp.reason,
          "command=" & esc(interp.commandName), now)
    return

  withLock b[].gate:
    # A concurrent duplicate cannot slip in between requests on one host
    # (the handlers have no await before this point), but re-checking here
    # keeps the record first-write-wins if another host shares the bridge.
    let dupIdx = opDedupFindLocked(b, op, now)
    if dupIdx >= 0:
      if b[].ops[dupIdx].accepted:
        result.status = Http200
        result.body = &"duplicate\top={esc(op)}\t" &
          &"queue_pos={b[].ops[dupIdx].queuePos}\t" &
          &"turn={b[].ops[dupIdx].turn}\tseq={b[].ops[dupIdx].seq}\n"
      else:
        result.status = HttpCode(b[].ops[dupIdx].status)
        result.body = getBuf(b[].ops[dupIdx].body)
      return
    if headless:
      if interp.isCommand:
        if interp.modal or interp.worker:
          if b[].busy.exchange(true):
            rejectPromptLocked(b, result, op, 409, "busy",
              "session is busy", "running", "", now)
            return
          let targetTurn = b[].turn + 1
          let seq = b[].events.nextSeq + 1
          bridgePushEventLocked(b, "input_accepted",
            "op=" & esc(op) & "\tqueue_pos=0\tkind=" & esc(interp.kind) &
            "\tturn=" & $targetTurn)
          opDedupRecordLocked(b, op, true, 200, "", 0, targetTurn, seq, now)
          result.status = Http200
          result.body = &"accepted\top={esc(op)}\tqueue_pos=0\t" &
            &"turn={targetTurn}\tseq={seq}\n"
          result.op = op
          result.startWorker = true
          result.command = interp.text
          return
        if b[].busy.load(moAcquire):
          rejectPromptLocked(b, result, op, 409, "busy",
            "session is busy", "running", "", now)
          return
        let targetTurn = b[].turn + 1
        let seq = b[].events.nextSeq + 1
        bridgePushEventLocked(b, "input_accepted",
          "op=" & esc(op) & "\tqueue_pos=0\tkind=" & esc(interp.kind) &
          "\tturn=" & $targetTurn)
        opDedupRecordLocked(b, op, true, 200, "", 0, targetTurn, seq, now)
        result.status = Http200
        result.body = &"accepted\top={esc(op)}\tqueue_pos=0\t" &
          &"turn={targetTurn}\tseq={seq}\n"
        result.op = op
        result.runCommand = true
        result.command = interp.text
        return
      if b[].busy.exchange(true):
        rejectPromptLocked(b, result, op, 409, "busy",
          "session is busy", "running", "", now)
        return
      let targetTurn = b[].turn + 1
      let seq = b[].events.nextSeq + 1
      bridgePushEventLocked(b, "input_accepted",
        "op=" & esc(op) & "\tqueue_pos=0\tkind=" & esc(interp.kind) &
        "\tturn=" & $targetTurn)
      opDedupRecordLocked(b, op, true, 200, "", 0, targetTurn, seq, now)
      result.status = Http200
      result.body = &"accepted\top={esc(op)}\tqueue_pos=0\t" &
        &"turn={targetTurn}\tseq={seq}\n"
      result.text = interp.text
      result.startHeadless = true
      return
    # interactive
    var qp = 0
    if not bridgePromptPushLocked(b, interp.text, false, interp.literal,
                                  interp.modal, qp, op):
      rejectPromptLocked(b, result, op, 409, "busy",
        "prompt queue full", "queue_full",
        "queue_cap=" & $PromptQueueCap, now)
      return
    let targetTurn = b[].turn + (if qp > 0: int64(qp) else: 1'i64)
    let seq = b[].events.nextSeq + 1
    bridgePushEventLocked(b, "input_accepted",
      "op=" & esc(op) & "\tqueue_pos=" & $qp &
      "\tkind=" & esc(interp.kind) & "\tturn=" & $targetTurn)
    opDedupRecordLocked(b, op, true, 200, "", qp, targetTurn, seq, now)
    result.status = Http200
    result.body = &"accepted\top={esc(op)}\tqueue_pos={qp}\t" &
      &"turn={targetTurn}\tseq={seq}\n"

proc handleBridgeCommon(b: ptr SharedBridge; req: Request; path: string;
                        q: Table[string, string]): Future[bool] {.async, gcsafe.} =
  ## Handle endpoints shared identically by headless and interactive modes.
  ## Returns true when handled.
  case req.reqMethod
  of HttpGet:
    case path
    of "/id":
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      var cwd, model, sid, initErr, inc: string
      var watermark = 0'i64
      withLock b[].gate:
        cwd = getBuf(b[].cwd)
        model = getBuf(b[].model)
        sid = getBuf(b[].sessionId)
        initErr = getBuf(b[].initError)
        if ex.ext2:
          inc = getBuf(b[].incarnation)
          watermark = b[].events.nextSeq
      let busyStr = if b[].busy.load(moAcquire): "1" else: "0"
      let state = bridgeStateStr(b, initErr)
      let mode = if b[].isInteractive: "interactive" else: "headless"
      let nClients = bridgeActiveClientCount(b)
      var row = &"{getCurrentProcessId()}\t{esc(cwd)}\t{esc(model)}\t{busyStr}\t" &
        &"{buildversion.version()}\t{esc(sid)}\t{esc(initErr)}\t" &
        &"{state}\t{mode}\t{nClients}"
      if ex.ext2:
        row.add &"\t{esc(inc)}\t{$RemoteContractVersion}\t{watermark}"
      await textResp(req, Http200, row & "\n")
      return true
    of "/capabilities":
      await textResp(req, Http200, bridgeCapabilitiesTsv(b))
      return true
    of "/session/summary":
      await textResp(req, Http200, bridgeSummaryTsv(b))
      return true
    of "/snapshot":
      if not snapshotExtSupported(q):
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
      else:
        await textResp(req, Http200, bridgeSnapshotTsv(b))
      return true
    of "/interactions":
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
      else:
        await textResp(req, Http200, bridgeInteractionsTsv(b))
      return true
    of "/events":
      let cid = q.getOrDefault("cid", "")
      if cid.len > 0:
        bridgeTouchClient(b, cid)
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      if not ex.ext2:
        # v1 wire behaviour, byte-identical: junk `after` becomes 0 and an
        # evicted gap is silent.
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
      # v2 cursor semantics (docs/remote-frontend.md §5.3).
      let incParam = q.getOrDefault("inc", "")
      if incParam.len > 0:
        var mine: string
        withLock b[].gate:
          mine = getBuf(b[].incarnation)
        if incParam != mine:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=incarnation mismatch\t" &
            &"current_inc={esc(mine)}\n")
          return true
      if q.getOrDefault("seq", "") == "1":
        await textResp(req, Http200, $bridgeLatestSeq(b) & "\n")
        return true
      let rawAfter = q.getOrDefault("after", "")
      var after = 0'i64
      if rawAfter.len == 0:
        after = 0
      elif rawAfter == "now":
        after = bridgeLatestSeq(b)
      else:
        try:
          after = parseBiggestInt(rawAfter)
        except ValueError:
          await textResp(req, Http400,
            "error\tinvalid_input\tmessage=invalid cursor\treason=cursor\n")
          return true
        if after < 0:
          await textResp(req, Http400,
            "error\tinvalid_input\tmessage=invalid cursor\treason=cursor\n")
          return true
      let deadline = getTime() + initDuration(milliseconds = PollBudgetMs)
      while true:
        # Re-checked every slice: a poll that waits while more than a full
        # ring passes by must report the gap instead of skipping rows.
        let ck = bridgeCursorCheck(b, after)
        if not ck.ok:
          await textResp(req, ck.code, ck.body)
          break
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
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      let v2 = ex.ext2
      let incParam = q.getOrDefault("inc", "")
      if incParam.len > 0:
        var mine: string
        withLock b[].gate:
          mine = getBuf(b[].incarnation)
        if incParam != mine:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=incarnation mismatch\t" &
            &"current_inc={esc(mine)}\n")
          return true
      let raw = req.body.strip(chars = {'\r', '\n'})
      let tab = raw.find('\t')
      let askId = if tab >= 0: unescCell(raw[0 ..< tab]).strip else: ""
      let ans = if tab >= 0: unescCell(raw[tab + 1 .. ^1]).strip
                else: raw.strip
      if raw.len == 0 or (tab >= 0 and ans.len == 0):
        if v2:
          await textResp(req, Http400,
            "error\tinvalid_input\tmessage=empty reply\treason=empty\n")
        else:
          await textResp(req, Http400, "error: empty reply\n")
        return true
      if askId.len == 0:
        if v2:
          await textResp(req, Http400,
            "error\tinvalid_input\tmessage=missing ask id\treason=missing_id\n")
        else:
          await textResp(req, Http400, "error: missing ask id\n")
        return true
      let parsed = canonicalAskAnswer(ans)
      if not parsed.ok:
        if v2:
          await textResp(req, Http400,
            &"error\tinvalid_input\tmessage=invalid answer\t" &
            &"reason=invalid_answer\task={esc(askId)}\n")
        else:
          await textResp(req, Http400, "error: invalid answer\n")
        return true
      let token = parsed.token
      # The answer is matched against the currently outstanding ask before
      # anything is posted to the gate: an ask id that is not the armed one
      # can never resolve the outstanding ask, and the generation check at
      # the gate keeps a validation/answer race from landing on the next
      # ask either (docs/remote-frontend.md §11.1).
      var pendingIid, lastIid, lastOutcome: string
      var pendingGen = 0
      var wideOffered = false
      withLock b[].gate:
        pendingIid = getBuf(b[].pendingAskId)
        pendingGen = b[].pendingAskGen
        wideOffered = b[].pendingAskWideOffered
        lastIid = getBuf(b[].lastAskIid)
        lastOutcome = getBuf(b[].lastAskOutcome)
      if pendingIid.len == 0:
        let reason =
          if askId == lastIid and lastIid.len > 0:
            (if lastOutcome == "expired": "expired" else: "resolved")
          else: "unknown"
        if v2:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=no pending ask\treason={reason}\t" &
            &"ask={esc(askId)}\n")
        else:
          await textResp(req, Http404, "no_pending_ask\n")
        return true
      if askId != pendingIid:
        if v2:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=stale ask\treason=unknown\t" &
            &"ask={esc(askId)}\tcurrent={esc(pendingIid)}\n")
        else:
          await textResp(req, Http404, "no_pending_ask\n")
        return true
      if token == "allow-dir" and not wideOffered:
        # Never widen: the directory/domain grant was not offered for this
        # ask, so `allow-dir` changes nothing and the ask stays armed.
        if v2:
          await textResp(req, Http400,
            &"error\tinvalid_input\tmessage=wide scope not offered\t" &
            &"reason=no_wide_scope\tiid={esc(pendingIid)}\n")
        else:
          await textResp(req, Http400, "error: no_wide_scope\n")
        return true
      if not postAskDecision(token, pendingGen):
        if v2:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=stale ask\treason=expired\t" &
            &"ask={esc(askId)}\n")
        else:
          await textResp(req, Http404, "no_pending_ask\n")
        return true
      # The gate's waiting owner publishes the resolution (its single
      # accepted decision, with the answer and the side it came from) via
      # mirrorAskResolved: this handler never publishes a second one.
      if v2:
        await textResp(req, Http200,
          &"answered\tiid={esc(pendingIid)}\tanswer={esc(token)}\t" &
          &"outcome=answered\n")
      else:
        await textResp(req, Http200, "ok\n")
      return true
    elif path.startsWith("/interactions/"):
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      var tail = path["/interactions/".len .. ^1]
      var cancel = q.getOrDefault("cancel", "") in ["1", "true", "yes"]
      if tail.endsWith("/cancel"):
        cancel = true
        tail = tail[0 ..< tail.len - "/cancel".len]
      let iid = unpercent(tail)
      if iid.len == 0:
        await textResp(req, Http400,
          "error\tinvalid_input\tmessage=missing interaction id\t" &
          "reason=missing_id\n")
        return true
      let incParam = q.getOrDefault("inc", "")
      if incParam.len > 0:
        var mine: string
        withLock b[].gate:
          mine = getBuf(b[].incarnation)
        if incParam != mine:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=incarnation mismatch\t" &
            &"reason=incarnation\tiid={esc(iid)}\t" &
            &"current_inc={esc(mine)}\n")
          return true
      # A permission ask id is also answerable on this route (contract
      # §10.2); its decision goes through the same generation-checked gate.
      var permGen = 0
      var wideOffered = false
      var isPerm = false
      withLock b[].gate:
        if getBuf(b[].pendingAskId) == iid:
          isPerm = true
          permGen = b[].pendingAskGen
          wideOffered = b[].pendingAskWideOffered
      if isPerm:
        if cancel:
          if not postAskDecision("cancel", permGen):
            await textResp(req, Http409,
              &"error\tstale_target\tmessage=stale ask\treason=expired\t" &
              &"iid={esc(iid)}\n")
            return true
          await textResp(req, Http200,
            &"cancelled\tiid={esc(iid)}\toutcome=cancelled\n")
          return true
        let parsed = canonicalAskAnswer(req.body.strip)
        if not parsed.ok:
          await textResp(req, Http400,
            &"error\tinvalid_input\tmessage=invalid answer\t" &
            &"reason=invalid_answer\tiid={esc(iid)}\n")
          return true
        if parsed.token == "allow-dir" and not wideOffered:
          await textResp(req, Http400,
            &"error\tinvalid_input\tmessage=wide scope not offered\t" &
            &"reason=no_wide_scope\tiid={esc(iid)}\n")
          return true
        if not postAskDecision(parsed.token, permGen):
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=stale ask\treason=expired\t" &
            &"iid={esc(iid)}\n")
          return true
        await textResp(req, Http200,
          &"answered\tiid={esc(iid)}\tanswer={esc(parsed.token)}\t" &
          &"outcome=answered\n")
        return true
      let ans = submitGenericInteractionAnswer(b, iid, req.body,
                                               by = "remote", cancel = cancel)
      await textResp(req, HttpCode(ans.status), ans.body)
      return true
    elif path == "/cancel":
      let ex = parseExtQuery(q)
      if not ex.ok:
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      var mine: string
      var curTurn: int64
      var turnStarted: int64
      withLock b[].gate:
        mine = getBuf(b[].incarnation)
        curTurn = b[].turn
        turnStarted = b[].turnStartedMs
      let incParam = q.getOrDefault("inc", "")
      if incParam.len > 0 and incParam != mine:
        await textResp(req, Http409,
          &"error\tstale_target\tmessage=incarnation mismatch\t" &
          &"reason=incarnation\tcurrent_inc={esc(mine)}\n")
        return true
      let turnRaw = q.getOrDefault("turn", "")
      if turnRaw.len > 0:
        var reqTurn: int64
        try:
          reqTurn = parseBiggestInt(turnRaw)
        except ValueError:
          await textResp(req, Http400,
            "error\tinvalid_input\tmessage=invalid turn\treason=turn\n")
          return true
        let effectiveTurn =
          if b[].busy.load(moAcquire) and turnStarted == 0:
            curTurn + 1
          else:
            curTurn
        if reqTurn != effectiveTurn:
          await textResp(req, Http409,
            &"error\tstale_target\tmessage=turn mismatch\treason=turn\t" &
            &"turn={effectiveTurn}\n")
          return true
      let cancelledInteraction = cancelGenericInteraction(b, "remote")
      if cancelledInteraction:
        await textResp(req, Http200, "ok\n")
      elif b[].busy.load(moAcquire):
        if b[].isInteractive:
          b[].cancelRequested.store(true, moRelease)
        requestTurnInterrupt("rpc-cancel")
        await textResp(req, Http200, "ok\n")
      else:
        await textResp(req, Http200, "idle\n")
      return true
    elif path == "/session/terminate":
      if not snapshotExtSupported(q):
        await textResp(req, Http400,
          "error\tnot_supported\tmessage=ext unsupported\treason=ext\n")
        return true
      var mine: string
      withLock b[].gate:
        mine = getBuf(b[].incarnation)
      let incParam = q.getOrDefault("inc", "")
      if incParam.len == 0:
        await textResp(req, Http400,
          "error\tinvalid_input\tmessage=missing incarnation\t" &
          "reason=missing_inc\n")
        return true
      if incParam != mine:
        await textResp(req, Http409,
          &"error\tstale_target\tmessage=incarnation mismatch\t" &
          &"reason=incarnation\tcurrent_inc={esc(mine)}\n")
        return true
      discard cancelGenericInteraction(b, "session")
      if askGateArmed():
        postAskCancel(askGateGeneration(), via = "session")
      withLock b[].gate:
        bridgeDrainQueueRejectedLocked(b, "cancelled", "terminated")
        setBuf(b[].handoffMode, "")
      b[].terminateRequested.store(true, moRelease)
      b[].handoffForce.store(true, moRelease)
      b[].handoffRequested.store(true, moRelease)
      if b[].busy.load(moAcquire):
        requestTurnInterrupt("rpc-terminate")
      await textResp(req, Http200, "terminated\n")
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
          let plan = submitRemoteInput(b, headless = false, hasSession = true,
                                       initErr = "", req.body, q)
          await textResp(req, plan.status, plan.body)
        of "/cancel":
          let cancelledInteraction = cancelGenericInteraction(b, "remote")
          if cancelledInteraction:
            await textResp(req, Http200, "ok\n")
          elif b[].busy.load(moAcquire):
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
      # In-flight long polls wake on the shutdown flag inside one poll slice;
      # give them that slice so they answer before the listener goes away.
      for _ in 0 ..< 3:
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
  interactiveBridge.terminateRequested.store(false, moRelease)
  interactiveBridge.cancelRequested.store(false, moRelease)
  withLock interactiveBridge.gate:
    setBuf(interactiveBridge.token, tok)
    setBuf(interactiveBridge.cwd, cwd)
    setBuf(interactiveBridge.model, model)
    setBuf(interactiveBridge.sessionId, sessionId)
    setBuf(interactiveBridge.initError, "")
    setBuf(interactiveBridge.scrollback, scrollbackTsv)
    setBuf(interactiveBridge.incarnation, generateHexToken(16))
    setBuf(interactiveBridge.firstPrompt, "")
    setBuf(interactiveBridge.pendingAskId, "")
    interactiveBridge.firstPromptTruncated.store(false, moRelease)
    interactiveBridge.lastActivitySeq = 0
    interactiveBridge.lastActivityTs = 0
    bridgeResetSemanticLocked(addr interactiveBridge)
  installSemanticToolHooks(addr interactiveBridge)
  bridgeSetFirstPrompt(addr interactiveBridge,
                       firstUserPromptFromScrollback(scrollbackTsv))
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
  if updateScrollback:
    bridgeSetFirstPrompt(addr interactiveBridge,
                         firstUserPromptFromScrollback(scrollbackTsv))
  if sidChanged:
    let p = interactiveBridge.port.load(moAcquire)
    if p > 0:
      try: writeRegistry(p, cwd, sessionId, "interactive", tok)
      except CatchableError: discard
  bridgePublishState(addr interactiveBridge)

proc interactiveRpcPushEvent*(kind, text: string) {.gcsafe.} =
  {.cast(gcsafe).}:
    if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
      return
    bridgePushEvent(addr interactiveBridge, kind, text)

proc interactiveRpcCommandOutput*(command: string; ok: bool; text: string)
                                 {.gcsafe.} =
  ## Semantic `command_output` row for a colon command the REPL executed:
  ## the visible command body, never the terminal rendering.
  {.cast(gcsafe).}:
    if not interactiveBridgeInited or
        not interactiveBridge.active.load(moAcquire):
      return
    publishCommandOutput(addr interactiveBridge, command, ok, text)

proc interactiveRpcPopPrompt*(text: var string; isContinue: var bool;
                              literal: var bool; modal: var bool): bool =
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return false
  bridgePopPrompt(addr interactiveBridge, text, isContinue, literal, modal)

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

proc interactiveRpcTerminatePending*(): bool =
  if not interactiveBridgeInited: return false
  interactiveBridge.terminateRequested.load(moAcquire)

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

proc interactiveRpcAskArmed*(gen: int; desc: AskDescriptor) =
  ## The ask gate armed a card: mint the ask's opaque interaction id, record
  ## the descriptor (operation, target and exact grant scopes) and publish
  ## the `ask` event to every client of the session. `gen` is the terminal
  ## gate's generation, carried for correlation and diagnostics only.
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  withLock interactiveBridge.gate:
    let iid = mintAskIidLocked(addr interactiveBridge)
    setBuf(interactiveBridge.pendingAskId, iid)
    setBuf(interactiveBridge.pendingAskText, desc.prompt)
    interactiveBridge.pendingAskGen = gen
    setBuf(interactiveBridge.pendingAskOp, desc.operation)
    setBuf(interactiveBridge.pendingAskTarget, desc.target)
    setBuf(interactiveBridge.pendingAskScope, desc.scope)
    setBuf(interactiveBridge.pendingAskWideScope, desc.wideScope)
    interactiveBridge.pendingAskWideOffered = desc.wideOffered
    interactiveBridge.pendingAskReadOnly = desc.readOnly
    interactiveBridge.waitingAsk.store(true, moRelease)
    bridgePushEventLocked(addr interactiveBridge, "ask",
                          iid & "\t" & desc.prompt)
    emitPermissionInteractionEventLocked(addr interactiveBridge)
    bridgePublishStateLocked(addr interactiveBridge)

proc interactiveRpcAskResolved*(res: AskResolution) =
  ## The ask gate resolved a card: publish the resolution once to every
  ## client of the session. The outcome, answer and answering side come from
  ## the one submission the gate accepted (or from its timeout/cancel), never
  ## from a second channel, so a race between a terminal and a remote answer
  ## produces exactly one resolution.
  if not interactiveBridgeInited or not interactiveBridge.active.load(moAcquire):
    return
  var payload = ""
  var iid = ""
  withLock interactiveBridge.gate:
    iid = getBuf(interactiveBridge.pendingAskId)
    if iid.len > 0:
      # `scope` is what `allow` grants, `actual_scope` the scope this
      # resolution really granted (`allow-dir`'s wide scope, or nothing when
      # the answer granted nothing): both travel so a client, and the
      # orchestrator-wide feed, can tell intent from outcome.
      let allowScope = getBuf(interactiveBridge.pendingAskScope)
      let wideScope = getBuf(interactiveBridge.pendingAskWideScope)
      let actualScope =
        if res.answer == "allow-dir": wideScope
        elif res.answer == "allow": allowScope
        else: ""
      payload = "iid=" & esc(iid) &
        "\toutcome=" & esc(res.outcome) &
        "\tanswer=" & esc(res.answer) &
        "\tby=" & esc(res.by) &
        "\toperation=" & esc(getBuf(interactiveBridge.pendingAskOp)) &
        "\ttarget=" & esc(getBuf(interactiveBridge.pendingAskTarget)) &
        "\tscope=" & esc(allowScope) &
        "\tactual_scope=" & esc(actualScope) &
        "\twide_scope=" & esc(wideScope) &
        "\tgen=" & $res.gen
  if iid.len == 0:
    interactiveBridge.waitingAsk.store(false, moRelease)
    bridgePublishState(addr interactiveBridge)
    return
  bridgePushEvent(addr interactiveBridge, "ask_resolved", payload)
  bridgePublishState(addr interactiveBridge)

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
  if st.s != nil:
    bridgeSetFirstPrompt(st.bridge, firstUserPromptFromMessages(st.s.messages))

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
      experimental: st.experimental,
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

proc runRpcTurnHook(b: ptr SharedBridge; sPtr: ptr AgentSessionObj)
                      {.gcsafe.} =
  ## The turn's event sink: the one mapping from a model/tool event to the
  ## session's event ring and semantic rows. Installed for ordinary turns and
  ## for worker-thread commands that run a turn of their own (a goal/cyber
  ## kickoff, `:clear <text>`, a bare `:retry`).
  sPtr[].onEvent = proc(ev: AgentEvent) =
    case ev.kind
    of aevDelta:
      b[].retrying.store(false, moRelease)
      bridgePushEvent(b, "delta", ev.text)
      bridgePublishState(b)
    of aevReasoning:
      bridgePushEvent(b, "reasoning", ev.text)
    of aevTool:
      if ev.text.startsWith("● ") or ev.text.startsWith("❯ ") or
          isEmptyReplyMsg(ev.text):
        return
      if ev.text.startsWith("» ") or ev.text.startsWith("⚑ ") or
          ev.text.startsWith("◈ "):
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
      bridgePublishState(b)
    of aevNotice:
      bridgePushEvent(b, "notice", ev.text)
    of aevError:
      bridgePushError(b, "provider", ev.text)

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
  runRpcTurnHook(b, sPtr)
  try:
    discard promptPtr(sPtr, promptText)
    bridgePushEvent(b, "end", "end_turn")
  except AgentError as e:
    if isInterruptedMsg(e.msg):
      bridgePushEvent(b, "end", "cancelled")
    else:
      bridgePushError(b, "turn", e.msg)
      bridgePushEvent(b, "end", "error")
  except CatchableError as e:
    bridgePushError(b, "internal", e.msg)
    bridgePushEvent(b, "end", "error")
  finally:
    sPtr[].onEvent = nil
    b[].retrying.store(false, moRelease)
    # Refresh committed scrollback snapshot before releasing busy.
    let scroll = formatScrollbackTsv(sPtr[].messages)
    withLock b[].gate:
      setBuf(b[].scrollback, scroll)
    bridgeSetFirstPrompt(b, firstUserPromptFromMessages(sPtr[].messages))
    b[].busy.store(false, moRelease)
    bridgePublishState(b)

proc runRpcWorkerCommand(job: RpcJob) =
  ## Execute a remotely requested headless command on the worker thread: the
  ## `ckModal` provider wizards (their `ui.wizardInteractionHook` becomes the
  ## interaction gate, every wizard field published as a choice/confirm/text
  ## descriptor and answered over HTTP) and the commands that run a turn or a
  ## model call of their own (`:goal`/`:cyber` arms and their kickoff turns,
  ## `:clear <text>`, `:btw`, `:summarize`, bare `:retry`, `:resume <id>`).
  ## Runs off the event loop so interaction answers, snapshot reads and
  ## control routes stay responsive while it works.
  let st = job.stPtr
  let b = st[].bridge
  var cmd = ""
  if job.textLen > 0 and job.textBuf != nil:
    cmd = newString(job.textLen)
    copyMem(addr cmd[0], job.textBuf, job.textLen)
  if job.textBuf != nil:
    deallocShared(job.textBuf)
  var ok = false
  var cmdBody = ""
  let prevHook = ui.wizardInteractionHook
  try:
    {.cast(gcsafe).}:
      ui.wizardInteractionHook = headlessInteractionHook(b, cmd)
    if st[].s == nil:
      cmdBody = "no session: " & st[].initError
    else:
      {.cast(gcsafe).}:
        runRpcTurnHook(b, addr st[].s[])
      try:
        {.cast(gcsafe).}:
          let cs = st[].s.commandStatus(cmd, allowModal = true)
          ok = cs.ok
          cmdBody = cs.body
      except AgentError as e:
        cmdBody = e.msg
      except minline.InputCancelled:
        discard
      except CatchableError as e:
        cmdBody = "error: " & e.msg
  finally:
    ui.wizardInteractionHook = prevHook
    discard cancelGenericInteraction(b, "remote")
    publishCommandOutput(b, cmd, ok, cmdBody)
    try:
      {.cast(gcsafe).}:
        if st[].s != nil:
          st[].s.onEvent = nil
          let model = st[].s.profile.model
          let messages = st[].s.messages
          let scroll = formatScrollbackTsv(messages)
          let sid = sessionIdFromPath(st[].s.state.savePath)
          let swapped = sid.len > 0 and sid != st[].sessionId
          if swapped: st[].sessionId = sid
          withLock b[].gate:
            setBuf(b[].scrollback, scroll)
            setBuf(b[].model, model)
            if swapped: setBuf(b[].sessionId, sid)
          if swapped:
            # `:resume <id>` swapped the whole conversation in place: report
            # the new session id on the registry row and replay the resumed
            # transcript into the row history, the twin of the terminal
            # controller's replay into scrollback.
            writeRegistry(headlessBoundPort, st[].cwd, st[].sessionId,
                          "headless", headlessToken)
            bridgeReplaceFirstPrompt(b, firstUserPromptFromMessages(messages))
            bridgeReplayHistoryRows(b, messages)
          else:
            bridgeSetFirstPrompt(b, firstUserPromptFromMessages(messages))
    except CatchableError:
      discard
    b[].busy.store(false, moRelease)
    bridgePublishState(b)

proc rpcTurnThread(job: RpcJob) {.thread.} =
  {.cast(gcsafe).}:
    if job.workerCommand: runRpcWorkerCommand(job)
    else: runRpcTurn(job)

proc startTurnClaimed(st: RpcState; text: string) =
  ## Start the turn worker with `busy` already claimed by the caller.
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
    bridgePublishState(st.bridge)
    raise
  st.workerStarted = true
  bridgePublishState(st.bridge)

proc startWorkerCommand(st: RpcState; cmd: string) =
  ## Start the worker-command thread with `busy` already claimed by the caller.
  if st.workerStarted:
    joinThread(st.worker)
    st.workerStarted = false
  var buf: cstring = nil
  if cmd.len > 0:
    buf = cast[cstring](allocShared0(cmd.len + 1))
    copyMem(buf, unsafeAddr cmd[0], cmd.len)
  try:
    createThread(st.worker, rpcTurnThread,
                 RpcJob(stPtr: addr st[], textBuf: buf, textLen: cmd.len,
                        workerCommand: true))
  except CatchableError:
    if buf != nil: deallocShared(buf)
    st.bridge[].busy.store(false, moRelease)
    bridgePublishState(st.bridge)
    raise
  st.workerStarted = true
  bridgePublishState(st.bridge)

proc startTurn(st: RpcState; text: string): bool =
  if st.bridge[].busy.exchange(true): return false
  startTurnClaimed(st, text)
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
      let plan = submitRemoteInput(b, headless = true, hasSession = st.s != nil,
                                   initErr = st.initError, req.body, q)
      if plan.runCommand:
        var ok = false
        var cmdBody = ""
        if st.s == nil:
          cmdBody = "no session: " & st.initError
        else:
          try:
            {.cast(gcsafe).}:
              let cs = st.s.commandStatus(plan.command)
              ok = cs.ok
              cmdBody = cs.body
          except AgentError as e:
            cmdBody = e.msg
          except CatchableError as e:
            cmdBody = "error: " & e.msg
        publishCommandOutput(b, plan.command, ok, cmdBody)
        try:
          {.cast(gcsafe).}:
            syncHeadlessMeta(st)
        except CatchableError:
          discard
      if plan.startHeadless:
        try:
          startTurnClaimed(st, plan.text)
        except CatchableError as e:
          withLock b[].gate:
            b[].busy.store(false, moRelease)
            if plan.op.len > 0:
              let payload = "op=" & esc(plan.op) &
                "\treason=internal\tdetail=" & esc(e.msg)
              bridgePushEventLocked(b, "input_rejected", payload)
          if plan.v2:
            await textResp(req, Http500,
              &"error\tinternal_error\tmessage=turn start failed\t" &
              &"reason=start_failed\tdetail={esc(e.msg)}\top={esc(plan.op)}\n")
          else:
            await textResp(req, Http500, "error: " & e.msg & "\n")
          return
      if plan.startWorker:
        try:
          startWorkerCommand(st, plan.command)
        except CatchableError as e:
          withLock b[].gate:
            b[].busy.store(false, moRelease)
            if plan.op.len > 0:
              let payload = "op=" & esc(plan.op) &
                "\treason=internal\tdetail=" & esc(e.msg)
              bridgePushEventLocked(b, "input_rejected", payload)
          if plan.v2:
            await textResp(req, Http500,
              &"error\tinternal_error\tmessage=command start failed\t" &
              &"reason=start_failed\tdetail={esc(e.msg)}\top={esc(plan.op)}\n")
          else:
            await textResp(req, Http500, "error: " & e.msg & "\n")
          return
      await textResp(req, plan.status, plan.body)
    of "/cancel":
      let cancelledInteraction = cancelGenericInteraction(b, "remote")
      if cancelledInteraction:
        await textResp(req, Http200, "ok\n")
      elif st.s != nil and b[].busy.load(moAcquire):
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
  headlessBridge.terminateRequested.store(false, moRelease)
  headlessToken = generateHexToken(32)
  {.cast(gcsafe).}:
    library.implicitPromptHook = proc(text: string) =
      bridgePushEvent(addr headlessBridge, "user", text)
  withLock headlessBridge.gate:
    setBuf(headlessBridge.token, headlessToken)
    setBuf(headlessBridge.incarnation, generateHexToken(16))
    setBuf(headlessBridge.firstPrompt, "")
    setBuf(headlessBridge.pendingAskId, "")
    headlessBridge.firstPromptTruncated.store(false, moRelease)
    headlessBridge.lastActivitySeq = 0
    headlessBridge.lastActivityTs = 0
    bridgeResetSemanticLocked(addr headlessBridge)
  installSemanticToolHooks(addr headlessBridge)

  let st = RpcState(model: model, debug: debug,
                    experimental: types.experimentalEnabled,
                    bridge: addr headlessBridge)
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
          # Wake blocked long polls so they can deliver the handoff event
          # before the listener goes away.
          headlessBridge.shutdown.store(true, moRelease)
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
            headlessBridge.shutdown.store(true, moRelease)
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
