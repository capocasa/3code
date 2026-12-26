import std/[json, options, os, strutils, unittest]
import threecode/[prompts, compact, types, util]

# unittest treats every argv element as an exact test-name filter, so the
# documented `--regen-golden` invocation silently selected zero tests and
# regenerated nothing. Opt out of that filtering when regenerating.
if "--regen-golden" in commandLineParams():
  disableParamFiltering()

const GoldenFamilies = [
  "laguna", "glm", "kolibri", "minimax", "longcat", "qwen", "hy",
  "mistral", "deepseek", "gpt", "gpt-oss", "other", "0xalpha",
  "inkling", "grok", "mimo", "kimi", "claude", "ling", "nemotron",
  "ergo", "gemini", "muse"]

func toolsDigest(tools: JsonNode): string =
  for t in tools:
    let f = t{"function"}
    result.add f{"name"}.getStr & ": " & f{"description"}.getStr & "\n"

suite "prompts: knownGoodFamily":
  test "returns family for known-good combo":
    check knownGoodFamily("zai", "glm-5.1") == "glm"

  test "returns empty for unknown combo":
    check knownGoodFamily("unknown", "model") == ""

  test "Profile overload returns family":
    let p = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    check knownGoodFamily(p) == "glm"

  test "Profile overload returns empty for empty profile":
    check knownGoodFamily(Profile()) == ""

  test "case-insensitive match":
    check knownGoodFamily("ZAI", "GLM-5.1") == "glm"

  test "MiniMax M3 is known-good on the first-party provider":
    check knownGoodFamily("minimax", "MiniMax-M3") == "minimax"

  test "MiniMax M2.7 is known-good on the first-party provider":
    check knownGoodFamily("minimax", "MiniMax-M2.7") == "minimax"

  test "MiniMax M2.7-highspeed is the highspeed tier of M2.7":
    check knownGoodTiers("minimax", "MiniMax-M2.7") == @["standard", "highspeed"]
    check knownGoodTierWireModel("minimax", "MiniMax-M2.7", "highspeed") ==
      "MiniMax-M2.7-highspeed"

  test "Hetzner GLM-5.3 is known-good":
    check knownGoodFamily("hetzner", "zai-org/GLM-5.3") == "glm"

  test "Hetzner Kolibri-1 is known-good":
    check knownGoodFamily("hetzner", "Aleph-Alpha/Kolibri-1") == "kolibri"

  test "OpenRouter Qwen3.8-27B is known-good":
    check knownGoodFamily("openrouter", "qwen/qwen3.8-27b") == "qwen"

  test "OpenRouter Qwen3.8-Flash is known-good":
    check knownGoodFamily("openrouter", "qwen/qwen3.8-flash") == "qwen"

  test "Muse beyond Meta is known-good on its hosts":
    check knownGoodFamily("openrouter", "meta/muse-spark-1.3") == "muse"
    check knownGoodFamily("openrouter", "meta/muse-wonder") == "muse"
    check knownGoodFamily("openrouter", "meta/muse-glimmer-30b") == "muse"
    check knownGoodFamily("cheaperinference", "muse-spark-1.2") == "muse"
    check knownGoodFamily("cheaperinference", "muse-ember-1.1") == "muse"
    check knownGoodFamily("together", "meta-models/Muse-Glimmer-30B") == "muse"
    check knownGoodFamily("deepinfra", "meta-models/Muse-Glimmer-30B") == "muse"
    # no cross-provider bleed: together does not serve the Spark line
    check knownGoodFamily("together", "muse-spark-1.3") == ""

  test "DeepSeek dated releases are known-good across providers":
    # fireworks and nvidia dropped their dated v4 deepseek hostings
    # (live 404s); baseten still serves both spellings.
    check knownGoodFamily("openrouter", "deepseek/deepseek-v4-flash-0731") ==
      "deepseek"
    check knownGoodFamily("openrouter", "deepseek/deepseek-v4-pro-0813") ==
      "deepseek"
    check knownGoodFamily("baseten",
      "deepseek-ai/DeepSeek-V4-Flash-0731") == "deepseek"
    check knownGoodFamily("baseten",
      "deepseek-ai/DeepSeek-V4-Pro-0813") == "deepseek"
    check knownGoodFamily("nanogpt", "deepseek/deepseek-v4-pro-0813") ==
      "deepseek"

  test "approved service suffixes are tiers of their base row":
    check knownGoodTierWireModel("baseten", "zai-org/GLM-5.3", "fast") ==
      "zai-org/GLM-5.3-Fast"
    check knownGoodTierWireModel("fireworks",
      "accounts/fireworks/models/kimi-k3", "fast") ==
      "accounts/fireworks/routers/kimi-k3-fast"
    check knownGoodTierWireModel("venice", "deepseek-v4-flash-0731", "fast") ==
      "deepseek-v4-flash-0731-fast"

  test "unverified DeepSeek routing aliases stay experimental":
    check knownGoodFamily("nanogpt", "deepseek/deepseek-v4-flash-latest") == ""
    check knownGoodFamily("nanogpt",
      "deepseek/deepseek-v4-flash-0731-cheaper") == ""
    check knownGoodFamily("nanogpt",
      "deepseek/deepseek-v4-flash-0731:thinking") == ""
    check knownGoodFamily("venice", "e2ee-deepseek-v4-flash") == ""
    check knownGoodFamily("openrouter",
      "deepseek/deepseek-v4-flash-20260731") == ""

  test "litellm k3 (kimicode via counting proxy) is known-good":
    check knownGoodFamily("litellm", "k3") == "kimi"

suite "prompts: isKnownGood":
  test "true for known-good profile":
    let p = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    check isKnownGood(p)

  test "false for unknown profile":
    let p = Profile(name: "unknown.model", model: "model")
    check not isKnownGood(p)

  test "false for empty profile":
    check not isKnownGood(Profile())

suite "prompts: knownGoodTags":
  test "returns tags for known-good combo":
    let (family, ver, vrt) = knownGoodTags("zai", "glm-5.1")
    check family == "glm"
    check ver.len > 0 or vrt.len > 0

  test "returns empty strings for unknown":
    let (f, v, r) = knownGoodTags("unknown", "model")
    check f == ""
    check v == ""
    check r == ""

  test "MiniMax M3 tags are version=3, variant=empty":
    let (family, ver, vrt) = knownGoodTags("minimax", "MiniMax-M3")
    check family == "minimax"
    check ver == "3"
    check vrt == ""

  test "MiniMax M2.7 tags are version=2, variant=7":
    let (family, ver, vrt) = knownGoodTags("minimax", "MiniMax-M2.7")
    check family == "minimax"
    check ver == "2"
    check vrt == "7"

  test "Hetzner GLM-5.3 tags are version=5, variant=3":
    let (family, ver, vrt) = knownGoodTags("hetzner", "zai-org/GLM-5.3")
    check family == "glm"
    check ver == "5"
    check vrt == "3"

suite "prompts: knownGoodReasoning":
  test "returns reasoning level for known-good combo":
    let r = knownGoodReasoning("zai", "glm-5.1")
    check r in ["", "low", "medium", "high", "on", "off", "max"]
    check r == "on"  # glm 5.1 defaults to on

  test "returns empty for unknown":
    check knownGoodReasoning("unknown", "model") == ""

suite "prompts: defaultReasoningsFor":
  test "glm 4.7/5/5.1 expose off/on":
    check defaultReasoningsFor("zai", "glm-5.1", "glm") == @["off", "on"]
    check defaultReasoningsFor("zai", "glm-5", "glm") == @["off", "on"]
    check defaultReasoningsFor("zai", "glm-4.7", "glm") == @["off", "on"]
    check defaultReasoningsFor("novita", "zai-org/GLM-5.1", "glm") == @["off", "on"]

  test "glm-5.2 on z.ai exposes off/high/max":
    check defaultReasoningsFor("zai", "glm-5.2", "glm") == @["off", "high", "max"]

  test "glm-5.3 exposes low/high/max (no off, thinking is forced)":
    check defaultReasoningsFor("zaicode", "glm-5.3", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("opencodego", "glm-5.3", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("zai", "glm-5.3", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("zai", "glm-5.3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("zaicode", "glm-5.3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("opencodego", "glm-5.3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("openrouter", "z-ai/glm-5.3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("deepinfra", "zai-org/GLM-5.3-Flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("novita", "zai-org/glm-5.3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("venice", "z-ai-glm-5-3-flash", "glm") == @["low", "high", "max"]
    check defaultReasoningsFor("mistral", "zai-glm-5-3", "glm") == @["low", "high", "max"]

  test "muse ladder: no off on meta/openrouter, off on the hosted gateways":
    check defaultReasoningsFor("meta", "muse-spark-1.3", "muse") ==
      @["minimal", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openrouter", "meta/muse-spark-1.3", "muse") ==
      @["minimal", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("cheaperinference", "muse-spark-1.2", "muse") ==
      @["none", "minimal", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("together", "meta-models/Muse-Glimmer-30B", "muse") ==
      @["none", "minimal", "low", "medium", "high", "xhigh", "max"]

  test "kimi exposes off/on":
    check defaultReasoningsFor("novita", "moonshotai/kimi-k2.6", "kimi") ==
      @["off", "on"]
    check defaultReasoningsFor("together", "moonshotai/Kimi-K2.6", "kimi") ==
      @["off", "on"]
    check defaultReasoningsFor("deepinfra", "moonshotai/Kimi-K2.6", "kimi") ==
      @["off", "on"]

  test "first-party kimi: k3 grades effort, k2.6 toggles, k2.7-code has no knob":
    check defaultReasoningsFor("kimi", "kimi-k3", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("kimicode", "k3", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("kimi", "kimi-k2.6", "kimi") ==
      @["off", "on"]
    check defaultReasoningsFor("kimi", "kimi-k2.7-code", "kimi") == newSeq[string]()
    check defaultReasoningsFor("kimicode", "kimi-for-coding", "kimi") == newSeq[string]()

  test "kimi k3.1 grades effort on every host":
    check defaultReasoningsFor("kimicode", "k3.1-pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("kimi", "kimi-k3.1-pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("novita", "moonshotai/kimi-k3.1-pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("venice", "kimi-k3-1-pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("baseten", "moonshotai/Kimi-K3.1-Pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("fireworks", "accounts/fireworks/models/kimi-k3p1-pro", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("neuralwatt", "kimi-k3.1-pro", "kimi") ==
      @["low", "high", "max"]

  test "kimi k3.2 flash grades effort on kimicode":
    # The Flash model always thinks (thinking-off is a 400) and grades
    # effort low/high/max, defaulting high upstream; the row's default
    # is `on`, which sends no wire param on a first-party gateway.
    check defaultReasoningsFor("kimicode", "k3.2-flash", "kimi") ==
      @["low", "high", "max"]
    check defaultReasoningsFor("kimicode", "kimi-k3.2-flash", "kimi") ==
      @["low", "high", "max"]
    check knownGoodReasoning("kimicode", "k3.2-flash") == "on"
    check isKnownGood(Profile(name: "kimicode.k3.2-flash",
                              model: "k3.2-flash"))
    check not isKnownGood(Profile(name: "kimi.kimi-k3.2-flash",
                                 model: "kimi-k3.2-flash"))
    # OpenRouter added the slug in late Dec 2026, so it is curated there.
    check isKnownGood(Profile(name: "openrouter.moonshotai/kimi-k3.2-flash",
                              model: "moonshotai/kimi-k3.2-flash"))
    check defaultReasoningsFor("openrouter", "moonshotai/kimi-k3.2-flash",
                               "kimi") == @["low", "high", "max"]

  test "gpt 6.1 terra keeps a true off, the pro tiers do not":
    check defaultReasoningsFor("openai", "gpt-6.1-terra", "gpt") ==
      @["none", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("cheaperinference", "gpt-6.1-terra", "gpt") ==
      @["none", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("venice", "openai-gpt-61-terra", "gpt") ==
      @["none", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openai", "gpt-6.1-sol", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openrouter", "openai/gpt-6.1-sol-pro", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openrouter", "openai/gpt-6.1-terra-pro", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("venice", "openai-gpt-6-astra-pro", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openai", "gpt-6-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    # 6.2 Astra: same always-on ladder base and pro alike.
    check defaultReasoningsFor("openai", "gpt-6.2-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openrouter", "openai/gpt-6.2-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("nanogpt", "openai/gpt-6.2-astra-pro", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    # 6.3 Astra: same always-on ladder.
    check defaultReasoningsFor("openai", "gpt-6.3-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("openrouter", "openai/gpt-6.3-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("nanogpt", "openai/gpt-6.3-astra", "gpt") ==
      @["low", "medium", "high", "xhigh", "max"]

  test "level-based families still use ReasoningLevels":
    check defaultReasoningsFor("openai", "gpt-oss-1", "gpt-oss") ==
      @["low", "medium", "high"]
    check defaultReasoningsFor("nebius", "deepseek-ai/DeepSeek-V3.2", "deepseek") ==
      @["low", "medium", "high"]

  test "deepseek exposes off/low/high/max on V4 and off/low/medium/high on V3":
    check defaultReasoningsFor("deepseek", "deepseek-flash", "deepseek") ==
      @["off", "low", "high", "max"]
    check defaultReasoningsFor("deepseek", "deepseek-v4-pro", "deepseek") ==
      @["off", "low", "high", "max"]
    check defaultReasoningsFor("deepinfra", "deepseek-ai/DeepSeek-V4.1-Flash",
      "deepseek") == @["off", "low", "high", "max"]
    check defaultReasoningsFor("bedrock", "deepseek.v3.2", "deepseek") ==
      @["off", "low", "medium", "high"]
    check knownGoodReasoning("deepseek", "deepseek-flash") == "low"
    check knownGoodReasoning("deepseek", "deepseek-v4-pro") == "high"

  test "minimax exposes off/on (same binary knob as kimi/longcat)":
    check defaultReasoningsFor("minimax", "MiniMax-M3", "minimax") ==
      @["off", "on"]
    check defaultReasoningsFor("minimax", "MiniMax-M2.7", "minimax") ==
      @["off", "on"]

suite "prompts: setup — minimax":
  test "M3 returns the MiniMax preamble":
    let p = Profile(name: "minimax.MiniMax-M3", url: "x", key: "k",
                    model: "MiniMax-M3", family: "minimax")
    let s = setup(p)
    check "MiniMax" in s.prompt
    check "M-series" in s.prompt

  test "M2.7 also returns the MiniMax preamble (not the old GLM alias)":
    let p = Profile(name: "minimax.MiniMax-M2.7", url: "x", key: "k",
                    model: "MiniMax-M2.7", family: "minimax")
    let s = setup(p)
    check "MiniMax" in s.prompt
    check "M-series" in s.prompt
    # The old M2.x entries aliased to GlmPreamble; verify the new prompt
    # is the MiniMax one for both versions.
    check "M-series" in s.prompt
    check "Tool discipline" in s.prompt

  test "tools are glmAndQwenTools (bash/read/write/patch)":
    let p = Profile(name: "minimax.MiniMax-M3", url: "x", key: "k",
                    model: "MiniMax-M3", family: "minimax")
    let s = setup(p)
    check s.tools.kind == JArray
    check s.tools.len == 8
    # Spot-check that the bash tool is present, with the expected
    # parameter shape.
    var foundBash = false
    for t in s.tools:
      if t{"function"}{"name"}.getStr == "bash":
        foundBash = true
        check t{"function"}{"parameters"}{"properties"}.hasKey("command")
    check foundBash

  test "falls back to level-based set for unsupported family":
    check defaultReasoningsFor("x", "y", "llama") == @ReasoningLevels

suite "prompts: setup — gpt":
  test "older and current GPT models share the verification contract":
    let shared = setup(Profile(family: "gpt", model: "gpt-4o-mini"))
    for model in ["gpt-5.6", "gpt-5.6-luna", "gpt-5.6-sol", "gpt-6-astra",
                   "gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol", "gpt-6.2-astra",
                   "gpt-6.3-astra"]:
      let current = setup(Profile(family: "gpt", model: model))
      check current.prompt == shared.prompt
      check current.tools == shared.tools
    check "{{skills}}" in shared.prompt
    check "name the verification surface" in shared.prompt
    check "Never weaken expectations" in shared.prompt
    check "Before clearing context or handing off" in shared.prompt
    check "commands and results, unresolved risks, next step" in shared.prompt

  test "returns a family-neutral preamble with the three E's":
    let p = Profile(name: "openai.gpt-5.6", url: "x", key: "k",
                    model: "gpt-5.6", family: "gpt")
    let s = setup(p)
    check "You are the GPT edition of 3code" in s.prompt
    check "You are Sol" notin s.prompt
    check "# Sol" notin s.prompt
    check "verified work per token" in s.prompt
    check "Scale effort to uncertainty and consequence" in s.prompt
    check "Stop exploring when the evidence is sufficient to act" in s.prompt
    check "synthesis, precise reasoning, and sustained execution" in s.prompt
    check "Token economy" in s.prompt
    check "Computer economy" in s.prompt
    check "Ergonomics" in s.prompt
    check "Own the task end to end" in s.prompt
    check "Do not ask to confirm a plan" in s.prompt
    check "Define observable success" in s.prompt
    check "if blocked, state what remains" in s.prompt
    check "Kimi" notin s.prompt

  test "tools are glmAndQwenTools (bash/read/write/patch)":
    let p = Profile(name: "openai.gpt-5.6", url: "x", key: "k",
                    model: "gpt-5.6", family: "gpt")
    let s = setup(p)
    check s.tools.kind == JArray
    check s.tools.len == 8
    var foundBash = false
    var foundPatch = false
    for tool in s.tools:
      foundBash = foundBash or tool{"function"}{"name"}.getStr == "bash"
      foundPatch = foundPatch or tool{"function"}{"name"}.getStr == "patch"
    check foundBash
    check foundPatch

suite "prompts: setup — kimi":
  test "returns the Kimi preamble":
    let p = Profile(name: "opencode.kimi-k2.7-code", url: "x", key: "k",
                    model: "kimi-k2.7-code", family: "kimi")
    let s = setup(p)
    check "Kimi" in s.prompt
    check "Moonshot" in s.prompt

  test "tools are glmAndQwenTools plus dmail":
    let p = Profile(name: "opencode.kimi-k2.7-code", url: "x", key: "k",
                    model: "kimi-k2.7-code", family: "kimi")
    let s = setup(p)
    check s.tools.kind == JArray
    check s.tools.len == 9
    var foundBash = false
    var foundDMail = false
    for t in s.tools:
      case t{"function"}{"name"}.getStr
      of "bash":
        foundBash = true
        check t{"function"}{"parameters"}{"properties"}.hasKey("command")
      of "dmail":
        foundDMail = true
        check t{"function"}{"parameters"}{"properties"}.hasKey("checkpoint")
        check t{"function"}{"parameters"}{"properties"}.hasKey("message")
      else: discard
    check foundBash
    check foundDMail

  test "glm does not carry dmail (parroted markers, never used the tool)":
    let p = Profile(name: "zai.glm-5.1", url: "x", key: "k",
                    model: "glm-5.1", family: "glm")
    let s = setup(p)
    check s.tools.len == 8
    var seen = false
    for t in s.tools:
      if t{"function"}{"name"}.getStr == "dmail": seen = true
    check not seen
    check "dmail" notin s.prompt

suite "prompts: setup — mistral":
  test "returns the economical Mistral preamble (one prompt for the family)":
    let p = Profile(name: "mistral.mistral-large-4", url: "x", key: "k",
                    model: "mistral-large-4", family: "mistral",
                    version: "4")
    let s = setup(p)
    check "Mistral edition of 3code" in s.prompt
    check "economical coding agent" in s.prompt
    check "1.05T-A49B" in s.prompt
    check "524K" in s.prompt
    check "reasoning_effort" in s.prompt
    check "thinking in its own channel" in s.prompt
    check "Every token costs" in s.prompt
    check "Blast radius" in s.prompt
    check "red -> green" in s.prompt
    check "unverified" in s.prompt
    check "does this look good" notin s.prompt
    check "anything else" notin s.prompt
    check "cybernetic-plan.md" notin s.prompt

  test "older members get the same prompt (no family split)":
    let p = Profile(name: "mistral.mistral-large-2512", url: "x", key: "k",
                    model: "mistral-large-2512", family: "mistral")
    let s = setup(p)
    check "Mistral edition of 3code" in s.prompt
    check "1.05T-A49B" in s.prompt  # same Large 4 header
    check "reasoning_effort" in s.prompt

  test "tools are glmAndQwenTools (bash/read/write/patch)":
    let p = Profile(name: "mistral.mistral-large-4", url: "x", key: "k",
                    model: "mistral-large-4", family: "mistral",
                    version: "4")
    let s = setup(p)
    check s.tools.kind == JArray
    check s.tools.len == 8
    var names: seq[string]
    for t in s.tools:
      names.add t{"function"}{"name"}.getStr
    check "bash" in names
    check "read" in names
    check "write" in names
    check "patch" in names

  test "mistral prompt is terse (under 7.6KB with splices)":
    let p = Profile(name: "mistral.mistral-large-4", url: "x", key: "k",
                    model: "mistral-large-4", family: "mistral",
                    version: "4")
    let s = setup(p)
    let full = s.prompt
      .replace("{{credit}}", buildCredit(p))
      .replace("{{skills}}", "(none installed)")
    check full.len < 7600
    check "read(path, offset?, limit?)" in s.prompt
    check "# Knowledge" in s.prompt
    check "# Long context" in s.prompt
    check "524K window" in s.prompt
    check "renamed `foo.nim` to `bar.nim`" in s.prompt

suite "prompts: setup — deepseek":
  test "tools section documents harness behavior, not just names":
    let p = Profile(name: "deepseek.deepseek-flash", url: "x", key: "k",
                    model: "deepseek-flash", family: "deepseek",
                    version: "4.1")
    let s = setup(p)
    check s.prompt.startsWith("You are the DeepSeek edition of 3code")
    check s.prompt.count("## 5. Tools") == 1
    # The rewrite that fixed DS 4.1 Flash's patch-tool flailing
    # (community.3code.capocasa.dev/t/9), condensed: the section must
    # teach the semantics the harness actually enforces, one fact once.
    check "exit=N" in s.prompt
    check "tail-truncated" in s.prompt
    # the built prompt resolves the timeout tokens to the live values
    check "hard" in s.prompt and "120s" in buildSystemPrompt(p)
    check "Lines over 2KB are skipped" in s.prompt
    check "capped at 250 lines" in s.prompt
    check "limit:-1` lifts the cap" in s.prompt
    check "must already exist" in s.prompt
    check "FIRST match" in s.prompt
    check "2-3 lines of unique context" in s.prompt
    check "Match ladder (`fuzzyReplaceFirst`)" in s.prompt
    check "reports the strategy used" in s.prompt
    check "verbatim from the file as it is on disk now" in s.prompt
    check "no line numbers or gutters" in s.prompt
    check "stale text errors" in s.prompt
    check "the whole call errors and nothing is written" in s.prompt
    check "resend" in s.prompt
    check "Empty `search` is rejected" in s.prompt
    check "unconditionally" in s.prompt

  test "same semantics, compact form, in every glm-tools family":
    # kay-is's rewrite (community.3code.capocasa.dev/t/9) was folded
    # into DeepSeek first; the same behavioral rules — corrected patch
    # matching above all — ride the other per-tool prompts in compact
    # form, replacing the old "must match exactly once" prose.
    for fam in ["laguna", "glm", "longcat", "hy", "other", "0xalpha",
                "nemotron"]:
      let s = setup(Profile(name: fam & ".m", model: "m", family: fam))
      check "Nonzero `exit=N` is a failure to investigate" in s.prompt
      check "keeps only the tail" in s.prompt
      check "hard kill" in s.prompt
      check "2KB+ lines skipped" in s.prompt
      check "250-line cap without offset/limit" in s.prompt
      check "`limit:-1` lifts the cap" in s.prompt
      check "FIRST match" in s.prompt
      check "2-3 lines of unique context" in s.prompt
      check "fuzzy ladder: exact → indent → whitespace" in s.prompt
      check "re-read the region if the diff looks off" in s.prompt
      check ("All edits must match or nothing is written" in s.prompt and
             "resend the entire call" in s.prompt)
      check "Empty `search` is rejected" in s.prompt
      check "unconditionally" in s.prompt

    for fam in ["inkling", "grok", "mimo"]:
      let s = setup(Profile(name: fam & ".m", model: "m", family: fam))
      check "failure to investigate" in s.prompt
      check "keeps only the tail" in s.prompt
      check "first match" in s.prompt
      check "nothing is written" in s.prompt
      check "2KB+ lines skipped" in s.prompt
      check "250-line cap" in s.prompt
      check "exact → indent → whitespace" in s.prompt
      check "re-read the region if the diff looks off" in s.prompt

  test "mistral read bullet documents the cap lift":
    let s = setup(Profile(name: "mistral.m", model: "m", family: "mistral"))
    check "`limit:-1` lifts the cap" in s.prompt

  test "gpt-oss shell docs carry the bash behavior rules":
    let s = setup(Profile(name: "x.gpt-oss", model: "gpt-oss-120b",
                          family: "gpt-oss"))
    check "failure to investigate, not a result to build on" in s.prompt
    check "keeps only the tail" in s.prompt
    check "hard kill" in s.prompt

  test "gpt-oss prompt counters obvious/excluded docs and unread failures":
    # warp's findings (community.3code.capocasa.dev/t/14): docs stating
    # the obvious and the explicitly excluded; failing tests overlooked.
    let s = setup(Profile(name: "openai.gpt-oss-120b",
                          model: "gpt-oss-120b", family: "gpt-oss"))
    check "Avoid adding what you won't do or what something is not" in s.prompt
    check "a failure named in the output is unfinished work" in s.prompt

  test "gpt prompt: failures-first, hardened tests rule, docs counter":
    let s = setup(Profile(name: "openai.gpt-5.6", model: "gpt-5.6",
                          family: "gpt"))
    check "a failure named in the output is the next task" in s.prompt
    check "Never add tests that copy the implementation or freeze " &
          "incidental wording" in s.prompt
    check "In generated docs and reports: state what is and what changed" in
      s.prompt
    check "chunked-implementation" notin s.prompt

  test "prompt balances orientation against acting and treats CLIs as black boxes":
    let s = setup(Profile(name: "deepseek.deepseek-flash",
                          model: "deepseek-flash", family: "deepseek"))
    check "Orient only until you know the next concrete action" in s.prompt
    check "black boxes" in s.prompt
    check "Verify outputs, not internals" in s.prompt
    check "do not open source code for installed CLIs" in s.prompt
    check "or the agent harness" in s.prompt
    check "treat it as complete" in s.prompt
    check "searching for its implementation or validator" in s.prompt
    check "Never `find /` or `find ~`" in s.prompt or "never `find /` or `find ~`" in s.prompt
    # Guard against the old wording that nudged source-code spelunking.
    check "compiler's lib for stdlib" notin s.prompt
    check "Treat every fact you \"know\" as a hypothesis" notin s.prompt

  test "prompt stays terse (under 9.9KB with splices)":
    let p = Profile(name: "deepseek.deepseek-flash", url: "x", key: "k",
                    model: "deepseek-flash", family: "deepseek",
                    version: "4.1")
    let s = setup(p)
    let full = s.prompt
      .replace("{{credit}}", buildCredit(p))
      .replace("{{skills}}", "(none installed)")
    check full.len < 9900

  test "tools are glmAndQwenTools (bash/read/write/patch)":
    let p = Profile(name: "deepseek.deepseek-flash", url: "x", key: "k",
                    model: "deepseek-flash", family: "deepseek",
                    version: "4.1")
    let s = setup(p)
    check s.tools.kind == JArray
    check s.tools.len == 8
    var foundPatch = false
    for t in s.tools:
      if t{"function"}{"name"}.getStr == "patch":
        foundPatch = true
        check t{"function"}{"parameters"}{"properties"}.hasKey("edits")
    check foundPatch

suite "prompts: buildCredit":
  test "builds attribution for valid profile":
    let p = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    let credit = buildCredit(p)
    check "glm-5.1" in credit
    check "zai" in credit

  test "uses fallback for empty profile":
    let credit = buildCredit(Profile())
    check "Credit" in credit
    check credit.contains("whoever trained")

suite "compact: contextWindowFor":
  test "glm returns 200000":
    check contextWindowFor("glm-5.1") == 200_000

  test "claude returns 200000":
    check contextWindowFor("claude-3.5-sonnet") == 200_000

  test "deepseek returns 128000 for V3 and 1000000 for V4/flash":
    check contextWindowFor("deepseek-v3") == 128_000
    check contextWindowFor("deepseek-flash") == 1_000_000
    check contextWindowFor("deepseek-v4-pro") == 1_000_000

  test "gemini returns 1000000":
    check contextWindowFor("gemini-2.0-pro") == 1_000_000

  test "gpt-5 returns 400000":
    check contextWindowFor("gpt-5") == 400_000

  test "gpt-6-astra returns 1050000":
    check contextWindowFor("gpt-6-astra") == 1_050_000

  test "gpt-6 family returns 1050000":
    for m in ["gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol", "gpt-6.2-astra", "gpt-6.3-astra"]:
      check contextWindowFor(m) == 1_050_000

  test "gpt-4 returns 128000":
    check contextWindowFor("gpt-4o") == 128_000

  test "qwen returns 128000":
    check contextWindowFor("qwen-2.5") == 128_000

  test "llama returns 128000":
    check contextWindowFor("llama-3.1") == 128_000

  test "mistral-large-4 returns 524288":
    check contextWindowFor("mistral-large-4") == 524_288

  test "mistral-5 returns 1048576":
    check contextWindowFor("mistral-5-flash") == 1_048_576
    check contextWindowFor("mistral-5-nano") == 1_048_576

  test "mistral fallback returns 262144":
    check contextWindowFor("mistral-large-2512") == 262_144
    check contextWindowFor("mistral-medium-3-5") == 262_144
    check contextWindowFor("mixtral-8x7b") == 262_144

  test "unknown returns 128000 (default)":
    check contextWindowFor("unknown-model") == 128_000

  test "qwen3-coder returns 262144":
    check contextWindowFor("qwen3-coder-480b") == 262_144

  test "case insensitive":
    check contextWindowFor("GLM-5.1") == 200_000

  test "o1/o3/o4 models return 200000":
    check contextWindowFor("o1-preview") == 200_000
    check contextWindowFor("o3-mini") == 200_000

  test "kimi-k2 returns 262144":
    check contextWindowFor("kimi-k2") == 262_144

  test "minimax-m3 returns 1000000":
    check contextWindowFor("MiniMax-M3") == 1_000_000
    check contextWindowFor("minimaxai/MiniMax-M3") == 1_000_000

  test "minimax-m2.7 falls back to 204800":
    check contextWindowFor("MiniMax-M2.7") == 204_800
    check contextWindowFor("minimaxai/MiniMax-M2.7") == 204_800

suite "compact: contextWindowFor (known-good)":
  test "glm-5.2 profile returns 1000000":
    let p = Profile(name: "zai.test", model: "glm-5.2", family: "glm")
    check contextWindowFor(p) == 1_000_000

  test "mistral-hosted zai-glm-5-2: glm family, 1M window, tbNone":
    # api.mistral.ai's strict input validator rejects `reasoning_content`
    # on replayed assistant messages (extra_forbidden), so the row keeps
    # tbNone like the first-party mistral rows.
    check knownGoodFamily("mistral", "zai-glm-5-2") == "glm"
    check contextWindowFor(Profile(name: "mistral.test",
                                   model: "zai-glm-5-2")) == 1_000_000
    check knownGoodThinkBack("mistral", "zai-glm-5-2") == tbNone

  test "mistral 5 Flash/Nano: mistral family, 1M window, tbNone":
    check knownGoodFamily("mistral", "mistral-5-flash") == "mistral"
    check knownGoodFamily("mistral", "mistral-5-nano") == "mistral"
    check knownGoodFamily("openrouter", "mistralai/mistral-5-flash") == "mistral"
    check contextWindowFor(Profile(name: "mistral.test",
                                   model: "mistral-5-flash")) == 1_048_576
    check contextWindowFor(Profile(name: "mistral.test",
                                   model: "mistral-5-nano")) == 1_048_576
    check knownGoodThinkBack("mistral", "mistral-5-flash") == tbNone
    check knownGoodThinkBack("mistral", "mistral-5-nano") == tbNone

  test "mistral-hosted zai-glm-5-3: glm family, 1M window, tbNone":
    # Same validator, same shape: reasoning_content replay 422s, so
    # tbNone; models endpoint advertises max_context_length 1048576.
    check knownGoodFamily("mistral", "zai-glm-5-3") == "glm"
    check contextWindowFor(Profile(name: "mistral.test",
                                   model: "zai-glm-5-3")) == 1_000_000
    check knownGoodThinkBack("mistral", "zai-glm-5-3") == tbNone

  test "glm-5.1 profile returns 200000":
    let p = Profile(name: "zai.test", model: "glm-5.1", family: "glm")
    check contextWindowFor(p) == 200_000

  test "kimi profile returns 262144":
    let p = Profile(name: "nebius.test", model: "moonshotai/Kimi-K2.6",
                    family: "kimi")
    check contextWindowFor(p) == 262_144

  test "deepseek-v4 profile returns 1000000":
    let p = Profile(name: "deepseek.test", model: "deepseek-v4-pro",
                    family: "deepseek")
    check contextWindowFor(p) == 1_000_000

  test "minimax M3 profile returns 1000000":
    let p = Profile(name: "minimax.MiniMax-M3", model: "MiniMax-M3",
                    family: "minimax")
    check contextWindowFor(p) == 1_000_000

  test "minimax M2.7 profile returns 204800":
    let p = Profile(name: "minimax.MiniMax-M2.7", model: "MiniMax-M2.7",
                    family: "minimax")
    check contextWindowFor(p) == 204_800

  test "off-table profile falls back to heuristic":
    # Not a known-good (provider, model) pair, so heuristic kicks in.
    let p = Profile(name: "acme.test", model: "gpt-5", family: "")
    check contextWindowFor(p) == 400_000

suite "compact: token-bar window":
  # callModel's token bar (and the providerStub stand-in) pass
  # effectiveContextWindow to the bar. contextWindowFor(p) is that same
  # helper. The old inline window returned 128_000 for an uncurated id
  # containing `claude`.

  test "uncurated claude id equals contextWindowFor, not 128_000":
    let p = Profile(name: "acme.claude-3.5-sonnet",
                    model: "claude-3.5-sonnet", family: "local-coding")
    check not isKnownGood(p)
    check knownGoodContextWindow("acme", "claude-3.5-sonnet") == 0
    check contextWindowFor(p.model) == 200_000
    check contextWindowFor(p) == 200_000
    check effectiveContextWindow(p) == contextWindowFor(p)
    # Another slug the old inline window missed.
    let qwen4 = Profile(name: "acme.qwen4-max", model: "qwen4-max",
                        family: "local-coding")
    check not isKnownGood(qwen4)
    check contextWindowFor(qwen4) == 1_000_000
    check effectiveContextWindow(qwen4) == contextWindowFor(qwen4)

  test "uncurated unrecognized id stays the 128_000 floor on both paths":
    let p = Profile(name: "acme.acme-local-coder-76",
                    model: "acme-local-coder-76", family: "local-coding")
    check contextWindowFor(p) == 128_000
    check effectiveContextWindow(p) == contextWindowFor(p)

  test "params context-window is the shared token-bar window":
    var p = Profile(name: "acme.claude-3.5-sonnet",
                    model: "claude-3.5-sonnet", family: "local-coding")
    p.params.contextWindow = some(4000)
    check contextWindowFor(p) == 4000
    check effectiveContextWindow(p) == contextWindowFor(p)
    # some(0) is set, not a miss: the window is 0, not the heuristic.
    p.params.contextWindow = some(0)
    check contextWindowFor(p) == 0
    check effectiveContextWindow(p) == contextWindowFor(p)

  test "curated table wins over the heuristic on both paths":
    let p = Profile(name: "qwen.qwen3.8-max", model: "qwen3.8-max",
                    family: "qwen")
    check contextWindowFor(p.model) == 128_000
    check contextWindowFor(p) == 1_000_000
    check effectiveContextWindow(p) == contextWindowFor(p)

suite "prompts: inkling family":
  test "known-good on together / fireworks":
    # baseten retired inkling (live 410)
    check knownGoodFamily("together", "thinkingmachines/Inkling") == "inkling"
    check knownGoodFamily("fireworks",
      "accounts/fireworks/models/inkling") == "inkling"

  test "case-insensitive match":
    check knownGoodFamily("TOGETHER", "THINKINGMACHINES/INKLING") == "inkling"

  test "version/variant tags":
    let (f, v, vr) = knownGoodTags("together", "thinkingmachines/Inkling")
    check f == "inkling"
    check v == "1"
    check vr == ""

  test "default reasoning level is medium":
    check knownGoodReasoning("together", "thinkingmachines/Inkling") == "medium"

  test "exposes the level-based low/medium/high set":
    check defaultReasoningsFor("together", "thinkingmachines/Inkling",
      "inkling") == @["low", "medium", "high"]

  test "setup returns the Inkling preamble with the bash/write/patch tools":
    let p = Profile(name: "together.thinkingmachines/Inkling", url: "x",
                    key: "k", model: "thinkingmachines/Inkling",
                    family: "inkling")
    let s = setup(p)
    check "Inkling" in s.prompt
    # same tool surface as glm/qwen/deepseek (bash, write, patch, ...)
    var names: seq[string]
    for t in s.tools:
      names.add t{"function"}{"name"}.getStr
    check "bash" in names
    check "write" in names
    check "patch" in names

  test "context windows per provider":
    check knownGoodContextWindow("together",
      "thinkingmachines/Inkling") == 1_000_000
    check knownGoodContextWindow("fireworks",
      "accounts/fireworks/models/inkling") == 1_040_000

suite "prompts: muse family":
  test "every listed chat id is curated under the muse family":
    check knownGoodFamily("meta", "muse-spark-1.3") == "muse"
    check knownGoodFamily("meta", "muse-wonder-1.0") == "muse"
    check knownGoodFamily("meta", "muse-ember-1.1") == "muse"
    check knownGoodFamily("meta", "MUSE-SPARK-1.2") == "muse"
    # unlisted ids stay experimental
    check knownGoodFamily("meta", "muse-spark-9.9") == ""

  test "version/variant tags":
    check knownGoodTags("meta", "muse-spark-1.3") == ("muse", "1", "3")
    check knownGoodTags("meta", "muse-wonder-1.0") == ("muse", "1", "0")

  test "default reasoning: high on Spark, max on Wonder and Ember":
    check knownGoodReasoning("meta", "muse-spark-1.3") == "high"
    check knownGoodReasoning("meta", "muse-wonder-1.0") == "max"
    check knownGoodReasoning("meta", "muse-ember-1.1") == "max"

  test "offers the no-off effort ladder":
    let ladder = @["minimal", "low", "medium", "high", "xhigh", "max"]
    check defaultReasoningsFor("meta", "muse-spark-1.3", "muse") == ladder
    check "off" notin ladder
    check "none" notin ladder

  test "limits and vision from the live probe":
    check knownGoodContextWindow("meta", "muse-spark-1.3") == 1_048_576
    let p = Profile(name: "meta.muse-spark-1.3", model: "muse-spark-1.3",
                    family: "muse")
    check maxOutputTokensFor(p) == 131_072
    check knownGoodVision("meta", "muse-spark-1.3")
    check knownGoodVision("meta", "muse-ember-1.0")

  test "bare Muse ids guess the muse family for the wizard ping":
    check guessFamily("muse-spark-1.3") == "muse"
    check guessFamily("MUSE-WONDER-1.0") == "muse"
    check guessFamily("muse-ember-1.1") == "muse"

  test "setup returns the Muse preamble with the shared tools":
    let p = Profile(name: "meta.muse-spark-1.3", url: "x", key: "k",
                    model: "muse-spark-1.3", family: "muse")
    let s = setup(p)
    check "Muse edition" in s.prompt
    check "Meta's Muse family" in s.prompt
    var names: seq[string]
    for t in s.tools:
      names.add t{"function"}{"name"}.getStr
    check "bash" in names
    check "read" in names
    check "write" in names
    check "patch" in names

suite "compact: decideContextAction":
  test "returns caNone when under threshold":
    check decideContextAction(1000, 128_000, 10) == caNone

  test "returns caSummarize when over threshold and enough messages":
    check decideContextAction(110_000, 128_000, 20) == caSummarize

  test "returns caNone when over threshold but too few messages to summarize":
    check decideContextAction(110_000, 128_000, 5) == caNone

  test "returns caNone for zero tokens":
    check decideContextAction(0, 128_000, 20) == caNone

  test "returns caNone for zero window":
    check decideContextAction(100_000, 0, 20) == caNone

  test "custom threshold":
    check decideContextAction(70_000, 128_000, 20, threshold = 0.5) == caSummarize

suite "prompts: setup — bashToolDisabled":
  # Windows no-bash state: the bash/shell tool is dropped from the
  # advertised surface so the model never plans around it. The flag is
  # Windows-only in production (warnNoBash) but the filter itself is
  # plain code, so it is tested here on every platform.
  test "bash and shell tools are filtered out when set":
    let p = Profile(name: "zai.glm-5.1", model: "glm-5.1", family: "glm")
    bashToolDisabled = true
    defer: bashToolDisabled = false
    let s = setup(p)
    for t in s.tools:
      let n = t{"function"}{"name"}.getStr
      check n notin ["bash", "shell"]
    check s.tools.len == 7  # glmAndQwenTools minus bash

  test "shell-only surface (gpt-oss) keeps the rest":
    let p = Profile(name: "x.gpt-oss", model: "gpt-oss-120b", family: "gpt-oss")
    bashToolDisabled = true
    defer: bashToolDisabled = false
    let s = setup(p)
    var names: seq[string]
    for t in s.tools:
      names.add t{"function"}{"name"}.getStr
    check "shell" notin names
    check names.len > 0

  test "flag off advertises bash again":
    let p = Profile(name: "zai.glm-5.1", model: "glm-5.1", family: "glm")
    bashToolDisabled = false
    let s = setup(p)
    var foundBash = false
    for t in s.tools:
      if t{"function"}{"name"}.getStr == "bash": foundBash = true
    check foundBash

const GoldenDir = "tests/testdata/fixtures/prompts"
  ## Byte-for-byte snapshots of every shipped family prompt plus its tool
  ## descriptions. Prompt text rides every request, so this locks it
  ## against accidental drift. After a deliberate prompt change,
  ## regenerate and review the diff like any source change:
  ##   <this test binary> --regen-golden

suite "meta requests: google native wire":
  let google = Profile(name: "google.gemini-4-neon", family: "gemini",
                       model: "gemini-4-neon",
                       url: "https://generativelanguage.googleapis.com/v1beta/openai",
                       key: "AIza-test")

  test "summarizer builds the native generateContent request":
    let req = buildMetaRequest(google,
      %*[{"role": "user", "content": "old turn"}],
      "summarize", "", 100)
    check req.nativeGemini
    check req.endpoint ==
      "https://generativelanguage.googleapis.com/v1beta/models/gemini-4-neon:generateContent"
    check not req.responses
    let body = parseJson(req.body)
    check body{"systemInstruction"}{"parts"}[0]{"text"}.getStr == "summarize"
    check body{"contents"}[0]{"parts"}[0]{"text"}.getStr == "old turn"
    check body{"generationConfig"}{"maxOutputTokens"}.getInt == 100

  test "btw aside maps tool_choice none onto the native NONE mode":
    let req = buildMetaRequest(google,
      %*[{"role": "user", "content": "the conversation"}],
      "", "? question", 100, keepCachePrefix = true)
    check req.nativeGemini
    let body = parseJson(req.body)
    check body{"toolConfig"}{"functionCallingConfig"}{"mode"}.getStr == "NONE"

  test "deepseek summarizer disables thinking while :btw keeps cache-prefix effort":
    let ds = Profile(name: "deepseek.deepseek-flash", model: "deepseek-flash",
                     family: "deepseek", reasoning: "high",
                     url: "https://api.deepseek.com/v1", key: "k")
    let hist = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "hello"}
    ]
    let sumReq = buildMetaRequest(ds, hist, "summarize", "", SummarizeMaxTokens)
    let sumBody = parseJson(sumReq.body)
    check sumBody{"thinking"}{"type"}.getStr == "disabled"
    check not sumBody.hasKey("reasoning_effort")
    let btwReq = buildBtwRequest(ds, hist, "what did we do?")
    let btwBody = parseJson(btwReq.body)
    check btwBody{"thinking"}{"type"}.getStr == "enabled"
    check btwBody{"reasoning_effort"}.getStr == "high"
    check btwBody{"messages"}[2]{"reasoning_content"}.getStr == ""

suite "prompts: golden fixtures":
  test "every family prompt matches its golden fixture":
    createDir(GoldenDir)
    let regen = commandLineParams().contains("--regen-golden")
    for fam in GoldenFamilies:
      let s = setup(Profile(name: fam & ".m", model: "m", family: fam))
      let snap = s.prompt
        .replace("{{credit}}", "CREDIT")
        .replace("{{skills}}", "SKILLS") &
        "\n\n--- tools ---\n" & toolsDigest(s.tools)
      let path = GoldenDir / (fam & ".txt")
      if regen:
        writeFile(path, snap)
        continue
      check fileExists(path)
      if not fileExists(path): continue
      let golden = readFile(path)
      if golden == snap:
        check true
      else:
        var i = 0
        while i < min(golden.len, snap.len) and golden[i] == snap[i]:
          inc i
        proc around(x: string): string =
          let a = min(i, x.len)
          x[a ..< min(a + 60, x.len)]
        checkpoint fam & ": first diff at byte " & $i
        checkpoint "golden> " & around(golden)
        checkpoint "actual> " & around(snap)
        check false

# `Profile.family` is the prompt-lookup stem. Two model ids on
# `local-coding` share `.3code/local-coding.txt`. A missing file falls
# back to `otherSetup` (`OtherPreamble`); the configured name is not
# rewritten. A built-in override still selects that family's tuple.
suite "prompts: custom family local-coding":
  var origin = ""
  var savedXdg = ""
  var hadXdg = false
  var root = ""

  setup:
    origin = getCurrentDir()
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    if hadXdg: savedXdg = getEnv("XDG_CONFIG_HOME")
    root = getTempDir() / ("3code-local-coding-" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root / "xdg" / "3code")
    putEnv("XDG_CONFIG_HOME", root / "xdg")
    setCurrentDir(root)

  teardown:
    try: setCurrentDir(origin) except OSError: discard
    if hadXdg: putEnv("XDG_CONFIG_HOME", savedXdg)
    else: delEnv("XDG_CONFIG_HOME")
    if root.len > 0 and dirExists(root):
      try: removeDir(root) except OSError: discard

  test "two profiles share .3code/local-coding.txt":
    # Different model ids, one family stem. The file is present so lookup
    # can return the path; the missing-file die is the next test.
    createDir(".3code")
    const marker = "LOCAL-CODING-SHARED-PROMPT\n"
    writeFile(".3code" / "local-coding.txt", marker)
    let a = Profile(name: "acme.coder-a", model: "coder-a",
                    family: "local-coding")
    let b = Profile(name: "acme.reasoner-b", model: "reasoner-b",
                    family: "local-coding")
    check a.model != b.model
    check a.family == "local-coding"
    check b.family == "local-coding"
    let pathA = findSystemPromptOverride(a.family)
    let pathB = findSystemPromptOverride(b.family)
    let expected = getCurrentDir() / ".3code" / "local-coding.txt"
    check pathA == pathB
    check pathA == expected
    check fileExists(pathA)
    check not fileExists(getCurrentDir() / ".agents" / "local-coding.txt")
    check not fileExists(userConfigRoot() / "local-coding.txt")
    let promptA = buildSystemPrompt(a)
    let promptB = buildSystemPrompt(b)
    check promptA == marker
    check promptB == marker

  test "missing local-coding.txt is the case under test":
    # No project file, no .agents file, no user-config file. Both model
    # ids miss the same stem. buildSystemPrompt then calls setup, which
    # behaves as other and returns OtherPreamble.
    let a = Profile(name: "acme.coder-a", model: "coder-a",
                    family: "local-coding")
    let b = Profile(name: "acme.reasoner-b", model: "reasoner-b",
                    family: "local-coding")
    check a.model != b.model
    check not fileExists(getCurrentDir() / ".3code" / "local-coding.txt")
    check not fileExists(getCurrentDir() / ".agents" / "local-coding.txt")
    check not fileExists(userConfigRoot() / "local-coding.txt")
    check findSystemPromptOverride(a.family) == ""
    check findSystemPromptOverride(b.family) == ""
    let other = Profile(name: a.name, model: a.model, family: "other")
    let expected = buildSystemPrompt(other)
    let got = buildSystemPrompt(a)
    check got == expected
    check "not identified" in got

  test "setup local-coding matches other":
    let custom = setup(Profile(name: "acme.coder-a", model: "coder-a",
                               family: "local-coding"))
    let other = setup(Profile(name: "acme.coder-a", model: "coder-a",
                              family: "other"))
    check custom.prompt == other.prompt
    check $custom.tools == $other.tools
    check behaviorFamily("local-coding") == "other"
    check behaviorFamily("qwen") == "qwen"

  test "built-in override qwen keeps qwen prompt and tools":
    # glm version/variant tags must not steal the tuple from a built-in
    # override. variant "2" is not a qwen-tiny size, so this is the full
    # qwen surface, not qwenTinySetup and not glmSetup.
    let overridden = setup(Profile(name: "zai.glm-5.2", model: "glm-5.2",
                                   family: "qwen", version: "5",
                                   variant: "2"))
    let qwen = setup(Profile(name: "alibaba.qwen3.8-max",
                             model: "qwen3.8-max", family: "qwen"))
    let glm = setup(Profile(name: "zai.glm-5.2", model: "glm-5.2",
                            family: "glm", version: "5", variant: "2"))
    check overridden.prompt == qwen.prompt
    check $overridden.tools == $qwen.tools
    check overridden.prompt != glm.prompt
    check "Qwen" in overridden.prompt
