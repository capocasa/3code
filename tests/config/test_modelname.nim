import std/[unittest, strutils]
import threecode/[config, modelname]

suite "modelname: normalizeModelName":

  test "glm-5.3-flash":
    check normalizeModelName("zai-org/GLM-5.3-Flash") == "glm-5.3-flash"

  test "dotted provider path stripped to last slash":
    check normalizeModelName("accounts/fireworks/models/glm-5p1") == "glm-5.1"

  test "p-notation normalized to dots":
    check normalizeModelName("kimi-k2p6") == "kimi-k2.6"

  test "dash-separated version normalized to dots":
    check normalizeModelName("zai-glm-5-3-flash") == "glm-5.3-flash"

  test "glued family and version":
    check normalizeModelName("hy3") == "hy3"
    check normalizeModelName("hy4") == "hy4"
    check normalizeModelName("qwen3.8-27b") == "qwen-3.8-27b"
    check normalizeModelName("glm5.3-flash") == "glm-5.3-flash"

  test "a retired id folds onto its successor":
    # Tencent decommissioned `hy4-preview` at 2026-12-07; the GA build
    # answers to `hy4`. A config, session or picker still spelling the
    # old id must resolve to the live row, not ship the dead wire id.
    check normalizeModelName("tencent/hy4-preview") == "hy4"
    check normalizeModelName("Hy4-Preview") == "hy4"
    check normalizeModelName("hy4") == "hy4"

  test "qwen4 and minimax m4":
    check normalizeModelName("qwen4-max") == "qwen4-max"
    check normalizeModelName("alibaba/qwen4-max") == "qwen4-max"
    check normalizeModelName("qwen4-35b-a3b") == "qwen4-35b-a3b"
    check normalizeModelName("minimax-m4") == "minimax-m4"
    check normalizeModelName("MiniMax-M4") == "minimax-m4"

  test "v-prefixed version":
    check normalizeModelName("deepseek-v4-flash") == "deepseek4-flash"

  test "bare family":
    check normalizeModelName("Inkling") == "inkling"

  test "suffix after colon":
    check normalizeModelName("thinkingmachines/inkling:free") == "inkling:free"

  test "mistral family":
    check normalizeModelName("mistralai/mistral-large-2512") == "mistral-large-2512"
    check normalizeModelName("mistral-medium-3-5") == "mistral-medium-3-5"
    check normalizeModelName("mistral-large-latest") == "mistral-large-latest"

  test "qualifiers kept in order":
    check normalizeModelName("Qwen/Qwen3.6-35B-A3B-FP8") == "qwen-3.6-35b-a3b-fp8"

  test "designator before version":
    check normalizeModelName("poolside/laguna-s-2.1") == "laguna-s-2.1"

  test "single-digit version omits dash":
    check normalizeModelName("tencent/hy3-preview") == "hy3-preview"

  test "unknown family lowercased unchanged":
    check normalizeModelName("SomeVendor/Weird-Model-9") == "somevendor/weird-model-9"

  test "version-only after family":
    check normalizeModelName("glm-5") == "glm5"

  test "version with letter tail keeps dash":
    check normalizeModelName("qwen3.8-2.4t-a95b") == "qwen-3.8-2.4t-a95b"

  test "grok build version":
    check normalizeModelName("grok-build-0.1") == "grok-build-0.1"

  test "gpt-oss family wins over gpt":
    check normalizeModelName("openai/gpt-oss-120b") == "gpt-oss-120b"

  test "o-series maps to gpt":
    check normalizeModelName("o3-mini") == "gpt-o3-mini"

  test "kimi k3":
    check normalizeModelName("moonshotai/Kimi-K3") == "kimi-k3"
    check normalizeModelName("k3") == "kimi-k3"
    check normalizeModelName("kimi3") == "kimi-k3"
    check normalizeModelName("kimi-k2.6") == "kimi-k2.6"
    check normalizeModelName("kimi-2.6") == "kimi-k2.6"

  test "kimi k3.1":
    check normalizeModelName("moonshotai/Kimi-K3.1-Pro") == "kimi-k3.1-pro"
    check normalizeModelName("k3.1-pro") == "kimi-k3.1-pro"
    check normalizeModelName("kimi3.1-pro") == "kimi-k3.1-pro"
    # Venice flattens the dot: kimi-k3-1-pro
    check normalizeModelName("kimi-k3-1-pro-highspeed") ==
      "kimi-k3.1-pro-highspeed"
    check normalizeModelName("kimi-k3.1-pro-highspeed") ==
      "kimi-k3.1-pro-highspeed"
    # Fireworks spells the generation flat without the dot: k3p1
    check normalizeModelName("accounts/fireworks/models/kimi-k3p1-pro") ==
      "kimi-k3.1-pro"

  test "kimi k3.2":
    check normalizeModelName("moonshotai/Kimi-K3.2-Flash") ==
      "kimi-k3.2-flash"
    check normalizeModelName("kimi-k3.2-flash") == "kimi-k3.2-flash"
    # kimicode's bare wire id
    check normalizeModelName("k3.2-flash") == "kimi-k3.2-flash"

  test "mimo v2.6 hosts":
    check normalizeModelName("xiaomi/mimo-v2.6-pro-ultraspeed") ==
      "mimo-2.6-pro-ultraspeed"
    check normalizeModelName("xiaomimimo/mimo-v2.6-flash") ==
      "mimo-2.6-flash"
    check normalizeModelName("xiaomi-mimo-v2-6-flash") == "mimo-2.6-flash"

  test "gpt 6.2 spellings":
    check normalizeModelName("gpt-6.2-astra") == "gpt-6.2-astra"
    check normalizeModelName("openai/gpt-6.2-astra") == "gpt-6.2-astra"
    check normalizeModelName("openai/gpt-6.2-astra-pro") == "gpt-6.2-astra-pro"

  test "gpt 6.3 spellings":
    check normalizeModelName("gpt-6.3-astra") == "gpt-6.3-astra"
    check normalizeModelName("openai/gpt-6.3-astra") == "gpt-6.3-astra"
    check normalizeModelName("openai/gpt-6.3-astra-pro") == "gpt-6.3-astra-pro"

  test "gpt 6.1 spellings":
    check normalizeModelName("gpt-6.1-terra") == "gpt-6.1-terra"
    check normalizeModelName("openai/gpt-6.1-sol-pro") == "gpt-6.1-sol-pro"
    # Venice dash-spells the dot; both sides normalize alike so the
    # known-good lookup matches the row.
    check normalizeModelName("openai-gpt-61-terra") == "gpt-61-terra"

  test "context-size qualifier after series version":
    check normalizeModelName("kimi-k3-256k") == "kimi-k3-256k"
    check normalizeModelName("moonshotai/Kimi-K3-256K") == "kimi-k3-256k"
    check normalizeModelName("minimax-m2.7-256k") == "minimax-m2.7-256k"
    check normalizeModelName("kimi-k3:free") == "kimi-k3:free"

  test "kimi-for-coding alias":
    check normalizeModelName("kimi-for-coding") == "kimi-k2.7-code"

  test "kimi-for-coding-highspeed alias":
    check normalizeModelName("kimi-for-coding-highspeed") == "kimi-k2.7-code-highspeed"

  test "minimax highspeed qualifier":
    check normalizeModelName("MiniMax-M2.7-highspeed") == "minimax-m2.7-highspeed"
    check normalizeModelName("MiniMax-M3") == "minimax-m3"
    check normalizeModelName("minimax-2.7") == "minimax-m2.7"

  test "longcat":
    check normalizeModelName("meituan/LongCat-2.0") == "longcat-2.0"

  test "ling":
    check normalizeModelName("inclusionAI/Ling-3.0-flash") == "ling-3.0-flash"

  test "mimo":
    check normalizeModelName("XiaomiMiMo/MiMo-V2.5-Pro") == "mimo-2.5-pro"
    check normalizeModelName("mimo-v2.5-pro") == "mimo-2.5-pro"
    check normalizeModelName("xiaomi/mimo-v2.6-pro") == "mimo-2.6-pro"
    check normalizeModelName("XiaomiMiMo/MiMo-V2.6-Flash") == "mimo-2.6-flash"
    check normalizeModelName("mimo-v2.6-flash-free") == "mimo-2.6-flash-free"
    check normalizeModelName("xiaomimimo/mimo-v2.6-pro") == "mimo-2.6-pro"
    check normalizeModelName("xiaomi-mimo-v2-6") == "mimo-2.6"

  test "0xalpha aliases":
    check normalizeModelName("stealth/ox-alpha") == "0xalpha1"
    check normalizeModelName("ox-alpha-free") == "0xalpha1-free"
    check normalizeModelName("x-preview-f-free") == "0xalpha1-f-free"

  test "space bunny (stealth mount, no family of its own, keeps its id)":
    check normalizeModelName("stealth/space-bunny-alpha") ==
      "stealth/space-bunny-alpha"
    check shortModel("stealth/space-bunny-alpha") == "space-bunny-alpha"
    check shortModel("space-bunny-free") == "space-bunny-free"

  test "union (stealth mount of inkling 2, keeps its own name)":
    check normalizeModelName("stealth/union-alpha") == "union-alpha"
    check normalizeModelName("Union-Alpha") == "union-alpha"

  test "unknown families pass through unchanged (the `other` bucket)":
    check normalizeModelName("stealth/mystery-model") == "stealth/mystery-model"

  test "qwen plus/max/flash variants":
    check normalizeModelName("qwen-3-6-plus") == "qwen-3.6-plus"
    check normalizeModelName("qwen3.7-max") == "qwen-3.7-max"
    check normalizeModelName("qwen-3.7-flash") == "qwen-3.7-flash"

  test "deepseek chat and reasoner specials":
    check normalizeModelName("deepseek-chat") == "deepseek-chat"
    check normalizeModelName("deepseek-reasoner") == "deepseek-reasoner"

  test "deepseek dated qualifier":
    check normalizeModelName("deepseek-ai/DeepSeek-V4-Pro-0813") == "deepseek4-pro-0813"

  test "grok multi-agent":
    check normalizeModelName("x-ai/grok-4.20-multi-agent") == "grok-4.20-multi-agent"
    check normalizeModelName("x-ai/grok-4.7") == "grok-4.7"

  test "gpt-4o":
    check normalizeModelName("gpt-4o-mini") == "gpt-4o-mini"

  test "gpt-5.6 codenames":
    check normalizeModelName("gpt-5.6-sol") == "gpt-5.6-sol"
    check normalizeModelName("gpt-5.6-luna") == "gpt-5.6-luna"

  test "glm turbo":
    check normalizeModelName("zai-glm-5-turbo") == "glm5-turbo"

  test "mistral-hosted glm id normalizes like z.ai's":
    check normalizeModelName("zai-glm-5-2") == "glm-5.2"
    check normalizeModelName("glm-5-2") == "glm-5.2"

  test "bedrock dotted region and vendor prefixes":
    check normalizeModelName("us.amazon.ergo-1.0") == "ergo-1.0"
    check normalizeModelName("global.amazon.ergo-1.0") == "ergo-1.0"
    check normalizeModelName("eu.anthropic.claude-opus-4-6-v1") == "claude-opus-4-6-v1"
    check normalizeModelName("us.deepseek.v3.2") == "deepseek-3.2"
    check normalizeModelName("qwen.qwen3-32b-v1:0") == "qwen3-32b-v1:0"
    check normalizeModelName("moonshotai.kimi-k2.5") == "kimi-k2.5"
    check normalizeModelName("xai.grok-4.7") == "grok-4.7"
    check normalizeModelName("openai.gpt-oss-120b-1:0") == "gpt-oss-120b-1:0"
    check normalizeModelName("amazon.ergo-1.0") == "ergo-1.0"

  test "flattened vendor prefix chops at last family marker":
    check normalizeModelName("deepseek-ai-deepseek-v4-pro") == "deepseek4-pro"
    check normalizeModelName("deepseek-ai-deepseek-chat") == "deepseek-chat"
    check normalizeModelName("mistral-ai-mistral-large-2512") == "mistral-large-2512"

  test "nvfp4 qualifier":
    check normalizeModelName("GLM-5.2-NVFP4") == "glm-5.2-nvfp4"

  test "free suffix":
    check normalizeModelName("z-ai/glm-5.2:free") == "glm-5.2:free"

  test "kolibri":
    check normalizeModelName("Aleph-Alpha/Kolibri-1") == "kolibri1"
    check normalizeModelName("kolibri-1") == "kolibri1"
    check normalizeModelName("Aleph-Alpha/Kolibri-1-BF16") == "kolibri1-bf16"

  test "muse wire ids round-trip verbatim":
    for id in ["muse-spark-1.3", "muse-spark-1.2", "muse-spark-1.1",
               "muse-wonder-1.0", "muse-ember-1.1", "muse-ember-1.0"]:
      check normalizeModelName(id) == id
    check normalizeModelName("meta/muse-spark-1.3") == "muse-spark-1.3"

suite "modelname: format":

  test "round trip":
    check format(ModelName(family: "glm", version: "5.3",
                           designator: "flash")) == "glm-5.3-flash"

  test "single digit version":
    check format(ModelName(family: "hy", version: "3")) == "hy3"
    check format(ModelName(family: "kolibri", version: "1")) == "kolibri1"
    check format(ModelName(family: "hy", version: "4")) == "hy4"
    check format(ModelName(family: "kimi", version: "k3")) == "kimi-k3"

  test "suffix":
    check format(ModelName(family: "inkling", version: "1",
                           suffix: "free")) == "inkling1:free"

  test "qualifiers":
    check format(ModelName(family: "qwen", version: "3.8",
                           qualifiers: @["a3b"])) == "qwen-3.8-a3b"
