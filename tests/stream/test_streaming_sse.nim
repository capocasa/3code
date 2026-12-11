## Output-driven streaming tests.
##
## These tests exercise the REAL streamHttp recv loop, accumulateToolCall,
## and the chunked-decoder against canned SSE served by a local HTTP server.
## They are output-driven: we feed raw SSE byte sequences (fragmented tool
## deltas, truncated streams, complete multi-delta streams, reasoning+tool
## mixes) and assert on the resulting assistant message JsonNode that
## callModel returns.
##
## Must be compiled with -d:testPlainHttp so streamHttp accepts http://127.0.0.1.

import std/[atomics, json, jsonutils, os, sequtils, strutils,
            unittest]
import std/net except send
from std/nativesockets import selectRead
from std/times import epochTime
when defined(posix):
  from std/posix import Timeval, Time, Suseconds, SockLen, SOL_SOCKET,
                           SO_RCVTIMEO, setsockopt

import threecode/[api, prompts, types]

{.push checks: off.}

proc send(client: Socket; data: string) =
  # NOT std/net's string send: its default SafeDisconn flag makes EPIPE
  # (client RST'd mid-reply) non-raising inside its retry loop, so the
  # written counter never advances and the serve thread spins at 100%
  # CPU forever - the parallel-suite wedge (joinThread waits on a thread
  # that can never return; repro'd under `testament all`: 95% CPU, 17min
  # into a <45s test, perf stack pinned to send -> socketError ->
  # isDisconnectionError). Same shadow as tests/mock_server.nim.
  # Upstream bug nim-lang/Nim#23455; stdlib fix drafted as nim-lang/Nim#26251.
  net.send(client, data, flags = {})

# ---------------------------------------------------------------------------
# SSE response builders — each returns a raw SSE byte stream.
# ---------------------------------------------------------------------------

proc makeSseToolDeltas(cmd, id: string, toolName = "bash"): string =
  ## Complete SSE stream: a single tool_call whose arguments arrive in many
  ## small fragments (mirrors GLM tool_stream behavior).
  var deltas: seq[string]
  deltas.add($(%*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
    "function":{"name":toolName,"arguments":"{"}}]}}],"id":id}))
  for p in @["\"command\":\"", cmd, "\"}"]:
    deltas.add($(%*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
      "function":{"arguments":p}}]}}],"id":id}))
  deltas.add($(%*{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"id":id}))
  result = ""
  for d in deltas:
    result.add("data: " & d & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseMuseToolCall(cmd, id: string, toolName = "bash"): string =
  ## Complete SSE stream shaped like Model API's Chat Completions tool
  ## call: the call id rides the first delta, the arguments arrive
  ## fragmented across the later ones.
  var deltas: seq[string]
  deltas.add($(%*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
    "id":id,"type":"function",
    "function":{"name":toolName,"arguments":"{"}}]}}],"id":"muse-1"}))
  for p in @["\"command\":\"", cmd, "\"}"]:
    deltas.add($(%*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
      "function":{"arguments":p}}]}}],"id":"muse-1"}))
  deltas.add($(%*{"choices":[{"index":0,"delta":{},
    "finish_reason":"tool_calls"}],"id":"muse-1"}))
  result = ""
  for d in deltas:
    result.add("data: " & d & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseTruncatedToolDelta(cmd, id: string, cutAfter: int): string =
  ## SSE stream that emits a tool_call whose arguments are CUT MID-STREAM:
  ## no finish_reason, no [DONE]. The server just closes the connection.
  ## `cutAfter` controls how many chars of the arguments JSON arrive.
  let fullArgs = "{\"command\":\"" & cmd & "\"}"
  let partialArgs = fullArgs[0 ..< min(cutAfter, fullArgs.len)]
  let d = $(%*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
    "function":{"name":"bash","arguments":partialArgs}}]}}],"id":id})
  result = "data: " & d & "\n\n"
  # NO finish_reason, NO [DONE] — truncated

proc makeSseCompleteContent(text, id: string): string =
  ## Complete SSE stream with plain text content - no tool calls.
  let d = $(%*{"choices":[{"index":0,"delta":{"content":text},"finish_reason":"stop"}],"id":id})
  result = "data: " & d & "\n\n" & "data: [DONE]\n\n"

proc makeSseCompleteContentNoSpace(text, id: string): string =
  ## Complete SSE stream whose events are framed `data:{...}` with NO space
  ## after the colon (inference.hetzner.com's gateway frames vLLM chunks
  ## this way; captured live 2026-02). The SSE spec makes the leading space
  ## optional, so the parser must accept both.
  let d = $(%*{"choices":[{"index":0,"delta":{"content":text},"finish_reason":"stop"}],"id":id})
  result = "data:" & d & "\n\n" & "data:[DONE]\n\n"

proc makeSseEmptyWithFinish(finishReason, id: string;
    completionTokens = 0; reasoningTokens = 0): string =
  ## SSE stream that emits NO content/tools/reasoning deltas at all, only a
  ## terminal choice carrying finish_reason plus a usage chunk. This is the
  ## GLM/Qwen/gpt-oss failure mode where the model spent its whole token
  ## budget on internal reasoning and left content empty. The provider
  ## sends usage on a separate final chunk via stream_options.include_usage.
  result = ""
  if completionTokens > 0 or reasoningTokens > 0:
    let details = %*{"reasoning_tokens": %reasoningTokens}
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{},
      "finish_reason":finishReason}],"id":id} & "\n\n")
    result.add("data: " & $ %*{"choices":[],"id":id,
      "usage":{"prompt_tokens":5,"completion_tokens":completionTokens,
        "total_tokens":5+completionTokens,
        "completion_tokens_details":details}} & "\n\n")
  else:
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{},
      "finish_reason":finishReason}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseReasoningLines(lines: seq[string]; trailing, id: string): string =
  ## Pure-reasoning stream: one reasoning_content delta per line, then a
  ## content delta with finish_reason stop and [DONE]. `trailing` is what
  ## a healthy stream would deliver after thinking; the loop-guard tests
  ## assert it never arrives when the reasoning wedges.
  result = ""
  for l in lines:
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"reasoning_content":l & "\n"}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"content":trailing},"finish_reason":"stop"}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseMidStreamError(message, id: string; code = 502): string =
  ## OpenRouter mid-stream error: a `data:` chunk with a top-level `error`
  ## object and `choices[0].finish_reason` set to "error". The HTTP status
  ## is 200 (already committed), so the error arrives in-band. No [DONE]
  ## follows — the stream is terminated by the error event.
  result = "data: " & $ %*{"id":id,"object":"chat.completion.chunk",
    "created":1234567890,"model":"test/model","provider":"test",
    "error":{"code":code,"message":message},
    "choices":[{"index":0,"delta":{"content":""},"finish_reason":"error"}]} & "\n\n"

proc makeSseTruncatedContent(text, id: string): string =
  ## Content deltas, then the server just closes: NO finish_reason, NO
  ## [DONE], NO usage. The exact shape of a proxy/LB cutting a healthy
  ## reply mid-sentence (seen live: half a sentence painted, then the
  ## turn ended and the prompt came back as if the model had finished).
  result = "data: " & $ %*{"choices":[{"index":0,"delta":{"content":text}}],"id":id} & "\n\n"
  # NO finish_reason, NO [DONE], NO usage — truncated

proc makeSseContentUsageNoFinish(text, id: string): string =
  ## Content delta, then a usage chunk, then clean EOF: NO finish_reason
  ## and NO [DONE]. Some gateways end exactly this way after billing —
  ## usage delivered means the turn completed, so the truncation guard
  ## must NOT flag it (the false-positive class that got the original
  ## May-2026 guard disabled).
  result = "data: " & $ %*{"choices":[{"index":0,"delta":{"content":text}}],"id":id} & "\n\n"
  result.add("data: " & $ %*{"choices":[],"id":id,
    "usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}} & "\n\n")

proc makeSseMidStreamErrorAfterContent(content, message, id: string; code = 502): string =
  ## Mid-stream error after some content was already streamed: a content
  ## delta, then the error chunk. The partial content must NOT be returned
  ## as a valid assistant turn — the error takes priority.
  result = "data: " & $ %*{"choices":[{"index":0,"delta":{"content":content}}],"id":id} & "\n\n"
  result.add(makeSseMidStreamError(message, id, code))

proc makeSseReasoningThenTool(reasoning, cmd, id: string): string =
  ## SSE with reasoning_content first, then a tool_call in many fragments.
  result = ""
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"reasoning_content":reasoning}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
    "function":{"name":"bash","arguments":"{"}}]}}],"id":id} & "\n\n")
  for p in @["\"command\":\"", cmd, "\"}"]:
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
      "function":{"arguments":p}}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseMistralChunkedThinking(thinking, text, id: string): string =
  ## Mistral-native reasoning stream (zai-glm-5-2 on api.mistral.ai, and
  ## first-party mistral-medium-3-5): while the model thinks, delta.content
  ## is an ARRAY of typed chunks instead of a string; the answer phase goes
  ## back to plain strings. No reasoning_content field anywhere. Shapes
  ## captured live against api.mistral.ai.
  result = ""
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "role":"assistant","content":""}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"index":0,
    "content":[{"type":"thinking","closed":true,
    "thinking":[{"type":"text","text":thinking}]}]}}],"id":id} & "\n\n")
  # thinking -> answer transition can carry a text chunk in the array
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"index":0,
    "content":[{"type":"text","text":"OK, "}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "index":0,"content":text}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "index":0,"content":""},"finish_reason":"stop"}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseMistralChunkedThinkingTool(think1, think2, args, id: string): string =
  ## Same Mistral chunked-thinking stream, but the turn ends in a tool
  ## call. Live shape: thinking fragments and tool_calls deltas interleave,
  ## sometimes in the SAME delta (tool_calls + a content array together).
  result = ""
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"index":0,
    "content":[{"type":"thinking","closed":true,
    "thinking":[{"type":"text","text":think1}]}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "tool_calls":[{"id":"chatcmpl-tool-" & id,"type":"function",
    "function":{"name":"bash","arguments":""},"index":0}],"index":0,
    "content":[{"type":"thinking","closed":true,
    "thinking":[{"type":"text","text":think2}]}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "tool_calls":[{"type":"function","function":{"arguments":args},
    "index":0}],"index":0,"content":""}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{
    "index":0,"content":""},"finish_reason":"tool_calls"}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

proc makeSseMultiTool(cmd1, cmd2, id: string): string =
  ## SSE stream with two tool_calls, each fragmented across deltas.
  result = ""
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
    "function":{"name":"bash","arguments":"{"}}]}}],"id":id} & "\n\n")
  for p in @["\"command\":\"", cmd1, "\"}"]:
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,
      "function":{"arguments":p}}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,
    "function":{"name":"bash","arguments":"{"}}]}}],"id":id} & "\n\n")
  for p in @["\"command\":\"", cmd2, "\"}"]:
    result.add("data: " & $ %*{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,
      "function":{"arguments":p}}]}}],"id":id} & "\n\n")
  result.add("data: " & $ %*{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}],"id":id} & "\n\n")
  result.add("data: [DONE]\n\n")

# ---------------------------------------------------------------------------
# Local HTTP server serving canned SSE.
# ---------------------------------------------------------------------------

type
  SseServer = ref object
    socket: Socket
    port: Port
    response: string
    capturedHeaders*: seq[string]
      ## Request header lines read by serveCaptureHeaders; read after
      # joinThread. Drives the OpenCode Zen/Go header contract tests.
    bodies*: seq[string]
      ## Every request body served by serveRetrySecondResponse, in order;
      # read after joinThread. Drives the tool-call continuation test.
    capturedBody*: string
      ## Request body read by serveAnthropicCapture; read after
      # joinThread. Drives the Anthropic /messages translation tests.
    acceptDeadline: float
      ## Wakes a blocking accept() every 200ms so a serve thread whose client
      ## never dials (connection cache reuse, a transport retry that stays on
      ## the old socket) can pass its deadline and exit instead of blocking
      ## forever: the joinThread-after-it hang (1442s CI kill).
    served*: Atomic[int]
      ## Connections fully served. Incremented by the retry-now serve
      ## variants so a test can prove `:retry` did (or did not) resend.
    secondResponse*: string
      ## Second connection's body (the retry-now variants); `response` is
      ## always the first connection's.
    done*: Atomic[bool]
      ## Flipped by the test right before joinThread. Only serveRetryable
      ## reads it: it re-checks the flag on every 200ms accept wake so a
      ## serve loop that would otherwise park until acceptDeadline joins
      ## within one wake.

proc setSocketTimeoutMs(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = Time(ms div 1000)
    tv.tv_usec = Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO,
                       addr tv, sizeof(tv).SockLen)

proc acceptWithinDeadline(server: SseServer; client: var Socket): bool =
  ## Accept with a deadline. Returns false when no client dialed in time,
  ## letting serve threads (and their joiners) terminate instead of hanging
  ## on an accept that will never come. Waits via selectRead, not
  ## SO_RCVTIMEO on the listening socket: accept(2) ignores that option on
  ## macOS, so a timeout-wrapped accept blocks forever there and the
  ## joiner hangs (observed as a deterministic 300s CI kill on macos-14).
  while epochTime() < server.acceptDeadline:
    var fds = @[server.socket.getFd]
    try:
      if selectRead(fds, 200) == 0:
        continue  # No pending connection yet: re-check the deadline.
      server.socket.accept(client)
      return true
    except OSError:
      discard
  false

proc acceptUntilDone(server: SseServer; client: var Socket): bool =
  ## acceptWithinDeadline, plus a stop flag the caller flips before
  ## joinThread: a serve loop that would otherwise park in accept until
  ## the deadline joins within one 200ms selectRead window.
  while not server.done.load(moAcquire) and epochTime() < server.acceptDeadline:
    var fds = @[server.socket.getFd]
    try:
      if selectRead(fds, 200) == 0:
        continue
      server.socket.accept(client)
      return true
    except OSError:
      discard
  false

proc newSseServer(response: string): SseServer =
  result = SseServer(socket: newSocket(), response: response,
                     acceptDeadline: epochTime() + 30.0)
  result.socket.setSockOpt(OptReuseAddr, true)
  result.socket.bindAddr(Port(0))
  result.socket.listen()
  result.socket.setSocketTimeoutMs(200)
  result.done.store(false, moRelaxed)
  result.served.store(0, moRelaxed)
  let (_, p) = result.socket.getLocalAddr()
  result.port = p

proc readRequestHead(client: Socket): int =
  ## Read the request headers up to the blank line; return Content-Length.
  while true:
    let line = client.recvLine(timeout = 3000)
    let s = line.strip()
    if s.len == 0: return result
    if s.toLowerAscii().startsWith("content-length:"):
      result = try: parseInt(s.split(":")[1].strip) except ValueError: 0

proc drainRequestBody(client: Socket; contentLength: int): string =
  ## Consume exactly the Content-Length body bytes before close(). Reading
  ## headers alone leaves the POST body unread in the socket's receive
  ## buffer, and a close() with unread data makes the kernel send RST
  ## instead of FIN; the RST can discard response bytes already queued on
  ## the client, which then sees a 200 head with an empty body and retries
  ## into a server that only accepts one connection (the suite hang).
  ## Runs AFTER the response is fully sent: draining first can deadlock
  ## against the client's send timeout on a partially-written request.
  if contentLength <= 0: return
  var bodyBuf = newString(contentLength)
  var got = 0
  while got < contentLength:
    let r = client.recv(bodyBuf, contentLength - got, timeout = 10_000)
    if r == 0: break
    got += r
  result = bodyBuf

proc serveOnce(server: SseServer) =
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  let contentLength = client.readRequestHead()
  let body = server.response
  let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
  try:
    client.send(resp)
    let chunk = toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n"
    client.send(chunk)
    client.send("0\r\n\r\n")
    discard client.drainRequestBody(contentLength)
  except CatchableError:
    discard  # client RST'd mid-reply: drop the connection, never spin
  client.close()

proc serveOnceDelayedHead(server: SseServer; delayMs: int) =
  ## Like serveOnce but sleeps `delayMs` before sending the HTTP response
  ## head. Models providers (z.ai GLM) that hold the connection for several
  ## seconds while the model warms up before emitting even the status line.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  let contentLength = client.readRequestHead()
  sleep(delayMs)
  let body = server.response
  let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
  try:
    client.send(resp)
    let chunk = toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n"
    client.send(chunk)
    client.send("0\r\n\r\n")
    discard client.drainRequestBody(contentLength)
  except CatchableError:
    discard  # client died while we delayed: drop it, never spin
  client.close()

proc serveThread(server: SseServer) {.thread.} =
  serveOnce(server)

proc serveRetryable(server: SseServer) {.thread.} =
  ## Like serveThread, but serves every connection until the test flips
  ## `server.done` or the accept deadline passes. The transport re-dials
  ## once when a first attempt dies on a socket error (the RST race
  ## documented at drainRequestBody); against a one-shot server that
  ## retry then waits out the whole quiet window for a head the dead
  ## server can never send — the 300s CI watchdog kills. Serving the
  ## re-dial turns that flake into a slightly slower green run.
  while true:
    var client: Socket
    if not server.acceptUntilDone(client): return
    let contentLength = client.readRequestHead()
    let body = server.response
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
    try:
      client.send(resp)
      let chunk = toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n"
      client.send(chunk)
      client.send("0\r\n\r\n")
      discard client.drainRequestBody(contentLength)
    except CatchableError:
      discard  # dead re-dialing client (the RST race): serve its re-dial
    client.close()

proc serveRetrySecondResponse(server: SseServer) {.thread.} =
  ## Connection 1 gets `response`, every later connection gets
  ## `secondResponse` until the test flips `done`: the wire shape of a
  ## truncated-then-retried stream — first attempt cut mid-response, the
  ## resend answered in full.
  var round = 0
  while true:
    var client: Socket
    if not server.acceptUntilDone(client): return
    let contentLength = client.readRequestHead()
    let body = if round == 0: server.response else: server.secondResponse
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
    try:
      client.send(resp)
      let chunk = toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n"
      client.send(chunk)
      client.send("0\r\n\r\n")
      server.bodies.add client.drainRequestBody(contentLength)
      server.served.store(round + 1, moRelease)
    except CatchableError:
      discard  # dead re-dialing client (the RST race)
    client.close()
    inc round

proc url(server: SseServer): string =
  # Bare endpoint like production provider urls; the transport appends
  # /chat/completions (or /responses) itself.
  "http://127.0.0.1:" & $server.port.uint16 & "/v1"

proc testProfile(server: SseServer): Profile =
  Profile(name: "test", url: server.url, key: "test-key",
          model: "test-model", family: "glm")

proc museProfile(server: SseServer): Profile =
  Profile(name: "meta.muse-spark-1.3", url: server.url, key: "test-key",
          model: "muse-spark-1.3", family: "muse", reasoning: "high")

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

suite "streaming SSE tool-call accumulation":
  test "complete fragmented tool_call reassembles correct arguments":
    let server = newSseServer(makeSseToolDeltas("echo HELLO_WORLD_42", "id-1"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "run echo HELLO"}], usage, 0)
    check result != nil
    check result{"tool_calls"}.len == 1
    let args = result{"tool_calls"}[0]{"function"}{"arguments"}.getStr()
    check args == "{\"command\":\"echo HELLO_WORLD_42\"}"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "truncated tool_call mid-stream (no finish_reason) retries, returns the complete call":
    # First connection cuts the tool_call arguments mid-stream (no
    # finish_reason, no [DONE], no usage); the resend answers in full.
    # The truncation guard must flag attempt 1 as a retryable transport
    # error so callModel resends instead of executing a tool with partial
    # JSON arguments (the June-2026 silent-partial regression).
    resetRetryLevels()
    patientRetryEnabled = false
    defer: patientRetryEnabled = true
    let server = newSseServer(makeSseTruncatedToolDelta("echo TRUNCATED", "id-2", cutAfter = 12))
    server.secondResponse = makeSseToolDeltas("echo COMPLETE_ARGS", "id-2b")
    var srv: Thread[SseServer]
    createThread(srv, serveRetrySecondResponse, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "run echo TRUNCATED"}], usage, 0)
    check result != nil
    check result{"tool_calls"}.len == 1
    let args = result{"tool_calls"}[0]{"function"}{"arguments"}.getStr()
    check args == "{\"command\":\"echo COMPLETE_ARGS\"}"
    check server.served.load(moAcquire) >= 2  # truncated attempt + resend
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "truncated plain content retries, returns the complete reply":
    # The observed live failure: a text reply cut mid-sentence (no
    # finish_reason, no [DONE], no usage) used to come back as a complete
    # assistant turn — half an answer, then the prompt. Now it retries and
    # the user gets the whole reply.
    resetRetryLevels()
    patientRetryEnabled = false
    defer: patientRetryEnabled = true
    let server = newSseServer(makeSseTruncatedContent(
      "Booting. Polling until the guest agent", "id-tr-1"))
    server.secondResponse = makeSseCompleteContent(
      "Booting. Polling until the guest agent answers: done.", "id-tr-2")
    var srv: Thread[SseServer]
    createThread(srv, serveRetrySecondResponse, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "poll"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() ==
      "Booting. Polling until the guest agent answers: done."
    check server.served.load(moAcquire) >= 2
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "usage without [DONE]/finish_reason counts as complete":
    # Guard against the false-positive class that got the original guard
    # disabled: a gateway that closes after the usage chunk, never sending
    # finish_reason or [DONE]. Usage delivered = turn complete; the reply
    # must come through on the first attempt, no retry.
    resetRetryLevels()
    patientRetryEnabled = false
    defer: patientRetryEnabled = true
    let server = newSseServer(makeSseContentUsageNoFinish(
      "complete via usage", "id-u1"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "hi"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == "complete via usage"
    check usage.totalTokens == 7
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "complete plain content - no tool calls":
    let server = newSseServer(makeSseCompleteContent("Hello from the model!", "id-3"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "say hello"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == "Hello from the model!"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "data: field without leading space parses (hetzner framing)":
    let server = newSseServer(makeSseCompleteContentNoSpace("Hello from the model!", "id-ns"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "say hello"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == "Hello from the model!"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "reasoning then fragmented tool_call":
    let server = newSseServer(makeSseReasoningThenTool("Let me run a command.", "echo MIXED_99", "id-4"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "run echo MIXED"}], usage, 0)
    check result != nil
    check result{"tool_calls"}.len == 1
    let args = result{"tool_calls"}[0]{"function"}{"arguments"}.getStr()
    check args == "{\"command\":\"echo MIXED_99\"}"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "mistral chunked thinking folds into content and reasoning":
    let server = newSseServer(makeSseMistralChunkedThinking(
      "The user asks for a short reply.", "all good.", "id-m1"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "say ok"}], usage, 0)
    check result != nil
    check result{"content"}.getStr == "OK, all good."
    check result{"reasoning_content"}.getStr == "The user asks for a short reply."
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "mistral chunked thinking interleaved with a tool call":
    let server = newSseServer(makeSseMistralChunkedThinkingTool(
      "The user wants a command. ", "I will call bash.",
      "{\"command\":\"echo MISTRAL_TOOL_9\"}", "id-m2"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "run echo"}], usage, 0)
    check result != nil
    check result{"tool_calls"}.len == 1
    check result{"tool_calls"}[0]{"function"}{"arguments"}.getStr ==
      "{\"command\":\"echo MISTRAL_TOOL_9\"}"
    check result{"reasoning_content"}.getStr ==
      "The user wants a command. I will call bash."
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "two tool_calls both fragmented reassemble correctly":
    let server = newSseServer(makeSseMultiTool("echo FIRST", "echo SECOND", "id-5"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server), %*[{"role": "user", "content": "run two commands"}], usage, 0)
    check result != nil
    check result{"tool_calls"}.len == 2
    check result{"tool_calls"}[0]{"function"}{"arguments"}.getStr() == "{\"command\":\"echo FIRST\"}"
    check result{"tool_calls"}[1]{"function"}{"arguments"}.getStr() == "{\"command\":\"echo SECOND\"}"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "GLM tool_stream set for z.ai (streamhttp truncation fixed)":
    # GLM-5.2 with tool_stream=true fragments tool-call arguments into many
    # tiny per-token deltas. This was disabled to dodge a streamhttp TLS
    # truncation bug; that bug is fixed (streamhttp >= 0.2.0), so tool_stream
    # is back on for the first-party z.ai API. The fragmented tool_call
    # reassembly tests above are the real regression guard for the per-token
    # delta path this enables.
    let p = Profile(url: "stub://", family: "glm",
                    model: "glm-5.2", name: "zai.glm-5.2")
    let body = parseJson("{\"model\":\"glm-5.2\"}")
    applyStreamingOptions(p, body)
    check body.hasKey("tool_stream")
    check body{"tool_stream"}.getBool == true


suite "streaming SSE: slow response head":
  # Regression: readResponseHead used the same QuietRecvWakeMs-bounded recv
  # as the streaming body loop, but treated StreamTimeoutError as a stale-conn
  # failure. A provider that holds the connection for seconds before sending
  # even the HTTP status line (z.ai GLM, ~7s to first byte) burned both
  # stale-conn retries and then failed with "recv timed out" — hanging every
  # request on macOS where the head arrives after the 500ms poll window. The
  # fix loops on StreamTimeoutError (re-checking interrupt/quiet) so a slow
  # head is normal, not a dead connection. This test delays the head past the
  # recv wake window and asserts the request still completes.
  test "slow head (>recv wake window) still succeeds":
    let server = newSseServer(makeSseCompleteContent("slow but done", "id-slow"))
    proc delayedThread(s: SseServer) {.thread.} = serveOnceDelayedHead(s, 1400)
    var thr: Thread[SseServer]
    createThread(thr, delayedThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "say hi"}], usage, 0)
    joinThread(thr)
    check result != nil
    check result{"content"}.getStr() == "slow but done"
    server.socket.close()
    closeCachedStreamConn()

suite "streaming SSE: empty-content with finish_reason":
  # The bug: GLM/Qwen/gpt-oss reasoning models routinely return 200 OK with a
  # well-formed body where content is empty and the model spent its whole
  # token budget on reasoning (finish_reason "length"). The empty-content
  # auto-handling mode must NOT treat this as a transport error. callModel
  # returns a minimal assistant message tagged with finish_reason so runTurns
  # can branch on it (escalate max_tokens on "length", steer on "stop",
  # terminal on "content_filter"). These are the streaming-equivalent guards
  # for the non-stream tests in test_http_nonstream.nim.
  test "empty with finish_reason length returns a tagged msg, not an error":
    let server = newSseServer(
      makeSseEmptyWithFinish("length", "id-empty-length",
        completionTokens = 8192, reasoningTokens = 8192))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == ""
    check result{"finish_reason"}.getStr == "length"
    check usage.reasoningTokens == 8192
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "empty with finish_reason stop returns a tagged msg, not an error":
    let server = newSseServer(makeSseEmptyWithFinish("stop", "id-empty-stop"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == ""
    check result{"finish_reason"}.getStr == "stop"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "empty with finish_reason content_filter returns a tagged msg":
    let server = newSseServer(
      makeSseEmptyWithFinish("content_filter", "id-empty-cf"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check result != nil
    check result{"finish_reason"}.getStr == "content_filter"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()


suite "reasoning repetition guard (pure)":
  # Field shapes from the calibration corpus (43,695 saved reasoning
  # records): the tensorx 20261007T114126 thinking loop must fire, sane
  # reasoning that merely repeats a topic phrase, and reasoning quoting
  # dense structured output, must not.
  const loopLine = """- "Die Schule der magischen Tiere" alikes: "Die Schule der magischen Tiere"..."""

  test "recorded loop shape fires":
    check reasoningLoops(repeat(loopLine & "\n", 12))

  test "loop lines interleaved with fresh prose still fire":
    var text = ""
    for i in 0 ..< 12:
      text.add loopLine & "\n"
      if i mod 2 == 0:
        text.add "Real candidates from memory of the market, round " & $i & ".\n"
    check reasoningLoops(text)

  test "nine repeats stay under the tripwire":
    check not reasoningLoops(repeat(loopLine & "\n", 9))

  test "sane brainstorm repeating a topic phrase does not fire":
    # Same session, first reasoning record: "Die drei ??? Kids" is the
    # topic and appears a dozen times, but every sentence differs.
    let sane = @[
      "The user asks for Hoerspiel recommendations for a sensitive 8yo.",
      "Die drei ??? Kids is for younger kids, milder than the original.",
      "\"Die drei ??? Kids\" - mild detective stories, age 7 and up.",
      "\"Die drei ??? Kids\" is the top recommendation given TKKG junior.",
      "Maybe list Die drei ??? Kids first, then Fuenf Freunde as backup.",
      "The gap between Die drei ??? Kids and the original is scare factor.",
      "Age ratings for Die drei ??? Kids say ab 6, kids are 10 in stories.",
      "Some Die drei ??? Kids folgen play with Grusel but resolve rationally.",
      "I should verify Die drei ??? Kids claims via web search before.",
      "Also note Die drei !!! as the girls' trio variant, milder again."]
    check not reasoningLoops(repeat(sane.join("\n") & "\n\n", 3))

  test "reasoning quoting dense structured output does not fire":
    # 20260914T065736: decoding a screen row-by-row. Pure data echoes must
    # not dominate the count even at high density.
    let rows = @[
      "- r2: m (receipt), r3: j, r4: A, r5: m, r6: B",
      "- r7-13: AAAAAAAA (7 bright, r7..r13)",
      "r14: B, r15: A, r16: m, r17: B, r18: A, r19: A, r20: B",
      "r21: A, r22: m, r23: B, r24: A, r25: A, r26: B, r27: j, r28: m",
      "observed r18-26: AABAmBAAB - turns 4+answer+receipt then turn 5",
      "r7-13 is the anomaly: 7 contiguous A rows, no separator blank",
      "r2: m, r3: j, r4: A - banner remnants scrolled above the receipt",
      "r14: B, r15: A, r16: m echo the same triple as r5, r6 - cached?",
      "decode r18 r19 r20 r21 r22 r23 r24 carefully before concluding",
      "r7 r8 r9 r10 r11 r12 r13 all bright - five-row echo plus answer"]
    check not reasoningLoops(repeat(rows.join("\n") & "\n", 3))

suite "streaming SSE: reasoning repetition guard":
  const loopLine = """- "Die Schule der magischen Tiere" alikes: "Die Schule der magischen Tiere"..."""

  test "wedged reasoning stream is cut and tagged, trailing content lost":
    # Field shape, tensorx glm-5.3-flash 20261007T114126: thinking repeats
    # one phrase until cut. The cut must land mid-stream - the content
    # delta and [DONE] after the loop are never consumed - and the message
    # carries the marker finish_reason for the turn loop's recovery.
    var lines: seq[string] = @[]
    for i in 0 ..< 40:
      lines.add loopLine
    let server = newSseServer(makeSseReasoningLines(lines,
      "SENTENCE_AFTER_CUT", "id-rloop"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check result != nil
    check result{"finish_reason"}.getStr == ReasoningLoopFinish
    check result{"content"}.getStr == ""
    check not result{"reasoning_content"}.getStr.contains("SENTENCE_AFTER_CUT")
    check result{"reasoning_content"}.getStr.contains("magischen")
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "topical but varied reasoning streams through untouched":
    # Same model and topic as the loop, but every sentence differs: no
    # cut, the trailing answer arrives, finish_reason is the provider's.
    let sane = @[
      "The user asks for Hoerspiel recommendations for a sensitive 8yo.",
      "Die drei ??? Kids is for younger kids, milder than the original.",
      "\"Die drei ??? Kids\" - mild detective stories, age 7 and up.",
      "\"Die drei ??? Kids\" is the top recommendation given TKKG junior.",
      "Maybe list Die drei ??? Kids first, then Fuenf Freunde as backup.",
      "The gap between Die drei ??? Kids and the original is scare factor.",
      "Age ratings for Die drei ??? Kids say ab 6, kids are 10 in stories.",
      "Some Die drei ??? Kids folgen play with Grusel but resolve rationally.",
      "I should verify Die drei ??? Kids claims via web search before.",
      "Also note Die drei !!! as the girls' trio variant, milder again."]
    var lines: seq[string] = @[]
    for round in 0 ..< 6:
      for s in sane:
        lines.add "(round " & $round & ") " & s
    let server = newSseServer(makeSseReasoningLines(lines,
      "Here is the list.", "id-rsane"))
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(testProfile(server),
      %*[{"role": "user", "content": "go"}], usage, 0)
    check result != nil
    check result{"finish_reason"}.getStr == "stop"
    check result{"content"}.getStr == "Here is the list."
    check result{"reasoning_content"}.getStr.len > ReasoningLoopTail
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

suite "streaming SSE: mid-stream error (OpenRouter)":
  # OpenRouter emits mid-stream provider failures as a `data:` chunk with a
  # top-level `error` object and finish_reason "error", all under HTTP 200.
  # Without explicit detection the error is swallowed: finish_reason "error"
  # builds an empty assistant message that the turn loop retries as a bare
  # empty reply, never showing the provider's error message. The transport
  # must surface the error so the user sees it.
  test "mid-stream error surfaces as ApiError with the provider message":
    # Use a 400 (non-retryable) so the error surfaces immediately without
    # callModel's retry backoff (the test server only accepts one conn).
    let server = newSseServer(
      makeSseMidStreamError("Provider disconnected unexpectedly", "id-err-1",
        code = 400))
    var srv: Thread[SseServer]
    createThread(srv, serveRetryable, server)
    var usage = Usage()
    var raised = false
    try:
      discard callModel(testProfile(server),
        %*[{"role": "user", "content": "go"}], usage, 0)
    except ApiError as e:
      raised = true
      check "Provider disconnected unexpectedly" in e.msg
    check raised
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "mid-stream error after partial content surfaces the error, not content":
    # 400 (non-retryable) so it surfaces on the first attempt.
    let server = newSseServer(
      makeSseMidStreamErrorAfterContent("partial text...",
        "Provider overloaded", "id-err-2", code = 400))
    var srv: Thread[SseServer]
    createThread(srv, serveRetryable, server)
    var usage = Usage()
    var raised = false
    try:
      discard callModel(testProfile(server),
        %*[{"role": "user", "content": "go"}], usage, 0)
    except ApiError as e:
      raised = true
      check "Provider overloaded" in e.msg
    check raised
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()


# ---------------------------------------------------------------------------
# verifyProfile
# ---------------------------------------------------------------------------
#
# The provider-verification ping shares the transport with callModel but
# used to run through stdlib `newHttpClient`. That client reads a chunked
# body via `socket.recvLine()` with no timeout, so a provider that accepts
# the connection then never sends the first SSE chunk (a transient network
# stall) blocked the main thread forever — the deadlock reproduced live as
# tid blocked in `wait_woken`. verifyProfile now uses the same bounded
# streamhttp path (setReadTimeoutMs → SO_RCVTIMEO) as callModel, so a stall
# surfaces as `(false, ...)` within VerifyTimeoutMs instead of hanging.
#
# These tests run the REAL transport (not -d:providerStub) against a local
# plain-HTTP server, mirroring the SSE tests above.

proc serveCaptureHeaders(server: SseServer) {.thread.} =
  ## Serve one complete-content SSE response, capturing every request
  ## header line into `server.capturedHeaders` for the caller to assert
  ## on (User-Agent, x-opencode-session).
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  var contentLength = 0
  while true:
    let line = client.recvLine(timeout = 3000)
    let s = line.strip()
    if s.len == 0: break
    server.capturedHeaders.add s.toLowerAscii()
    if s.toLowerAscii().startsWith("content-length:"):
      contentLength = try: parseInt(s.split(":")[1].strip) except ValueError: 0
  # Serve the server's configured response when one was set (the
  # /responses contract test needs a Responses-shaped stream), else the
  # historical chat-completions complete-content body.
  let body = if server.response.len > 0: server.response
              else: makeSseCompleteContent("ok", "cap-1")
  try:
    client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    client.send(toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n")
    client.send("0\r\n\r\n")
    server.capturedBody = client.drainRequestBody(contentLength)
  except CatchableError:
    discard
  client.close()

proc serveVerifyOk(server: SseServer) {.thread.} =
  ## Serve a minimal 200 OK SSE ping response. The request body is drained
  ## after the response so the closing FIN is not downgraded to an RST.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  let contentLength = client.readRequestHead()
  let body = "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}," &
    "\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
  try:
    client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    client.send(toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n")
    client.send("0\r\n\r\n")
    discard client.drainRequestBody(contentLength)
  except CatchableError:
    discard
  client.close()

proc serveVerifySilent(server: SseServer) {.thread.} =
  ## Accept the connection, drain the request, then hold the socket open
  ## WITHOUT EVER REPLYING. This is the deadlock case: connect and the
  ## request succeed, but the response head never arrives, so an unbounded
  ## recv hangs forever. The client is silent after its request, so we just
  ## sleep; on client teardown the peer-closed socket surfaces as a
  ## recv returning "", which lets us exit.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  client.setSocketTimeoutMs(200)
  while client.recvLine(timeout = 3000).strip() != "":
    discard
  let deadline = epochTime() + 60.0
  while epochTime() < deadline:
    let chunk = try: client.recv(64, timeout = 200) except CatchableError: "x"
    # A timeout raises TimeoutError (caught → "x"); a real peer close
    # returns "". Only break on a genuine 0-length read.
    if chunk.len == 0: break
    sleep(50)
  client.close()

proc pingProfile(server: SseServer): Profile =
  Profile(name: "test", url: server.url, key: "test-key",
          model: "test-model", family: "glm")

suite "verifyProfile bounded against silent provider":
  test "happy path: 200 SSE verifies ok":
    let server = newSseServer("")
    var thr: Thread[SseServer]
    createThread(thr, serveVerifyOk, server)
    # Drop any connection cached from an earlier suite's server first:
    # verifyProfile would happily reuse it (its peer already answered and
    # closed), never dial THIS server, and the joinThread below would wait
    # forever on an accept that never comes. The 1442s CI hang.
    closeCachedStreamConn()
    let (ok, err) = verifyProfile(pingProfile(server))
    joinThread(thr)
    server.socket.close()
    check ok == true
    check err == ""
    closeCachedStreamConn()

  test "silent-after-accept does not hang (returns false promptly)":
    # Regression: before the fix this deadlocked the main thread in a
    # timeout-less recv. Now the bounded streamhttp recv wakes every
    # QuietRecvWakeMs, and VerifyTimeoutMs caps the whole ping, so this
    # returns (false, ...) in well under a minute instead of hanging.
    let server = newSseServer("")
    var thr: Thread[SseServer]
    createThread(thr, serveVerifySilent, server)
    closeCachedStreamConn()
    let t0 = epochTime()
    let (ok, err) = verifyProfile(pingProfile(server))
    let elapsed = epochTime() - t0
    joinThread(thr)
    server.socket.close()
    check ok == false
    check err.len > 0
    # The test build shrinks VerifyTimeoutMs to 3s (see .nims), so a bounded
    # return is ~3s; an unbounded one would run the full 60s hold. Allow
    # generous headroom over the 3s budget but well under the 60s deadline.
    check elapsed < 20.0

suite "request headers (OpenCode Zen/Go contract)":
  # Issue #32: OpenCode Zen/Go require x-opencode-session on every request
  # (routing/session affinity; headerless requests rejected from 2026-09-06)
  # and asked for an identifying User-Agent. These drive the REAL transport
  # and assert on the header lines the server actually received.
  test "every request carries User-Agent 3code <version>":
    let server = newSseServer("")
    var thr: Thread[SseServer]
    createThread(thr, serveCaptureHeaders, server)
    closeCachedStreamConn()
    var usage: Usage
    discard callModel(testProfile(server),
      %*[{"role": "user", "content": "hi"}], usage, 0)
    joinThread(thr)
    server.socket.close()
    check server.capturedHeaders.filterIt(it.startsWith("user-agent:")).len == 1
    check ("user-agent: " & modelUserAgent().toLowerAscii()) in
      server.capturedHeaders[0..^1].join("\n")
    # Request line: the profile url is a bare /v1 endpoint and the transport
    # appends /chat/completions exactly once (no doubled path).
    check server.capturedHeaders.len > 0
    check server.capturedHeaders[0] ==
      "post /v1/chat/completions http/1.1"
    closeCachedStreamConn()

  test "opencode gateway gets x-opencode-session; other providers do not":
    let server = newSseServer("")
    var thr: Thread[SseServer]
    createThread(thr, serveCaptureHeaders, server)
    closeCachedStreamConn()
    var usage: Usage
    let p = Profile(name: "opencode.glm-5.3", url: server.url,
                    key: "test-key", model: "glm-5.3", family: "glm")
    conversationId = ""
    discard callModel(p, %*[{"role": "user", "content": "hi"}], usage, 0)
    joinThread(thr)
    server.socket.close()
    let hdrs = server.capturedHeaders.join("\n")
    check hdrs.contains("x-opencode-session: 3code-")  # one-shot fallback
    closeCachedStreamConn()

  test "conversationId rides the header when published":
    let server = newSseServer("")
    var thr: Thread[SseServer]
    createThread(thr, serveCaptureHeaders, server)
    closeCachedStreamConn()
    var usage: Usage
    let p = Profile(name: "opencodego.glm-5.3", url: server.url,
                    key: "test-key", model: "glm-5.3", family: "glm")
    conversationId = "20260903T101415"
    defer: conversationId = ""
    discard callModel(p, %*[{"role": "user", "content": "hi"}], usage, 0)
    joinThread(thr)
    server.socket.close()
    # The capture lowercases lines, so compare on the lowered id.
    check "x-opencode-session: 20260903t101415" in server.capturedHeaders.join("\n")
    closeCachedStreamConn()

  test "responses wire carries prompt_cache_key and parses cached tokens (gh #58)":
    # End-to-end over the REAL transport: an openai profile resolves to
    # /responses, the published conversation id rides the request body as
    # prompt_cache_key (the cache-affinity fix for the sporadic ↻ bar),
    # and the Codex-shaped usage in response.completed feeds ↻. The
    # first-party API-key path sends no affinity header.
    let completed = $(%*{
      "type": "response.completed",
      "response": {"status": "completed",
        "output": [{"type": "message",
          "content": [{"type": "output_text", "text": "ok"}]}],
        "usage": {"input_tokens": 10, "output_tokens": 2,
          "total_tokens": 12,
          "input_tokens_details": {"cached_tokens": 6}}}})
    let server = newSseServer(
      "event: response.completed\n\ndata: " & completed & "\n\n" &
      "data: [DONE]\n\n")
    var thr: Thread[SseServer]
    createThread(thr, serveCaptureHeaders, server)
    closeCachedStreamConn()
    var usage: Usage
    let p = Profile(name: "openai.gpt-5.6", url: server.url,
                    key: "test-key", model: "gpt-5.6", family: "gpt")
    conversationId = "20260903T101415"
    defer: conversationId = ""
    # A wire-format drift would make callModel see an empty reply; patient
    # retry (the default) would then hang the test behind its ~36h curve.
    # Surface such a drift in ~1min instead.
    patientRetryEnabled = false
    defer: patientRetryEnabled = true
    discard callModel(p, %*[{"role": "user", "content": "hi"}], usage, 0)
    joinThread(thr)
    server.socket.close()
    check server.capturedHeaders[0] == "post /v1/responses http/1.1"
    check "\"prompt_cache_key\":\"20260903T101415\"" in server.capturedBody
    check "session_id:" notin server.capturedHeaders.join("\n")
    check usage.cachedTokens == 6
    closeCachedStreamConn()

  test "responses stream cut before response.completed retries, returns the complete reply":
    # /responses twin of the chat-completions truncation bug: deltas
    # arrived, then the socket died with no response.completed. The old
    # fallback built an assistant message from the partial accumulator —
    # half a reply handed back as finished. The transport must flag it
    # and callModel must resend.
    resetRetryLevels()
    patientRetryEnabled = false
    defer: patientRetryEnabled = true
    let truncated = "event: response.output_text.delta\n\ndata: " &
      $(%*{"type": "response.output_text.delta", "delta": "Half an answer"}) & "\n\n"
    let done = "event: response.output_text.delta\n\ndata: " &
      $(%*{"type": "response.output_text.delta", "delta": "ignored"}) & "\n\n" &
      "event: response.completed\n\ndata: " & $(%*{
        "type": "response.completed",
        "response": {"status": "completed",
          "output": [{"type": "message",
            "content": [{"type": "output_text", "text": "The whole answer"}]}],
          "usage": {"input_tokens": 10, "output_tokens": 2,
            "total_tokens": 12}}}) & "\n\n" &
      "data: [DONE]\n\n"
    let server = newSseServer(truncated)
    server.secondResponse = done
    var srv: Thread[SseServer]
    createThread(srv, serveRetrySecondResponse, server)
    var usage: Usage
    let p = Profile(name: "openai.gpt-5.6", url: server.url,
                    key: "test-key", model: "gpt-5.6", family: "gpt")
    let result = callModel(p, %*[{"role": "user", "content": "hi"}], usage, 0)
    check result != nil
    check result{"content"}.getStr() == "The whole answer"
    check server.served.load(moAcquire) >= 2
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

# ---------------------------------------------------------------------------
# Non-streaming transport vs the quiet watchdog
# ---------------------------------------------------------------------------

proc serveNonStreamDelayed(server: SseServer; delayMs: int) =
  ## Serve one complete NON-streaming JSON completion after `delayMs` of
  ## total wire silence: exactly what every provider does with
  ## `"stream": false` while the model generates. Reasoning models hold
  ## this silence for minutes, far past the quiet watchdog's 45s budget.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  let contentLength = client.readRequestHead()
  sleep(delayMs)
  let body = $ %*{"choices": [{"index": 0,
      "message": {"content": "BATCH_SURVIVED", "reasoning_content": ""},
      "finish_reason": "stop"}],
    "usage": {"prompt_tokens": 5, "completion_tokens": 2, "total_tokens": 7}}
  try:
    client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" &
      "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body)
    discard client.drainRequestBody(contentLength)
  except CatchableError:
    discard
  client.close()

proc serveBlackHoleThen401(server: SseServer) {.thread.} =
  ## Connection 1 accepts, reads the request, then says NOTHING forever
  ## (a black-holed peer holding the socket open). Connection 2 answers
  ## 401 so callModel's retry after the non-streaming cap terminates fast.
  var c1: Socket
  if not server.acceptWithinDeadline(c1): return
  discard c1.readRequestHead()
  var c2: Socket
  if not server.acceptWithinDeadline(c2):
    c1.close()
    return
  discard c2.readRequestHead()
  let body = "{\"error\":\"unauthorized\"}"
  try:
    c2.send("HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\n" &
      "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body)
  except CatchableError:
    discard
  c2.close()
  c1.close()

type QuietWatchSim = ref object
  ## Scaled-down stand-in for fatprompt's quietWatchLoop: fires
  ## requestQuietShutdown when the provider-activity clock goes 900ms
  ## stale (production budget: QuietTooLongMs = 45s).
  lastActivityMs: Atomic[int]
  stop: Atomic[bool]

proc quietWatchSimLoop(w: QuietWatchSim) {.thread.} =
  while not w.stop.load(moRelaxed):
    if int(epochTime() * 1000) - w.lastActivityMs.load(moRelaxed) > 900:
      requestQuietShutdown()
    sleep(50)

suite "non-streaming transport: provider silence is not a dead link":
  # :streaming off posts "stream": false; the provider then says NOTHING
  # until the whole completion is ready. The 45s quiet watchdog (fed via
  # the providerActivity hook, which the streaming path feeds per SSE
  # line) saw that silence as a dead connection and killed the request;
  # callModel retried, the generation restarted from scratch, and the
  # watchdog killed it again: the continuous network warnings users saw
  # on every :streaming off turn past the first with slower providers
  # (DeepSeek answers inside 45s, so it was immune). The non-streaming
  # wait loops now feed the watchdog on every QuietRecvWakeMs tick.

  var savedStreaming: bool

  setup:
    savedStreaming = streamingEnabled
    streamingEnabled = false
    closeCachedStreamConn()

  teardown:
    streamingEnabled = savedStreaming
    setApiStreamHooks(ApiStreamHooks())
    closeCachedStreamConn()
    clearNetworkQuiet()

  test "providerActivity is fed throughout a long non-streaming wait":
    var marks: Atomic[int]
    marks.store(0, moRelaxed)
    setApiStreamHooks(ApiStreamHooks(
      providerActivity: proc() = discard marks.fetchAdd(1, moRelaxed)))
    let server = newSseServer("")
    var srv: Thread[SseServer]
    proc delayed(s: SseServer) {.thread.} = serveNonStreamDelayed(s, 1400)
    createThread(srv, delayed, server)
    var usage: Usage
    let msg = callModel(testProfile(server),
      %*[{"role": "user", "content": "hi"}], usage, 0)
    joinThread(srv)
    server.socket.close()
    check msg != nil
    check msg{"content"}.getStr == "BATCH_SURVIVED"
    # Send/head/body marks are 3; the 1400ms head wait must add at least
    # one QuietRecvWakeMs (500ms) tick mark of its own. Before the fix
    # the wait was fed nothing, so the count stayed at 3.
    check marks.load(moRelaxed) >= 4

  test "simulated quiet watchdog never fires during a slow generation":
    let sim = QuietWatchSim()
    sim.lastActivityMs.store(int(epochTime() * 1000), moRelaxed)
    setApiStreamHooks(ApiStreamHooks(
      providerActivity: proc() =
        sim.lastActivityMs.store(int(epochTime() * 1000), moRelaxed)))
    var watch: Thread[QuietWatchSim]
    createThread(watch, quietWatchSimLoop, sim)
    let server = newSseServer("")
    var srv: Thread[SseServer]
    proc delayed(s: SseServer) {.thread.} = serveNonStreamDelayed(s, 2000)
    createThread(srv, delayed, server)
    var usage: Usage
    var raised = false
    var msg: JsonNode
    try:
      msg = callModel(testProfile(server),
        %*[{"role": "user", "content": "hi"}], usage, 0)
    except ApiError:
      raised = true
    sim.stop.store(true, moRelaxed)
    joinThread(watch)
    joinThread(srv)
    server.socket.close()
    check not raised
    check msg != nil
    check msg{"content"}.getStr == "BATCH_SURVIVED"

  test "black-holed non-streaming request dies at the non-stream cap":
    # The feed-the-watchdog fix alone would leave a peer that holds the
    # socket open but never sends waiting forever (provider silence is
    # indistinguishable from a black hole at the transport level). The
    # NonStreamTooLongMs ceiling (30min in production, shrunk to 5s in
    # this binary) bounds the wait: the stall must surface as a network
    # quiet error, retry, and terminate on the second connection's 401 —
    # not hang until the user interrupts.
    let server = newSseServer("")
    var srv: Thread[SseServer]
    createThread(srv, serveBlackHoleThen401, server)
    var usage: Usage
    let t0 = epochTime()
    var code = 0
    try:
      discard callModel(testProfile(server),
        %*[{"role": "user", "content": "hi"}], usage, 0)
    except HttpError as e:
      code = e.code
    except ApiError:
      discard
    joinThread(srv)
    server.socket.close()
    check code == 401
    check epochTime() - t0 < 30.0

# ---------------------------------------------------------------------------
# Anthropic Messages wire (family "claude"): the same recv loop, but the
# SSE stream is Anthropic event-shaped and streamHttp translates it to
# OpenAI chunks on the fly (see anthropic.nim).
# ---------------------------------------------------------------------------

proc makeAnthropicSseToolLoop(): string =
  ## Complete Anthropic stream: a thinking block (text + signature), a
  ## text block, a tool_use block with fragmented argument JSON, then
  ## message_delta/message_stop. Includes the `event:` lines the real
  ## wire sends (streamHttp must skip them).
  result = ""
  for (ev, d) in @[
    ("message_start", """{"type":"message_start","message":{"usage":{"input_tokens":11,"cache_read_input_tokens":4}}}"""),
    ("content_block_start", """{"type":"content_block_start","index":0,"content_block":{"type":"thinking"}}"""),
    ("content_block_delta", """{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan the run"}}"""),
    ("content_block_delta", """{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-stream-1"}}"""),
    ("content_block_stop", """{"type":"content_block_stop","index":0}"""),
    ("content_block_start", """{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"""),
    ("content_block_delta", """{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Listing."}}"""),
    ("content_block_stop", """{"type":"content_block_stop","index":1}"""),
    ("content_block_start", """{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_stream_1","name":"bash"}}"""),
    ("content_block_delta", """{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"command\":"}}"""),
    ("content_block_delta", """{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"echo ANTHROPIC\"}"}}"""),
    ("content_block_stop", """{"type":"content_block_stop","index":2}"""),
    ("message_delta", """{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":8}}"""),
    ("message_stop", """{"type":"message_stop"}""")]:
    result.add("event: " & ev & "\n" & "data: " & d & "\n\n")

proc makeAnthropicSseText(text: string): string =
  result = ""
  let textDelta = $(%*{"type": "content_block_delta", "index": 0,
    "delta": {"type": "text_delta", "text": text}})
  for (ev, d) in @[
    ("message_start", """{"type":"message_start","message":{"usage":{"input_tokens":5}}}"""),
    ("content_block_start", """{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"""),
    ("content_block_delta", textDelta),
    ("content_block_stop", """{"type":"content_block_stop","index":0}"""),
    ("message_delta", """{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":3}}"""),
    ("message_stop", """{"type":"message_stop"}""")]:
    result.add("event: " & ev & "\n" & "data: " & d & "\n\n")

proc anthropicProfile(server: SseServer): Profile =
  Profile(name: "anthropic.claude-sonnet-5", url: server.url,
          key: "sk-ant-key", model: "claude-sonnet-5", family: "claude",
          reasoning: "medium")

proc serveAnthropicCapture(server: SseServer) {.thread.} =
  ## Capture the request headers AND body (an Anthropic /messages
  ## translation), then answer with a plain-text Anthropic stream.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  var contentLength = 0
  while true:
    let line = client.recvLine(timeout = 3000)
    let s = line.strip()
    if s.len == 0: break
    server.capturedHeaders.add s.toLowerAscii()
    if s.toLowerAscii().startsWith("content-length:"):
      contentLength = try: parseInt(s.split(":")[1].strip) except ValueError: 0
  var bodyBuf = ""
  while bodyBuf.len < contentLength:
    let chunk = client.recv(contentLength - bodyBuf.len, timeout = 3000)
    if chunk.len == 0: break
    bodyBuf.add chunk
  server.capturedBody = bodyBuf
  let body = makeAnthropicSseText("ok")
  try:
    client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    client.send(toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n")
    client.send("0\r\n\r\n")
  except CatchableError:
    discard
  client.close()

suite "anthropic messages wire over the real transport":
  test "thinking + text + tool_use stream becomes an OpenAI message":
    let server = newSseServer(makeAnthropicSseToolLoop())
    var srv: Thread[SseServer]
    createThread(srv, serveThread, server)
    var usage = Usage()
    let result = callModel(anthropicProfile(server),
      %*[{"role": "user", "content": "run echo ANTHROPIC"}], usage, 0)
    check result != nil
    check result{"content"}.getStr == "Listing."
    check result{"reasoning_content"}.getStr == "plan the run"
    check result{"reasoning_blocks"}[0]{"thinking"}.getStr == "plan the run"
    check result{"reasoning_blocks"}[0]{"signature"}.getStr == "sig-stream-1"
    check result{"tool_calls"}.len == 1
    check result{"tool_calls"}[0]{"id"}.getStr == "toolu_stream_1"
    check result{"tool_calls"}[0]{"function"}{"name"}.getStr == "bash"
    check result{"tool_calls"}[0]{"function"}{"arguments"}.getStr ==
      "{\"command\":\"echo ANTHROPIC\"}"
    check result{"finish_reason"}.getStr == "tool_calls"
    check usage.promptTokens == 15   # input 11 + cache_read 4
    check usage.completionTokens == 8
    check usage.totalTokens == 23
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()

  test "second request replays thinking block and merged tool_results":
    # First call: a tool-loop stream whose assistant message carries
    # the recorded thinking blocks (asserted above). Second call: feed
    # that message back through callModel and capture the translated
    # /messages body the server receives.
    let server = newSseServer("")
    var srv: Thread[SseServer]
    createThread(srv, serveAnthropicCapture, server)
    var usage = Usage()
    let history = %*[
      {"role": "system", "content": "you are the Claude edition of 3code"},
      {"role": "user", "content": "run echo ANTHROPIC"},
      {"role": "assistant", "content": "Listing.",
       "reasoning_content": "plan the run",
       "reasoning_blocks": [
         {"thinking": "plan the run", "signature": "sig-stream-1"}],
       "tool_calls": [
         {"id": "toolu_stream_1", "type": "function",
          "function": {"name": "bash",
                       "arguments": "{\"command\":\"echo ANTHROPIC\"}"}}]},
      {"role": "tool", "tool_call_id": "toolu_stream_1", "content": "ANTHROPIC"}]
    let result = callModel(anthropicProfile(server), history, usage, 0)
    check result != nil
    check result{"content"}.getStr == "ok"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    # Headers: x-api-key + pinned version, no bearer
    check server.capturedHeaders.anyIt(it == "x-api-key: sk-ant-key")
    check server.capturedHeaders.anyIt(it.startsWith("anthropic-version:"))
    check not server.capturedHeaders.anyIt(it.startsWith("authorization:"))
    check not server.capturedHeaders.anyIt(it.startsWith("anthropic-beta:"))
    # Body: the /messages translation
    let req = parseJson(server.capturedBody)
    check req{"model"}.getStr == "claude-sonnet-5"
    check req{"max_tokens"}.getInt > 0
    check req{"system"}.getStr.len > 0
    check req{"thinking"}{"type"}.getStr == "adaptive"
    check req{"output_config"}{"effort"}.getStr == "medium"
    check "temperature" notin req
    check req{"tools"}[0]{"input_schema"} != nil
    let msgs = req{"messages"}
    check msgs[0]{"role"}.getStr == "user"
    let asst = msgs[1]
    check asst{"role"}.getStr == "assistant"
    check asst{"content"}[0]{"type"}.getStr == "thinking"
    check asst{"content"}[0]{"signature"}.getStr == "sig-stream-1"
    check asst{"content"}[1]{"type"}.getStr == "text"
    check asst{"content"}[2]{"type"}.getStr == "tool_use"
    let tr = msgs[2]
    check tr{"role"}.getStr == "user"
    check tr{"content"}[0]{"type"}.getStr == "tool_result"
    check tr{"content"}[0]{"tool_use_id"}.getStr == "toolu_stream_1"
    check tr{"content"}[0]{"content"}.getStr == "ANTHROPIC"

  test "opus 5.5 sends the thinking-binding beta and drop_block":
    let server = newSseServer("")
    var srv: Thread[SseServer]
    createThread(srv, serveAnthropicCapture, server)
    var usage = Usage()
    let opus = Profile(name: "anthropic.claude-opus-5-5", url: server.url,
                       key: "sk-ant-key", model: "claude-opus-5-5",
                       family: "claude", reasoning: "high")
    let result = callModel(opus,
      %*[{"role": "user", "content": "say ok"}], usage, 0)
    check result != nil
    check result{"content"}.getStr == "ok"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    check server.capturedHeaders.anyIt(
      it == "anthropic-beta: thinking-binding-controls-2026-08-01")
    let req = parseJson(server.capturedBody)
    check req{"thinking"}{"block_binding"}{"prefix_mismatch_behavior"}.getStr ==
      "drop_block"
    check req{"output_config"}{"effort"}.getStr == "high"

proc claudecodeProfile(server: SseServer): Profile =
  Profile(name: "claudecode.claude-sonnet-5", url: server.url,
          key: "claude-oauth-access-token", model: "claude-sonnet-5",
          family: "claude", reasoning: "medium")

proc makeGeminiSse(text: string): string =
  ## One native `streamGenerateContent?alt=sse` event: a text part with a
  ## STOP finishReason and usage. No `[DONE]`; translateEvent synthesizes
  ## it from the finishReason.
  let ev = %*{
    "candidates": [{
      "content": {"parts": [{"text": text}]},
      "finishReason": "STOP"
    }],
    "usageMetadata": {
      "promptTokenCount": 4,
      "candidatesTokenCount": 2,
      "totalTokenCount": 6
    }
  }
  "data: " & $ev & "\n\n"

proc serveGeminiCapture(server: SseServer) {.thread.} =
  ## Capture the request headers AND body, then answer with the server's
  ## configured native Gemini SSE stream.
  var client: Socket
  if not server.acceptWithinDeadline(client): return
  var contentLength = 0
  while true:
    let line = client.recvLine(timeout = 3000)
    let s = line.strip()
    if s.len == 0: break
    server.capturedHeaders.add s.toLowerAscii()
    if s.toLowerAscii().startsWith("content-length:"):
      contentLength = try: parseInt(s.split(":")[1].strip) except ValueError: 0
  var bodyBuf = ""
  while bodyBuf.len < contentLength:
    let chunk = client.recv(contentLength - bodyBuf.len, timeout = 3000)
    if chunk.len == 0: break
    bodyBuf.add chunk
  server.capturedBody = bodyBuf
  let body = server.response
  try:
    client.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" &
      "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
    client.send(toHex(body.len).toLowerAscii() & "\r\n" & body & "\r\n")
    client.send("0\r\n\r\n")
  except CatchableError:
    discard
  client.close()

proc googleProfile(server: SseServer): Profile =
  Profile(name: "google.gemini-4-neon", family: "gemini",
          model: "gemini-4-neon", key: "AIza-test",
          url: "http://127.0.0.1:" & $server.port.uint16 & "/v1beta/openai")

suite "gemini native wire over the real transport":
  test "generateContent stream translates to an OpenAI message":
    let server = newSseServer(makeGeminiSse("hello from neon"))
    var srv: Thread[SseServer]
    createThread(srv, serveGeminiCapture, server)
    closeCachedStreamConn()
    var usage = Usage()
    let result = callModel(googleProfile(server),
      %*[{"role": "user", "content": "hi"}], usage, 0)
    check result != nil
    check result{"content"}.getStr == "hello from neon"
    check result{"finish_reason"}.getStr == "stop"
    check usage.promptTokens == 4
    check usage.completionTokens == 2
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    # The `/openai` suffix selects the compat surface; the native base drops
    # it and the model rides in the URL.
    check server.capturedHeaders[0] ==
      "post /v1beta/models/gemini-4-neon:streamgeneratecontent?alt=sse http/1.1"
    check server.capturedHeaders.anyIt(it == "x-goog-api-key: aiza-test")
    check not server.capturedHeaders.anyIt(it.startsWith("authorization:"))
    # Body: the native request, no Code Assist envelope.
    let req = parseJson(server.capturedBody)
    check not req.hasKey("model")
    check not req.hasKey("request")
    check req{"contents"}[0]{"parts"}[0]{"text"}.getStr == "hi"
    check req{"generationConfig"}{"maxOutputTokens"}.getInt > 0
    check req{"tools"}[0]{"functionDeclarations"}.len > 0

  test "image content arrays become inlineData parts":
    let server = newSseServer(makeGeminiSse("a screenshot"))
    var srv: Thread[SseServer]
    createThread(srv, serveGeminiCapture, server)
    closeCachedStreamConn()
    var usage = Usage()
    let history = %*[
      {"role": "user", "content": [
        {"type": "text", "text": "what is this"},
        {"type": "image_url",
         "image_url": {"url": "data:image/png;base64,AAAA"}}
      ]}
    ]
    let result = callModel(googleProfile(server), history, usage, 0)
    check result != nil
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    let req = parseJson(server.capturedBody)
    let parts = req{"contents"}[0]{"parts"}
    check parts[0]{"text"}.getStr == "what is this"
    check parts[1]{"inlineData"}{"mimeType"}.getStr == "image/png"
    check parts[1]{"inlineData"}{"data"}.getStr == "AAAA"

suite "claudecode (Claude subscription) over the real transport":
  test "bearer + oauth beta header, no x-api-key, Claude Code system first":
    let server = newSseServer("")
    var srv: Thread[SseServer]
    createThread(srv, serveAnthropicCapture, server)
    var usage = Usage()
    let result = callModel(claudecodeProfile(server),
      %*[{"role": "system", "content": "you are the Claude edition of 3code"},
         {"role": "user", "content": "say ok"}], usage, 0)
    check result != nil
    check result{"content"}.getStr == "ok"
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
    check server.capturedHeaders.anyIt(it == "authorization: bearer claude-oauth-access-token")
    check server.capturedHeaders.anyIt(it == "anthropic-beta: oauth-2025-04-20")
    check server.capturedHeaders.anyIt(it.startsWith("anthropic-version:"))
    check not server.capturedHeaders.anyIt(it.startsWith("x-api-key:"))
    let req = parseJson(server.capturedBody)
    check req{"system"}[0]{"text"}.getStr ==
      "You are Claude Code, Anthropic's official CLI for Claude."
    check req{"system"}[1]{"text"}.getStr == "you are the Claude edition of 3code"
    check req{"thinking"}{"type"}.getStr == "adaptive"

suite "streaming SSE muse tool continuation":
  test "fragmented Muse tool call completes and the follow-up echoes its id":
    # The Chat Completions tool loop a Muse pair has to survive: a
    # fragmented function call, then a second request that replays the
    # assistant tool_calls and pairs the tool result by id. Asserted on
    # the bytes on the wire, not on the model's prose.
    let callId = "chatcmpl-tool-muse-1"
    let server = newSseServer(makeSseMuseToolCall("cat marker.txt", callId))
    server.secondResponse = makeSseCompleteContent("MUSE-MARKER-7F3A", "muse-2")
    var srv: Thread[SseServer]
    createThread(srv, serveRetrySecondResponse, server)
    var usage = Usage()
    let p = museProfile(server)
    let first = callModel(p,
      %*[{"role": "user", "content": "read marker.txt and quote it"}],
      usage, 0)
    check first != nil
    check first{"tool_calls"}.len == 1
    check first{"tool_calls"}[0]{"id"}.getStr == callId
    check first{"tool_calls"}[0]{"function"}{"name"}.getStr == "bash"
    check first{"tool_calls"}[0]{"function"}{"arguments"}.getStr ==
      "{\"command\":\"cat marker.txt\"}"

    closeCachedStreamConn()
    let second = callModel(p, %*[
      {"role": "user", "content": "read marker.txt and quote it"},
      first,
      {"role": "tool", "tool_call_id": callId, "content": "MUSE-MARKER-7F3A"}],
      usage, 0)
    check second != nil
    check second{"content"}.getStr == "MUSE-MARKER-7F3A"
    check server.bodies.len == 2
    let followup = parseJson(server.bodies[1])
    check followup{"messages"}[1]{"tool_calls"}[0]{"id"}.getStr == callId
    check followup{"messages"}[2]{"role"}.getStr == "tool"
    check followup{"messages"}[2]{"tool_call_id"}.getStr == callId
    check followup{"messages"}[2]{"content"}.getStr == "MUSE-MARKER-7F3A"
    # The curated row's wire shape: top-level effort, the turn's
    # max_tokens, and no temperature (the API default applies).
    check followup{"reasoning_effort"}.getStr == "high"
    check followup{"max_tokens"}.getInt == 65536
    check "temperature" notin followup
    check followup{"model"}.getStr == "muse-spark-1.3"
    server.done.store(true, moRelease)
    joinThread(srv)
    server.socket.close()
    closeCachedStreamConn()
