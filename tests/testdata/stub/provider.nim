## Test-only stub provider, conditionally included into `api.nim` when built
## with `-d:providerStub`. This module is pulled in with Nim's `include`
## directive, so it shares `api.nim`'s scope: the private `hook*` stream
## callbacks, the retry-level state, `ApiError`, `isInterrupted`, and the
## other helpers are all visible here without being exported.

var
  stubResponseIdx = 0
  stubMaxTokensOverride* = 0  # last override passed to callModelStub; a
                              # turns-level test asserts this to confirm
                              # the empty-content escalation bumped the budget
  stubReasoningEffort* = ""    # last p.reasoning seen by callModelStub; a
                              # turns-level test asserts the length-retry
                              # demote path lowered it

proc resetStubResponses*() =
  ## Test hook: restart the process-global response index at 0. Used when
  ## one test process runs several independent scenarios, so each fixture's
  ## `stub_responses.json` can be written from index 0 instead of padding
  ## with dummy entries to catch up to the global counter.
  stubResponseIdx = 0

proc lastStubMaxTokensOverride*(): int = stubMaxTokensOverride

proc lastStubReasoningEffort*(): string = stubReasoningEffort

proc emitTestFrameEvent() =
  when defined(posix):
    let fdText = runtime.get("frame_fd")
    if fdText.len > 0:
      try:
        let fd = cint(parseInt(fdText))
        var ch = 'f'
        discard posix.write(fd, addr ch, 1)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackFd = cint(parseInt(ackText))
          var ack: array[1, char]
          discard posix.read(ackFd, addr ack[0], 1)
      except CatchableError:
        discard
  elif defined(windows):
    # Same handshake on named pipes; see turns.nim's twin.
    let hText = runtime.get("frame_fd")
    if hText.len > 0:
      try:
        let h = openTestPipe(hText, childWrites = true)
        var ch = 'f'
        var written: int32 = 0
        discard writeFile(h, addr ch, 1, addr written, nil)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackH = openTestPipe(ackText, childWrites = false)
          var ack: array[1, char]
          var got: int32 = 0
          discard readFile(ackH, addr ack[0], 1, addr got, nil)
      except CatchableError:
        discard

proc testFrameMode(): bool =
  runtime.get("frame_fd").len > 0

proc waitForTestContinue() =
  when defined(posix):
    let fdText = runtime.get("api_continue_fd")
    if fdText.len == 0:
      return
    let fd = try: cint(parseInt(fdText)) except CatchableError: return
    var pfd: TPollfd
    pfd.fd = fd
    pfd.events = POLLIN
    while true:
      if isInterrupted():
        raise newException(ApiError, "interrupted by user")
      let r = poll(addr pfd, 1.Tnfds, 100.cint)
      if r > 0 and (pfd.revents and POLLIN) != 0:
        var ch: array[1, char]
        if posix.read(fd, addr ch[0], 1) > 0:
          break
      # The stub's streaming wait stands in for the real one, so it
      # carries the same in-turn beat (a `:btw` typed mid-turn).
      hookNetPollTick()
  elif defined(windows):
    # Same bounded wait on a named pipe: PeekNamedPipe in a 100ms poll
    # loop, mirroring the POSIX poll cadence so interrupt checks stay
    # responsive; the harness's continueStubApi writes 'c'.
    let hText = runtime.get("api_continue_fd")
    if hText.len == 0:
      return
    let h = openTestPipe(hText, childWrites = false)
    while true:
      if isInterrupted():
        raise newException(ApiError, "interrupted by user")
      var avail: int32 = 0
      if peekNamedPipe(h, nil, 0, nil, nil, addr avail) and avail > 0:
        var ch: array[1, char]
        var got: int32 = 0
        if readFile(h, addr ch[0], 1, addr got, nil) != 0 and got > 0:
          break
      hookNetPollTick()
      sleep(100)

type StubFailure* = enum
  sfNone, sfDns, sfNetworkUnreachable, sfConnectionRefused,
  sfConnectTimeout, sfTls, sfCertificate, sfBrokenPipe,
  sfConnectionReset, sfEof, sfReadTimeout, sfSilentThenOk,
  sfMalformedSse, sfInvalidJson, sfHttp400, sfHttp401, sfHttp403,
  sfHttp408, sfHttp409, sfHttp425, sfHttp429, sfHttp500, sfHttp502,
  sfHttp503, sfHttp504

proc parseStubFailure*(s: string): StubFailure =
  case s.strip.toLowerAscii.replace("_", "-")
  of "", "none": sfNone
  of "dns", "name-resolution", "resolve": sfDns
  of "network-unreachable", "net-unreachable", "unreachable", "enetunreach":
    sfNetworkUnreachable
  of "connection-refused", "refused", "econnrefused": sfConnectionRefused
  of "connect-timeout", "timeout-connect", "etimedout": sfConnectTimeout
  of "tls", "ssl": sfTls
  of "certificate", "cert", "cert-expired", "cert-verify": sfCertificate
  of "broken-pipe", "epipe": sfBrokenPipe
  of "connection-reset", "reset", "econnreset": sfConnectionReset
  of "eof", "closed": sfEof
  of "read-timeout", "timeout-read", "stall": sfReadTimeout
  of "silent-then-ok", "flaky-silent": sfSilentThenOk
  of "malformed-sse", "bad-sse": sfMalformedSse
  of "invalid-json", "bad-json": sfInvalidJson
  of "400", "http-400", "bad-request": sfHttp400
  of "401", "http-401", "unauthorized", "auth": sfHttp401
  of "403", "http-403", "forbidden": sfHttp403
  of "408", "http-408", "request-timeout": sfHttp408
  of "409", "http-409", "conflict": sfHttp409
  of "425", "http-425", "too-early": sfHttp425
  of "429", "http-429", "rate": sfHttp429
  of "500", "http-500": sfHttp500
  of "502", "http-502": sfHttp502
  of "503", "http-503": sfHttp503
  of "504", "http-504": sfHttp504
  else: sfNone

proc stubFailureName*(f: StubFailure): string =
  case f
  of sfNone: "none"
  of sfConnectTimeout: "connect timeout"
  of sfDns: "dns failure"
  of sfNetworkUnreachable: "network unreachable"
  of sfConnectionRefused: "connection refused"
  of sfTls: "tls failure"
  of sfCertificate: "certificate failure"
  of sfBrokenPipe: "broken pipe"
  of sfConnectionReset: "connection reset"
  of sfEof: "unexpected eof"
  of sfReadTimeout: "read timeout"
  of sfSilentThenOk: "silent connection"
  of sfMalformedSse: "malformed sse"
  of sfInvalidJson: "invalid json"
  of sfHttp400: "api 400"
  of sfHttp401: "api 401"
  of sfHttp403: "api 403"
  of sfHttp408: "api 408"
  of sfHttp409: "api 409"
  of sfHttp425: "api 425"
  of sfHttp429: "api 429"
  of sfHttp500: "api 500"
  of sfHttp502: "api 502"
  of sfHttp503: "api 503"
  of sfHttp504: "api 504"

proc stubHttpStatus*(f: StubFailure): int =
  case f
  of sfHttp400: 400
  of sfHttp401: 401
  of sfHttp403: 403
  of sfHttp408: 408
  of sfHttp409: 409
  of sfHttp425: 425
  of sfHttp429: 429
  of sfHttp500: 500
  of sfHttp502: 502
  of sfHttp503: 503
  of sfHttp504: 504
  else: 0

proc stubTransportError*(f: StubFailure; p: Profile): string =
  ## Mirrors the real transport's connect-failure wording (util.connectFailMsg)
  ## so retry-path tests exercise the strings users actually see: connect-phase
  ## failures name the endpoint, only genuine TLS failures mention TLS.
  let u = parseUri(p.url)
  let endpoint = endpointLabel(
    if u.hostname.len > 0: u.hostname else: p.url,
    if u.port.len > 0: Port(parseInt(u.port)) else: Port(443),
    u.scheme == "http")
  case f
  of sfDns: endpoint & " is not responding (name or service not known)"
  of sfNetworkUnreachable: endpoint & " is not responding (network is unreachable)"
  of sfConnectionRefused: endpoint & " is not responding (connection refused)"
  of sfConnectTimeout: endpoint & " is not responding (operation timed out)"
  of sfTls: "TLS handshake failed: handshake failed"
  of sfCertificate: "TLS handshake failed: certificate verify failed"
  of sfBrokenPipe: "request failed: broken pipe"
  of sfConnectionReset: "stream read: connection reset by peer"
  of sfEof: "stream read: EOF before end of response"
  of sfReadTimeout: "stream read: operation timed out"
  of sfMalformedSse: "stream read: malformed chunked transfer encoding"
  of sfInvalidJson: "stream read: invalid JSON in SSE data"
  else: ""

proc stubDelayMs(j: JsonNode, key: string, fallback = 0): int =
  if j != nil and j.kind == JObject:
    result = j{key}.getInt(fallback)
  else:
    result = fallback

proc stubRetryAfter(j: JsonNode): string =
  if j != nil and j.kind == JObject:
    result = j{"retryAfter"}.getStr("")

proc stubErrBody(f: StubFailure, j: JsonNode): string =
  if j != nil and j.kind == JObject and "body" in j:
    return j{"body"}.getStr
  case f
  of sfHttp400: """{"error":"bad request"}"""
  of sfHttp401: """{"error":"unauthorized"}"""
  of sfHttp403: """{"error":"forbidden"}"""
  of sfHttp408: """{"error":"request timeout"}"""
  of sfHttp409: """{"error":"conflict"}"""
  of sfHttp425: """{"error":"too early"}"""
  of sfHttp429: """{"error":"rate limit"}"""
  of sfHttp500: """{"error":"server error"}"""
  of sfHttp502: """{"error":"bad gateway"}"""
  of sfHttp503: """{"error":"service unavailable"}"""
  of sfHttp504: """{"error":"gateway timeout"}"""
  else: ""

proc loadStubResponses(): seq[JsonNode] =
  ## Read stub_responses.json: a JSON array of assistant-message objects.
  ## Each element is an OpenAI-shape assistant message (role, content,
  ## tool_calls), or `{failure: "...", delayMs: N}` to exercise retry /
  ## flaky-network paths. Re-read on every call so edits take effect
  ## mid-session.
  ##
  ## Resolution: an absolute path in the ``[test] stub_responses`` config
  ## key wins, otherwise the cwd-relative ``stub_responses.json``. The
  ## override lets a test delete the process cwd (to reproduce a
  ## deleted-cwd crash) and still serve responses from a stable path.
  let path = block:
    let override = runtime.get("stub_responses")
    if override.len > 0: override else: "stub_responses.json"
  if not fileExists(path):
    stderr.writeLine "3code: stub: " & path & " not found"
    quit 1
  let raw = readFile(path)
  try: parseJson(raw).getElems
  except CatchableError:
    stderr.writeLine "3code: stub: malformed JSON in " & path
    quit 1

proc stubCallModel(messages: JsonNode): JsonNode =
  let responses = loadStubResponses()
  if stubResponseIdx >= responses.len:
    stderr.writeLine "3code: stub: response index " & $stubResponseIdx &
      " out of range (" & $responses.len & " responses)"
    quit 1
  result = responses[stubResponseIdx]
  inc stubResponseIdx
  # {"crash": "..."}: raise a plain ValueError out of the transport, the
  # shape of an unexpected internal failure that is neither an ApiError
  # (retry/steer paths) nor an interrupt. Exercises the last-resort net's
  # survival behavior (turn failed, program stays up).
  let crash = result{"crash"}.getStr
  if crash.len > 0:
    raise newException(ValueError, crash)

proc stubUsage(node: JsonNode, content: string): Usage =
  # `"noUsage": true` on a response emulates a provider whose stream ends
  # without a usage object (the hookNoUsage turn-end path): all counters
  # stay zero so callModelStub fires hookNoUsage instead of hookFinalUsage.
  if node != nil and node.kind == JObject and
      node{"noUsage"}.getBool(false):
    return Usage()
  let u = if node != nil and node.kind == JObject: node{"usage"} else: nil
  if u != nil and u.kind == JObject:
    result.promptTokens =
      u{"promptTokens"}.getInt(u{"prompt_tokens"}.getInt(0))
    result.completionTokens =
      u{"completionTokens"}.getInt(u{"completion_tokens"}.getInt(0))
    result.totalTokens =
      u{"totalTokens"}.getInt(u{"total_tokens"}.getInt(0))
    result.cachedTokens =
      u{"cachedTokens"}.getInt(
        u{"cached_tokens"}.getInt(
          u{"prompt_cache_hit_tokens"}.getInt(0)))
    result.reasoningTokens =
      u{"reasoningTokens"}.getInt(u{"reasoning_tokens"}.getInt(0))
    if result.totalTokens == 0:
      result.totalTokens = result.promptTokens + result.completionTokens
    return
  result.promptTokens = 100
  result.completionTokens = max(1, content.len div 4)
  result.totalTokens = result.promptTokens + result.completionTokens

proc stubNextSummarizerReply*(payload: JsonNode; usage: var Usage): string =
  ## The summarizer meta-call under the stub (test-only): the recap is
  ## served from the same canned-response queue, so the whole collapse
  ## path - summary, receipt, a mode's rollover handoff - is drivable
  ## end to end. No stream hooks: the real summarizer call is a plain
  ## HTTP request, invisible to the live chrome. A failure entry or
  ## empty content means the summary failed, like a failed meta-call.
  ## `usage` gets the entry's usage object (zeroed with the failure
  ## shapes) so a `:btw` aside's burned tokens can be accounted like the
  ## real wire reply's. `preStreamDelayMs` sleeps the serving thread —
  ## the async `:btw` tests use it to hold the reply and prove the
  ## command returned before the answer landed.
  let node = stubCallModel(payload)
  if node.kind != JObject: return ""
  if node{"failure"}.getStr("").len > 0: return ""
  let delay = node{"preStreamDelayMs"}.getInt(0)
  if delay > 0: sleep(delay)
  usage = stubUsage(node, node{"content"}.getStr(""))
  node{"content"}.getStr("")

proc stubStringChunks(node: JsonNode; key, fallback: string): seq[string] =
  let chunks = node{key}
  if chunks != nil and chunks.kind == JArray:
    for chunk in chunks:
      result.add chunk.getStr("")
  if result.len == 0:
    for ch in fallback:
      result.add $ch

proc callModelStub(p: Profile, messages: JsonNode, usage: var Usage,
                   lastPromptTokens: int, maxTokensOverride = 0): JsonNode =
  let stubT0 = epochTime()
  # Same window policy as callModel: known-good table, then a small
  # inline heuristic (api no longer imports compact).
  let stubWindow =
    block:
      let kg = knownGoodContextWindow(p)
      if kg > 0: kg
      else:
        let m = p.model.toLowerAscii
        if m == "stub-model": 12_000
        elif "gpt-5" in m: 400_000
        elif "gpt-4" in m: 128_000
        elif "o1" in m or "o3" in m or "o4" in m: 200_000
        else: 128_000
  let stubBaseLabel = hookBeforeCall(lastPromptTokens, stubWindow)
  stubMaxTokensOverride = maxTokensOverride
  stubReasoningEffort = p.reasoning
  defer:
    hookAfterCall()
  const StubMaxAttempts =
    when defined(fastStubRetries): 2
    else: 12
  var attempt = 0
  var lastFailure = sfNone
  while true:
    inc attempt
    let node = stubCallModel(messages)
    if node.kind == JObject and node{"failure"}.getStr("").len > 0:
      lastFailure = parseStubFailure(node{"failure"}.getStr)
      let delayMs = stubDelayMs(node, "delayMs", 300)
      var remaining = delayMs
      while remaining > 0:
        if isInterrupted():
          hookStopSpinner()
          raise newException(ApiError, "interrupted by user")
        let step = min(100, remaining)
        sleep(step)
        remaining -= step
      let code = stubHttpStatus(lastFailure)
      var errMsg = stubTransportError(lastFailure, p)
      if errMsg.len == 0:
        errMsg = stubFailureName(lastFailure)
      let category = retryCategory(errMsg, nil, code)
      if category.len == 0 or attempt >= StubMaxAttempts:
        hookStopSpinner()
        # Mirror the real transport's raises: an HTTP-status failure is an
        # HttpError carrying the code and the provider attribution, and a
        # transport failure surfaces as a 3code-side report, exactly like
        # the live callModel paths.
        if code > 0:
          raise newProviderHttpError(p, code, errMsg,
            stubErrBody(lastFailure, node))
        raise newException(ApiError, "3code: " &
          formatApiDetail(errMsg, stubErrBody(lastFailure, node), code))
      let retryAfter = try: parseInt(stubRetryAfter(node)) except CatchableError: 0
      let backoff =
        if retryAfter > 0: retryAfter
        elif category == "rate": min(1 shl rateRetryLevel, 90)
        else: min(1 shl serverRetryLevel, 16)
      let detail = formatApiDetail(errMsg, stubErrBody(lastFailure, node), code,
        providerOf(p))
      let retryLabel = detail & ", retry " & $(attempt + 1) &
        "/" & $StubMaxAttempts & " in"
      hookRetryNotice retryLabel & " " & humanDuration(backoff)
      hookStartSpinner("")
      # Same edges as the real transport (api.nim): a retry-now press that
      # landed while no countdown was on screen is dropped before this one
      # shows, and one that lands after it leaves is dropped before the
      # next wait - so a stale press can never cut a later backoff short.
      discard takeRetryNow()
      hookRetryWait(retryLabel, backoff)
      var waitMs = backoff * 1000
      var lastShown = backoff
      while waitMs > 0:
        if isInterrupted():
          hookRetryWaitClear()
          raise newException(ApiError, "interrupted by user during retry backoff")
        if takeRetryNow():
          # Someone watching pressed the retry key: restart the curve from
          # its floor and fire the next attempt now.
          rateRetryLevel = 0
          serverRetryLevel = 0
          break
        let step = min(100, waitMs)
        sleep(step)
        waitMs -= step
        let shown = (waitMs + 999) div 1000
        if shown != lastShown:
          lastShown = shown
          hookRetryWaitTick(shown)
      hookRetryWaitClear()
      discard takeRetryNow()
      if category == "rate":
        inc rateRetryLevel
        rateLastTs = epochTime()
      else:
        inc serverRetryLevel
        serverLastTs = epochTime()
    else:
      result = node
      break
  if result.kind == JObject and "role" notin result:
    result["role"] = %"assistant"
  let lastContent = messages[^1]{"content"}.getStr
  let head = if lastContent.len > 30: lastContent[0 ..< 30] else: lastContent
  debugOut &"callModel stub idx={stubResponseIdx-1} failure={stubFailureName(lastFailure)} " &
    &"hold={stubDelayMs(result, \"preStreamDelayMs\", 0)} " &
    &"turnCall=" & $(messages[^1]{"role"}.getStr) & "/" & head
  # Test-only fault injection: arm the process-global interrupt flag as if a
  # watcher had fired mid-turn with no user key, so tests can lock out the
  # "interrupted by user printed on a normal turn return" bug.
  if result{"spuriousInterrupt"}.getBool(false):
    requestTurnInterrupt("stub-spurious-injection")
  # Optional call-start marker for tests that must synchronize another
  # thread onto "the stub is inside this response" without a wall-clock
  # sleep: the file appears the moment the response is selected, before
  # preStreamDelayMs / streaming begin.
  let markerPath = result{"markerPath"}.getStr("")
  if markerPath.len > 0:
    writeFile(markerPath, "")
  var slurped = 0
  let preStreamDelay = stubDelayMs(result, "preStreamDelayMs", 0)
  if preStreamDelay > 0:
    var remaining = preStreamDelay
    while remaining > 0:
      if isInterrupted():
        hookStopSpinner()
        raise newException(ApiError, "interrupted by user")
      let step = min(100, remaining)
      sleep(step)
      remaining -= step
      hookNetPollTick()
  if testFrameMode() and result{"waitForTestContinue"}.getBool(false):
    waitForTestContinue()
  let stubContent = result{"content"}.getStr("")
  var stubStreamedLive = false
  if result{"stream"}.getBool(true):
    var stubReasoning = result{"reasoning_content"}.getStr("")
    if stubReasoning.len == 0:
      stubReasoning = result{"reasoning"}.getStr("")
    var accReasoning = ""
    var contentStarted = false
    for chunk in stubStringChunks(result, "reasoningChunks", stubReasoning):
      accReasoning.add chunk
      slurped += chunk.len
      hookProgress(stubBaseLabel, slurped)
      if not contentStarted:
        hookReasoningDelta(accReasoning, stubBaseLabel, slurped,
                           contentStarted)
      emitTestFrameEvent()
    let contentChunkDelay = stubDelayMs(result, "contentChunkDelayMs", 0)
    for chunk in stubStringChunks(result, "contentChunks", stubContent):
      if contentChunkDelay > 0:
        var remaining = contentChunkDelay
        while remaining > 0:
          if isInterrupted():
            hookStopSpinner()
            raise newException(ApiError, "interrupted by user")
          let step = min(50, remaining)
          sleep(step)
          remaining -= step
          hookNetPollTick()
      slurped += chunk.len
      hookProgress(stubBaseLabel, slurped)
      contentStarted = hookContentDelta(chunk, stubBaseLabel, slurped)
      emitTestFrameEvent()
    if contentStarted:
      stubStreamedLive = hookContentFinished(stubContent, stubBaseLabel,
                                             slurped)
      hookTrimTrailingContent(stubContent, stubBaseLabel, slurped)
      if stubStreamedLive:
        hookAfterLiveContent(stubBaseLabel, slurped)
      emitTestFrameEvent()
  hookStopSpinner()
  usage = stubUsage(result, stubContent)
  let stubElapsed =
    if testFrameMode(): 0
    else: (epochTime() - stubT0).int
  if usage.totalTokens > 0:
    hookFinalUsage(usage, stubWindow, stubElapsed, stubContent,
                   stubStreamedLive)
  else:
    hookNoUsage(stubElapsed)
  emitTestFrameEvent()
  if result.kind == JObject and usage.totalTokens > 0:
    result["usage"] = %*{
      "promptTokens": usage.promptTokens,
      "completionTokens": usage.completionTokens,
      "totalTokens": usage.totalTokens,
      "cachedTokens": usage.cachedTokens,
      "elapsed": stubElapsed,
      "ts": now().format("yyyy-MM-dd'T'HH:mm:sszzz"),
    }

proc isStubUrl*(url: string): bool =
  url.startsWith("stub://")

proc stubModels*: seq[string] =
  @["stub-model"]
