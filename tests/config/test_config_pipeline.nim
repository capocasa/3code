import std/[tables, unittest]
import threecode/[compact, config, modelname, prompts, types]

suite "config: shortModel":
  test "strips everything before last slash":
    check shortModel("openai/gpt-oss-120b") == "gpt-oss-120b"

  test "returns full string when no slash":
    check shortModel("gpt-oss-120b") == "gpt-oss-120b"

  test "handles nested paths":
    check shortModel("accounts/fireworks/models/glm-5p1") == "glm-5.1"

  test "canonicalizes the slash-stripped name":
    check shortModel("openai/GPT-OSS-120B") == "gpt-oss-120b"

  test "mistral's dash-flattened author strips too":
    check shortModel("zai-glm-5-3") == "glm-5.3"
    check shortModel("zai-glm-5-2") == "glm-5.2"
    check shortModel("z-ai-glm-5-3-flash") == "glm-5.3-flash"
    check shortModel("mistral-ai-mistral-large-2512") == "mistral-large-2512"

  test "ids no family parses keep the slash-stripped spelling":
    check shortModel("mistralai/codestral-2501") == "codestral-2501"
    check shortModel("SomeVendor/Weird-Model-9") == "weird-model-9"

suite "config: dedupModels":
  test "twin spellings of one model collapse, first wins":
    check dedupModels(@["glm-5-2", "zai-glm-5-2"]) == @["glm-5-2"]
    check dedupModels(@["zai-glm-5-2", "glm-5-2"]) == @["zai-glm-5-2"]

  test "exact duplicates collapse":
    check dedupModels(@["glm-5.3", "glm-5.3", "kimi-k3"]) ==
      @["glm-5.3", "kimi-k3"]

  test "distinct models are untouched":
    check dedupModels(@["glm-5.3", "glm-5.3-flash", "glm-5.3:free"]) ==
      @["glm-5.3", "glm-5.3-flash", "glm-5.3:free"]

suite "config: shortToFull":
  test "maps short to full":
    let t = shortToFull(@["openai/gpt-oss-120b", "meta/llama-4"])
    check t["gpt-oss-120b"] == "openai/gpt-oss-120b"
    check t["llama-4"] == "meta/llama-4"

  test "first occurrence wins on collision":
    let t = shortToFull(@["org/model", "model"])
    check t["model"] == "org/model"

  test "twin spellings collapse to one entry":
    let t = shortToFull(@["glm-5-2", "zai-glm-5-2"])
    check t.len == 1
    check t["glm-5.2"] == "glm-5-2"

  test "empty input returns empty table":
    let t = shortToFull(@[])
    check t.len == 0

suite "config: findModel":
  test "finds by full name":
    let p = ProviderRec(name: "test", models: @["org/model-a", "org/model-b"])
    check p.findModel("org/model-a") == 0

  test "finds by short name":
    let p = ProviderRec(name: "test", models: @["org/model-a", "org/model-b"])
    check p.findModel("model-b") == 1

  test "returns -1 when not found":
    let p = ProviderRec(name: "test", models: @["org/model-a"])
    check p.findModel("nonexistent") == -1

suite "config: inferProvider":
  test "recognizes sk-ant- as anthropic":
    check inferProvider("sk-ant-api03-xxx") == "anthropic"

  test "recognizes sk-or- as openrouter":
    check inferProvider("sk-or-v1-xxx") == "openrouter"

  test "recognizes nvapi- as nvidia":
    check inferProvider("nvapi-xxx") == "nvidia"

  test "recognizes tl_live_ as tesseracted":
    check inferProvider("tl_live_cc0c1429xxx") == "tesseracted"

  test "recognizes rlc- as relace":
    check inferProvider("rlc-0123456789abcdef0123456789abcdef") == "relace"

  test "recognizes sk-db- as darkbloom":
    check inferProvider("sk-db-0123456789abcdef") == "darkbloom"

  test "a vck_ key no longer claims vercel (the gateway is parked)":
    # Vercel's AI Gateway 403s every call until the account is
    # payment-verified, so the provider left the wizard catalog and its
    # key shape with it: an unclaimed key falls through to the prompt.
    check inferProvider("vck_xxxxxxxxxxxx") == ""
    check catalogUrl("vercel") == ""

  test "recognizes LLM_ as meta (Model API key shape)":
    check inferProvider("LLM_1607358788850350_nx9abcLJY") == "meta"

  test "recognizes sk-gateway- as aihubmix":
    check inferProvider("sk-gateway-xxxxxxxx") == "aihubmix"

  test "returns empty for unknown prefix":
    check inferProvider("my-custom-key") == ""

  test "recognizes the z.ai hex.hex key shape":
    check inferProvider(
      "0123456789abcdef0123456789abcdef.fedcba9876543210") == "zaicode"

  test "rejects near-miss z.ai shapes":
    # Halves too short, non-hex characters, multiple dots.
    check inferProvider("abcdefg.fedcba") == ""
    check inferProvider("zzzzzzzzzzzzzzzz.yyyyyyyyyyyyyyyy") == ""
    check inferProvider(
      "0123456789abcdef.0123456789abcdef.fedcba9876543210") == ""

suite "config: echoMasksAsKey":
  test "known key prefixes mask from the first characters":
    check echoMasksAsKey("nvapi-")
    check echoMasksAsKey("nvapi-typing")
    check echoMasksAsKey("sk-or-v1-abc")
    check echoMasksAsKey("AIza")

  test "z.ai shape masks without a catalog prefix":
    check echoMasksAsKey("0123456789abcdef0123456789abcdef.fedcba9876543210")

  test "provider names and urls never mask":
    for name in ["nvidia", "stub", "cheaperinference", "supergrok",
                 "claudecode"]:
      check not echoMasksAsKey(name)
    check not echoMasksAsKey("http://localhost:8000/v1")
    check not echoMasksAsKey("https://api.tesseracted.com/v1")

  test "prefixless secret masks once it outgrows provider names":
    check not echoMasksAsKey("a2345678901234567890")  # 20 chars: still visible
    check echoMasksAsKey("a23456789012345678901")  # 21 chars: key territory
    check echoMasksAsKey("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz")
    # Whitespace means it is not a single token, key or otherwise.
    check not echoMasksAsKey("a longer sentence past twenty chars")

suite "config: catalog urls":
  test "new providers resolve to their gateway urls":
    check catalogUrl("volccode") ==
      "https://ark.cn-beijing.volces.com/api/coding/v3"
    check catalogUrl("alibabatoken") ==
      "https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1"
    check catalogUrl("alibabatoken-cn") ==
      "https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"
    check catalogUrl("engy") == "https://api.engy.ai/v1"
    check catalogUrl("aihubmix") == "https://aihubmix.com/v1"
    check catalogUrl("cortecs") == "https://api.cortecs.ai/v1"
    check catalogUrl("relace") == "https://models.relace.ai/v1"
    check catalogUrl("darkbloom") == "https://api.darkbloom.dev/v1"
    check catalogUrl("meta") == "https://api.meta.ai/v1"
    check defaultNameFromUrl("https://api.meta.ai/v1") == "meta"

  test "first-party google urls name their wire":
    check defaultNameFromUrl(
      "https://generativelanguage.googleapis.com/v1beta") == "google"

suite "config: new known-good providers":
  test "glm rows ride the glm family":
    check knownGoodFamily("platte", "z-ai/glm-5.3") == "glm"
    check knownGoodFamily("volccode", "glm-5.3-flash") == "glm"
    check knownGoodFamily("engy", "glm-5.3") == "glm"
    check knownGoodTags("cortecs", "deepseek-v4.1-flash-1017") ==
      ("deepseek", "4.1", "flash-1017")

  test "wire repair restores author-prefixed ids":
    check knownGoodWireModel("platte", "glm-5.3") == "z-ai/glm-5.3"
    check knownGoodWireModel("openrouter", "deepseek/deepseek-v4.1-flash") ==
      "deepseek/deepseek-v4.1-flash"
    # Config persists normalized ids (prefix dropped, `v` before the
    # version folded away); both must repair back to the wire id.
    check knownGoodWireModel("alibabatoken-cn", "deepseek-4.1-flash-1017") ==
      "deepseek-v4.1-flash-1017"
    check knownGoodWireModel("aihubmix", "coding-glm-5.3-free") ==
      "coding-glm-5.3-free"

  test "dated qualifier repairs onto the curated id":
    # Only with a designator before the date: a bare trailing date
    # normalizes into the version (`glm-5.3.260828`), which the dash-tail
    # repair does not reach.
    check knownGoodWireModel("engy", "glm-5.3-flash-260828") ==
      "glm-5.3-flash"

  test "a curated dated snapshot wins over its base row":
    # The 1214 row sits after deepseek-4.1-flash in the table; the exact
    # row has to win over the qualifier-tail repair onto the base.
    check knownGoodWireModel("openrouter", "deepseek-4.1-flash-1214") ==
      "deepseek/deepseek-v4.1-flash-1214"
    check knownGoodReasoning("openrouter", "deepseek-4.1-flash-1214") == "low"
    # An uncurated date still repairs onto the base row.
    check knownGoodWireModel("openrouter", "deepseek-4.1-flash-1231") ==
      "deepseek/deepseek-v4.1-flash"

  test "relace rows ride the hosted families":
    check knownGoodFamily("relace", "z-ai/glm-5.3") == "glm"
    check knownGoodFamily("relace", "moonshotai/kimi-k3") == "kimi"
    check knownGoodTags("relace", "deepseek-ai/DeepSeek-V4.1-Flash") ==
      ("deepseek", "4.1", "flash")

  test "relace wire repair restores the namespaced ids":
    check knownGoodWireModel("relace", "glm-5.3") == "z-ai/glm-5.3"
    check knownGoodWireModel("relace", "glm-5.3-flash") ==
      "z-ai/glm-5.3-flash"
    check knownGoodWireModel("relace", "deepseek-4.1-flash") ==
      "deepseek-ai/DeepSeek-V4.1-Flash"
    check knownGoodWireModel("relace", "kimi-k3") == "moonshotai/kimi-k3"

  test "darkbloom rows ride the hosted families":
    check knownGoodFamily("darkbloom", "glm-5.3-flash") == "glm"
    check knownGoodFamily("darkbloom", "EigenLabs/Qwen3.8-27B-4bit-mtp") == "qwen"
    check knownGoodTags("darkbloom", "nvidia-nemotron-3.5-lightning") ==
      ("nemotron", "3.5", "lightning")
    check knownGoodTags("darkbloom", "mimo-v2.6-flash-mopd") ==
      ("mimo", "2.6", "flash-mopd")

  test "darkbloom wire repair restores the catalog ids":
    # Mixed-case catalog ids, and the EigenLabs build id whose prefix
    # normalization strips.
    check knownGoodWireModel("darkbloom", "glm-5.3-flash") == "glm-5.3-flash"
    check knownGoodWireModel("darkbloom", "qwen-3.5-9b") == "Qwen3.5-9B"
    check knownGoodWireModel("darkbloom", "qwen-3.8-27b-4bit-mtp") ==
      "EigenLabs/Qwen3.8-27B-4bit-mtp"
    check knownGoodWireModel("darkbloom", "nemotron-3.5-super") ==
      "nvidia-nemotron-3.5-super"

  test "engy carries the fleet's own context cap":
    check contextWindowFor("glm-5.3") == 1_000_000
    let engyGlm = curatedFor("engy")
    check "glm-5.3" in engyGlm
    for combo in KnownGoodCombos:
      if combo.provider == "engy" and combo.model == "glm-5.3":
        check combo.contextWindow == 327_680
        check combo.maxTokens == 32768

  test "jarvislabs rows ride the hosted families":
    check knownGoodFamily("jarvislabs", "glm-5.3") == "glm"
    check knownGoodFamily("jarvislabs", "glm-5.3-flash") == "glm"
    check knownGoodFamily("jarvislabs", "deepseek-v4.1-flash-1017-cyber") ==
      "deepseek"
    check knownGoodTags("jarvislabs", "nemotron-3.5-super-vl-120b-a12b-nvfp4") ==
      ("nemotron", "3.5", "super-vl")
    check knownGoodTags("jarvislabs", "qwen-3.8-27b-fp8") ==
      ("qwen", "3.8", "27b")

  test "jarvislabs caps GLM-5.3 at the served 230K window":
    for combo in KnownGoodCombos:
      if combo.provider == "jarvislabs" and combo.model == "glm-5.3":
        check combo.contextWindow == 235_520
      if combo.provider == "jarvislabs" and combo.model == "glm-5.3-flash":
        check combo.contextWindow == 1_000_000

  test "entrim and inceptron ride the hosted catalog ids":
    check catalogUrl("entrim") == "https://api.entrim.ai/v1"
    check catalogUrl("inceptron") == "https://api.inceptron.io/v1"
    let entrim = curatedFor("entrim")
    check "zai-org/GLM-5.3" in entrim
    check "zai-org/GLM-5.3-Flash" in entrim
    check "deepseek-ai/DeepSeek-V4.1-Flash-1017" in entrim
    check "Qwen/Qwen3.8-27B" in entrim
    check knownGoodFamily("entrim", "zai-org/GLM-5.3") == "glm"
    check knownGoodTags("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1017") ==
      ("deepseek", "4.1", "flash-1017")
    check knownGoodReasoning("entrim", "zai-org/GLM-5.3-Flash") == "low"

  test "entrim and inceptron config ids repair to the wire ids":
    # Config persists the normalized id; the author prefix must come
    # back before the request goes out.
    check knownGoodWireModel("entrim", "glm-5.3-flash") ==
      "zai-org/GLM-5.3-Flash"
    check knownGoodWireModel("entrim", "deepseek-4.1-flash-1017") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1017"
    check knownGoodWireModel("entrim", "qwen-3.8-27b") == "Qwen/Qwen3.8-27B"
    check knownGoodWireModel("inceptron", "kimi-k2.7-code") ==
      "moonshotai/Kimi-K2.7-Code"
    check knownGoodWireModel("inceptron", "glm-5.3") == "zai-org/GLM-5.3"

  test "entrim abliterated rows carry a lowercase -uncensored suffix":
    # The endpoint spells them `Uncensored`; the wire id keeps that case,
    # everything configs carry and users type is the normalized form.
    let entrim = curatedFor("entrim")
    check "zai-org/GLM-5.3-Uncensored" in entrim
    check "zai-org/GLM-5.3-Flash-Uncensored" in entrim
    check "deepseek-ai/DeepSeek-V4.1-Flash-1017-Uncensored" in entrim
    check normalizeModelName("zai-org/GLM-5.3-Uncensored") ==
      "glm-5.3-uncensored"
    check normalizeModelName("zai-org/GLM-5.3-Flash-Uncensored") ==
      "glm-5.3-flash-uncensored"
    check normalizeModelName("deepseek-ai/DeepSeek-V4.1-Flash-1017-Uncensored") ==
      "deepseek-4.1-flash-1017-uncensored"
    check knownGoodTags("entrim", "zai-org/GLM-5.3-Uncensored") ==
      ("glm", "5", "3-uncensored")
    check knownGoodFamily("entrim", "deepseek-4.1-flash-1017-uncensored") ==
      "deepseek"
    check knownGoodWireModel("entrim", "glm-5.3-flash-uncensored") ==
      "zai-org/GLM-5.3-Flash-Uncensored"
    check knownGoodWireModel("entrim", "deepseek-4.1-flash-1017-uncensored") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1017-Uncensored"
    check not knownGoodVision("entrim", "zai-org/GLM-5.3-Uncensored")

  test "DeepSeek V4.1 Flash 1214 is known-good where the snapshot is served":
    # The 2026-12-14 snapshot replaces -1017 on the hosts that pin
    # dated ids; the undated-alias providers keep their moving `flash`
    # rows and need no new entry.
    check "deepseek-ai/DeepSeek-V4.1-Flash-1214" in curatedFor("entrim")
    check "deepseek-ai/DeepSeek-V4.1-Flash-1214-Uncensored" in curatedFor("entrim")
    check "deepseek-ai/DeepSeek-V4.1-Flash-1214" in curatedFor("sference")
    check "deepseek-v4.1-flash-1214" in curatedFor("engy")
    check "deepseek-v4.1-flash-1214" in curatedFor("cortecs")
    check knownGoodTags("entrim", "deepseek-4.1-flash-1214") ==
      ("deepseek", "4.1", "flash-1214")
    check knownGoodTags("entrim", "deepseek-4.1-flash-1214-uncensored") ==
      ("deepseek", "4.1", "flash-1214-uncensored")
    check knownGoodWireModel("entrim", "deepseek-4.1-flash-1214") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1214"
    check knownGoodWireModel("entrim", "deepseek-4.1-flash-1214-uncensored") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1214-Uncensored"
    check knownGoodWireModel("sference", "deepseek-4.1-flash-1214") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1214"
    check knownGoodWireModel("cortecs", "deepseek-4.1-flash-1214") ==
      "deepseek-v4.1-flash-1214"
    check knownGoodFamily("engy", "deepseek-v4.1-flash-1214") == "deepseek"
    # The -1017 rows stay for configs already pinned to that snapshot.
    check knownGoodWireModel("entrim", "deepseek-4.1-flash-1017") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1017"
    # The -1214 snapshot is multimodal weights; the identity-wide sweep
    # marks every hosting of it (entrim, sference, engy, cortecs,
    # openrouter).
    check knownGoodVision("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1214")
    check knownGoodVision("sference", "deepseek-ai/DeepSeek-V4.1-Flash-1214")
    check knownGoodVision("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1017")

  test "text-only inceptron rows stay vision-off":
    # Inceptron declares image input for some models on /v1/models, but
    # Kimi K2.6 is text-only weights; `[params] vision = on` opts in.
    check not knownGoodVision("inceptron", "moonshotai/Kimi-K2.6")

  test "sailresearch covers its already-supported Sail models":
    check catalogUrl("sailresearch") == "https://api.sailresearch.com/v1"
    check defaultNameFromUrl("https://api.sailresearch.com/v1") ==
      "sailresearch"
    let sail = curatedFor("sailresearch")
    check "zai-org/GLM-5.3" in sail
    check "zai-org/GLM-5.3-Flash" in sail
    check "deepseek-ai/DeepSeek-V4-Flash-0731" in sail
    check "deepseek-ai/DeepSeek-V4.1-Flash-1017" in sail
    check "deepseek-ai/DeepSeek-V4.1-Flash-1214" in sail
    check "moonshotai/Kimi-K3" in sail
    check "moonshotai/Kimi-K3.1-Pro" in sail
    check "google/gemma-4-31B-it" in sail
    check "nvidia/Gemma-4-31B-IT-NVFP4" in sail
    check "Amazon-FMR/Ergo" in sail
    # Flex-only on Sail, so it cannot run through synchronous chat.
    check "Qwen/Qwen3.6-35B-A3B" notin sail
    check knownGoodFamily("sailresearch", "zai-org/GLM-5.3") == "glm"
    check knownGoodTags("sailresearch", "deepseek-ai/DeepSeek-V4.1-Flash-1214") ==
      ("deepseek", "4.1", "flash-1214")
    check knownGoodTags("sailresearch", "Amazon-FMR/Ergo") == ("ergo", "1", "0")
    check knownGoodReasonings("sailresearch", "moonshotai/Kimi-K3.1-Pro") ==
      @["low", "high", "max"]
    check knownGoodReasonings("sailresearch", "zai-org/GLM-5.3") ==
      @["low", "high", "max"]

  test "sailresearch wire repair restores the catalog ids":
    check knownGoodWireModel("sailresearch", "glm-5.3-flash") ==
      "zai-org/GLM-5.3-Flash"
    check knownGoodWireModel("sailresearch", "deepseek-4.1-flash-1214") ==
      "deepseek-ai/DeepSeek-V4.1-Flash-1214"
    check knownGoodWireModel("sailresearch", "kimi-k3.1-pro") ==
      "moonshotai/Kimi-K3.1-Pro"
    check knownGoodWireModel("sailresearch", "ergo") == "Amazon-FMR/Ergo"

  test "sailresearch uses max_completion_tokens":
    let sail = Profile(name: "sailresearch.glm-5.3",
                       model: "zai-org/GLM-5.3", family: "glm")
    check maxTokensField(sail) == "max_completion_tokens"
    let zai = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
    check maxTokensField(zai) == "max_tokens"

  test "ergo rows ride the always-reasons ladder":
    check knownGoodFamily("bedrock", "global.amazon.ergo-1.0") == "ergo"
    check knownGoodTags("bedrock", "us.amazon.ergo-1.0") == ("ergo", "1", "0")
    check knownGoodReasonings("bedrock", "global.amazon.ergo-1.0") ==
      @["low", "medium", "high", "xhigh", "max"]
    check knownGoodContextWindow("bedrock", "global.amazon.ergo-1.0") == 1_048_568

  test "bedrock dotted wire ids resolve and normalize region prefixes away":
    check knownGoodFamily("bedrock", "zai.glm-5") == "glm"
    check knownGoodFamily("bedrock", "openai.gpt-oss-120b-1:0") == "gpt-oss"
    check knownGoodFamily("bedrock", "qwen.qwen3-235b-a22b-2507-v1:0") == "qwen"
    check knownGoodTags("bedrock", "moonshotai.kimi-k2.5") == ("kimi", "2", "5")
    check knownGoodReasoning("bedrock", "deepseek.v3.2") == "medium"
    check normalizeModelName("us.amazon.ergo-1.0") == "ergo-1.0"
    check normalizeModelName("global.amazon.ergo-1.0") == "ergo-1.0"
    check normalizeModelName("zai.glm-5.3") == "glm-5.3"

suite "config: curatedFor":
  test "returns models for known provider":
    let models = curatedFor("zai")
    check models.len > 0

  test "returns empty for unknown provider":
    check curatedFor("nonexistent").len == 0

suite "config: resolveFamily":
  test "known-good combo returns its family":
    let prov = ProviderRec(name: "zai", models: @["glm-5.1"])
    let prof = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    check resolveFamily(prov, prof) == "glm"

  test "unknown-provider expects other":
    # Target fallback is "other", not "glm", with or without --experimental.
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    let prov = ProviderRec(name: "test", models: @["unknown-model"])
    let prof = Profile(name: "test.unknown-model", model: "unknown-model")
    for experimental in [false, true]:
      experimentalEnabled = experimental
      let got = resolveFamily(prov, prof)
      if got != "other":
        checkpoint("FAIL unknown-provider expects other experimental=" &
          $experimental & " got=" & got & " want=other")
      check got == "other"

  test "uncurated google model defaults to gemini":
    let prov = ProviderRec(name: "google", models: @["gemini-9-unreleased"])
    let prof = Profile(name: "google.gemini-9-unreleased", model: "gemini-9-unreleased")
    check resolveFamily(prov, prof) == "gemini"

  test "uncurated google gemma model defaults to other":
    let prov = ProviderRec(name: "google", models: @["gemma-9-it"])
    let prof = Profile(name: "google.gemma-9-it", model: "gemma-9-it")
    check resolveFamily(prov, prof) == "other"

  test "uncurated meta model defaults to muse":
    let prov = ProviderRec(name: "meta", models: @["muse-spark-9.9"])
    let prof = Profile(name: "meta.muse-spark-9.9", model: "muse-spark-9.9")
    check resolveFamily(prov, prof) == "muse"

  test "curated openrouter muse rides the muse family":
    let prov = ProviderRec(name: "openrouter", models: @["meta/muse-spark-1.3"])
    let prof = Profile(name: "openrouter.meta/muse-spark-1.3",
                       model: "meta/muse-spark-1.3")
    check resolveFamily(prov, prof) == "muse"

  test "uncurated muse id defaults to muse on the Muse hosts":
    for name in ["openrouter", "cheaperinference", "together", "deepinfra"]:
      let prov = ProviderRec(name: name, models: @["muse-spark-9.9"])
      let prof = Profile(name: name & ".muse-spark-9.9", model: "muse-spark-9.9")
      check resolveFamily(prov, prof) == "muse"

  test "muse id on an unrelated provider is not muse":
    # Absent override: not the Muse inference, and not the old glm fallback.
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    let prov = ProviderRec(name: "zai", models: @["muse-spark-1.3"])
    let prof = Profile(name: "zai.muse-spark-1.3", model: "muse-spark-1.3")
    for experimental in [false, true]:
      experimentalEnabled = experimental
      let got = resolveFamily(prov, prof)
      if got != "other" or got == "muse":
        checkpoint("FAIL experimental=" & $experimental &
          " unrelated zai/muse-spark-1.3 got=" & got &
          " want=other not-muse")
      check got == "other"
      check got != "muse"

  test "explicit family wins over curated row and inferences":
    # Non-empty provider family wins for curated and inferred rows, whether
    # or not --experimental is set.
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    let cases = [
      ("zai", "glm-5.1"),
      ("google", "gemini-9-unreleased"),
      ("google", "gemma-9-it"),
      ("meta", "muse-spark-9.9"),
      ("openrouter", "muse-spark-9.9"),
      ("cheaperinference", "muse-spark-9.9"),
      ("together", "muse-spark-9.9"),
      ("deepinfra", "muse-spark-9.9"),
    ]
    for experimental in [false, true]:
      experimentalEnabled = experimental
      for fam in ["other", "local-coding"]:
        for (provider, model) in cases:
          let prov = ProviderRec(name: provider, family: fam,
                                 models: @[model])
          let prof = Profile(name: provider & "." & model, model: model)
          let got = resolveFamily(prov, prof)
          if got != fam:
            checkpoint("FAIL experimental=" & $experimental &
              " both-flag override FAIL override=" & fam & " " &
              provider & "/" & model & " got=" & got & " want=" & fam)
          check got == fam

  test "absent override keeps google gemma meta and muse-host inferences":
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    let cases = [
      ("google", "gemini-9-unreleased", "gemini"),
      ("google", "gemma-9-it", "other"),
      ("meta", "muse-spark-9.9", "muse"),
      ("openrouter", "muse-spark-9.9", "muse"),
      ("cheaperinference", "muse-spark-9.9", "muse"),
      ("together", "muse-spark-9.9", "muse"),
      ("deepinfra", "muse-spark-9.9", "muse"),
    ]
    for experimental in [false, true]:
      experimentalEnabled = experimental
      for (provider, model, want) in cases:
        let prov = ProviderRec(name: provider, models: @[model])
        let prof = Profile(name: provider & "." & model, model: model)
        let got = resolveFamily(prov, prof)
        if got != want:
          checkpoint("FAIL experimental=" & $experimental &
            " absent-override " & provider & "/" & model &
            " got=" & got & " want=" & want)
        check got == want

  test "experimental family override still wins over google default":
    # Override is unconditional: strip + lowercase, flag on or off.
    # Whitespace-only is not an override and falls through to gemini.
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    let prof = Profile(name: "google.some-other", model: "some-other")
    for experimental in [false, true]:
      experimentalEnabled = experimental
      let prov = ProviderRec(name: "google", family: "  GLM  ",
                             models: @["some-other"])
      let got = resolveFamily(prov, prof)
      if got != "glm":
        checkpoint("FAIL experimental=" & $experimental &
          " google override got=" & got & " want=glm")
      check got == "glm"
    let blank = ProviderRec(name: "google", family: "   ",
                            models: @["some-other"])
    experimentalEnabled = false
    check resolveFamily(blank, prof) == "gemini"

suite "config: resolveReasoning":
  test "provider config reasoning wins":
    let prov = ProviderRec(reasoning: "high")
    let prof = Profile(name: "test.model", model: "model")
    check resolveReasoning(prov, prof) == "high"

  test "falls back to known-good default":
    let prov = ProviderRec(name: "zai")
    let prof = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    check resolveReasoning(prov, prof) == "on"

  test "returns empty when nothing set":
    let prov = ProviderRec()
    let prof = Profile(name: "unknown.model", model: "model")
    check resolveReasoning(prov, prof) == ""

  test "experimental skips known-good default":
    let prov = ProviderRec(name: "zai")
    let prof = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    experimentalEnabled = true
    check resolveReasoning(prov, prof) == ""
    experimentalEnabled = false

  test "experimental still honors provider config":
    let prov = ProviderRec(name: "zai", reasoning: "high")
    let prof = Profile(name: "zai.glm-5.1", model: "glm-5.1")
    experimentalEnabled = true
    check resolveReasoning(prov, prof) == "high"
    experimentalEnabled = false

  test "experimental: availableReasonings is empty (free-form)":
    let prov = ProviderRec(name: "zai")
    experimentalEnabled = true
    var empty: seq[string]
    check availableReasonings(prov, "glm", "glm-5.1") == empty
    experimentalEnabled = false

suite "config: tiers":
  test "sailresearch offers the three service tiers, asap default":
    check knownGoodTiers("sailresearch", "zai-org/GLM-5.3") ==
      @["asap", "balanced", "flex"]
    check knownGoodTiers("sailresearch", "moonshotai/Kimi-K3.1-Pro") ==
      @["asap", "balanced", "flex"]
    check knownGoodTierDefault("sailresearch", "zai-org/GLM-5.3") == "asap"
    check knownGoodTierServiceTier("sailresearch", "zai-org/GLM-5.3", "asap") == ""
    check knownGoodTierServiceTier("sailresearch", "zai-org/GLM-5.3", "balanced") ==
      "balanced"
    check knownGoodTierServiceTier("sailresearch", "zai-org/GLM-5.3", "flex") ==
      "flex"

  test "fireworks field tiers and the fast lane":
    check knownGoodTiers("fireworks", "accounts/fireworks/models/kimi-k3") ==
      @["standard", "priority", "spot", "fast"]
    check knownGoodTierDefault("fireworks",
      "accounts/fireworks/models/kimi-k3") == "standard"
    check knownGoodTierWireModel("fireworks",
      "accounts/fireworks/models/kimi-k3", "fast") ==
      "accounts/fireworks/routers/kimi-k3-fast"
    check knownGoodTierServiceTier("fireworks",
      "accounts/fireworks/models/kimi-k3", "priority") == "priority"
    check knownGoodTierServiceTier("fireworks",
      "accounts/fireworks/models/kimi-k3", "spot") == "spot"
    # minimax-m3 answered 403 for spot on the probed account
    check knownGoodTiers("fireworks", "accounts/fireworks/models/minimax-m3") ==
      @["standard", "priority"]

  test "endpoint-id tiers swap the wire model":
    check knownGoodTiers("kimi", "kimi-k3.1-pro") == @["standard", "highspeed"]
    check knownGoodTierWireModel("kimi", "kimi-k3.1-pro", "highspeed") ==
      "kimi-k3.1-pro-highspeed"
    check knownGoodTierWireModel("baseten", "zai-org/GLM-5.3", "fast") ==
      "zai-org/GLM-5.3-Fast"
    check knownGoodTierWireModel("opencode", "deepseek-v4.1-flash", "free") ==
      "deepseek-v4.1-flash-free"
    check knownGoodTierWireModel("kimi", "kimi-k3.1-pro", "standard") == ""

  test "together and off-table pairs have no tier knob":
    var empty: seq[string]
    check knownGoodTiers("together", "zai-org/GLM-5.1") == empty
    check knownGoodTierDefault("together", "zai-org/GLM-5.1") == ""
    check knownGoodTiers("kimi", "glm-5.3") == empty

  test "the tier ids resolve back to base plus tier":
    check knownGoodTierFromWireId("kimi", "kimi-k3.1-pro-highspeed") ==
      ("kimi-k3.1-pro", "highspeed")
    check knownGoodTierFromWireId("fireworks",
      "accounts/fireworks/routers/kimi-k3-fast") ==
      ("accounts/fireworks/models/kimi-k3", "fast")
    check knownGoodTierFromWireId("kimi", "kimi-k3.1-pro") == ("", "")

  test "tier rows left the model list":
    check "kimi-k3.1-pro-highspeed" notin curatedFor("kimi")
    check "zai-org/GLM-5.2-Fast" notin curatedFor("baseten")
    check "accounts/fireworks/routers/kimi-k3-fast" notin curatedFor("fireworks")

  test "resolveTier: config wins, then implied, then default":
    let prov = ProviderRec(name: "kimi")
    let prof = Profile(name: "kimi.kimi-k3.1-pro", model: "kimi-k3.1-pro")
    check resolveTier(prov, prof) == "standard"
    check resolveTier(prov, prof, "highspeed") == "highspeed"
    let picked = ProviderRec(name: "kimi", tier: "highspeed")
    check resolveTier(picked, prof, "standard") == "highspeed"

  test "experimental skips the default but keeps an implied tier":
    let prov = ProviderRec(name: "sailresearch")
    let prof = Profile(name: "sailresearch.zai-org/GLM-5.3",
                       model: "zai-org/GLM-5.3")
    experimentalEnabled = true
    check resolveTier(prov, prof) == ""
    check resolveTier(prov, prof, "balanced") == "balanced"
    experimentalEnabled = false

  test "availableTiers honors config overrides":
    let prov = ProviderRec(name: "kimi", tiers: @["standard", "highspeed", "bulk"])
    check availableTiers(prov, "kimi-k3.1-pro") == @["standard", "highspeed", "bulk"]

  test "buildProfile resolves tier from the table, config and a tier id":
    let prov = ProviderRec(name: "kimi", url: "https://api.kimi.example/v1",
      key: "sk-test", models: @["kimi-k3.1-pro", "kimi-k3.1-pro-highspeed"])
    let base = buildProfile("kimi", @[prov], "kimi.kimi-k3.1-pro")
    check base.model == "kimi-k3.1-pro"
    check base.tier == "standard"
    let fast = buildProfile("kimi", @[prov], "kimi.kimi-k3.1-pro-highspeed")
    check fast.model == "kimi-k3.1-pro"
    check fast.tier == "highspeed"
    var picked = prov
    picked.tier = "highspeed"
    let cfg = buildProfile("kimi", @[picked], "kimi.kimi-k3.1-pro")
    check cfg.tier == "highspeed"

suite "config: buildProfile":
  test "builds profile for valid provider and model":
    let prov = ProviderRec(name: "test", url: "https://api.test.com",
                           key: "sk-test", models: @["model-a"])
    let prof = buildProfile("test", @[prov], "test.model-a")
    check prof.name == "test.model-a"
    check prof.model == "model-a"
    check prof.url == "https://api.test.com"

  test "returns empty profile for unknown provider":
    let prof = buildProfile("", @[], "nonexistent.model")
    check prof.name == ""

  test "curated Muse pair builds without a family override":
    let prov = ProviderRec(name: "meta", url: "https://api.meta.ai/v1",
                           key: "LLM_test", models: @["muse-spark-1.3"])
    let prof = buildProfile("meta", @[prov], "meta.muse-spark-1.3")
    check prof.model == "muse-spark-1.3"
    check prof.family == "muse"
    check prof.reasoning == "high"
    check prof.vision
    check knownGoodGeneration(prof).maxTokens == 65536

  test "explicit current is honored even when not known-good":
    # [settings] current is the user's word: a curated combo elsewhere in
    # the config must not silently replace it (stefani 20260921: current
    # deepseek.deepseek-v4-flash was swapped for novita.tencent/hy3 at
    # every startup because the catalog had dropped the deepseek combo).
    let zai = ProviderRec(name: "zai", url: "https://api.z.ai",
                          key: "sk-test", models: @["glm-5.1"])
    let mine = ProviderRec(name: "mine", url: "https://api.mine/v1",
                           key: "sk-test", models: @["weird-model"])
    experimentalEnabled = false
    let prof = buildProfile("mine.weird-model", @[zai, mine], "")
    check prof.name == "mine.weird-model"
    check prof.url == "https://api.mine/v1"

  test "picks first model when no model specified":
    let prov = ProviderRec(name: "test", url: "https://api.test.com",
                           key: "sk-test", models: @["model-a", "model-b"])
    let prof = buildProfile("test", @[prov], "test")
    check prof.model == "model-a"

suite "config: gateExperimental":
  test "allows known-good profile":
    let p = Profile(name: "zai.glm-5.1", family: "glm", model: "glm-5.1")
    check gateExperimental(p) == true

  test "blocks unknown profile when not experimental":
    let p = Profile(name: "unknown.model", model: "model")
    check gateExperimental(p) == false

  test "allows empty profile":
    check gateExperimental(Profile()) == true

suite "config: orderedModels":
  test "wizard-entered order is preserved":
    let prov = ProviderRec(name: "zai", models: @["unknown", "glm-5.1"])
    check orderedModels(prov) == @["unknown", "glm-5.1"]
  test "firstModel is the first entered model":
    let prov = ProviderRec(name: "zai", models: @["unknown", "glm-5.1"])
    check firstModel(prov) == "unknown"
  test "firstModel on empty provider":
    check firstModel(ProviderRec(name: "zai")) == ""
