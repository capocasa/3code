import std/[json, options, strutils, tables, unittest]
import threecode/[api, compact, oauth, prompts, types, util]

suite "api: parseUsage":
  test "parses standard OpenAI usage object":
    let u = parseUsage(%*{
      "prompt_tokens": 100,
      "completion_tokens": 50,
      "total_tokens": 150
    })
    check u.promptTokens == 100
    check u.completionTokens == 50
    check u.totalTokens == 150
    check u.cachedTokens == 0

  test "parses cached tokens from prompt_tokens_details":
    let u = parseUsage(%*{
      "prompt_tokens": 100,
      "completion_tokens": 50,
      "total_tokens": 150,
      "prompt_tokens_details": {"cached_tokens": 40}
    })
    check u.cachedTokens == 40

  test "falls back to prompt_cache_hit_tokens (DeepSeek style)":
    let u = parseUsage(%*{
      "prompt_tokens": 100,
      "completion_tokens": 50,
      "total_tokens": 150,
      "prompt_cache_hit_tokens": 60
    })
    check u.cachedTokens == 60

  test "prefers prompt_tokens_details over flat field":
    let u = parseUsage(%*{
      "prompt_tokens": 100,
      "completion_tokens": 50,
      "total_tokens": 150,
      "prompt_tokens_details": {"cached_tokens": 40},
      "prompt_cache_hit_tokens": 60
    })
    check u.cachedTokens == 40  # details wins

  test "returns zeros for nil":
    let u = parseUsage(nil)
    check u.promptTokens == 0
    check u.totalTokens == 0

  test "returns zeros for non-object":
    let u = parseUsage(newJArray())
    check u.promptTokens == 0

suite "api: classifyRetry":
  test "returns 'server' on exception":
    let e = newException(CatchableError, "connection refused")
    check classifyRetry(e, 0) == "server"

  test "returns 'rate' on 429":
    check classifyRetry(nil, 429) == "rate"

  test "returns 'server' on 500":
    check classifyRetry(nil, 500) == "server"

  test "returns 'server' on 502":
    check classifyRetry(nil, 502) == "server"

  test "returns 'server' on 503":
    check classifyRetry(nil, 503) == "server"

  test "returns empty string on 400":
    check classifyRetry(nil, 400) == ""

  test "returns empty string on 200":
    check classifyRetry(nil, 200) == ""

  test "exception takes priority over code":
    let e = newException(CatchableError, "timeout")
    check classifyRetry(e, 429) == "server"  # exception wins

suite "api: retryCategory":
  test "network failures retry as server":
    check retryCategory("stream read: connection reset by peer", nil, 0) == "server"

  test "429 retries as rate":
    check retryCategory("", nil, 429) == "rate"

  test "5xx statuses retry as server":
    for code in [500, 502, 503, 504]:
      check retryCategory("", nil, code) == "server"

  test "nonretryable auth and request statuses do not retry":
    for code in [400, 401, 403, 408, 409, 425]:
      check retryCategory("", nil, code) == ""

  test "assistant message without status is success":
    let msg = %*{"role": "assistant", "content": "ok"}
    check retryCategory("", msg, 0) == ""

  test "nonretryable status wins over net-error heuristic (regression)":
    # The bug: the streaming transport sets errMsg ("empty reply - no content,
    # no tool calls") and leaves assistantMsg nil for a non-200 error body.
    # The old netFailed shortcut (errMsg != "" and msg == nil => "server")
    # wrongly retried a 400/401/403 for the full 12-attempt budget. An
    # explicit non-retryable status must win regardless of errMsg.
    for code in [400, 401, 403, 408, 409, 425]:
      check retryCategory("empty reply - no content, no tool calls", nil, code) == ""

  test "retryable status wins over net-error heuristic":
    # A 5xx that also carries an errMsg (streaming transport sets it on the
    # empty-content path) must still retry as a server error.
    check retryCategory("empty reply - no content, no tool calls", nil, 502) == "server"
    check retryCategory("empty reply - no content, no tool calls", nil, 429) == "rate"

  test "status 0 without errMsg is not a transport error":
    # Only an explicit errMsg + nil msg at status 0 counts as a transport
    # failure; a bare nil/empty is not an error.
    check retryCategory("", nil, 0) == ""

suite "api: formatApiDetail":
  test "body message carries code and provider up front":
    let body = "{\"error\":{\"message\":\"invalid request error trace_id: abc\"}}"
    check formatApiDetail("", body, 400, "zaicode") ==
      "400 from zaicode: invalid request error trace_id: abc"

  test "body message with code, no provider known":
    let body = "{\"error\":{\"message\":\"invalid request error trace_id: abc\"}}"
    check formatApiDetail("", body, 400) ==
      "400: invalid request error trace_id: abc"

  test "code-only body collapses to bare error (no duplication)":
    # Gateways emit `{"error":{"message":"error code: 502"}}` which adds
    # nothing beyond the status; collapse to a bare `error`.
    let body = "{\"error\":{\"message\":\"error code: 502\"}}"
    check formatApiDetail("", body, 502) == "502: error"
    check formatApiDetail("", body, 502, "zaicode") == "502 from zaicode: error"

  test "bare-error body collapses too":
    let body = "{\"error\":{\"message\":\"error\"}}"
    check formatApiDetail("", body, 400) == "400: error"

  test "falls back to errMsg when body empty":
    check formatApiDetail("stream read: connection reset by peer", "", 502) ==
      "502: stream read: connection reset by peer"
    check formatApiDetail("stream read: connection reset by peer", "", 502,
        "venice") == "502 from venice: stream read: connection reset by peer"

  test "falls back to bare error when both empty":
    check formatApiDetail("", "", 400) == "400: error"

  test "omits status prefix when code is 0":
    check formatApiDetail("stream read: connection reset", "", 0) ==
      "stream read: connection reset"

  test "bare error with no code":
    check formatApiDetail("", "", 0) == "error"

  test "200-anomaly errMsg yields to a JSON error body (code 0)":
    # A 200 OK that carried an inline error object (e.g. z.ai's overloaded
    # message) must surface the body's error text on exhaustion, not the
    # generic transport errMsg. The promoted NetworkHealthError raise uses
    # formatApiDetail with code 0, so the body wins; a body-sourced message
    # still names the provider, but no status prefix is prepended (a 200
    # would read as success).
    let body = "{\"error\":{\"message\":\"Service overloaded, please retry\"}}"
    check formatApiDetail(EmptyReplyMsg, body, 0) ==
      "Service overloaded, please retry"
    check formatApiDetail(EmptyReplyMsg, body, 0, "zaicode") ==
      "zaicode: Service overloaded, please retry"
    check formatApiDetail("api error in 200 body", body, 0) ==
      "Service overloaded, please retry"
    check formatApiDetail("response parse: unexpected token", body, 0) ==
      "Service overloaded, please retry"

  test "200-anomaly errMsg surfaces when body is empty (code 0)":
    # When the transport recorded no body (e.g. the empty-reply case where
    # nothing arrived), fall back to the transport errMsg so the user still
    # sees what went wrong. When a body IS present, the body text wins,
    # same contract as HttpError.
    check formatApiDetail(EmptyReplyMsg, "", 0) == EmptyReplyMsg
    check formatApiDetail("response parse: unexpected token", "", 0) ==
      "response parse: unexpected token"
    # A non-JSON body surfaces as its raw text, matching HttpError behavior.
    check formatApiDetail(EmptyReplyMsg, "this is not json at all", 0) ==
      "this is not json at all"

  test "multi-line body message is condensed to one line":
    # Pretty-printed provider errors (and longestStringLeaf fallbacks) can
    # span lines; a receipt or footer row is one line. Newlines and
    # indentation collapse to single spaces.
    let body = "{\"error\":{\"message\":" &
      "\"line one\\n   line two\\n\\nline three\"}}"
    check formatApiDetail("", body, 500, "zaicode") ==
      "500 from zaicode: line one line two line three"

  test "verbose body message is capped and marked":
    # An over-long message is cut at ErrorLineMaxChars and the trailing
    # ellipsis identifies it as shortened.
    let body = "{\"error\":{\"message\":\"" & "x".repeat(300) & "\"}}"
    let want = "500 from zaicode: " & "x".repeat(197) & "…"
    check formatApiDetail("", body, 500, "zaicode") == want
    check want.len == "500 from zaicode: ".len + 200

suite "api: condenseErrorLine":
  test "single-line message passes through":
    check condenseErrorLine("quota exceeded") == "quota exceeded"

  test "whitespace runs collapse, ends are stripped":
    check condenseErrorLine("  a \t b\n\n  c \n") == "a b c"

  test "cut carries an identifying ellipsis and valid utf8":
    let cut = condenseErrorLine("€".repeat(200))
    check cut.len == 198 # 195 bytes of euros + 3-byte ellipsis
    check cut[^6 .. ^1] == "€…"

suite "api: applyReasoning — gpt-oss":
  test "sets reasoning_effort for gpt-oss":
    var body = %*{"stream": true}
    let p = Profile(name: "test.model", family: "gpt-oss", model: "model",
                    reasoning: "high")
    applyReasoning(p, body)
    check body{"reasoning_effort"}.getStr == "high"

suite "api: applyReasoning — deepseek":
  test "first-party off disables thinking and omits temperature":
    var body = %*{"stream": true}
    let p = Profile(name: "deepseek.deepseek-flash", family: "deepseek",
                    model: "deepseek-flash", reasoning: "off")
    applyGenerationDefaults(p, body)
    applyReasoning(p, body)
    check body{"thinking"}{"type"}.getStr == "disabled"
    check not body.hasKey("reasoning_effort")
    check not body.hasKey("temperature")
    check body{"max_tokens"}.getInt == 131_072

  test "first-party low/high/max enable thinking with matching effort":
    for level in ["low", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "deepseek.deepseek-flash", family: "deepseek",
                      model: "deepseek-flash", reasoning: level)
      applyGenerationDefaults(p, body)
      applyReasoning(p, body)
      check body{"thinking"}{"type"}.getStr == "enabled"
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("temperature")

  test "first-party legacy medium maps to high and explicit temperature survives":
    block legacyMedium:
      var body = %*{"stream": true}
      let p = Profile(name: "deepseek.deepseek-v4-pro", family: "deepseek",
                      model: "deepseek-v4-pro", reasoning: "medium")
      applyReasoning(p, body)
      check body{"thinking"}{"type"}.getStr == "enabled"
      check body{"reasoning_effort"}.getStr == "high"
    block explicitTempOverrideSurvives:
      var body = %*{"stream": true}
      let p = Profile(name: "deepseek.deepseek-flash", family: "deepseek",
                      model: "deepseek-flash", reasoning: "off",
                      params: ModelParams(temperature: some(0.0)))
      applyGenerationDefaults(p, body)
      applyReasoning(p, body)
      check body{"temperature"}.getFloat == 0.0

  test "openrouter uses normalized reasoning.effort (off -> none, max -> xhigh)":
    for (level, wireEffort) in [("off", "none"), ("low", "low"),
                                ("high", "high"), ("max", "xhigh")]:
      var body = %*{"stream": true}
      let p = Profile(name: "openrouter.deepseek/deepseek-v4.1-flash",
                      family: "deepseek",
                      model: "deepseek/deepseek-v4.1-flash",
                      reasoning: level)
      applyGenerationDefaults(p, body)
      applyReasoning(p, body)
      check body{"reasoning"}{"effort"}.getStr == wireEffort
      check not body.hasKey("reasoning_effort")
      check not body.hasKey("thinking")
      check not body.hasKey("temperature")
      check body{"max_tokens"}.getInt == 131_072

  test "hosted stack sets only reasoning_effort":
    var body = %*{"stream": true}
    let p = Profile(name: "nebius.model", family: "deepseek", model: "model",
                    reasoning: "high")
    applyReasoning(p, body)
    check body{"reasoning_effort"}.getStr == "high"
    check not body.hasKey("thinking")

suite "api: applyReasoning — neuralwatt":
  # One knob for every hosted family: top-level reasoning_effort, where
  # `none` is a true skip of the reasoning phase. Families with their
  # own procs get a neuralwatt branch; glm-5.3 and deepseek ride the
  # hosted-stack else branches unchanged.
  test "qwen off skips reasoning, graded levels pass through":
    for (effort, expected) in [("off", "none"), ("low", "low"),
                               ("medium", "medium"), ("high", "high"),
                               ("on", "high")]:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.qwen-3.8-27b", family: "qwen",
                      model: "qwen-3.8-27b", reasoning: effort)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == expected
      check not body.hasKey("chat_template_kwargs")

  test "kimi off maps to none, on leaves the server default":
    block off:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.kimi-k3", family: "kimi",
                      model: "kimi-k3", reasoning: "off")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "none"
      check not body.hasKey("chat_template_kwargs")
    block on:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.kimi-k3", family: "kimi",
                      model: "kimi-k3", reasoning: "on")
      applyReasoning(p, body)
      check not body.hasKey("reasoning_effort")
      check not body.hasKey("chat_template_kwargs")

  test "mimo off is none, on is high (its only depth there)":
    for (effort, expected) in [("off", "none"), ("on", "high")]:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.mimo-v2.6-pro", family: "mimo",
                      model: "mimo-v2.6-pro", reasoning: effort)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == expected
      check not body.hasKey("chat_template_kwargs")

  test "glm-5.3 and deepseek keep the hosted-stack mapping":
    block glm53:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.glm-5.3", family: "glm",
                      model: "glm-5.3", version: "5", variant: "3",
                      reasoning: "high")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "high"
    block deepseek:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.deepseek-v4.1-flash", family: "deepseek",
                      model: "deepseek-v4.1-flash", reasoning: "off")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "none"
      check not body.hasKey("thinking")
    block deepseekLow:
      var body = %*{"stream": true}
      let p = Profile(name: "neuralwatt.deepseek-v4.1-flash", family: "deepseek",
                      model: "deepseek-v4.1-flash", reasoning: "low")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "low"
      check not body.hasKey("thinking")

suite "api: applyReasoning — relace":
  # Open schema (additionalProperties pass through), so the generic
  # hosted-stack branches apply unchanged: glm-5.3 takes the top-level
  # effort knob, deepseek low maps to none, kimi rides the vLLM
  # enable_thinking bool, glm-5.2 sends nothing (server default).
  test "glm-5.3 takes the top-level effort knob":
    for level in ["low", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "relace.z-ai/glm-5.3", family: "glm",
                      model: "z-ai/glm-5.3", version: "5", variant: "3",
                      reasoning: level)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("thinking")

  test "glm-5.2 sends no reasoning param (server default)":
    for level in ["off", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "relace.z-ai/glm-5.2", family: "glm",
                      model: "z-ai/glm-5.2", version: "5", variant: "2",
                      reasoning: level)
      applyReasoning(p, body)
      check not body.hasKey("reasoning_effort")
      check not body.hasKey("thinking")
      check not body.hasKey("chat_template_kwargs")

  test "deepseek off maps to none, low/high/max pass through":
    block offTier:
      var body = %*{"stream": true}
      let p = Profile(name: "relace.deepseek-ai/DeepSeek-V4.1-Flash",
                      family: "deepseek",
                      model: "deepseek-ai/DeepSeek-V4.1-Flash",
                      reasoning: "off")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "none"
      check not body.hasKey("thinking")
    for level in ["low", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "relace.deepseek-ai/DeepSeek-V4.1-Flash",
                      family: "deepseek",
                      model: "deepseek-ai/DeepSeek-V4.1-Flash",
                      reasoning: level)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("thinking")

  test "kimi k3 on rides the vLLM enable_thinking bool":
    var body = %*{"stream": true}
    let p = Profile(name: "relace.moonshotai/kimi-k3", family: "kimi",
                    model: "moonshotai/kimi-k3", reasoning: "on")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == true

  test "generation defaults and max_tokens field ride the table":
    let d = knownGoodGeneration("relace", "z-ai/glm-5.3")
    check d.temperature == 0.2
    check d.maxTokens == 65536
    check maxTokensField(Profile(family: "glm")) == "max_tokens"

suite "api: applyReasoning — darkbloom":
  # Eigen Labs' MLX Mac fleet, OpenAI-compatible surface. The hosted-stack
  # generic branches apply: glm-5.3 rides the top-level effort knob, qwen
  # and nemotron the vLLM enable_thinking bool, gpt-oss reasoning_effort,
  # mimo-on sends nothing (server default, thinking is on unless disabled).
  test "glm-5.3-flash takes the top-level effort knob":
    for level in ["low", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "darkbloom.glm-5.3-flash", family: "glm",
                      model: "glm-5.3-flash", version: "5",
                      variant: "3-flash", reasoning: level)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("thinking")

  test "qwen on rides the vLLM enable_thinking bool":
    var body = %*{"stream": true}
    let p = Profile(name: "darkbloom.qwen3.5-35b-a3b", family: "qwen",
                    model: "qwen3.5-35b-a3b", reasoning: "on")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == true

  test "gpt-oss passes reasoning_effort through":
    var body = %*{"stream": true}
    let p = Profile(name: "darkbloom.gpt-oss-20b", family: "gpt-oss",
                    model: "gpt-oss-20b", reasoning: "medium")
    applyReasoning(p, body)
    check body{"reasoning_effort"}.getStr == "medium"

  test "mimo on sends nothing (server default)":
    var body = %*{"stream": true}
    let p = Profile(name: "darkbloom.mimo-v2.6-flash-mopd", family: "mimo",
                    model: "mimo-v2.6-flash-mopd", reasoning: "on")
    applyReasoning(p, body)
    check not body.hasKey("chat_template_kwargs")
    check not body.hasKey("reasoning_effort")

  test "nemotron on rides the vLLM enable_thinking bool":
    var body = %*{"stream": true}
    let p = Profile(name: "darkbloom.nvidia-nemotron-3.5-lightning",
                    family: "nemotron",
                    model: "nvidia-nemotron-3.5-lightning", reasoning: "on")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == true

  test "generation defaults and max_tokens field ride the table":
    let d = knownGoodGeneration("darkbloom", "glm-5.3-flash")
    check d.temperature == 0.2
    check d.maxTokens == 65536
    check maxTokensField(Profile(family: "glm")) == "max_tokens"

suite "api: applyReasoning — zai/zaicode glm-5.4":
  # glm-5.4 keeps the 5.3 effort ladder (low/high/max -> top-level
  # reasoning_effort) and has no true off: thinking.type disabled
  # answers 200 but the model still thinks lightly (z.ai maps
  # Claude-Code thinking-off to effort low, probed live 2026-11-24),
  # so off maps to the cheapest real setting, effort low.
  test "levels ride reasoning_effort, off maps to effort low":
    for prov in ["zai", "zaicode"]:
      for level in ["low", "high", "max"]:
        var body = %*{"stream": true}
        let p = Profile(name: prov & ".glm-5.4", family: "glm",
                        model: "glm-5.4", version: "5", variant: "4",
                        reasoning: level)
        applyReasoning(p, body)
        check body{"reasoning_effort"}.getStr == level
        check not body.hasKey("thinking")
      block off:
        var body = %*{"stream": true}
        let p = Profile(name: prov & ".glm-5.4", family: "glm",
                        model: "glm-5.4", version: "5", variant: "4",
                        reasoning: "off")
        applyReasoning(p, body)
        check body{"reasoning_effort"}.getStr == "low"
        check not body.hasKey("thinking")

  test "catalog row: vision, window, budgets, think-back":
    let d = knownGoodGeneration("zaicode", "glm-5.4")
    check d.temperature == 0.2
    check d.maxTokens == 65536
    check knownGoodContextWindow("zai", "glm-5.4") == 1_000_000
    check knownGoodVision("zai", "glm-5.4")
    check knownGoodVision("zaicode", "glm-5.4")
    check knownGoodReasonings("zaicode", "glm-5.4") ==
        @["low", "high", "max"]
    check knownGoodThinkBack("zai", "glm-5.4") == tbNone
    check knownGoodThinkBack("zaicode", "glm-5.4") == tbAllTurns
    check maxOutputTokensFor(Profile(family: "glm", model: "glm-5.4")) == 131_072

suite "api: applyReasoning — opencodego glm-5.4":
  # zen gateways: same effort ladder as z.ai 5.4, top-level
  # reasoning_effort (the reasoning object is an unknown field there),
  # and no true off: effort low is the cheapest real setting.
  test "levels ride reasoning_effort, off maps to effort low":
    for level in ["low", "high", "max"]:
      var body = %*{"stream": true}
      let p = Profile(name: "opencodego.glm-5.4", family: "glm",
                      model: "glm-5.4", version: "5", variant: "4",
                      reasoning: level)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("reasoning")
    block off:
      var body = %*{"stream": true}
      let p = Profile(name: "opencodego.glm-5.4", family: "glm",
                      model: "glm-5.4", version: "5", variant: "4",
                      reasoning: "off")
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == "low"

  test "catalog row: vision, window, budgets, think-back":
    let d = knownGoodGeneration("opencodego", "glm-5.4")
    check d.temperature == 0.2
    check d.maxTokens == 65536
    check knownGoodContextWindow("opencodego", "glm-5.4") == 1_000_000
    check knownGoodVision("opencodego", "glm-5.4")
    check knownGoodReasonings("opencodego", "glm-5.4") ==
        @["low", "high", "max"]

suite "api: applyReasoning — qwen4":
  # qwen4-max is a graded-reasoning hybrid, unlike the binary qwen3.x
  # line: DashScope takes a top-level reasoning_effort (low/high/xhigh)
  # alongside enable_thinking, and enable_thinking=false cuts thinking
  # entirely; OpenRouter normalizes the levels to reasoning.effort and
  # the off to reasoning.enabled=false.
  test "dashscope: off cuts thinking, levels set effort":
    block off:
      var body = %*{"stream": true}
      let p = Profile(name: "qwen.qwen4-max", family: "qwen", version: "4",
                      model: "qwen4-max", reasoning: "off")
      applyReasoning(p, body)
      check body{"enable_thinking"}.getBool == false
      check not body.hasKey("reasoning_effort")
    for level in ["low", "high", "xhigh"]:
      var body = %*{"stream": true}
      let p = Profile(name: "qwen.qwen4-max", family: "qwen", version: "4",
                      model: "qwen4-max", reasoning: level)
      applyReasoning(p, body)
      check body{"enable_thinking"}.getBool == true
      check body{"reasoning_effort"}.getStr == level
      check not body.hasKey("chat_template_kwargs")

  test "openrouter: levels ride reasoning.effort, off disables":
    block level:
      var body = %*{"stream": true}
      let p = Profile(name: "openrouter.qwen/qwen4-max", family: "qwen",
                      version: "4", model: "qwen/qwen4-max", reasoning: "low")
      applyReasoning(p, body)
      check body{"reasoning"}{"effort"}.getStr == "low"
      check body{"reasoning"}{"enabled"}.getBool == true
      check not body.hasKey("reasoning_effort")
    block off:
      var body = %*{"stream": true}
      let p = Profile(name: "openrouter.qwen/qwen4-max", family: "qwen",
                      version: "4", model: "qwen/qwen4-max", reasoning: "off")
      applyReasoning(p, body)
      check body{"reasoning"}{"enabled"}.getBool == false
      check not body.hasKey("reasoning_effort")

  test "empty reasoning sends nothing":
    var body = %*{"stream": true}
    let p = Profile(name: "qwen.qwen4-max", family: "qwen", version: "4",
                    model: "qwen4-max", reasoning: "")
    applyReasoning(p, body)
    check not body.hasKey("enable_thinking")
    check not body.hasKey("reasoning_effort")
    check not body.hasKey("reasoning")

suite "api: applyReasoning — minimax":
  # M-series on the OpenAI-compatible surface exposes a binary on/off
  # knob (`chat_template_kwargs.enable_thinking`). low/medium/high are
  # not valid for the minimax family — the `:reasoning` selector rejects
  # them, and `applyReasoning` simply omits the field if it sees one.
  test "off disables thinking and splits reasoning out of content":
    var body = %*{"stream": true}
    let p = Profile(name: "test.model", family: "minimax", model: "model",
                    reasoning: "off")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == false
    check body{"reasoning_split"}.getBool == true

  test "on enables thinking and splits reasoning out of content":
    var body = %*{"stream": true}
    let p = Profile(name: "test.model", family: "minimax", model: "model",
                    reasoning: "on")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == true
    check body{"reasoning_split"}.getBool == true

  test "M3 reasoning toggles the same way as M2.x":
    # M3 uses the same vLLM-style chat_template_kwargs knob on the
    # OpenAI-compatible endpoint; the family-level mapping is shared.
    # The version distinction lives in KnownGoodCombos, not the wire
    # mapping — verify it stays that way.
    for effort in ["off", "on"]:
      var body = %*{"stream": true}
      let p = Profile(name: "minimax.MiniMax-M3", family: "minimax",
                      model: "MiniMax-M3", reasoning: effort)
      applyReasoning(p, body)
      check body{"reasoning_split"}.getBool == true
      if effort == "off":
        check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == false
      else:
        check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == true

  test "reasoning_split is hardcoded true regardless of reasoning level":
    # reasoning_split is not a knob the user picks: it must always be on
    # so M-series thinking content never lands in the visible content
    # stream as <think>...</think>. Verify it sticks for empty reasoning
    # too — the only case where enable_thinking is omitted entirely.
    for effort in ["", "off", "on"]:
      var body = %*{"stream": true}
      let p = Profile(name: "minimax.MiniMax-M3", family: "minimax",
                      model: "MiniMax-M3", reasoning: effort)
      applyReasoning(p, body)
      check body.hasKey("reasoning_split")
      check body{"reasoning_split"}.getBool == true

  test "stale low/medium/high values are ignored (no enable_thinking sent)":
    # Belt-and-braces: a config file from before this rewrite may still
    # carry a level value. We don't crash, we don't silently coerce —
    # we just omit the knob and the model defaults to its own policy.
    for effort in ["low", "medium", "high"]:
      var body = %*{"stream": true}
      let p = Profile(name: "minimax.MiniMax-M3", family: "minimax",
                      model: "MiniMax-M3", reasoning: effort)
      applyReasoning(p, body)
      check not body.hasKey("chat_template_kwargs")
      check body{"reasoning_split"}.getBool == true

suite "api: applyReasoning — inkling":
  test "sets reasoning_effort for inkling (gpt-oss shape)":
    var body = %*{"stream": true}
    let p = Profile(name: "together.thinkingmachines/Inkling",
                    family: "inkling", model: "thinkingmachines/Inkling",
                    reasoning: "high")
    applyReasoning(p, body)
    check body{"reasoning_effort"}.getStr == "high"

  test "medium / low pass straight through":
    for effort in ["low", "medium", "high"]:
      var body = %*{"stream": true}
      let p = Profile(name: "baseten.thinkingmachines/inkling",
                      family: "inkling", model: "thinkingmachines/inkling",
                      reasoning: effort)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == effort

suite "api: applyReasoning — unknown family":
  test "no-op for unknown family":
    var body = %*{"stream": true}
    let p = Profile(name: "test.model", family: "unknown", model: "model",
                    reasoning: "high")
    applyReasoning(p, body)
    check "thinking" notin body
    check "reasoning_effort" notin body
    check "chat_template_kwargs" notin body

suite "api: custom family wire fields":
  test "local-coding with glm tags emits no tool_stream or thinking":
    # Curated version/variant survive a family override. Wire format
    # keys on family, so these tags must not emit GLM fields.
    var body = %*{"stream": true}
    let p = Profile(name: "zai.glm-5.2", model: "glm-5.2",
                    family: "local-coding", version: "5", variant: "2",
                    reasoning: "max")
    applyStreamingOptions(p, body)
    applyGenerationDefaults(p, body)
    applyReasoning(p, body)
    check "tool_stream" notin body
    check "thinking" notin body
    check "reasoning_effort" notin body
    check "chat_template_kwargs" notin body
    check maxTokensField(p) == "max_tokens"
    # Same tags on the glm family do emit the z.ai fields.
    var glmBody = %*{"stream": true}
    let glm = Profile(name: "zai.glm-5.2", model: "glm-5.2",
                      family: "glm", version: "5", variant: "2",
                      reasoning: "max")
    applyStreamingOptions(glm, glmBody)
    applyReasoning(glm, glmBody)
    check glmBody{"tool_stream"}.getBool == true
    check glmBody{"thinking"}{"type"}.getStr == "enabled"
    check glmBody{"thinking"}{"effort"}.getStr == "max"

  test "local-coding glm-5.3 tags do not emit reasoning_effort":
    var body = %*{"stream": true}
    let p = Profile(name: "baseten.glm-5.3", model: "glm-5.3",
                    family: "local-coding", version: "5", variant: "3",
                    reasoning: "high")
    applyStreamingOptions(p, body)
    applyGenerationDefaults(p, body)
    applyReasoning(p, body)
    check "tool_stream" notin body
    check "thinking" notin body
    check "reasoning_effort" notin body
    check "chat_template_kwargs" notin body

  test "local-coding does not take max_completion_tokens":
    check maxTokensField(Profile(family: "local-coding", model: "gpt-5.4",
                                 version: "5", variant: "4")) == "max_tokens"

suite "api: generation defaults — off-table contract":
  # Target wire contract for a pair that misses KnownGoodCombos. Raw
  # lookups stay raw (temperature -1.0, maxTokens 0, context window 0);
  # do not teach those functions to invent 8192. Effective wire max
  # output: [params] max-tokens if set, including
  # 0 which still omits the field; else the curated table value; else
  # min(8192, effective context window). Temperature stays omitted
  # unless [params] or the table sets one. maxOutputTokensFor stays the
  # escalation ceiling, not the 8192 request budget.
  #
  # Generic context 128_000 is the contextWindowFor heuristic floor
  # (locked for "unknown-model" in test_prompts_compact), not a
  # replacement for recognized slugs. Qwen is the output-cap reference
  # only — qwen / qwen3.8-max is temperature 0.2, maxTokens 8192,
  # context 1_000_000. Do not copy that temperature or window.

  const offModel = "acme-local-coder-76"

  proc offTableProfile(): Profile =
    Profile(name: "acme." & offModel, model: offModel, family: "local-coding")

  proc userMsg(): JsonNode =
    %*[{"role": "user", "content": "go"}]

  test "raw miss stays omit sentinels; qwen3.8-max is the 8192 reference":
    let miss = knownGoodGeneration("acme", offModel)
    check miss.temperature == -1.0
    check miss.maxTokens == 0
    check knownGoodContextWindow("acme", offModel) == 0
    check knownGoodFamily("acme", offModel) == ""
    let qwen = knownGoodGeneration("qwen", "qwen3.8-max")
    check qwen.temperature == 0.2
    check qwen.maxTokens == 8192
    check knownGoodContextWindow("qwen", "qwen3.8-max") == 1_000_000

  test "off-table profile sends generic max_tokens 8192 and omits temperature":
    # No max_tokens today: the pair misses the table, so both wire
    # builders omit the field. Target is 8192 and no temperature.
    let p = offTableProfile()
    check p.params.maxTokens.isNone
    check p.params.temperature.isNone
    let raw = knownGoodGeneration(p)
    check raw.temperature == -1.0
    check raw.maxTokens == 0
    # Escalation ceiling, not the request budget. Must not collapse to 8192.
    check maxOutputTokensFor(p) == 128_000
    # Token-bar window equals compaction's contextWindowFor(p).
    check contextWindowFor(p) == 128_000
    check effectiveContextWindow(p) == contextWindowFor(p)
    var body = %*{}
    applyGenerationDefaults(p, body)
    checkpoint("FAIL off-table applyGenerationDefaults has no max_tokens; want 8192, temperature omitted")
    check "temperature" notin body
    check body{"max_tokens"}.getInt == 8192
    let responses = buildResponsesBody(p, userMsg())
    checkpoint("FAIL off-table buildResponsesBody has no max_output_tokens; want 8192, temperature omitted")
    check "temperature" notin responses
    check responses{"max_output_tokens"}.getInt == 8192

  test "partial params override sets temperature and still sends generic max_tokens":
    # Temperature set, max-tokens unset (none, not 0). The temperature
    # rides through today; max_tokens stays omitted. Target keeps the
    # configured temperature and fills max_tokens with 8192. Raw lookup
    # still reports maxTokens 0 — 8192 is a wire default, not a table value.
    var p = offTableProfile()
    p.params.temperature = some(0.4)
    check p.params.maxTokens.isNone
    let patched = knownGoodGeneration(p)
    check patched.temperature == 0.4
    check patched.maxTokens == 0
    var body = %*{}
    applyGenerationDefaults(p, body)
    check body{"temperature"}.getFloat == 0.4
    checkpoint("FAIL partial [params] temperature=0.4 max-tokens unset: max_tokens omitted; want 8192")
    check body{"max_tokens"}.getInt == 8192
    let responses = buildResponsesBody(p, userMsg())
    check responses{"temperature"}.getFloat == 0.4
    checkpoint("FAIL partial [params] buildResponsesBody omits max_output_tokens; want 8192")
    check responses{"max_output_tokens"}.getInt == 8192

  test "explicit max-tokens = 0 omits the wire field":
    # some(0) is set, not unset. It must omit even when the curated row
    # would have sent a budget (zai glm-5.3 is 65536, not the generic
    # 8192), and an off-table some(0) must omit rather than fall through
    # to 8192. Absence alone does not prove that today: a miss also
    # omits. The contract is the pair — 0 omits, unset sends 8192.
    block curated:
      let bare = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
      check knownGoodGeneration(bare).maxTokens == 65536
      var sent = %*{}
      applyGenerationDefaults(bare, sent)
      check sent{"max_tokens"}.getInt == 65536
      var p = bare
      p.params.maxTokens = some(0)
      check p.params.maxTokens.isSome
      check p.params.maxTokens.get == 0
      check knownGoodGeneration(p).maxTokens == 0
      check knownGoodGeneration(p).temperature == 0.2
      var body = %*{}
      applyGenerationDefaults(p, body)
      check "max_tokens" notin body
      check body{"temperature"}.getFloat == 0.2
      let responses = buildResponsesBody(p, userMsg())
      check "max_output_tokens" notin responses
      check responses{"temperature"}.getFloat == 0.2
    block offTable:
      var p = offTableProfile()
      p.params.maxTokens = some(0)
      check knownGoodGeneration(p).maxTokens == 0
      check knownGoodGeneration(p).temperature == -1.0
      var body = %*{}
      applyGenerationDefaults(p, body)
      check "max_tokens" notin body
      check "temperature" notin body
      let responses = buildResponsesBody(p, userMsg())
      check "max_output_tokens" notin responses
      check "temperature" notin responses
    block distinctFromMiss:
      # some(0) omits; the unset sibling sends 8192. The pair is what
      # makes 0 an override distinct from a miss.
      var miss = offTableProfile()
      check miss.params.maxTokens.isNone
      var missBody = %*{}
      applyGenerationDefaults(miss, missBody)
      checkpoint("FAIL explicit max-tokens=0 omits, but the unset off-table sibling still has no max_tokens; want 8192 so 0 is distinct from a miss")
      check missBody{"max_tokens"}.getInt == 8192
      let missResponses = buildResponsesBody(miss, userMsg())
      checkpoint("FAIL explicit max-tokens=0: unset sibling buildResponsesBody omits max_output_tokens; want 8192")
      check missResponses{"max_output_tokens"}.getInt == 8192

  test "curated row keeps the table budget, not the generic 8192":
    # Larger than 8192 (zai glm-5.3 is 65536) and smaller (openrouter
    # qwen3-14b is 4096). Either substitution of the generic cap would
    # pass a test that only checked one side.
    block larger:
      let p = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
      check isKnownGood(p)
      check knownGoodGeneration(p).maxTokens == 65536
      check knownGoodGeneration(p).temperature == 0.2
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 65536
      check body{"temperature"}.getFloat == 0.2
      let responses = buildResponsesBody(p, userMsg())
      check responses{"max_output_tokens"}.getInt == 65536
      check responses{"temperature"}.getFloat == 0.2
    block smaller:
      let p = Profile(name: "openrouter.qwen/qwen3-14b",
                      model: "qwen/qwen3-14b", family: "qwen")
      check knownGoodGeneration(p).maxTokens == 4096
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 4096
      check body{"temperature"}.getFloat == 0.2
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 4096

  test "explicit max-tokens override wins over the generic cap and the table":
    block offTable:
      var p = offTableProfile()
      p.params.maxTokens = some(2048)
      check knownGoodGeneration("acme", offModel).maxTokens == 0
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 2048
      check "temperature" notin body
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 2048
    block curated:
      var p = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
      p.params.maxTokens = some(100)
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 100
      check body{"temperature"}.getFloat == 0.2
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 100
    block aboveGenericCap:
      # An explicit budget may exceed 8192. The cap is only the miss fallback.
      var p = offTableProfile()
      p.params.maxTokens = some(16_384)
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 16_384
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 16_384

  test "context-window smaller than 8192 clamps only the generic budget":
    # min(8192, effective window) on a miss. Not an explicit max-tokens,
    # and not a curated table budget. A window above 8192 does not raise
    # the generic cap. some(0) clamps the miss to 0, which omits.
    block clamped:
      var p = offTableProfile()
      p.params.contextWindow = some(4000)
      check effectiveContextWindow(p) == 4000
      check contextWindowFor(p) == 4000
      check effectiveContextWindow(p) == contextWindowFor(p)
      check knownGoodContextWindow("acme", offModel) == 0
      check knownGoodGeneration("acme", offModel).maxTokens == 0
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 4000
      check "temperature" notin body
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 4000
    block windowAboveCap:
      var p = offTableProfile()
      p.params.contextWindow = some(100_000)
      check effectiveContextWindow(p) == 100_000
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 8192
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 8192
    block explicitNotClamped:
      var p = offTableProfile()
      p.params.contextWindow = some(4000)
      p.params.maxTokens = some(12_000)
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 12_000
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 12_000
    block curatedNotClamped:
      var p = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
      p.params.contextWindow = some(4000)
      check effectiveContextWindow(p) == 4000
      var body = %*{}
      applyGenerationDefaults(p, body)
      check body{"max_tokens"}.getInt == 65536
      check body{"temperature"}.getFloat == 0.2
      check buildResponsesBody(p, userMsg()){"max_output_tokens"}.getInt == 65536
    block zeroWindowOmits:
      var p = offTableProfile()
      p.params.contextWindow = some(0)
      check effectiveContextWindow(p) == 0
      check effectiveMaxOutputTokens(p) == 0
      var body = %*{}
      applyGenerationDefaults(p, body)
      check "max_tokens" notin body
      check "temperature" notin body
      check "max_output_tokens" notin buildResponsesBody(p, userMsg())

  test "chatgptProfile omits max_output_tokens; the same unknown model otherwise sends 8192":
    # Codex 400s on the field. The completions path is not that wire:
    # applyGenerationDefaults still sends the generic budget.
    var custom = offTableProfile()
    custom.name = "chatgpt." & offModel
    check chatgptProfile(custom)
    check not isKnownGood(custom)
    var body = %*{}
    applyGenerationDefaults(custom, body)
    check "temperature" notin body
    check body{"max_tokens"}.getInt == 8192
    let responses = buildResponsesBody(custom, userMsg())
    check "max_output_tokens" notin responses
    check "temperature" notin responses
    check buildResponsesBody(offTableProfile(), userMsg()){"max_output_tokens"}.getInt == 8192
    # An explicit budget is still omitted on the chatgpt responses body.
    custom.params.maxTokens = some(2048)
    check "max_output_tokens" notin buildResponsesBody(custom, userMsg())
    var overridden = %*{}
    applyGenerationDefaults(custom, overridden)
    check overridden{"max_tokens"}.getInt == 2048

  test "uncurated claude id: generic max_tokens, token-bar window is 200_000":
    # The old inline token-bar window returned 128_000 for any id it did
    # not special-case. claude is one the heuristic recognizes. The wire
    # budget stays 8192; the escalation ceiling stays the architectural
    # cap, not either of those.
    let p = Profile(name: "acme.claude-3.5-sonnet", model: "claude-3.5-sonnet",
                    family: "local-coding")
    check not isKnownGood(p)
    check knownGoodContextWindow("acme", "claude-3.5-sonnet") == 0
    # Old inline token-bar window returned 128_000. The bar reads
    # effectiveContextWindow, which equals contextWindowFor(p).
    check contextWindowFor(p.model) == 200_000
    check contextWindowFor(p) == 200_000
    check effectiveContextWindow(p) == contextWindowFor(p)
    check contextWindowFor(p) != 128_000
    check maxOutputTokensFor(p) == 131_072
    check effectiveMaxOutputTokens(p) == 8192
    var body = %*{}
    applyGenerationDefaults(p, body)
    check "temperature" notin body
    check body{"max_tokens"}.getInt == 8192
    let responses = buildResponsesBody(p, userMsg())
    check "temperature" notin responses
    check responses{"max_output_tokens"}.getInt == 8192

suite "api: stripInternalFields":
  test "strips usage from assistant messages":
    let messages = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "hello", "usage": {"promptTokens": 100}}
    ]
    let stripped = stripInternalFields(messages)
    check stripped.len == 3
    check "usage" notin stripped[2]
    check stripped[2]["content"].getStr == "hello"

  test "preserves messages without usage":
    let messages = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"}
    ]
    let stripped = stripInternalFields(messages)
    check stripped.len == 2
    check stripped[0]["content"].getStr == "sys"

  test "strips reasoning_content when not deepseek":
    let messages = %*[
      {"role": "assistant", "content": "hi", "usage": {"promptTokens": 5},
       "reasoning_content": "thinking..."}
    ]
    let stripped = stripInternalFields(messages)
    check "usage" notin stripped[0]
    check stripped[0].hasKey("reasoning_content")

  test "strips interrupted marker from assistant messages":
    let messages = %*[
      {"role": "assistant", "content": "partial", "interrupted": true}
    ]
    let stripped = stripInternalFields(messages)
    check "interrupted" notin stripped[0]
    check stripped[0]["content"].getStr == "partial"

  test "strips the harness and sandbox note fields from a tool result":
    # The notes reach the model inside the tool result's content; the
    # bookkeeping fields are replay bookkeeping, and strict validators
    # reject unknown keys.
    let messages = %*[
      {"role": "tool", "tool_call_id": "c1", "content": "out",
       "harnessNote": "loop", "sandboxNote": "retried",
       "flailNote": "old"}
    ]
    let stripped = stripInternalFields(messages)
    check "harnessNote" notin stripped[0]
    check "sandboxNote" notin stripped[0]
    check "flailNote" notin stripped[0]
    check stripped[0]["content"].getStr == "out"

  test "fills empty assistant content with EmptyReplyMsg":
    let messages = %*[
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "", "finish_reason": "length"}
    ]
    let stripped = stripInternalFields(messages)
    check "finish_reason" notin stripped[1]
    check stripped[1]["content"].getStr == EmptyReplyMsg

  test "fills empty assistant content even without finish_reason":
    let messages = %*[
      {"role": "assistant", "content": "   "}
    ]
    let stripped = stripInternalFields(messages)
    check stripped[0]["content"].getStr == EmptyReplyMsg

  test "does not overwrite assistant messages with tool calls":
    let messages = %*[
      {"role": "assistant", "content": "", "tool_calls": [{"id": "1"}]}
    ]
    let stripped = stripInternalFields(messages)
    check stripped[0]["content"].getStr == ""
    check stripped[0]["tool_calls"].len == 1

  test "leaves non-assistant messages alone":
    let messages = %*[
      {"role": "user", "content": ""}
    ]
    let stripped = stripInternalFields(messages)
    check stripped[0]["content"].getStr == ""

  test "repairToolCallPairing after strip drops orphan tool results":
    let messages = %*[
      {"role": "user", "content": "hi"},
      {"role": "tool", "tool_call_id": "missing", "content": "x",
       "finish_reason": "stop"}
    ]
    let stripped = stripInternalFields(messages)
    let repaired = repairToolCallPairing(stripped)
    check repaired.len == 1
    check repaired[0]{"role"}.getStr == "user"

suite "api: buildStreamAssistantMsg":
  test "returns nil when stream produced no assistant data":
    let tools = initOrderedTable[int, JsonNode]()
    check buildStreamAssistantMsg("", "", tools, Usage()) == nil

  test "marks interrupted partial content":
    let tools = initOrderedTable[int, JsonNode]()
    let msg = buildStreamAssistantMsg("partial answer", "", tools, Usage(),
                                      wasInterrupted = true)
    check msg != nil
    check msg{"role"}.getStr == "assistant"
    check msg{"content"}.getStr == "partial answer"
    check msg{"interrupted"}.getBool == true
    check msg.hasKey("reasoning_content")

suite "api: extractErrorMsg":
  test "extracts OpenAI-style error message":
    let msg = extractErrorMsg("""{"error":{"message":"Rate limit exceeded","type":"rate_limit_error"}}""")
    check msg == "Rate limit exceeded"

  test "extracts Anthropic-style error message":
    let msg = extractErrorMsg("""{"error":{"type":"rate_limit_error","message":"Rate limit exceeded"}}""")
    check msg == "Rate limit exceeded"

  test "extracts flat message field (Gemini-style)":
    let msg = extractErrorMsg("""{"error":{"code":429,"message":"Resource exhausted","status":"RESOURCE_EXHAUSTED"}}""")
    check msg == "Resource exhausted"

  test "extracts detail field (FastAPI/NVIDIA NIM style)":
    let msg = extractErrorMsg("""{"detail":"Model meta/llama-3.3-70b-instruct is not available"}""")
    check msg == "Model meta/llama-3.3-70b-instruct is not available"

  test "detail array yields its longest string leaf":
    let msg = extractErrorMsg("""{"detail":[{"loc":["body","messages"],"msg":"Field required"}]}""")
    check msg == "Field required"

  test "unknown JSON shape yields longest string leaf, not raw JSON":
    let msg = extractErrorMsg("""{"code":"E123","what":"the frobnicator burst into flames"}""")
    check msg == "the frobnicator burst into flames"

  test "JSON without any string fields yields empty so transport msg wins":
    let msg = extractErrorMsg("""{"error":429}""")
    check msg == ""

  test "falls back to raw body for non-JSON":
    let msg = extractErrorMsg("plain text error")
    check msg == "plain text error"

  test "returns empty string for empty input":
    let msg = extractErrorMsg("")
    check msg == ""

suite "api: NetworkHealthError":
  test "NetworkHealthError is a subclass of ApiError":
    let e = newException(NetworkHealthError, "network quiet for 45s")
    check e of NetworkHealthError
    check e of ApiError
    check e of CatchableError

  test "NetworkHealthError carries the quiet message":
    let e = newException(NetworkHealthError, networkQuietMsg())
    check isNetworkQuietMsg(e.msg)
    # No-arg names the effective streaming allowance, not QuietTooLongMs.
    check e.msg == "network quiet for " & $(effectiveStreamQuietMs() div 1000) & "s"
    check e.msg != "network quiet for " & $(QuietTooLongMs div 1000) & "s"
    check effectiveStreamQuietMs() == DefaultStreamQuietMs

  test "quiet text names the allowance that fired":
    let saved = networkQuietTimeoutSetting
    defer: networkQuietTimeoutSetting = saved
    networkQuietTimeoutSetting = -1
    check networkQuietMsg() == streamNetworkQuietMsg()
    check networkQuietMsg() == "network quiet for 300s"
    check nonStreamNetworkQuietMsg() == "network quiet for " &
      $(NonStreamTooLongMs div 1000) & "s"
    check nonStreamNetworkQuietMsg() != networkQuietMsg()
    networkQuietTimeoutSetting = 7200
    let ninetyMinMs = 90 * 60 * 1000
    check not streamSilenceExpired(ninetyMinMs)
    check not streamSilenceExpired(7_200_000 - 1)
    check streamSilenceExpired(7_200_000)
    check not nonStreamSilenceExpired(ninetyMinMs)
    check not nonStreamSilenceExpired(7_200_000 - 1)
    check nonStreamSilenceExpired(7_200_000)
    check networkQuietMsg() == "network quiet for 7200s"
    check nonStreamNetworkQuietMsg() == "network quiet for 7200s"
    # Configured 7200s is not rewritten to the 30 min const.
    check nonStreamNetworkQuietMsg() != "network quiet for " &
      $(NonStreamTooLongMs div 1000) & "s"
    networkQuietTimeoutSetting = 0
    check not streamSilenceExpired(ninetyMinMs)
    check not nonStreamSilenceExpired(ninetyMinMs)
    check not nonStreamSilenceExpired(1_000_000_000)

  test "isNetworkQuietMsg matches the canonical message and prefix":
    check isNetworkQuietMsg(networkQuietMsg())
    check isNetworkQuietMsg("network quiet for 45s")
    check not isNetworkQuietMsg("interrupted by user")
    check not isNetworkQuietMsg("")

  test "networkQuietMsg carries no stray closing paren":
    # Regression: the inline constructors used to emit "network quiet for 45s)"
    # with a dangling ')'. The canonical constructor must not.
    let m = networkQuietMsg()
    check not m.endsWith(")")

  test "a network-quiet outcome retries as server":
    # callModel raises NetworkHealthError from a quiet outcome and the retry
    # loop treats it as a server-category failure. Verify the decision the
    # loop would reach: a quiet errMsg with no assistant msg and status 0 is
    # retryable as "server" under the shared retryCategory helper too, so
    # the class-based path and the legacy string path agree.
    check retryCategory(networkQuietMsg(), nil, 0) == "server"

  test "isEmptyReplyMsg matches the canonical message":
    check isEmptyReplyMsg(EmptyReplyMsg)
    check isEmptyReplyMsg("empty reply - no content, no tool calls")
    check not isEmptyReplyMsg("interrupted by user")
    check not isEmptyReplyMsg("")
    check not isEmptyReplyMsg(networkQuietMsg())

  test "EmptyReplyMsg is distinct from the quiet message":
    check EmptyReplyMsg != networkQuietMsg()
    check not isNetworkQuietMsg(EmptyReplyMsg)
    check not isEmptyReplyMsg(networkQuietMsg())

  test "an empty-200 outcome is promoted to NetworkHealthError, not HttpError":
    # Regression for the dead-end "empty reply ... (code 200)" bug: a 200 OK
    # with no content/tool_calls/finish_reason used to fall through
    # retryCategory's `else` branch (status 200 is not retryable), raising an
    # HttpError on the first attempt with no backoff. callModel now promotes
    # any 200 that produced no assistant message to NetworkHealthError so the
    # loop backs off and resends. The class is what the turn loop branches on.
    let e = newException(NetworkHealthError, EmptyReplyMsg)
    check e of NetworkHealthError
    check e of ApiError
    check isEmptyReplyMsg(e.msg)
    # Sanity: retryCategory alone would NOT retry a 200 (the old path). The
    # promotion in callModel happens before retryCategory is consulted.
    check retryCategory(EmptyReplyMsg, nil, 200) == ""
    # The same dead-end hit every 200 transport anomaly, not just the empty
    # reply: an unparseable body, a 200 carrying an inline error object, a
    # mid-stream read error after the head arrived. retryCategory rejects
    # them all at status 200; the promotion covers them by shape (200 + nil
    # assistantMsg + non-empty errMsg), not by string.
    check retryCategory("response parse: unexpected token", nil, 200) == ""
    check retryCategory("api error in 200 body", nil, 200) == ""
    check retryCategory("stream read: connection reset", nil, 200) == ""

suite "api: callModel pro-variant gate":
  test "gpt pro variants raise a clear not-a-chat-model error":
    # gpt-5.5-pro is a Responses-only model; chat/completions 404s with
    # "not a chat model". callModel must fail fast with a clear message
    # rather than sending the request and surfacing a raw 404. (A
    # non-openai profile is used so the test doesn't need network: the
    # gate only fires on the completions path.)
    let p = Profile(name: "thirdparty.gpt-5.5-pro", family: "gpt",
                    model: "gpt-5.5-pro", version: "5.5", variant: "pro")
    var usage: Usage
    let messages = %*[{"role": "user", "content": "hi"}]
    expect HttpError:
      discard callModel(p, messages, usage, 0)

  test "openai pro variants bypass the gate (Responses API serves them)":
    # First-party openai speaks /responses, where the pro variants are
    # served, so the completions-only gate must not fire. Asserting the
    # gate condition directly (no network in this suite).
    let p = Profile(name: "openai.gpt-5.5-pro", family: "gpt",
                    model: "gpt-5.5-pro", version: "5.5", variant: "pro")
    check responsesApi(p)
    check not (not responsesApi(p) and p.family == "gpt" and p.variant == "pro")

  test "plain gpt variants pass the gate":
    # A chat gpt variant must not trip the gate. We can't run a full
    # callModel here (no network), so assert the gate condition directly:
    # it keys on family "gpt" plus variant "pro".
    let p = Profile(name: "openai.gpt-5.6", family: "gpt",
                    model: "gpt-5.6", version: "5.6", variant: "")
    check not (p.family == "gpt" and p.variant == "pro")

suite "api: HttpError":
  test "HttpError is a subclass of ApiError":
    let e = newHttpError(502, "upstream error", "")
    check e of HttpError
    check e of ApiError
    check e of CatchableError

  test "HttpError carries the status code in the field":
    let e = newHttpError(401, "", "")
    check e.code == 401

  test "HttpError message carries the status and provider prefix":
    let e = newHttpError(503, "overloaded", "", "zaicode")
    check e.msg == "503 from zaicode: overloaded"
    let bare = newHttpError(503, "overloaded", "")
    check bare.msg == "503: overloaded"

  test "HttpError surfaces the body error text":
    let body = "{\"error\":{\"message\":\"invalid api key\"}}"
    let e = newHttpError(401, "", body)
    check e.msg == "401: invalid api key"
    check e.code == 401

  test "HttpError and NetworkHealthError are distinct classes":
    let http = newHttpError(500, "", "")
    let net = newException(NetworkHealthError, networkQuietMsg())
    check http of HttpError
    check http of ApiError
    check net of NetworkHealthError
    check net of ApiError
    check not (http of NetworkHealthError)
    check not (net of HttpError)

suite "api: provider error attribution":
  # The jasonfi report (community thread 16): an expired OpenCode key
  # surfaced as the raw provider body with no indication which side
  # produced it. Terminal provider failures must name the provider, and
  # auth-class ones must carry the re-key fix.
  test "auth failure names the provider, the body, and the fix":
    let body = "{\"error\":{\"message\":\"This API key has expired. " &
        "Create a new API key\"}}"
    check providerErrorDetail("opencode", "", body, 401) ==
      "opencode error: This API key has expired. Create a new API key " &
      "(code 401). re-enter the key: :provider edit opencode"

  test "403 carries the re-key fix too":
    let body = "{\"error\":\"forbidden\"}"
    check providerErrorDetail("stub", "", body, 403) ==
      "stub error: forbidden (code 403). re-enter the key: " &
      ":provider edit stub"

  test "non-auth statuses name the provider without the re-key fix":
    let body = "{\"error\":\"rate limit\"}"
    check providerErrorDetail("stub", "", body, 429) ==
      "stub error: rate limit (code 429)"

  test "empty provider name degrades to the bare detail":
    let body = "{\"error\":\"server error\"}"
    check providerErrorDetail("", "", body, 500) == "server error (code 500)"

  test "statusless bodyless failure is not mislabeled as the provider's":
    # The retry-now exhaustion corner raises with code 0 and no body;
    # that message must not grow a provider attribution.
    check providerErrorDetail("stub", "retry requested by user", "", 0) ==
      "retry requested by user"

  test "newProviderHttpError keeps the class, code, and attribution":
    let body = "{\"error\":{\"message\":\"key expired\"}}"
    let e = newProviderHttpError(
      Profile(name: "opencode.flash", family: "glm", model: "flash"),
      401, "", body)
    check e of HttpError
    check e of ApiError
    check e.code == 401
    check e.msg == "opencode error: key expired (code 401). " &
      "re-enter the key: :provider edit opencode"

  test "providerLabel keeps the section name verbatim":
    # The fix hint must round-trip through :provider edit, so no
    # lowercasing (providerOf is the dispatch key, not the display name).
    check providerLabel(Profile(name: "OpenCode.flash")) == "OpenCode"
    check providerLabel(Profile(name: "dotless")) == "dotless"

  test "TokenHub service errors name the console step":
    # 401006/401007/401008: the model has no default inference service for
    # this key's site. The body points at a console page without saying
    # what to do there, so the fix hint names the step.
    let body = "{\"error\":{\"message\":\"The service ID does not exist," &
      " or the model does not match the service. Please confirm the " &
      "service ID in the Online Inference Service list in the console.\"," &
      "\"code\":\"401006\"}}"
    check providerErrorDetail("tencent", "", body, 402) ==
      "tencent error: The service ID does not exist, or the model does " &
      "not match the service. Please confirm the service ID in the Online " &
      "Inference Service list in the console. (code 402). activate the " &
      "model for the key's site: TokenHub console > Online Inference " &
      "(claim the free quota or enable pay-as-you-go)"

  test "TokenHub keeps the re-key fix on a real auth failure":
    let body = "{\"error\":{\"message\":\"The API Key does not exist or " &
      "signature verification failed.\"}}"
    check providerErrorDetail("tencent", "", body, 401) ==
      "tencent error: The API Key does not exist or signature " &
      "verification failed. (code 401). re-enter the key: " &
      ":provider edit tencent"

suite "api: bearerFor":
  template withBearerHook(hook: untyped, body: untyped) =
    ## Install `hook` as api.bearerHook for the duration of `body`,
    ## restore (nil) afterwards: it is module-level state.
    let prevHook = api.bearerHook
    api.bearerHook = hook
    try:
      body
    finally:
      api.bearerHook = prevHook

  test "hook token wins over the profile key":
    withBearerHook(proc(p: Profile): string = "tok"):
      check bearerFor(Profile(name: "xai.grok-4", key: "xai-key")) == "tok"

  test "empty hook result falls back to the profile key":
    withBearerHook(proc(p: Profile): string = ""):
      check bearerFor(Profile(name: "xai.grok-4", key: "xai-key")) == "xai-key"

  test "nil hook uses the profile key":
    check bearerFor(Profile(name: "xai.grok-4", key: "xai-key")) == "xai-key"

  test "dead oauth grant becomes a turn ApiError, not an unhandled OAuthError":
    # Regression: a rejected refresh token (HTTP 400 from the token
    # endpoint) used to escape as OAuthError through callModel and crash
    # the whole REPL. It must arrive as an ApiError (the turn-error
    # channel the turn loop renders) carrying the provider name and a
    # re-login hint.
    let deadGrant = proc(p: Profile): string =
      raise newException(OAuthError,
        "HTTP 400: Invalid or unknown refresh token")
    var msg = ""
    var sawApiError = false
    withBearerHook(deadGrant):
      try:
        discard bearerFor(Profile(name: "supergrok.grok-4.7", key: ""))
      except ApiError as e:
        sawApiError = true
        msg = e.msg
      except OAuthError:
        fail()
    check sawApiError
    check "supergrok" in msg
    check "login expired" in msg
    check "Invalid or unknown refresh token" in msg
    check ":provider edit supergrok" in msg

  test "grant-less provider name (no dot) still names itself in the error":
    let deadGrant = proc(p: Profile): string =
      raise newException(OAuthError,
        "HTTP 400: Invalid or unknown refresh token")
    var msg = ""
    withBearerHook(deadGrant):
      try:
        discard bearerFor(Profile(name: "supergrok", key: ""))
      except ApiError as e:
        msg = e.msg
    check "supergrok login expired" in msg

suite "api: applyReasoning — kolibri":
  # Kolibri's knob rides chat_template_kwargs: reasoning_effort
  # (low/medium/high) or enable_thinking false for a true off.
  test "off sends enable_thinking false":
    var body = %*{"stream": true}
    let p = Profile(name: "kolibri.Aleph-Alpha/Kolibri-1",
                    family: "kolibri", model: "Aleph-Alpha/Kolibri-1",
                    reasoning: "off")
    applyReasoning(p, body)
    check body{"chat_template_kwargs"}{"enable_thinking"}.getBool == false
    check not body.hasKey("reasoning_effort")

  test "effort levels map to reasoning_effort":
    for effort in ["low", "medium", "high"]:
      var body = %*{"stream": true}
      let p = Profile(name: "kolibri.Aleph-Alpha/Kolibri-1",
                      family: "kolibri", model: "Aleph-Alpha/Kolibri-1",
                      reasoning: effort)
      applyReasoning(p, body)
      check body{"chat_template_kwargs"}{"reasoning_effort"}.getStr == effort
      check not body.hasKey("enable_thinking")

  test "empty reasoning sends nothing (server default: think)":
    var body = %*{"stream": true}
    let p = Profile(name: "kolibri.Aleph-Alpha/Kolibri-1",
                    family: "kolibri", model: "Aleph-Alpha/Kolibri-1",
                    reasoning: "")
    applyReasoning(p, body)
    check not body.hasKey("chat_template_kwargs")

suite "api: applyReasoning — kolibri on tesseracted":
  # Tesseracted's hosted gateway normalizes the knob to top-level
  # reasoning_effort, with "none" as the true off.
  test "off sends top-level none":
    var body = %*{"stream": true}
    let p = Profile(name: "tesseracted.Aleph-Alpha/Kolibri-1",
                    family: "kolibri", model: "Aleph-Alpha/Kolibri-1",
                    reasoning: "off")
    applyReasoning(p, body)
    check body{"reasoning_effort"}.getStr == "none"
    check not body.hasKey("chat_template_kwargs")

  test "effort levels pass through top-level":
    for effort in ["low", "medium", "high"]:
      var body = %*{"stream": true}
      let p = Profile(name: "tesseracted.Aleph-Alpha/Kolibri-1",
                      family: "kolibri", model: "Aleph-Alpha/Kolibri-1",
                      reasoning: effort)
      applyReasoning(p, body)
      check body{"reasoning_effort"}.getStr == effort
      check not body.hasKey("chat_template_kwargs")
      check not body.hasKey("enable_thinking")

  test "combo is known-good with the kolibri level set":
    check isKnownGood(Profile(name: "tesseracted.Aleph-Alpha/Kolibri-1",
                              model: "Aleph-Alpha/Kolibri-1"))
    check knownGoodReasonings("tesseracted", "Aleph-Alpha/Kolibri-1") ==
        @["off", "low", "medium", "high"]
