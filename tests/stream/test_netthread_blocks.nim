## Cross-platform since shutdownCachedStreamFd() grew a Winsock branch
## (winlean.shutdown wakes a blocked recv from any thread); the Windows
## interrupt contract this test asserts is the same fd-wakeup as POSIX.

## Blocks-forever test: a stuck provider must not hang the main thread.
##
## Tier 2 moved the blocking recv loop onto a worker thread so the UI stays
## responsive. This suite asserts the worker-lifetime contract: the caller
## of `callModelThreaded` must never return while a worker can still touch
## its stack-backed job/args, no matter how the call ends — normal
## completion, interrupt, quiet timeout, worker error, or a hook raising
## mid-stream. The `netWorkerGate` hook (compiled in by the adjacent
## .nims) parks a worker at the point modeling the one uninterruptible
## operation — a blocking system resolver/connect with no fd published
## yet — so late-worker access is deterministic, not a sleep-based DNS
## experiment.

import std/[atomics, json, net, os, strutils, times, unittest]
from std/nativesockets import selectRead
import threecode/[api, types]

{.push checks: off.}

type
  StuckServer = ref object
    socket: Socket
    port: Port

proc newStuckServer(): StuckServer =
  result = StuckServer(socket: newSocket())
  result.socket.setSockOpt(OptReuseAddr, true)
  result.socket.bindAddr(Port(0))
  result.socket.listen()
  let (_, p) = result.socket.getLocalAddr()
  result.port = p

proc serveStuckHead(server: StuckServer) {.thread.} =
  ## Accept, drain the request, send a 200 head, then hang forever on the
  ## body. The client gives up via interrupt (fd shutdown) and closes; we
  ## then exit so the thread doesn't leak past the test.
  var client: Socket
  server.socket.accept(client)
  client.setSockOpt(OptReuseAddr, true)
  while client.recvLine(timeout = 5000).strip() != "":
    discard
  let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
             "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
  try:
    # flags = {}: raise on a gone client instead of std/net's EPIPE spin
    # (nim-lang/Nim#23455; fix drafted as nim-lang/Nim#26251).
    net.send(client, head, flags = {})
    # Never send a body byte. Wait until the client disconnects (fd shutdown).
    var buf: array[16, char]
    discard client.recv(addr buf[0], buf.len, timeout = -1)
  except CatchableError:
    discard
  client.close()

proc url(server: StuckServer): string =
  # Bare endpoint like production provider urls; the transport appends
  # /chat/completions itself.
  "http://127.0.0.1:" & $server.port.uint16 & "/v1"

proc testProfile(server: StuckServer): Profile =
  Profile(name: "test", url: server.url, key: "test-key",
          model: "test-model", family: "glm")

# ---------------------------------------------------------------------------
# One-shot SSE responder for quick post-retirement calls.
# ---------------------------------------------------------------------------

const QuickSse =
  "data: " & $(%*{"choices":[{"index":0,"delta":{"content":"ok"},
    "finish_reason":"stop"}],"id":"x"}) & "\n\n" & "data: [DONE]\n\n"

type
  QuickServer = ref object
    socket: Socket
    port: Port

proc newQuickServer(): QuickServer =
  result = QuickServer(socket: newSocket())
  result.socket.setSockOpt(OptReuseAddr, true)
  result.socket.bindAddr(Port(0))
  result.socket.listen()
  let (_, p) = result.socket.getLocalAddr()
  result.port = p

proc drainRequestBody(client: Socket; contentLength: int) =
  ## Consume exactly the body bytes before close(): a close() with unread
  ## data makes the kernel send RST instead of FIN, which can discard
  ## response bytes already queued on the client.
  if contentLength <= 0: return
  var bodyBuf = newString(contentLength)
  var got = 0
  while got < contentLength:
    let r = client.recv(bodyBuf, contentLength - got, timeout = 10_000)
    if r == 0: break
    got += r

proc serveQuick(server: QuickServer) {.thread.} =
  ## Accept (deadline-bounded so a caller that never dials cannot hang the
  ## join), send one complete SSE reply, drain, close.
  var client: Socket
  let deadline = epochTime() + 15.0
  block acceptLoop:
    while epochTime() < deadline:
      var fds = @[server.socket.getFd]
      if selectRead(fds, 200) == 0: continue
      try: server.socket.accept(client)
      except CatchableError: break acceptLoop
      break acceptLoop
    return
  try:
    client.setSockOpt(OptReuseAddr, true)
    var contentLength = 0
    while true:
      let line = client.recvLine(timeout = 5000).strip()
      if line.len == 0: break
      if line.toLowerAscii().startsWith("content-length:"):
        contentLength = try: parseInt(line.split(":")[1].strip)
                        except ValueError: 0
    let resp =
      "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
    net.send(client, resp, flags = {})
    let chunk = toHex(QuickSse.len).toLowerAscii() & "\r\n" & QuickSse & "\r\n"
    net.send(client, chunk, flags = {})
    net.send(client, "0\r\n\r\n", flags = {})
    client.drainRequestBody(contentLength)
  except CatchableError:
    discard
  client.close()

proc newQuickProfile(server: QuickServer): Profile =
  Profile(name: "test", url: "http://127.0.0.1:" & $server.port.uint16 & "/v1",
          key: "test-key", model: "test-model", family: "glm")

# ---------------------------------------------------------------------------
# Deterministic worker gate: park a worker at the resolver/connect point.
# ---------------------------------------------------------------------------

var gateOpen: Atomic[bool]

proc parkInResolver() {.gcsafe.} =
  ## Parked where a first-time blocking getAddrInfo would park: the worker
  ## is alive, owns nothing observable, and no fd shutdown can wake it.
  while not gateOpen.load(moAcquire):
    sleep(2)

proc quietWatchSoon() {.thread.} =
  ## Stand-in for the production quiet-watch thread (fatprompt runtime):
  ## the only production mechanism that ends a call whose worker is parked
  ## in an unbounded resolver/connect. Fires once, then returns.
  sleep(1200)
  requestQuietShutdown()

proc waitForRetiredGone(): bool =
  ## Drive the production reaper until every retired job is joined and
  ## every job freed. Bounded: the worker publishes within milliseconds
  ## of the gate opening, so the first passes finish it.
  when declared(reapRetiredNetJobs):
    for i in 0 ..< 40:
      discard reapRetiredNetJobs(200)
      if netRetiredJobs() == 0 and netJobsLive() == 0:
        return true
      sleep(50)
    false
  else:
    # Pre-fix lifecycle code has no reaper; nothing to drive.
    false

suite "threaded worker: stuck provider does not hang main thread":
  test "interrupt returns cleanly from a body that never arrives":
    let server = newStuckServer()
    var serveThr: Thread[StuckServer]
    createThread(serveThr, serveStuckHead, server)
    clearInterrupted()
    # Timer thread: set the interrupt flag + shutdown the fd after 1s.
    # The main thread's poll loop checks isInterrupted() every 50ms, so
    # callModel must return within ~1.5s of the interrupt firing.
    proc interruptSoon() {.thread.} =
      sleep(1000)
      setInterrupted(true)
      shutdownCachedStreamFd()
    var intThr: Thread[void]
    createThread(intThr, interruptSoon)
    var usage = Usage()
    var raised = false
    let t0 = epochTime()
    try:
      discard callModel(testProfile(server),
        %*[{"role": "user", "content": "go"}], usage, 0)
    except ApiError:
      raised = true
    let elapsed = epochTime() - t0
    joinThread(intThr)
    joinThread(serveThr)
    server.socket.close()
    closeCachedStreamConn()
    clearInterrupted()
    # Must have returned (not hung) and within a bounded window.
    check raised or elapsed < 10.0
    check elapsed < 10.0

suite "threaded worker: lifetime across caller exit":
  test "late worker retired after join budget expires, exits safely after caller returned":
    ## The deterministic late-worker regression: the worker is parked at
    ## the resolver/connect point when the caller's join budget expires.
    ## The caller must return within its budget WITHOUT leaving the worker
    ## referencing expired state; the worker released afterwards must
    ## publish, exit, and be joined by the reaper, leaving no live jobs.
    clearInterrupted()
    clearNetworkQuiet()
    gateOpen.store(false, moRelease)
    when defined(netWorkerTestHooks):
      netWorkerGate = parkInResolver
    let server = newQuickServer()  # never dialed by the parked worker
    var srv: Thread[QuickServer]
    createThread(srv, serveQuick, server)
    clearInterrupted()
    clearNetworkQuiet()
    defer:
      clearInterrupted()
      clearNetworkQuiet()
    let t0 = epochTime()
    # Connect-refused endpoint: once the gate opens, the worker fails
    # fast, publishes a terminal outcome, and exits — no DNS involved.
    let deadProfile = Profile(name: "test",
      url: "http://127.0.0.1:1/v1", key: "test-key",
      model: "test-model", family: "glm")
    var quietThr: Thread[void]
    createThread(quietThr, quietWatchSoon)
    let outcome = callModelThreaded(deadProfile,
      """{"model":"test-model","messages":[],"stream":true}""",
      "test", false)
    joinThread(quietThr)
    let quietShaped = outcome.errMsg.startsWith("network quiet for")
    check quietShaped
    clearNetworkQuiet()
    let callerElapsedMs = int((epochTime() - t0) * 1000)
    # Caller returned after roughly the (shrunk) join budget, not blocked
    # on the parked worker.
    check callerElapsedMs < 10_000
    check outcome.assistantMsg == nil
    # Release the worker only after the caller has fully completed.
    gateOpen.store(true, moRelease)
    # The worker must now exit safely through the production cleanup path
    # and be reaped: no crash, no leaked job, no live worker.
    check waitForRetiredGone()
    when defined(netWorkerTestHooks):
      netWorkerGate = nil
    when declared(netJobsLive):
      check netJobsLive() == 0
      check netRetiredJobs() == 0
    # A subsequent call must be isolated from the retired one and work.
    var usage = Usage()
    let msg = callModel(newQuickProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check msg{"content"}.getStr() == "ok"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    when declared(netJobsLive):
      check netJobsLive() == 0

  test "callback raising midstream retires the worker cleanly":
    ## A hook raising inside the drain/dispatch loop must not destroy the
    ## job lock under a live worker. The exception propagates, the worker
    ## keeps running on state it owns, publishes a terminal outcome, and
    ## the reaper joins it.
    clearInterrupted()
    clearNetworkQuiet()
    when defined(netWorkerTestHooks):
      netWorkerGate = nil
    let server = newQuickServer()
    var srv: Thread[QuickServer]
    createThread(srv, serveQuick, server)
    let savedHooks = apiStreamHooks
    apiStreamHooks.contentDelta =
      proc (chunk, baseLabel: string; slurped: int): bool {.closure, gcsafe.} =
        raise newException(CatchableError, "hook boom")
    var usage = Usage()
    var raised = false
    try:
      discard callModel(newQuickProfile(server),
        %*[{"role": "user", "content": "go"}], usage, 0)
    except CatchableError as e:
      raised = e.msg == "hook boom"
    finally:
      apiStreamHooks = savedHooks
    check raised
    # The abandoned worker must converge on the production cleanup path:
    # joined, job freed, nothing left retired.
    check waitForRetiredGone()
    when declared(netJobsLive):
      check netJobsLive() == 0
      check netRetiredJobs() == 0
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "repeated short calls leave no live jobs, retired jobs, or locks":
    ## Bounded-repeat lifecycle check on real counters: normal completions
    ## free every job immediately; nothing accumulates.
    clearInterrupted()
    clearNetworkQuiet()
    when defined(netWorkerTestHooks):
      netWorkerGate = nil
    when declared(netJobsLive):
      let before = netJobsLive()
      check before == 0
    for i in 0 ..< 6:
      let server = newQuickServer()
      var srv: Thread[QuickServer]
      createThread(srv, serveQuick, server)
      var usage = Usage()
      let msg = callModel(newQuickProfile(server),
        %*[{"role": "user", "content": "go " & $i}], usage, 0)
      check msg{"content"}.getStr() == "ok"
      joinThread(srv)
      server.socket.close()
      when declared(netJobsLive):
        check netJobsLive() == 0
        check netRetiredJobs() == 0
    closeCachedStreamConn()

  test "resolver wedge retires on the short join budget, not the generation allowance":
    ## No quiet flag and no interrupt: the only exit is the activity
    ## check. A parked getAddrInfo produces no StreamTimeoutError wakes,
    ## so fireActivity cannot save it. Caller returns after the short
    ## budget plus the short join wait, not after the streaming allowance.
    clearInterrupted()
    clearNetworkQuiet()
    gateOpen.store(false, moRelease)
    when defined(netWorkerTestHooks):
      netWorkerGate = parkInResolver
    defer:
      gateOpen.store(true, moRelease)
      clearInterrupted()
      clearNetworkQuiet()
      discard waitForRetiredGone()
      when defined(netWorkerTestHooks):
        netWorkerGate = nil
      closeCachedStreamConn()
    check effectiveStreamQuietMs() > 10_000
    let deadProfile = Profile(name: "test",
      url: "http://127.0.0.1:1/v1", key: "test-key",
      model: "test-model", family: "glm")
    let t0 = epochTime()
    let outcome = callModelThreaded(deadProfile,
      """{"model":"test-model","messages":[],"stream":true}""",
      "test", false)
    let elapsedMs = int((epochTime() - t0) * 1000)
    check not isNetworkQuiet()
    check not isInterrupted()
    check outcome.assistantMsg == nil
    check outcome.errMsg.len == 0
    # Poll budget plus the post-break join wait. Under 10s, and past one
    # budget, so this is not an instant connect failure and not the 300s
    # allowance.
    check elapsedMs >= NetJoinBudgetMs + NetJoinBudgetMs div 2
    check elapsedMs < 10_000
    check elapsedMs < effectiveStreamQuietMs()
    when declared(netRetiredJobs):
      check netRetiredJobs() > 0

# ---------------------------------------------------------------------------
# Generation patience vs worker cleanup (issue 76).
#
# callModelThreaded treats an unchanged activityCount for NetJoinBudgetMs
# as a wedged worker. Streaming StreamTimeoutError wakes fireActivity, so
# a live silent recv past that budget and inside the generation allowance
# completes in one request and is not retired. A getAddrInfo wedge
# produces no wakes and still dies on the short budget. A non-streaming
# body delayed past the scaled NonStreamTooLongMs retries. Assert the
# request count: a retried body hides a cancel. Do not widen
# NetJoinBudgetMs to the generation allowance.
# ---------------------------------------------------------------------------

const JoinSilenceMs = NetJoinBudgetMs * 2 + 2_500
  ## Longer than the activity-check break plus the post-budget join wait,
  ## shorter than the unset streaming allowance. A caller that still
  ## retires a live recv returns before these bytes arrive.

var joinNotice = ""

type
  DelayMode = enum
    dmHead, dmBetween, dmNonStream, dmPulses
  DelayServer = ref object
    socket: Socket
    port: Port
    delayMs: int
    mode: DelayMode
    body: string
    pulses: seq[string]
    hits: Atomic[int]
    done: Atomic[bool]
    deadline: float
  JoinObs = object
    requests: int
    body: string
    notice: string
    errMsg: string
    elapsed: float
    retired: int

proc newDelayServer(mode: DelayMode; delayMs: int; body: string): DelayServer =
  result = DelayServer(socket: newSocket(), delayMs: delayMs, mode: mode,
    body: body, deadline: epochTime() + 30.0)
  result.socket.setSockOpt(OptReuseAddr, true)
  result.socket.bindAddr(Port(0))
  result.socket.listen()
  let (_, p) = result.socket.getLocalAddr()
  result.port = p
  result.hits.store(0, moRelaxed)
  result.done.store(false, moRelaxed)

proc delayUrl(server: DelayServer): string =
  "http://127.0.0.1:" & $server.port.uint16 & "/v1"

proc delayProfile(server: DelayServer): Profile =
  Profile(name: "test", url: server.delayUrl, key: "test-key",
          model: "test-model", family: "glm")

proc acceptDelay(server: DelayServer; client: var Socket): bool =
  while not server.done.load(moAcquire) and epochTime() < server.deadline:
    var fds = @[server.socket.getFd]
    if selectRead(fds, 200) == 0: continue
    try:
      server.socket.accept(client)
      return true
    except CatchableError:
      return false
  false

proc readDelayHead(client: Socket): int =
  while true:
    let line = client.recvLine(timeout = 5000).strip()
    if line.len == 0: break
    if line.toLowerAscii().startsWith("content-length:"):
      result = try: parseInt(line.split(":")[1].strip) except ValueError: 0

proc sendChunked(client: Socket; parts: openArray[string]) =
  net.send(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
    "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n", flags = {})
  for part in parts:
    if part.len == 0: continue
    net.send(client, toHex(part.len).toLowerAscii() & "\r\n" & part & "\r\n",
      flags = {})
  net.send(client, "0\r\n\r\n", flags = {})

proc sendJsonBody(client: Socket; body: string) =
  net.send(client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" &
    "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body,
    flags = {})

proc splitSse(body: string): tuple[first, rest: string] =
  let i = body.find("\n\n")
  if i < 0: return (body, "")
  (body[0 .. i+1], body[i+2 .. ^1])

proc sseText(text: string): string =
  "data: " & $(%*{"choices":[{"index":0,"delta":{"content":text},
    "finish_reason":"stop"}],"id":"join"}) & "\n\n" & "data: [DONE]\n\n"

proc ssePaused(text: string): string =
  let mid = $(%*{"choices":[{"index":0,"delta":{"content":text}}],"id":"join"})
  let done = $(%*{"choices":[{"index":0,"delta":{},
    "finish_reason":"stop"}],"id":"join"})
  "data: " & mid & "\n\n" & "data: " & done & "\n\n" & "data: [DONE]\n\n"

proc jsonBody(content: string): string =
  $ %*{"choices": [{"index": 0,
      "message": {"content": content, "reasoning_content": ""},
      "finish_reason": "stop"}],
    "usage": {"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7}}

proc serveDelay(server: DelayServer) {.thread.} =
  ## Local twin of serveOnceDelayedHead / serveNonStreamDelayed: first
  ## connection delays the head, pauses between SSE events, or holds a
  ## non-streaming body. Later connections answer at once so a retry is
  ## countable.
  var round = 0
  while true:
    var client: Socket
    if not acceptDelay(server, client): return
    var contentLength = 0
    try:
      contentLength = readDelayHead(client)
    except CatchableError:
      client.close()
      continue
    discard server.hits.fetchAdd(1, moRelaxed)
    try:
      if round == 0 and server.mode == dmPulses:
        net.send(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
          "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n", flags = {})
        for i, part in server.pulses:
          if i > 0: sleep(server.delayMs)
          if part.len == 0: continue
          net.send(client, toHex(part.len).toLowerAscii() & "\r\n" & part &
            "\r\n", flags = {})
        net.send(client, "0\r\n\r\n", flags = {})
        client.drainRequestBody(contentLength)
      elif round == 0 and server.mode == dmBetween:
        let split = splitSse(server.body)
        net.send(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
          "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n", flags = {})
        net.send(client, toHex(split.first.len).toLowerAscii() & "\r\n" &
          split.first & "\r\n", flags = {})
        sleep(server.delayMs)
        if split.rest.len > 0:
          net.send(client, toHex(split.rest.len).toLowerAscii() & "\r\n" &
            split.rest & "\r\n", flags = {})
        net.send(client, "0\r\n\r\n", flags = {})
      else:
        if round == 0: sleep(server.delayMs)
        if server.mode == dmNonStream:
          sendJsonBody(client, server.body)
        else:
          sendChunked(client, [server.body])
      client.drainRequestBody(contentLength)
    except CatchableError:
      discard
    client.close()
    inc round

proc joinWatchdog(notice, errMsg: string; retired: int; elapsed: float): string =
  if retired > 0 and elapsed < QuietTooLongMs.float / 1000.0:
    return "callModelThreaded NetJoinBudgetMs activity check"
  let nonStream = networkQuietMsg(NonStreamTooLongMs)
  if notice.len > 0 and nonStream in notice:
    return "NonStreamTooLongMs"
  if notice.len > 0 and (networkQuietMsg() in notice or "truncated" in notice):
    return "StallClock / QuietTooLongMs"
  if errMsg.len == 0 and notice.len == 0: return "none"
  if notice.len > 0: return "unclassified: " & notice
  "unclassified: " & errMsg

proc runJoinSilence(mode: DelayMode; delayMs: int; wire: string;
                    pulses: seq[string] = @[]): JoinObs =
  let savedPatient = patientRetryEnabled
  let savedStream = streamingEnabled
  patientRetryEnabled = false
  streamingEnabled = mode != dmNonStream
  resetRetryLevels()
  clearInterrupted()
  clearNetworkQuiet()
  joinNotice = ""
  when defined(netWorkerTestHooks):
    netWorkerGate = nil
  closeCachedStreamConn()
  let server = newDelayServer(mode, delayMs, wire)
  server.pulses = pulses
  var srv: Thread[DelayServer]
  createThread(srv, serveDelay, server)
  defer:
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    setApiStreamHooks(ApiStreamHooks())
    patientRetryEnabled = savedPatient
    streamingEnabled = savedStream
    clearInterrupted()
    clearNetworkQuiet()
    discard waitForRetiredGone()
    closeCachedStreamConn()
  setApiStreamHooks(ApiStreamHooks(
    retryNotice: proc(msg: string) = joinNotice = msg))
  var msg: JsonNode
  var errMsg = ""
  let t0 = epochTime()
  try:
    var usage: Usage
    msg = callModel(delayProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
  except CatchableError as e:
    errMsg = e.msg
  result.elapsed = epochTime() - t0
  result.notice = joinNotice
  result.errMsg = errMsg
  result.requests = server.hits.load(moAcquire)
  when declared(netRetiredJobs):
    result.retired = netRetiredJobs()
  if msg != nil and msg{"content"} != nil:
    result.body = msg{"content"}.getStr

proc recordJoin(kind: string; obs: JoinObs; delayMs: int): string =
  result = joinWatchdog(obs.notice, obs.errMsg, obs.retired, obs.elapsed)
  let line = "RECORD watchdog=" & result & " kind=" & kind &
    " requests=" & $obs.requests & " notice=\"" & obs.notice &
    "\" err=\"" & obs.errMsg & "\" elapsed=" & $obs.elapsed &
    "s body=\"" & obs.body & "\" retired=" & $obs.retired &
    " delayMs=" & $delayMs
  echo line
  checkpoint(line)

suite "premature cancellation: NetJoinBudgetMs activity check":
  test "join budget is scaled under StallClock":
    check NetJoinBudgetMs < QuietTooLongMs
    check JoinSilenceMs > NetJoinBudgetMs * 2
    check JoinSilenceMs < QuietTooLongMs
    check NonStreamTooLongMs < QuietTooLongMs
    check NonStreamTooLongMs < 10_000
    # This binary does not shrink the unset streaming allowance. The join
    # budget must stay the short cleanup bound, not that allowance.
    check effectiveStreamQuietMs() == DefaultStreamQuietMs
    check NetJoinBudgetMs < effectiveStreamQuietMs()
    check JoinSilenceMs < effectiveStreamQuietMs()

  test "live silent head is not retired by the join budget":
    # First byte delayed past NetJoinBudgetMs, inside the generation
    # allowance. Timeout wakes fireActivity: one request, the body, no
    # retirement, and the caller does not wait the allowance.
    let obs = runJoinSilence(dmHead, JoinSilenceMs, sseText("JOIN_HEAD_OK"))
    check recordJoin("head", obs, JoinSilenceMs) == "none"
    check obs.requests == 1
    check obs.body == "JOIN_HEAD_OK"
    check obs.errMsg.len == 0
    check obs.retired == 0
    check obs.notice.len == 0
    check obs.elapsed > JoinSilenceMs.float / 1000.0 * 0.8
    check obs.elapsed < JoinSilenceMs.float / 1000.0 + 12.0
    check obs.elapsed < effectiveStreamQuietMs().float / 1000.0

  test "live inter-event pause is not retired by the join budget":
    let wire = ssePaused("JOIN_BODY_OK")
    let split = splitSse(wire)
    check split.rest.len > 0
    check "finish_reason" notin split.first
    let obs = runJoinSilence(dmBetween, JoinSilenceMs, wire)
    check recordJoin("between", obs, JoinSilenceMs) == "none"
    check obs.requests == 1
    check obs.body == "JOIN_BODY_OK"
    check obs.errMsg.len == 0
    check obs.retired == 0
    check obs.notice.len == 0
    check obs.elapsed > JoinSilenceMs.float / 1000.0 * 0.8
    check obs.elapsed < JoinSilenceMs.float / 1000.0 + 12.0
    check obs.elapsed < effectiveStreamQuietMs().float / 1000.0

  test "NonStreamTooLongMs retries a non-streaming body delayed past the cap":
    # Same silence as serveNonStreamDelayed, past this binary's scaled
    # NonStreamTooLongMs. Streaming is off, so the activity check is not
    # in the path. The retry body matches; the count is the cancel.
    let delayMs = NonStreamTooLongMs + 2_000
    check delayMs > NonStreamTooLongMs
    check delayMs < QuietTooLongMs
    let obs = runJoinSilence(dmNonStream, delayMs, jsonBody("JOIN_NONSTREAM_OK"))
    check recordJoin("nonstream", obs, delayMs) == "NonStreamTooLongMs"
    check obs.requests > 1
    check networkQuietMsg(NonStreamTooLongMs) in obs.notice
    check obs.body == "JOIN_NONSTREAM_OK"
    check obs.errMsg.len == 0
    check obs.retired == 0

# ---------------------------------------------------------------------------
# Long allowance, retry, and Ctrl-C (issue 76 task 13).
#
# A configured allowance, not only this binary's 300s streaming default.
# Genuine expiry retries and names that N. Ctrl-C during silence returns
# InterruptedByUserMsg promptly, does not wait the allowance (60s here, or
# unlimited), and leaves no unreaped worker. The server answers at 8s if
# the interrupt is missed, so a broken wake fails the assertion instead of
# waiting out 60s or hanging on unlimited.
# ---------------------------------------------------------------------------

const InterruptReleaseMs = 8_000

type
  InterruptServer = ref object
    socket: Socket
    port: Port
    streaming: bool
    hits: Atomic[int]
    released: Atomic[bool]
    done: Atomic[bool]
    deadline: float
  CtrlObs = object
    errMsg: string
    elapsed: float
    requests: int
    released: bool
    retired: int
    live: int
    allowanceMs: int

proc newInterruptServer(streaming: bool): InterruptServer =
  result = InterruptServer(socket: newSocket(), streaming: streaming,
    deadline: epochTime() + 25.0)
  result.socket.setSockOpt(OptReuseAddr, true)
  result.socket.bindAddr(Port(0))
  result.socket.listen()
  let (_, p) = result.socket.getLocalAddr()
  result.port = p
  result.hits.store(0, moRelaxed)
  result.released.store(false, moRelaxed)
  result.done.store(false, moRelaxed)

proc acceptInterrupt(server: InterruptServer; client: var Socket): bool =
  while not server.done.load(moAcquire) and epochTime() < server.deadline:
    var fds = @[server.socket.getFd]
    if selectRead(fds, 200) == 0: continue
    try:
      server.socket.accept(client)
      return true
    except CatchableError:
      return false
  false

proc clientLeft(client: Socket; server: InterruptServer; ms: int): bool =
  ## true if the client disconnects, or the test flips done, before `ms`.
  let until = epochTime() + ms.float / 1000.0
  while epochTime() < until and not server.done.load(moAcquire):
    try:
      var buf: array[8, char]
      let n = client.recv(addr buf[0], 1, timeout = 200)
      if n <= 0: return true
    except TimeoutError:
      discard
    except CatchableError:
      return true
  server.done.load(moAcquire)

proc serveInterrupt(server: InterruptServer) {.thread.} =
  ## First connection: streaming sends the head and then holds the body;
  ## non-streaming holds the head. Either way the client is in a silence
  ## wait. A missed interrupt gets a late 200 so the suite cannot hang on
  ## a 60s or unlimited allowance. Later connections answer at once.
  var round = 0
  while true:
    var client: Socket
    if not acceptInterrupt(server, client): return
    var contentLength = 0
    try:
      contentLength = readDelayHead(client)
    except CatchableError:
      client.close()
      continue
    discard server.hits.fetchAdd(1, moRelaxed)
    try:
      if contentLength > 0:
        client.drainRequestBody(contentLength)
      if round == 0:
        if server.streaming:
          net.send(client, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
            "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n", flags = {})
        if not clientLeft(client, server, InterruptReleaseMs):
          server.released.store(true, moRelease)
          if server.streaming:
            let body = sseText("SHOULD_NOT_ARRIVE")
            net.send(client, toHex(body.len).toLowerAscii() & "\r\n" & body &
              "\r\n", flags = {})
            net.send(client, "0\r\n\r\n", flags = {})
          else:
            sendJsonBody(client, jsonBody("SHOULD_NOT_ARRIVE"))
      elif server.streaming:
        sendChunked(client, [sseText("SHOULD_NOT_ARRIVE")])
      else:
        sendJsonBody(client, jsonBody("SHOULD_NOT_ARRIVE"))
    except CatchableError:
      discard
    client.close()
    inc round

proc interruptAfterOneSecond() {.thread.} =
  ## Production SIGINT entry: flag plus fd shutdown. No tool is active, so
  ## the tool-cancel half is a no-op; the observable is InterruptedByUserMsg.
  sleep(1000)
  requestTurnInterruptFromSignal()

proc runCtrlC(streaming: bool): CtrlObs =
  let savedPatient = patientRetryEnabled
  let savedStream = streamingEnabled
  patientRetryEnabled = false
  streamingEnabled = streaming
  resetRetryLevels()
  clearInterrupted()
  clearNetworkQuiet()
  when defined(netWorkerTestHooks):
    netWorkerGate = nil
  closeCachedStreamConn()
  result.allowanceMs = if streaming: effectiveStreamQuietMs()
                       else: effectiveNonStreamQuietMs()
  let server = newInterruptServer(streaming)
  var srv: Thread[InterruptServer]
  createThread(srv, serveInterrupt, server)
  var intThr: Thread[void]
  createThread(intThr, interruptAfterOneSecond)
  defer:
    server.done.store(true, moRelease)
    joinThread(intThr)
    joinThread(srv)
    server.socket.close()
    setApiStreamHooks(ApiStreamHooks())
    patientRetryEnabled = savedPatient
    streamingEnabled = savedStream
    clearInterrupted()
    clearNetworkQuiet()
    discard waitForRetiredGone()
    closeCachedStreamConn()
  let profile = Profile(name: "test",
    url: "http://127.0.0.1:" & $server.port.uint16 & "/v1",
    key: "test-key", model: "test-model", family: "glm")
  let t0 = epochTime()
  try:
    var usage: Usage
    discard callModel(profile, %*[{"role": "user", "content": "go"}],
      usage, 0)
  except CatchableError as e:
    result.errMsg = e.msg
  result.elapsed = epochTime() - t0
  result.requests = server.hits.load(moAcquire)
  result.released = server.released.load(moAcquire)
  when declared(netRetiredJobs):
    result.retired = netRetiredJobs()
  when declared(netJobsLive):
    result.live = netJobsLive()

proc expectPromptInterrupt(obs: CtrlObs; allowanceSec: int) =
  let line = "RECORD ctrlc allowanceSec=" & $allowanceSec &
    " allowanceMs=" & $obs.allowanceMs &
    " elapsed=" & $obs.elapsed &
    " err=\"" & obs.errMsg & "\"" &
    " requests=" & $obs.requests &
    " released=" & $obs.released &
    " retired=" & $obs.retired &
    " live=" & $obs.live
  echo line
  checkpoint(line)
  check obs.errMsg == InterruptedByUserMsg
  check isInterruptedMsg(obs.errMsg)
  check not isNetworkQuietMsg(obs.errMsg)
  check obs.elapsed > 0.7
  # Under the 8s late-body cap, and far under a 60s or unlimited allowance.
  check obs.elapsed < 7.0
  check not obs.released
  check obs.requests == 1
  check obs.retired == 0
  check obs.live == 0
  discard reapRetiredNetJobs(400)
  check netRetiredJobs() == 0
  check netJobsLive() == 0
  check waitForRetiredGone()
  if allowanceSec == 0:
    check obs.allowanceMs == 0
  else:
    check obs.allowanceMs == allowanceSec * 1000
    check obs.elapsed * 1000.0 < obs.allowanceMs.float

suite "generation silence: configured allowance, retry, and interrupt":
  setup:
    networkQuietTimeoutSetting = -1
    clearInterrupted()
    clearNetworkQuiet()

  teardown:
    networkQuietTimeoutSetting = -1
    clearInterrupted()
    clearNetworkQuiet()
    when defined(netWorkerTestHooks):
      netWorkerGate = nil

  test "90 minutes under a 7200s allowance does not expire":
    networkQuietTimeoutSetting = 7200
    let ninetyMinMs = 90 * 60 * 1000
    check ninetyMinMs < 7_200_000
    check effectiveStreamQuietMs() == 7_200_000
    check effectiveNonStreamQuietMs() == 7_200_000
    check not streamSilenceExpired(ninetyMinMs)
    check not nonStreamSilenceExpired(ninetyMinMs)
    let line = "RECORD policy 90min under 7200s ninetyMinMs=" & $ninetyMinMs &
      " allowanceMs=7200000 streamExpired=" & $streamSilenceExpired(ninetyMinMs) &
      " nonStreamExpired=" & $nonStreamSilenceExpired(ninetyMinMs) &
      " streamMsg=\"" & streamNetworkQuietMsg() & "\"" &
      " nonStreamMsg=\"" & nonStreamNetworkQuietMsg() & "\""
    echo line
    checkpoint(line)

  test "elapsed at or past the allowance expires":
    networkQuietTimeoutSetting = 7200
    check not streamSilenceExpired(7_200_000 - 1)
    check streamSilenceExpired(7_200_000)
    check streamSilenceExpired(7_200_000 + 1)
    check not nonStreamSilenceExpired(7_200_000 - 1)
    check nonStreamSilenceExpired(7_200_000)
    check nonStreamSilenceExpired(7_200_000 + 1)
    let line = "RECORD policy elapsed>=7200s streamExpired=" &
      $streamSilenceExpired(7_200_000) & " nonStreamExpired=" &
      $nonStreamSilenceExpired(7_200_000) & " underExpired=" &
      $streamSilenceExpired(7_200_000 - 1)
    echo line
    checkpoint(line)

  test "unlimited does not expire on silence and still observes interrupt":
    networkQuietTimeoutSetting = 0
    check effectiveStreamQuietMs() == 0
    check effectiveNonStreamQuietMs() == 0
    check not streamSilenceExpired(90 * 60 * 1000)
    check not streamSilenceExpired(7_200_000)
    check not nonStreamSilenceExpired(1_000_000_000)
    check not isInterrupted()
    setInterrupted(true)
    check isInterrupted()
    check not streamSilenceExpired(1_000_000_000)
    check not nonStreamSilenceExpired(1_000_000_000)
    let line = "RECORD policy unlimited streamExpired=" &
      $streamSilenceExpired(90 * 60 * 1000) & " nonStreamExpired=" &
      $nonStreamSilenceExpired(1_000_000_000) &
      " interruptObserved=" & $isInterrupted()
    echo line
    checkpoint(line)
    clearInterrupted()
    check not isInterrupted()

  test "Ctrl-C during streaming silence does not wait a 60s allowance":
    networkQuietTimeoutSetting = 60
    check effectiveStreamQuietMs() == 60_000
    expectPromptInterrupt(runCtrlC(true), 60)

  test "Ctrl-C during unlimited streaming silence still returns":
    networkQuietTimeoutSetting = 0
    check effectiveStreamQuietMs() == 0
    check not streamSilenceExpired(60_000)
    expectPromptInterrupt(runCtrlC(true), 0)

  test "Ctrl-C during non-streaming silence does not wait a 60s allowance":
    networkQuietTimeoutSetting = 60
    check effectiveNonStreamQuietMs() == 60_000
    expectPromptInterrupt(runCtrlC(false), 60)

  test "Ctrl-C during unlimited non-streaming silence still returns":
    networkQuietTimeoutSetting = 0
    check effectiveNonStreamQuietMs() == 0
    check not nonStreamSilenceExpired(60_000)
    expectPromptInterrupt(runCtrlC(false), 0)

  test "configured allowance: streaming delay inside it is one request":
    # Past the join budget, inside a configured allowance shorter than
    # this binary's 300s default. One request, not retired.
    networkQuietTimeoutSetting = 12
    check effectiveStreamQuietMs() == 12_000
    check JoinSilenceMs < 12_000
    check JoinSilenceMs > NetJoinBudgetMs
    let obs = runJoinSilence(dmHead, JoinSilenceMs, sseText("CFG_HEAD_OK"))
    check obs.requests == 1
    check obs.body == "CFG_HEAD_OK"
    check obs.notice.len == 0
    check obs.errMsg.len == 0
    check obs.retired == 0
    check obs.elapsed > JoinSilenceMs.float / 1000.0 * 0.8
    check obs.elapsed < 12.0
    discard recordJoin("cfg-stream-inside", obs, JoinSilenceMs)

  test "configured allowance: streaming expiry retries and names N":
    networkQuietTimeoutSetting = 4
    let delayMs = 6_000
    check delayMs > effectiveStreamQuietMs()
    check delayMs < QuietTooLongMs
    check delayMs < DefaultStreamQuietMs
    let obs = runJoinSilence(dmHead, delayMs, sseText("CFG_EXPIRE"))
    check obs.requests > 1
    check "network quiet for 4s" in obs.notice
    check networkQuietMsg(DefaultStreamQuietMs) notin obs.notice
    check networkQuietMsg(QuietTooLongMs) notin obs.notice
    check obs.body == "CFG_EXPIRE"
    check obs.errMsg.len == 0
    check obs.retired == 0
    check obs.elapsed < 15.0
    discard recordJoin("cfg-stream-expiry", obs, delayMs)

  test "configured allowance: non-streaming delay inside it is one request":
    # Past this binary's 2.5s define, inside the configured 8s. The define
    # would retry; the setting must not.
    networkQuietTimeoutSetting = 8
    let delayMs = NonStreamTooLongMs + 1_500
    check delayMs > NonStreamTooLongMs
    check delayMs < effectiveNonStreamQuietMs()
    let obs = runJoinSilence(dmNonStream, delayMs, jsonBody("CFG_NS_OK"))
    check obs.requests == 1
    check obs.body == "CFG_NS_OK"
    check obs.notice.len == 0
    check obs.errMsg.len == 0
    check obs.elapsed < 8.0
    discard recordJoin("cfg-nonstream-inside", obs, delayMs)

  test "configured allowance: non-streaming expiry names the configured N":
    networkQuietTimeoutSetting = 1
    let delayMs = 1_800
    check delayMs > effectiveNonStreamQuietMs()
    check delayMs < NonStreamTooLongMs
    let obs = runJoinSilence(dmNonStream, delayMs, jsonBody("CFG_NS_EXPIRE"))
    check obs.requests > 1
    check "network quiet for 1s" in obs.notice
    check nonStreamNetworkQuietMsg() in obs.notice
    check networkQuietMsg(NonStreamTooLongMs) notin obs.notice
    check obs.body == "CFG_NS_EXPIRE"
    check obs.errMsg.len == 0
    check obs.retired == 0
    discard recordJoin("cfg-nonstream-expiry", obs, delayMs)

  test "content touches reset StallClock across a span longer than the allowance":
    # Three gaps under the configured 2s allowance; the span is over it.
    # Timeout wakes do not reset StallClock, so only the line reads do.
    const
      allowanceSec = 2
      gapMs = 900
      texts = ["ACT_", "RESET_", "CLOCK_", "OK"]
    networkQuietTimeoutSetting = allowanceSec
    check gapMs < effectiveStreamQuietMs()
    check gapMs * (texts.len - 1) > effectiveStreamQuietMs()
    check not streamSilenceExpired(gapMs)
    check streamSilenceExpired(gapMs * (texts.len - 1))
    var pulses: seq[string]
    var full = ""
    for i, t in texts:
      let node =
        if i == texts.high:
          %*{"choices":[{"index":0,"delta":{"content":t},
            "finish_reason":"stop"}],"id":"pulse"}
        else:
          %*{"choices":[{"index":0,"delta":{"content":t}}],"id":"pulse"}
      var ev = "data: " & $node & "\n\n"
      if i == texts.high: ev.add "data: [DONE]\n\n"
      pulses.add ev
      full.add ev
    let obs = runJoinSilence(dmPulses, gapMs, full, pulses)
    check obs.requests == 1
    check obs.body == "ACT_RESET_CLOCK_OK"
    check obs.notice.len == 0
    check obs.errMsg.len == 0
    check obs.retired == 0
    check obs.elapsed > allowanceSec.float
    check obs.elapsed < 8.0
    discard recordJoin("StallClock content reset", obs, gapMs * (texts.len - 1))

{.pop.}
