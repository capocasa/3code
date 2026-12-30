## Vision capability flag: [params] vision parsing, resolution,
## persistence, and the known-good curated flag.
import std/[options, os, strutils, tables, unittest]
import threecode/[config, prompts, types]

suite "vision: [params] parsing":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-vision.ini"
    activeParams = @[]

  teardown:
    removeFile(tmp)
    activeParams = @[]

  test "parses the on/off dialect":
    writeFile(tmp, """
[params]
provider = "zai"
model = "glm-5.2"
vision = "on"
""")
    discard parseConfigFile(tmp)
    check activeParams.len == 1
    check activeParams[0].params.vision == some(true)

  test "writeConfigFile round-trips vision":
    var e = ParamsRec(provider: "zai", model: "glm-5.2")
    e.params.vision = some(true)
    activeParams = @[e]
    writeConfigFile(tmp, "zai.glm-5.2", @[])
    check readFile(tmp).contains("vision = \"true\"")
    activeParams = @[]
    discard parseConfigFile(tmp)
    check activeParams[0].params.vision == some(true)

  test "validateConfig rejects a bad boolean":
    writeFile(tmp, "[params]\nprovider = \"zai\"\nvision = \"maybe\"\n")
    check "bad value 'maybe'" in validateConfig(tmp,
      @[("params", "vision", "maybe", 3)])

suite "vision: known-good curation":
  test "every combo row carries the vision field":
    # Arity is compile-checked; what matters is the seeded rows: every
    # known-good row of a multimodal model, minus the probe exceptions.
    # 386 as of the nano-gpt M4 row on top of the sference rows; 405 with
    # the seventeen probed Muse rows (every one read a 128px solid-color
    # probe), the three 6.3 Astra rows, and the parked vercel rows out;
    # 411 with the four Mistral 5 rows and their two OpenRouter twins;
    # 412 with the three rows Mistral hosts (GLM 5.3 Flash, GLM 5.4, the
    # image-probed DeepSeek 4.1 Flash snapshot).
    # 413 with Gemini Helium, which read a solid-color probe.
    # 420 with the seven Sail rows that read red on a live 128px probe.
    # 408 after the twelve endpoint-tier rows folded into `:tier` lanes
    # of their base rows (the tier shares the base row's vision flag).
    # 418 after the 2026-12-22 openrouter refresh: eleven multimodal rows
    # in (four Gemini 4, gpt-5.4-pro, the two gpt-6.2-sol rows, muse-ember
    # 1.1, mistral-large-2512, nemotron-3.5-super-vl:free, qwen4-35b-a3b)
    # and the retired openrouter o3 row out.
    # 425 with the seven rows that read red on a live 128px probe
    # (2026-12-30): hetzner and entrim GLM-5.3-Flash (plus entrim's
    # uncensored build), entrim's DeepSeek V4.1 Flash -1214 pair,
    # openrouter's -1214, and relace's -1017.
    # 509 after the identity-wide sweep: every hosting of a
    # vision-capable model now carries the mark (kimi-k3's twenty
    # hostings, the qwen3.5/3.8 hostings, gemma-4, the remaining
    # glm-5.3-flash and deepseek -1017/-1214 hostings, grok on
    # bedrock, hy4 on venice, qwen4-max first-party). nebius and the
    # claude family stay off as the documented exceptions.
    var visionRows = 0
    for combo in KnownGoodCombos:
      if combo.vision: inc visionRows
    check visionRows == 509

  test "every hosting of a vision-capable model carries the mark":
    # The vision flag is a property of the model identity, not the
    # hosting: a new provider row for weights that already read a probe
    # elsewhere must not silently start out blind. Group every row by
    # `visionIdentity` and require agreement; the only vision-off rows
    # allowed in a marked group are the documented endpoint exceptions
    # (nebius rejects image parts, the claude wire has no image part).
    var groups: Table[string, seq[int]]
    for i, combo in KnownGoodCombos:
      groups.mgetOrPut(visionIdentity(combo.model), @[]).add(i)
    var checked = 0
    for id, idxs in groups:
      var anyTrue = false
      for i in idxs:
        if KnownGoodCombos[i].vision: anyTrue = true
      if not anyTrue: continue
      inc checked
      for i in idxs:
        let combo = KnownGoodCombos[i]
        if combo.provider == "nebius" or combo.family == "claude":
          check not combo.vision
        else:
          check combo.vision
    check checked >= 30

  test "sailresearch curates vision from live probes":
    check knownGoodVision("sailresearch", "moonshotai/Kimi-K3")
    check knownGoodVision("sailresearch", "moonshotai/Kimi-K3.1-Pro")
    check knownGoodVision("sailresearch", "zai-org/GLM-5.3-Flash")
    check knownGoodVision("sailresearch", "deepseek-ai/DeepSeek-V4.1-Flash-1017")
    check knownGoodVision("sailresearch", "deepseek-ai/DeepSeek-V4.1-Flash-1214")
    check knownGoodVision("sailresearch", "google/gemma-4-31B-it")
    check knownGoodVision("sailresearch", "nvidia/Gemma-4-31B-IT-NVFP4")
    check not knownGoodVision("sailresearch", "zai-org/GLM-5.3")
    check not knownGoodVision("sailresearch", "deepseek-ai/DeepSeek-V4-Flash-0731")
    check not knownGoodVision("sailresearch", "Amazon-FMR/Ergo")

  test "sference curates vision from its own catalog":
    # GLM-5.3-Flash is multimodal upstream and sference reports
    # image_input for it; the plain GLM-5.3 weights are text-only.
    check knownGoodVision("sference", "zai-org/GLM-5.3-Flash")
    check not knownGoodVision("sference", "zai-org/GLM-5.3")
    # The dated -1017 builder snapshot is the same multimodal weights
    # as -1214 (probed on relace and Sail) and carries the mark too.
    check knownGoodVision("sference", "deepseek-ai/DeepSeek-V4.1-Flash-1017")

  test "glm-5.3-flash is vision on the first-party gateways":
    check knownGoodVision("zai", "glm-5.3-flash")
    check knownGoodVision("zaicode", "glm-5.3-flash")

  test "glm-5.3-flash and deepseek -1214 hostings earn vision from live probes":
    check knownGoodVision("hetzner", "zai-org/GLM-5.3-Flash")
    check knownGoodVision("entrim", "zai-org/GLM-5.3-Flash")
    check knownGoodVision("entrim", "zai-org/GLM-5.3-Flash-Uncensored")
    check knownGoodVision("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1214")
    check knownGoodVision("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1214-Uncensored")
    check knownGoodVision("openrouter", "deepseek/deepseek-v4.1-flash-1214")
    check knownGoodVision("relace", "deepseek-ai/DeepSeek-V4.1-Flash-1017")
    # the identity-wide sweep marks every hosting of the same weights
    # (including the deprecated -1017 rows); nebius stays the exception.
    check knownGoodVision("entrim", "deepseek-ai/DeepSeek-V4.1-Flash-1017")
    check knownGoodVision("openrouter", "deepseek/deepseek-v4.1-flash-1017")
    check knownGoodVision("sference", "deepseek-ai/DeepSeek-V4.1-Flash-1214")
    check not knownGoodVision("nebius", "zai-org/GLM-5.3-Flash")

  test "third-party hostings of vision models are curated too":
    check knownGoodVision("openrouter", "z-ai/glm-5.3-flash")
    check knownGoodVision("novita", "zai-org/glm-5.3-flash")
    # darkbloom's MLX builds of the multimodal lineups (glm flash,
    # qwen, nemotron super-vl) carry vision like every other hosting
    # of the weights; the mimo flash build is text-only there.
    check knownGoodVision("darkbloom", "glm-5.3-flash")
    check knownGoodVision("darkbloom", "qwen3.6-35b-a3b-vl-mtp-mxfp8")
    check knownGoodVision("darkbloom", "EigenLabs/Qwen3.8-27B-4bit-mtp")
    check knownGoodVision("darkbloom", "nvidia-nemotron-3.5-super")
    check not knownGoodVision("darkbloom", "mimo-v2.6-flash-mopd")
    check knownGoodVision("xai", "grok-4.7")
    check knownGoodVision("google", "gemini-3.8-flash")
    check knownGoodVision("openai", "gpt-5.4")
    check knownGoodVision("mistral", "mistral-large-4")
    check knownGoodVision("mistral", "mistral-5-flash")
    check knownGoodVision("mistral", "mistral-5-nano")
    # The `-5-0-` / `5.0` alias ids resolve to those rows through
    # ModelAliases, so they read the same flags.
    check knownGoodVision("mistral", "mistral-5-0-flash")
    check knownGoodVision("mistral", "mistral-5-0-nano")
    check knownGoodVision("mistral", "zai-glm-5-3-flash")
    check knownGoodVision("mistral", "zai-glm-5-4")
    check knownGoodVision("mistral", "deepseek-v4-1-flash-1017")
    check knownGoodVision("openrouter", "mistralai/mistral-5-flash")
    check knownGoodVision("openrouter", "mistralai/mistral-5-nano")
    check knownGoodVision("together", "thinkingmachines/Inkling")
    # qwen4-max sees on openrouter (live probe read ZORB off a real
    # image); the mark now covers first-party too (same weights).
    check knownGoodVision("openrouter", "qwen/qwen4-max")
    check knownGoodVision("qwen", "qwen4-max")
    check knownGoodVision("xiaomi", "mimo-v2.6-flash")
    # kimi k3.1 pro is natively multimodal; live image pings on the
    # hosts that took a key (novita, venice, cheaperinference).
    check knownGoodVision("novita", "moonshotai/kimi-k3.1-pro")
    check knownGoodVision("venice", "kimi-k3-1-pro")
    check knownGoodVision("cheaperinference", "kimi-k3.1-pro")
    check knownGoodVision("kimicode", "k3.1-pro")
    # K3.1 Pro hostings added after the vision rollout inherit the mark;
    # nebius stays the exception (its proxy rejects image parts).
    check knownGoodVision("baseten", "moonshotai/Kimi-K3.1-Pro")
    check knownGoodVision("tensorx", "moonshotai/kimi-k3.1-pro")
    check knownGoodVision("together", "moonshotai/Kimi-K3.1-Pro")
    check knownGoodVision("deepinfra", "moonshotai/Kimi-K3.1-Pro")
    check knownGoodVision("fireworks", "accounts/fireworks/models/kimi-k3p1-pro")
    check knownGoodVision("neuralwatt", "kimi-k3.1-pro")
    check not knownGoodVision("nebius", "moonshotai/Kimi-K3.1-Pro")
    # mimo v2.6 is full-modal on every host, ultraspeed included.
    check knownGoodVision("novita", "xiaomimimo/mimo-v2.6-pro")
    check knownGoodVision("tencent", "mimo-v2.6-flash")
    check knownGoodVision("venice", "xiaomi-mimo-v2-6-flash")
    check knownGoodVision("cheaperinference", "mimo-v2.6-pro")
    check knownGoodVision("xiaomi", "mimo-v2.6-pro")
    # gpt 6.1 rides the multimodal chat line.
    check knownGoodVision("openai", "gpt-6.1-terra")
    check knownGoodVision("cheaperinference", "gpt-6.1-sol")
    check knownGoodVision("openrouter", "openai/gpt-6.1-terra-pro")
    # the 6-astra-pro tier reconciled onto the hosts that list it.
    check knownGoodVision("venice", "openai-gpt-6-astra-pro")
    check knownGoodVision("openrouter", "openai/gpt-6-astra-pro")
    check knownGoodVision("nanogpt", "openai/gpt-6-astra-pro")
    # 6.2 Astra accepts text+image input per its model page; the
    # day-one rows carry the mark.
    check knownGoodVision("openai", "gpt-6.2-astra")
    check knownGoodVision("chatgpt", "gpt-6.2-astra")
    check knownGoodVision("openrouter", "openai/gpt-6.2-astra")
    check knownGoodVision("openrouter", "openai/gpt-6.2-astra-pro")
    check knownGoodVision("nanogpt", "openai/gpt-6.2-astra")
    check knownGoodVision("nanogpt", "openai/gpt-6.2-astra-pro")
    # 6.3 Astra accepts text+image (and audio) input per its model
    # page; the day-one rows carry the mark.
    check knownGoodVision("openai", "gpt-6.3-astra")
    check knownGoodVision("chatgpt", "gpt-6.3-astra")
    check knownGoodVision("openrouter", "openai/gpt-6.3-astra")
    check knownGoodVision("nanogpt", "openai/gpt-6.3-astra")
    check not knownGoodVision("nebius", "zai-org/GLM-5.3-Flash")
    check not knownGoodVision("nebius", "deepseek-ai/DeepSeek-V4.1-Flash")
    check not knownGoodVision("nebius", "nvidia/Nemotron-3.5-Super-VL")
    check not knownGoodVision("anthropic", "claude-sonnet-5-5")
    check not knownGoodVision("zai", "glm-5.1")
    check not knownGoodVision("openai", "gpt-5.3-codex")
    check not knownGoodVision("groq", "openai/gpt-oss-120b")

  test "the deepseek vision-exp hostings are curated":
    # novita and the zen gateways dropped vision-exp (live 404s / no
    # longer listed); openrouter and nano-gpt still serve it.
    check knownGoodVision("deepseek", "deepseek-flash")
    check knownGoodVision("openrouter", "deepseek/deepseek-v4-flash-vision-exp")
    check knownGoodVision("nanogpt", "deepseek/deepseek-v4-flash-vision-exp")

  test "text-only combos are not vision":
    check not knownGoodVision("zai", "glm-5.3")
    check not knownGoodVision("zai", "glm-5.2")
    check not knownGoodVision("deepseek", "deepseek-v4-flash")
    check not knownGoodVision("novita", "moonshotai/kimi-k2.6")
    check not knownGoodVision("made-up", "whatever")

suite "vision: visionCapable":
  test "explicit params beat the curated flag, both ways":
    var p = Profile(name: "zai.glm-5.3-flash", model: "glm-5.3-flash")
    check visionCapable(p)  # curated
    p.params.vision = some(false)
    check not visionCapable(p)  # revoked explicitly
    var t = Profile(name: "zai.glm-5.2", model: "glm-5.2")
    check not visionCapable(t)  # not curated
    t.params.vision = some(true)
    check visionCapable(t)  # opted in (third-party hosting of vision weights)

  test "empty profile is not vision-capable":
    check not visionCapable(Profile())

suite "vision: system prompt":
  test "vision profiles learn they can inspect images":
    var p = Profile(name: "zai.glm-5.3-flash", model: "glm-5.3-flash",
                    family: "glm")
    p.vision = true
    let vp = buildSystemPrompt(p)
    check "You can see images. `read` on an image file" in vp
    check "# Images" in vp
    p.vision = false
    let tp = buildSystemPrompt(p)
    check "# Images" notin tp
    check "You can see images" notin tp

  test "prompt identity includes the vision flag":
    var p = Profile(name: "zai.glm-5.3-flash", model: "glm-5.3-flash")
    let base = profileIdentity(p)
    p.vision = true
    check profileIdentity(p) != base
