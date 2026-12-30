import std/[json, options, os, strutils, tables, times, unittest]
import threecode/[config, minline, prompts, session, types, ui, util]
from threecode/api import effectiveStreamQuietMs, effectiveNonStreamQuietMs,
  streamSilenceExpired, nonStreamSilenceExpired, streamNetworkQuietMsg,
  nonStreamNetworkQuietMsg, networkQuietMsg,
  QuietTooLongMs, DefaultStreamQuietMs, NonStreamTooLongMs
import store_isolation

# Every suite in this file isolates XDG_CONFIG_HOME to a temp root; the
# directory store has to follow it. Without this a `:provider` / `:model`
# switch writes `<cwd>/.3code/config` — the checkout the test runs in — and
# pins the developer's own repository to whatever provider the test picked.
discard isolateDirStore()

suite "config: [search]":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-search.ini"
    activeSearchKey = ""
    activeSearchKeys = initTable[string, string]()
    activeSearchEngine = "exa"

  teardown:
    removeFile(tmp)
    activeSearchKey = ""
    activeSearchKeys = initTable[string, string]()
    activeSearchEngine = "exa"

  test "parseConfigFile collects engine-specific keys":
    writeFile(tmp, "[search]\nexa-key = \"e1\"\nbrave-key = \"b1\"\n")
    let (_, _, _, searchKeys, _, _) = parseConfigFile(tmp)
    check searchKeys["exa"] == "e1"
    check searchKeys["brave"] == "b1"

  test "parseConfigFile returns empty table when no keys set":
    writeFile(tmp, "[settings]\ncurrent = \"some-provider\"\n")
    let (_, _, _, searchKeys, _, _) = parseConfigFile(tmp)
    check searchKeys.len == 0

  test "legacy bare key is filed under the active engine":
    writeFile(tmp, "[search]\nengine = \"brave\"\nkey = \"legacy\"\n")
    let (_, _, _, searchKeys, _, _) = parseConfigFile(tmp)
    check searchKeys["brave"] == "legacy"

  test "legacy bare key defaults to exa when no engine set":
    writeFile(tmp, "[search]\nkey = \"legacy\"\n")
    let (_, _, _, searchKeys, _, _) = parseConfigFile(tmp)
    check searchKeys["exa"] == "legacy"

  test "parseConfigFile returns the [search] engine when set":
    writeFile(tmp, "[search]\nengine = \"parallel\"\n")
    let (_, _, _, _, searchEngine, _) = parseConfigFile(tmp)
    check searchEngine == "parallel"

  test "parseConfigFile lowercases the engine value":
    writeFile(tmp, "[search]\nengine = \"Brave\"\n")
    let (_, _, _, _, searchEngine, _) = parseConfigFile(tmp)
    check searchEngine == "brave"

  test "parseConfigFile returns empty engine when absent":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    let (_, _, _, _, searchEngine, _) = parseConfigFile(tmp)
    check searchEngine == ""

  test "loadStateOrEmpty resolves the active engine's key":
    writeFile(tmp, "[search]\nengine = \"brave\"\nbrave-key = \"bk\"\nexa-key = \"ek\"\n")
    discard loadStateOrEmpty(tmp)
    check activeSearchEngine == "brave"
    check activeSearchKey == "bk"
    check activeSearchKeys["exa"] == "ek"

  test "activeSearchKey/Keys/Engine default to exa/empty":
    check activeSearchKey == ""
    check activeSearchKeys.len == 0
    check activeSearchEngine == "exa"

suite "config: streaming toggle":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-streaming.ini"
    streamingEnabled = true  # reset to default between tests

  teardown:
    removeFile(tmp)
    streamingEnabled = true

  test "streamingEnabled stays on when [settings] omits the key":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    discard parseConfigFile(tmp)
    check streamingEnabled == true

  test "parseConfigFile sets streaming off when [settings] streaming = off":
    writeFile(tmp, "[settings]\nstreaming = \"off\"\n")
    discard parseConfigFile(tmp)
    check streamingEnabled == false

  test "parseConfigFile keeps streaming on when [settings] streaming = on":
    streamingEnabled = false
    writeFile(tmp, "[settings]\nstreaming = \"on\"\n")
    discard parseConfigFile(tmp)
    check streamingEnabled == true

  test "parseConfigFile accepts boolean dialect (yes/1/false/0)":
    writeFile(tmp, "[settings]\nstreaming = \"no\"\n")
    discard parseConfigFile(tmp)
    check streamingEnabled == false
    writeFile(tmp, "[settings]\nstreaming = \"1\"\n")
    discard parseConfigFile(tmp)
    check streamingEnabled == true

  test "writeConfigFile persists streaming off and not when on":
    streamingEnabled = false
    writeConfigFile(tmp, "p.m", @[])
    let raw = readFile(tmp)
    check raw.find("streaming = \"off\"") >= 0
    streamingEnabled = true
    writeConfigFile(tmp, "p.m", @[])
    let raw2 = readFile(tmp)
    check raw2.find("streaming") < 0  # on is the default — clean config

suite "config: notify toggle":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-notify.ini"
    notifyEnabled = true  # reset to default between tests

  teardown:
    removeFile(tmp)
    notifyEnabled = true

  test "notifyEnabled defaults on":
    check notifyEnabled == true

  test "notifyEnabled stays on when [settings] omits the key":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    discard parseConfigFile(tmp)
    check notifyEnabled == true

  test "parseConfigFile sets notify off when [settings] notify = off":
    writeFile(tmp, "[settings]\nnotify = \"off\"\n")
    discard parseConfigFile(tmp)
    check notifyEnabled == false

  test "parseConfigFile keeps notify on when [settings] notify = on":
    notifyEnabled = false
    writeFile(tmp, "[settings]\nnotify = \"on\"\n")
    discard parseConfigFile(tmp)
    check notifyEnabled == true

  test "writeConfigFile persists notify off and not when on":
    notifyEnabled = false
    writeConfigFile(tmp, "p.m", @[])
    let raw = readFile(tmp)
    check raw.find("notify = \"off\"") >= 0
    notifyEnabled = true
    writeConfigFile(tmp, "p.m", @[])
    let raw2 = readFile(tmp)
    check raw2.find("notify") < 0  # on is the default — clean config

suite "config: tab-title toggle":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-tab-title.ini"
    tabTitleEnabled = true  # reset to default between tests

  teardown:
    removeFile(tmp)
    tabTitleEnabled = true

  test "tabTitleEnabled defaults on":
    check tabTitleEnabled == true

  test "tabTitleEnabled stays on when [settings] omits the key":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    discard parseConfigFile(tmp)
    check tabTitleEnabled == true

  test "parseConfigFile sets tab-title off when [settings] tab-title = off":
    writeFile(tmp, "[settings]\ntab-title = \"off\"\n")
    discard parseConfigFile(tmp)
    check tabTitleEnabled == false

  test "writeConfigFile persists tab-title off and not when on":
    tabTitleEnabled = false
    writeConfigFile(tmp, "p.m", @[])
    check readFile(tmp).find("tab-title = \"off\"") >= 0
    tabTitleEnabled = true
    writeConfigFile(tmp, "p.m", @[])
    check readFile(tmp).find("tab-title") < 0  # on is the default

suite "config: app attribution toggle":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-app-attribution.ini"
    appAttributionEnabled = true

  teardown:
    removeFile(tmp)
    appAttributionEnabled = true

  test "appAttributionEnabled defaults on":
    check appAttributionEnabled == true

  test "parseConfigFile sets app_attribution off":
    writeFile(tmp, "[settings]\napp_attribution = \"off\"\n")
    discard parseConfigFile(tmp)
    check appAttributionEnabled == false

  test "canonical spelling round-trips":
    check canonicalSettingsKey("app-attribution") == "app_attribution"
    check canonicalSettingsKey("app_attribution") == "app_attribution"

  test "bad value is rejected":
    let entries = @[("settings", "app_attribution", "maybe", 2)]
    check validateConfig("/tmp/x.ini", entries) ==
      "/tmp/x.ini:2: bad value 'maybe' for 'app_attribution' " &
      "(expected on/off/true/false/yes/no/1/0)"

  test "writeConfigFile persists off and not when on":
    appAttributionEnabled = false
    writeConfigFile(tmp, "p.m", @[])
    check readFile(tmp).find("app_attribution = \"off\"") >= 0
    appAttributionEnabled = true
    writeConfigFile(tmp, "p.m", @[])
    check readFile(tmp).find("app_attribution") < 0

suite "config: sandbox toggle":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-sandbox.ini"
    sandboxEnabled = true  # reset to default between tests

  teardown:
    removeFile(tmp)
    sandboxEnabled = true

  test "sandboxEnabled defaults on":
    check sandboxEnabled == true

  test "sandboxEnabled stays on when [settings] omits the key":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    discard parseConfigFile(tmp)
    check sandboxEnabled == true

  test "parseConfigFile sets sandbox off when [settings] sandbox = off":
    writeFile(tmp, "[settings]\nsandbox = \"off\"\n")
    discard parseConfigFile(tmp)
    check sandboxEnabled == false

  test "parseConfigFile keeps sandbox on when [settings] sandbox = on":
    sandboxEnabled = false
    writeFile(tmp, "[settings]\nsandbox = \"on\"\n")
    discard parseConfigFile(tmp)
    check sandboxEnabled == true

  test "writeConfigFile persists sandbox off and not when on":
    sandboxEnabled = false
    writeConfigFile(tmp, "p.m", @[])
    let raw = readFile(tmp)
    check raw.find("sandbox = \"off\"") >= 0
    sandboxEnabled = true
    writeConfigFile(tmp, "p.m", @[])
    let raw2 = readFile(tmp)
    check raw2.find("sandbox") < 0  # on is the default — clean config

suite "config: [settings] mode":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-mode.ini"
    colorModePref = cmAuto

  teardown:
    removeFile(tmp)
    colorModePref = cmAuto

  test "parseConfigFile reads tone = light as cmLight":
    writeFile(tmp, "[settings]\ntone = \"light\"\n")
    discard parseConfigFile(tmp)
    check colorModePref == cmLight

  test "parseConfigFile accepts legacy mode/bright spellings":
    for kv in ["mode = \"bright\"", "mode = \"light\"", "tone = \"bright\""]:
      writeFile(tmp, "[settings]\n" & kv & "\n")
      discard parseConfigFile(tmp)
      check colorModePref == cmLight
      colorModePref = cmAuto

  test "parseConfigFile reads tone = dark as cmDark":
    writeFile(tmp, "[settings]\ntone = \"dark\"\n")
    discard parseConfigFile(tmp)
    check colorModePref == cmDark

  test "parseConfigFile leaves the default cmAuto when tone is absent":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    discard parseConfigFile(tmp)
    check colorModePref == cmAuto

  test "writeConfigFile persists tone only when forced (auto is the default)":
    colorModePref = cmLight
    writeConfigFile(tmp, "p.m", @[])
    let raw = readFile(tmp)
    check raw.find("tone = \"light\"") >= 0
    colorModePref = cmAuto
    writeConfigFile(tmp, "p.m", @[])
    let raw2 = readFile(tmp)
    check raw2.find("tone") < 0  # auto is the default — clean config

suite "config: [colors] section":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-colors.ini"

  teardown:
    removeFile(tmp)

  test "parseConfigFile collects [colors] keys verbatim (suffix kept)":
    writeFile(tmp, "[colors]\nbright-white = \"\\x1b[37m\"\nbright-white-light = \"\\x1b[90m\"\n")
    let (_, _, colors, _, _, _) = parseConfigFile(tmp)
    # parsecfg interprets the backslash escape, so the value is the real
    # ESC byte, not the literal text "\x1b".
    check colors["bright-white"] == "\x1b[37m"
    check colors["bright-white-light"] == "\x1b[90m"

  test "parseConfigFile returns empty table when no [colors] section":
    writeFile(tmp, "[settings]\ncurrent = \"p.m\"\n")
    let (_, _, colors, _, _, _) = parseConfigFile(tmp)
    check colors.len == 0

  test "loadStateOrEmpty returns the colors map":
    writeFile(tmp, "[colors]\ndim-white = \"\\x1b[38;5;240m\"\n")
    let (_, _, colors) = loadStateOrEmpty(tmp)
    check colors["dim-white"] == "\x1b[38;5;240m"

suite "config: [params]":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-params.ini"
    activeParams = @[]

  teardown:
    removeFile(tmp)
    activeParams = @[]

  test "parseConfigFile accumulates [params] sections with their scope":
    writeFile(tmp, """
[provider]
name = "zai"
url = "https://z.ai/v1"
key = "k"
models = "glm-5.2"

[params]
provider = "zai"
model = "glm-5.2"
temperature = "0.4"
max-tokens = "16384"
think-back = "none"
context-window = "250000"

[params]
provider = "openai"
model = "gpt-5.5"
think-back = "all"
""")
    discard parseConfigFile(tmp)
    check activeParams.len == 2
    check activeParams[0].provider == "zai"
    check activeParams[0].model == "glm-5.2"
    check activeParams[0].params.temperature.get == 0.4
    check activeParams[0].params.maxTokens.get == 16384
    check activeParams[0].params.thinkBack.get == tbNone
    check activeParams[0].params.contextWindow.get == 250000
    check activeParams[1].params.thinkBack.get == tbAllTurns
    check activeParams[1].params.temperature.isNone

  test "empty model scopes the entry to the whole provider":
    writeFile(tmp, """
[params]
provider = "zai"
think-back = "turn"
""")
    discard parseConfigFile(tmp)
    check activeParams.len == 1
    check activeParams[0].model == ""
    check activeParams[0].params.thinkBack.get == tbCurrentTurn

  test "underscore spellings are accepted":
    writeFile(tmp, """
[params]
provider = "zai"
think_back = "turn"
max_tokens = "4096"
context_window = "128000"
""")
    discard parseConfigFile(tmp)
    check activeParams[0].params.thinkBack.get == tbCurrentTurn
    check activeParams[0].params.maxTokens.get == 4096
    check activeParams[0].params.contextWindow.get == 128000

  test "resolveParams: model-scoped beats provider-wide, last wins":
    var wide = ParamsRec(provider: "zai", model: "")
    wide.params.temperature = some(0.2)
    var scoped = ParamsRec(provider: "zai", model: "glm-5.2")
    scoped.params.temperature = some(0.4)
    var other = ParamsRec(provider: "zai", model: "glm-5.3")
    other.params.temperature = some(0.8)
    var list = @[wide, scoped, other]
    check resolveParams(list, "zai", "glm-5.2").temperature.get == 0.4
    check resolveParams(list, "zai", "glm-5.3").temperature.get == 0.8
    check resolveParams(list, "zai", "glm-5.1").temperature.get == 0.2
    check resolveParams(list, "openai", "glm-5.2").temperature.isNone
    var again = ParamsRec(provider: "zai", model: "glm-5.2")
    again.params.temperature = some(0.9)
    list.add again
    check resolveParams(list, "zai", "glm-5.2").temperature.get == 0.9

  test "resolveParams layers per field, unset fields pass through":
    var wide = ParamsRec(provider: "zai", model: "")
    wide.params.temperature = some(0.2)
    wide.params.maxTokens = some(4096)
    var scoped = ParamsRec(provider: "zai", model: "glm-5.2")
    scoped.params.temperature = some(0.4)
    let r = resolveParams(@[wide, scoped], "zai", "glm-5.2")
    check r.temperature.get == 0.4   # model-scoped wins
    check r.maxTokens.get == 4096    # provider-wide supplies the rest
    check r.thinkBack.isNone         # nobody sets it

  test "resolveParams matches lenient model spellings":
    var e = ParamsRec(provider: "nvidia", model: "glm-5.2")
    e.params.maxTokens = some(2048)
    check resolveParams(@[e], "nvidia", "z-ai/glm-5.2").maxTokens.get == 2048

  test "writeConfigFile roundtrips [params]":
    var pm = ParamsRec(provider: "zai", model: "glm-5.2")
    pm.params.temperature = some(0.4)
    pm.params.maxTokens = some(16384)
    pm.params.thinkBack = some(tbNone)
    pm.params.contextWindow = some(250000)
    activeParams = @[pm]
    let pr = ProviderRec(name: "zai", url: "https://z.ai/v1", key: "k",
                         models: @["glm-5.2"])
    writeConfigFile(tmp, "zai.glm-5.2", @[pr])
    discard parseConfigFile(tmp)
    check activeParams.len == 1
    check activeParams[0].provider == "zai"
    check activeParams[0].model == "glm-5.2"
    check activeParams[0].params.temperature.get == 0.4
    check activeParams[0].params.maxTokens.get == 16384
    check activeParams[0].params.thinkBack.get == tbNone
    check activeParams[0].params.contextWindow.get == 250000

  test "writeConfigFile omits the section when no params are set":
    activeParams = @[]
    let pr = ProviderRec(name: "zai", url: "https://z.ai/v1", key: "k",
                         models: @["glm-5.2"])
    writeConfigFile(tmp, "zai.glm-5.2", @[pr])
    check readFile(tmp).find("[params]") < 0

  test "buildProfile carries the matching params into the Profile":
    writeFile(tmp, """
[settings]
current = "zai.glm-5.2"

[provider]
name = "zai"
url = "https://z.ai/v1"
key = "k"
models = "glm-5.2 glm-5.3"

[params]
provider = "zai"
temperature = "0.6"

[params]
provider = "zai"
model = "glm-5.2"
think-back = "none"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    let prof = buildProfile("zai.glm-5.2", providers, "")
    check prof.params.temperature.get == 0.6
    check prof.params.thinkBack.get == tbNone
    let prof3 = buildProfile("zai.glm-5.3", providers, "")
    check prof3.params.temperature.get == 0.6
    check prof3.params.thinkBack.isNone

suite "config: per-provider current model":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-currentmodel.ini"
    activeProviders = @[]
    activeCurrent = ""
    activeParams = @[]

  teardown:
    removeFile(tmp)
    activeProviders = @[]
    activeCurrent = ""
    activeParams = @[]

  test "parseConfigFile reads current_model and the hyphen spelling":
    writeFile(tmp, """
[settings]
current = "a.m1"

[provider]
name = "a"
url = "https://a/v1"
key = "k"
models = "m1 m2"
current_model = "m2"

[provider]
name = "b"
url = "https://b/v1"
key = "k"
models = "n1 n2"
current-model = "n1"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].currentModel == "m2"
    check providers[1].currentModel == "n1"

  test "parseConfigFile seeds the current provider's selection from current":
    # Old configs have no current_model; the active provider inherits the
    # model part of `current` so stickiness survives the migration.
    writeFile(tmp, """
[settings]
current = "a.m2"

[provider]
name = "a"
url = "https://a/v1"
key = "k"
models = "m1 m2"

[provider]
name = "b"
url = "https://b/v1"
key = "k"
models = "n1 n2"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].currentModel == "m2"
    check providers[1].currentModel == ""

  test "explicit current_model wins over the current migration seed":
    writeFile(tmp, """
[settings]
current = "a.m1"

[provider]
name = "a"
url = "https://a/v1"
key = "k"
models = "m1 m2"
current_model = "m2"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].currentModel == "m2"

  test "stale model part does not seed a selection":
    writeFile(tmp, """
[settings]
current = "a.gone"

[provider]
name = "a"
url = "https://a/v1"
key = "k"
models = "m1 m2"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].currentModel == ""

  test "writeConfigFile round-trips current_model and skips empty":
    var a = ProviderRec(name: "a", url: "https://a/v1", key: "k",
                        models: @["m1", "m2"], currentModel: "m2")
    var b = ProviderRec(name: "b", url: "https://b/v1", key: "k",
                        models: @["n1", "n2"])
    writeConfigFile(tmp, "a.m2", @[a, b])
    check readFile(tmp).contains("current_model = \"m2\"")
    check readFile(tmp).count("current_model") == 1
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].currentModel == "m2"
    check providers[1].currentModel == ""

  test "writeConfigFile keeps the provider prefix of current":
    # Regression: normalizing the whole "provider.model" string used to
    # strip everything before the model's last slash, losing the provider.
    var a = ProviderRec(name: "baseten", url: "https://b/v1", key: "k",
                        models: @["zai-org/GLM-5.2"],
                        currentModel: "zai-org/GLM-5.2")
    writeConfigFile(tmp, "baseten.zai-org/GLM-5.2", @[a])
    check readFile(tmp).contains("current = \"baseten.glm-5.2\"")

  test "rememberedModel prefers the stored selection and survives staleness":
    let a = ProviderRec(name: "a", models: @["m1", "m2"],
                        currentModel: "m2")
    check rememberedModel(a) == "m2"
    let stale = ProviderRec(name: "a", models: @["m1", "m2"],
                            currentModel: "gone")
    check rememberedModel(stale) == "m1"
    let fresh = ProviderRec(name: "a", models: @["m1", "m2"])
    check rememberedModel(fresh) == "m1"

  test "setCurrentModel resolves the value against the models list":
    activeProviders = @[ProviderRec(name: "a", models: @["m1", "org/m2"])]
    setCurrentModel("a", "m2")  # short name resolves to the full list id
    check activeProviders[0].currentModel == "org/m2"
    setCurrentModel("a", "unheard-of")  # unmatched passes through as-is
    check activeProviders[0].currentModel == "unheard-of"

suite "config: sticky model across provider switches":
  var
    savedXdg = ""
    hadXdg = false
    tempRoot = ""
    savedCurrent = ""
    savedProviders: seq[ProviderRec]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempRoot = getTempDir() / ("3code-test-sticky-" & $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempRoot)
    activeParams = @[]
    activeProviders = @[
      ProviderRec(name: "zai", url: "https://api.z.ai/v1", key: "k",
                  models: @["glm-5.2", "glm-5.3"]),
      ProviderRec(name: "baseten", url: "https://inference.baseten.co/v1",
                  key: "k", models: @["zai-org/GLM-5.2"])]
    activeCurrent = "zai.glm-5.2"

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    activeParams = @[]
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempRoot)
    except OSError: discard

  var messages = %*[]
  var session = Session()
  var prof = Profile()
  var editor: LineEditor

  proc run(cmd: string): CommandResult =
    handleCommandResult(cmd, messages, session, prof, editor)

  test ":model selection survives switching away and back":
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":model glm-5.3")
    check prof.model == "glm-5.3"
    discard run(":provider baseten")
    check prof.name == "baseten.zai-org/GLM-5.2"
    discard run(":provider zai")
    check prof.model == "glm-5.3"

  test ":model selection persists to the config per provider":
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":model glm-5.3")
    discard run(":provider baseten")
    let cfg = readFile(configPath())
    # The per-provider remembered model persists in the config...
    check cfg.contains("current_model = \"glm-5.3\"")
    # ...but the switch itself sticks in this directory's store: the
    # floor stays where the first (fresh-config) write put it.
    check cfg.contains("current = \"zai.glm-5.3\"")
    check not cfg.contains("current = \"baseten")

  test ":model provider.model switches provider and model in one word":
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":model baseten.glm-5.2")
    check prof.name == "baseten.zai-org/GLM-5.2"
    check activeCurrent == "baseten.zai-org/GLM-5.2"
    # the full wire spelling works too (findModel matches it exactly)
    discard run(":model zai.glm-5.2")
    check prof.model == "glm-5.2"
    check activeCurrent == "zai.glm-5.2"

  test ":model provider.model with unknown model errors and keeps state":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let before = activeCurrent
    let res = run(":model baseten.glm-9.9")
    check "baseten has no model glm-9.9" in res.body
    check activeCurrent == before
    check prof.model == "glm-5.2"

  test ":model with a dotted model name stays in the current provider":
    prof = buildProfile(activeCurrent, activeProviders, "")
    # `glm-5.3`'s dot prefix (`glm-5`) is not a provider name, so the
    # whole word must resolve against zai, the current provider
    discard run(":model glm-5.3")
    check prof.model == "glm-5.3"
    check activeCurrent == "zai.glm-5.3"

  test ":provider then :model changes within the new provider":
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":provider baseten")
    discard run(":model glm-5.2")
    check prof.name == "baseten.zai-org/GLM-5.2"
    check activeCurrent == "baseten.zai-org/GLM-5.2"

  test "provider without a recorded selection lands on its first model":
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":provider baseten")
    check prof.model == "zai-org/GLM-5.2"
    # and the switch records it (normalized), so a reload keeps the state
    let (_, providers, _, _, _, _) = parseConfigFile(configPath())
    check providers[1].currentModel == "glm-5.2"
    check rememberedModel(providers[1]) == "glm-5.2"

suite "config: :tier command":
  var
    savedXdg = ""
    hadXdg = false
    tempRoot = ""
    savedCurrent = ""
    savedProviders: seq[ProviderRec]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempRoot = getTempDir() / ("3code-test-tier-" & $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempRoot)
    activeParams = @[]
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "kimi", url: "https://api.kimi.example/v1", key: "k",
                  models: @["kimi-k3.1-pro", "kimi-k3.1-pro-highspeed"])]
    activeCurrent = "kimi.kimi-k3.1-pro"

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    activeParams = @[]
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempRoot)
    except OSError: discard

  var messages = %*[]
  var session = Session()
  var prof = Profile()
  var editor: LineEditor

  proc run(cmd: string): CommandResult =
    handleCommandResult(cmd, messages, session, prof, editor)

  test ":tier lists the lanes the model offers":
    prof = buildProfile(activeCurrent, activeProviders, "")
    check prof.tier == "standard"
    let r = run(":tier")
    check r.recognized and r.ok
    check r.body.contains("highspeed")
    check r.body.contains("* standard")

  test ":tier switches, persists and rebuilds the profile":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":tier highspeed")
    check r.recognized and r.ok
    check prof.tier == "highspeed"
    check activeProviders[0].tier == "highspeed"
    check readFile(configPath()).contains("tier = \"highspeed\"")
    let (_, disk, _, _, _, _) = parseConfigFile(configPath())
    check disk[0].tier == "highspeed"
    let rebuilt = buildProfile(activeCurrent, activeProviders, "")
    check rebuilt.tier == "highspeed"
    # the wire model follows the lane while the profile keeps the base row
    check tierWireModel(rebuilt) == "kimi-k3.1-pro-highspeed"

  test ":tier rejects a lane the model does not offer":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":tier turbo")
    check r.recognized
    check r.body.contains("unknown tier")
    check prof.tier == "standard"

  test ":tier completion offers the model's lanes":
    prof = buildProfile(activeCurrent, activeProviders, "")
    # completionFor returns the whole value list; minline filters by prefix
    check completionFor(":tier ") == @["standard", "highspeed"]

suite "config: provider-prefixed :model selection":
  # `3code --good` prints `provider.model` ids; `:model` used to know
  # only bare names on the current provider. Selection now takes the
  # dotted and slashed forms, and every printed id must resolve to the
  # provider it names.
  var
    savedXdg = ""
    hadXdg = false
    tempRoot = ""
    savedCurrent = ""
    savedProviders: seq[ProviderRec]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempRoot = getTempDir() / ("3code-test-modelsel-" & $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempRoot)
    activeParams = @[]
    activeProviders = @[
      ProviderRec(name: "zai", url: "https://api.z.ai/v1", key: "k",
                  models: @["glm-5.2", "glm-5.3"]),
      ProviderRec(name: "baseten", url: "https://inference.baseten.co/v1",
                  key: "k", models: @["zai-org/GLM-5.2"]),
      ProviderRec(name: "opencodego", url: "https://go.opencode.ai/v1",
                  key: "k", models: @["qwen3.7-plus", "glm-5.3",
                                      "kimi-k3.1-pro"])]
    activeCurrent = "zai.glm-5.2"

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    activeParams = @[]
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempRoot)
    except OSError: discard

  var messages = %*[]
  var session = Session()
  var prof = Profile()
  var editor: LineEditor

  proc run(cmd: string): CommandResult =
    handleCommandResult(cmd, messages, session, prof, editor)

  test "dotted form switches provider and model in one step":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":model opencodego.kimi-k3.1-pro")
    check r.recognized and r.ok
    check prof.name == "opencodego.kimi-k3.1-pro"
    check activeCurrent == "opencodego.kimi-k3.1-pro"
    # the switch records the model per provider, sticky like any other
    discard run(":provider zai")
    check prof.model == "glm-5.2"
    discard run(":provider opencodego")
    check prof.model == "kimi-k3.1-pro"

  test "slashed form switches the same way":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":model opencodego/qwen3.7-plus")
    check r.recognized and r.ok
    check prof.name == "opencodego.qwen3.7-plus"

  test "bare name with a dot stays on the current provider":
    # glm-5.3 is a dotted id; `glm-5` is not a provider, so the bare
    # reading must win, not the split
    prof = buildProfile(activeCurrent, activeProviders, "")
    discard run(":model glm-5.3")
    check prof.name == "zai.glm-5.3"

  test "a full --good id with an author slash resolves verbatim":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":model baseten.zai-org/GLM-5.2")
    check r.recognized and r.ok
    check prof.name == "baseten.zai-org/GLM-5.2"

  test "explicit prefix wins over a same-named model on the current provider":
    # the current provider hosts glm-5.3 under a slashed spelling whose
    # normalized form equals the bare target; only the split reading may
    # answer, or the prefix would silently reselect the current provider
    let savedCur = activeCurrent
    let savedPrv = activeProviders
    activeProviders = @[
      ProviderRec(name: "novita", url: "https://api.novita.ai/v3",
                  key: "k", models: @["deepseek/deepseek-v4.1-flash"]),
      ProviderRec(name: "deepinfra", url: "https://api.deepinfra.com/v1",
                  key: "k", models: @["deepseek-ai/DeepSeek-V4.1-Flash"])]
    activeCurrent = "novita.deepseek/deepseek-v4.1-flash"
    let (p, i, rest) = pickModel("deepinfra.deepseek-ai/DeepSeek-V4.1-Flash")
    check i >= 0
    check p.name == "deepinfra"
    check p.models[i] == "deepseek-ai/DeepSeek-V4.1-Flash"
    activeCurrent = savedCur
    activeProviders = savedPrv

  test "unknown bare model names the current provider and the prefix form":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":model zzz-nope")
    check r.recognized
    check "unknown model: zzz-nope on zai" in r.body
    check "provider.model" in r.body

  test "nonexistent provider suggests the model's real home":
    prof = buildProfile(activeCurrent, activeProviders, "")
    let r = run(":model nosuchprov.glm-5.3")
    check r.recognized
    check "unknown model: nosuchprov.glm-5.3 on zai" in r.body
    check "zai.glm-5.3" in r.body
    check "opencodego.glm-5.3" in r.body
    check prof.name == "zai.glm-5.2"

  test "bedrock's dotted wire ids select on the provider that lists them":
    # findModel's normalized pass strips the vendor namespace
    # (`amazon.ergo-1.0` -> `ergo-1.0`), and the head being a segment of
    # a listed id is what separates that from a mistyped provider prefix.
    activeProviders = @[
      ProviderRec(name: "bedrock", url: "https://bedrock-runtime.us-west-2.amazonaws.com/openai/v1",
                  key: "k",
                  models: @["global.amazon.ergo-1.0", "us.amazon.ergo-1.0", "zai.glm-5.3"])]
    activeCurrent = "bedrock.global.amazon.ergo-1.0"
    let (sel, idx, rest) = pickModel("amazon.ergo-1.0")
    check sel.name == "bedrock"
    check idx == 0
    check rest == "amazon.ergo-1.0"
    let (same, j, _) = pickModel("zai.glm-5.3")
    check same.name == "bedrock"
    check same.models[j] == "zai.glm-5.3"

  test "provider that lacks the model says so and points elsewhere":
    prof = buildProfile(activeCurrent, activeProviders, "")
    # glm-5.2 lives on zai and baseten alike, so both homes are offered
    let elsewhere = run(":model opencodego.glm-5.2")
    check elsewhere.recognized
    check "opencodego has no model glm-5.2" in elsewhere.body
    check "zai.glm-5.2" in elsewhere.body
    check "baseten.glm-5.2" in elsewhere.body
    let nowhere = run(":model opencodego.glm-9.9")
    check nowhere.recognized
    check "opencodego has no model glm-9.9" in nowhere.body
    check "close:" in nowhere.body

  test "every id 3code --good prints resolves as a :model argument":
    var names: seq[string]
    for c in KnownGoodCombos:
      if c.provider notin names: names.add c.provider
      # the first separator must always be the provider split point
      check "." notin c.provider
      check "/" notin c.provider
    var recs: seq[ProviderRec]
    for n in names:
      recs.add ProviderRec(name: n, url: "https://api.example.test/v1",
                           key: "k", models: @[])
    for c in KnownGoodCombos:
      for pr in recs.mitems:
        if pr.name == c.provider: pr.models.add c.model
    let savedCur = activeCurrent
    let savedPrv = activeProviders
    activeProviders = recs
    activeCurrent = recs[0].name & "." & recs[0].models[0]
    for c in KnownGoodCombos:
      let (p, i, rest) = pickModel(c.provider & "." & c.model)
      check i >= 0
      check p.name == c.provider
      check p.models[i] == c.model
    activeCurrent = savedCur
    activeProviders = savedPrv

suite "config: :resume":
  # #62: `:resume` swaps a running REPL onto another saved session. The
  # handler is driven directly (same harness as the sticky-model suite):
  # what matters here is the state swap -- messages, session identity,
  # locks, profile -- not the terminal paint, which the tty shakedown
  # covers.
  var tmpData: string
  var savedXdgData = ""
  var hadXdgData = false
  var seeded: seq[string]

  setup:
    hadXdgData = existsEnv("XDG_DATA_HOME")
    savedXdgData = getEnv("XDG_DATA_HOME")
    tmpData = getTempDir() / ("3code-test-resume-" & $getCurrentProcessId() & "-" &
                              $epochTime().int64)
    putEnv("XDG_DATA_HOME", tmpData)
    activeCurrent = "zai.glm-5.2"
    activeProviders = @[
      ProviderRec(name: "zai", url: "https://api.z.ai/v1", key: "k",
                  models: @["glm-5.2", "glm-5.3"]),
      ProviderRec(name: "baseten", url: "https://inference.baseten.co/v1",
                  key: "k", models: @["zai-org/GLM-5.2"])]
    seeded = @[]

  teardown:
    if hadXdgData: putEnv("XDG_DATA_HOME", savedXdgData)
    else: delEnv("XDG_DATA_HOME")
    if dirExists(tmpData): removeDir(tmpData)
    for id in seeded:
      try: removeFile(sessionLockPathFor(sessionDir() / (id & ".3log")))
      except CatchableError: discard

  proc seed(id: string; profile = "zai.glm-5.3"; withUsage = false): string =
    ## Minimal .3log + cwd-index entry so resolveSessionPath finds it.
    let cwd = getCurrentDir()
    createDir(sessionDir())
    createDir(sessionPathIndexDir())
    let path = sessionDir() / (id & ".3log")
    var text = "session " & id & " profile=" & profile & " cwd=" & cwd & "\n\n" &
      "system\n  sys\n\n" &
      "user\n  hello " & id & "\n\n" &
      "assistant\n  answer " & id & "\n\n"
    if withUsage:
      text.add "tokens fresh=80 cached=20 out=20 hit=20% elapsed=3s\n\n"
    writeFile(path, text)
    appendIndexAt(sessionPathIndexDir(), cwd, id)
    seeded.add id
    path

  test "bare :resume with no sessions says so":
    var messages = %*[]
    var session = Session()
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume", messages, session, prof, editor)
    check res.ok
    check "no saved sessions" in res.body

  test "bare :resume lists ids and the pick hint":
    discard seed("20260301T110000")
    discard seed("20260301T120000")
    var messages = %*[]
    var session = Session()
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume", messages, session, prof, editor)
    check res.ok
    check "20260301T110000" in res.body
    check "20260301T120000" in res.body
    check ":resume <id>" in res.body

  test ":resume <id> swaps session, messages, and profile":
    let target = seed("20260302T120000", profile = "zai.glm-5.3",
                      withUsage = true)
    var messages = %* [{"role": "system", "content": "old"}]
    var session = Session()
    session.savePath = sessionDir() / "20260302T999999.3log"
    acquireSessionLock(session.savePath)
    var prof = buildProfile(activeCurrent, activeProviders, "baseten")
    var editor: LineEditor
    check prof.name == "baseten.zai-org/GLM-5.2"
    let res = handleCommandResult(":resume 20260302T120000", messages,
                                  session, prof, editor)
    check res.ok
    check "resumed 20260302T120000" in res.body
    check session.savePath == target
    check session.profileName == "zai.glm-5.3"
    check prof.name == "zai.glm-5.3"   # session profile wins, CLI precedence
    check messages.len == 3            # system + user + assistant restored
    check messages[1]{"content"}.getStr.contains "hello 20260302T120000"
    # usage restored for :tokens
    check session.usage.promptTokens == 100
    check session.usage.completionTokens == 20

  test ":resume to the session already on is a no-op reply":
    let target = seed("20260303T120000")
    var messages = %* []
    var session = Session()
    session.savePath = target
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume 20260303T120000", messages,
                                  session, prof, editor)
    check res.ok
    check "already on session 20260303T120000" in res.body
    check session.savePath == target

  test ":resume with an unknown id errors and swaps nothing":
    var messages = %* [{"role": "system", "content": "old"}]
    var session = Session()
    session.savePath = sessionDir() / "20260304T999999.3log"
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume nope", messages, session, prof,
                                  editor)
    check not res.ok
    check "session not found: nope" in res.body
    check messages.len == 1
    check session.savePath.endsWith "20260304T999999.3log"

  test ":resume refuses a session belonging to another directory":
    let cwd = getCurrentDir()
    createDir(sessionDir())
    let path = sessionDir() / "20260305T120000.3log"
    writeFile(path, "session 20260305T120000 profile=zai.glm-5.3" &
                     " cwd=/elsewhere/proj\n\nsystem\n  sys\n\n")
    var messages = %* []
    var session = Session()
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume " & path, messages, session, prof,
                                  editor)
    check not res.ok
    check "belongs to /elsewhere/proj" in res.body
    removeFile(path)

  test ":resume leaves the current session in place when the target is locked":
    let target = seed("20260306T120000")
    let current = sessionDir() / "20260306T999999.3log"
    # Simulate a live foreign holder: own pid counts as alive.
    createDir(sessionLockDir())
    writeFile(sessionLockPathFor(target),
              $getCurrentProcessId() & "\n")
    var messages = %* [{"role": "system", "content": "old"}]
    var session = Session()
    session.savePath = current
    acquireSessionLock(session.savePath)
    var prof = Profile()
    var editor: LineEditor
    let res = handleCommandResult(":resume 20260306T120000", messages,
                                  session, prof, editor)
    check not res.ok
    check "already open" in res.body
    check session.savePath == current       # swap did not happen
    check messages.len == 1
    # the current session's lock was re-acquired, so releasing still works
    releaseSessionLock(session.savePath)

suite "config: user_agent template":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-useragent.ini"
    userAgentTemplate = ""

  teardown:
    removeFile(tmp)
    userAgentTemplate = ""

  test "modelUserAgent defaults to 3code <full version>":
    check modelUserAgent() == "3code " & Version

  test "modelUserAgent expands every variable":
    userAgentTemplate =
      "$version|$branch|$commit|$hash|$stage|$os/$arch"
    check modelUserAgent() ==
      Version & "|" & VersionBranch & "|" & VersionCommit & "|" &
      VersionCommit & "|" & VersionStage & "|" & hostOS & "/" & hostCPU

  test "unknown variables and $$ pass through":
    userAgentTemplate = "x $$ $typo"
    check modelUserAgent() == "x $ $typo"

  test "parseConfigFile reads user_agent and the user-agent spelling":
    writeFile(tmp, "[settings]\nuser_agent = \"3code-test $branch\"\n")
    discard parseConfigFile(tmp)
    check userAgentTemplate == "3code-test $branch"
    writeFile(tmp, "[settings]\nuser-agent = \"other\"\n")
    discard parseConfigFile(tmp)
    check userAgentTemplate == "other"

  test "a template starting with $ survives env expansion":
    writeFile(tmp, "[settings]\nuser_agent = \"$os build\"\n")
    discard parseConfigFile(tmp)
    check userAgentTemplate == "$os build"

  test "writeConfigFile persists user-agent only when set":
    userAgentTemplate = "custom $version"
    writeConfigFile(tmp, "p.m", @[])
    let body = readFile(tmp)
    check body.find("[agent-identity]") >= 0
    check body.find("user-agent = \"custom $version\"") >= 0
    userAgentTemplate = ""
    writeConfigFile(tmp, "p.m", @[])
    # default is not written, and the block disappears with it
    check readFile(tmp).find("user-agent") < 0
    check readFile(tmp).find("[agent-identity]") < 0

suite "config: identity templates (name/title/identifier)":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-identity.ini"
    agentNameSetting = ""
    titleSetting = ""
    appIdentifierSetting = ""
    openrouterTitleSetting = ""
    openrouterCategoriesSetting = ""
    userAgentTemplate = ""

  teardown:
    removeFile(tmp)
    agentNameSetting = ""
    titleSetting = ""
    appIdentifierSetting = ""
    openrouterTitleSetting = ""
    openrouterCategoriesSetting = ""
    userAgentTemplate = ""

  test "$name defaults to 3code, $binary is the running binary":
    check expandTemplate("$name") == "3code"
    check expandTemplate("$binary") == binaryName()
    check expandTemplate("$title") == "3code"
    agentNameSetting = "mybot"
    check expandTemplate("$name|$title") == "mybot|mybot"
    titleSetting = "$name agent"
    check expandTemplate("$title") == "mybot agent"
    check modelUserAgent() == "mybot " & Version

  test "attribution headers carry the defaults":
    check openrouterAttributionHeaders() == @[
      ("HTTP-Referer", "https://3code.app"),
      ("X-OpenRouter-Title", "3code"),
      ("X-Title", "3code"),
      ("X-OpenRouter-Categories", "cli-agent")]

  test "openrouter-title follows title, then its own setting wins":
    agentNameSetting = "mybot"
    appIdentifierSetting = "https://$name.example"
    titleSetting = "$name agent"
    openrouterCategoriesSetting = "cli-agent,personal-agent"
    check openrouterAttributionHeaders() == @[
      ("HTTP-Referer", "https://mybot.example"),
      ("X-OpenRouter-Title", "mybot agent"),
      ("X-Title", "mybot agent"),
      ("X-OpenRouter-Categories", "cli-agent,personal-agent")]
    openrouterTitleSetting = "$title ($binary)"
    check openrouterAttributionHeaders()[1] ==
      ("X-OpenRouter-Title", "mybot agent (" & binaryName() & ")")

  test "categories accept any mix of commas and whitespace":
    for raw in ["cli-agent,cloud-agent", "cli-agent cloud-agent",
                "cli-agent, cloud-agent", "  cli-agent ,cloud-agent\t"]:
      openrouterCategoriesSetting = raw
      check openrouterAttributionHeaders()[3] ==
        ("X-OpenRouter-Categories", "cli-agent,cloud-agent")

  test "extraHeadersFor adds attribution only to openrouter profiles":
    appAttributionEnabled = true
    let orProfile =
      Profile(name: "openrouter.kimi", url: "https://openrouter.ai/api/v1")
    let other = Profile(name: "zai.glm", url: "https://api.z.ai/v1")
    check extraHeadersFor(orProfile).len == 4
    check extraHeadersFor(other).len == 0

  test "parseConfigFile reads the [agent-identity] block":
    writeFile(tmp, "[agent-identity]\nname = \"mybot\"\n" &
      "title = \"$name agent\"\n" &
      "identifier = \"https://$name.example\"\n" &
      "openrouter-title = \"$title\"\n" &
      "openrouter-categories = \"cli-agent cloud-agent\"\n" &
      "user-agent = \"$name $version\"\n")
    discard parseConfigFile(tmp)
    check agentNameSetting == "mybot"
    check titleSetting == "$name agent"
    check appIdentifierSetting == "https://$name.example"
    check openrouterTitleSetting == "$title"
    check openrouterCategoriesSetting == "cli-agent cloud-agent"
    check userAgentTemplate == "$name $version"

  test "unknown keys and sections stay rejected":
    writeFile(tmp, "[agent-identity]\napp-title = \"t\"\n")
    let (_, _, _, _, _, _) = parseConfigFile(tmp)
    check configWarnings(tmp, @[("agent-identity", "app-title", "t", 2)]).len == 1

  test "writeConfigFile persists [agent-identity] keys only when set":
    agentNameSetting = "mybot"
    appIdentifierSetting = "https://mybot.example"
    userAgentTemplate = "$name $version ($os)"
    writeConfigFile(tmp, "p.m", @[])
    let body = readFile(tmp)
    check body.find("[agent-identity]") >= 0
    check body.find("name = \"mybot\"") >= 0
    check body.find("identifier = \"https://mybot.example\"") >= 0
    check body.find("user-agent = \"$name $version ($os)\"") >= 0
    check body.find("title") < 0
    check body.find("openrouter-") < 0
    check body.find("binary") < 0
    check body.find("[settings]") >= 0
    check body.find("user_agent") < 0

suite "config: family name round-trip":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-family.ini"

  teardown:
    removeFile(tmp)

  proc familyOf(provs: seq[ProviderRec], name: string): string =
    for pr in provs:
      if pr.name == name: return pr.family
    "MISSING"

  test "parse stores family lowercase; empty stays unset":
    writeFile(tmp, """
[settings]
current = "custom.my-model"

[provider]
name = "custom"
url = "https://api.custom.example/v1"
key = "sk"
family = "Local-Coding"
models = "my-model"

[provider]
name = "zai"
url = "https://api.z.ai/v1"
key = "sk"
models = "glm-5.2"

[provider]
name = "baseten"
url = "https://inference.baseten.co/v1"
key = "sk"
family = "  Other  "
models = "zai-org/GLM-5.2"

[provider]
name = "oss"
url = "https://api.oss.example/v1"
key = "sk"
family = "GPT-OSS"
models = "gpt-oss-120b"

[provider]
name = "plain"
url = "https://api.plain.example/v1"
key = "sk"
family = "GLM"
models = "m"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check familyOf(providers, "custom") == "local-coding"
    check familyOf(providers, "zai") == ""
    check familyOf(providers, "baseten") == "other"
    check familyOf(providers, "oss") == "gpt-oss"
    check familyOf(providers, "plain") == "glm"
    # Stored spelling is what the prompt lookup and a later write use.
    let custom = buildProfile("custom.my-model", providers, "")
    check custom.family == "local-coding"
    let curated = buildProfile("zai.glm-5.2", providers, "")
    check curated.family == "glm"
    let overridden = buildProfile("baseten.zai-org/GLM-5.2", providers, "")
    check overridden.family == "other"

  test "serialize round-trips other, glm, and gpt-oss":
    writeFile(tmp, """
[provider]
name = "custom"
url = "https://api.custom.example/v1"
key = "sk"
family = "Local-Coding"
models = "my-model"

[provider]
name = "built"
url = "https://api.built.example/v1"
key = "sk"
family = "GLM"
models = "m"

[provider]
name = "otherp"
url = "https://api.other.example/v1"
key = "sk"
family = "Other"
models = "m"

[provider]
name = "oss"
url = "https://api.oss.example/v1"
key = "sk"
family = "GPT-OSS"
models = "gpt-oss-120b"

[provider]
name = "unset"
url = "https://api.unset.example/v1"
key = "sk"
models = "m"
""")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    writeConfigFile(tmp, "custom.my-model", providers)
    let raw = readFile(tmp)
    check "family = \"local-coding\"" in raw
    check "family = \"glm\"" in raw
    check "family = \"other\"" in raw
    check "family = \"gpt-oss\"" in raw
    check "family = \"Local-Coding\"" notin raw
    check "family = \"GLM\"" notin raw
    check "family = \"Other\"" notin raw
    check "family = \"GPT-OSS\"" notin raw
    var familyLines = 0
    for line in raw.splitLines:
      if line.startsWith("family = "): inc familyLines
    check familyLines == 4
    let (_, again, _, _, _, _) = parseConfigFile(tmp)
    check familyOf(again, "custom") == "local-coding"
    check familyOf(again, "built") == "glm"
    check familyOf(again, "otherp") == "other"
    check familyOf(again, "oss") == "gpt-oss"
    check familyOf(again, "unset") == ""

  test "parseConfigFile rejects an unsafe family with path:line":
    for bad in ["../secret", ".", "..", "/etc/passwd", "foo/bar",
                "./local-coding", "C:/Windows"]:
      writeFile(tmp, "[provider]\nname = \"x\"\nurl = \"https://x\"\nkey = \"k\"\n" &
        "family = \"" & bad & "\"\nmodels = \"m\"\n")
      var caught = ""
      try:
        discard parseConfigFile(tmp)
      except ValueError as e:
        caught = e.msg
      check caught.startsWith(tmp & ":")
      check (": bad value '" & bad & "' for 'family' in [provider] " &
        "(expected a single relative filename component like local-coding)") in caught

suite "config: family survives a provider switch":
  var
    savedXdg = ""
    hadXdg = false
    tempRoot = ""
    savedCurrent = ""
    savedProviders: seq[ProviderRec]
    savedBaseline = ""
    savedBaselineProviders: seq[ProviderRec]
    savedParams: seq[ParamsRec]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedBaseline = baselineCurrent
    savedBaselineProviders = baselineProviders
    savedParams = activeParams
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempRoot = getTempDir() / ("3code-test-famswitch-" & $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempRoot)
    createDir(configPath().parentDir)
    activeParams = @[]

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    baselineCurrent = savedBaseline
    baselineProviders = savedBaselineProviders
    activeParams = savedParams
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempRoot)
    except OSError: discard

  proc familyOf(provs: seq[ProviderRec], name: string): string =
    for pr in provs:
      if pr.name == name: return pr.family
    "MISSING"

  test ":provider switch keeps each family and the profile follows":
    # Mixed case on disk; parse stores lowercase. A switch rewrites the
    # config, and both the file and the live profile must use that spelling.
    writeFile(configPath(), """
[settings]
current = "zai.glm-5.2"

[provider]
name = "zai"
url = "https://api.z.ai/v1"
key = "k"
family = "Other"
models = "glm-5.2"

[provider]
name = "baseten"
url = "https://inference.baseten.co/v1"
key = "k"
family = "Local-Coding"
models = "zai-org/GLM-5.2"

[provider]
name = "openrouter"
url = "https://openrouter.ai/api/v1"
key = "k"
family = "GPT-OSS"
models = "z-ai/glm-5.2"

[provider]
name = "together"
url = "https://api.together.xyz/v1"
key = "k"
family = "GLM"
models = "zai-org/GLM-5.2"

[provider]
name = "novita"
url = "https://api.novita.ai/v1"
key = "k"
models = "zai-org/glm-5.2"
""")
    let (current, providers, _, _, _, _) = parseConfigFile(configPath())
    activeProviders = providers
    activeCurrent = current
    baselineCurrent = current
    baselineProviders = providers
    check familyOf(activeProviders, "zai") == "other"
    check familyOf(activeProviders, "baseten") == "local-coding"
    check familyOf(activeProviders, "openrouter") == "gpt-oss"
    check familyOf(activeProviders, "together") == "glm"
    check familyOf(activeProviders, "novita") == ""

    var messages = %*[]
    var session = Session()
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var editor: LineEditor
    check prof.family == "other"

    proc run(cmd: string): CommandResult =
      handleCommandResult(cmd, messages, session, prof, editor)

    discard run(":provider baseten")
    check prof.family == "local-coding"
    discard run(":provider openrouter")
    check prof.family == "gpt-oss"
    discard run(":provider together")
    check prof.family == "glm"
    discard run(":provider novita")
    # No override: curated family, and the blank stays unset.
    check prof.family == "glm"
    check familyOf(activeProviders, "novita") == ""
    discard run(":provider zai")
    check prof.family == "other"

    let raw = readFile(configPath())
    check "family = \"other\"" in raw
    check "family = \"glm\"" in raw
    check "family = \"gpt-oss\"" in raw
    check "family = \"local-coding\"" in raw
    check "family = \"Other\"" notin raw
    check "family = \"GLM\"" notin raw
    check "family = \"GPT-OSS\"" notin raw
    check "family = \"Local-Coding\"" notin raw
    var familyLines = 0
    for line in raw.splitLines:
      if line.startsWith("family = "): inc familyLines
    check familyLines == 4
    let (_, again, _, _, _, _) = parseConfigFile(configPath())
    check familyOf(again, "zai") == "other"
    check familyOf(again, "baseten") == "local-coding"
    check familyOf(again, "openrouter") == "gpt-oss"
    check familyOf(again, "together") == "glm"
    check familyOf(again, "novita") == ""

suite "config: network-quiet-timeout":
  var tmp = ""

  setup:
    tmp = getTempDir() / "3code-test-quiettimeout.ini"
    networkQuietTimeoutSetting = -1

  teardown:
    removeFile(tmp)
    networkQuietTimeoutSetting = -1

  test "unset streaming default is 300s and is not QuietTooLongMs":
    check networkQuietTimeoutSetting == -1
    check DefaultStreamQuietMs == 300_000
    check QuietTooLongMs == 45_000
    check effectiveStreamQuietMs() == DefaultStreamQuietMs
    check effectiveStreamQuietMs() != QuietTooLongMs
    check not streamSilenceExpired(300_000 - 1)
    check streamSilenceExpired(300_000)
    # Non-streaming unset stays the existing ceiling, including a test shrink.
    check effectiveNonStreamQuietMs() == NonStreamTooLongMs
    # Streaming request path (StallClock, quietWatchLoop, streaming
    # networkQuietMsg callers) reads the effective allowance. The
    # historical constructor is unchanged, so not every QuietTooLongMs
    # read silently became 45s or 300s.
    # No-arg networkQuietMsg names the streaming allowance (300s), not the
    # historical 45s const. An explicit millisecond argument still formats
    # that budget, so the two caps stay nameable.
    check streamNetworkQuietMsg() == "network quiet for 300s"
    check networkQuietMsg() == "network quiet for 300s"
    check networkQuietMsg(QuietTooLongMs) == "network quiet for " &
      $(QuietTooLongMs div 1000) & "s"
    check nonStreamNetworkQuietMsg() == "network quiet for " &
      $(NonStreamTooLongMs div 1000) & "s"
    check not nonStreamSilenceExpired(NonStreamTooLongMs - 1)
    check nonStreamSilenceExpired(NonStreamTooLongMs)

  test "parse hyphen and underscore spellings":
    writeFile(tmp, "[settings]\nnetwork-quiet-timeout = 120\n")
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 120
    check effectiveStreamQuietMs() == 120_000
    check effectiveNonStreamQuietMs() == 120_000
    check not streamSilenceExpired(119_999)
    check streamSilenceExpired(120_000)
    check streamNetworkQuietMsg() == "network quiet for 120s"
    writeFile(tmp, "[settings]\nnetwork_quiet_timeout = 90\n")
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 90
    check canonicalSettingsKey("network_quiet_timeout") == "network-quiet-timeout"
    check canonicalSettingsKey("network-quiet-timeout") == "network-quiet-timeout"

  test "quoted value parses":
    writeFile(tmp, "[settings]\nnetwork-quiet-timeout = \"300\"\n")
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 300

  test "configured value wins over the compile-time defines":
    networkQuietTimeoutSetting = 10
    check effectiveStreamQuietMs() == 10_000
    check effectiveStreamQuietMs() != DefaultStreamQuietMs
    check effectiveStreamQuietMs() != QuietTooLongMs
    check effectiveNonStreamQuietMs() == 10_000
    check effectiveNonStreamQuietMs() != NonStreamTooLongMs
    check streamNetworkQuietMsg() == "network quiet for 10s"
    check networkQuietMsg() == "network quiet for 10s"
    check nonStreamNetworkQuietMsg() == "network quiet for 10s"
    check networkQuietMsg() != networkQuietMsg(QuietTooLongMs)
    check nonStreamNetworkQuietMsg() != networkQuietMsg(NonStreamTooLongMs)

  test "7200 allows 90 minutes and expires at the allowance":
    writeFile(tmp, "[settings]\nnetwork-quiet-timeout = 7200\n")
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 7200
    let ninetyMinMs = 90 * 60 * 1000
    check effectiveStreamQuietMs() == 7_200_000
    check effectiveNonStreamQuietMs() == 7_200_000
    check not streamSilenceExpired(ninetyMinMs)
    check not streamSilenceExpired(7_200_000 - 1)
    check streamSilenceExpired(7_200_000)
    check streamSilenceExpired(7_200_000 + 1)
    check streamNetworkQuietMsg() == "network quiet for 7200s"
    check nonStreamNetworkQuietMsg() == "network quiet for 7200s"
    check not nonStreamSilenceExpired(ninetyMinMs)
    check not nonStreamSilenceExpired(7_200_000 - 1)
    check nonStreamSilenceExpired(7_200_000)
    check nonStreamSilenceExpired(7_200_000 + 1)

  test "0 is unlimited on both paths and round-trips":
    networkQuietTimeoutSetting = 0
    check effectiveStreamQuietMs() == 0
    check effectiveNonStreamQuietMs() == 0
    check not streamSilenceExpired(90 * 60 * 1000)
    check not streamSilenceExpired(1_000_000_000)
    check not nonStreamSilenceExpired(90 * 60 * 1000)
    check not nonStreamSilenceExpired(1_000_000_000)
    writeConfigFile(tmp, "", @[])
    check "\nnetwork-quiet-timeout = 0\n" in readFile(tmp)
    check "network_quiet_timeout" notin readFile(tmp)
    networkQuietTimeoutSetting = 7200
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 0
    check not streamSilenceExpired(1_000_000_000)

  test "writer omits the key when unset, even if disk had 0":
    networkQuietTimeoutSetting = 0
    writeConfigFile(tmp, "", @[])
    check "network-quiet-timeout = 0" in readFile(tmp)
    networkQuietTimeoutSetting = -1
    writeConfigFile(tmp, "", @[])
    let body = readFile(tmp)
    check "network-quiet-timeout" notin body
    check "network_quiet_timeout" notin body

  test "positive value round-trips and alias normalizes to the hyphen key":
    writeFile(tmp, "[settings]\nnetwork_quiet_timeout = 7200\n")
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 7200
    writeConfigFile(tmp, "", @[])
    let body = readFile(tmp)
    check "\nnetwork-quiet-timeout = 7200\n" in body
    check "network_quiet_timeout" notin body
    networkQuietTimeoutSetting = -1
    discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 7200
    check streamSilenceExpired(7_200_000)

  test "applySettingsValue stores 0 and discards rejects":
    networkQuietTimeoutSetting = 5
    applySettingsValue("network-quiet-timeout", "-1")
    check networkQuietTimeoutSetting == 5
    applySettingsValue("network-quiet-timeout", "1.5")
    check networkQuietTimeoutSetting == 5
    applySettingsValue("network-quiet-timeout", "nope")
    check networkQuietTimeoutSetting == 5
    let overflow = $(high(int) div 1000 + 1)
    applySettingsValue("network_quiet_timeout", overflow)
    check networkQuietTimeoutSetting == 5
    applySettingsValue("network_quiet_timeout", "0")
    check networkQuietTimeoutSetting == 0
    check not streamSilenceExpired(60_000)

  test "parse does not store a rejected value":
    networkQuietTimeoutSetting = 42
    writeFile(tmp, "[settings]\nnetwork-quiet-timeout = -1\n")
    expect ValueError:
      discard parseConfigFile(tmp)
    check networkQuietTimeoutSetting == 42
