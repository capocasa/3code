## HTTP client and SSE parsing.
##
## `callModel` is the single outbound call: it sends the messages array as an
## OpenAI-compatible chat completions request, reads the Server-Sent Events
## stream chunk by chunk, and returns a completed assistant `JsonNode` plus
## a `Usage` record.
##
## XML tool call recovery handles a gpt-oss quirk: some nvidia-hosted variants
## leak the model's native `<tool_call>` chat template into `delta.content`
## instead of the OpenAI `tool_calls` field. When `xmlToolCalls` is set for a
## combo, `callModel` promotes those tags to synthetic tool_calls so the rest
## of the pipeline sees a uniform shape.

import std/[algorithm, atomics, hashes, httpclient, json, locks, monotimes, nativesockets, net, options, os, sequtils, strformat, strutils, tables, times, uri]
when defined(posix):
  import std/posix except SocketHandle
when defined(windows):
  import std/winlean
import streamhttp
import runtime
import types, util, instance, prompts, plugins, streamexec, netthread, auth_openai,
       codeassist, anthropic, auth_anthropic, oauth

type
  VerifyProfileHook* = proc(p: Profile): (bool, string) {.closure.}
  FetchModelsHook* = proc(url, key: string): (seq[string], string) {.closure.}
  LocalContextWindowHook* = proc(url, key, model: string): int {.closure.}
    ## Test seam for best-effort local context-window detection. Nil uses
    ## the real metadata probes; a set hook (including one returning 0)
    ## owns the answer and performs no network calls.
  CodexModelsHook* = proc(url: string): seq[string] {.closure.}
    ## Model slugs from the ChatGPT Codex backend. The subscription OAuth
    ## token is not valid against api.openai.com/v1/models (403,
    ## api.model.read), so chatgpt wizards list via the auth_openai
    ## implementation installed as this hook instead.
  BearerHook* = proc(p: Profile): string {.closure.}
  ExtraHeadersHook* = proc(p: Profile): seq[(string, string)] {.closure.}
    ## Extra request headers for a profile (ChatGPT Codex backend needs
    ## `chatgpt-account-id` and friends). Nil-safe; called on the
    ## streaming worker thread, so implementations must be gcsafe.
    ## Resolves the Authorization bearer for a request. Default nil means
    ## "use p.key as-is". OAuth-backed providers install a hook that
    ## refreshes and returns a subscription token (see auth_xai).

var
  verifyProfileHook*: VerifyProfileHook
  fetchModelsHook*: FetchModelsHook
  localContextWindowHook*: LocalContextWindowHook
  codexModelsHook*: CodexModelsHook
  bearerHook*: BearerHook
  extraHeadersHook*: ExtraHeadersHook
  extraHeadersProfile*: Profile
    ## Set by `callModel` before dispatching the transport so
    ## `requestHeaders` can resolve per-profile headers on the worker
    ## thread, which receives no Profile. Written and read under the
    ## `callModel` entry contract (one active turn at a time).

proc providerLabel*(p: Profile): string =
  ## The profile's provider prefix verbatim ("OpenCode.flash" ->
  ## "OpenCode"): the exact `[provider]` section name the user typed, so
  ## user-facing fix hints (`:provider edit <name>`) round-trip.
  ## `providerOf` is the lower-cased dispatch key; this is the display
  ## form. A dot-less name falls back to itself.
  let dot = p.name.find('.')
  if dot > 0: p.name[0 ..< dot] else: p.name

proc bearerFor*(p: Profile): string =
  if bearerHook != nil:
    let t =
      try:
        bearerHook(p)
      except OAuthError as e:
        # A dead stored grant (refresh token expired/revoked/rotated out)
        # raises OAuthError from deep inside the hook. Nothing between here
        # and the REPL loop would catch it, so it used to kill the whole
        # process mid-turn. ApiError is the turn-error channel: the turn
        # loop renders it and the prompt survives.
        let provider = providerLabel(p)
        raise newException(ApiError, provider & " login expired (" &
          e.msg & "). re-login: :provider edit " & provider)
    if t != "": return t
  p.key

const providerStub {.booldefine.} = false
const httpStub {.booldefine.} = false
  ## Test-only define. When true, `tests/testdata/stub/http.nim` is included and
  ## `callHttp` is replaced by `callHttpStub` so the non-streaming path's
  ## body→assistantMsg reconstruction, usage parsing, retry categorization,
  ## and xml-tool-call promotion can be unit-tested without a network.
  ## Pair with `providerStub=false`: the http stub tests the network layer
  ## (non-streaming), the provider stub tests everything else. Sum = full
  ## coverage.
const ConnectTimeoutMs = 30_000
const QuietRecvWakeMs* {.intdefine.} = 500
  ## How long each blocking `recv` may stall before waking. With
  ## streamhttp's `readTimeoutMs` set to this, `readLine` raises
  ## `StreamTimeoutError` periodically so the stream loop can re-check
  ## the quiet/interrupt flags. Must be well under `QuietTooLongMs`.
  ## Kept at 1s so user interrupts (Ctrl-C) are honored within ~1s;
  ## the extra poll overhead is negligible for trickle-rate streams.
const VerifyTimeoutMs* {.intdefine.} = 30_000
  ## Hard budget for a provider-verification ping (`verifyProfile`). Every
  ## recv is bounded by `QuietRecvWakeMs` via `SO_RCVTIMEO`, so a stall
  ## surfaces as a `StreamTimeoutError` each window; we retry until this
  ## deadline then fail cleanly instead of blocking forever. 30s is
  ## generous for a `max_tokens=1` ping that should answer in well under a
  ## second. An `intdefine` so tests can shrink it.
const NonStreamTooLongMs* {.intdefine.} = 1_800_000
  ## Unset ceiling for ONE non-streaming wait (30min). With `:streaming
  ## off` the provider is silent by design until the whole completion is
  ## ready, so the streaming quiet watchdog cannot tell "generating" from
  ## "black-holed peer" — the wait loops feed the watchdog clock per tick
  ## and enforce `effectiveNonStreamQuietMs` themselves. Unset, that is
  ## this const (a test define still shrinks it). A positive
  ## `network-quiet-timeout` replaces it, including past 30 min; 0
  ## disables the cap. Past the allowance the link is presumed dead and
  ## the error rides the same NetworkHealthError retry path as a quiet
  ## stream.
const QuietTooLongMs* {.intdefine.} = 45_000
  ## Historical streaming-silence const (45s). Still the compile-time
  ## input to `NetJoinBudgetMs`. Generation-silence checks read
  ## `effectiveStreamQuietMs` instead: redefining this const to 300s
  ## would inflate the join budget. A `-d:QuietTooLongMs` below 45s
  ## still shrinks the unset streaming default so existing test binaries
  ## keep their deadline. `posix.shutdown(fd)` from another thread does
  ## not reliably wake a blocked TLS `recv`, so the stream loop relies
  ## on `QuietRecvWakeMs`-bounded reads to wake up and observe the
  ## effective allowance. That bound is enforced twice: `poll()` bounds
  ## the wait-for-readable step, and `SO_RCVTIMEO` (set by
  ## `setReadTimeoutMs`) hard-bounds the blocking `SSL_read`/`recv` that
  ## follows.
const DefaultStreamQuietMs* {.intdefine.} = 300_000
  ## Unset streaming generation-silence allowance (5 minutes). Tests
  ## shrink it with `-d:DefaultStreamQuietMs=3000`. Not a redefinition
  ## of `QuietTooLongMs`.

proc effectiveStreamQuietMs*(): int {.gcsafe.} =
  ## Milliseconds of streaming silence before expiry. 0 means unlimited
  ## (no generation-silence expiry). A configured
  ## `network-quiet-timeout` always wins over every compile-time define.
  if networkQuietTimeoutSetting > 0:
    return networkQuietTimeoutSetting * 1000
  if networkQuietTimeoutSetting == 0:
    return 0
  when QuietTooLongMs < 45_000:
    result = QuietTooLongMs
  else:
    result = DefaultStreamQuietMs

proc effectiveNonStreamQuietMs*(): int {.gcsafe.} =
  ## Milliseconds of non-streaming silence before expiry. Unset keeps
  ## `NonStreamTooLongMs` (a test define still shrinks it). A positive
  ## setting is that many seconds and is not capped at 30 min. 0 means
  ## unlimited.
  if networkQuietTimeoutSetting > 0:
    return networkQuietTimeoutSetting * 1000
  if networkQuietTimeoutSetting == 0:
    return 0
  NonStreamTooLongMs

proc streamSilenceExpired*(idleMs: int): bool {.gcsafe.} =
  ## What `StallClock.quietTooLong` and `quietWatchLoop` read. Unlimited
  ## (allowance 0) never expires on silence.
  let allowance = effectiveStreamQuietMs()
  if allowance <= 0: return false
  idleMs >= allowance

proc nonStreamSilenceExpired*(elapsedMs: int): bool {.gcsafe.} =
  ## What the non-streaming wait caps read. Unlimited (allowance 0) never
  ## expires. Unset allowance is `NonStreamTooLongMs`. A positive setting
  ## is not capped at 30 min.
  let allowance = effectiveNonStreamQuietMs()
  if allowance <= 0: return false
  elapsedMs >= allowance

proc nonStreamWaitExpired(start: MonoTime): bool {.gcsafe.} =
  nonStreamSilenceExpired(int((getMonoTime() - start).inMilliseconds))

proc isInterrupted*(): bool {.gcsafe.}
# ---------- Cancellation and stream hooks ----------

var interruptedFlag: Atomic[bool]
  ## Set by the SIGINT hook and buffered prompt key path. Checked between
  ## model/tool steps and during HTTP polling / retry backoff so ctrl-c drops
  ## back to the prompt without killing the process.

var sigintIdleExitFlag: Atomic[bool]
  ## A real SIGINT (kill -INT from a supervisor like mpx, or a wrapping
  ## script) replaces Nim's default die-on-SIGINT handler with
  ## installInterruptHook. While a turn runs that means "cancel the turn";
  ## while idle it used to mean nothing at all -- the signal was swallowed
  ## and the process lived on, forcing the supervisor to escalate to
  ## SIGKILL, which skips every restore path. The controller's prompt read
  ## consumes this flag to exit through the normal quit path instead:
  ## terminal restored by the exit procs, draft flushed, locks released.

var interruptCount: Atomic[int32]
  ## How many interrupts the process has seen. The flag is cleared when
  ## the next turn starts, so a worker that outlives the interrupt (the
  ## `:btw` side call) must compare counts, not read the flag: a stale
  ## flag would cancel an aside asked after the interrupt, and a cleared
  ## one would hide an interrupt that landed mid-call.

var netWorkerInterruptedPtr {.threadvar.}: ptr Atomic[bool]
  ## Bound inside `networkWorker` when spawned by a worker instance thread so
  ## stream transports observe THAT worker's interrupt flag instead of main's.

proc isInterrupted*(): bool {.gcsafe.} =
  if netWorkerInterruptedPtr != nil:
    return netWorkerInterruptedPtr[].load(moAcquire)
  if inWorkerThread():
    return isCurrentInstanceInterrupted()
  interruptedFlag.load(moAcquire)

proc interruptsSeen*(): int32 {.gcsafe.} =
  if inWorkerThread():
    return currentInstanceInterruptsSeen()
  interruptCount.load(moAcquire)

var retryNowFlag: Atomic[bool]
  ## The retry key (Ctrl-G) pressed while a backoff counts down: the wait
  ## cuts short and the retry curve restarts from zero - someone is
  ## waiting now. The flag is cleared at both edges of every backoff
  ## wait, so a press that landed after a countdown left can never cut a
  ## later one. The key handler acts only while the countdown shows.

proc requestRetryNow*() {.gcsafe.} =
  if inWorkerThread():
    requestCurrentInstanceRetryNow()
  else:
    retryNowFlag.store(true, moRelease)

proc takeRetryNow*(): bool {.gcsafe.} =
  if inWorkerThread():
    return takeCurrentInstanceRetryNow()
  retryNowFlag.exchange(false, moAcquire)

proc setInterrupted*(value: bool) {.gcsafe.} =
  if inWorkerThread():
    setCurrentInstanceInterrupted(value)
    return
  interruptedFlag.store(value, moRelease)
  if value:
    discard interruptCount.fetchAdd(1, moAcquire)

plugins.pluginInterruptedProbe = proc (): bool {.gcsafe.} = isInterrupted()

proc clearInterrupted*() {.gcsafe.} =
  setInterrupted(false)

var networkQuietFlag: Atomic[bool]
  ## Set by the quiet-watch thread when no provider data has arrived for
  ## `QuietTooLongMs`. It then shuts down the cached socket fd (same wake
  ## mechanism as ctrl-c) so the blocking `recv` in streamhttp returns and
  ## the stream loop can surface the error instead of hanging forever.

proc isNetworkQuiet*(): bool {.gcsafe.} =
  networkQuietFlag.load(moAcquire)

type StallClock = object
  ## Transport-side fallback for the quiet watchdog. The flag above is set
  ## by the fatprompt quiet-watch thread, which only exists while the TUI
  ## turn loop runs; library consumers and testament-run tests drive
  ## callModel with no watcher at all, so a response head that never
  ## arrives used to park the recv loop forever (one missed external
  ## signal = infinite hang). Every StreamTimeoutError wait in the
  ## transports now also carries its own clock: any successful read
  ## touches it, and the effective streaming allowance of silence
  ## breaks the wait with the same canonical networkQuietMsg the
  ## external watcher would produce. Not `QuietTooLongMs`: that const
  ## stays 45s so the join budget does not grow with this allowance.
  since: float

proc touch(c: var StallClock) =
  c.since = epochTime()

proc quietTooLong(c: var StallClock): bool =
  # Shared predicate with quietWatchLoop. Sub-millisecond truncation
  # against a multi-second allowance is noise.
  streamSilenceExpired(int((epochTime() - c.since) * 1000.0))

proc markNetworkQuiet*() {.gcsafe.} =
  networkQuietFlag.store(true, moRelease)

proc clearNetworkQuiet*() {.gcsafe.} =
  networkQuietFlag.store(false, moRelease)

type
  ApiStreamHooks* = object
    beforeCall*: proc(lastPromptTokens, window: int): string {.closure.}
    afterCall*: proc() {.closure.}
    progress*: proc(baseLabel: string; slurped: int) {.closure.}
    setStatusLabel*: proc(label: string) {.closure.}
    startSpinner*: proc(label: string) {.closure.}
    stopSpinner*: proc() {.closure.}
    providerActivity*: proc() {.closure.}
    reasoningDelta*: proc(reasoning, baseLabel: string; slurped: int;
                          contentStarted: bool) {.closure.}
    contentDelta*: proc(chunk, baseLabel: string; slurped: int): bool {.closure.}
    contentFinished*: proc(fullContent, baseLabel: string;
                           slurped: int): bool {.closure.}
    trimTrailingContent*: proc(fullContent, baseLabel: string;
                               slurped: int) {.closure.}
    afterLiveContent*: proc(baseLabel: string; slurped: int) {.closure.}
    finalUsage*: proc(usage: Usage; window, elapsed: int;
                      assistantContent: string; streamedLive: bool) {.closure.}
    noUsage*: proc(elapsed: int) {.closure.}
    retryNotice*: proc(msg: string) {.closure.}
    retryWait*: proc(label: string; remainingS: int) {.closure.}
      ## Enter the backoff countdown (spinner glyph swaps to a clock).
    retryWaitTick*: proc(remainingS: int) {.closure.}
      ## Update just the countdown seconds.
    retryWaitClear*: proc() {.closure.}
      ## Leave the countdown: the next HTTP attempt is starting.

var apiStreamHooks*: ApiStreamHooks
var workerApiStreamHooks {.threadvar.}: ApiStreamHooks
var hasWorkerApiStreamHooks {.threadvar.}: bool

proc setApiStreamHooks*(hooks: ApiStreamHooks) =
  apiStreamHooks = hooks

proc setWorkerApiStreamHooks*(hooks: ApiStreamHooks) =
  workerApiStreamHooks = hooks
  hasWorkerApiStreamHooks = true

proc clearWorkerApiStreamHooks*() =
  workerApiStreamHooks = ApiStreamHooks()
  hasWorkerApiStreamHooks = false

template activeStreamHooks(): ApiStreamHooks =
  (if hasWorkerApiStreamHooks: workerApiStreamHooks else: apiStreamHooks)

var netPollTickHook: proc() {.closure.}
  ## The controller's own in-turn beat: run once per turn of the
  ## streaming wait below. A turn holds the prompt for as long as the
  ## stream runs, so this is the only regular moment its owner can
  ## service work that needs the live history (a `:btw` aside typed
  ## mid-turn). Nil until a frontend installs one.

proc setNetPollTickHook*(hook: proc() {.closure.}) =
  netPollTickHook = hook

proc hookNetPollTick() =
  if not inWorkerThread() and netPollTickHook != nil: netPollTickHook()

var sideCallMode* {.threadvar.}: bool
  ## While true, the in-flight call is a harness side call (the goal-mode
  ## verifier): same transport, retries and tool plumbing, but no live
  ## content painting — the side call's prose is verdict machinery, not
  ## the user's scrollback. Thread-local so parallel workers never clobber
  ## each other.

proc hookBeforeCall(lastPromptTokens, window: int): string =
  let h = activeStreamHooks()
  if h.beforeCall != nil:
    result = h.beforeCall(lastPromptTokens, window)

proc hookAfterCall() =
  let h = activeStreamHooks()
  if h.afterCall != nil: h.afterCall()

proc hookProgress(baseLabel: string; slurped: int) =
  let h = activeStreamHooks()
  if h.progress != nil:
    h.progress(baseLabel, slurped)

proc hookStartSpinner(label: string) =
  let h = activeStreamHooks()
  if h.startSpinner != nil: h.startSpinner(label)

proc hookStopSpinner() =
  let h = activeStreamHooks()
  if h.stopSpinner != nil: h.stopSpinner()

proc hookProviderActivity() =
  let h = activeStreamHooks()
  if h.providerActivity != nil:
    h.providerActivity()

proc hookReasoningDelta(reasoning, baseLabel: string; slurped: int;
                        contentStarted: bool) =
  if sideCallMode: return
  let h = activeStreamHooks()
  if h.reasoningDelta != nil:
    h.reasoningDelta(reasoning, baseLabel, slurped, contentStarted)

proc hookContentDelta(chunk, baseLabel: string; slurped: int): bool =
  if sideCallMode: return false
  let h = activeStreamHooks()
  if h.contentDelta != nil:
    result = h.contentDelta(chunk, baseLabel, slurped)

proc hookContentFinished(fullContent, baseLabel: string; slurped: int): bool =
  if sideCallMode: return false
  let h = activeStreamHooks()
  if h.contentFinished != nil:
    result = h.contentFinished(fullContent, baseLabel, slurped)

proc hookTrimTrailingContent(fullContent, baseLabel: string; slurped: int) =
  let h = activeStreamHooks()
  if h.trimTrailingContent != nil:
    h.trimTrailingContent(fullContent, baseLabel, slurped)

proc hookAfterLiveContent(baseLabel: string; slurped: int) =
  let h = activeStreamHooks()
  if h.afterLiveContent != nil:
    h.afterLiveContent(baseLabel, slurped)

proc hookFinalUsage(usage: Usage; window, elapsed: int;
                    assistantContent: string; streamedLive: bool) =
  if sideCallMode: return
  let h = activeStreamHooks()
  if h.finalUsage != nil:
    h.finalUsage(usage, window, elapsed, assistantContent, streamedLive)

proc hookNoUsage(elapsed: int) =
  if sideCallMode: return
  let h = activeStreamHooks()
  if h.noUsage != nil: h.noUsage(elapsed)

proc hookRetryNotice(msg: string) =
  let h = activeStreamHooks()
  if h.retryNotice != nil: h.retryNotice(msg)

proc hookRetryWait(label: string; remainingS: int) =
  let h = activeStreamHooks()
  if h.retryWait != nil:
    h.retryWait(label, remainingS)

proc hookRetryWaitTick(remainingS: int) =
  let h = activeStreamHooks()
  if h.retryWaitTick != nil:
    h.retryWaitTick(remainingS)

proc hookRetryWaitClear() =
  let h = activeStreamHooks()
  if h.retryWaitClear != nil: h.retryWaitClear()

proc parseUsage*(u: JsonNode): Usage =
  ## Parses an OpenAI-compatible `usage` object. Cached-token accounting
  ## differs by provider: OpenAI/DeepInfra/Anthropic report it under
  ## `prompt_tokens_details.cached_tokens`; DeepSeek reports it flat as
  ## `prompt_cache_hit_tokens`. We accept either.
  if u == nil or u.kind != JObject: return
  result.promptTokens = u{"prompt_tokens"}.getInt(0)
  result.completionTokens = u{"completion_tokens"}.getInt(0)
  result.totalTokens = u{"total_tokens"}.getInt(0)
  let promptDetails = u{"prompt_tokens_details"}
  if promptDetails != nil and promptDetails.kind == JObject:
    result.cachedTokens = promptDetails{"cached_tokens"}.getInt(0)
  if result.cachedTokens == 0:
    result.cachedTokens = u{"prompt_cache_hit_tokens"}.getInt(0)
  let completionDetails = u{"completion_tokens_details"}
  if completionDetails != nil and completionDetails.kind == JObject:
    result.reasoningTokens = completionDetails{"reasoning_tokens"}.getInt(0)

proc classifyRetry*(exc: ref CatchableError, code: int): string =
  ## Returns "server" for network errors and 5xx, "rate" for 429, "" for
  ## anything else (not retryable). Pure-logic helper for the callModel
  ## retry block.
  if exc != nil: return "server"
  case code
  of 429: "rate"
  of 500, 502, 503, 504: "server"
  else: ""

proc networkQuietMsg*(quietMs: int): string =
  ## Canonical "network quiet for Ns" message the transport writes into
  ## `StreamOutcome.errMsg`. `quietMs` is the allowance that fired.
  ## `callModel` detects it via `isNetworkQuietMsg` and raises a
  ## `NetworkHealthError`, which the retry loop treats as a server error.
  NetworkQuietPrefix & " " & $(quietMs div 1000) & "s"

proc networkQuietMsg*(): string =
  ## No-arg form names the effective streaming allowance, not the
  ## historical 45s const. Non-streaming caps use
  ## `nonStreamNetworkQuietMsg`.
  networkQuietMsg(effectiveStreamQuietMs())

proc streamNetworkQuietMsg*(): string =
  ## Quiet text a streaming request path writes. Names the allowance
  ## that fired (`effectiveStreamQuietMs`), not a hardcoded 45.
  networkQuietMsg(effectiveStreamQuietMs())

proc nonStreamNetworkQuietMsg*(): string =
  ## Quiet text a non-streaming request path writes. Names the allowance
  ## that fired (`effectiveNonStreamQuietMs`). A configured 7200s is not
  ## rewritten to `NonStreamTooLongMs`.
  networkQuietMsg(effectiveNonStreamQuietMs())

proc longestStringLeaf(j: JsonNode): string =
  ## Longest string value in the tree. Ids, codes, types and urls are short;
  ## the human-readable sentence is the longest field. Used as the fallback
  ## for error shapes we don't know, so no raw JSON reaches the user.
  case j.kind
  of JString: result = j.getStr
  of JNull, JBool, JInt, JFloat: discard
  of JObject:
    for _, v in pairs(j):
      let s = longestStringLeaf(v)
      if s.len > result.len: result = s
  of JArray:
    for v in items(j):
      let s = longestStringLeaf(v)
      if s.len > result.len: result = s

proc extractErrorMsg*(errBody: string): string =
  ## Pull a human-readable message from a JSON error body. Recognized
  ## shapes: OpenAI/Anthropic `error.message`, Gemini-style flat `message`,
  ## FastAPI-style `detail` (NVIDIA NIM emits this). Any other JSON object
  ## yields its longest string leaf instead of raw JSON; non-JSON bodies
  ## pass through verbatim.
  if errBody.len == 0: return ""
  let j = try: parseJson(errBody) except CatchableError: nil
  if j == nil or j.kind != JObject: return errBody
  let err = j{"error"}
  if err != nil and err.kind == JObject:
    let msg = err{"message"}.getStr("")
    if msg.len > 0: return msg
  elif err != nil and err.kind == JString and err.getStr.len > 0:
    return err.getStr
  for key in ["message", "detail"]:
    let msg = j{key}.getStr("")
    if msg.len > 0: return msg
  longestStringLeaf(j)

proc isCodeEcho(s: string; code: int): bool =
  ## True when `s` carries no information beyond restating the HTTP status,
  ## e.g. "", "error code: 502", "502". Such a message is redundant once the
  ## code is shown in the leading status prefix.
  let stripped = s.strip
  if stripped.len == 0: return true
  if code > 0 and stripped == $code: return true
  if code > 0 and stripped == "error code: " & $code: return true
  if stripped == "error": return true
  false

const ErrorLineMaxChars = 200

func condenseErrorLine*(s: string; maxChars = ErrorLineMaxChars): string =
  ## Collapse a provider error message to one concise line: runs of
  ## whitespace (including the newlines and indentation a pretty-printed
  ## error body carries) become single spaces, and anything past `maxChars`
  ## is cut with a trailing ellipsis so a shortened message always carries
  ## the mark of having been shortened.
  result = newStringOfCap(s.len)
  var prevSpace = true # swallows leading whitespace too
  for ch in s:
    if ch in {' ', '\t', '\n', '\r'}:
      if not prevSpace: result.add ' '
      prevSpace = true
    else:
      result.add ch
      prevSpace = false
  if result.len > 0 and result[^1] == ' ': result.setLen(result.len - 1)
  if result.len > maxChars:
    # Ellipsis included in the budget so the line never exceeds maxChars.
    result = utf8ByteCut(result, maxChars - 3) & "…"

proc formatApiDetail*(errMsg, errBody: string; code: int;
    provider = ""): string =
  ## Build the human-readable detail for an API error or retry notice in
  ## the form `<code> from <provider>: <message>` (e.g. `500 from zaicode:
  ## quota exceeded`), so a message from a provider always names the
  ## provider. Without a provider: `<code>: <message>`; with no HTTP status
  ## (a local transport error): just `<message>`. The message is the body's
  ## error text if present, then the transport `errMsg`, then a bare
  ## "error", condensed to one line by `condenseErrorLine`. Some gateways
  ## emit a body whose message is just an "error code: N" echo of the
  ## status; that carries no information beyond the code we already show,
  ## so it is collapsed to a bare "error".
  let rawBody = extractErrorMsg(errBody)
  let usedBody = rawBody.len > 0 and not isCodeEcho(rawBody, code)
  let msg = condenseErrorLine(
    if usedBody: rawBody
    elif errMsg.len > 0: errMsg
    else: "error")
  if code != 0:
    if provider.len > 0: $code & " from " & provider & ": " & msg
    else: $code & ": " & msg
  elif usedBody and provider.len > 0:
    provider & ": " & msg
  else:
    msg

proc newHttpError*(code: int, errMsg, errBody: string;
    provider = ""): ref HttpError =
  ## Build an `HttpError` carrying the status `code` as a field plus the
  ## formatted detail as its message. Use this for every raise that has an
  ## HTTP status, so callers can branch on the class (`except HttpError`)
  ## and read `.code` instead of string-matching.
  var e = newException(HttpError, formatApiDetail(errMsg, errBody, code,
    provider))
  e.code = code
  e

proc providerFixHint(provider, msg: string): string =
  ## Actionable tail for provider errors whose own wording names a console
  ## page but not the step: "" when the message needs none. TokenHub is
  ## the case in hand — it creates a model's default inference service
  ## only once the free quota is claimed or pay-as-you-go is enabled, and
  ## a service activated on one site (Guangzhou / Singapore / Silicon
  ## Valley) answers nothing on another, so a model the console does not
  ## list as active comes back as 401006-401008 ("service ID does not
  ## exist, or the model does not match the service").
  if provider.toLowerAscii != "tencent": return ""
  let m = msg.toLowerAscii
  if "service id does not exist" in m or "match the service" in m or
     "free trial quota" in m:
    return ". activate the model for the key's site: TokenHub console > " &
      "Online Inference (claim the free quota or enable pay-as-you-go)"
  ""

proc providerErrorDetail*(provider, errMsg, errBody: string;
                          code: int): string =
  ## Provider-attributed error detail in the `(code N)` suffix form: the
  ## message is prefixed with the provider's own name so a raw provider
  ## body ("This API key has expired...") cannot read as a 3code failure,
  ## and auth-class statuses (401/403) append the re-key fix. An
  ## unattributable case (no provider name, or no status and no body)
  ## degrades to the bare detail instead of mislabeling a harness-side
  ## error as the provider's. This does not delegate to `formatApiDetail`,
  ## which uses the `<code> from <provider>:` prefix form for retry
  ## notices; the terminal raise wants the suffix form so the provider
  ## name leads and the code reads as a parenthetical.
  let rawBody = extractErrorMsg(errBody)
  let usedBody = rawBody.len > 0 and not isCodeEcho(rawBody, code)
  let msg = condenseErrorLine(
    if usedBody: rawBody
    elif errMsg.len > 0: errMsg
    else: "error")
  if provider.len == 0 or (code == 0 and errBody.len == 0):
    if code != 0: result = msg & " (code " & $code & ")"
    else: result = msg
    return
  result = provider & " error: " & msg
  if code != 0: result &= " (code " & $code & ")"
  let hint = providerFixHint(provider, msg)
  if hint.len > 0:
    result &= hint
  elif code == 401 or code == 403:
    result &= ". re-enter the key: :provider edit " & provider

proc newProviderHttpError*(p: Profile; code: int, errMsg,
    errBody: string): ref HttpError =
  ## `newHttpError` for terminal raises where the profile is in scope: the
  ## message names the provider (and for 401/403 the `:provider edit` fix)
  ## while `code` keeps the status for programmatic branching. Every
  ## downstream consumer (turn loop, goal verifier, library) renders the
  ## message verbatim, so attribution at the raise is attribution at the
  ## screen.
  var e = newException(HttpError,
    providerErrorDetail(providerLabel(p), errMsg, errBody, code))
  e.code = code
  e

proc retryCategory*(errMsg: string, assistantMsg: JsonNode, statusCode: int): string =
  # An explicit HTTP status wins: a 400/401/403 with an error body still has
  # errMsg set and assistantMsg nil (the body isn't an assistant message), so
  # the old "netFailed implies server" shortcut would wrongly retry a
  # malformed request as if it were a transport blip. Only an unknown status
  # (no HTTP response at all) falls back to the network heuristic.
  case statusCode
  of 0:
    if errMsg != "" and assistantMsg == nil: "server" else: ""
  of 429: "rate"
  of 500, 502, 503, 504: "server"
  else: ""

var
  # Retry state split by category — different semantics, different ceilings.
  # A 5xx burst shouldn't inflate the backoff a later 429 sees, and vice versa.
  serverRetryLevel = 0    # network errors + 5xx (server hiccup; recovers fast)
  serverLastTs = 0.0
  rateRetryLevel = 0      # 429 specifically (rate limit / capacity crunch)
  rateLastTs = 0.0

proc resetRetryLevels*() {.gcsafe.} =
  ## Zero the transport retry curve. The retry-now command is gone, but
  ## the SSE truncation/backoff tests still need per-test isolation from
  ## whatever levels earlier tests ran up.
  serverRetryLevel = 0
  rateRetryLevel = 0

proc decayLevel(level: var int, lastTs: var float, now: float) =
  if level > 0 and lastTs > 0.0:
    let idleMin = int((now - lastTs) / 60.0)
    if idleMin > 0:
      level = max(0, level - idleMin)
      lastTs = now

var emptyRetryLevel = 0
  ## Backoff level for empty-assistant-reply resends (`runTurns`'s
  ## length/steer/resend loop). Independent of the transport categories
  ## so a burst of empties doesn't inflate a later 5xx's backoff.
var emptyLastTs = 0.0

proc decayEmptyRetryLevel*(now: float) =
  decayLevel(emptyRetryLevel, emptyLastTs, now)

proc emptyReplyBackoffS*(): int =
  min(1 shl emptyRetryLevel, 32)

proc incEmptyRetryLevel*() =
  inc emptyRetryLevel
  emptyLastTs = epochTime()

proc emptyReplyWait*(): bool =
  ## Back off before the next empty-reply resend, keeping the spinner
  ## live and honoring Ctrl-C. Returns true when interrupted (caller
  ## aborts the turn); false when the wait elapsed.
  let backoff = emptyReplyBackoffS()
  # No countdown is shown for this wait, so a retry keypress has nothing
  # to act on: drop a stale press instead of cutting it short.
  discard takeRetryNow()
  hookStartSpinner("")
  block wait:
    var remaining = backoff * 1000
    while remaining > 0:
      if isInterrupted(): break wait
      if takeRetryNow():
        emptyRetryLevel = 0
        break wait
      let step = min(100, remaining)
      sleep(step)
      remaining -= step
  isInterrupted()

# ---- Streaming HTTP via streamhttp ----
#
# `streamhttp` is a tiny synchronous TLS HTTP/1.1 client we ship as a
# separate package — it reads chunked SSE bodies line by line on the
# main thread, blocking on `recv` between chunks. The threaded spinner
# paints in its own thread while we block on the socket here.
# Cancellation on Ctrl-C closes `conn` from the signal hook.
#
# Connection reuse: the StreamConn is cached at module scope keyed by
# host:port and reused across turns to the same provider — saving
# the TLS handshake (1-2 RTT + crypto) per turn. After a clean body
# end (chunked terminator), the conn stays alive for the next call.
# If the server has closed its end during the idle window, the next
# `sendRequest`/`readResponseHead` raises; we close the cached conn,
# reconnect once, and retry. Mid-body errors and Ctrl-C also drop the
# cache so the next turn starts on a fresh socket.
#
# The cache is a THREADVAR, not a module global: a call whose worker
# outlives its caller (a retired job, see callModelThreaded) can overlap
# a subsequent call. With a shared cache the retiring worker's
# closeCachedStreamConn would free the new call's StreamConn, or its
# acquireStreamConn would reuse the new call's socket, mid-flight. Each
# thread owns its cache end to end: the worker closes what it opened on
# its own thread (an ORC requirement too), the main thread keeps its
# reuse across turns for the non-threaded transports exactly as before.
var cachedStreamConn {.threadvar.}: StreamConn
var cachedStreamHostKey {.threadvar.}: string

const MaxActiveNetFds = 4
  ## Capacity of the lock-free fd wake registry below. Enough for every
  ## fd a wedged-but-alive worker plus the current call can publish;
  ## overlap beyond 2 is already refused by MaxRetiredNetJobs.
var activeNetFds: array[MaxActiveNetFds, Atomic[int]]
  ## Fds with a blocking network op in flight, stored as fd+1 (0 = empty;
  ## the array zero-initializes, and fd 0 is stdin, so raw fds are never
  ## stored). Published by the connect hook, cleared by the owning thread
  ## when it closes its conn. `shutdownCachedStreamFd` walks the slots
  ## from signal handlers, the quiet-watch thread, and the stdin watcher,
  ## so every operation is an atomic or the `shutdown` syscall: the
  ## async-signal-safety contract the single cached fd mirror used to
  ## provide, extended to overlapping workers (a retiring worker's fd
  ## must still be wakeable by an interrupt aimed at the next call).

proc publishNetFd(fd: SocketHandle) =
  ## Register fd (dedup; first empty slot; slot 0 as last resort).
  let v = int(fd) + 1
  for slot in activeNetFds.mitems:
    if slot.load(moAcquire) == v: return
  for slot in activeNetFds.mitems:
    var empty = 0
    if slot.compareExchange(empty, v, moRelease, moRelaxed): return
  discard activeNetFds[0].exchange(v, moRelease)

proc forgetNetFd(fd: SocketHandle) =
  ## Clear every registry slot holding fd. Owner thread only.
  let v = int(fd) + 1
  for slot in activeNetFds.mitems:
    var expected = v
    while slot.load(moAcquire) == v:
      if slot.compareExchange(expected, 0, moRelease, moRelaxed):
        break
      expected = v

var lastRequestBodyBytes* = 0
  ## Byte length of the body the most recent real (non-stub) `callModel`
  ## serialized for the wire. Published for the turn loop's byte-envelope
  ## guard: Zen-family gateways reject oversized request bodies with an
  ## opaque 400 well before the token context limit, and only the actual
  ## body size (tools + system + history, after provider-specific
  ## wrapping) predicts that — token counts cannot.
# A connect-in-progress fd, published by streamhttp's `onConnectingFd` hook
# the instant the socket is created, before the blocking connect, into the
# `activeNetFds` registry so `shutdownCachedStreamFd` can interrupt a
# connect that has not yet produced a `StreamConn` (the connect path only
# sets the cached conn after a successful connect). Cleared by
# `closeCachedStreamConn` on the owning thread. See `installConnectingFdHook`.
proc onConnectingFdHook(fd: SocketHandle) {.gcsafe.} =
  publishNetFd(fd)

proc installConnectingFdHook*() =
  ## Wire streamhttp's connect-time hook so a Ctrl-C / quiet-watch shutdown
  # can wake a blocking TCP connect or TLS handshake. Without this the fd is
  # unknown to us until connectTls/connectPlain returns, so there is nothing
  # to `shutdown`, and a slow/black-holed remote pins the caller for the full
  # connect budget regardless of any interrupt. Idempotent.
  onConnectingFd = onConnectingFdHook

# Install at module load so every connect path (streaming, non-streaming,
# first turn or retry) publishes its fd before the blocking connect. There is
# no scenario where we want a connect to be uninterruptible, so this is not
# opt-in.
installConnectingFdHook()

proc closeCachedStreamConn*() =
  ## Drop the cached connection. `StreamConn.close` is non-blocking and safe
  ## from any thread: it frees the OpenSSL handle and closes the fd directly,
  ## skipping the bidirectional TLS `close_notify` that would otherwise hang
  ## forever against a black-holed peer (the wedge a leaked network worker
  ## hit, where Ctrl-C/ESC could not cancel a teardown close()). No need to
  ## branch on interrupted/quiet - one path for all cases.
  #
  # Only ever called on the thread that owns the cache (threadvar), so the
  # close/free happens on the allocating thread. The fd leaves the wake
  # registry first, so an interrupt arriving just after close cannot
  # shutdown a number the kernel may have handed to another socket.
  if cachedStreamConn != nil:
    forgetNetFd(cachedStreamConn.getFd)
    try: cachedStreamConn.close() except CatchableError: discard
    cachedStreamConn = nil
    cachedStreamHostKey = ""

when defined(posix):
  var MSG_DONTWAIT {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint

proc cachedConnClosedByPeer(): bool =
  ## Non-blocking peek at the cached fd: a 0-byte read at EOF means the
  ## peer closed its side (every `Connection: close` reply). EAGAIN means
  ## nothing pending and the conn is alive; any other error counts as
  ## dead. Reusing a peer-closed conn wedged `send` in a tight retry that
  ## never surfaced as an exception, so the stale-cache recovery in
  ## callHttp/streamHttp never engaged.
  when defined(posix):
    if cachedStreamConn == nil: return true
    let fd = cachedStreamConn.getFd
    var buf: array[1, char]
    let n = posix.recv(fd, addr buf[0], 1,
                       (posix.MSG_PEEK or MSG_DONTWAIT).cint)
    if n == 0: return true
    if n > 0: return false
    let err = errno
    return not (err == EAGAIN.cint or err == EWOULDBLOCK.cint)
  else:
    false

proc acquireStreamConn(host: string; port: Port; plainHttp: bool): StreamConn =
  let identity = (if plainHttp: "http://" else: "https://") & host & ":" & $port.uint16
  if cachedStreamConn != nil and cachedStreamHostKey == identity and
      not cachedConnClosedByPeer():
    return cachedStreamConn
  closeCachedStreamConn()
  try:
    result = if plainHttp:
      connectPlain(host, port, timeoutMs = ConnectTimeoutMs)
    else:
      connectTls(host, port, timeoutMs = ConnectTimeoutMs, caFile = bundledCaFile())
  except CatchableError:
    invalidateResolved(host, port)
    raise
  cachedStreamConn = result
  cachedStreamHostKey = identity

proc shutdownCachedStreamFd*() {.gcsafe.} =
  ## Async-signal-safe: only the `shutdown` syscall and atomics, no
  ## allocation, no Nim GC traffic. Shuts down every registered network fd
  ## so a blocking `recv`/`send`/connect returns and the streamHttp loop
  ## observes the interrupt/quiet flags and bails. Safe to call from a
  ## SIGINT hook, the quiet-watch thread, or the stdin watcher thread;
  ## walks all slots so a wake aimed at the current call also reaches a
  ## still-alive retired worker (the retired worker owns its own conn and
  ## closes it on its own thread).
  when defined(posix):
    for slot in activeNetFds.mitems:
      let v = slot.load(moAcquire)
      if v != 0:
        discard posix.shutdown(posix.SocketHandle(v - 1), SHUT_RDWR.cint)
  else:
    # Winsock shutdown wakes a blocked recv/SSL_read on the socket from
    # any thread, same contract as the POSIX branch. Without it a Ctrl-C /
    # ESC during a wedged provider read sets the flag but nothing ever
    # observes it: the stream loop is parked in recv with no timeout.
    for slot in activeNetFds.mitems:
      let v = slot.load(moAcquire)
      if v != 0:
        discard winlean.shutdown(SocketHandle(v - 1), 2'i32)  # SD_BOTH

var lastCancelPressMs: Atomic[int64]
  ## Wall-clock milliseconds of the last cancel press that armed the
  ## interrupt flag. A key event is not a signal: a press arriving within
  ## `CancelPressRepeatMs` of the previous one is the same stop gesture (a
  ## mashed Esc, or a key already in flight while the interrupted turn
  ## tears down), not a fresh decision, and must not re-arm the flag.

const CancelPressRepeatMs* = 750

proc requestTurnInterruptFromSignal*() {.gcsafe.} =
  ## Async-signal-safe interrupt entry for POSIX signal handlers
  ## (SIGINT/SIGTERM/SIGHUP). Touches only atomics and raw syscalls
  ## (shutdown/kill): zero Nim heap allocations, locks, or stdio calls.
  setInterrupted(true)
  shutdownCachedStreamFd()
  cancelActiveTool()

proc requestTurnInterrupt*(source = "unspecified") {.gcsafe.} =
  ## One cancellation path for signal hooks, buffered prompt keys, and
  ## stream/tool stdin watchers. Setting the flag alone is not enough:
  ## blocking HTTP reads must be woken and active tool subprocesses must
  ## be signalled, otherwise Ctrl-C appears to do nothing until the
  ## provider or command produces output. `source` is a debug breadcrumb
  ## (visible with -D) naming the watcher/hook that fired, so a spurious
  ## "interrupted by user" on a turn nobody cancelled can be traced.
  debugOut("interrupt flag set", source)
  # Coalesce a mashed cancel key. The flag is what aborts model calls, and
  # the drain that sends the prompts queued before the press starts its
  # turns right after: re-arming it from a repeat press would abort the
  # drain turn delivering the user's next queued message, so that message
  # would ride along in the following request instead of being sent (its
  # own turn, echo and answer lost - "only the most recent message was
  # sent"). The wake and tool-cancel side effects still run, so a wedged
  # read or command is still torn down.
  let nowMs = (epochTime() * 1000.0).int64
  let lastMs = lastCancelPressMs.load(moAcquire)
  if lastMs > 0 and nowMs - lastMs <= CancelPressRepeatMs:
    shutdownCachedStreamFd()
    cancelActiveTool()
    return
  lastCancelPressMs.store(nowMs, moRelease)
  requestTurnInterruptFromSignal()

proc requestQuietShutdown*() {.gcsafe.} =
  ## Wakes a blocked HTTP read because the provider has been quiet too long,
  ## WITHOUT setting the user-interrupt flag. The streamHttp loop will see
  ## `isNetworkQuiet()` and surface a dedicated error; the user sees a
  ## timeout notice, not "interrupted by user". Kept separate from
  ## `requestTurnInterrupt` because that path sets `interruptedFlag`, which
  ## confuses `callModel`'s retry logic (retries fail immediately as
  ## "interrupted during backoff") and masks the real cause.
  markNetworkQuiet()
  shutdownCachedStreamFd()

proc stripLeadingTrailingBlankLines*(s: string): string =
  ## Drop blank (whitespace-only) lines from the start and end of `s`.
  ## Internal blank lines survive so paragraph spacing and fenced code
  ## stay intact. Normalizes assistant content the model pads with
  ## leading/trailing newlines.
  if s.len == 0: return s
  var lines = s.replace("\r\n", "\n").replace("\r", "\n").splitLines
  var first = 0
  while first < lines.len and lines[first].strip.len == 0:
    inc first
  if first >= lines.len:
    return ""
  var last = lines.len - 1
  while last > first and lines[last].strip.len == 0:
    dec last
  result = lines[first .. last].join("\n")

proc buildStreamAssistantMsg*(content, reasoning: string,
                              tools: OrderedTable[int, JsonNode],
                              usage: Usage,
                              wasInterrupted = false;
                              finishReason = "";
                              reasoningBlocks: seq[JsonNode] = @[]): JsonNode =
  ## Build the assistant message reconstructed from an SSE stream.
  ## Returns nil only when the stream produced nothing at all: no
  ## content/tools/reasoning, no usage, no finish_reason, which signals a
  ## transport-level problem the callModel retry block handles. A stream
  ## that produced usage and/or a finish_reason but no visible content
  ## (e.g. the model spent its whole budget on reasoning, finish_reason
  ## "length") is NOT nil: it is handed back carrying `finish_reason` so
  ## the turn loop can branch on it instead of dead-ending.
  if content.len == 0 and tools.len == 0 and reasoning.len == 0 and
     usage.totalTokens == 0 and finishReason.len == 0:
    return nil
  result = %*{"role": "assistant", "content": stripLeadingTrailingBlankLines(content)}
  if finishReason.len > 0:
    result["finish_reason"] = %finishReason
  # DeepSeek-R1-style reasoning models REQUIRE the `reasoning_content`
  # field on every assistant message in history — even when the model
  # emitted no reasoning on that turn. Drop it and the next API call
  # fails with `invalid_request_error`. Always set it; other providers
  # ignore the extra field.
  result["reasoning_content"] = %reasoning
  if reasoningBlocks.len > 0:
    # Anthropic thinking blocks for tool-loop replay; an internal
    # field (see stripInternalFields / anthropic.nim).
    result["reasoning_blocks"] = %reasoningBlocks
  if tools.len > 0:
    var tcArr = newJArray()
    var keys = toSeq(tools.keys).sorted
    for k in keys: tcArr.add tools[k]
    result["tool_calls"] = tcArr
  if wasInterrupted:
    result["interrupted"] = %true

proc parseXmlToolCalls*(content: string): tuple[cleaned: string, calls: seq[JsonNode]] =
  ## Extract native `<tool_call>...</tool_call>` blocks from `content`
  ## and promote them to OpenAI-style `tool_calls` entries. Two body
  ## shapes: Hermes-style JSON (`{"name": ..., "arguments": {...}}`,
  ## Kolibri/Qwen3) and GLM's `NAME<arg_key>K</arg_key>
  ## <arg_value>V</arg_value>` markup. Returns the content with those
  ## blocks removed and the synthesized calls.
  ##
  ## Some endpoints (e.g. nvidia z-ai/glm-5.2 mid-turn) leak the model's
  ## chat-template tokens into the SSE content stream instead of parsing
  ## them into `tool_calls` deltas. This parser is the fallback.
  const
    Open  = "<tool_call>"
    Close = "</tool_call>"
    KOpen = "<arg_key>"
    KClose = "</arg_key>"
    VOpen = "<arg_value>"
    VClose = "</arg_value>"
  var cleaned = ""
  var calls: seq[JsonNode] = @[]
  var i = 0
  while i < content.len:
    let openIdx = content.find(Open, i)
    if openIdx < 0:
      cleaned.add content[i .. ^1]
      break
    cleaned.add content[i ..< openIdx]
    let closeIdx = content.find(Close, openIdx + Open.len)
    if closeIdx < 0:
      # Unterminated: keep tail as content rather than lose data.
      cleaned.add content[openIdx .. ^1]
      break
    let inner = content[openIdx + Open.len ..< closeIdx]
    # Hermes-style blocks carry a JSON body (Kolibri, Qwen3):
    # <tool_call>{"name": "bash", "arguments": {"command": "ls"}}</tool_call>
    # Try that shape first; the arg_key/arg_value markup below is GLM's.
    var hermes = false
    block:
      let j = try: parseJson(inner.strip)
              except CatchableError: nil
      if j != nil and j.kind == JObject and j{"name"}.kind == JString:
        let args =
          if j{"arguments"}.kind == JString: j{"arguments"}.getStr
          elif j{"arguments"}.kind != JNull: $j["arguments"]
          else: "{}"
        calls.add %*{
          "id": "xmltc-" & $calls.len & "-" & toHex(hash(content[openIdx ..< closeIdx + Close.len]).uint64, 8),
          "type": "function",
          "function": {"name": j{"name"}.getStr, "arguments": args}
        }
        hermes = true
    if hermes:
      i = closeIdx + Close.len
      continue
    let firstK = inner.find(KOpen)
    let name =
      if firstK < 0: inner.strip()
      else: inner[0 ..< firstK].strip()
    var args = newJObject()
    var p = (if firstK < 0: inner.len else: firstK)
    while p < inner.len:
      let kStart = inner.find(KOpen, p)
      if kStart < 0: break
      let kEnd = inner.find(KClose, kStart + KOpen.len)
      if kEnd < 0: break
      let key = inner[kStart + KOpen.len ..< kEnd].strip()
      let vStart = inner.find(VOpen, kEnd + KClose.len)
      if vStart < 0: break
      let vEnd = inner.find(VClose, vStart + VOpen.len)
      if vEnd < 0: break
      let value = inner[vStart + VOpen.len ..< vEnd]
      if key.len > 0: args[key] = %value
      p = vEnd + VClose.len
    if name.len > 0:
      calls.add %*{
        "id": "xmltc-" & $calls.len & "-" & toHex(hash(content[openIdx ..< closeIdx + Close.len]).uint64, 8),
        "type": "function",
        "function": {"name": name, "arguments": $args}
      }
    i = closeIdx + Close.len
  result.cleaned = cleaned.strip(leading = false)
  result.calls = calls

proc accumulateToolCall(dst: JsonNode, delta: JsonNode) =
  # Merge a tool_calls delta chunk into the accumulator slot. OpenAI-style
  # providers emit `arguments` as partial strings across chunks; concatenate.
  if delta.kind != JObject: return
  if "id" in delta and delta["id"].getStr != "":
    dst["id"] = delta["id"]
  if "type" in delta and delta["type"].getStr != "":
    dst["type"] = delta["type"]
  let fn = delta{"function"}
  if fn == nil or fn.kind != JObject: return
  if fn{"name"}.getStr("") != "":
    dst["function"]["name"] = %(dst["function"]["name"].getStr & fn{"name"}.getStr)
  if "arguments" in fn:
    dst["function"]["arguments"] = %(dst["function"]["arguments"].getStr & fn{"arguments"}.getStr(""))

type XmlToolFilter = object
  ## Streaming filter that drops `<tool_call>...</tool_call>` blocks from
  ## live content output. State persists across SSE chunks so a tag may
  ## span chunk boundaries.
  pending: string
  inside: bool

const
  XmlOpenTag = "<tool_call>"
  XmlCloseTag = "</tool_call>"

proc feed(f: var XmlToolFilter, c: string): string =
  ## Append `c` to the filter and return the bytes safe to render now.
  ## Bytes inside a `<tool_call>` block are dropped; bytes that might be
  ## the start of an open tag are held back until we know.
  f.pending.add c
  result = ""
  while f.pending.len > 0:
    if f.inside:
      let idx = f.pending.find(XmlCloseTag)
      if idx < 0:
        let keep = min(f.pending.len, XmlCloseTag.len - 1)
        f.pending = f.pending[f.pending.len - keep .. ^1]
        return
      f.pending = f.pending[idx + XmlCloseTag.len .. ^1]
      f.inside = false
    else:
      let idx = f.pending.find(XmlOpenTag)
      if idx < 0:
        let safeUpTo = f.pending.len - min(f.pending.len, XmlOpenTag.len - 1)
        if safeUpTo > 0:
          result.add f.pending[0 ..< safeUpTo]
          f.pending = f.pending[safeUpTo .. ^1]
        return
      if idx > 0: result.add f.pending[0 ..< idx]
      f.pending = f.pending[idx + XmlOpenTag.len .. ^1]
      f.inside = true

proc flushTail(f: var XmlToolFilter): string =
  ## At end-of-stream, anything still pending outside a tool_call block
  ## is real content — emit it. (Pending bytes inside an unterminated
  ## block are dropped; that's expected: the parser will treat the block
  ## as malformed and the post-stream history will retain raw content.)
  if f.inside: return ""
  result = f.pending
  f.pending = ""

proc chatgptProvider*(name: string): bool =
  ## Profile/provider name that routes to the ChatGPT Codex backend
  ## (subscription OAuth). Matches `chatgpt` itself plus any prefixed
  ## spelling (e.g. a legacy `openai.chatgpt` profile name), so it takes
  ## the full dotted name rather than the leading label.
  let n = name.toLowerAscii
  if n == "chatgpt": return true
  for label in n.split('.'):
    if label == "chatgpt": return true
  false

proc chatgptProfile*(p: Profile): bool =
  chatgptProvider(p.name)

proc googleProfile*(p: Profile): bool =
  ## True when this profile speaks the native Gemini `generateContent`
  ## wire with an AI Studio API key (provider `google`) instead of the
  ## OpenAI-compatible surface.
  providerOf(p) == "google"

func geminiApiBase*(p: Profile): string =
  ## Native Gemini API base for the `google` provider. Existing configs
  ## carry the OpenAI-compatible base
  ## (`generativelanguage.googleapis.com/v1beta/openai`); the `/openai`
  ## suffix selects the compat surface, so strip it. A custom url keeps
  ## its own path.
  result = p.url
  while result.endsWith("/"): result = result[0 ..< ^1]
  if result.endsWith("/openai"):
    result = result[0 ..< result.len - "/openai".len]

proc anthropicProfile*(p: Profile): bool =
  ## True when this profile speaks the Anthropic Messages wire
  ## (`/messages` with typed content blocks; see anthropic.nim) instead
  ## of OpenAI chat completions. The claude family covers Anthropic
  ## direct and the Anthropic-protocol gateways.
  p.family == "claude"

proc claudecodeProfile*(p: Profile): bool =
  ## True for the Claude-subscription twin (OAuth tokens from
  ## auth_anthropic, `claudecode` provider). Same Messages wire as the
  ## claude family, but Bearer + beta header instead of x-api-key and a
  ## url pinned to api.anthropic.com.
  providerOf(p) == "claudecode"

proc requestUrl*(p: Profile): string =
  ## Full request URL (scheme://host/path, no endpoint suffix). The
  ## ChatGPT subscription token is not valid against api.openai.com, so
  ## `chatgpt` profiles always post to the Codex backend regardless of
  ## the configured url.
  if chatgptProfile(p): auth_openai.CodexApiUrl
  elif claudecodeProfile(p):
    # A local plain-http server url (transport tests, or a local
    # Messages-protocol proxy) keeps its url; everything else pins
    # api.anthropic.com, where the subscription token is valid.
    if p.url.startsWith("http://") and
        plainHttpHost(parseUri(p.url).hostname): p.url
    else: auth_anthropic.ClaudeApiUrl
  else: p.url

proc endpointUrl*(p: Profile, responses, streaming: bool): string =
  ## Full URL the transport POSTs to for this profile. OpenAI-shaped
  ## providers append /responses or /chat/completions to the base;
  ## the native Gemini wire pins `/models/{model}:generateContent`
  ## (`:streamGenerateContent?alt=sse` on the stream path).
  let base = requestUrl(p)
  if googleProfile(p):
    geminiApiBase(p) & "/models/" & tierWireModel(p) &
      (if streaming: ":streamGenerateContent?alt=sse"
       else: ":generateContent")
  elif anthropicProfile(p): base & AnthropicMessagesPath
  elif responses: base & "/responses"
  else: base & "/chat/completions"

proc requestHeaders*(p: Profile, key: string;
                    accept: string): seq[(string, string)] =
  ## Base headers every model request sends, plus whatever
  ## `extraHeadersHook` adds for this profile (ChatGPT Codex wants
  ## `chatgpt-account-id`, `OpenAI-Beta`, `originator`).
  if googleProfile(p):
    # The AI Studio API key rides the native `x-goog-api-key` header;
    # the OpenAI-compatible surface took a Bearer, but the native
    # generateContent endpoint authenticates with this one.
    result = @[("x-goog-api-key", key),
               ("Content-Type", "application/json"),
               ("Accept", accept),
               ("User-Agent", modelUserAgent())]
  elif claudecodeProfile(p):
    # The subscription token authenticates as a Bearer with the OAuth
    # beta opt-in; x-api-key is rejected for these credentials. The
    # drop_block thinking replay adds its own beta on models that bind
    # thinking blocks (anthropic-beta takes a comma list).
    var betas = ClaudeOAuthBeta
    if runsPrefixCheck(p.model):
      betas.add "," & ThinkingBindingBeta
    result = @[("Authorization", "Bearer " & key),
               ("anthropic-version", AnthropicVersionHeader),
               ("anthropic-beta", betas),
               ("Content-Type", "application/json"),
               ("Accept", accept),
               ("User-Agent", modelUserAgent())]
  elif anthropicProfile(p):
    # Anthropic-protocol endpoints take `x-api-key` + the pinned
    # version header. drop_block thinking replay (see anthropic.nim)
    # needs its beta opt-in on the models that bind thinking blocks.
    var betas = ""
    if runsPrefixCheck(p.model):
      betas = ThinkingBindingBeta
    result = @[("x-api-key", key),
               ("anthropic-version", AnthropicVersionHeader),
               ("Content-Type", "application/json"),
               ("Accept", accept),
               ("User-Agent", modelUserAgent())]
    if betas.len > 0:
      result.insert(("anthropic-beta", betas), 2)
  else:
    result = @[("Authorization", "Bearer " & key),
               ("Content-Type", "application/json"),
               ("Accept", accept),
               ("User-Agent", modelUserAgent())]
  if chatgptProfile(p) and conversationId != "":
    # Codex-backend cache affinity (gh #58): the subscription backend
    # serves prompt-cache hits only when consecutive requests land on
    # the same shard; the Codex CLI pins that with this header carrying
    # the conversation id. Same value as the body's prompt_cache_key
    # so both affinities agree.
    result.add ("session_id", conversationId)
  if providerOf(p) in ["opencode", "opencodego"]:
    # Zen/Go route and shard by this header; requests without it are
    # rejected as of 2026-09-06. Stable across the conversation's turns
    # (token-cache affinity), unique per conversation. One-shot calls
    # (verify/summarize) fall back to a per-call id.
    result.add ("x-opencode-session",
      if conversationId != "": conversationId else: oneShotSessionId())
  if extraHeadersHook != nil:
    for kv in extraHeadersHook(p):
      result.add kv

proc sseFieldValue*(line: string): string =
  ## Value of an SSE `data:` line per the WHATWG spec: everything after
  ## the colon with ONE optional leading space stripped. vLLM gateways
  ## (inference.hetzner.com) frame chunks `data:{...}` without the space;
  ## most providers send `data: {...}`. Both must parse.
  result = line["data:".len .. ^1]
  if result.len > 0 and result[0] == ' ': result = result[1 .. ^1]

# ---------- Reasoning repetition guard ----------
#
# Forced-thinking models (GLM-5.3 et al.) sometimes wedge in the thinking
# phase: one phrase keeps re-emitting ('Die Schule der magischen Tiere"
# alikes: "Die Schule der magischen Tiere"...' for 5k chars, tensorx
# 20261007T114126; 'Let me read the file now.' x31, 20260817T015301)
# until the model escapes on its own, exhausts the output budget, or the
# user interrupts. The tool-call flail detector never sees these - no tool
# call is ever emitted - so the stream itself carries a cheap n-gram scan:
# while the reply is still in its pure-reasoning phase, the reasoning tail
# is scanned every ReasoningLoopStep bytes, and a stream whose tail is
# dominated by one repeated phrase is cut and returned with the synthetic
# finish_reason below for the turn loop to steer on.
#
# Calibration over 63,479 reasoning records from the saved session corpus:
# wordy 8-grams reach 9 hits in sane reasoning that quotes dense output
# (ps tables, row decodes, FFI declarations) and 10+ only in recorded
# loops. Grams must also carry ReasoningLoopWordy real words so pure data
# echoes (#### rows, r2: m labels, 0.091s timings) never dominate the
# count. Word-split text only: CJK reasoning that repeats inside one
# unbroken character run is not seen by this scan.

const
  ReasoningLoopTail* = 3072  ## bytes of reasoning tail one scan sees
  ReasoningLoopGram* = 8     ## tokens per n-gram the scan counts
  ReasoningLoopWordy* = 5    ## gram tokens that must carry a >= 3-letter run
  ReasoningLoopHits* = 10    ## hits for one gram in the tail that mean stuck
  ReasoningLoopStep* = 512   ## bytes of new reasoning between scans
  ReasoningLoopFinish* = "reasoning-loop"
    ## Synthetic finish_reason on a guard-cut stream's assistant message.
    ## Internal like the provider values the turn loop branches on;
    ## stripInternalFields drops it before the wire.

proc loopWordByte(b: uint8): bool {.inline.} =
  (b >= uint8('a') and b <= uint8('z')) or
  (b >= uint8('A') and b <= uint8('Z')) or
  (b >= uint8('0') and b <= uint8('9')) or b >= 0x80

proc normLoopToken(tok: string): tuple[norm: string, wordy: bool] =
  ## Lowercased token with edge punctuation trimmed and digits folded to
  ## `#` (numbers vary between repeats; words do not). `wordy` says the
  ## token carries a real word - an ASCII letter run of at least 3 - so
  ## filler from digit folding and quoting (##, r#=#, #.###s) does not
  ## count toward a gram's wordiness. Non-ASCII bytes are word material
  ## as-is (umlauts, CJK); only ASCII punctuation is ever trimmed.
  var a = 0
  var b = tok.len - 1
  while a <= b and not loopWordByte(cast[uint8](tok[a])): inc a
  while b >= a and not loopWordByte(cast[uint8](tok[b])): dec b
  if a > b: return ("", false)
  var run = 0
  var bestRun = 0
  template endRun() =
    if run > bestRun: bestRun = run
    run = 0
  for i in a .. b:
    let ch = tok[i]
    if ch in '0' .. '9':
      result.norm.add '#'
      endRun()
    elif ch in 'A' .. 'Z':
      result.norm.add char(uint8(ch) + 32'u8)
      inc run
    elif ch in 'a' .. 'z' or ord(ch) >= 128:
      result.norm.add ch
      inc run
    else:
      result.norm.add ch
      endRun()
  endRun()
  result.wordy = bestRun >= 3

proc reasoningLoops*(text: string): bool =
  ## True when the tail of `text` is dominated by one repeated phrase: a
  ## `ReasoningLoopGram`-token n-gram carrying at least `ReasoningLoopWordy`
  ## real words occurs `ReasoningLoopHits` or more times in the last
  ## `ReasoningLoopTail` bytes.
  let tail = if text.len > ReasoningLoopTail:
      text[text.len - ReasoningLoopTail ..^ 1]
    else: text
  var toks: seq[tuple[norm: string, wordy: bool]] = @[]
  for w in tail.splitWhitespace():
    let t = normLoopToken(w)
    if t.norm.len >= 2: toks.add t
  if toks.len < ReasoningLoopGram: return false
  var counts = initCountTable[string]()
  for i in 0 .. toks.len - ReasoningLoopGram:
    var wordy = 0
    for k in i ..< i + ReasoningLoopGram:
      if toks[k].wordy: inc wordy
    if wordy < ReasoningLoopWordy: continue
    var gram = ""
    for k in i ..< i + ReasoningLoopGram:
      if k > i: gram.add ' '
      gram.add toks[k].norm
    counts.inc(gram)
  for c in counts.values:
    if c >= ReasoningLoopHits: return true
  false

proc streamHttp(url: string, headers: seq[(string, string)],
                bodyStr: string, baseLabel: string,
                slurped: var int, suppressXml: bool,
                job: NetJob, codeAssist = false,
                anthropic = false): StreamOutcome =
  debugOut "streamHttp start"
  # Post `bodyStr` to `url` and consume SSE chunks until `[DONE]`. `slurped`
  # accumulates an approximate output-character count so the caller can
  # show a live "↓ Nk" on the spinner; update it inline as chunks arrive.
  # `suppressXml` enables a streaming filter that drops the model's
  # `<tool_call>...</tool_call>` chat-template tags from live output for
  # endpoints that leak them into delta.content (see xmlToolCallsFallback).
  #
  # Side effects (progress, content deltas, reasoning, the final assistant
  # message) are fired as `NetDelta`s into `job` instead of calling the
  # terminal hooks directly. The main thread drains and replays them. This
  # lets the blocking recv loop run on a worker thread while the UI stays
  # responsive.
  let u = try: parseUri(url) except CatchableError as e:
    result.errMsg = "bad url: " & e.msg
    return
  let host = u.hostname
  let plainHttp = u.scheme == "http" and plainHttpHost(host)
  if u.scheme != "https" and not plainHttp:
    result.errMsg = "plain http is only allowed for local/LAN hosts, got: " & host
    return
  let port =
    if u.port.len > 0: Port(parseInt(u.port))
    elif plainHttp: Port(80)
    else: Port(443)
  let pathQuery =
    block:
      var pq = if u.path.len > 0: u.path else: "/"
      if u.query.len > 0: pq.add "?" & u.query
      pq

  var conn: StreamConn
  var resp: StreamResponse
  var attempt = 0
  while true:
    if isInterrupted():
      closeCachedStreamConn()
      result.errMsg = InterruptedByUserMsg
      return
    inc attempt
    try:
      conn = acquireStreamConn(host, port, plainHttp)
    except CatchableError as e:
      result.errMsg = if isInterrupted(): InterruptedByUserMsg
        else: connectFailMsg(endpointLabel(host, port, plainHttp), plainHttp, e)
      return
    conn.setReadTimeoutMs(QuietRecvWakeMs)
    var headStall = StallClock(since: epochTime())
    try:
      conn.sendRequest("POST", pathQuery, host,
                       headers = headers, body = bodyStr)
      fireActivity(job)
      while true:
        try:
          resp = conn.readResponseHead()
          break
        except StreamTimeoutError:
          if isInterrupted() or isNetworkQuiet() or headStall.quietTooLong():
            closeCachedStreamConn()
            break
          # Live silent recv is not a resolver wedge. Activity keeps
          # NetJoinBudgetMs from retiring this worker; StallClock still
          # bounds generation silence. Do not touch the stall clock.
          fireActivity(job)
          continue
      if resp.status == 0 and resp.headers.len == 0:
        if isInterrupted() and not isNetworkQuiet():
          result.errMsg = InterruptedByUserMsg
        else:
          result.errMsg = streamNetworkQuietMsg()
        return
      fireActivity(job)
      break
    except CatchableError as e:
      # Cached conn was stale (server-side keep-alive timeout, etc.) or
      # the fresh connect's first send/head failed. Drop the cache and
      # retry once with a fresh socket; second failure surfaces the
      # error.
      closeCachedStreamConn()
      if attempt >= 2:
        result.errMsg = "request failed: " & e.msg
        return
  result.statusCode = resp.status
  result.retryAfter = resp.headers.getOrDefault("retry-after")

  var accContent = ""
  var accReasoning = ""
  var nextLoopScan = 0         # accReasoning length that arms the next guard scan
  var reasoningLoopCut = false  # the repetition guard ended this stream
  var accReasoningBlocks: seq[JsonNode] = @[]
  var accTools = initOrderedTable[int, JsonNode]()
  var nonSSE: seq[string]
  var contentStarted = false
  var xmlFilter = XmlToolFilter()
  # Completion signals. A clean upstream EOF without either `[DONE]` or a
  # non-empty `finish_reason` means the SSE stream was cut mid-response
  # (server-side keepalive timeout, LB drop, etc.). We need to detect that
  # because Nim's `readLine` returns `false` on graceful FIN and the loop
  # exits without raising — so partial deltas would otherwise be returned
  # as if they were a complete assistant turn, leaving the bullet `· Xs`
  # marker on screen and stranding the user with an unfinished job.
  var sawDone = false
  var sawFinish = false
  var finishReason = ""
  var line = ""
  var streamErr = ""
  # OpenRouter (and other OpenAI-compatible gateways) emit mid-stream
  # provider failures as a regular `data:` chunk carrying a top-level
  # `error` object, with `choices[0].finish_reason` set to "error". The
  # HTTP status stays 200 (headers were already committed), so without
  # explicit detection the error is silently swallowed: finish_reason
  # "error" produces an empty assistant message that the turn loop retries
  # up to 12 times as a bare empty reply, never showing the provider's
  # error message. Capture the error here so it surfaces to the user.
  var sseErrorBody = ""
  var sseErrorCode = 0
  var caState: CodeAssistStreamState
  var anthropicState: AnthropicStreamState
  # Translated chunks queued by the Code Assist / Anthropic paths: one
  # SSE event can fan out to several OpenAI payloads (delta + usage +
  # [DONE]), replayed one per loop iteration.
  var caQueue: seq[string]
  var bodyStall = StallClock(since: epochTime())
  var bodyQuiet = false
  while true:
    # The repetition guard sets its flag deep inside the delta parse (a
    # `break` there would cross the try frame); the top of the loop is the
    # one place that stops the read without consuming another SSE line.
    if reasoningLoopCut: break
    # Drain translated Gemini chunks before reading another SSE line:
    # one event can fan out to several OpenAI payloads.
    var payload = ""
    if caQueue.len > 0:
      payload = caQueue[0]
      caQueue.delete(0)
      bodyStall.touch()
    else:
      var hasLine = false
      try: hasLine = conn.readLine(line)
      except StreamTimeoutError:
        if isInterrupted() or isNetworkQuiet():
          closeCachedStreamConn()
          break
        if bodyStall.quietTooLong():
          # Allowance fired. Do not fall through to the truncation guard:
          # that text does not name the budget that expired.
          bodyQuiet = true
          closeCachedStreamConn()
          break
        # Timeout wake: worker is alive. StallClock, not the join budget,
        # bounds this silence.
        fireActivity(job)
        continue
      except CatchableError as e:
        streamErr = e.msg
        closeCachedStreamConn()
        break
      if not hasLine: break
      fireActivity(job)
      bodyStall.touch()
      if isInterrupted():
        closeCachedStreamConn()
        break
      if line.startsWith("data:"):
        payload = sseFieldValue(line)
        if codeAssist:
          caQueue = translateEvent(caState, payload)
          continue
        if anthropic:
          caQueue = translateAnthropicEvent(anthropicState, payload)
          continue
    if payload.len > 0:
      if payload.strip == "[DONE]":
        sawDone = true
        continue
      let j = try: parseJson(payload)
                 except CatchableError as e:
                   # Empty payload or [DONE]-like comment is benign; anything
                   # else that fails to parse is suspicious (truncated JSON).
                   if payload.strip.len > 0:
                     debugOut "malformed SSE data line: " & e.msg & " — " & payload
                   continue
      # Mid-stream error check (OpenRouter et al.): a top-level `error`
      # object on a `data:` chunk signals a provider failure delivered
      # in-band because the 200 status was already sent. Capture it and
      # stop processing further chunks — the stream is terminated.
      let errNode = j{"error"}
      if errNode != nil and errNode.kind == JObject:
        sseErrorBody = payload
        let codeNode = errNode{"code"}
        if codeNode != nil and codeNode.kind == JInt:
          sseErrorCode = codeNode.getInt
        break
      let choices = j{"choices"}
      if choices != nil and choices.kind == JArray and choices.len > 0:
        let fr = choices[0]{"finish_reason"}
        if fr != nil and fr.kind == JString and fr.getStr.len > 0:
          sawFinish = true
          finishReason = fr.getStr
        let delta = choices[0]{"delta"}
        if delta != nil and delta.kind == JObject:
          # Reasoning chunks arrive on `reasoning_content` (DeepSeek, Qwen,
          # Kimi) or `reasoning` (a few others). Always accumulate so we can
          # echo back on the next turn; only render the ticker when enabled.
          var r = delta{"reasoning_content"}.getStr("")
          if r.len == 0: r = delta{"reasoning"}.getStr("")
          var c = delta{"content"}.getStr("")
          # Anthropic thinking block closed (see anthropic.nim): the
          # exact (thinking, signature) pair for history replay.
          let rblock = delta{"reasoning_block"}
          if rblock != nil and rblock.kind == JObject:
            accReasoningBlocks.add rblock
          # Mistral-native chunked thinking: while the model reasons,
          # delta.content is an array of typed chunks instead of a string
          # ({"type":"thinking","thinking":[{"type":"text","text":..}]},
          # plus a {"type":"text"} chunk on the thinking->answer
          # transition). Fold both into the string paths below.
          let cn = delta{"content"}
          if cn != nil and cn.kind == JArray:
            for chunk in cn:
              case chunk{"type"}.getStr("")
              of "thinking":
                let th = chunk{"thinking"}
                if th != nil and th.kind == JArray:
                  for t in th:
                    r &= t{"text"}.getStr("")
              of "text":
                c &= chunk{"text"}.getStr("")
              else: discard
          if r.len > 0:
            accReasoning &= r
            slurped += r.len
            fireProgress(job, slurped)
            if not contentStarted:
              fireReasoning(job, accReasoning, slurped)
            # Repetition guard: only while the reply is still pure reasoning
            # (nothing visible, no tool call accumulating) - once content or
            # tool deltas exist, cutting would truncate a live reply, and a
            # model that already answered is not the failure mode here.
            if accContent.len == 0 and accTools.len == 0 and
               accReasoning.len >= nextLoopScan:
              nextLoopScan = accReasoning.len + ReasoningLoopStep
              if reasoningLoops(accReasoning):
                closeCachedStreamConn()
                reasoningLoopCut = true
          if c.len > 0:
            accContent &= c
            slurped += c.len
            fireProgress(job, slurped)
            let visible =
              if suppressXml: feed(xmlFilter, c)
              else: c
            if visible.len > 0:
              fireContent(job, visible, slurped)
              contentStarted = true
          let tcDelta = delta{"tool_calls"}
          if tcDelta != nil and tcDelta.kind == JArray:
            for tc in tcDelta:
              let idx = tc{"index"}.getInt(0)
              if idx notin accTools:
                accTools[idx] = %*{
                  "id": "", "type": "function",
                  "function": {"name": "", "arguments": ""}
                }
              accumulateToolCall(accTools[idx], tc)
              # tool args bytes also count as "output" for slurp feel
              let fn = tc{"function"}
              if fn != nil:
                slurped += fn{"arguments"}.getStr("").len
                fireProgress(job, slurped)
      let u = j{"usage"}
      if u != nil and u.kind == JObject:
        result.usage = parseUsage(u)
    elif payload.len == 0 and (line.startsWith("event:") or line.strip.len == 0 or
         line.startsWith(": ")):  # SSE comment
      discard
    elif payload.len == 0:
      nonSSE.add line

  if suppressXml:
    let tail = flushTail(xmlFilter)
    if tail.len > 0:
      fireContent(job, tail, slurped)
      contentStarted = true

  if contentStarted:
    result.streamedLive = true
    fireContentFinished(job, accContent, slurped)
    fireTrimTrailing(job, accContent, slurped)
    fireAfterLive(job, slurped)

  if isNetworkQuiet() or bodyQuiet:
    # Quiet-watch flag, or body StallClock. Surface the streaming allowance
    # that fired; a content delta must not turn this into "stream truncated".
    # `callModel` turns the message into a `NetworkHealthError` and retries.
    closeCachedStreamConn()
    result.errMsg = streamNetworkQuietMsg()
    return
  if isInterrupted():
    if result.assistantMsg == nil:
      result.assistantMsg = buildStreamAssistantMsg(accContent, accReasoning,
        accTools, result.usage, isInterrupted(),
        reasoningBlocks = accReasoningBlocks)
    # Drop the cache: the SIGINT hook / watcher already shut down the
    # fd, so the conn is half-closed. Reusing it on the next turn
    # would fail on first send. The next call will reconnect cleanly.
    closeCachedStreamConn()
    result.errMsg = InterruptedByUserMsg
    return
  if reasoningLoopCut:
    # Cut by the repetition guard. Return the partial reasoning as an empty
    # assistant turn carrying the marker finish_reason - not a transport
    # error (errMsg stays empty, the cached conn is already dropped), so
    # callModel hands the turn loop a branchable message instead of
    # burning network retries on a healthy connection.
    result.finishReason = ReasoningLoopFinish
    result.assistantMsg = buildStreamAssistantMsg(accContent, accReasoning,
      accTools, result.usage, false, ReasoningLoopFinish,
      reasoningBlocks = accReasoningBlocks)
    debugOut &"streamHttp: reasoning-loop cut at {accReasoning.len} chars"
    return
  if streamErr.len > 0:
    result.errMsg = "stream read: " & streamErr &
      (if nonSSE.len > 0: ": " & nonSSE.join("\n") else: "")
    return
  if sseErrorBody.len > 0:
    # A mid-stream error chunk (OpenRouter et al.) terminated the stream.
    # Surface the provider's error message so the user sees why the turn
    # failed, instead of a silent empty-reply retry loop. Promote the
    # error's HTTP code (429, 502, ...) to the effective status so
    # callModel's retry classifier can route it (retryable 5xx/429 vs.
    # terminal 4xx). Drop any partial assistant message: the stream was
    # terminated by an error, not completed.
    closeCachedStreamConn()
    result.errBody = sseErrorBody
    result.statusCode = if sseErrorCode > 0: sseErrorCode else: result.statusCode
    result.errMsg = "api error: " & extractErrorMsg(sseErrorBody)
    result.assistantMsg = nil
    return

  # Truncation guard: 200 OK with partial choice deltas but neither `[DONE]`
  # nor a `finish_reason` means the upstream socket closed before the model
  # was finished. Surface it as a retryable server error rather than handing
  # the caller a half-formed assistant turn (would otherwise show as a lone
  # `· Xs` line with no token bar and no tool_calls, prompting the user as
  # if the model had simply stopped).
  #
  # The guard was disabled in June 2026 because the then-current streamhttp
  # turned zero-length TLS recvs into phantom clean EOFs, so healthy streams
  # tripped it constantly. That transport bug is fixed (streamhttp >= 0.2.0;
  # we now require >= 0.5.0), so the guard is safe again. One refinement
  # since the original: a stream that DID deliver `usage` counts as
  # complete. Some gateways close without `[DONE]`/`finish_reason` after
  # the final usage chunk; billing data is a completion signal the phantom
  # EOF cannot forge.
  let gotAnyDelta = accContent.len > 0 or accTools.len > 0 or
    accReasoning.len > 0
  if result.statusCode == 200 and gotAnyDelta and
      not sawDone and not sawFinish and result.usage.totalTokens == 0:
    closeCachedStreamConn()
    result.errMsg = "stream truncated before completion"
    return

  result.finishReason = finishReason
  # Build assistant message. A stream with usage and/or a finish_reason but
  # no visible content is still a real (if empty) assistant turn: the model
  # may have spent its whole token budget on reasoning (finish_reason
  # "length") or hit a content filter. Build a minimal message carrying the
  # finish_reason so the turn loop can branch on it. Only the case with no
  # content, no usage, and no finish_reason is a transport-level problem
  # surfaced as an error here.
  if result.assistantMsg == nil:
    result.assistantMsg = buildStreamAssistantMsg(accContent, accReasoning,
      accTools, result.usage, isInterrupted(), finishReason,
      reasoningBlocks = accReasoningBlocks)
  if result.assistantMsg == nil:
    # No SSE data at all. Provider may have returned a plain JSON error
    # body. Surface as a retryable transport error so callModel handles it
    # via the network retry block, NOT the empty-content auto-handling mode.
    result.errBody = nonSSE.join("\n")
    result.errMsg = EmptyReplyMsg
  debugOut &"streamHttp end contentStarted={contentStarted} accTools={accTools.len} finishReason={finishReason}"

# ---------- OpenAI Responses API (/responses) ----------
#
# First-party openai profiles use the Responses API instead of chat
# completions. The wire shape differs in three places, all translated
# here so the rest of the pipeline (history, turn loop, tool dispatch)
# still sees chat-style messages:
#   - request: `input` items instead of `messages`, flat tool schemas
#     ({type:"function", name, ...} instead of {function:{...}}),
#     `max_output_tokens` instead of `max_completion_tokens`.
#   - stream: semantic SSE events (`response.output_text.delta`,
#     `response.completed`, ...) instead of `choices[0].delta` chunks.
#   - reply: `output[]` items (message / function_call / reasoning)
#     instead of `choices[0].message`.
# Assistant history is translated to Responses items on the wire
# (function_call / function_call_output); OpenAI drops unknown fields
# like `reasoning_content` on replayed message items.

proc responsesInput*(messages: JsonNode): JsonNode =
  ## Translate the chat-style history into Responses `input` items.
  ## `system` becomes the v1 `developer` role; an assistant message with
  ## `tool_calls` is split into standalone `function_call` items, each
  ## answered (in subsequent history) by the `function_call_output` item
  ## translated from the chat-style role:tool message. `call_id` is the
  ## tool_call id, which OpenAI already issues as `call_...`.
  if messages == nil or messages.kind != JArray: return newJArray()
  result = newJArray()
  for m in messages:
    if m.kind != JObject:
      result.add m
      continue
    case m{"role"}.getStr
    of "system":
      var dev = newJObject()
      for k, v in m.pairs:
        dev[k] = if k == "role": %"developer" else: v
      result.add dev
    of "user":
      # A user message with content-array (text + image_url blocks) becomes
      # Responses input_text / input_image items; string content passes
      # through as-is.
      let c = m{"content"}
      if c != nil and c.kind == JArray:
        var content = newJArray()
        for b in c.getElems:
          if b{"type"}.getStr == "image_url":
            content.add %*{"type": "input_image",
                           "image_url": b{"image_url"}{"url"}.getStr("")}
          else:
            content.add %*{"type": "input_text", "text": b{"text"}.getStr("")}
        result.add %*{"role": "user", "content": content}
      else:
        result.add m
    of "assistant":
      let tcs = m{"tool_calls"}
      if tcs == nil or tcs.kind != JArray or tcs.len == 0:
        result.add m
        continue
      let content = m{"content"}.getStr("")
      if content.len > 0:
        result.add %*{"role": "assistant", "content": content}
      for tc in tcs:
        result.add %*{
          "type": "function_call",
          "call_id": tc{"id"}.getStr(""),
          "name": tc{"function"}{"name"}.getStr(""),
          "arguments": tc{"function"}{"arguments"}.getStr(""),
        }
    of "tool":
      result.add %*{
        "type": "function_call_output",
        "call_id": m{"tool_call_id"}.getStr(""),
        "output": m{"content"}.getStr(""),
      }
    else:
      result.add m

proc responsesTools*(tools: JsonNode): JsonNode =
  ## Flatten chat tool schemas ({type, function:{name, ...}}) into the
  ## Responses shape ({type:"function", name, description, parameters}).
  ## Exported for compact.nim: an aside (`:btw`) must ride the same
  ## flattened roster as the main call or its cache prefix diverges.
  if tools == nil or tools.kind != JArray: return tools
  result = newJArray()
  for t in tools:
    let fn = t{"function"}
    if t.kind != JObject or fn == nil or fn.kind != JObject:
      result.add t
      continue
    var flat = %*{"type": t{"type"}.getStr("function")}
    for k, v in fn.pairs: flat[k] = v
    result.add flat

proc responsesUsage*(u: JsonNode): Usage =
  ## Parses a Responses `usage` object (input/output naming) into the
  ## completions-style `Usage` the rest of the pipeline consumes.
  if u == nil or u.kind != JObject: return
  result.promptTokens = u{"input_tokens"}.getInt(0)
  result.completionTokens = u{"output_tokens"}.getInt(0)
  result.totalTokens = u{"total_tokens"}.getInt(0)
  let inDetails = u{"input_tokens_details"}
  if inDetails != nil and inDetails.kind == JObject:
    result.cachedTokens = inDetails{"cached_tokens"}.getInt(0)
  let outDetails = u{"output_tokens_details"}
  if outDetails != nil and outDetails.kind == JObject:
    result.reasoningTokens = outDetails{"reasoning_tokens"}.getInt(0)

func proModeBase*(p: Profile): string =
  ## Same translation at profile level: only bare-slug first-party
  ## selections need it. The Codex backend serves the pro slugs
  ## natively (chatgpt profiles keep them) and so do the gateways
  ## (prefixed ids keep them).
  if chatgptProfile(p) or '/' in p.model: ""
  else: proModeWire(p.model)

proc buildResponsesBody*(p: Profile, wireMessages: JsonNode,
                           toolsOverride: JsonNode = nil): JsonNode =
  ## Request body for POST /responses. Mirrors the completions body built
  ## in `callModel` (same generation defaults, same tools) with the
  ## Responses field naming. `toolsOverride`, when non-nil, replaces the
  ## profile's advertised roster.
  result = %*{
    "model": tierWireModel(p),
    "input": responsesInput(wireMessages),
    "stream": streamingEnabled,
  }
  # First-party /responses has no gpt-5.6/6 `-pro` model ids, so a bare
  # pro slug ships as the base model plus `reasoning.mode: pro`.
  let proBase = proModeBase(p)
  if proBase != "": result["model"] = %proBase
  let effTools = responsesTools(
    if toolsOverride != nil: toolsOverride else: activeTools(p))
  # An empty effective roster (the toolless goal verifier) omits the
  # fields entirely: sending `"tools": []` needlessly dares strict
  # backends to 400.
  if effTools == nil or effTools.len > 0:
    result["tools"] = effTools
    result["tool_choice"] = %"auto"
  # Prompt-cache affinity (gh #58): OpenAI's prompt cache is sharded and
  # only serves hits when consecutive requests land on the same shard.
  # A stable per-conversation key (the session id) pins that routing —
  # the same mechanism the Codex CLI uses on both of these backends.
  # One-shot calls (no conversation published) omit it: nothing is
  # reused across them anyway.
  if responsesApi(p) and conversationId != "":
    result["prompt_cache_key"] = %conversationId
  let d = knownGoodGeneration(p)
  # The Codex backend rejects `max_output_tokens` outright (400
  # "Unsupported parameter"); first-party codex never sends it.
  # `0` from params still omits; an off-table miss is 8192, not 0.
  let budget = effectiveMaxOutputTokens(p)
  if budget > 0 and not chatgptProfile(p):
    result["max_output_tokens"] = %budget
  # The known-good `gpt` temperature is the completions-era default;
  # gpt-5.x on /responses rejects any temperature but 1, so omit it.
  if p.family != "gpt" and d.temperature >= 0.0:
    result["temperature"] = %d.temperature
  if p.reasoning.len > 0 or proBase != "":
    result["reasoning"] = %*{}
    if p.reasoning.len > 0:
      result["reasoning"]["effort"] = %p.reasoning
    if proBase != "":
      result["reasoning"]["mode"] = %"pro"
  if chatgptProfile(p):
    # The ChatGPT Codex backend (subscription OAuth) only serves this
    # exact shape: SSE-only, no server-side storage, and a top-level
    # `instructions` string (it rejects a system/developer input item as
    # a substitute).
    result["stream"] = %true
    result["store"] = %false
    let input = result["input"]
    var instructions = ""
    if input != nil and input.kind == JArray:
      var kept = newJArray()
      for item in input:
        if instructions == "" and item.kind == JObject and
           item{"role"}.getStr in ["system", "developer"]:
          instructions = item{"content"}.getStr("")
        else:
          kept.add item
      result["input"] = kept
    result["instructions"] =
      %(if instructions == "": "You are a helpful assistant."
        else: instructions)

proc responsesAssistantMsg(r: JsonNode; wasInterrupted: bool): JsonNode =
  ## Build a chat-style assistant message from a completed response's
  ## `output[]` items (message / function_call / reasoning). Tool calls
  ## keep the Responses item id so tool results can be paired; the items
  ## themselves are NOT echoed into history (the chat-shape echo above
  ## suffices), so no `item_reference` input is ever sent. Returns nil
  ## for a genuinely empty output with no status, the same transport
  ## anomaly contract as `buildStreamAssistantMsg`.
  var content = ""
  var toolCalls = newJArray()
  let output = r{"output"}
  if output != nil and output.kind == JArray:
    for item in output:
      if item.kind != JObject: continue
      case item{"type"}.getStr
      of "message":
        let parts = item{"content"}
        if parts != nil and parts.kind == JArray:
          for c in parts:
            if c{"type"}.getStr == "output_text":
              content &= c{"text"}.getStr("")
      of "function_call":
        toolCalls.add %*{
          "id": item{"id"}.getStr(""),
          "type": "function",
          "function": {
            "name": item{"name"}.getStr(""),
            "arguments": item{"arguments"}.getStr(""),
          },
        }
      else: discard  # reasoning items: opaque, not replayed
  let status = r{"status"}.getStr("")
  if content.len == 0 and toolCalls.len == 0 and status.len == 0:
    return nil
  result = %*{"role": "assistant",
              "content": stripLeadingTrailingBlankLines(content)}
  result["reasoning_content"] = %""
  # The turn loop's budget-escalation keys on the completions word
  # "length"; Responses signals the same starvation as status
  # "incomplete" with incomplete_details.reason "max_output_tokens".
  if status == "incomplete":
    if r{"incomplete_details"}{"reason"}.getStr("") == "max_output_tokens":
      result["finish_reason"] = %"length"
    else:
      result["finish_reason"] = %status
  elif status.len > 0 and status != "completed":
    result["finish_reason"] = %status
  if toolCalls.len > 0:
    result["tool_calls"] = toolCalls
  if wasInterrupted:
    result["interrupted"] = %true

proc streamResponses(url: string, headers: seq[(string, string)],
                     bodyStr: string, baseLabel: string,
                     slurped: var int,
                     job: NetJob): StreamOutcome =
  ## POST /responses with `"stream": true` and consume the semantic SSE
  ## event stream until `response.completed`. `event:` lines select the
  ## handler; `data:` payloads are per-event JSON. Tool-call arguments
  ## arrive as `response.function_call_arguments.delta` fragments keyed
  ## by `item_id`; the completed `function_call` items on the final
  ## `response.completed` payload carry name+args in full, so the
  ## accumulator is only a liveness fallback for interrupted streams.
  let u = try: parseUri(url) except CatchableError as e:
    result.errMsg = "bad url: " & e.msg
    return
  let host = u.hostname
  let plainHttp = u.scheme == "http" and plainHttpHost(host)
  if u.scheme != "https" and not plainHttp:
    result.errMsg = "plain http is only allowed for local/LAN hosts, got: " & host
    return
  let port =
    if u.port.len > 0: Port(parseInt(u.port))
    elif plainHttp: Port(80)
    else: Port(443)
  let pathQuery =
    block:
      var pq = if u.path.len > 0: u.path else: "/"
      if u.query.len > 0: pq.add "?" & u.query
      pq

  var conn: StreamConn
  var resp: StreamResponse
  var attempt = 0
  while true:
    if isInterrupted():
      closeCachedStreamConn()
      result.errMsg = InterruptedByUserMsg
      return
    inc attempt
    try:
      conn = acquireStreamConn(host, port, plainHttp)
    except CatchableError as e:
      result.errMsg = if isInterrupted(): InterruptedByUserMsg
        else: connectFailMsg(endpointLabel(host, port, plainHttp), plainHttp, e)
      return
    conn.setReadTimeoutMs(QuietRecvWakeMs)
    var headStall = StallClock(since: epochTime())
    try:
      conn.sendRequest("POST", pathQuery, host,
                       headers = headers, body = bodyStr)
      fireActivity(job)
      while true:
        try:
          resp = conn.readResponseHead()
          break
        except StreamTimeoutError:
          if isInterrupted() or isNetworkQuiet() or headStall.quietTooLong():
            closeCachedStreamConn()
            break
          # Same as streamHttp: a timeout wake is a live recv, not a wedge.
          fireActivity(job)
          continue
      if resp.status == 0 and resp.headers.len == 0:
        if isInterrupted() and not isNetworkQuiet():
          result.errMsg = InterruptedByUserMsg
        else:
          result.errMsg = streamNetworkQuietMsg()
        return
      fireActivity(job)
      break
    except CatchableError as e:
      closeCachedStreamConn()
      if attempt >= 2:
        result.errMsg = "request failed: " & e.msg
        return
  result.statusCode = resp.status
  result.retryAfter = resp.headers.getOrDefault("retry-after")

  var accContent = ""
  var accTools = initOrderedTable[int, JsonNode]()
  var toolIdx = initTable[string, int]()  # item_id -> accTools slot
  var completedResp: JsonNode
  var nonSSE: seq[string]
  var contentStarted = false
  var event = ""
  var sawDone = false
  var line = ""
  var streamErr = ""
  var sseErrorBody = ""
  var bodyStall = StallClock(since: epochTime())
  var bodyQuiet = false
  while true:
    var hasLine = false
    try: hasLine = conn.readLine(line)
    except StreamTimeoutError:
      if isInterrupted() or isNetworkQuiet():
        closeCachedStreamConn()
        break
      if bodyStall.quietTooLong():
        bodyQuiet = true
        closeCachedStreamConn()
        break
      # Timeout wake: worker is alive. StallClock bounds this silence.
      fireActivity(job)
      continue
    except CatchableError as e:
      streamErr = e.msg
      closeCachedStreamConn()
      break
    if not hasLine: break
    fireActivity(job)
    bodyStall.touch()
    if isInterrupted():
      closeCachedStreamConn()
      break
    if line.startsWith("event: "):
      event = line["event: ".len .. ^1].strip
      continue
    if line.strip.len == 0 or line.startsWith(": "):
      continue
    if not line.startsWith("data:"):
      nonSSE.add line
      continue
    let payload = sseFieldValue(line)
    let j = try: parseJson(payload)
              except CatchableError as e:
                if payload.strip.len > 0:
                  debugOut "malformed SSE data line: " & e.msg & " — " & payload
                continue
    let ev =
      if event.len > 0: event
      else: j{"type"}.getStr("")
    event = ""
    case ev
    of "response.output_text.delta":
      let c = j{"delta"}.getStr("")
      if c.len > 0:
        accContent &= c
        slurped += c.len
        fireProgress(job, slurped)
        fireContent(job, c, slurped)
        contentStarted = true
    of "response.output_item.added":
      let item = j{"item"}
      if item != nil and item.kind == JObject and
         item{"type"}.getStr == "function_call":
        let id = item{"id"}.getStr("")
        toolIdx[id] = accTools.len
        accTools[toolIdx[id]] = %*{
          "id": id, "type": "function",
          "function": {"name": item{"name"}.getStr(""),
                       "arguments": ""}
        }
    of "response.function_call_arguments.delta":
      let id = j{"item_id"}.getStr("")
      let d = j{"delta"}.getStr("")
      if id in toolIdx:
        let fn = accTools[toolIdx[id]]{"function"}
        if fn != nil:
          fn["arguments"] = %(fn{"arguments"}.getStr("") & d)
      slurped += d.len
      fireProgress(job, slurped)
    of "response.completed", "response.incomplete":
      sawDone = true
      completedResp = j{"response"}
    of "response.failed":
      sawDone = true
      completedResp = j{"response"}
      sseErrorBody = payload
    of "error":
      sseErrorBody = payload
      sawDone = true
    else: discard  # created / in_progress / output_item.done / ...

  if contentStarted:
    result.streamedLive = true
    fireContentFinished(job, accContent, slurped)
    fireTrimTrailing(job, accContent, slurped)
    fireAfterLive(job, slurped)

  if isNetworkQuiet() or bodyQuiet:
    closeCachedStreamConn()
    result.errMsg = streamNetworkQuietMsg()
    return
  if isInterrupted():
    if completedResp != nil:
      result.assistantMsg = responsesAssistantMsg(completedResp, true)
    if result.assistantMsg == nil:
      result.assistantMsg = buildStreamAssistantMsg(accContent, "",
        accTools, result.usage, true)
    closeCachedStreamConn()
    result.errMsg = InterruptedByUserMsg
    return
  if streamErr.len > 0:
    result.errMsg = "stream read: " & streamErr &
      (if nonSSE.len > 0: ": " & nonSSE.join("\n") else: "")
    return
  if sseErrorBody.len > 0:
    closeCachedStreamConn()
    result.errBody = sseErrorBody
    result.errMsg = "api error: " & extractErrorMsg(sseErrorBody)
    result.assistantMsg = nil
    return
  if completedResp != nil:
    let u2 = completedResp{"usage"}
    if u2 != nil and u2.kind == JObject:
      result.usage = responsesUsage(u2)
    let status = completedResp{"status"}.getStr("")
    result.finishReason = status
    result.assistantMsg = responsesAssistantMsg(completedResp,
                                                isInterrupted())
    let msg = result.assistantMsg
    let hollow = msg != nil and
      msg{"content"}.getStr("").len == 0 and
      msg{"tool_calls"} == nil
    if (msg == nil or hollow) and (accContent.len > 0 or accTools.len > 0):
      # The Codex backend completes with `"output": []` — the reply only
      # ever exists as streamed deltas. Rebuild from the accumulator.
      result.assistantMsg = buildStreamAssistantMsg(accContent, "",
        accTools, result.usage, isInterrupted())
  elif accTools.len > 0 or accContent.len > 0:
    # EOF before response.completed/incomplete: the upstream socket closed
    # mid-response (keepalive timeout, LB drop). Deltas were already
    # accumulated, so without this check the partial reply would be handed
    # back as a complete turn and the user silently dropped to the prompt
    # with half an answer. Surface as a retryable transport error instead
    # (assistantMsg stays nil, so callModel promotes the 200 to a
    # NetworkHealthError and resends after backoff).
    closeCachedStreamConn()
    result.errMsg = "stream truncated before completion"
    return
  if result.assistantMsg == nil:
    result.errBody = nonSSE.join("\n")
    result.errMsg = EmptyReplyMsg
  debugOut &"streamResponses end contentStarted={contentStarted} accTools={accTools.len} status={result.finishReason}"

proc buildBatchAssistantMsg*(message, reasoning: string;
                             toolCalls: JsonNode;
                             finishReason = "";
                             reasoningBlocks: JsonNode = nil): JsonNode =
  ## Build an assistant message from a non-streaming completion's
  ## `choices[0].message`. Mirrors `buildStreamAssistantMsg`'s shape so the
  ## rest of the pipeline (history replay, tool dispatch) sees a uniform
  ## object regardless of transport. Returns nil only when the message is
  ## genuinely empty (no content, no tool_calls, no reasoning) AND has no
  ## finish_reason. The caller treats that as a transport error to surface.
  ## An empty message with a finish_reason (length/content_filter) is NOT
  ## nil so the turn loop can branch on it.
  if message.len == 0 and reasoning.len == 0 and finishReason.len == 0 and
     (toolCalls == nil or toolCalls.kind != JArray or toolCalls.len == 0):
    return nil
  result = %*{"role": "assistant", "content": stripLeadingTrailingBlankLines(message)}
  # Same rationale as buildStreamAssistantMsg: DeepSeek-R1-style models
  # require `reasoning_content` on every assistant message in history.
  result["reasoning_content"] = %reasoning
  if reasoningBlocks != nil and reasoningBlocks.kind == JArray and
     reasoningBlocks.len > 0:
    # Anthropic thinking blocks for tool-loop replay (see
    # buildStreamAssistantMsg).
    result["reasoning_blocks"] = reasoningBlocks
  if toolCalls != nil and toolCalls.kind == JArray and toolCalls.len > 0:
    result["tool_calls"] = toolCalls
  if finishReason.len > 0:
    result["finish_reason"] = %finishReason

proc readFullBody(conn: StreamConn): string =
  ## Drain the response body into a single string. streamhttp's `readLine`
  ## already handles chunked + content-length + until-close decoding, so we
  ## just concatenate every body line until end-of-body. Used by the
  ## non-streaming path where the whole JSON document arrives in one shot.
  var line = ""
  while conn.readLine(line):
    if result.len > 0: result.add "\n"
    result.add line

when httpStub:
  ## Test-only stub for the non-streaming transport. Included here (before
  ## `callHttp`) so `callHttpStub` is in scope at the `callHttp` dispatch
  ## site. Shares this module's scope (`StreamOutcome`,
  ## `buildBatchAssistantMsg`, `parseUsage`, `hookProgress`, etc.) so the
  ## stub returns the same shape the real `callHttp` builds.
  include "../../tests/testdata/stub/http.nim"

proc callHttp(url, key, bodyStr: string; baseLabel: string;
              slurped: var int; codeAssist = false;
              anthropic = false): StreamOutcome =
  ## Non-streaming companion to `streamHttp`. Posts `bodyStr` (which carries
  ## `"stream": false`) and reads the complete JSON completion in one shot —
  ## no SSE, no recv-loop race. Same `StreamConn` cache and stale-conn retry
  ## as `streamHttp` so connection reuse and interrupt behavior are uniform.
  ##
  ## Why this exists: streamhttp's TLS read path occasionally treats a
  ## zero-length `recv` as clean EOF while OpenSSL still has buffered
  ## records, cutting the SSE stream mid-response (empty 200 replies, ticker
  ## dying after a few tokens). The straight request/response path reads the
  ## full body before returning, so it is immune to that race. Streaming
  ## stays the default for live output; this is the reliable fallback when
  ## `:streaming off` is set.
  when httpStub:
    return callHttpStub(url, key, bodyStr, baseLabel, slurped)
  debugOut "callHttp start"
  let u = try: parseUri(url) except CatchableError as e:
    result.errMsg = "bad url: " & e.msg
    return
  let host = u.hostname
  let plainHttp = u.scheme == "http" and plainHttpHost(host)
  if u.scheme != "https" and not plainHttp:
    result.errMsg = "plain http is only allowed for local/LAN hosts, got: " & host
    return
  let port =
    if u.port.len > 0: Port(parseInt(u.port))
    elif plainHttp: Port(80)
    else: Port(443)
  let pathQuery =
    block:
      var pq = if u.path.len > 0: u.path else: "/"
      if u.query.len > 0: pq.add "?" & u.query
      pq

  var conn: StreamConn
  var resp: StreamResponse
  var attempt = 0
  while true:
    if isInterrupted():
      closeCachedStreamConn()
      result.errMsg = InterruptedByUserMsg
      return
    inc attempt
    try:
      conn = acquireStreamConn(host, port, plainHttp)
    except CatchableError as e:
      result.errMsg = if isInterrupted(): InterruptedByUserMsg
        else: connectFailMsg(endpointLabel(host, port, plainHttp), plainHttp, e)
      return
    conn.setReadTimeoutMs(QuietRecvWakeMs)
    try:
      conn.sendRequest("POST", pathQuery, host,
                       headers = requestHeaders(
                         extraHeadersProfile, key, "application/json"),
                       body = bodyStr)
      hookProviderActivity()
      var waitCapHit = false
      let waitStart = getMonoTime()
      while true:
        try:
          resp = conn.readResponseHead()
          break
        except StreamTimeoutError:
          if isInterrupted() or isNetworkQuiet():
            closeCachedStreamConn()
            break
          if nonStreamWaitExpired(waitStart):
            # Silent for the effective non-streaming allowance. Unset is
            # NonStreamTooLongMs; a configured value is not capped at 30
            # min; 0 never reaches this branch. Same retry as a quiet stream.
            closeCachedStreamConn()
            waitCapHit = true
            break
          # A non-streaming reply is silent by design: the provider sends
          # nothing until the whole completion is ready, and reasoning
          # models generate for minutes — far past the quiet watchdog's
          # QuietTooLongMs. Feed the watchdog clock on every wake tick so
          # a healthy slow wait is not killed as a dead link; without this
          # every :streaming off turn on a slow provider died at 45s and
          # retried into the same kill. A genuinely dead conn still
          # surfaces as EOF/IOError; Ctrl-C still interrupts within a tick.
          hookProviderActivity()
          continue
      if resp.status == 0 and resp.headers.len == 0:
        if waitCapHit:
          result.errMsg = nonStreamNetworkQuietMsg()
        elif isInterrupted() and not isNetworkQuiet():
          result.errMsg = InterruptedByUserMsg
        else:
          result.errMsg = nonStreamNetworkQuietMsg()
        return
      hookProviderActivity()
      break
    except CatchableError as e:
      # Same stale-cache recovery as streamHttp: drop and retry once.
      closeCachedStreamConn()
      if attempt >= 2:
        result.errMsg = "request failed: " & e.msg
        return
  result.statusCode = resp.status
  result.retryAfter = resp.headers.getOrDefault("retry-after")

  var body = ""
  var readErr = ""
  var bodyCapHit = false
  let bodyWaitStart = getMonoTime()
  block readLoop:
    while true:
      try:
        body = readFullBody(conn)
        break readLoop
      except StreamTimeoutError:
        if isInterrupted() or isNetworkQuiet():
          closeCachedStreamConn()
          break readLoop
        if nonStreamWaitExpired(bodyWaitStart):
          # Same allowance as the head wait. 0 does not expire.
          closeCachedStreamConn()
          bodyCapHit = true
          break readLoop
        # Same feed as the head wait above: provider silence during a
        # non-streaming generation is expected, not a dead link.
        hookProviderActivity()
        continue
      except CatchableError as e:
        readErr = e.msg
        closeCachedStreamConn()
        break readLoop
  hookProviderActivity()

  if bodyCapHit:
    result.errMsg = nonStreamNetworkQuietMsg()
    return
  if isNetworkQuiet():
    closeCachedStreamConn()
    result.errMsg = nonStreamNetworkQuietMsg()
    return
  if isInterrupted():
    closeCachedStreamConn()
    result.errMsg = InterruptedByUserMsg
    return
  if readErr.len > 0:
    result.errMsg = "response read: " & readErr
    return

  if result.statusCode != 200:
    result.errBody = body
    return

  # Parse the single JSON completion object. The Code Assist and
  # Anthropic wires answer with their native shapes; translate to the
  # OpenAI completion shape first so the rest of this proc is uniform.
  var body2 = body
  if codeAssist:
    let translated = translateResponse(body)
    if translated == nil:
      result.errBody = body
      result.errMsg = "response parse: not a Code Assist response"
      return
    body2 = $translated
  elif anthropic:
    let translated = translateAnthropicResponse(body)
    if translated == nil:
      result.errBody = body
      result.errMsg = "response parse: not an Anthropic message"
      return
    body2 = $translated
  let j = try: parseJson(body2)
           except CatchableError:
             result.errBody = body
             result.errMsg = "response parse: " & getCurrentExceptionMsg()
             return
  if j == nil or j.kind != JObject:
    result.errBody = body
    result.errMsg = "response not a JSON object"
    return
  let choices = j{"choices"}
  if choices == nil or choices.kind != JArray or choices.len == 0:
    # Provider returned 200 with no choices — usually an inline error body
    # (e.g. z.ai's overloaded message can slip through on some paths).
    result.errBody = body
    if j{"error"} != nil:
      result.errMsg = "api error in 200 body"
    return
  # OpenRouter non-streaming provider error: the error is embedded in
  # choices[0].error with finish_reason "error", alongside any partial
  # content. A top-level j{"error"} with choices present can also occur.
  # Surface the error rather than returning a partial/empty assistant turn.
  let choiceErr = choices[0]{"error"}
  let frNode0 = choices[0]{"finish_reason"}
  let frIsError = frNode0 != nil and frNode0.kind == JString and
                  frNode0.getStr == "error"
  if (choiceErr != nil and choiceErr.kind == JObject) or
     (frIsError and j{"error"} != nil):
    let errSrc = if choiceErr != nil and choiceErr.kind == JObject: choiceErr
                 else: j{"error"}
    let codeNode = errSrc{"code"}
    if codeNode != nil and codeNode.kind == JInt:
      result.statusCode = codeNode.getInt
    result.errBody = body
    result.errMsg = "api error: " & extractErrorMsg(body)
    return
  let message = choices[0]{"message"}
  if message == nil or message.kind != JObject:
    result.errBody = body
    result.errMsg = "response missing choices[0].message"
    return
  var content = message{"content"}.getStr("")
  var reasoning = message{"reasoning_content"}.getStr("")
  if reasoning.len == 0: reasoning = message{"reasoning"}.getStr("")
  # Mistral-native chunked content: with reasoning on, message.content is
  # an array of thinking/text chunks instead of a string (same shape the
  # streaming path folds). Without it, content is a plain string.
  let mc = message{"content"}
  if mc != nil and mc.kind == JArray:
    for chunk in mc:
      case chunk{"type"}.getStr("")
      of "thinking":
        let th = chunk{"thinking"}
        if th != nil and th.kind == JArray:
          for t in th:
            reasoning &= t{"text"}.getStr("")
      of "text":
        content &= chunk{"text"}.getStr("")
      else: discard
  var toolCalls =
    if message{"tool_calls"} != nil and message{"tool_calls"}.kind == JArray:
      message{"tool_calls"}
    else: newJArray()
  let frNode = choices[0]{"finish_reason"}
  let finishReason =
    if frNode != nil and frNode.kind == JString and frNode.getStr.len > 0:
      frNode.getStr
    else: ""
  result.finishReason = finishReason
  slurped = content.len + reasoning.len
  hookProgress(baseLabel, slurped)

  result.assistantMsg = buildBatchAssistantMsg(content, reasoning,
    toolCalls, finishReason, message{"reasoning_blocks"})
  if result.assistantMsg == nil:
    # No content, no tool_calls, no reasoning, no finish_reason: a genuine
    # transport anomaly (not a budget-starved empty turn). Surface as a
    # retryable transport error so callModel's network retry block handles
    # it. Empty-with-finish_reason is handled above (non-nil msg).
    result.errBody = body
    result.errMsg = EmptyReplyMsg
    return
  let u2 = j{"usage"}
  if u2 != nil and u2.kind == JObject:
    result.usage = parseUsage(u2)
  debugOut &"callHttp end content={content.len} tools={toolCalls.len} finishReason={finishReason}"

proc callResponses(url, key, bodyStr: string; baseLabel: string;
                   slurped: var int): StreamOutcome =
  ## Non-streaming companion to `streamResponses`. Posts `bodyStr` (which
  ## carries `"stream": false`) and reads the complete response object in
  ## one shot. Same conn-cache and interrupt behavior as `callHttp`.
  debugOut "callResponses start"
  let u = try: parseUri(url) except CatchableError as e:
    result.errMsg = "bad url: " & e.msg
    return
  let host = u.hostname
  let plainHttp = u.scheme == "http" and plainHttpHost(host)
  if u.scheme != "https" and not plainHttp:
    result.errMsg = "plain http is only allowed for local/LAN hosts, got: " & host
    return
  let port =
    if u.port.len > 0: Port(parseInt(u.port))
    elif plainHttp: Port(80)
    else: Port(443)
  let pathQuery =
    block:
      var pq = if u.path.len > 0: u.path else: "/"
      if u.query.len > 0: pq.add "?" & u.query
      pq

  var conn: StreamConn
  var resp: StreamResponse
  var attempt = 0
  while true:
    if isInterrupted():
      closeCachedStreamConn()
      result.errMsg = InterruptedByUserMsg
      return
    inc attempt
    try:
      conn = acquireStreamConn(host, port, plainHttp)
    except CatchableError as e:
      result.errMsg = if isInterrupted(): InterruptedByUserMsg
        else: connectFailMsg(endpointLabel(host, port, plainHttp), plainHttp, e)
      return
    conn.setReadTimeoutMs(QuietRecvWakeMs)
    try:
      conn.sendRequest("POST", pathQuery, host,
                       headers = requestHeaders(
                         extraHeadersProfile, key, "application/json"),
                       body = bodyStr)
      hookProviderActivity()
      var waitCapHit = false
      let waitStart = getMonoTime()
      while true:
        try:
          resp = conn.readResponseHead()
          break
        except StreamTimeoutError:
          if isInterrupted() or isNetworkQuiet():
            closeCachedStreamConn()
            break
          if nonStreamWaitExpired(waitStart):
            # Same effective allowance as callHttp. 0 does not expire.
            closeCachedStreamConn()
            waitCapHit = true
            break
          # Non-streaming silence is expected (see callHttp): feed the
          # quiet watchdog so a long generation is not killed at 45s.
          hookProviderActivity()
          continue
      if resp.status == 0 and resp.headers.len == 0:
        if waitCapHit:
          result.errMsg = nonStreamNetworkQuietMsg()
        elif isInterrupted() and not isNetworkQuiet():
          result.errMsg = InterruptedByUserMsg
        else:
          result.errMsg = nonStreamNetworkQuietMsg()
        return
      hookProviderActivity()
      break
    except CatchableError as e:
      closeCachedStreamConn()
      if attempt >= 2:
        result.errMsg = "request failed: " & e.msg
        return
  result.statusCode = resp.status
  result.retryAfter = resp.headers.getOrDefault("retry-after")

  var body = ""
  var readErr = ""
  var bodyCapHit = false
  let bodyWaitStart = getMonoTime()
  block readLoop:
    while true:
      try:
        body = readFullBody(conn)
        break readLoop
      except StreamTimeoutError:
        if isInterrupted() or isNetworkQuiet():
          closeCachedStreamConn()
          break readLoop
        if nonStreamWaitExpired(bodyWaitStart):
          # Same allowance as the head wait.
          closeCachedStreamConn()
          bodyCapHit = true
          break readLoop
        # Same feed as the head wait above.
        hookProviderActivity()
        continue
      except CatchableError as e:
        readErr = e.msg
        closeCachedStreamConn()
        break readLoop
  hookProviderActivity()

  if bodyCapHit:
    result.errMsg = nonStreamNetworkQuietMsg()
    return
  if isNetworkQuiet():
    closeCachedStreamConn()
    result.errMsg = nonStreamNetworkQuietMsg()
    return
  if isInterrupted():
    closeCachedStreamConn()
    result.errMsg = InterruptedByUserMsg
    return
  if readErr.len > 0:
    result.errMsg = "response read: " & readErr
    return
  if result.statusCode != 200:
    result.errBody = body
    return

  let j = try: parseJson(body)
           except CatchableError:
             result.errBody = body
             result.errMsg = "response parse: " & getCurrentExceptionMsg()
             return
  if j == nil or j.kind != JObject:
    result.errBody = body
    result.errMsg = "response not a JSON object"
    return
  if j{"error"} != nil:
    result.errBody = body
    result.errMsg = "api error: " & extractErrorMsg(body)
    return
  result.finishReason = j{"status"}.getStr("")
  result.assistantMsg = responsesAssistantMsg(j, false)
  if result.assistantMsg == nil:
    result.errBody = body
    result.errMsg = EmptyReplyMsg
    return
  slurped = result.assistantMsg{"content"}.getStr("").len
  hookProgress(baseLabel, slurped)
  let u2 = j{"usage"}
  if u2 != nil and u2.kind == JObject:
    result.usage = responsesUsage(u2)
  debugOut &"callResponses end status={result.finishReason}"

proc stripInternalFields*(messages: JsonNode;
                            keepThinkingFields = false): JsonNode =
  ## Return a wire-safe copy of `messages` with internal bookkeeping fields
  ## removed. `usage` is stored on assistant messages for local replay but
  ## rejected by strict validators (fireworks, glm-5p1, etc.). `finish_reason`
  ## is attached to empty assistant turns so the turn loop can branch on it
  ## but is not a wire field. `interrupted` marks user-cancelled turns.
  ## `agentSent` marks harness-autosend prompts (empty-reply steer, flail
  ## notes) so replay renders them as `»` items; `goalSent` narrows a
  ## goal-mode autosend to the `⚑` marker; `harnessNote` carries the note
  ## a tool result was prefixed with (the `flailNote` spelling is the old
  ## name of the same field); `sandboxNote` carries the re-execution note
  ## a grant painted; none reaches a provider.
  ## Empty assistant `content` is filled with a placeholder: OpenAI-style
  ## validators (xAI, OpenAI, Moonshot) 400 on `role: assistant` with an
  ## empty content string, which is how a thinking-only / length-starved
  ## turn looks after `reasoning_content` is stripped for non-DeepSeek.
  ## `reasoning_blocks` is the Anthropic thinking-block record; only the
  ## Anthropic translation reads it back, so it is stripped unless the
  ## caller keeps it.
  if messages == nil or messages.kind != JArray: return messages
  result = newJArray()
  for m in messages:
    var node = m
    if m.kind == JObject and
       ("usage" in m or "interrupted" in m or "finish_reason" in m or
        "agentSent" in m or "goalSent" in m or "cyberSent" in m or
        "harnessNote" in m or "flailNote" in m or "sandboxNote" in m or
        ("reasoning_blocks" in m and not keepThinkingFields)):
      var clean = newJObject()
      for k, v in m.pairs:
        if k != "usage" and k != "interrupted" and k != "finish_reason" and
           k != "agentSent" and k != "goalSent" and k != "cyberSent" and
           k != "harnessNote" and k != "flailNote" and k != "sandboxNote" and
           (k != "reasoning_blocks" or keepThinkingFields):
          clean[k] = v
      node = clean
    if node.kind == JObject and node{"role"}.getStr == "assistant":
      let tcs = node{"tool_calls"}
      let hasToolCalls = tcs != nil and tcs.kind == JArray and tcs.len > 0
      if not hasToolCalls and node{"content"}.getStr.strip.len == 0:
        if node != m:
          node["content"] = %EmptyReplyMsg
        else:
          var filled = newJObject()
          for k, v in node.pairs:
            filled[k] = v
          filled["content"] = %EmptyReplyMsg
          node = filled
    result.add node

proc ensureReasoningField*(messages: JsonNode) =
  ## DeepSeek-R1 with thinking mode rejects any request whose history
  ## contains an assistant message without a `reasoning_content` field.
  ## Backfill an empty string on every assistant message missing it —
  ## covers sessions persisted before the fix and turns where the model
  ## emitted no reasoning. The field is unknown-but-ignored on other
  ## OpenAI-compatible providers, so this is safe to apply unconditionally.
  if messages == nil or messages.kind != JArray: return
  for m in messages:
    if m.kind != JObject: continue
    if m{"role"}.getStr != "assistant": continue
    if "reasoning_content" notin m:
      m["reasoning_content"] = %""

proc stripThinkBack*(mode: ThinkBackMode, wireMessages: JsonNode) =
  ## Enforce `mode` on the wire copy of the history: delete
  ## `reasoning_content` from assistant messages per the knob. tbNone
  ## strips everywhere (strict validators reject the field); tbCurrentTurn
  ## keeps it only inside the active tool loop, i.e. after the last user
  ## message, so the model sees its own fresh reasoning but old turns
  ## stop costing tokens; tbAllTurns keeps everything (deepseek 400s
  ## without the field, glm/kimi Preserved Thinking reward it).
  ## `wireMessages` must be a mutable copy, not the live history.
  if wireMessages == nil or wireMessages.kind != JArray: return
  if mode == tbAllTurns: return
  var lastUser = -1
  if mode == tbCurrentTurn:
    for i in 0 ..< wireMessages.len:
      if wireMessages[i]{"role"}.getStr == "user":
        lastUser = i
  for i in 0 ..< wireMessages.len:
    let m = wireMessages[i]
    if m.kind != JObject or m{"role"}.getStr != "assistant": continue
    if mode == tbCurrentTurn and i >= lastUser: continue
    if m.contains("reasoning_content"):
      m.delete("reasoning_content")
    if m.contains("reasoning_blocks"):
      m.delete("reasoning_blocks")

proc applyGptOssReasoning(p: Profile, body: JsonNode) =
  body["reasoning_effort"] = %p.reasoning

proc applyGptReasoning(p: Profile, body: JsonNode) =
  ## First-party openai / chatgpt chat-completions knob. The ladder is
  ## per-model (none/minimal/low/medium/high/xhigh/max, see
  ## `knownGoodReasonings`), all passed through as `reasoning_effort`.
  body["reasoning_effort"] = %p.reasoning


proc applyGlmReasoning(p: Profile, body: JsonNode) =
  ## Wire mapping for GLM reasoning. Values are `off`/`on` (4.7/5/5.1) or
  ## `off`/`high`/`max` (5.2). Control surfaces by provider:
  ## - `thinking.type` ("enabled"/"disabled") on z.ai's first-party API
  ##   (provider names `zai` / `zai-coding` / `zaicode`), plus
  ##   `thinking.effort` (`high` default, `max` deeper) on GLM-5.2 only.
  ##   GLM-5.3 replaces both: forced thinking, top-level `reasoning_effort`
  ##   (`low`/`high`/`max`); `thinking.type: disabled` is a hard error and
  ##   `thinking.effort` is silently ignored. GLM-5.4 keeps the 5.3 effort
  ##   ladder but has no true off: `thinking.type: disabled` answers 200
  ##   yet the model still thinks lightly (z.ai maps Claude-Code
  ##   thinking-off to effort low, verified live on the coding endpoint
  ##   2026-11-24), so `off` maps to `reasoning_effort: low`.
  ## - `reasoning_effort` (`high`/`max`) on Together for GLM-5.2; Together
  ##   accepts only those two effort levels and ignores the field on older
  ##   GLM (which think whenever the parameter is absent).
  ## - `reasoning: {effort: ...}` on OpenRouter for GLM-5.2 (and 5.3 /
  ##   omen-alpha); OpenRouter maps `high` to high and `max` to its native
  ##   `xhigh`. The OpenCode zen gateways serve the same models but reject
  ##   the object (`json: unknown field "reasoning"` since their Sep 2026
  ##   validator hardening); they take top-level `reasoning_effort` instead,
  ##   and their GLM line is thinking-only: `reasoning_effort: none` and
  ##   `chat_template_kwargs.enable_thinking: false` are both hard errors,
  ##   so `off` is a silent no-op there (like cerebras).
  ## - Top-level `reasoning_effort` on Mistral's hosting of `zai-glm-5-2`,
  ##   `zai-glm-5-3` and `zai-glm-5-4`: the platform ladder none/minimal/
  ##   low/medium/high/xhigh/max (out-of-ladder values are rejected live).
  ##   `off` maps to `none` on 5.2; 5.3 and 5.4 are forced thinking (the
  ##   ladder stops at low/high/max) so `off` is dropped there; the
  ##   z.ai-native `thinking` object is extra_forbidden on all three.
  ## - `chat_template_kwargs.enable_thinking` (bool) on vLLM stacks (nvidia,
  ##   hetzner); other vLLM GLM providers (nebius, deepinfra, fireworks)
  ##   accept the same knob but always think when it's omitted.
  ## - GLM-5.3 on every remaining hosted stack (baseten, novita, deepinfra,
  ##   fireworks, venice, nanogpt, cheaperinference, ...) gets a top-level
  ##   `reasoning_effort` (`low`/`high`/`max`). 5.3 is forced-thinking: with
  ##   no effort knob the default high/max thinking burns the whole
  ##   max_tokens budget and the turn comes back as an empty `length` reply.
  ## Inert stacks (cerebras) accept nothing and always think, so `off` is
  ## silently a no-op there.
  # GLM-5.2 and up are the GLMs with a graded effort knob (variants "2",
  # "3", "4"); every other GLM is on/off. Variant encodes the minor version
  # digit (4.7 -> "7", 5.1 -> "1", 5.2 -> "2", 5.3 -> "3", 5.4 -> "4").
  # Variant may carry a suffix ("2-free", "3-flash"); compare the leading digit.
  let glm52 = p.family == "glm" and p.version == "5" and p.variant.startsWith("2")
  let glm53 = p.family == "glm" and p.version == "5" and p.variant.startsWith("3")
  let glm54 = p.family == "glm" and p.version == "5" and p.variant.startsWith("4")
  case providerOf(p)
  of "zai", "zai-coding", "zaicode":
    if glm53:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    elif glm54:
      case p.reasoning
      # 5.4 has no true off (disabled still thinks lightly): the cheapest
      # real setting is effort low.
      of "off": body["reasoning_effort"] = %"low"
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    else:
      case p.reasoning
      of "off": body["thinking"] = %*{"type": "disabled"}
      of "on": discard
      of "high": body["thinking"] = %*{"type": "enabled"}
      of "max": body["thinking"] = %*{"type": "enabled", "effort": "max"}
      else: discard
  of "together":
    if glm53:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    elif glm52:
      case p.reasoning
      of "off": body["reasoning"] = %*{"enabled": false}
      of "max": body["reasoning_effort"] = %"max"
      else: body["reasoning_effort"] = %"high"
  of "openrouter":
    if glm53:
      # 5.3 (and omen-alpha, same surface) has no off; OpenRouter
      # normalizes to reasoning.effort passthrough
      case p.reasoning
      of "low", "high", "max": body["reasoning"] = %*{"effort": p.reasoning}
      else: discard
    elif glm52:
      case p.reasoning
      of "off": body["reasoning"] = %*{"enabled": false}
      of "max": body["reasoning"] = %*{"effort": "xhigh"}
      else: body["reasoning"] = %*{"effort": "high"}
  of "opencode", "opencodego":
    # Zen gateways: same models, different validator. The OpenRouter-style
    # `reasoning` object is an unknown field; top-level `reasoning_effort`
    # is the accepted knob, and the GLM line there is thinking-only, so
    # `off` cannot be honored (sent nothing, like cerebras).
    if glm53:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    elif glm54:
      # 5.4 on the zen gateways keeps the 5.3 ladder and, like z.ai,
      # has no true off: effort low is the cheapest real setting.
      case p.reasoning
      of "off": body["reasoning_effort"] = %"low"
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    elif glm52:
      case p.reasoning
      of "off": discard
      of "max": body["reasoning_effort"] = %"max"
      else: body["reasoning_effort"] = %"high"
  of "mistral":
    if glm53 or glm54:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    else:
      case p.reasoning
      of "off": body["reasoning_effort"] = %"none"
      of "low": body["reasoning_effort"] = %"low"
      of "on", "high": body["reasoning_effort"] = %"high"
      of "max": body["reasoning_effort"] = %"max"
      else: discard
  of "nvidia", "hetzner":
    if glm53:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard
    else:
      case p.reasoning
      of "off": body["chat_template_kwargs"] = %*{"enable_thinking": false}
      else: discard
  else:
    # Hosted OpenAI-compatible stacks that don't have a dedicated branch
    # (baseten, novita, deepinfra, fireworks, venice, nanogpt, ...).
    # GLM-5.3 needs the effort knob or thinking starves the output budget.
    if glm53:
      case p.reasoning
      of "low", "high", "max": body["reasoning_effort"] = %p.reasoning
      else: discard

proc applyStreamingOptions*(p: Profile, body: JsonNode) =
  ## Provider-specific additions for SSE fidelity.
  ##
  ## Z.ai's first-party API (provider names `zai`, `zai-coding`, `zaicode`)
  ## gets `tool_stream: true`, which streams tool-call arguments as per-token
  ## deltas. This was disabled for a long time as a workaround for a
  ## streamhttp TLS read bug that truncated the per-token deltas mid-stream;
  ## that bug is fixed in streamhttp >= 0.2.0 (the recv loop drains
  ## OpenSSL's internal buffer before polling), so streamed tool args now
  ## arrive complete. Reasoning/thinking streams live regardless (gated by
  ## `stream:true` + `thinking:enabled`, not `tool_stream`).
  ## Family, not version/variant: a custom name whose curated tags are
  ## still glm must not emit `tool_stream`.
  if p.family == "glm":
    case providerOf(p)
    of "zai", "zai-coding", "zaicode":
      body["tool_stream"] = %true
    else: discard
  # OpenRouter's stealth route drops reasoning deltas from the SSE
  # stream unless include_reasoning is asked for (verified live:
  # content-only chunks without it, reasoning deltas with it; every
  # other openrouter reasoning model streams them unasked).
  if providerOf(p) == "openrouter" and
     p.model.toLowerAscii == "stealth/space-bunny-alpha":
    body["include_reasoning"] = %true

proc applyGenerationDefaults*(p: Profile, body: JsonNode) =
  ## Generation policy on the wire. Temperature is the table value with
  ## any `[params]` override (`knownGoodGeneration`); a miss omits it.
  ## The completion budget is `effectiveMaxOutputTokens`: params if set
  ## (0 still omits), else the curated table, else min(8192, window).
  ## Kimicode, gemini, and ergo still delete a table temperature unless
  ## `[params]` set one — that omission is not a family-behavior switch.
  let d = knownGoodGeneration(p)
  if d.temperature >= 0.0:
    body["temperature"] = %d.temperature
  let budget = effectiveMaxOutputTokens(p)
  if budget > 0:
    body[maxTokensField(p)] = %budget
  # kimicode's coding gateway 400s K2.x requests on any temperature
  # other than 1.0; omit the field so the server default applies.
  # Table rows can't say "omit" per provider (temperature < 0 would
  # silence every route to that model), so special-case here like k3.
  # A user-set [params] temperature survives: overriding the
  # curated behavior is the point of the override.
  if providerOf(p) == "kimicode" and p.params.temperature.isNone and
     body.hasKey("temperature"):
    body.delete("temperature")
  # Gemini 3 deprecates temperature/top_p (the 3.8 migration guide says
  # to strip them; the native wire rejects or ignores them depending on
  # tier). Omit so the model's own sampling applies, unless the user
  # explicitly configured one (same rule as kimicode).
  if p.family == "gemini" and p.params.temperature.isNone and
     body.hasKey("temperature"):
    body.delete("temperature")
  # Amazon ergo on bedrock always reasons and accepts 'temperature'
  # only with the value 1 (live 400: "Invalid value: 0.2"), despite the
  # docs saying no restriction. Omit so the server default applies,
  # unless the user explicitly configured one (same rule as kimicode).
  if p.family == "ergo" and p.params.temperature.isNone and
     body.hasKey("temperature"):
    body.delete("temperature")

proc applyDeepseekReasoning(p: Profile, body: JsonNode) =
  ## DeepSeek's reasoning surface differs by serving stack:
  ## - First-party API (provider `deepseek`, DeepSeek-V4.1-Flash behind
  ##   `deepseek-flash` and DeepSeek-V4-Pro): exposes `thinking.type`
  ##   (disabled/enabled) plus `reasoning_effort` (`low`/`high`/`max`;
  ##   `medium` is a legacy compat alias mapped to `high`, and integer
  ##   efforts 400). Only `thinking.type: disabled` is a true off (0
  ##   reasoning tokens); `reasoning_effort: none` is silently accepted
  ##   but still thinks on chat completions. Temperature is omitted by
  ##   default (DeepSeek ignores it while thinking and owns its sampling;
  ##   an explicit `[params] temperature` override still rides through
  ##   `applyGenerationDefaults`).
  ## - OpenRouter: normalized `reasoning.effort` (`none`/`low`/`medium`/
  ##   `high`/`xhigh`), mapping DeepSeek's `off` -> `none` and `max` ->
  ##   `xhigh`.
  ## - Hosted stacks (deepinfra, novita, nanogpt, nebius, baseten,
  ##   together, relace, neuralwatt, sference, ...): ignore `thinking.type`
  ##   and expose top-level `reasoning_effort`, vLLM-style, where `none`
  ##   is the universally honored 0-reasoning-token off value; `low`/
  ##   `medium`/`high`/`max` pass through.
  case providerOf(p)
  of "deepseek":
    case p.reasoning
    of "off":
      body["thinking"] = %*{"type": "disabled"}
    of "low", "high", "max":
      body["thinking"] = %*{"type": "enabled"}
      body["reasoning_effort"] = %p.reasoning
    of "medium":
      # Legacy saved config value: DeepSeek's compat table aliases medium -> high.
      body["thinking"] = %*{"type": "enabled"}
      body["reasoning_effort"] = %"high"
    else: discard
  of "openrouter":
    case p.reasoning
    of "off":
      body["reasoning"] = %*{"effort": "none"}
    of "max":
      body["reasoning"] = %*{"effort": "xhigh"}
    of "low", "medium", "high":
      body["reasoning"] = %*{"effort": p.reasoning}
    else: discard
  else:
    case p.reasoning
    of "off":
      body["reasoning_effort"] = %"none"
    of "low", "medium", "high", "max":
      body["reasoning_effort"] = %p.reasoning
    else: discard

proc applyMinimaxReasoning(p: Profile, body: JsonNode) =
  ## MiniMax M-series reasoning toggle on the OpenAI-compatible endpoint
  ## (api.minimax.io/v1) and vLLM stacks (nvidia, fireworks, together,
  ## deepinfra, sambanova). The knob is the vLLM-style
  ## `chat_template_kwargs.enable_thinking`:
  ## - M2.x (v2.5, v2.7) is a reasoning-only model: enable_thinking=true
  ##   engages interleaved reasoning, enable_thinking=false cuts it off.
  ## - M3 (frontier) defaults to thinking on; the knob is the same shape
  ##   and works the same way. Anthropic-protocol deployments
  ##   (api.minimax.io/anthropic) also accept
  ##   `thinking.type = "enabled"/"disabled"`, but we only talk to the
  ##   OpenAI-compatible surface, so the vLLM knob is what we send.
  ##
  ## Allowed values are `on` / `off` (set via `:reasoning`). The model
  ## has no graded effort knob on this surface — `low/medium/high` are
  ## rejected by `knownGoodReasonings` for the minimax family and are
  ## only available to unknown models under `--experimental`.
  ##
  ## `reasoning_split = true` (top-level body field) is hardcoded: it
  ## tells the model to return thinking content as a separate
  ## `reasoning_details` block instead of leaking it into the
  ## `content` stream as `<think>...</think>` tags. Without it, the
  ## model's interleaved thinking shows up inline in the visible text
  ## and pollutes both the UI transcript and any text the harness hands
  ## to tools that don't expect it. The split field is also part of
  ## the official Anthropic-compatible format, which the harness
  ## already relies on for the round-trip (the assistant message must
  ## come back with reasoning preserved on history replay).
  ##
  ## M4 (v4) is different: thinking is mandatory and graded. The
  ## OpenAI-compatible surface takes a top-level `reasoning_effort`
  ## low/medium/high/xhigh/max (no `off`/`none`, which 400), OpenRouter
  ## normalizes the same levels to `reasoning.effort`, and
  ## `reasoning_split` is rejected by some hosts (venice), while the
  ## default already returns `reasoning_content`.
  if p.family == "minimax" and p.version == "4":
    if p.reasoning notin ["low", "medium", "high", "xhigh", "max"]:
      return
    if providerOf(p) == "openrouter":
      body["reasoning"] = %*{"effort": p.reasoning}
    else:
      body["reasoning_effort"] = %p.reasoning
    return
  case p.reasoning
  of "off":
    body["chat_template_kwargs"] = %*{"enable_thinking": false}
  of "on":
    body["chat_template_kwargs"] = %*{"enable_thinking": true}
  else: discard
  body["reasoning_split"] = %true

proc applyLongcatReasoning(p: Profile, body: JsonNode) =
  ## LongCat-2.0 toggles reasoning via `thinking.type`, a binary
  ## enabled/disabled flag. The default deploy reasons unconditionally,
  ## so `off` must send `{"type": "disabled"}`; `on` relies on the
  ## server default and sends nothing.
  case p.reasoning
  of "off":
    body["thinking"] = %*{"type": "disabled"}
  of "on": discard
  else: discard

proc applyKimiReasoning(p: Profile, body: JsonNode) =
  ## Kimi K2.x is served on vLLM stacks (nebius, together, deepinfra,
  ## baseten, fireworks) and toggles reasoning via
  ## `chat_template_kwargs.enable_thinking`. Most stacks default to
  ## thinking-on (and nebius always reasons regardless of the flag);
  ## baseten defaults off. `on` sends enable_thinking=true, `off` sends
  ## false (inert on nebius, which can't be turned off).
  ##
  ## K3 and K3.1 always think and grade effort instead: low/high/max
  ## (default max) via top-level `reasoning_effort`, documented on the
  ## platform and taken by the aggregators (verified live on novita,
  ## venice, cheaperinference; openrouter normalizes it). The path is
  ## host-independent, so it also covers first-party, where the K2.6
  ## `thinking.type` toggle does not exist.
  ##
  ## First-party gateways (kimicode's api.kimi.com/coding, moonshot.ai)
  ## are the exception: K2.x there is forced-thinking and 400s on
  ## `chat_template_kwargs`. Send nothing; thinking stays on.
  case p.reasoning
  of "low", "high", "max":
    body["reasoning_effort"] = %p.reasoning
    return
  else: discard
  if providerOf(p) in ["kimicode", "kimi"]: return
  if providerOf(p) == "neuralwatt":
    # Single-knob stack: k3 keeps the graded reasoning_effort ladder
    # and `none` is a true skip there (unlike first-party, where k3
    # always thinks), so off maps to none and on leaves the server
    # default (max on k3).
    if p.reasoning == "off": body["reasoning_effort"] = %"none"
    return
  if providerOf(p) == "sailresearch":
    # Sail serves the K3 / K3.1 Pro ladder as top-level reasoning_effort
    # including `none` (verified live); off maps there rather than to the
    # vLLM chat_template_kwargs switch, which Sail ignores.
    if p.reasoning == "off": body["reasoning_effort"] = %"none"
    return
  case p.reasoning
  of "off":
    body["chat_template_kwargs"] = %*{"enable_thinking": false}
  of "on":
    body["chat_template_kwargs"] = %*{"enable_thinking": true}
  else: discard

proc applyQwenReasoning(p: Profile, body: JsonNode) =
  ## Qwen3.x toggles thinking via the vLLM
  ## `chat_template_kwargs.enable_thinking` boolean, same shape as Kimi.
  ## `on` engages interleaved reasoning, `off` cuts it to a direct
  ## response. Served via aggregator routes (nanogpt) that expose the
  ## same chat-template knob.
  ##
  ## Groq is the exception: it 400s on `chat_template_kwargs` and takes
  ## the top-level `reasoning_effort` string instead, but only the
  ## values `none` (no thinking) and `default` (think) — `low`/`high`
  ## are rejected. `on` maps to `default`, `off` to `none`.
  ##
  ## DashScope (first-party qwen/qwen-cn/qwen-us compatible-mode) also
  ## rejects `chat_template_kwargs`: it takes a top-level
  ## `enable_thinking` boolean instead.
  ##
  ## Qwen4-Max is a graded-reasoning hybrid: DashScope takes a top-level
  ## `reasoning_effort` (low/high/xhigh) alongside `enable_thinking`, and
  ## `enable_thinking=false` cuts thinking entirely. OpenRouter normalizes
  ## the same levels to `reasoning.effort`, and `reasoning.enabled=false`
  ## turns it off. Every other host (fireworks, together, deepinfra,
  ## novita, venice, cheaperinference, the gateways) takes only the
  ## top-level `reasoning_effort`; `none` is the off level there, and a
  ## top-level `enable_thinking` is rejected by several of them.
  if p.family == "qwen" and p.version == "4":
    if p.reasoning == "": return
    if providerOf(p) == "openrouter":
      if p.reasoning == "off":
        body["reasoning"] = %*{"enabled": false}
      else:
        body["reasoning"] = %*{"enabled": true, "effort": p.reasoning}
    elif providerOf(p) in ["qwen", "qwen-cn", "qwen-us"]:
      if p.reasoning == "off":
        body["enable_thinking"] = %false
      else:
        body["enable_thinking"] = %true
        body["reasoning_effort"] = %p.reasoning
    else:
      let effort = if p.reasoning == "off": "none" else: p.reasoning
      body["reasoning_effort"] = %effort
    return
  if providerOf(p) in ["qwen", "qwen-cn", "qwen-us"]:
    case p.reasoning
    of "off": body["enable_thinking"] = %false
    of "on": body["enable_thinking"] = %true
    else: discard
    return
  if providerOf(p) == "groq":
    case p.reasoning
    of "off": body["reasoning_effort"] = %"none"
    of "on": body["reasoning_effort"] = %"default"
    else: discard
    return
  if providerOf(p) == "neuralwatt":
    # One graded knob for every hosted family: off skips the reasoning
    # phase entirely (reasoning_effort none), on and the graded levels
    # pass through with per-model aliasing (qwen3.8 maps high onto its
    # native xhigh, qwen3.6 has only high).
    case p.reasoning
    of "off": body["reasoning_effort"] = %"none"
    of "on": body["reasoning_effort"] = %"high"
    else: body["reasoning_effort"] = %p.reasoning
    return
  case p.reasoning
  of "off":
    body["chat_template_kwargs"] = %*{"enable_thinking": false}
  of "on":
    body["chat_template_kwargs"] = %*{"enable_thinking": true}
  else: discard

proc applyHy3Reasoning(p: Profile, body: JsonNode) =
  ## Hy3 (Tencent Hunyuan v3) carries a graded effort knob, not a binary
  ## switch. Values are `no_think` (default direct response), `low`, and
  ## `high`, driven by `:reasoning`. Two wire surfaces:
  ## - vLLM stacks (novita, nvidia, ...): `chat_template_kwargs` with the
  ##   `reasoning_effort` key, matching Hy3's own chat template
  ##   (`reasoning_effort not in ['high', 'low', 'no_think']` raises).
  ## - OpenRouter: normalized `reasoning.effort` (same three levels).
  ## Hy4 (v4) reuses this surface but its template accepts only `high`
  ## (default) and `no_think`; the level set is gated in
  ## `knownGoodReasonings`. Empty `p.reasoning` means "no wire param" —
  ## the server default (`no_think`) applies, which is the intended
  ## cheap path. Hy4's off level differs by host: OpenRouter takes
  ## `reasoning.enabled=false` (`no_think` is not a valid effort there),
  ## the vLLM and gateway surfaces take top-level `reasoning_effort`
  ## with `none` for no_think (verified on novita, together,
  ## cheaperinference, fireworks, deepinfra and venice), and Tencent's
  ## first-party TokenHub takes the same top-level `reasoning_effort`
  ## but spells the off level `no_think` (docs, and live on the preview
  ## build: `no_think` there returns no `reasoning_content`, while the
  ## vLLM-style `chat_template_kwargs` the platform ignores still
  ## thinks).
  if p.reasoning == "": return
  if p.family == "hy" and p.version == "4":
    case providerOf(p)
    of "openrouter":
      if p.reasoning == "no_think":
        body["reasoning"] = %*{"enabled": false}
      else:
        body["reasoning"] = %*{"effort": p.reasoning}
    of "tencent":
      body["reasoning_effort"] = %p.reasoning
    else:
      let effort = if p.reasoning == "no_think": "none" else: p.reasoning
      body["reasoning_effort"] = %effort
    return
  case providerOf(p)
  of "openrouter":
    body["reasoning"] = %*{"effort": p.reasoning}
  of "tencent":
    # TokenHub reads the depth knob top-level; it drops unknown
    # chat-template kwargs, so the vLLM shape never landed here.
    body["reasoning_effort"] = %p.reasoning
  else:
    body["chat_template_kwargs"] = %*{"reasoning_effort": p.reasoning}

proc applyMistralReasoning(p: Profile, body: JsonNode) =
  ## Mistral reasoning is a top-level `reasoning_effort`: Medium 3.5 and
  ## Large 4 accept exactly "none" and "high" (422 on anything else),
  ## while Mistral 5 Flash/Nano always reason on low/high/max and 400
  ## on none, so out-of-ladder values are dropped for them. First-party
  ## (api.mistral.ai) takes the field directly; OpenRouter rides the
  ## normalized `reasoning.effort`. Empty `p.reasoning` means "no wire
  ## param" and the server default applies.
  if p.reasoning == "": return
  let mistral5 = p.family == "mistral" and
    (p.version == "5" or "mistral-5" in p.model.toLowerAscii)
  if mistral5 and p.reasoning notin ["low", "high", "max"]: return
  case providerOf(p)
  of "openrouter":
    body["reasoning"] = %*{"effort": p.reasoning}
  else:
    body["reasoning_effort"] = %p.reasoning

proc applyInklingReasoning(p: Profile, body: JsonNode) =
  ## Thinking Machines Inkling exposes a level-based reasoning effort on
  ## the OpenAI-compatible surface: `reasoning_effort` (low/medium/high),
  ## same shape as gpt-oss. Reasoning traces stream back on
  ## `reasoning_content` (parsed generically, DeepSeek-style). On-demand /
  ## serverless deployments on Baseten and Fireworks, and the Together
  ## serverless endpoint, all accept this field.
  body["reasoning_effort"] = %p.reasoning

proc applyMimoReasoning(p: Profile, body: JsonNode) =
  ## Xiaomi MiMo-V2.5-Pro reasoning toggle. Binary on/off, three wire
  ## surfaces:
  ## - First-party API (provider `xiaomi`): `thinking.type`
  ##   ("enabled"/"disabled"). Default is enabled; `off` sends
  ##   `disabled`, `on` sends `enabled`. In thinking mode the server
  ##   forces temperature=1.0 / top_p=0.95 regardless of what we send, so
  ##   we don't fight it. Reasoning streams back on `reasoning_content`
  ##   (parsed generically, DeepSeek-style).
  ## - vLLM stacks: `chat_template_kwargs.enable_thinking` (bool), same
  ##   shape as Kimi/MiniMax/Qwen. Omitting the kwarg defaults to
  ##   thinking-on; `off` sends false.
  ## - OpenRouter: normalized `reasoning.effort` — but MiMo's native knob
  ##   is binary, so we map `on`->`high` and `off`->`disabled` via
  ##   `reasoning: {enabled: bool}` (the OpenRouter thinking-toggle shape,
  ##   same as Laguna/GLM-5.2-off).
  case providerOf(p)
  of "xiaomi":
    case p.reasoning
    of "off": body["thinking"] = %*{"type": "disabled"}
    of "on": body["thinking"] = %*{"type": "enabled"}
    else: discard
  of "openrouter":
    case p.reasoning
    of "off": body["reasoning"] = %*{"enabled": false}
    of "on": body["reasoning"] = %*{"enabled": true}
    else: discard
  of "neuralwatt":
    # One knob: reasoning_effort none is a true skip, high is mimo's
    # only reasoning depth there (their aliasing folds max onto it).
    case p.reasoning
    of "off": body["reasoning_effort"] = %"none"
    of "on": body["reasoning_effort"] = %"high"
    else: discard
  else:
    # vLLM stacks (and any other OpenAI-compatible host): the
    # chat_template_kwargs.enable_thinking boolean. Default is on; only
    # send the kwarg when explicitly disabling.
    case p.reasoning
    of "off": body["chat_template_kwargs"] = %*{"enable_thinking": false}
    else: discard

proc applyKolibriReasoning(p: Profile, body: JsonNode) =
  ## Kolibri (Aleph Alpha, self-served on vLLM via the
  ## aleph-alpha-inference plugin) exposes its reasoning knob through the
  ## chat template, not a top-level field: `chat_template_kwargs` carries
  ## `reasoning_effort` ("low"/"medium"/"high") or `enable_thinking:
  ## false` for a true off (the kolibri1 reasoning parser reads the same
  ## switch, so the reply's reasoning/content split follows). Thinking is
  ## on by default when the kwargs are omitted.
  ##
  ## Tesseracted's hosted gateway fronts the same stack but normalizes
  ## the knob: top-level `reasoning_effort` that also takes "none" for
  ## a true off (their API docs), no chat_template_kwargs documented.
  case providerOf(p)
  of "tesseracted":
    case p.reasoning
    of "off": body["reasoning_effort"] = %"none"
    of "low", "medium", "high": body["reasoning_effort"] = %p.reasoning
    else: discard
  else:
    case p.reasoning
    of "off":
      body["chat_template_kwargs"] = %*{"enable_thinking": false}
    of "low", "medium", "high":
      body["chat_template_kwargs"] = %*{"reasoning_effort": p.reasoning}
    else: discard

proc applyMuseReasoning(p: Profile, body: JsonNode) =
  ## Meta's Muse line takes the OpenAI top-level `reasoning_effort` on
  ## Chat Completions: minimal/low/medium/high/xhigh/max. "none" is a
  ## 400 on Meta's own API and on OpenRouter, so those two drop it (a
  ## stale level sends nothing, as before); the hosted gateways that
  ## accept and honor it (cheaperinference, together, deepinfra — see
  ## knownGoodReasonings) send it through. Reasoning is private and
  ## never returned, so there is nothing to replay (knownGoodThinkBack
  ## stays tbNone).
  case p.reasoning
  of "none":
    if providerOf(p) in ["cheaperinference", "together", "deepinfra"]:
      body["reasoning_effort"] = %"none"
  of "minimal", "low", "medium", "high", "xhigh", "max":
    body["reasoning_effort"] = %p.reasoning
  else: discard

proc applyLagunaReasoning(p: Profile, body: JsonNode) =
  ## Laguna models (S 2.1, XS 2.1, M.1) toggle reasoning via
  ## the OpenAI-compatible `reasoning: {enabled: bool}` field, the same
  ## shape used by OpenRouter for thinking-enabled models. Reasoning is
  ## on by default; `off` sends `enabled: false`, `on` sends
  ## `enabled: true`. The model returns thinking content on the
  ## `reasoning_content` field (parsed generically, DeepSeek-style).
  case p.reasoning
  of "off": body["reasoning"] = %*{"enabled": false}
  of "on": body["reasoning"] = %*{"enabled": true}
  else: discard

proc applyGrokReasoning(p: Profile, body: JsonNode) =
  ## xAI Grok reasoning surface on the OpenAI-compatible /v1/chat/completions
  ## endpoint. The knob is the top-level `reasoning_effort` string
  ## (low/medium/high), same shape as gpt-oss. Reasoning streams back on
  ## `reasoning_content` (parsed generically, DeepSeek-style).
  ##
  ## Model-specific behavior:
  ## - grok-4.7, grok-4.6: reasoning_effort low/medium/high (default)/xhigh.
  ##   Reasoning cannot be disabled. Known-good default is "high".
  ## - grok-4.5: reasoning_effort low/medium/high (default high). Reasoning
  ##   cannot be disabled — there is no "off". We never send an empty/off
  ##   value; the known-good combos default to "high".
  ## - grok-4.3: reasoning_effort none/low/medium/high (default low). Accepts
  ##   "none" to disable, but 3code's level set is low/medium/high only.
  ## - grok-4.20: reasoning can be enabled/disabled via
  ##   `reasoning: {enabled: bool}` plus reasoning_effort low/medium/high/
  ##   xhigh. "off" maps to enabled:false; the level values map to
  ##   reasoning_effort.
  ## - grok-build-0.1: reasoning model, accepts reasoning_effort.
  ##
  ## OpenRouter normalizes the same `reasoning_effort` field for xAI models.
  if p.reasoning == "": return
  let is420 = p.family == "grok" and p.version == "4" and p.variant.startsWith("20")
  if is420 and p.reasoning == "off":
    body["reasoning"] = %*{"enabled": false}
  else:
    body["reasoning_effort"] = %p.reasoning

proc applyGeminiReasoning(p: Profile, body: JsonNode) =
  ## Gemini thinking on the native generateContent wire. `reasoning_effort`
  ## maps 1:1 onto `generationConfig.thinkingConfig.thinkingLevel`:
  ## minimal/low/medium/high (2.5 models map to thinking_budget instead).
  ## Thinking cannot be disabled on Gemini 3 (no off/none); 3.8 Flash
  ## additionally rejects `minimal`, and the 4 family has no `minimal`
  ## level at all (3code simply does not offer it). 4 Neon/Hydrogen add
  ## `xhigh` above high (Carbon/Argon stop at high; the offered ladder is
  ## per-variant in knownGoodReasonings). Thought summaries stay off
  ## (include_thoughts unset): the raw thoughts aren't exposed, and the
  ## summary would double the stream.
  case p.reasoning
  of "minimal", "low", "medium", "high", "xhigh":
    body["reasoning_effort"] = %p.reasoning
  else: discard

proc applyLingReasoning(p: Profile, body: JsonNode) =
  ## Ling (InclusionAI Ling-3.0-flash) toggles reasoning via a textual
  ## directive in the system message — `detailed thinking on` /
  ## `detailed thinking off` — not a body field (the chat template scans
  ## the system content for the phrase, defaulting to off). The directive
  ## is baked into LingPreamble as `detailed thinking off`; this proc
  ## rewrites it to match the active `:reasoning` level. Tool calls follow
  ## the DeepSeek tool-call block format (no xmlToolCalls recovery needed
  ## on OpenRouter-normalized routes).
  let target = if p.reasoning == "off": "detailed thinking off"
               else: "detailed thinking on"
  if body{"messages"}.kind == JArray and body{"messages"}.len > 0:
    var sys = body["messages"][0]
    if sys{"role"}.getStr == "system":
      var content = sys{"content"}.getStr
      if "detailed thinking off" in content:
        content = content.replace("detailed thinking off", target)
      elif "detailed thinking on" in content:
        content = content.replace("detailed thinking on", target)
      sys["content"] = %content

proc applyOxAlphaReasoning(p: Profile, body: JsonNode) =
  ## 0xalpha (stealth preview): reasoning is always on; the graded knob
  ## is low/high/max via `reasoning: {effort}` on openrouter and both
  ## opencode gateways (same normalization as GLM-5.3 on those routes).
  case p.reasoning
  of "low", "high", "max": body["reasoning"] = %*{"effort": p.reasoning}
  else: discard

proc applyNemotronReasoning(p: Profile, body: JsonNode) =
  ## Nemotron 3 (NVIDIA): thinking toggle via the vLLM chat-template
  ## bool on NIM and Zen-hosted routes, same shape as kimi/qwen.
  case p.reasoning
  of "off":
    body["chat_template_kwargs"] = %*{"enable_thinking": false}
  of "on":
    body["chat_template_kwargs"] = %*{"enable_thinking": true}
  else: discard

proc applyErgoReasoning(p: Profile, body: JsonNode) =
  ## Amazon Ergo on Bedrock's OpenAI-compatible endpoint: top-level
  ## `reasoning_effort`, thinking always on (`none`/`off` 400), so only
  ## the graded levels pass through and anything else sends nothing.
  if p.reasoning in ["low", "medium", "high", "xhigh", "max"]:
    body["reasoning_effort"] = %p.reasoning

proc applyClaudeReasoning(p: Profile, body: JsonNode) =
  ## The OpenAI-shaped body is only an intermediate for the claude
  ## family; anthropicBody reads `reasoning_effort` and maps it onto
  ## the model's thinking surface (adaptive + effort, or the legacy
  ## budget mode on 4.5-and-earlier; see anthropic.nim).
  body["reasoning_effort"] = %p.reasoning

proc applyReasoning*(p: Profile, body: JsonNode) =
  ## Per-family wire mapping for `Profile.reasoning`. Adding a new
  ## family means: (1) set `reasoning` in the known-good combo table,
  ## (2) write an `applyXReasoning` proc, (3) add a case branch.
  case p.family
  of "laguna": applyLagunaReasoning(p, body)
  of "muse": applyMuseReasoning(p, body)
  of "kolibri": applyKolibriReasoning(p, body)
  of "gpt-oss": applyGptOssReasoning(p, body)
  of "gpt": applyGptReasoning(p, body)
  of "glm": applyGlmReasoning(p, body)
  of "deepseek": applyDeepseekReasoning(p, body)
  of "minimax": applyMinimaxReasoning(p, body)
  of "kimi": applyKimiReasoning(p, body)
  of "ling": applyLingReasoning(p, body)
  of "qwen": applyQwenReasoning(p, body)
  of "longcat": applyLongcatReasoning(p, body)
  of "hy": applyHy3Reasoning(p, body)
  of "inkling": applyInklingReasoning(p, body)
  of "grok": applyGrokReasoning(p, body)
  of "gemini": applyGeminiReasoning(p, body)
  of "mimo": applyMimoReasoning(p, body)
  of "0xalpha": applyOxAlphaReasoning(p, body)
  of "nemotron": applyNemotronReasoning(p, body)
  of "ergo": applyErgoReasoning(p, body)
  of "mistral": applyMistralReasoning(p, body)
  of "claude": applyClaudeReasoning(p, body)
  # Custom names (`local-coding`) and unknown families stay a no-op.
  # Do not route this through `behaviorFamily`: glm `version`/`variant`
  # tags survive a family override and must not emit thinking fields,
  # and an unknown family must not grow a wire format just because
  # `other` later gets one.
  else: discard

proc applyTier*(p: Profile, body: JsonNode) =
  ## Wire mapping for `Profile.tier` on the OpenAI-shaped body: the
  ## field-tier providers take `service_tier` (sailresearch asap/balanced/
  ## flex, fireworks priority/spot). Model-id tiers are not this proc's
  ## business: `tierWireModel` swaps the `model` field instead.
  if p.tier == "": return
  let st = knownGoodTierServiceTier(providerOf(p), p.model, p.tier)
  if st != "": body["service_tier"] = %st

proc applyThinkBack*(p: Profile, body: JsonNode) =
  ## Explicit per-provider knob for reasoning replay (`knownGoodThinkBack`).
  ## The history side of the decision lives in callModel: think-back pairs
  ## keep `reasoning_content` on replayed assistant messages, the rest
  ## strip it. These fields make the opt-in explicit instead of relying on
  ## each provider's silent default, which can differ per endpoint
  ## (z.ai: preserved thinking is on by default on the Coding Plan and off
  ## on the standard API; Kimi k2.6 keeps nothing unless `thinking.keep`
  ## is set; k3/k2.7-code always keep).
  if knownGoodThinkBack(p) == tbNone: return
  case providerOf(p)
  of "zai", "zai-coding", "zaicode":
    # GLM Preserved Thinking: only honored when the full unmodified
    # reasoning blocks come back in order; `clear_thinking: false` turns
    # it on for the standard API (the Coding Plan endpoint has it on by
    # default; sending it anyway is accepted). tbCurrentTurn sends
    # nothing: interleaved thinking with tool results is the default
    # when thinking is enabled, and clear_thinking: false would commit
    # us to replaying cross-turn reasoning too.
    if knownGoodThinkBack(p) == tbCurrentTurn: return
    body["clear_thinking"] = %false
  of "kimi", "kimicode", "moonshot", "moonshot-cn":
    # Kimi k2.6 ignores historical reasoning unless `keep` is "all".
    # k3/k2.7-code always keep, and the field is inert there.
    # tbCurrentTurn omits `keep`: the k2.6 default ignores historical
    # reasoning but retains current-turn tool-loop reasoning server-side.
    var thinking = body{"thinking"}
    if thinking == nil or thinking.kind != JObject:
      thinking = %*{"type": "enabled"}
      body["thinking"] = thinking
    if knownGoodThinkBack(p) == tbAllTurns:
      thinking["keep"] = %"all"
  else: discard

# ---------- network worker thread (Tier 2) ----------
#
# `streamHttp` fires deltas into a `NetJob` instead of calling hooks. The
# worker runs `streamHttp`; the main thread drains and replays the deltas
# through the (unchanged) hook layer on a ~50ms cadence, keeping the UI
# responsive while the blocking recv loop runs off-thread.
#
# Ownership. The job and the worker args are MAIN-ALLOCATED heap blocks
# (`create`), never stack vars: a worker wedged in an unbounded system
# resolver call can outlive its caller, and the old stack-backed design
# let it write through expired pointers (SIGSEGV / ASAN
# stack-use-after-return). A caller either joins the worker and frees the
# blocks itself, or hands them to `retiredNetJobs` where a later main-
# thread reaper pass joins the worker and frees them. Every block is
# therefore freed exactly once, on main, only after `workerDone` says the
# worker made its final access. The worker reads `args` (strings included)
# without touching refcounts; `netthread`'s byte-copy + reap handshake
# rules keep every allocation freed on its allocating thread.
#
# Worker-visible globals are single-owner too: the connection cache is a
# threadvar (see the cache block above), so a retiring worker can neither
# reuse nor free a later call's conn, and request headers are snapshotted
# into `args` on the calling thread instead of being resolved from
# `extraHeadersProfile`/`conversationId` at send time by a possibly-
# abandoned worker.

const NetWorkerPollMs = 50

const NetJoinBudgetMs* {.intdefine.} = ConnectTimeoutMs + QuietTooLongMs + 5_000
  ## Caller-side budget for a worker that produces no activity, and the
  ## post-interrupt / post-quiet join wait. Every worker syscall is
  ## bounded (connect by `ConnectTimeoutMs`, recv by `QuietRecvWakeMs`,
  ## TLS handshake internally), so no activity within this budget means
  ## the one unbounded op: a first-time getAddrInfo resolver call.
  ## A live silent recv is not that wedge — streaming timeout wakes
  ## fire activity, and generation silence is the effective allowance.
  ## Do not redefine this as that allowance: Ctrl-C must not wait out a
  ## multi-hour or unlimited silence. An `intdefine` so tests can shrink it.

const NetReapPassBudgetMs* {.intdefine.} = 250
  ## Per reaper pass, how long to wait for the oldest retired job that has
  ## not yet published. Retired workers whose syscalls eventually complete
  ## publish within milliseconds and are joined on the spot; a resolver-
  ## wedged worker stays retired and costs this one bounded wait per call
  ## until its resolver (or a quiet/interrupt fd shutdown) lets it finish.

const MaxRetiredNetJobs = 8
  ## Refuse to start a new worker once this many retired jobs are still
  ## unjoinable, so overlapping wedged retries cannot accumulate without
  ## bound. Rides the retryable transport-error path (see callModel).

when defined(netWorkerTestHooks):
  ## Test-only worker gate, compiled out of production builds entirely.
  ## A test parks the worker here to model the one uninterruptible op
  ## (a blocking system resolver/connect with no fd published yet) and
  ## releases it after the caller completed, exposing lifetime bugs in
  ## the job/args handoff.
  var netWorkerGate*: proc () {.gcsafe.}

type
  NetWorkerArgs = object
    job: NetJob
    url: string
    headers: seq[(string, string)]
      ## Snapshotted on the calling thread (profile, bearer, conversation
      ## routing). A retired worker must not read turn globals at send
      ## time: they may already describe the NEXT call.
    bodyStr: string
    baseLabel: string
    suppressXml: bool
    responses: bool  # POST /responses instead of /chat/completions
    codeAssist: bool  # Google Code Assist wire (translate Gemini SSE)
    anthropic: bool  # Anthropic Messages wire (translate /messages SSE)
    interruptedPtr: ptr Atomic[bool]

type
  RetiredNetJob = object
    job: NetJob
    args: ptr NetWorkerArgs
    thread: ptr Thread[ptr NetWorkerArgs]
      ## Heap-allocated handle: a `Thread` cannot be copied, so the
      ## retirement registry stores the single owner pointer instead.
    retiredAt: float

var retiredNetJobs {.threadvar.}: seq[RetiredNetJob]
  ## Jobs whose caller could not (or chose not to) join their worker.
  ## Per-calling-thread: each owning thread allocates, retires, and reaps
  ## only its own jobs (preserving ORC same-thread allocation/free).
var netJobsAlive {.threadvar.}: int
  ## Main-thread counter of allocated-but-not-freed jobs; the lifecycle
  ## repeat checks assert it returns to zero.

proc netRetiredJobs*(): int = retiredNetJobs.len
  ## Narrow lifecycle introspection: retired-but-unjoined jobs.

proc netJobsLive*(): int = netJobsAlive
  ## Narrow lifecycle introspection: allocated-but-not-freed jobs. Zero
  ## after every normal completion, cancellation, timeout, and raising
  ## callback has converged on teardown.

proc newNetJob(): NetJob =
  ## Main thread only. The heap block's lifetime encloses the worker's
  ## run whichever thread ends up joining it.
  result = create(NetJobState)
  result.lock.initLock()
  inc netJobsAlive

proc freeNetJob(job: NetJob) =
  ## Main thread only, and only after `workerDone(job)`: the worker then
  ## holds no GC'd content in the job, so the destructor calls here free
  ## nothing on a foreign thread (netthread's ORC law). Runs exactly once
  ## per job: every caller either joins and frees or retires, never both.
  job.lock.deinitLock()
  reset(job[])
  dealloc(job)
  dec netJobsAlive

proc freeNetWorkerArgs(args: ptr NetWorkerArgs) =
  ## Main thread only, after the worker exited. The strings were allocated
  ## on main; the worker only ever read them.
  reset(args[])
  dealloc(args)

proc joinNetWorker(job: NetJob; args: ptr NetWorkerArgs;
                   t: ptr Thread[ptr NetWorkerArgs]) =
  ## Caller-side finish: hand the worker its reap release, wait (bounded)
  ## for it to make its final job access, join, and free the blocks and
  ## the thread handle here on the allocating thread. Main thread only;
  ## no lock held while joining.
  reap(job)
  if t[].running():
    var waited = 0
    while not workerDone(job) and waited < NetReapWaitMs:
      sleep(1)
      inc waited
  joinThread(t[])
  freeNetJob(job)
  freeNetWorkerArgs(args)
  dealloc(t)

proc finishRetired(idx: int) =
  ## Reaper-side finish for `retiredNetJobs[idx]`: protocol copies (the
  ## worker frees its own allocations only after reap, so drain+copy must
  ## precede it), then join and free. The copies are discarded: the job's
  ## caller is gone. Indexes into the registry instead of copying the
  ## entry: `Thread` handles cannot be copied out of a container.
  let job = retiredNetJobs[idx].job
  let args = retiredNetJobs[idx].args
  var discardBatch: seq[NetDelta]
  drainDeltas(job, discardBatch)
  discard copyOutcome(job)
  joinNetWorker(job, args, retiredNetJobs[idx].thread)

proc reapRetiredNetJobs*(budgetMs = NetReapPassBudgetMs): int =
  ## Join and free retired jobs whose workers have published. Main thread
  ## only; called at the top of every threaded call and exported so tests
  ## can drive the production reaper deterministically. Waits up to
  ## `budgetMs` total for the oldest unpublished job; a worker still
  ## wedged in an unbounded resolver call stays retired and is retried on
  ## a later pass. Returns the number of jobs reaped.
  let deadline = epochTime() + budgetMs.float / 1000.0
  var i = 0
  while i < retiredNetJobs.len:
    if not outcomeReady(retiredNetJobs[i].job):
      while not outcomeReady(retiredNetJobs[i].job) and epochTime() < deadline:
        sleep(NetWorkerPollMs)
      if not outcomeReady(retiredNetJobs[i].job):
        break  # Still wedged: keep it retired, stop spending the budget.
    finishRetired(i)
    retiredNetJobs.delete(i)
    inc result

proc retireNetJob(job: NetJob; args: ptr NetWorkerArgs;
                  t: ptr Thread[ptr NetWorkerArgs]) =
  ## Transfer job/args/thread-handle ownership to the reaper. Main thread
  ## only. Used when the caller must return without its worker: join
  ## budget expired (resolver wedge) or a hook raised mid-drain. The
  ## worker keeps running on state it still owns; the reaper joins and
  ## frees it later. `markRetired` makes the worker drop its deltas from
  ## here on: an abandoned worker that keeps streaming must not grow its
  ## job while it waits for the reaper's drain.
  markRetired(job)
  retiredNetJobs.add(RetiredNetJob(job: job, args: args, thread: t,
                                   retiredAt: epochTime()))

proc networkWorker(a: ptr NetWorkerArgs) {.thread.} =
  ## Runs the full connect+send+SSE loop on a worker thread. Fires deltas
  ## into `job`; publishes a terminal outcome on EVERY exit — the
  ## transports return outcomes instead of raising, and the catch below
  ## converts anything that escapes anyway — then waits (bounded) in
  ## `workerRelease` for the owner's reap handshake and exits. The args
  ## are passed by POINTER and never refcounted here: a by-value
  ## `createThread(t, networkWorker, args)` copies the GC'd strings
  ## (bodyStr is large) into the thread's arg slot, and the next turn's
  ## createThread overwriting that slot frees the PREVIOUS turn's strings
  ## ON THE WORKER THREAD. That is an ORC cross-thread free and segfaults.
  ## The job/args blocks are main-allocated and outlive this run however
  ## it ends: joined by the caller, or handed to the main-thread reaper.
  {.cast(gcsafe).}:
    netWorkerInterruptedPtr = a.interruptedPtr
    defer: netWorkerInterruptedPtr = nil
    var outcome: StreamOutcome
    try:
      when defined(netWorkerTestHooks):
        if netWorkerGate != nil: netWorkerGate()
      setPhase(a.job, npConnecting)
      var slurped = 0
      outcome =
        if a.responses:
          streamResponses(a.url, a.headers, a.bodyStr, a.baseLabel,
                          slurped, a.job)
        else:
          streamHttp(a.url, a.headers, a.bodyStr, a.baseLabel, slurped,
                     a.suppressXml, a.job, a.codeAssist, a.anthropic)
    except CatchableError as e:
      # The transports return outcomes instead of raising; an escape here
      # is a bug. Surface it in the transport-error shape so callModel's
      # retry classification still applies.
      outcome = StreamOutcome(errMsg: "request failed: " & e.msg)
    # The StreamConn is a ref with internal cycles (Socket + SslContext).
    # Under ORC, freeing it from a different thread than the one that
    # allocated it segfaults the cycle collector. The worker owns the
    # entire connection lifecycle of its own (threadvar) cache: always
    # close and clear here, on this thread, before returning — including
    # on the exception path above. This sacrifices cross-turn connection
    # reuse on the threaded path (acceptable for Tier 2; the TLS handshake
    # cost is regained in responsiveness).
    closeCachedStreamConn()
    # Serialize the assistant message and drop the ref before publishing.
    # JsonNode trees form cycles; a ref built on this thread and freed on
    # the main thread after join corrupts ORC's cycle tracker. The string
    # crosses safely; main parses it back into a fresh node.
    if outcome.assistantMsg != nil:
      outcome.assistantMsgJson = $outcome.assistantMsg
      outcome.assistantMsg = nil
    publishOutcome(a.job, outcome)
    # Free the worker-owned strings on this thread (bounded wait for the
    # reap handshake); blocks freed on a foreign thread leak under ORC
    # (nim-lang/Nim#23361).
    workerRelease(a.job)
    # Collect this thread's heap before it dies: cycle-registered refs
    # (StreamConn/Socket cycles) freed here otherwise strand their global
    # cycle-collector entries when the thread exits without a collection.
    GC_fullCollect()

proc drainAndDispatch(job: NetJob; baseLabel: string) =
  ## Copy unconsumed deltas under the lock, then replay them through the
  ## real hook callbacks on the main thread. Ordering is preserved because
  ## the worker appends in order and we drain in order.
  var batch: seq[NetDelta]
  drainDeltas(job, batch)
  for d in batch:
    case d.kind
    of ndkActivity:
      hookProviderActivity()
    of ndkProgress:
      hookProgress(baseLabel, d.slurped)
    of ndkReasoning:
      hookReasoningDelta(d.reasoning, baseLabel, d.reasoningSlurped, true)
    of ndkContent:
      discard hookContentDelta(d.content, baseLabel, d.contentSlurped)
    of ndkContentFinished:
      discard hookContentFinished(d.fullContent, baseLabel, d.finishedSlurped)
    of ndkTrimTrailing:
      hookTrimTrailingContent(d.trimFullContent, baseLabel, d.trimSlurped)
    of ndkAfterLive:
      hookAfterLiveContent(baseLabel, d.afterSlurped)

proc callModelThreaded*(p: Profile, bodyStr, baseLabel: string;
                        suppressXml: bool; responses = false;
                        anthropic = false): StreamOutcome =
  ## The threaded streaming path. Spawns a worker to run the transport,
  ## polls the shared state on a ~50ms cadence to replay deltas through
  ## the hooks, and either joins the worker (normal completion,
  ## interrupt, quiet timeout, worker error) or hands its job to the
  ## main-thread reaper (resolver wedge at the join budget, a hook
  ## raising mid-drain). Either way this proc never returns while the
  ## worker can still touch its state.
  # Reap first: bounded, and anything the previous caller retired that
  # has since published is joined and freed before this call starts.
  discard reapRetiredNetJobs()
  if retiredNetJobs.len >= MaxRetiredNetJobs:
    # Still-unjoinable wedged workers are piling up (an outage where every
    # retry wedges its resolver). Refuse a new one rather than accumulate:
    # 200 + nil assistantMsg + errMsg rides callModel's NetworkHealthError
    # retry path like any other transport anomaly.
    return StreamOutcome(statusCode: 200,
      errMsg: "network workers wedged: " & $retiredNetJobs.len &
              " abandoned calls awaiting an unresponsive resolver")
  # Heap thread handle: a `Thread` value cannot be copied, and the handle
  # must outlive this frame on the retirement path anyway.
  let t = create(Thread[ptr NetWorkerArgs])
  # Heap args (headers snapshotted HERE, on this thread — a retired worker
  # must not resolve profile/bearer/conversation globals at send time when
  # they may already describe the next call) and a heap job, freed exactly
  # once by whoever joins their worker.
  let args = create(NetWorkerArgs)
  args.job = newNetJob()
  args.url = endpointUrl(p, responses, streaming = true)
  args.headers = requestHeaders(extraHeadersProfile, bearerFor(p),
                                "text/event-stream")
  args.bodyStr = bodyStr
  args.baseLabel = baseLabel
  args.suppressXml = suppressXml
  args.responses = responses
  args.codeAssist = googleProfile(p)
  args.anthropic = anthropic
  args.interruptedPtr = currentInstanceInterruptedPtr()
  let job = args.job
  try:
    createThread(t[], networkWorker, args)
  except CatchableError:
    freeNetJob(job)
    freeNetWorkerArgs(args)
    dealloc(t)
    raise
  var retired = false
  try:
    # Poll loop. Drains and dispatches; the activity counter proves the
    # worker is alive. No caller-side budget here would make a library
    # consumer (no quiet-watch thread) wait forever on a worker wedged in
    # an unbounded resolver call, so no activity for a whole join budget
    # ends the loop too. A live silent recv fires activity on each
    # StreamTimeoutError wake, so it does not trip this; StallClock bounds
    # true generation silence. Do not replace this budget with that
    # allowance.
    var activity = activityCount(job)
    var lastActivity = epochTime()
    while not outcomeReady(job) and not isInterrupted() and not isNetworkQuiet():
      drainAndDispatch(job, baseLabel)
      # The in-turn beat: a running stream is the controller's longest
      # blocking phase, so the aside service point rides it.
      hookNetPollTick()
      let now = activityCount(job)
      if now != activity:
        activity = now
        lastActivity = epochTime()
      elif epochTime() - lastActivity >= NetJoinBudgetMs / 1000.0:
        break
      sleep(NetWorkerPollMs)
    if isInterrupted():
      shutdownCachedStreamFd()
    # Do NOT call closeCachedStreamConn() here on the quiet path (or on the
    # interrupt path). Main's threadvar cache is empty on this path anyway;
    # the worker owns its conn and closes it on its own thread. The fd
    # shutdown above (quiet-watch already did it on the quiet path) wakes
    # the worker's syscall; the worker observes the flag, unwinds, and
    # closes the conn itself in networkWorker.
    # Bounded wait for the worker's outcome: every worker syscall is bounded
    # (connect by ConnectTimeoutMs, recv by QuietRecvWakeMs, TLS handshake
    # internally), so a worker that got interrupted/quiet-flagged publishes
    # within a known worst case. The exception is the resolver wedge: if
    # the budget expires we RETIRE rather than block forever — the worker
    # keeps its own job/args/conn and the reaper joins it when it finally
    # publishes or a later fd shutdown unwedges it. This wait stays on
    # NetJoinBudgetMs, never the generation allowance, so Ctrl-C cannot
    # wait out a multi-hour or unlimited silence. The worker parks in
    # workerRelease after publishing until reap() fires, so once
    # outcomeWritten is seen the join below returns promptly.
    var joinWaited = 0
    while not outcomeReady(job) and t[].running() and joinWaited < NetJoinBudgetMs:
      drainAndDispatch(job, baseLabel)
      sleep(NetWorkerPollMs)
      joinWaited += NetWorkerPollMs
    # Final drain and main-owned copies: the last reads of worker memory;
    # everything main keeps beyond this point was allocated on the main
    # thread (drainDeltas/copyOutcome copy payloads byte-wise for exactly
    # this reason).
    drainAndDispatch(job, baseLabel)
    result = copyOutcome(job)
    if result.assistantMsgJson.len > 0:
      result.assistantMsg = parseJson(result.assistantMsgJson)
      result.assistantMsgJson = ""
    # Either the worker published (straight-line code from thread exit: the
    # join below is prompt and mandatory) or it is already dead. Anything
    # else goes to the reaper — never an untracked return.
    let published = outcomeReady(job)
    if published or not t[].running():
      joinNetWorker(job, args, t)
    else:
      retireNetJob(job, args, t)
      retired = true
    # No job access past this point: the joined path just freed it.
    if not published and isNetworkQuiet():
      # Broke out of the loops on the quiet flag and the worker never
      # published an outcome (it was wedged in an unbounded send/handshake
      # the send-timeout could not reach, or was retired at the join
      # budget). Surface a retryable transport error so callModel's retry
      # loop reconnects on a fresh socket, exactly like a 503. Same
      # message/shape the non-threaded streamHttp path uses for the same
      # condition.
      result.errMsg = streamNetworkQuietMsg()
  except CatchableError:
    # A hook raised inside drainAndDispatch (or any caller-side failure):
    # give the worker to the reaper instead of destroying its state under
    # it, then let the exception propagate unchanged.
    if not retired:
      retireNetJob(job, args, t)
    raise

when providerStub:
  ## Test-only stub provider. Lives in `tests/testdata/stub/provider.nim` and is
  ## `include`d here so it shares this module's scope (private hook
  ## callbacks, retry state, `ApiError`, etc.) without exporting them.
  include "../../tests/testdata/stub/provider.nim"

var activeRateLimitUntil*: int64 = 0
  ## Epoch seconds of the end of the current 429 backoff wait, 0 when not
  ## waiting. Read by the handoff sidecar so a detached session resumes the
  ## same rate-limit deadline instead of hammering the provider again.

var seededRateLimitUntil: int64 = 0
  ## Deadline restored from a handoff sidecar: the next callModel waits out
  ## the remainder before its first attempt.

var handoffWaitHook*: proc(): bool {.closure, gcsafe.}
  ## Optional: while a retry countdown is waiting, return true when a
  ## handoff wants the turn to yield. The wait ends with the rate-limit
  ## deadline left intact for the sidecar.

proc currentRateLimitUntil*(): int64 = activeRateLimitUntil

proc pendingRateLimitDeadline*(): int64 = seededRateLimitUntil

proc restoreRateLimitDeadline*(untilEpoch: int64) =
  ## Seed a restored rate-limit deadline (epoch seconds) from a handoff
  ## sidecar; 0 or past deadlines are ignored.
  if untilEpoch > int64(epochTime()):
    seededRateLimitUntil = untilEpoch

proc callModel*(p: Profile, messages: JsonNode, usage: var Usage,
    lastPromptTokens: int, maxTokensOverride = 0,
    toolsOverride: JsonNode = nil): JsonNode =
  ## `maxTokensOverride`, when > 0, replaces the known-good `max_tokens` in
  ## the request body. Used by the turn loop's empty-content auto-handling
  ## to escalate the budget when a `finish_reason: "length"` reply starved
  ## on reasoning tokens. The body is rebuilt fresh on every callModel so
  ## an override takes effect without rebuilding anything externally.
  ## `toolsOverride`, when non-nil, replaces the profile's advertised tool
  ## roster in the request body; the goal-mode verifier's side call uses it
  ## to advertise only its read-only set. The agent path always passes nil.
  when providerStub:
    return callModelStub(p, messages, usage, lastPromptTokens, maxTokensOverride)
  debugOut "callModel start"
  # gpt-family `pro` variants (gpt-5.5-pro, ...) are Responses-only
  # models; chat/completions 404s with "not a chat model". When the
  # profile would use completions, fail fast so the picker surfaces a
  # clear message instead of a retry storm. First-party openai already
  # speaks /responses, where the pro variants are served.
  let useResponses = responsesApi(p)
  if not useResponses and p.family == "gpt" and p.variant == "pro":
    raise newHttpError(404, "", p.model & " is not a chat model; " &
      "chat/completions rejects it, use a chat variant instead")
  if p.family in ["deepseek", "ergo"]:
    # Ergo's native format carries a reasoning block in every assistant
    # turn; backfill the empty field the tbCurrentTurn replay then keeps
    # inside the active tool loop (deepseek 400s without it outright).
    ensureReasoningField(messages)
  let wireMessages = repairToolCallPairing(stripInternalFields(messages,
    keepThinkingFields = anthropicProfile(p)))
  stripThinkBack(knownGoodThinkBack(p), wireMessages)
  let bodyStr =
    if useResponses:
      block:
        let body = buildResponsesBody(p, wireMessages, toolsOverride)
        if maxTokensOverride > 0 and not chatgptProfile(p):
          body["max_output_tokens"] = %maxTokensOverride
        sanitizeUtf8($body)
    else:
      block:
        var body = %*{
          "model": tierWireModel(p),
          "messages": wireMessages,
          "stream": streamingEnabled,
        }
        # `stream_options.include_usage` is a streaming-only field;
        # non-streaming completions always carry `usage` in the response
        # body. Fireworks rejects the field outright, so it is gated on
        # both streaming and provider.
        if streamingEnabled and providerOf(p) != "fireworks":
          body["stream_options"] = %*{"include_usage": true}
        # An empty effective roster (the toolless goal verifier) omits
        # the fields entirely: sending `"tools": []` needlessly dares
        # strict backends to 400.
        let effTools =
          if toolsOverride != nil: toolsOverride else: activeTools(p)
        if effTools == nil or effTools.len > 0:
          body["tools"] = effTools
          body["tool_choice"] = %"auto"
        applyStreamingOptions(p, body)
        applyGenerationDefaults(p, body)
        if maxTokensOverride > 0:
          body[maxTokensField(p)] = %maxTokensOverride
        if p.reasoning.len > 0:
          applyReasoning(p, body)
        applyTier(p, body)
        applyThinkBack(p, body)
        if googleProfile(p):
          # OpenAI-shaped body is only an intermediate: the native
          # generateContent wire takes the Gemini request as-is (the
          # model rides in the URL, the key in the header).
          sanitizeUtf8(geminiBody(body))
        elif anthropicProfile(p):
          # Same trick for the Anthropic Messages wire: the OpenAI-shaped
          # body is an intermediate the translation consumes whole.
          sanitizeUtf8(anthropicBody(p, body))
        else:
          sanitizeUtf8($body)
  # Exact wire size of the request about to go out. The Zen byte-envelope
  # guard in the turn loop keys off this; set before any send attempt so
  # even a failed/retried call reports the size that was rejected.
  lastRequestBodyBytes = bodyStr.len
  if "\"usage\"" in bodyStr:
    stderr.writeLine "3code: BUG: usage in wireMessages"
    for i, m in wireMessages:
      if m.kind == JObject and "usage" in m:
        stderr.writeLine "  wireMessages[" & $i & "] has usage role=" & m{"role"}.getStr
    stderr.writeLine "3code: original messages:"
    for i, m in messages:
      if m.kind == JObject and "usage" in m:
        stderr.writeLine "  messages[" & $i & "] has usage role=" & m{"role"}.getStr
  let t0 = epochTime()
  decayLevel(serverRetryLevel, serverLastTs, t0)
  decayLevel(rateRetryLevel, rateLastTs, t0)
  # Token-bar window. Same helper as compaction (`contextWindowFor(p)`):
  # params, else table if > 0, else the substring heuristic. The helper
  # lives in prompts so api does not import compact.
  let window = effectiveContextWindow(p)
  let baseLabel = hookBeforeCall(lastPromptTokens, window)
  # Cursor is hidden for the duration of the entire turn by `runTurns`
  # so the prompt placeholder is the only visible caret. callModel
  # itself doesn't toggle visibility — touching DECTCEM here would
  # cause a flicker between callModel iterations within a turn.
  defer:
    hookAfterCall()
  # `patientRetryEnabled` widens the probe window from a short blip-recovery
  # (~1min, 7 attempts) to a long patient hold (~36h, 64 attempts) so a
  # session rides out usage-window limits and network dropouts without
  # surfacing to the prompt. One probe count, not a separate mode:
  # the backoff curve below is the same either way, only its length changes.
  const
    ShortAttempts = 7      # patient retry off: blip recovery, ~1min total
    LongAttempts = 64      # patient retry on: ~36h hold for the train ride
  let MaxAttempts = if patientRetryEnabled: LongAttempts else: ShortAttempts
  const networkSync {.booldefine.} = false
    ## Fallback switch for the streaming transport. Default (false) runs
    ## the blocking recv loop on a worker thread so the UI stays
    ## responsive. Set `-d:networkSync=true` to run it inline on the main
    ## thread (the old behavior) for debugging.
  var outcome: StreamOutcome
  # Resolve the bearer once per call, not once per retry attempt: a
  # refresh inside the retry loop would stamp a new token mid-flight.
  let bearer = bearerFor(p)
  # Publish the profile for the transport's per-profile header lookup
  # (`requestHeaders`); the threaded path hands the worker no Profile.
  extraHeadersProfile = p
  if seededRateLimitUntil > 0:
    let untilEpoch = seededRateLimitUntil
    seededRateLimitUntil = 0
    var remaining = (untilEpoch - int64(epochTime())) * 1000
    if remaining > 0:
      hookRetryNotice "resuming rate limit wait"
      hookRetryWait("rate limit", int((remaining + 999) div 1000))
      activeRateLimitUntil = untilEpoch
      var lastShown = int((remaining + 999) div 1000)
      var handedOff = false
      block waitSeed:
        while remaining > 0:
          if isInterrupted(): break waitSeed
          if handoffWaitHook != nil and handoffWaitHook():
            handedOff = true
            break waitSeed
          if takeRetryNow(): break waitSeed
          let step = min(100, remaining)
          sleep(step)
          remaining -= step
          hookNetPollTick()
          let shown = int((remaining + 999) div 1000)
          if shown != lastShown:
            lastShown = shown
            hookRetryWaitTick(shown)
      hookRetryWaitClear()
      if isInterrupted():
        activeRateLimitUntil = 0
        raise newException(ApiError,
          InterruptedByUserMsg & " during retry backoff")
      if handedOff:
        raise newException(ApiError,
          InterruptedByUserMsg & " for handoff during retry backoff")
      activeRateLimitUntil = 0
  var attempt = 0
  # Retry-decision state, hoisted out of the loop body so the
  # `NetworkHealthError` handler can set it and fall through into the
  # SAME backoff block the HTTP-error path uses. One retry loop, shared
  # by 5xx/429/transport failures and network-health timeouts alike.
  var errMsg = ""
  var code = 0
  var category = ""
  while true:
    inc attempt
    var slurped = 0
    # The Codex backend answers stream:false with a 400, so `chatgpt`
    # profiles ride the streaming transport even when the user turned
    # streaming off (the body pins "stream": true the same way).
    let streamTransport = streamingEnabled or chatgptProfile(p)
    let useCodeAssist = googleProfile(p)
    let useAnthropic = anthropicProfile(p)
    outcome =
      if streamTransport:
        when networkSync:
          var syncJob: NetJobState
          syncJob.lock.initLock()
          defer: syncJob.lock.deinitLock()
          # Inline run: main thread owns job and conn; headers resolved
          # here exactly like the threaded path snapshots them.
          let hdrs = requestHeaders(extraHeadersProfile, bearer,
                                    "text/event-stream")
          let o =
            if useResponses:
              streamResponses(endpointUrl(p, true, true), hdrs, bodyStr,
                              baseLabel, slurped, addr syncJob)
            else:
              streamHttp(endpointUrl(p, false, true), hdrs, bodyStr,
                         baseLabel, slurped, xmlToolCallsFallback(p),
                         addr syncJob, useCodeAssist, useAnthropic)
          drainAndDispatch(addr syncJob, baseLabel)
          o
        else:
          callModelThreaded(p, bodyStr, baseLabel, xmlToolCallsFallback(p),
                            useResponses, useAnthropic)
      else:
        if useResponses:
          callResponses(endpointUrl(p, true, false), bearer, bodyStr,
                        baseLabel, slurped)
        else:
          callHttp(endpointUrl(p, false, false), bearer, bodyStr,
                   baseLabel, slurped, useCodeAssist, useAnthropic)
    if isInterruptedMsg(outcome.errMsg):
      hookStopSpinner()
      if outcome.assistantMsg == nil:
        raise newException(ApiError, InterruptedByUserMsg)
      break
    # The transport signals a dead link by writing a canonical marker into
    # `outcome.errMsg` (it cannot raise: the threaded path crosses a thread
    # boundary via a serialized `StreamOutcome`). Three cases to promote to
    # `NetworkHealthError` so the retry loop backs off and resends, exactly
    # like a 5xx, instead of relying on the string heuristic in
    # `retryCategory` (which returns "" for status 200 and would dead-end
    # on the first attempt with a dead-end `HttpError` carrying code 200):
    #   - `networkQuietMsg`: the quiet watchdog fired (no data for the
    #     effective allowance).
    #   - A 200 OK that produced no assistant message: a transport/protocol
    #     anomaly (empty reply with no finish_reason, unparseable body, 200
    #     carrying an inline error object, mid-stream read error after the
    #     head arrived). All share the shape `statusCode == 200`,
    #     `assistantMsg == nil`, `errMsg != ""`; `retryCategory` would not
    #     retry any of them.
    try:
      if isNetworkQuietMsg(outcome.errMsg) or
         (outcome.statusCode == 200 and outcome.assistantMsg == nil and
          outcome.errMsg.len > 0):
        raise newException(NetworkHealthError, outcome.errMsg)
      code = outcome.statusCode
      category = retryCategory(outcome.errMsg, outcome.assistantMsg, code)
      errMsg = outcome.errMsg
    except NetworkHealthError as e:
      # Network quiet or 200 transport anomaly: treat as a retryable
      # server error, same as a 5xx. Sets the shared decision vars and
      # falls into the single backoff block below; no second retry loop.
      code = 0
      category = "server"
      errMsg = e.msg
    let retryable = category != ""
    if not retryable:
      hookStopSpinner()
      if outcome.assistantMsg == nil:
        raise newProviderHttpError(p, code, errMsg, outcome.errBody)
      # Promote any leaked GLM/Qwen native `<tool_call>...</tool_call>`
      # blocks in the assistant content to synthetic OpenAI tool_calls.
      # Some endpoints (notably nvidia z-ai/glm-5.2) don't reliably
      # translate the model's chat template into OpenAI deltas mid-turn.
      if xmlToolCallsFallback(p):
        let msg = outcome.assistantMsg
        let content = msg{"content"}.getStr("")
        if content.contains("<tool_call>"):
          let parsed = parseXmlToolCalls(content)
          if parsed.calls.len > 0:
            msg["content"] = %parsed.cleaned
            var tcArr =
              if "tool_calls" in msg: msg["tool_calls"]
              else: newJArray()
            for call in parsed.calls: tcArr.add call
            msg["tool_calls"] = tcArr
      break
    if attempt >= MaxAttempts:
      hookStopSpinner()
      # Preserve the error class on exhaustion: NetworkHealthError for a
      # promoted transport anomaly (network quiet or a 200 that produced no
      # assistant message), HttpError for a status-code failure. The
      # promotion path sets `code = 0`, while a real 5xx keeps its status in
      # `code`, so `category == "server" and code == 0` uniquely marks the
      # promoted cases. Both subclass ApiError, so the turn loop's `except
      # ApiError` catches them.
      if category == "server" and code == 0:
        # Format with the body so a 200 anomaly that carried a provider
        # error object (e.g. z.ai's overloaded message) surfaces its text,
        # not just the generic transport errMsg. A body means the provider
        # spoke, so the message carries provider attribution; a body-less
        # transport failure (network quiet, connect/read error) is
        # 3code's own report and says so, keeping the two sides legible
        # apart. `code` is 0 here, so no `(code N)` suffix is appended.
        raise newException(NetworkHealthError,
          if extractErrorMsg(outcome.errBody).len > 0:
            providerErrorDetail(providerLabel(p), errMsg,
              outcome.errBody, code)
          else:
            "3code: " & formatApiDetail(errMsg, outcome.errBody, code))
      raise newProviderHttpError(p, code, errMsg, outcome.errBody)
    let retryAfter = try: parseInt(outcome.retryAfter) except CatchableError: 0
    # One shared backoff curve for every retryable category (429, 5xx,
    # network-health). Power-of-2 off the category's own level, capped at
    # 2048s (2^11) so the loop stays responsive to recovery: even at the cap
    # it re-probes every ~34min instead of napping for hours. An explicit
    # `Retry-After` header wins when present (the provider's own guidance).
    const BackoffCap = 2048
    let backoff =
      if retryAfter > 0:
        retryAfter
      elif category == "rate":
        let isBusy = "busy" in outcome.errBody or
                     "capacity" in outcome.errBody or
                     "overloaded" in outcome.errBody
        let base = if isBusy: max(rateRetryLevel, 4) else: rateRetryLevel
        min(1 shl base, BackoffCap)
      else:
        min(1 shl serverRetryLevel, BackoffCap)
    # Keep the animation running across the backoff. Stopping it before the
    # sleep and restarting it after left the whole retry window with a frozen
    # bar and no animation, so a slow provider looked like the turn had
    # stalled. During the wait the bar swaps its braille spinner for the
    # hourglass glyph (braille means an in-flight request), the notice row
    # above it counts down, and the turn timer keeps ticking; the next
    # attempt clears the notice and brings the braille back.
    let detail = formatApiDetail(errMsg, outcome.errBody, code, providerOf(p))
    let retryLabel = detail & ", retry " & $(attempt + 1) &
      "/" & $MaxAttempts & " in"
    hookRetryNotice retryLabel & " " & humanDuration(backoff)
    pluginOnModelRetry(p.name, p.model, code, category, backoff, attempt + 1)
    hookStartSpinner("")
    # A press that arrived while no countdown was on screen is stale: drop
    # it before showing the new one, so it cannot cut this backoff short.
    discard takeRetryNow()
    if category == "rate":
      activeRateLimitUntil = int64(epochTime()) + backoff.int64
    hookRetryWait(retryLabel, backoff)
    block wait:
      var remaining = backoff * 1000
      var lastShown = backoff
      while remaining > 0:
        if isInterrupted(): break wait
        if handoffWaitHook != nil and handoffWaitHook():
          hookRetryWaitClear()
          raise newException(ApiError,
            InterruptedByUserMsg & " for handoff during retry backoff")
        if takeRetryNow():
          # An immediate retry means someone is watching: the timer resets
          # to zero and the curve restarts from its floor.
          serverRetryLevel = 0
          rateRetryLevel = 0
          break wait
        let step = min(100, remaining)
        sleep(step)
        remaining -= step
        # A backoff is the controller's other long wait, and the moment a
        # user is most likely to ask what went wrong: same beat.
        hookNetPollTick()
        let shown = (remaining + 999) div 1000
        if shown != lastShown:
          lastShown = shown
          hookRetryWaitTick(shown)
    if category == "rate":
      activeRateLimitUntil = 0
    if isInterrupted():
      # Same interrupt class as `InterruptedByUserMsg` (matched by
      # `isInterruptedMsg`), with the backoff context appended. The turn
      # loop treats every `isInterruptedMsg` raise identically via
      # `onTurnInterrupted`; a literal match on the bare message would route
      # this through the generic-error path, which skips the turn-state
      # reset and leaves Ctrl-D/Ctrl-C misrouted to a dead turn.
      hookRetryWaitClear()
      raise newException(ApiError,
        InterruptedByUserMsg & " during retry backoff")
    hookRetryWaitClear()
    # A press landing after the countdown left cannot cut anything: the
    # flag is cleared with the notice, so it never carries into the next
    # backoff.
    discard takeRetryNow()
    clearNetworkQuiet()
    # Reset the quiet watchdog's activity timer so the next attempt gets a
    # fresh effective-allowance window. Without this, the watchdog's idle
    # clock is still past that allowance (it only fires on provider activity,
    # and a backoff has none), so it re-fires on the next tick and kills
    # attempt N+1
    # before any provider data can arrive. This was why network-quiet errors
    # burned through all retries with no backoff taken.
    hookProviderActivity()
    if category == "rate":
      inc rateRetryLevel
      rateLastTs = epochTime()
    else:
      inc serverRetryLevel
      serverLastTs = epochTime()
  usage = outcome.usage
  let elapsed = epochTime() - t0
  # An interrupted turn is rendered by the caller via `onTurnInterrupted`
  # (the magenta "interrupted by user" line). Emitting a `· Xs` timing
  # line (the no-usage branch) or repainting the token bar (the
  # final-usage branch) here would leave spurious output above the
  # interrupt message, so skip both when interrupted. Only the
  # `break` path (streamed some content before the interrupt) reaches
  # here; the `raise` path (no assistant content) returns above.
  if isInterrupted():
    discard  # caller owns the render via `onTurnInterrupted`; no timing/bar line
  elif usage.totalTokens > 0:
    # Repaint the bar with accurate values now that `usage` is parsed
    # — the live values during streaming were rough estimates
    # (`slurped/4`). `pendingHint` carries the same numbers forward
    # so the next user-submit's receipt repaints this row (cyan) with
    # matching content.
    let assistantContent =
      if outcome.assistantMsg == nil: ""
      else: outcome.assistantMsg{"content"}.getStr("")
    hookFinalUsage(usage, window, elapsed.int, assistantContent,
                   outcome.streamedLive)
  else:
    hookNoUsage(elapsed.int)
  if outcome.assistantMsg != nil and usage.totalTokens > 0:
    # Attach this turn's usage inline so replay can render the same
    # token line without a parallel array that drifts under summarization.
    # `elapsed` and `ts` carry through to the .3log `tokens` record on
    # save so resumed sessions keep their cost ledger.
    outcome.assistantMsg["usage"] = %*{
      "promptTokens": usage.promptTokens,
      "completionTokens": usage.completionTokens,
      "totalTokens": usage.totalTokens,
      "cachedTokens": usage.cachedTokens,
      "elapsed": elapsed.int,
      "ts": now().format("yyyy-MM-dd'T'HH:mm:sszzz"),
    }
  debugOut &"callModel end streamedLive={outcome.streamedLive} usage={usage.totalTokens}"
  return outcome.assistantMsg

proc verifyBody*(p: Profile): string =
  ## JSON body for the provider-verification ping.  Kept as a named proc
  ## so the test suite can assert it matches the streaming convention used
  ## by `callModel` (both must send `"stream": true`).
  $(if googleProfile(p):
    # Native Gemini ping: the same request shape as a real turn. One
    # output token and the lowest thinking level keep the probe cheap.
    parseJson(geminiBody(%*{
      "model": tierWireModel(p),
      "messages": [%*{"role": "user", "content": "ping"}],
      "max_tokens": 1,
      "reasoning_effort": "low"
    }))
  elif anthropicProfile(p):
    # Anthropic ping: /messages translation of the same shape. The
    # 1-token budget forces the manual-mode thinking degrade inside
    # the translation, so this stays a valid minimal request.
    parseJson(anthropicBody(p, %*{
      "model": tierWireModel(p),
      "messages": [%*{"role": "user", "content": "ping"}],
      "max_tokens": 1
    }))
  elif chatgptProfile(p):
    # Codex backend: SSE-only, server-side storage off, top-level
    # `instructions` mandatory.
    %*{
      "model": tierWireModel(p),
      "instructions": "You are a helpful assistant.",
      "input": [%*{"role": "user", "content": "ping"}],
      # No max_output_tokens: the Codex backend 400s on it.
      "store": false,
      "stream": true
    }
  elif responsesApi(p):
    # The verify ping must name a model the endpoint serves: a bare
    # gpt-5.6/6 pro slug would 400 as an unknown id before the wizard
    # ever placed a real request.
    let proBase = proModeBase(p)
    %*{
      "model": (if proBase != "": proBase else: tierWireModel(p)),
      "input": [%*{"role": "user", "content": "ping"}],
      "max_output_tokens": 1,
      "stream": true
    }
  else:
    %*{
      "model": tierWireModel(p),
      "messages": [%*{"role": "user", "content": "ping"}],
      maxTokensField(p): 1,
      "stream": true
    })

proc verifyProfile*(p: Profile): (bool, string) =
  if verifyProfileHook != nil:
    return verifyProfileHook(p)
  when providerStub:
    if isStubUrl(p.url):
      # Test hook: the [test] stub_verify_delay_ms key stretches the probe
      # so tty tests can drive the wizard's cancel path mid-verification.
      let delayMs = runtime.num("stub_verify_delay_ms", 0)
      if delayMs > 0: sleep(delayMs)
      return (true, "")
  let body = verifyBody(p)
  # Use the same bounded streaming path as `callModel` (streamhttp) instead
  # of stdlib `newHttpClient`. The blocking client's `request` reads a
  # chunked body via `socket.recvLine()` with no timeout, so a provider that
  # accepts the connection then never sends the first chunk (a transient
  # network stall) blocks the main thread forever. streamhttp's
  # `setReadTimeoutMs` mirrors the deadline onto the socket as
  # `SO_RCVTIMEO`, hard-bounding every `recv`; we retry each bounded window
  # until `VerifyTimeoutMs` then fail cleanly.
  let endpoint = endpointUrl(p, responsesApi(p), streaming = true)
  let u = try: parseUri(endpoint) except CatchableError as e:
    return (false, "bad url: " & e.msg)
  let host = u.hostname
  let plainHttp = u.scheme == "http" and plainHttpHost(host)
  if u.scheme != "https" and not plainHttp:
    return (false, "plain http is only allowed for local/LAN hosts, got: " & host)
  let port =
    if u.port.len > 0: Port(parseInt(u.port))
    elif plainHttp: Port(80)
    else: Port(443)
  let pathQuery =
    block:
      var pq = if u.path.len > 0: u.path else: "/"
      if u.query.len > 0: pq.add "?" & u.query
      pq
  var conn: StreamConn
  try:
    conn = if plainHttp:
             connectPlain(host, port, timeoutMs = ConnectTimeoutMs)
           else:
             connectTls(host, port, timeoutMs = ConnectTimeoutMs,
                        caFile = bundledCaFile())
  except CatchableError as e:
    invalidateResolved(host, port)
    return (false,
      connectFailMsg(endpointLabel(host, port, plainHttp), plainHttp, e))
  defer: {.cast(gcsafe).}:
    try: conn.close() except CatchableError: discard
  conn.setReadTimeoutMs(QuietRecvWakeMs)
  try:
    conn.sendRequest("POST", pathQuery, host,
      headers = requestHeaders(p, bearerFor(p), "text/event-stream"),
      body = body)
  except CatchableError as e:
    return (false, "send failed: " & e.msg)
  let deadline = getMonoTime() + initDuration(milliseconds = VerifyTimeoutMs)
  var resp: StreamResponse
  while true:
    try:
      resp = conn.readResponseHead()
      break
    except StreamTimeoutError:
      if getMonoTime() >= deadline:
        return (false, "no response within " & $(VerifyTimeoutMs div 1000) & "s")
    except CatchableError as e:
      return (false, "read failed: " & e.msg)
  if resp.status != 200:
    var snip = ""
    while getMonoTime() < deadline and snip.len < 200:
      var line: string
      try:
        if not conn.readLine(line): break
      except StreamTimeoutError:
        continue
      except CatchableError:
        break
      snip.add line
    return (false, $resp.status & ": " & snip)
  # 200 — scan the streamed body for an in-band error. The Codex
  # backend's `response.created` JSON carries `"error":null`, so a dumb
  # substring match false-positives; only a `"error":{...}` object or an
  # SSE `event: error` frame means failure.
  var sse = ""
  while getMonoTime() < deadline and sse.len < 2048:
    var line: string
    try:
      if not conn.readLine(line): break
    except StreamTimeoutError:
      continue
    except CatchableError:
      break
    sse.add line
  if sse.contains("event: error") or sse.contains("\"error\":{"):
    let start = max(0, sse.find("{"))
    return (false, sse[start ..< min(start + 200, sse.len)])
  (true, "")

proc isLocalBase(url: string): bool =
  ## Local/LAN host check for the discovery fallback. Same policy as
  ## `util.plainHttpHost`, which also gates plain `http://`.
  let host = try: parseUri(url).hostname except CatchableError: return false
  plainHttpHost(host)

const LocalListTimeoutMs = 5_000
  ## Model listing on a local/LAN server. The host is on loopback or the
  ## LAN, so an unanswered request means nothing is listening: a stalled
  ## connect must not hold the wizard for a remote-sized timeout (a closed
  ## port on Windows can stall for the full budget, and the Ollama
  ## fallback probes again).

proc fetchOpenAiModels(url, key: string): (seq[string], string) =
  ## GET /models on the provider. Returns (models, error) — error is empty on
  ## success. Callers are responsible for displaying the error.
  when providerStub:
    if isStubUrl(url):
      return (stubModels(), "")
  if codexModelsHook != nil and url == auth_openai.CodexApiUrl:
    return (codexModelsHook(url), "")
  # The native Gemini listing (`/v1beta/models`) lives on the same host
  # as the OpenAI-compatible one; configs written before the native wire
  # still carry the `/openai` base. Strip it for the list call, and use
  # the native `x-goog-api-key` header, which the compat base also takes.
  let nativeGemini = try: parseUri(url).hostname ==
                                    "generativelanguage.googleapis.com"
                     except CatchableError: false
  var base = url
  if nativeGemini and base.endsWith("/openai"):
    base = base[0 ..< base.len - "/openai".len]
  try:
    let client = newHttpClient(timeout = (if isLocalBase(url): LocalListTimeoutMs
                                         else: 20_000),
                               userAgent = modelUserAgent(),
                               sslContext = bundledSslContext())
    defer: client.close()
    if url.startsWith("https://api.anthropic.com"):
      # The Anthropic models listing rejects a Bearer; it wants the
      # Messages-protocol pair (x-api-key + pinned version).
      client.headers["x-api-key"] = key
      client.headers["anthropic-version"] = AnthropicVersionHeader
    elif nativeGemini:
      client.headers["x-goog-api-key"] = key
    else:
      client.headers["Authorization"] = "Bearer " & key
    let listUrl = if nativeGemini: base & "/models?pageSize=1000"
                  else: base & "/models"
    let resp = guardedHttp(client.get(listUrl), IOError,
                           "fetching " & base)
    if resp.code.int != 200:
      return (@[], "HTTP " & $resp.code.int & " — " &
                   resp.body[0 ..< min(120, resp.body.len)])
    let j = parseJson(resp.body)
    let arr = if j.kind == JArray: j
              elif "data" in j and j["data"].kind == JArray: j["data"]
              elif "models" in j and j["models"].kind == JArray: j["models"]
              else:
                return (@[], "unexpected response shape: " &
                             resp.body[0 ..< min(120, resp.body.len)])
    var models: seq[string]
    for item in arr:
      if item.kind == JString: models.add item.getStr
      elif item.kind == JObject and "id" in item:
        models.add item["id"].getStr
      elif item.kind == JObject and "name" in item:
        # Native listing: `models/gemini-4-neon`, with a method list that
        # also covers embeddings, TTS, live and image models. Keep the
        # chat models only, and strip the resource prefix.
        var name = item["name"].getStr
        if name.startsWith("models/"):
          name = name["models/".len .. ^1]
        let methods = item{"supportedGenerationMethods"}
        var generates = true
        if methods != nil and methods.kind == JArray:
          generates = false
          for m in methods:
            if m.getStr in ["generateContent", "streamGenerateContent"]:
              generates = true
              break
        if generates and geminiChatModel(name):
          models.add name
    return (models, "")
  except CatchableError as e:
    return (@[], e.msg)

proc localModelsRoot(url: string): string =
  ## The server root for a local inference server's native listing: the
  ## chat base with a trailing `/v1` stripped (`http://localhost:11434/v1`
  ## -> `http://localhost:11434`).
  var base = url.strip
  while base.endsWith("/"):
    base = base[0 ..< base.len - 1]
  if base.endsWith("/v1"):
    base = base[0 ..< base.len - "/v1".len]
  base

proc fetchOllamaModels(url, key: string): (seq[string], string) =
  ## Ollama's native listing (`GET <root>/api/tags`), the fallback for
  ## local servers that have no OpenAI-compatible `/models` route. Both
  ## this endpoint and the `/v1` chat base ride the same server; the
  ## bearer is the `local` placeholder local servers ignore.
  try:
    let client = newHttpClient(timeout = LocalListTimeoutMs,
                               userAgent = modelUserAgent(),
                               sslContext = bundledSslContext())
    defer: client.close()
    client.headers["Authorization"] = "Bearer " & key
    let listUrl = localModelsRoot(url) & "/api/tags"
    let resp = guardedHttp(client.get(listUrl), IOError,
                           "fetching " & listUrl)
    if resp.code.int != 200:
      return (@[], "HTTP " & $resp.code.int & " — " &
                   resp.body[0 ..< min(120, resp.body.len)])
    let j = parseJson(resp.body)
    if j.kind != JObject or "models" notin j or
        j["models"].kind != JArray:
      return (@[], "unexpected response shape: " &
                   resp.body[0 ..< min(120, resp.body.len)])
    var models: seq[string]
    for item in j["models"]:
      if item.kind != JObject: continue
      var id = ""
      if "name" in item and item["name"].kind == JString:
        id = item["name"].getStr
      elif "model" in item and item["model"].kind == JString:
        id = item["model"].getStr
      if id != "": models.add id
    return (models, "")
  except CatchableError as e:
    return (@[], e.msg)

proc fetchModels*(url, key: string): (seq[string], string) =
  ## Live model discovery. GET `/models` on the provider; a local/LAN
  ## server additionally falls back to Ollama's `GET <root>/api/tags`
  ## when `/models` is missing or empty. Returns (models, error) — error
  ## is empty on success. Callers are responsible for displaying the
  ## error.
  if fetchModelsHook != nil:
    return fetchModelsHook(url, key)
  let (models, err) = fetchOpenAiModels(url, key)
  if not isLocalBase(url) or (err == "" and models.len > 0):
    return (models, err)
  let (tags, tagsErr) = fetchOllamaModels(url, key)
  if tagsErr == "" and tags.len > 0:
    return (tags, "")
  if err == "":
    return (models, "")
  (models, err)

const LocalContextTimeoutMs = 500
  ## Metadata probes are best-effort and must never stall setup.

proc ctxPositiveInt(node: JsonNode): int =
  if node == nil: return 0
  case node.kind
  of JInt: result = node.getInt
  of JFloat: result = int(node.getFloat)
  of JString:
    try: result = parseInt(node.getStr.strip)
    except ValueError: result = 0
  else: result = 0
  if result <= 0: result = 0

proc ctxFirstPositive(obj: JsonNode; keys: openArray[string]): int =
  if obj == nil or obj.kind != JObject: return 0
  for k in keys:
    if k in obj:
      let v = ctxPositiveInt(obj[k])
      if v > 0: return v
  0

proc ctxFromModelObject(item: JsonNode): int =
  if item == nil or item.kind != JObject: return 0
  result = ctxFirstPositive(item, [
    "loaded_context_length", "max_context_length", "max_model_len",
    "context_length", "context_window", "contextLength", "n_ctx_train",
    "n_ctx"])
  if result > 0: return
  if "meta" in item and item["meta"].kind == JObject:
    result = ctxFirstPositive(item["meta"], ["n_ctx_train", "n_ctx",
      "context_length", "max_model_len"])
    if result > 0: return
  if "architecture" in item and item["architecture"].kind == JObject:
    result = ctxFirstPositive(item["architecture"], ["context_length"])

proc ctxModelId(item: JsonNode): string =
  if item == nil or item.kind != JObject: return ""
  for k in ["id", "name", "model"]:
    if k in item and item[k].kind == JString:
      let s = item[k].getStr
      if s != "": return s
  ""

proc ctxAbsorbModelsPayload(body: string; wanted: seq[string];
    found: var Table[string, int]) =
  try:
    let j = parseJson(body)
    let arr =
      if j.kind == JArray: j
      elif j.kind == JObject and "data" in j and j["data"].kind == JArray:
        j["data"]
      elif j.kind == JObject and "models" in j and
          j["models"].kind == JArray: j["models"]
      else: return
    for item in arr:
      if item.kind != JObject: continue
      let id = ctxModelId(item)
      if id == "" or id notin wanted: continue
      let w = ctxFromModelObject(item)
      if w > 0: found[id] = w
  except CatchableError:
    discard

proc ctxHaveAll(wanted: seq[string]; found: Table[string, int]): bool =
  for m in wanted:
    if m notin found: return false
  true

type LocalCtxResp = object
  transportOk: bool
  code: int
  body: string

proc localCtxGet(url, key: string): LocalCtxResp =
  try:
    let client = newHttpClient(timeout = LocalContextTimeoutMs,
                               userAgent = modelUserAgent(),
                               sslContext = bundledSslContext())
    defer: client.close()
    client.headers["Authorization"] = "Bearer " & key
    let resp = client.get(url)
    result.transportOk = true
    result.code = resp.code.int
    result.body = resp.body
  except CatchableError as e:
    result.transportOk = false
    result.body = e.msg

proc localCtxPostJson(url, key: string; payload: JsonNode): LocalCtxResp =
  try:
    let client = newHttpClient(timeout = LocalContextTimeoutMs,
                               userAgent = modelUserAgent(),
                               sslContext = bundledSslContext())
    defer: client.close()
    client.headers["Authorization"] = "Bearer " & key
    client.headers["Content-Type"] = "application/json"
    let resp = client.post(url, body = $payload)
    result.transportOk = true
    result.code = resp.code.int
    result.body = resp.body
  except CatchableError as e:
    result.transportOk = false
    result.body = e.msg

proc ctxFromOllamaShow(body: string): int =
  try:
    let j = parseJson(body)
    if j.kind != JObject: return 0
    if "parameters" in j and j["parameters"].kind == JString:
      for line in j["parameters"].getStr.splitLines:
        let parts = line.strip.splitWhitespace
        if parts.len >= 2 and parts[0] == "num_ctx":
          var w = 0
          try: w = parseInt(parts[1].strip)
          except ValueError: w = 0
          if w > 0: return w
    if "model_info" in j and j["model_info"].kind == JObject:
      let mi = j["model_info"]
      var arch = ""
      if "general.architecture" in mi and
          mi["general.architecture"].kind == JString:
        arch = mi["general.architecture"].getStr
      if arch != "":
        let k = arch & ".context_length"
        if k in mi:
          let w = ctxPositiveInt(mi[k])
          if w > 0: return w
      for k, v in mi.pairs:
        if k.endsWith(".context_length"):
          let w = ctxPositiveInt(v)
          if w > 0: return w
    result = ctxFirstPositive(j, ["context_length", "context_window",
      "max_model_len", "n_ctx"])
  except CatchableError:
    result = 0

proc fetchLocalContextWindows*(url, key: string;
    models: seq[string]): Table[string, int] =
  ## Best-effort context-window detection from a local/LAN server's own
  ## metadata. Tries the OpenAI `/models` fields first (vLLM
  ## `max_model_len`, llama.cpp `meta.n_ctx_train`), then LM Studio's
  ## `/api/v0/models`, llama.cpp's `/props`, and Ollama's `/api/ps` +
  ## `/api/show`. Every probe is short-timeout and failures are ignored:
  ## setup never depends on it and the heuristic defaults still apply.
  result = initTable[string, int]()
  if not isLocalBase(url): return
  var wanted: seq[string]
  for m in models:
    if m.len > 0 and m notin wanted: wanted.add m
  if wanted.len == 0: return
  if localContextWindowHook != nil:
    for m in wanted:
      let w = try: localContextWindowHook(url, key, m)
              except CatchableError: 0
      if w > 0: result[m] = w
    return
  if fetchModelsHook != nil:
    # A test that stubbed listing owns the whole server conversation.
    return
  var base = url.strip
  while base.endsWith("/"):
    base = base[0 ..< base.len - 1]
  let root = localModelsRoot(url)
  var r = localCtxGet(base & "/models", key)
  if not r.transportOk: return
  if r.code == 200:
    ctxAbsorbModelsPayload(r.body, wanted, result)
    if ctxHaveAll(wanted, result): return
  r = localCtxGet(root & "/api/v0/models", key)
  if not r.transportOk: return
  if r.code == 200:
    ctxAbsorbModelsPayload(r.body, wanted, result)
    if ctxHaveAll(wanted, result): return
  r = localCtxGet(root & "/props", key)
  if not r.transportOk: return
  if r.code == 200 and wanted.len == 1 and wanted[0] notin result:
    try:
      let j = parseJson(r.body)
      var w = 0
      if j.kind == JObject:
        if "default_generation_settings" in j and
            j["default_generation_settings"].kind == JObject:
          w = ctxFirstPositive(j["default_generation_settings"],
            ["n_ctx", "n_ctx_train", "context_length"])
        if w == 0:
          w = ctxFirstPositive(j, ["n_ctx", "n_ctx_train", "context_length"])
      if w > 0: result[wanted[0]] = w
    except CatchableError:
      discard
    if ctxHaveAll(wanted, result): return
  r = localCtxGet(root & "/api/tags", key)
  if not r.transportOk: return
  if r.code != 200: return
  var isOllama = false
  try:
    let j = parseJson(r.body)
    if j.kind == JObject and "models" in j and j["models"].kind == JArray:
      isOllama = true
  except CatchableError:
    isOllama = false
  if not isOllama: return
  r = localCtxGet(root & "/api/ps", key)
  if not r.transportOk: return
  if r.code == 200:
    try:
      let j = parseJson(r.body)
      if j.kind == JObject and "models" in j and j["models"].kind == JArray:
        for item in j["models"]:
          if item.kind != JObject: continue
          let id = ctxModelId(item)
          if id == "" or id notin wanted: continue
          let w = ctxFirstPositive(item, ["context_length", "n_ctx",
            "context_window"])
          if w > 0: result[id] = w
    except CatchableError:
      discard
  for m in wanted:
    if m in result: continue
    let show = localCtxPostJson(root & "/api/show", key, %*{"model": m})
    if not show.transportOk: break
    if show.code != 200: continue
    let w = ctxFromOllamaShow(show.body)
    if w > 0: result[m] = w

var systemOneHook*: proc (p: Profile, body: JsonNode): JsonNode {.closure.}
  ## Test seam: when set, `callSystemOne` answers from here instead of the
  ## network. Receives the fully-built request body so tests can assert the
  ## question set, and returns the parsed response object.

proc systemOneEndpoint*(p: Profile): string =
  ## The System One dialect's one endpoint: the provider base plus
  ## `/systemone`. Same base the chat path uses, so a verifier rides the
  ## provider section's url and key unchanged.
  requestUrl(p) & "/systemone"

proc callSystemOne*(p: Profile, state: string, questions: JsonNode,
    usage: var Usage): JsonNode =
  ## One decision request for a System One verifier (the Jev family):
  ## POST the state text plus a map of typed questions, get every answer
  ## back in a single forward pass — no chat surface, no streaming, no
  ## prose to paint. Returns the parsed response (its `answers` map is the
  ## verdict source; `usage` fills from the billing object). Non-200 and
  ## malformed bodies raise ApiError, which the goal check treats like any
  ## verifier failure: retry at the next turn boundary.
  let body = %*{"model": p.model, "state": state, "questions": questions}
  if systemOneHook != nil:
    return systemOneHook(p, body)
  let url = systemOneEndpoint(p)
  try:
    let client = newHttpClient(timeout = 20_000,
                               userAgent = modelUserAgent(),
                               sslContext = bundledSslContext())
    defer: client.close()
    # Same header set the chat transport sends (requestHeaders): auth
    # bearer, json content type, the 3code UA providers log.
    for (k, v) in requestHeaders(p, bearerFor(p), "application/json"):
      client.headers[k] = v
    let resp = client.request(url, httpMethod = HttpPost,
                              body = sanitizeUtf8($body))
    if resp.code.int != 200:
      raise newException(ApiError, providerErrorDetail(providerLabel(p),
        "HTTP " & $resp.code.int,
        resp.body[0 ..< min(200, resp.body.len)], resp.code.int))
    let j = parseJson(resp.body)
    if j.kind != JObject or j{"answers"} == nil or
        j{"answers"}.kind != JObject:
      raise newException(ApiError, "response has no answers object")
    let u = j{"usage"}
    if u != nil and u.kind == JObject:
      usage.promptTokens = u{"input_tokens"}.getInt
      usage.completionTokens = u{"output_tokens"}.getInt
      usage.totalTokens = usage.promptTokens + usage.completionTokens
    j
  except ApiError:
    raise
  except CatchableError as e:
    raise newException(ApiError, url & ": " & e.msg)

proc consumeSigintIdleExit*(): bool {.gcsafe.} =
  ## True once after an idle SIGINT; consumed so a later signal exits again.
  if sigintIdleExitFlag.load(moAcquire):
    sigintIdleExitFlag.store(false, moRelease)
    return true

proc clearSigintIdleExit*() {.gcsafe.} =
  ## Drop a SIGINT that arrived while a turn was running: it already did
  ## its job (cancelling that turn) and must not also quit at the prompt
  ## the turn returns to.
  sigintIdleExitFlag.store(false, moRelease)

var termSignalFlag: Atomic[cint]

proc recordTermSignal*(sig: cint): bool {.gcsafe.} =
  ## Record a termination signal (SIGTERM/SIGHUP) from signal context.
  ## Returns true for the first signal so the handler can wake the main
  ## thread for safe cleanup, and false on a repeat signal so the
  ## handler can escalate to immediate async-signal-safe teardown.
  {.cast(gcsafe).}:
    termSignalFlag.exchange(sig, moAcquireRelease) == 0

proc pendingTermSignal*(): cint {.gcsafe.} =
  ## Non-zero when SIGTERM/SIGHUP has arrived and the main thread should
  ## run normal cleanup and re-raise the signal.
  termSignalFlag.load(moAcquire)

proc installInterruptHook*() =
  setControlCHook(proc() {.noconv.} =
    requestTurnInterruptFromSignal()
    sigintIdleExitFlag.store(true, moRelease))
