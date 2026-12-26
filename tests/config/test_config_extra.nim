import std/[json, os, sequtils, strformat, strutils, tables, times,
           unittest]
import threecode/[config, modelname, prompts, types, util]

suite "config: [settings] max_timeout":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-maxtimeout.ini"
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  teardown:
    removeFile(tmp)
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  test "parse sets the ceiling and maxBashTimeoutSecs reads it":
    writeFile(tmp, "[settings]\nmax_timeout = 900\n")
    discard parseConfigFile(tmp)
    check maxTimeoutSetting == 900
    check maxBashTimeoutSecs() == 900

  test "parse raises the default along with the ceiling":
    # The one-setting contract: a run the model sent with no `timeout`
    # gets the full configured budget, and an explicit request is still
    # honored below the ceiling and clamped above it.
    writeFile(tmp, "[settings]\nmax_timeout = 900\n")
    discard parseConfigFile(tmp)
    check bashTimeoutSecs(0) == 900
    check bashTimeoutSecs(120) == 120
    check bashTimeoutSecs(300) == 300
    check bashTimeoutSecs(9999) == 900

  test "unset keeps the 120s default for request-less runs":
    writeFile(tmp, "[settings]\n")
    discard parseConfigFile(tmp)
    check bashTimeoutSecs(0) == DefaultBashTimeout

  test "hyphen spelling accepted":
    writeFile(tmp, "[settings]\nmax-timeout = 1800\n")
    discard parseConfigFile(tmp)
    check maxTimeoutSetting == 1800

  test "unset keeps the compiled default":
    check maxBashTimeoutSecs() == MaxBashTimeout

  test "non-numeric value rejected by the schema":
    let m = validateConfig(tmp, @[("settings", "max_timeout", "lots", 3)])
    check m == tmp & ":3: bad value 'lots' for 'max_timeout' in [settings] " &
           "(expected a whole number of seconds)"

  test "writer persists a non-default ceiling as a bare number":
    maxTimeoutSetting = 900
    writeConfigFile(tmp, "test.model-a", @[
      ProviderRec(name: "test", url: "https://api.test.com",
                  key: "sk-test", models: @["model-a"]),
    ])
    check readFile(tmp).contains("\nmax_timeout = 900\n")
    maxTimeoutSetting = 0
    discard parseConfigFile(tmp)
    check maxTimeoutSetting == 900

  test "writer omits the default ceiling":
    maxTimeoutSetting = MaxBashTimeout
    writeConfigFile(tmp, "", @[])
    check not readFile(tmp).contains("max_timeout")

suite "config: advertised bash timeout pair":
  ## The numbers the model-facing prompt quotes (prompts.nim fills its
  ## {{bash_default}}/{{bash_ceiling}} tokens from this), so a prompt can
  ## never advertise a default or ceiling the harness would not honor.

  setup:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  teardown:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  test "defaults out of the box":
    check advertisedBashTimeouts() == (DefaultBashTimeout, MaxBashTimeout)

  test "max_timeout raises both numbers":
    maxTimeoutSetting = 1800
    check advertisedBashTimeouts() == (1800, 1800)

  test "force_timeout flattens both to its value":
    maxTimeoutSetting = 1800
    forceTimeoutSetting = 300
    check advertisedBashTimeouts() == (300, 300)

suite "prompts: live bash timeout numbers":
  setup:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  teardown:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  test "every family prompt resolves the tokens, none leak":
    for fam in ["laguna", "kolibri", "glm", "qwen", "gpt-oss", "gpt",
                "deepseek", "minimax", "longcat", "hy", "mistral",
                "inkling", "grok", "gemini", "claude", "mimo", "kimi",
                "ling", "0xalpha", "other", "nemotron"]:
      let p = Profile(name: fam & ".m", model: "m", family: fam)
      let s = buildSystemPrompt(p)
      check "{{bash_default}}" notin s
      check "{{bash_ceiling}}" notin s
      check s.len > 0
    # the tiny-qwen variant prompt too
    let tiny = Profile(name: "qwen.m", model: "m", family: "qwen",
                       variant: "27b")
    let ts = buildSystemPrompt(tiny)
    check "{{bash_default}}" notin ts
    check "{{bash_ceiling}}" notin ts

  test "max_timeout rewrites the advertised default and ceiling":
    maxTimeoutSetting = 1800
    let p = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm",
                    version: "5", variant: "3")
    let s = buildSystemPrompt(p)
    check "1800s default" in s
    check "max 1800s" in s
    check "120s default" notin s
    check "max 600s" notin s

  test "bash tool schema carries the live numbers":
    maxTimeoutSetting = 1800
    let p = Profile(name: "zai.glm-5.3", model: "glm-5.3", family: "glm")
    proc bashTimeoutDesc(): string =
      for t in activeTools(p):
        if t{"function"}{"name"}.getStr == "bash":
          return t{"function"}{"parameters"}{"properties"}{"timeout"}{"description"}.getStr
      ""
    check "Default 1800, hard ceiling 1800" in bashTimeoutDesc()
    # the shared const roster was not mutated by the substitution above
    maxTimeoutSetting = 0
    check "Default 120, hard ceiling 600" in bashTimeoutDesc()

suite "config: [settings] force_timeout":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-forcetimeout.ini"
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  teardown:
    removeFile(tmp)
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  test "parse sets it and bashTimeoutSecs returns it for any request":
    writeFile(tmp, "[settings]\nforce_timeout = 1800\n")
    discard parseConfigFile(tmp)
    check forceTimeoutSetting == 1800
    check bashTimeoutSecs(0) == 1800
    check bashTimeoutSecs(120) == 1800
    check bashTimeoutSecs(3600) == 1800

  test "hyphen spelling accepted":
    writeFile(tmp, "[settings]\nforce-timeout = 1800\n")
    discard parseConfigFile(tmp)
    check forceTimeoutSetting == 1800

  test "force wins over max_timeout":
    writeFile(tmp, "[settings]\nmax_timeout = 900\nforce_timeout = 300\n")
    discard parseConfigFile(tmp)
    check maxBashTimeoutSecs() == 900
    check bashTimeoutSecs(600) == 300

  test "without force, requests clamp to the ceiling and default":
    check bashTimeoutSecs(0) == DefaultBashTimeout
    check bashTimeoutSecs(300) == 300
    check bashTimeoutSecs(9999) == MaxBashTimeout

  test "non-numeric value rejected by the schema":
    let m = validateConfig(tmp, @[("settings", "force_timeout", "soon", 3)])
    check m == tmp & ":3: bad value 'soon' for 'force_timeout' in [settings] " &
           "(expected a whole number of seconds)"

  test "writer persists force_timeout as a bare number and round-trips":
    forceTimeoutSetting = 1800
    writeConfigFile(tmp, "", @[])
    check readFile(tmp).contains("\nforce_timeout = 1800\n")
    forceTimeoutSetting = 0
    discard parseConfigFile(tmp)
    check forceTimeoutSetting == 1800

  test "writer omits force_timeout when unset":
    writeConfigFile(tmp, "", @[])
    check not readFile(tmp).contains("force_timeout")

suite "config: [settings] browserfetch":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-browserfetch.ini"
    browserFetchEnabled = false

  teardown:
    removeFile(tmp)
    browserFetchEnabled = false

  test "parse accepts on and off":
    writeFile(tmp, "[settings]\nbrowserfetch = on\n")
    discard parseConfigFile(tmp)
    # The line only arms a -d:browserFetch build; a default build keeps
    # the tier off and the browser code out of the binary entirely.
    when browserFetchBuild:
      check browserFetchEnabled
    else:
      check not browserFetchEnabled
    writeFile(tmp, "[settings]\nbrowserfetch = \"off\"\n")
    discard parseConfigFile(tmp)
    check not browserFetchEnabled

  test "writer persists on and omits the default off":
    browserFetchEnabled = true
    writeConfigFile(tmp, "test.model-a", @[])
    when browserFetchBuild:
      check readFile(tmp).find("browserfetch = \"on\"") >= 0
    else:
      check readFile(tmp).find("browserfetch") < 0
    browserFetchEnabled = false
    discard parseConfigFile(tmp)
    when browserFetchBuild:
      check browserFetchEnabled
    # a write with the setting off and no on-disk copy omits it again.
    # (writeConfigFile re-parses the disk file, which re-sets the globals,
    # so the omission needs the file gone first.)
    removeFile(tmp)
    browserFetchEnabled = false
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("browserfetch") < 0

suite "config: [settings] show_reasoning":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-show-reasoning.ini"
    showReasoningEnabled = false

  teardown:
    removeFile(tmp)
    showReasoningEnabled = false

  test "compiled default is off":
    check not showReasoningEnabled
    writeFile(tmp, "[settings]\n\n")
    discard parseConfigFile(tmp)
    check not showReasoningEnabled

  test "parse accepts on, off and the hyphen alias":
    writeFile(tmp, "[settings]\nshow_reasoning = on\n")
    discard parseConfigFile(tmp)
    check showReasoningEnabled
    writeFile(tmp, "[settings]\nshow_reasoning = \"off\"\n")
    discard parseConfigFile(tmp)
    check not showReasoningEnabled
    writeFile(tmp, "[settings]\nshow-reasoning = yes\n")
    discard parseConfigFile(tmp)
    check showReasoningEnabled

  test "the schema rejects a bad value":
    let m = validateConfig(tmp, @[("settings", "show_reasoning", "maybe", 3)])
    check m == tmp & ":3: bad value 'maybe' for 'show_reasoning' " &
           "(expected on/off/true/false/yes/no/1/0)"

  test "writer persists on, omits the default off, and round-trips":
    showReasoningEnabled = true
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("show_reasoning = \"on\"") >= 0
    showReasoningEnabled = false
    discard parseConfigFile(tmp)
    check showReasoningEnabled
    removeFile(tmp)
    showReasoningEnabled = false
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("show_reasoning") < 0

  test "the mid-write re-parse keeps the in-memory value":
    # writeConfigFile re-parses the disk file to merge foreign edits; the
    # on-disk copy carries no show_reasoning line, so an unsnapshotted
    # global would fall back to the default off before the buffer is
    # serialized and the user line would never be written.
    writeFile(tmp, "[settings]\n")
    showReasoningEnabled = true
    writeConfigFile(tmp, "test.model-a", @[])
    check showReasoningEnabled
    check readFile(tmp).find("show_reasoning = \"on\"") >= 0

suite "config: [settings] allow-empty-prompt":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-empty-prompt.ini"
    allowEmptyPromptEnabled = true

  teardown:
    removeFile(tmp)
    allowEmptyPromptEnabled = true

  test "default is on":
    writeFile(tmp, "[settings]\n\n")
    discard parseConfigFile(tmp)
    check allowEmptyPromptEnabled

  test "parse accepts off (both spellings)":
    writeFile(tmp, "[settings]\nallow-empty-prompt = off\n")
    discard parseConfigFile(tmp)
    check not allowEmptyPromptEnabled
    writeFile(tmp, "[settings]\nallow_empty_prompt = \"true\"\n")
    discard parseConfigFile(tmp)
    check allowEmptyPromptEnabled

  test "off persists and round-trips; default-on is omitted":
    allowEmptyPromptEnabled = false
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("allow-empty-prompt = \"off\"") >= 0
    discard parseConfigFile(tmp)
    check not allowEmptyPromptEnabled
    # default-on state is omitted from the config (clean config invariant);
    # writeConfigFile re-parses the disk file, which re-sets the global, so
    # the omission needs the file gone first (same as the browserfetch test).
    removeFile(tmp)
    allowEmptyPromptEnabled = true
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("allow-empty-prompt") < 0

suite "config: parseConfigFile round-trip":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-roundtrip.ini"

  teardown:
    removeFile(tmp)

  test "write then read preserves providers":
    let providers = @[
      ProviderRec(name: "test", url: "https://api.test.com",
                  key: "sk-test", models: @["model-a", "model-b"]),
      ProviderRec(name: "other", url: "https://api.other.com",
                  key: "sk-other", models: @["model-x"])
    ]
    writeConfigFile(tmp, "test.model-a", providers)
    let (current, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check current == "test.model-a"
    check readProvs.len == 2
    check readProvs[0].name == "test"
    check readProvs[0].models == @["model-a", "model-b"]
    check readProvs[1].name == "other"
    check readProvs[1].models == @["model-x"]

  test "twin model spellings dedup on write and load":
    # mistral serves one model as both `glm-5-2` and `zai-glm-5-2`;
    # the persisted list holds it once.
    let providers = @[
      ProviderRec(name: "mistral", url: "https://api.mistral.ai/v1",
                  key: "k", models: @["glm-5-2", "zai-glm-5-2", "kimi-k3"])
    ]
    writeConfigFile(tmp, "mistral.glm-5.2", providers)
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs[0].models == @["glm-5.2", "kimi-k3"]

  test "[search] exa-key round-trips through writeConfigFile":
    activeSearchKeys = initTable[string, string]()
    activeSearchKeys["exa"] = "exa-roundtrip"
    writeConfigFile(tmp, "test.model-a", @[])
    activeSearchKeys = initTable[string, string]()
    let raw = readFile(tmp)
    check raw.find("[search]") >= 0
    check raw.find("exa-key = \"exa-roundtrip\"") >= 0
    let (_, _, _, searchKeys, _, _) = parseConfigFile(tmp)
    check searchKeys["exa"] == "exa-roundtrip"

  test "[search] brave-key round-trips alongside exa-key":
    activeSearchKeys = initTable[string, string]()
    activeSearchKeys["exa"] = "e"
    activeSearchKeys["brave"] = "b"
    writeConfigFile(tmp, "test.model-a", @[])
    activeSearchKeys = initTable[string, string]()
    let raw = readFile(tmp)
    check raw.find("exa-key = \"e\"") >= 0
    check raw.find("brave-key = \"b\"") >= 0

  test "[search] engine round-trips through writeConfigFile":
    activeSearchKeys = initTable[string, string]()
    activeSearchEngine = "parallel"
    writeConfigFile(tmp, "test.model-a", @[])
    activeSearchEngine = "exa"
    let raw = readFile(tmp)
    check raw.find("[search]") >= 0
    check raw.find("engine = \"parallel\"") >= 0
    let (_, _, _, _, searchEngine, _) = parseConfigFile(tmp)
    check searchEngine == "parallel"

  test "writeConfigFile omits [search] when no keys and engine exa":
    activeSearchKeys = initTable[string, string]()
    activeSearchEngine = "exa"
    writeConfigFile(tmp, "test.model-a", @[])
    let raw = readFile(tmp)
    check raw.find("[search]") < 0

  test "patient_retry off persists and round-trips":
    patientRetryEnabled = false
    writeConfigFile(tmp, "test.model-a", @[])
    let raw = readFile(tmp)
    check raw.find("patient_retry = \"off\"") >= 0
    discard parseConfigFile(tmp)
    check patientRetryEnabled == false
    # default-on state is omitted from the config (clean config invariant)
    patientRetryEnabled = true
    writeConfigFile(tmp, "test.model-a", @[])
    check readFile(tmp).find("patient_retry") < 0

  test "write then read preserves reasoning":
    let providers = @[
      ProviderRec(name: "test", url: "https://api.test.com",
                  key: "sk-test", models: @["model-a"],
                  reasoning: "high",
                  reasonings: @["low", "medium", "high"])
    ]
    writeConfigFile(tmp, "test.model-a", providers)
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs[0].reasoning == "high"
    check readProvs[0].reasonings == @["low", "medium", "high"]

  test "write then read preserves family":
    let providers = @[
      ProviderRec(name: "custom", url: "https://api.custom.com",
                  key: "sk-custom", models: @["model-c"],
                  family: "glm")
    ]
    writeConfigFile(tmp, "custom.model-c", providers)
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs[0].family == "glm"

  test "write then read preserves auth=oauth":
    let providers = @[
      ProviderRec(name: "supergrok", url: "https://api.x.ai/v1",
                  key: "", auth: "oauth", models: @["grok-4.5"])
    ]
    writeConfigFile(tmp, "supergrok.grok-4.5", providers)
    let raw = readFile(tmp)
    check raw.find("auth = \"oauth\"") >= 0
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs[0].name == "supergrok"
    check readProvs[0].auth == "oauth"
    check readProvs[0].key == ""

  test "empty-key subscription twin without auth line re-marks as oauth":
    # Configs written by a binary that dropped `auth = "oauth"` leave the
    # subscription twins looking like empty-key API-key providers, which
    # buildProfile rejects as incomplete. The parser re-marks them.
    writeFile(tmp, """
[settings]
current = "supergrok.grok-4.5"

[provider]
name = "supergrok"
url = "https://api.x.ai/v1"
key = ""
models = "grok-4.5"

[provider]
name = "chatgpt"
url = "https://api.openai.com/v1"
key = ""
models = "gpt-5.6-luna"

[provider]
name = "claudecode"
url = "https://api.anthropic.com"
key = ""
models = "claude-opus-5"
""")
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs.len == 3
    check readProvs[0].auth == "oauth"
    check readProvs[1].auth == "oauth"
    check readProvs[2].auth == "oauth"

  test "empty key does not re-mark ordinary providers":
    writeFile(tmp, """
[provider]
name = "xai"
url = "https://api.x.ai/v1"
key = ""
models = "grok-4.5"
""")
    let (_, readProvs, _, _, _, _) = parseConfigFile(tmp)
    check readProvs[0].auth == ""

suite "config: parseConfigFile model prefix expansion":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-prefix.ini"

  teardown:
    removeFile(tmp)

  test "old-style model_prefix is expanded into model ids":
    writeFile(tmp, """
[settings]
current = "test.gpt-oss-120b"

[provider]
name = "test"
url = "https://api.test.com"
key = "sk-test"
model_prefix = "openai/"
models = "gpt-oss-120b llama-4"
""")
    let (_, provs, _, _, _, _) = parseConfigFile(tmp)
    check provs.len == 1
    check provs[0].models == @["openai/gpt-oss-120b", "openai/llama-4"]
    check provs[0].modelPrefix == ""  # expanded away

suite "config: parseConfigFile values are verbatim":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-verbatim.ini"

  teardown:
    removeFile(tmp)

  test "a $VAR-looking value stays literal (no environment expansion)":
    writeFile(tmp, """
[provider]
name = "test"
url = "https://api.test.com"
key = "$API_KEY"
models = "model-a"
""")
    let (_, provs, _, _, _, _) = parseConfigFile(tmp)
    check provs[0].key == "$API_KEY"

suite "config: splitModels / formatModels":
  test "splitModels handles comma-separated":
    check splitModels("a, b, c") == @["a", "b", "c"]

  test "splitModels handles whitespace-separated":
    check splitModels("alpha beta gamma") == @["alpha", "beta", "gamma"]

  test "splitModels handles mixed separators":
    check splitModels("a, b c") == @["a", "b", "c"]

  test "formatModels joins with space":
    check formatModels(@["a", "b", "c"]) == "a b c"

  test "splitModels collapses twin spellings of one model":
    check splitModels("glm-5-2 zai-glm-5-2 kimi-k3") ==
      @["glm-5-2", "kimi-k3"]
    check splitModels("glm-5.3 glm-5.3") == @["glm-5.3"]

suite "config: known-good lookup with normalized pretty names":
  test "isKnownGood accepts the normalized form of a prefixed wire id":
    let p = Profile(name: "novita.glm-5.1", model: "glm-5.1")
    check isKnownGood(p)

  test "knownGoodFamily matches on normalized name":
    check knownGoodFamily("novita", "glm-5.1") == "glm"
    check knownGoodFamily("together", "kimi-k2.6") == "kimi"

  test "knownGoodFamily still matches the raw wire id":
    check knownGoodFamily("novita", "zai-org/GLM-5.1") == "glm"

  test "unknown models stay experimental":
    check knownGoodFamily("zai", "glm-9.9-nope") == ""
    check not isKnownGood(Profile(name: "zai.glm-9.9-nope", model: "glm-9.9-nope"))

  test "tags, reasoning, generation and window follow the normalized name":
    check knownGoodTags("zai", "glm-5.3") == ("glm", "5", "3")
    check knownGoodReasoning("zai", "glm-5.3") == "high"
    let g = knownGoodGeneration("zai", "glm-5.3")
    check (g.temperature, g.maxTokens) == (0.2, 65536)
    check knownGoodContextWindow("zai", "glm-5.3") == 1_000_000

  # Reference for the indexed lookup: the original full-table scan,
  # kept here so the index (precomputed normalized combo ids) provably
  # answers exactly what the scan answered.
  proc referenceWireModel(provider, model: string): string =
    let p = canonicalKnownGoodProvider(provider)
    # Exact row first, then the qualifier-tail repair, like the index:
    # a curated dated snapshot wins over its own base row no matter where
    # the two sit in the table.
    for combo in KnownGoodCombos:
      if combo.provider.toLowerAscii == p and
         matchesKnownGoodModel(combo.model, model):
        return combo.model
    for combo in KnownGoodCombos:
      if combo.provider.toLowerAscii == p and
         matchesWireRepairCandidate(combo.model, model):
        return combo.model
    ""

  test "knownGoodWireModel index answers what the table scan answered":
    # Every curated id, its normalized spelling, and its uppercased raw
    # form must resolve identically through index and scan.
    for combo in KnownGoodCombos:
      for m in [combo.model, normalizeModelName(combo.model),
                combo.model.toUpperAscii]:
        let got = knownGoodWireModel(combo.provider, m)
        let want = referenceWireModel(combo.provider, m)
        if got != want:
          checkpoint &"{combo.provider} / {m}: index={got} scan={want}"
          fail()
    # Repair tails, near-misses, and unknowns, against the providers
    # with the largest combo lists (where an index/scan divergence in
    # entry order would show) plus the curated spellings above.
    let probes = [
      "kimi-k3-256k", "kimi-k3", "k3", "kimi-k2.6",
      "glm-5.3", "glm-5.3-flash", "z-ai/glm-5.3", "GLM-5.3-FLASH",
      "qwen-3.8-27b", "weird-model", "", "gpt-5.5-pro"]
    for prov in ["nanogpt", "openrouter", "venice", "novita",
                 "deepinfra", "opencode", "kimicode", "zai", "platte"]:
      for m in probes:
        let got = knownGoodWireModel(prov, m)
        let want = referenceWireModel(prov, m)
        if got != want:
          checkpoint &"{prov} / {m}: index={got} scan={want}"
          fail()

  test "writeConfigFile stays fast on a heavy provider set":
    # Regression: the per-model known-good lookup re-normalized every
    # combo id on every call, so serializing a config like a real one
    # (dozens of providers, thousands of models) burned ~10s of pure
    # CPU inside the `:provider` switch. The index must keep the write
    # in the sub-second range it had on small configs.
    var names: seq[string]
    for combo in KnownGoodCombos:
      if combo.provider notin names: names.add combo.provider
    var providers: seq[ProviderRec]
    for i, name in names:
      if i >= 40: break
      var models: seq[string]
      for combo in KnownGoodCombos:
        if combo.provider == name: models.add normalizeModelName(combo.model)
      for j in 0 ..< 60:
        models.add "filler-" & $j & "-variant"
      providers.add ProviderRec(name: name, url: "https://x.test/v1",
                                key: "sk-test", models: models,
                                currentModel: models[0])
    let tmp = getTempDir() / "3code-test-heavy-write.ini"
    let t0 = epochTime()
    writeConfigFile(tmp, providers[0].name & "." & providers[0].models[0],
                    providers)
    let elapsed = epochTime() - t0
    removeFile(tmp)
    checkpoint &"writeConfigFile over {providers.len} providers took {elapsed:.2f}s"
    check elapsed < 3.0

  test "knownGoodWireModel maps subscription twins onto the table":
    for (twin, canonical) in [("supergrok", "xai"), ("chatgpt", "openai"),
                             ("claudecode", "anthropic")]:
      for combo in KnownGoodCombos:
        if combo.provider.toLowerAscii == canonical:
          check knownGoodWireModel(twin, normalizeModelName(combo.model)) ==
                combo.model
          break

  test "knownGoodWireModel repairs listed-but-unserved variants":
    check knownGoodWireModel("kimicode", "kimi-k3-256k") == "k3"
    check knownGoodWireModel("kimicode", "kimi-k3") == "k3"
    check knownGoodWireModel("kimicode", "k3") == "k3"
    check knownGoodWireModel("kimi", "kimi-k3-256k") == "kimi-k3"
    check knownGoodWireModel("openrouter", "qwen-3.8-27b") == "qwen/qwen3.8-27b"
    # Distinct models and unknown ids are not rewritten. kimi-for-coding
    # is a listed kimicode combo, so it resolves to itself, not ""; only
    # off-table ids (the retired kimi-k2.6 direct row) stay empty.
    check knownGoodWireModel("kimicode", "kimi-for-coding") == "kimi-for-coding"
    check knownGoodWireModel("kimicode", "kimi-k2.6") == ""

    check knownGoodWireModel("kimicode", "kimi-k2.5") == ""
    check knownGoodWireModel("kimicode", "weird-model") == ""
    # A designator sibling is not a qualifier tail of the base combo.
    check knownGoodWireModel("zai", "glm-5.3-flash") == "glm-5.3-flash"
    check knownGoodWireModel("zai", "glm-5.3") == "glm-5.3"
    check knownGoodWireModel("openrouter", "z-ai/glm-5.3-flash") == "z-ai/glm-5.3-flash"
    # platte namespacing: the bare id is what configs persist, the wire
    # id is prefixed (the bare id 404s on their endpoint).
    check knownGoodWireModel("platte", "glm-5.3") == "z-ai/glm-5.3"
    check knownGoodWireModel("platte", "z-ai/glm-5.3") == "z-ai/glm-5.3"
    check knownGoodFamily("platte", "glm-5.3") == "glm"
    check knownGoodWireModel("novita", "glm-5.3-flash") == "zai-org/glm-5.3-flash"
    check knownGoodWireModel("venice", "glm-5.3-flash") == "z-ai-glm-5-3-flash"

  test "knownGoodWireModel resolves kimi k3.1 wire ids":
    check knownGoodWireModel("kimicode", "kimi-k3.1-pro") == "k3.1-pro"
    check knownGoodWireModel("kimicode", "k3.1-pro-highspeed") ==
      "k3.1-pro-highspeed"
    check knownGoodWireModel("venice", "kimi-k3.1-pro-highspeed") ==
      "kimi-k3-1-pro-highspeed"
    check knownGoodWireModel("commandcode", "moonshotai/Kimi-K3.1-Pro") ==
      "moonshotai/Kimi-K3.1-Pro"
    check knownGoodWireModel("volccode", "kimi-k3.1-pro") == "kimi-k3.1-pro"
    check knownGoodWireModel("baseten", "moonshotai/Kimi-K3.1-Pro") ==
      "moonshotai/Kimi-K3.1-Pro"
    check knownGoodWireModel("cheaperinference", "kimi-k3.1-pro-highspeed") ==
      "kimi-k3.1-pro-highspeed"
    check knownGoodFamily("cheaperinference", "kimi-k3.1-pro") == "kimi"
    check knownGoodWireModel("openrouter", "moonshotai/kimi-k3.1-pro") ==
      "moonshotai/kimi-k3.1-pro"
    check knownGoodFamily("openrouter", "moonshotai/kimi-k3.1-pro") == "kimi"

  test "kimi k3.2 flash is curated on kimicode and openrouter":
    check knownGoodFamily("kimicode", "k3.2-flash") == "kimi"
    check knownGoodWireModel("kimicode", "k3.2-flash") == "k3.2-flash"
    check knownGoodWireModel("kimicode", "kimi-k3.2-flash") == "k3.2-flash"
    check knownGoodContextWindow("kimicode", "k3.2-flash") == 1_000_000
    let g = knownGoodGeneration("kimicode", "k3.2-flash")
    check (g.temperature, g.maxTokens) == (-1.0, 8192)
    # OpenRouter added moonshotai/kimi-k3.2-flash in late Dec 2026, so the
    # row is curated there too; the bare kimi id stays uncurated (no host
    # serves it) and api.moonshot.ai carries K3.1 Pro / K3 / K2.x only.
    check knownGoodFamily("kimi", "kimi-k3.2-flash") == ""
    check knownGoodFamily("openrouter", "moonshotai/kimi-k3.2-flash") == "kimi"
    check knownGoodWireModel("openrouter", "moonshotai/kimi-k3.2-flash") ==
      "moonshotai/kimi-k3.2-flash"
    check knownGoodContextWindow("openrouter", "moonshotai/kimi-k3.2-flash") ==
      1_000_000

  test "orderedModels keeps entered order regardless of known-good rank":
    let prov = ProviderRec(name: "zai", url: "https://api.z.ai",
                           key: "k", models: @["weird-model", "glm-5.3"])
    check orderedModels(prov) == @["weird-model", "glm-5.3"]

suite "config: currentProvider":
  var savedCurrent: string
  var savedProviders: seq[ProviderRec]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders

  test "returns matching provider":
    activeCurrent = "test.model-a"
    activeProviders = @[
      ProviderRec(name: "test", models: @["model-a"]),
      ProviderRec(name: "other", models: @["model-x"])
    ]
    let p = currentProvider()
    check p.name == "test"

  test "returns empty when no match":
    activeCurrent = "nonexistent.model"
    activeProviders = @[
      ProviderRec(name: "test", models: @["model-a"])
    ]
    let p = currentProvider()
    check p.name == ""

suite "config: [shortcuts] round-trip":
  var tmp = ""
  var savedShortcuts: Table[string, string]

  setup:
    tmp = getTempDir() / "3code-test-shortcuts.ini"
    savedShortcuts = activeShortcuts

  teardown:
    removeFile(tmp)
    activeShortcuts = savedShortcuts

  test "write then read preserves [shortcuts]":
    activeShortcuts = initTable[string, string]()
    activeShortcuts["cancel"] = "CtrlC"
    activeShortcuts["clear"] = "ESC"
    activeShortcuts["quit-if-empty"] = "CtrlD"
    writeConfigFile(tmp, "test.model-a", @[])
    activeShortcuts = initTable[string, string]()
    let raw = readFile(tmp)
    check raw.find("[shortcuts]") >= 0
    check raw.find("cancel = \"CtrlC\"") >= 0
    check raw.find("clear = \"ESC\"") >= 0
    check raw.find("quit-if-empty = \"CtrlD\"") >= 0
    let (_, _, _, _, _, shortcuts) = parseConfigFile(tmp)
    check shortcuts["cancel"] == "CtrlC"
    check shortcuts["clear"] == "ESC"
    check shortcuts["quit-if-empty"] == "CtrlD"

  test "writeConfigFile omits [shortcuts] when activeShortcuts empty":
    activeShortcuts = initTable[string, string]()
    writeConfigFile(tmp, "test.model-a", @[])
    let raw = readFile(tmp)
    check raw.find("[shortcuts]") < 0

suite "config: applyEarlySandboxSettings":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-earlysandbox.ini"
    sandboxEnabled = true
    sandboxWallWarn = true

  teardown:
    removeFile(tmp)
    sandboxEnabled = true
    sandboxWallWarn = true

  test "applies the two switches like the full parse":
    type Case = tuple[text: string; wantEnabled, wantWarn: bool]
    let cases: seq[Case] = @[
      (text: "[settings]\nsandbox = \"off\"\nsandbox_wall_warn = \"off\"\n",
       wantEnabled: false, wantWarn: false),
      (text: "[settings]\nsandbox = \"on\"\nsandbox_wall_warn = \"on\"\n",
       wantEnabled: true, wantWarn: true),
      (text: "[settings]\nsandbox = \"true\"\nsandbox_wall_warn = \"0\"\n",
       wantEnabled: true, wantWarn: false),
      (text: "[settings]\ncurrent = \"x\"\n",
       wantEnabled: true, wantWarn: true)]
    for c in cases:
      writeFile(tmp, c.text)
      sandboxEnabled = true
      sandboxWallWarn = true
      applyEarlySandboxSettings(tmp)
      check sandboxEnabled == c.wantEnabled
      check sandboxWallWarn == c.wantWarn
      # the full parse must land on the same values the early pass did
      sandboxEnabled = true
      sandboxWallWarn = true
      discard parseConfigFile(tmp)
      check sandboxEnabled == c.wantEnabled
      check sandboxWallWarn == c.wantWarn

  test "missing or malformed file leaves defaults, no raise":
    applyEarlySandboxSettings(tmp)  # does not exist
    check sandboxEnabled
    check sandboxWallWarn
    writeFile(tmp, "[settings\nsandbox = \"off\"\n")  # broken section line
    applyEarlySandboxSettings(tmp)
    check sandboxEnabled
    check sandboxWallWarn

suite "config: concurrent instances don't clobber each other":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-concurrent.ini"
    removeFile(tmp)

  teardown:
    removeFile(tmp)

  proc loadLikeStartup(path: string): (string, seq[ProviderRec]) =
    # Model an instance's startup: parse the file AND record the baseline
    # loadStateOrEmpty would have captured.
    let (cur, provs, _, _, _, _) = parseConfigFile(path)
    baselineCurrent = cur
    baselineProviders = provs
    (cur, provs)

  test "a stale instance's write keeps another instance's provider edit":
    # Two instances load the same config; instance A edits a provider's
    # models; instance B (still holding its startup snapshot) then writes
    # for an unrelated reason. B's write must not revert A's edit.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    # Both instances load the file at startup.
    let (aCurrent, aProviders) = loadLikeStartup(tmp)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    check aCurrent == "alpha.model-a"
    check bProviders.len == 2
    # Instance A edits alpha's models (in-memory then persist).
    var aEdited = aProviders
    aEdited[0].models = @["model-a", "model-a2"]
    writeConfigFile(tmp, aCurrent, aEdited)
    # Instance B switches its current (unrelated write, stale snapshot);
    # the switch belongs to B's directory and must not reach the floor.
    writeConfigFile(tmp, "beta.model-b", bProviders)
    # The merged file must keep A's edit AND the floor B never moved.
    let (current, merged, _, _, _, _) = parseConfigFile(tmp)
    check current == "alpha.model-a"
    check merged.len == 2
    check merged[0].name == "alpha"
    check merged[0].models == @["model-a", "model-a2"]
    check merged[1].name == "beta"

  test "a stale instance's write keeps another instance's provider add":
    writeConfigFile(tmp, "alpha.model-a", @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])])
    let (_, bProviders) = loadLikeStartup(tmp)
    # Instance A adds a brand-new provider.
    writeConfigFile(tmp, "alpha.model-a", @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "gamma", url: "https://g.test", key: "sk-g",
                  models: @["model-g"])])
    # Instance B writes its stale one-provider snapshot.
    writeConfigFile(tmp, "alpha.model-a", bProviders)
    let (_, merged, _, _, _, _) = parseConfigFile(tmp)
    check merged.len == 2
    check merged.mapIt(it.name) == @["alpha", "gamma"]

  test "a stale instance's write keeps another instance's provider rm":
    writeConfigFile(tmp, "alpha.model-a", @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "gamma", url: "https://g.test", key: "sk-g",
                  models: @["model-g"])])
    let (_, bProviders) = loadLikeStartup(tmp)
    # Instance A removes gamma.
    writeConfigFile(tmp, "alpha.model-a", @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])])
    # Instance B writes its stale two-provider snapshot.
    writeConfigFile(tmp, "alpha.model-a", bProviders)
    let (_, merged, _, _, _, _) = parseConfigFile(tmp)
    check merged.mapIt(it.name) == @["alpha"]

  test "an edit made after this instance's own startup still wins":
    # The merge must not resurrect disk state this instance itself
    # deliberately changed after loading: baseline-diff means only
    # providers that differ from BOTH baseline and disk are foreign.
    writeConfigFile(tmp, "alpha.model-a", @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])])
    let (baseCurrent, baseProviders) = loadLikeStartup(tmp)
    # This instance edits alpha in memory (differs from baseline).
    var edited = baseProviders
    edited[0].models = @["model-a", "model-a2"]
    writeConfigFile(tmp, baseCurrent, edited)
    # A second write of the same in-memory state must be stable.
    writeConfigFile(tmp, baseCurrent, edited)
    let (_, merged, _, _, _, _) = parseConfigFile(tmp)
    check merged[0].models == @["model-a", "model-a2"]

  test "a stale instance's write keeps another instance's repaired floor":
    # Switches no longer land on the floor, so the disk floor can only
    # have been authored by a repair: instance A removed alpha and its
    # write repaired the floor to beta. Instance B (started earlier,
    # still holding alpha) then writes for an unrelated reason; the
    # repaired floor and A's removal both survive.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    check bCurrent == "alpha.model-a"
    writeConfigFile(tmp, "beta.model-b", @[providers[1]])  # A removes alpha
    writeConfigFile(tmp, bCurrent, bProviders)        # instance B writes stale
    let (current, merged, _, _, _, _) = parseConfigFile(tmp)
    check current == "beta.model-b"
    check merged.len == 1
    check merged[0].name == "beta"

  test "this instance's own switch keeps out of the floor; disk survives":
    # The disk floor (authored by another instance's repair after alpha
    # went away) differs from this instance's in-session switch. A
    # switch sticks in the switching directory's store; the floor stays
    # for directories without one.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a", "model-a2"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    writeConfigFile(tmp, "beta.model-b", @[providers[1]])  # alpha removed there
    writeConfigFile(tmp, "alpha.model-a2", bProviders)  # own switch
    let (current, _, _, _, _, _) = parseConfigFile(tmp)
    check current == "beta.model-b"

  test "a write is skipped when the disk config is unreadable":
    # A config that went bad on disk (hand edit, truncation) must be left
    # alone: overwriting it with the in-memory list would destroy whatever
    # the user still has there. The write is dropped, file bytes unchanged.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    # A structurally broken file (bad enum value), not merely an unknown
    # key: unknown keys are warnings now and must not block a write.
    writeFile(tmp, "[settings]\nnotify = \"maybe\"\n")
    let before = readFile(tmp)
    writeConfigFile(tmp, bCurrent, bProviders)
    check readFile(tmp) == before

  test "a directory-sticky session's unrelated write does not hoist its sticky":
    # A session that booted on a directory's sticky current holds a
    # `current` that differs from its startup baseline without ever
    # having switched in-session. The baseline-diff read that as this
    # instance's own switch and wrote the sticky into the user config
    # on any unrelated flush (`:reasoning`, `:streaming`, ...), so the
    # global `current` kept moving to whichever directory wrote last -
    # the reported "provider switches back to nvidia gpt-oss-20b /
    # baseten without a system command".
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    check bCurrent == "alpha.model-a"
    # This instance booted in a directory whose sticky is beta: no
    # switch command ran, the overlay alone put beta in memory.
    writeConfigFile(tmp, "beta.model-b", bProviders)  # unrelated flush
    let (current, _, _, _, _, _) = parseConfigFile(tmp)
    check current == "alpha.model-a"

  test "an in-session switch stays out of the global floor":
    # The REPL writes the switch into the calling directory's store
    # (persistCurrent) and keeps the floor for directories without one:
    # the floor must not move to whichever directory switched last.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    writeConfigFile(tmp, "beta.model-b", bProviders)  # a real :provider switch
    let (current, _, _, _, _, _) = parseConfigFile(tmp)
    check current == "alpha.model-a"

  test "a floor whose provider is gone is repaired by the write":
    # The keep-the-disk rule stops at a floor that no longer resolves:
    # otherwise every store-less directory would boot an empty profile.
    let withGamma = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "gamma", url: "https://g.test", key: "sk-g",
                  models: @["model-g"])
    ]
    writeConfigFile(tmp, "gamma.model-g", withGamma)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    check bCurrent == "gamma.model-g"
    # gamma was removed here (and everywhere: the merged list lacks it);
    # the write repairs the floor with a usable value.
    let withoutGamma = @[withGamma[0]]
    writeConfigFile(tmp, "alpha.model-a", withoutGamma)
    let (current, _, _, _, _, _) = parseConfigFile(tmp)
    check current == "alpha.model-a"

  test "a floor naming a provider only another instance added survives":
    # The keep check must yardstick the merged provider list, not the
    # caller's: a floor can name a provider this instance has never seen.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    discard loadLikeStartup(tmp)
    # Another instance added delta and made it the floor.
    writeFile(tmp, """[settings]
current = "delta.model-d"

[provider]
name = "alpha"
url = "https://a.test"
key = "sk-a"
models = "model-a"

[provider]
name = "delta"
url = "https://d.test"
key = "sk-d"
models = "model-d"
""")
    writeConfigFile(tmp, "alpha.model-a", providers)  # unrelated flush
    let (current, merged, _, _, _, _) = parseConfigFile(tmp)
    check current == "delta.model-d"
    check merged.len == 2

  test "a stale write keeps another instance's repaired floor even when current equals the baseline":
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"]),
      ProviderRec(name: "beta", url: "https://b.test", key: "sk-b",
                  models: @["model-b"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    let (bCurrent, bProviders) = loadLikeStartup(tmp)
    check bCurrent == "alpha.model-a"
    writeConfigFile(tmp, "beta.model-b", @[providers[1]])  # alpha removed there
    writeConfigFile(tmp, bCurrent, bProviders)        # this instance: unrelated flush
    let (current, _, _, _, _, _) = parseConfigFile(tmp)
    check current == "beta.model-b"

  test "a fresh config with no disk file still writes":
    # The skip only applies to a file that exists but cannot be parsed;
    # the first-ever write (no file) must keep working.
    let providers = @[
      ProviderRec(name: "alpha", url: "https://a.test", key: "sk-a",
                  models: @["model-a"])
    ]
    writeConfigFile(tmp, "alpha.model-a", providers)
    check fileExists(tmp)
    let (current, merged, _, _, _, _) = parseConfigFile(tmp)
    check current == "alpha.model-a"
    check merged.len == 1

suite "config: [settings] banner_lines":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-bannerlines.ini"
    bannerLinesSetting = 1

  teardown:
    removeFile(tmp)
    bannerLinesSetting = 1

  test "parse sets it and bannerMaxRows follows":
    writeFile(tmp, "[settings]\nbanner_lines = 4\n")
    discard parseConfigFile(tmp)
    check bannerLinesSetting == 4
    # the cap carries the setting's lines plus the `+N lines` tail row
    check bannerMaxRows() == 5

  test "hyphen spelling accepted":
    writeFile(tmp, "[settings]\nbanner-lines = 6\n")
    discard parseConfigFile(tmp)
    check bannerLinesSetting == 6

  test "non-numeric value rejected by the schema":
    let m = validateConfig(tmp, @[("settings", "banner_lines", "many", 3)])
    check m == tmp & ":3: bad value 'many' for 'banner_lines' in [settings] " &
           "(expected a whole number of lines, 1 or more)"

  test "zero and negative values rejected by the schema":
    for bad in ["0", "-2"]:
      let m = validateConfig(tmp, @[("settings", "banner_lines", bad, 3)])
      check m.len > 0

  test "writer persists a non-default value as a bare number":
    bannerLinesSetting = 4
    writeConfigFile(tmp, "", @[])
    check readFile(tmp).contains("\nbanner_lines = 4\n")
    bannerLinesSetting = 1
    discard parseConfigFile(tmp)
    check bannerLinesSetting == 4

  test "writer omits the default":
    writeConfigFile(tmp, "", @[])
    check not readFile(tmp).contains("banner_lines")

  test "writer keeps [settings] keys out of [search] when search keys exist":
    let prevKeys = activeSearchKeys
    let prevEngine = activeSearchEngine
    let prevStream = streamingEnabled
    let prevTone = colorModePref
    defer:
      activeSearchKeys = prevKeys
      activeSearchEngine = prevEngine
      streamingEnabled = prevStream
      colorModePref = prevTone
    activeSearchKeys = initTable[string, string]()
    activeSearchKeys["exa"] = "exa-test-key"
    activeSearchEngine = "brave"
    streamingEnabled = false
    colorModePref = cmLight
    bannerLinesSetting = 3
    writeConfigFile(tmp, "", @[])
    # Reset globals and reload from disk to prove settings stay under [settings]
    activeSearchKeys = initTable[string, string]()
    activeSearchEngine = "exa"
    streamingEnabled = true
    colorModePref = cmAuto
    bannerLinesSetting = 1
    let (_, _, _, sKeys, sEng, _) = parseConfigFile(tmp)
    check not streamingEnabled
    check colorModePref == cmLight
    check bannerLinesSetting == 3
    check sEng == "brave"
    check sKeys.getOrDefault("exa", "") == "exa-test-key"
