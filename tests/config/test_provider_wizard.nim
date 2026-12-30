import std/[algorithm, atomics, json, os, sequtils, strutils, times, unittest]
import threecode/[api, auth_openai, config, minline, prompts, types, ui]
import threecode/dirsettings
import store_isolation

proc stripAnsiCsi(line: string): string =
  var i = 0
  while i < line.len:
    if line[i] == '\e' and i + 1 < line.len and line[i + 1] == '[':
      i += 2
      while i < line.len and line[i] notin {'@'..'~'}:
        inc i
      if i < line.len:
        inc i
    else:
      result.add line[i]
      inc i

proc nvidiaModels(): seq[string] =
  @[
    "z-ai/glm-5.2",
    "z-ai/glm-5.3-flash",
    "openai/gpt-oss-120b",
    "openai/gpt-oss-20b",
    "minimaxai/minimax-m2.5",
    "minimaxai/minimax-m2.7",
  ]

suite "provider wizard configuration":
  var
    savedCurrent: string
    savedProviders: seq[ProviderRec]
    savedExperimental: bool
    savedParams: seq[ParamsRec]
    savedContextHook: LocalContextWindowHook
    savedDirStore: string
    savedXdg: string
    hadXdg: bool
    tempConfig: string
    inputs: seq[string]
    prompts: seq[string]
    verifiedModels: seq[string]
    logins: seq[string]

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedExperimental = experimentalEnabled
    savedParams = activeParams
    savedContextHook = localContextWindowHook
    savedDirStore = isolateDirStore()
    localContextWindowHook = proc(url, key, model: string): int = 0
    activeParams = @[]
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempConfig = getTempDir() / ("3code-provider-wizard-" &
      $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempConfig)
    activeCurrent = ""
    activeProviders = @[]
    experimentalEnabled = false
    inputs = @[]
    prompts = @[]
    verifiedModels = @[]
    logins = @[]
    wizardReadLineHook = proc(prompt: string, hidden, noHistory: bool): string =
      prompts.add prompt
      if inputs.len == 0:
        raise newException(AssertionDefect, "missing wizard input for " & prompt)
      result = inputs[0]
      inputs.delete(0)
    verifyProfileHook = proc(p: Profile): (bool, string) =
      check prompts.anyIt(it.startsWith("  models ["))
      verifiedModels.add p.model
      (true, "")
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (nvidiaModels(), "")
    wizardOauthLoginHook = proc(entry: string): string =
      logins.add entry
      "oauth"

  teardown:
    wizardReadLineHook = nil
    wizardVerifyCancelHook = nil
    verifyProfileHook = nil
    fetchModelsHook = nil
    wizardOauthLoginHook = nil
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    experimentalEnabled = savedExperimental
    activeParams = savedParams
    localContextWindowHook = savedContextHook
    restoreDirStore(savedDirStore)
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempConfig / "3code")
    except OSError: discard
    try: removeDir(tempConfig)
    except OSError: discard

  test "initial bootstrap saves without a verification ping":
    inputs = @["nvapi-initial", "glm-5.3-flash"]
    var editor: LineEditor

    let prof = bootstrapProvider(editor)

    check prof.name == "nvidia.z-ai/glm-5.3-flash"
    check activeProviders.len == 1
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check verifiedModels.len == 0

  test "additional add prompts for model before verifying detected provider":
    activeProviders = @[
      ProviderRec(name: "groq", url: "https://api.groq.com/openai/v1",
                  key: "gsk-existing", models: @["openai/gpt-oss-20b"])
    ]
    activeCurrent = "groq.openai/gpt-oss-20b"
    inputs = @["nvapi-add", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 2
    check activeProviders[1].name == "nvidia"
    check activeProviders[1].models == @["z-ai/glm-5.3-flash"]
    check activeCurrent == "groq.openai/gpt-oss-20b"
    check verifiedModels.len == 0

  test "add accepts provider name then api key":
    inputs = @["nvidia", "nvapi-named", "glm-5.3-flash"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "nvidia"
    check activeProviders[0].key == "nvapi-named"
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check prompts.anyIt(it.startsWith("  provider or api key:"))
    check prompts.anyIt(it.startsWith("  api key"))

  test "add platte asks for the username and builds the url":
    # platte's endpoint is per-user: https://<username>.on.platte.ai/api/v1
    inputs = @["platte", "capocasa", "platte-pat", "glm-5.3"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "platte"
    check activeProviders[0].url == "https://capocasa.on.platte.ai/api/v1"
    check activeProviders[0].key == "platte-pat"
    check activeProviders[0].models == @["z-ai/glm-5.3"]
    check prompts.anyIt(it.startsWith("  username"))
    check verifiedModels.len == 0

  test "add bedrock asks for the region and builds the runtime url":
    # bedrock's endpoint is region-shaped and keys are minted per region
    inputs = @["bedrock", "berlin-1", "eu-north-1", "bedrock-api-key-x", "ergo-1.0"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "bedrock"
    check activeProviders[0].url ==
      "https://bedrock-runtime.eu-north-1.amazonaws.com/openai/v1"
    check activeProviders[0].key == "bedrock-api-key-x"
    check prompts.anyIt(it.startsWith("  region"))
    # a second region input was consumed: berlin-1 was rejected and the
    # retry answered eu-north-1, so the built url carries the real region
    check verifiedModels.len == 0

  test "add rejects duplicate provider name":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-existing", models: @["openai/gpt-oss-120b"])
    ]
    activeCurrent = "nvidia.openai/gpt-oss-120b"
    inputs = @["nvapi-add", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "nvidia"
    check activeCurrent == "nvidia.openai/gpt-oss-120b"

  test "edit fetches chatgpt models from the codex backend":
    # The chatgpt OAuth token 403s on api.openai.com/v1/models
    # (api.model.read); the wizard must list via the Codex backend hook.
    # Regular mode never calls /models (curated list only), so this runs
    # under --experimental where the endpoint is consulted.
    experimentalEnabled = true
    activeProviders = @[
      ProviderRec(name: "chatgpt", url: "https://api.openai.com/v1",
                  auth: "oauth", models: @["gpt-5.4"])
    ]
    activeCurrent = "chatgpt.gpt-5.4"
    var fetchedUrls: seq[string]
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      fetchedUrls.add url
      if url == auth_openai.CodexApiUrl:
        (@["gpt-5.4", "gpt-5.5"], "")
      else:
        (@[], "HTTP 403")
    # No api-key prompt for the oauth twin: one input per remaining
    # field (name, url, re-login, models).
    inputs = @["", "", "", "gpt-5.5"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit chatgpt", messages, session, prof,
                          editor)

    check fetchedUrls == @[auth_openai.CodexApiUrl]
    check activeProviders[0].models == @["gpt-5.5"]
    check verifiedModels == @["gpt-5.5"]
    check not prompts.anyIt("api key" in it)
    check logins.len == 0

  test "edit of an oauth provider offers no api key field":
    # supergrok logs in with a token from the auth store; an api-key
    # prompt would either persist dead weight or confuse the re-login
    # story. The edit flow offers the optional re-login instead (kept
    # here: enter) and must never launch a login on its own.
    activeProviders = @[
      ProviderRec(name: "supergrok", url: "https://api.x.ai/v1",
                  auth: "oauth", models: @["grok-4.6"])
    ]
    activeCurrent = "supergrok.grok-4.6"
    inputs = @["", "", "grok-4.7"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit supergrok", messages, session,
                          prof, editor)

    check activeProviders[0].key == ""
    check activeProviders[0].auth == "oauth"
    check activeProviders[0].models == @["grok-4.7"]
    check activeCurrent == "supergrok.grok-4.7"
    check not prompts.anyIt("api key" in it)
    check prompts.anyIt("re-login" in it)
    check logins.len == 0

  test "edit re-login y runs the twin's browser login":
    # The re-login field is the oauth twin's renewal path: y runs the
    # browser flow (the hook here), which replaces the stored token;
    # the entry keeps auth=oauth and an empty key.
    activeProviders = @[
      ProviderRec(name: "supergrok", url: "https://api.x.ai/v1",
                  auth: "oauth", models: @["grok-4.6"])
    ]
    activeCurrent = "supergrok.grok-4.6"
    inputs = @["", "y", "grok-4.7"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit supergrok", messages, session,
                          prof, editor)

    check logins == @["supergrok"]
    check activeProviders[0].auth == "oauth"
    check activeProviders[0].key == ""
    check activeProviders[0].models == @["grok-4.7"]

  test "update of an oauth provider asks models only, no re-login":
    # :provider update is the models-only corner; the re-login lives in
    # edit. A stale token must point at :provider edit, so update must
    # never run (or offer) a login.
    activeProviders = @[
      ProviderRec(name: "supergrok", url: "https://api.x.ai/v1",
                  auth: "oauth", models: @["grok-4.6"])
    ]
    activeCurrent = "supergrok.grok-4.6"
    inputs = @["grok-4.7"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update supergrok", messages, session,
                          prof, editor)

    check activeProviders[0].models == @["grok-4.7"]
    check activeProviders[0].auth == "oauth"
    check not prompts.anyIt("re-login" in it)
    check logins.len == 0

  test "edit still prompts for the api key on key providers":
    # The oauth skip must not leak into ordinary api-key providers.
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["", "", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit nvidia", messages, session, prof,
                          editor)

    check prompts.anyIt("api key" in it)
    check activeProviders[0].key == "nvapi-old"
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]

  test "edit prompts for model before verifying updated provider":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["", "", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit nvidia", messages, session, prof,
                          editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check activeCurrent == "nvidia.z-ai/glm-5.3-flash"
    check verifiedModels.len == 0

  test "add prefers known-good id over listed-but-unserved variant":
    # kimicode's /models listed kimi-k3 and kimi-k3-256k, but the
    # endpoint only serves `k3`; the -256k id passed the verification
    # ping and 401'd on the first real turn. The wizard rewrites the
    # listed variant to the known-good id before saving.
    experimentalEnabled = true
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["kimi-k3", "kimi-k3-256k"], "")
    inputs = @["", "sk-kimi", "kimi-k3-256k"]
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (true, "")
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add kimicode", messages, session, prof,
                          editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["k3"]
    check verifiedModels == @["k3"]

  test "add verifies every entered model and keeps only the ones that pass":
    # Experimental mode still verifies; a failed model is a warning, not
    # a blocker: the provider is saved with the models that verified.
    experimentalEnabled = true
    inputs = @["nvapi-add", "gpt-oss-120b gpt-oss-20b"]
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      if p.model == "openai/gpt-oss-20b": (false, "HTTP 404")
      else: (true, "")
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["openai/gpt-oss-120b"]
    check verifiedModels == @["openai/gpt-oss-120b", "openai/gpt-oss-20b"]

  test "add re-prompts when every model fails verification":
    experimentalEnabled = true
    inputs = @["nvapi-add", "gpt-oss-120b", "", "gpt-oss-120b"]
    var attempts = 0
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      inc attempts
      if attempts == 1: (false, "HTTP 401")
      else: (true, "")
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check attempts == 2

  test "edit verifies every entered model and keeps only the ones that pass":
    experimentalEnabled = true
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["", "", "", "gpt-oss-120b gpt-oss-20b"]
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      if p.model == "openai/gpt-oss-20b": (false, "HTTP 404")
      else: (true, "")
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit nvidia", messages, session, prof,
                          editor)

    check activeProviders[0].models == @["openai/gpt-oss-120b"]
    check activeCurrent == "nvidia.openai/gpt-oss-120b"

  test "update replaces the models and keeps key, url, and name":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nvidia", messages, session, prof,
                          editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "nvidia"
    check activeProviders[0].url == "https://integrate.api.nvidia.com/v1"
    check activeProviders[0].key == "nvapi-old"
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    # The dropped live model (glm-5.2) falls back to the new first model.
    check activeCurrent == "nvidia.z-ai/glm-5.3-flash"
    check prof.model == "z-ai/glm-5.3-flash"
    # Models-only: no name, url, or api key prompt may appear.
    check prompts.len == 1
    check prompts[0].startsWith("  models [")
    check verifiedModels.len == 0

  test "update keeps the current models on enter":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["poolside/laguna-xs-2.1",
                                              "z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    inputs = @[""]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nvidia", messages, session, prof,
                          editor)

    check activeProviders[0].models == @["poolside/laguna-xs-2.1", "z-ai/glm-5.3-flash"]
    check activeCurrent == "nvidia.z-ai/glm-5.3-flash"

  test "update leaves the active provider alone when targeting another":
    activeProviders = @[
      ProviderRec(name: "groq", url: "https://api.groq.com/openai/v1",
                  key: "gsk-live", models: @["openai/gpt-oss-120b"]),
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "groq.openai/gpt-oss-120b"
    inputs = @["glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nvidia", messages, session, prof,
                          editor)

    check activeProviders[1].models == @["z-ai/glm-5.3-flash"]
    check activeProviders[0].models == @["openai/gpt-oss-120b"]
    check activeCurrent == "groq.openai/gpt-oss-120b"
    check prof.model == "openai/gpt-oss-120b"

  test "update re-prompts on an unknown known-good model":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["no-such-model", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nvidia", messages, session, prof,
                          editor)

    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check prompts.len == 2
    check prompts[1].startsWith("  models [")

  test "update fetches and verifies under experimental":
    experimentalEnabled = true
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    var fetchedKeys: seq[string]
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      fetchedKeys.add key
      (nvidiaModels(), "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (true, "")
    inputs = @["glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nvidia", messages, session, prof,
                          editor)

    check fetchedKeys == @["nvapi-old"]
    check activeProviders[0].key == "nvapi-old"
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check verifiedModels == @["z-ai/glm-5.3-flash"]

  test "update on an unknown provider errors without prompting":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider update nope", messages, session, prof,
                          editor)

    check prompts.len == 0
    check activeProviders[0].models == @["z-ai/glm-5.2"]

  test "new lists models missing from the config":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new nvidia", messages, session,
                                   prof, editor).body

    check body.contains("nvidia  3 new")
    check body.contains("laguna-xs-2.1")
    check verifiedModels.len == 0
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]

  test "new covers every configured provider":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"]),
      ProviderRec(name: "openai", url: "https://api.openai.com/v1",
                  key: "sk-old", models: @["gpt-oss-120b", "gpt-oss-20b"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new", messages, session,
                                   prof, editor).body

    check body.contains("nvidia  3 new")
    let iOpenai = body.find("openai")
    check iOpenai >= 0
    check body[iOpenai .. ^1].contains("new")

  test "new says no new models when the config is complete":
    activeProviders = @[
      ProviderRec(name: "openai", url: "https://api.openai.com/v1",
                  key: "sk-old", models: @["gpt-oss-120b", "gpt-oss-20b"])
    ]
    # o1/o1-mini and the rest of openai's curated list would make this
    # fragile; use every curated id the registry actually carries.
    let curated = curatedFor("openai")
    activeProviders[0].models = curated
    activeCurrent = "openai." & curated[0]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new openai", messages, session,
                                   prof, editor).body

    check body.contains("no new models")

  test "new on an unknown provider errors":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new nope", messages, session,
                                   prof, editor).body

    check body.contains("unknown provider: nope")

  test "pull appends every new model":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider pull nvidia", messages, session, prof,
                          editor)

    check activeProviders[0].models.len == curatedFor("nvidia").len
    check activeProviders[0].models[0] == "z-ai/glm-5.3-flash"
    check "poolside/laguna-xs-2.1" in activeProviders[0].models
    check activeProviders[0].key == "nvapi-old"
    check activeCurrent == "nvidia.z-ai/glm-5.3-flash"
    check verifiedModels.len == 0

  test "pull bare covers every configured provider":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"]),
      ProviderRec(name: "openai", url: "https://api.openai.com/v1",
                  key: "sk-old", models: @["gpt-5"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider pull", messages, session, prof,
                          editor)

    check activeProviders[0].models.len == curatedFor("nvidia").len
    check activeProviders[1].models.len == curatedFor("openai").len
    check activeProviders[1].models[0] == "gpt-5"
    check activeCurrent == "nvidia.z-ai/glm-5.3-flash"

  test "pull with named models adds just those":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider pull nvidia laguna-xs-2.1 nemotron-3.5-lightning-30b-a3b",
                          messages, session, prof, editor)

    check activeProviders[0].models ==
      @["z-ai/glm-5.3-flash", "poolside/laguna-xs-2.1",
        "nvidia/nemotron-3.5-lightning-30b-a3b"]

  test "pull skips named models already stored":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider pull nvidia glm-5.3-flash laguna-xs-2.1",
                          messages, session, prof, editor)

    check activeProviders[0].models == @["z-ai/glm-5.3-flash", "poolside/laguna-xs-2.1"]

  test "pull rejects unknown models in regular mode":
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider pull nvidia no-such-model",
                                   messages, session, prof, editor).body

    check body.contains("unknown known-good model: no-such-model")
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]

  test "new and pull diff against the fetched endpoint under experimental":
    experimentalEnabled = true
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["z-ai/glm-5.3", "z-ai/glm-6", "madeup/new-model"], "")
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.3"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new nvidia", messages, session,
                                   prof, editor).body
    check body.contains("2 new")
    check body.contains("glm6")
    check body.contains("new-model")

    verifyProfileHook = proc(p: Profile): (bool, string) =
      if p.model == "madeup/new-model": (false, "HTTP 404")
      else: (true, "")
    discard handleCommand(":provider pull nvidia", messages, session, prof,
                          editor)

    # Only the verified addition lands; the stored model keeps its place.
    check activeProviders[0].models == @["z-ai/glm-5.3", "z-ai/glm-6"]
    check activeProviders[0].key == "nvapi-old"

  test "verification cancel hook aborts the add":
    experimentalEnabled = true
    inputs = @["nvapi-add", "gpt-oss-120b"]
    # The verify hook blocks until the cancel flag is set: without that,
    # an instant-verify worker can finish before the cancel hook's first
    # jobDone() poll under load, and `check not jobDone()` races the
    # scheduler instead of testing the cancel path.
    type Flag = object
      f: Atomic[bool]
    let cancelledFlag = cast[ptr Flag](allocShared0(sizeof(Flag)))
    defer: deallocShared(cancelledFlag)
    wizardVerifyCancelHook = proc(jobDone: proc(): bool {.closure.};
                                  cancelJob: proc() {.closure.}): bool =
      check not jobDone()
      cancelJob()
      {.cast(gcsafe).}:
        cancelledFlag.f.store(true, moRelease)
      true
    verifyProfileHook = proc(p: Profile): (bool, string) =
      {.cast(gcsafe).}:
        while not cancelledFlag.f.load(moAcquire):
          sleep 1
      (true, "")
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 0

  test "verification workers run in parallel":
    # Overlap is proven by rendezvous, not by a wall-clock bound: each
    # worker blocks until BOTH workers are inside verifyProfileHook.
    # Sequential execution deadlocks worker 1 waiting for worker 2, which
    # fails the run loudly (a stuck thread plus an eventual suite timeout)
    # instead of racing a `elapsed < 700` check under parallel-suite load.
    # Uses the threaded path (cancel hook installed) since that is where
    # parallelism matters.
    experimentalEnabled = true
    inputs = @["nvapi-add", "gpt-oss-120b gpt-oss-20b"]
    type Rendezvous = object
      entered: Atomic[int]
      bothIn: Atomic[bool]
    let rdv = cast[ptr Rendezvous](allocShared0(sizeof(Rendezvous)))
    defer: deallocShared(rdv)
    wizardVerifyCancelHook = proc(jobDone: proc(): bool {.closure.};
                                  cancelJob: proc() {.closure.}): bool =
      while not jobDone(): sleep 5
      false
    verifyProfileHook = proc(p: Profile): (bool, string) =
      {.cast(gcsafe).}:
        discard rdv.entered.fetchAdd(1, moAcquireRelease)
        while not rdv.bothIn.load(moAcquire):
          if rdv.entered.load(moAcquire) >= 2: break
          sleep 1
        rdv.bothIn.store(true, moRelease)
      (true, "")
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["openai/gpt-oss-120b",
                                         "openai/gpt-oss-20b"]
    check rdv.bothIn.load(moAcquire)

  test "add wizard lists models sorted by family":
    activeProviders = @[
      ProviderRec(name: "groq", url: "https://api.groq.com/openai/v1",
                  key: "gsk-existing", models: @["openai/gpt-oss-20b"])
    ]
    activeCurrent = "groq.openai/gpt-oss-20b"
    inputs = @["nvapi-add", "gpt-oss-120b"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

  # These two tests capture wizard stdout to a temp file by reassigning
  # the `stdout` global var. On Windows MinGW, `stdout` is a macro
  # (`(&__iob_func()[1])`), so the generated C assignment `stdout = f`
  # fails to compile with `error: lvalue required as left operand of
  # assignment`. The other 7 subtests in this file don't use stdout
  # capture and run unchanged on Windows. See docs/windows-testing.md.
  when not defined(windows):
    test "add wizard lists models sorted alphabetically":
      activeProviders = @[
        ProviderRec(name: "groq", url: "https://api.groq.com/openai/v1",
                    key: "gsk-existing", models: @["openai/gpt-oss-20b"])
      ]
      activeCurrent = "groq.openai/gpt-oss-20b"
      experimentalEnabled = true
      inputs = @["nvapi-add", "gpt-oss-120b"]
      var editor: LineEditor
      var prof = buildProfile(activeCurrent, activeProviders, "")
      var messages = newJArray()
      var session = Session()

      # Capture stdout to verify model listing order. The wizard writes
      # directly to stdout via hintLn, so we swap the `stdout` var for a
      # temp file around the call. The earlier posix.dup/dup2 trick
      # only redirected the OS fd, which the C runtime ignores on Windows
      # (it writes to the buffered FILE*'s own HANDLE, not fd 1).
      let capturePath = getTempDir() / ("wizard_add_capture_" & $getCurrentProcessId() & ".txt")
      let savedStdout = stdout
      let captureFile = open(capturePath, fmWrite)
      stdout = captureFile
      try:
        discard handleCommand(":provider add", messages, session, prof, editor)
      finally:
        flushFile(stdout)
        stdout = savedStdout
        close(captureFile)
      let capturedOutput = readFile(capturePath)
      try: removeFile(capturePath) except OSError: discard

      # The models should be listed in sorted order.
      # The nvidiaModels() stub returns them jumbled; the wizard must sort.
      # Extract the short model names in the order they appear in the output.
      var listedModels: seq[string]
      for line in capturedOutput.splitLines:
        let stripped = stripAnsiCsi(line.strip)
        # Model lines start with "    " (4 spaces) and contain a model name
        if stripped.len > 4 and stripped[0..3] == "    " and
           stripped[4..^1].shortModel() != "" and
           stripped[4..^1] != "5 available" and
           stripped[4..^1] != "verifying..." and
           stripped[4..^1] != "ok" and
           stripped[4..^1] != "added nvidia" and
           stripped[4..^1] != "detected: nvidia -> https://integrate.api.nvidia.com/v1":
          listedModels.add stripped[4..^1].shortModel()
      check listedModels == @["glm-5.3-flash", "glm-5.2", "gpt-oss-20b",
                             "gpt-oss-120b", "minimax-m2.7", "minimax-m2.5"]

  test "wizard inputs are not added to history":
    # Bug 2: wizard inputs must not pollute history. readRequired/readOptional
    # default to noHistory = true, so the wizard's readLine calls must pass
    # noHistory = true. We verify by checking the hook receives noHistory = true.
    var historyFlags: seq[bool]
    wizardReadLineHook = proc(prompt: string, hidden, noHistory: bool): string =
      historyFlags.add noHistory
      if inputs.len == 0:
        raise newException(AssertionDefect, "missing wizard input for " & prompt)
      result = inputs[0]
      inputs.delete(0)
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-existing", models: @["openai/gpt-oss-120b"])
    ]
    activeCurrent = "nvidia.openai/gpt-oss-120b"
    inputs = @["nvapi-add", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    # Every wizard input must have been called with noHistory = true
    check historyFlags.len > 0
    for flag in historyFlags:
      check flag == true

  test "wizard model prompt has tab completion":
    # Bug 3: tab completion must be available for model entry. The wizard
    # sets editor.completionCallback to return available models. We verify
    # the callback is set during the wizard and returns model names.
    # Use a fresh provider (groq) so the wizard doesn't return early.
    var callbackWasSet = false
    var capturedModels: seq[string]
    activeProviders = @[
      ProviderRec(name: "groq", url: "https://api.groq.com/openai/v1",
                  key: "gsk-existing", models: @["openai/gpt-oss-20b"])
    ]
    activeCurrent = "groq.openai/gpt-oss-20b"
    experimentalEnabled = true
    inputs = @["nvapi-add", "gpt-oss-120b"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    # Wrap the wizardReadLineHook to capture editor state
    wizardReadLineHook = proc(prompt: string, hidden, noHistory: bool): string =
      prompts.add prompt
      # Capture the callback whenever it's set (non-nil)
      if editor.completionCallback != nil:
        callbackWasSet = true
        capturedModels = editor.completionCallback(editor)
      if inputs.len == 0:
        raise newException(AssertionDefect, "missing wizard input for " & prompt)
      result = inputs[0]
      inputs.delete(0)

    discard handleCommand(":provider add", messages, session, prof, editor)

    # The completion callback must have been set during the wizard
    check callbackWasSet
    # The callback should return model names
    check capturedModels.len > 0
    check "gpt-oss-120b" in capturedModels

  when not defined(windows):
    test "edit wizard lists curated models, no /models fetch":
      activeProviders = @[
        ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                    key: "nvapi-old", models: @["z-ai/glm-5.2"])
      ]
      activeCurrent = "nvidia.z-ai/glm-5.2"
      inputs = @["", "", "glm-5.3-flash"]
      var fetchCount = 0
      fetchModelsHook = proc(url, key: string): (seq[string], string) =
        inc fetchCount
        (nvidiaModels(), "")
      var editor: LineEditor
      var prof = buildProfile(activeCurrent, activeProviders, "")
      var messages = newJArray()
      var session = Session()

      # Capture stdout to verify model listing order. See the add-wizard
      # test above for why we swap the `stdout` var.
      let capturePath = getTempDir() / ("wizard_edit_capture_" & $getCurrentProcessId() & ".txt")
      let savedStdout = stdout
      let captureFile = open(capturePath, fmWrite)
      stdout = captureFile
      try:
        discard handleCommand(":provider edit nvidia", messages, session, prof,
                              editor)
      finally:
        flushFile(stdout)
        stdout = savedStdout
        close(captureFile)
      let capturedOutput = readFile(capturePath)
      try: removeFile(capturePath) except OSError: discard

      # Regular mode lists the curated known-good models (family order, see
      # sortModelsForDisplay), not the endpoint's /models payload.
      var listedModels: seq[string]
      for line in capturedOutput.splitLines:
        let stripped = stripAnsiCsi(line.strip)
        # Model lines start with "    " (4 spaces) and contain a model name
        if stripped.len > 4 and stripped[0..3] == "    " and
           stripped[4..^1].shortModel() != "" and
           stripped[4..^1] != "8 available" and
           stripped[4..^1] != "verifying..." and
           stripped[4..^1] != "ok" and
           stripped[4..^1] != "updated nvidia" and
           stripped[4..^1] != "editing 'nvidia' (enter to keep, ctrl+c to abort)":
          listedModels.add stripped[4..^1].shortModel()
      check listedModels == sortModelsForDisplay("nvidia",
                                                curatedFor("nvidia")).mapIt(shortModel(it))
      check fetchCount == 0

    test "edit wizard experimental: full /models endpoint output is offered":
      # In experimental mode the wizard fetches /models and offers the
      # full endpoint output, including ids not in the known-good
      # registry (minimax-m2.5/m2.7). Non-experimental mode is the one
      # that restricts to the curated list.
      experimentalEnabled = true
      activeProviders = @[
        ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                    key: "nvapi-old", models: @["z-ai/glm-5.2"])
      ]
      activeCurrent = "nvidia.z-ai/glm-5.2"
      inputs = @["", "", "", "gpt-oss-120b"]
      var fetchCount = 0
      fetchModelsHook = proc(url, key: string): (seq[string], string) =
        inc fetchCount
        (nvidiaModels(), "")
      var editor: LineEditor
      var prof = buildProfile(activeCurrent, activeProviders, "")
      var messages = newJArray()
      var session = Session()

      let capturePath = getTempDir() / ("wizard_edit_exp_capture_" & $getCurrentProcessId() & ".txt")
      let savedStdout = stdout
      let captureFile = open(capturePath, fmWrite)
      stdout = captureFile
      try:
        discard handleCommand(":provider edit nvidia", messages, session, prof,
                              editor)
      finally:
        flushFile(stdout)
        stdout = savedStdout
        close(captureFile)
      let capturedOutput = readFile(capturePath)
      try: removeFile(capturePath) except OSError: discard

      check fetchCount == 1
      var listedModels: seq[string]
      for line in capturedOutput.splitLines:
        let stripped = stripAnsiCsi(line.strip)
        if stripped.len > 4 and stripped[0..3] == "    " and
           stripped[4..^1].shortModel() != "" and
           not stripped[4..^1].endsWith(" available") and
           stripped[4..^1] != "verifying..." and
           stripped[4..^1] != "ok" and
           stripped[4..^1] != "updated nvidia" and
           not stripped.startsWith("editing '"):
          listedModels.add stripped[4..^1].shortModel()
      # nvidiaModels() (the stub endpoint list) carries glm-5.2, the two
      # gpt-oss ids and the two minimax ids. Experimental mode offers the
      # full endpoint output, so minimax-m2.5/m2.7 (not in the nvidia
      # KnownGoodCombos registry) must be listed.
      let expected = sortModelsForDisplay("nvidia", nvidiaModels())
      check listedModels == expected.mapIt(shortModel(it))
      check "minimax-m2.5" in listedModels
      check "minimax-m2.7" in listedModels

  test "add rejects a url in regular mode":
    # The label promises "provider or api key" without --experimental;
    # a pasted custom URL must be refused outright.
    inputs = @["https://api.example.com/v1"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 0

  test "add rejects an unrecognized api key in regular mode":
    # Short garbage reads as a typo'd provider name, not a key: the
    # unknown-provider error stands.
    inputs = @["notaprovider"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 0

  test "add accepts a zaicode-shaped key":
    # z.ai keys are hex.hex with no stable prefix; the wizard must detect
    # the shape and wire the coding-plan endpoint without asking which
    # provider owns the key.
    let zaiKey = "0123456789abcdef0123456789abcdef.fedcba9876543210"
    inputs = @[zaiKey, "glm-5.3"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "zaicode"
    check activeProviders[0].url == "https://api.z.ai/api/coding/paas/v4"
    check activeProviders[0].key == zaiKey
    check activeProviders[0].models == @["glm-5.3"]
    check not prompts.anyIt(it.startsWith("  provider for this key"))

  test "add prompts for the provider behind an unrecognized key":
    # A long token no catalog knows is a key with an unrecognized prefix;
    # the wizard asks which provider owns it instead of bailing with
    # "unknown provider".
    inputs = @["some-free-text-secret", "zaicode", "glm-5.3"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "zaicode"
    check activeProviders[0].key == "some-free-text-secret"
    check activeProviders[0].models == @["glm-5.3"]
    check prompts.anyIt(it.startsWith("  provider for this key: "))

  test "add rejects a non-listed model in regular mode":
    # The unknown model re-prompts; the follow-up curated entry saves.
    inputs = @["nvapi-add", "totally-made-up-model", "glm-5.3-flash"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check verifiedModels.len == 0

  test "add accepts a custom url with a custom name in experimental mode":
    experimentalEnabled = true
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (true, "")
    inputs = @["https://api.example.com/v1", "acme", "sk-acme", "acme-1"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "acme"
    check activeProviders[0].url == "https://api.example.com/v1"
    check activeProviders[0].models == @["acme-1"]
    check verifiedModels == @["acme-1"]

  test "add accepts a local url without an api key":
    # A local/LAN provider is the keyless second category: the wizard asks
    # for the name and the models, but never for an api key.
    experimentalEnabled = true
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (true, "")
    inputs = @["http://localhost:11434/v1", "ollama", "llama3", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check not prompts.anyIt(it.startsWith("  api key"))
    check prompts.anyIt(it.startsWith("  family [other]"))
    check activeProviders.len == 1
    check activeProviders[0].name == "ollama"
    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3"]
    check activeProviders[0].family == "other"

  test "add local provider accepts a custom family and surfaces defaults":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["llama3.2:latest"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["ollama", "llama3.2:latest", "bad/family", "Local-Coding"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    let capturePath = getTempDir() / ("wizard_local_family_" &
      $getCurrentProcessId() & ".txt")
    let savedStdout = stdout
    let captureFile = open(capturePath, fmWrite)
    stdout = captureFile
    try:
      discard handleCommand(":provider add", messages, session, prof, editor)
    finally:
      flushFile(stdout)
      stdout = savedStdout
      close(captureFile)
    let output = readFile(capturePath)
    try: removeFile(capturePath) except OSError: discard

    check prompts.anyIt(it.startsWith("  family [other]"))
    # The invalid entry re-prompts before the valid custom family lands.
    check prompts.countIt(it.startsWith("  family [other]")) == 2
    check output.contains(".3code/<family>.txt overrides the prompt")
    check output.contains("local defaults:")
    check activeProviders.len == 1
    check activeProviders[0].family == "local-coding"
    check verifiedModels.len == 0

  test "a remote add never asks for a local family field":
    experimentalEnabled = false
    inputs = @["nvapi-add", "glm-5.3-flash"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check not prompts.anyIt(it.startsWith("  family"))
    check activeProviders.len == 1
    check activeProviders[0].family == ""

  test "add resolves a local preset name with no key and no flag":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["llama3.2:latest", "qwen2.5-coder:7b"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["ollama", "llama3.2:latest qwen2.5-coder:7b", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders.len == 1
    check activeProviders[0].name == "ollama"
    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3.2:latest", "qwen2.5-coder:7b"]
    check activeProviders[0].family == "other"
    check verifiedModels.len == 0

  test "add a pasted preset url defaults the name to the preset":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["llama3.2:latest"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["http://localhost:11434/v1", "", "llama3.2:latest", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check prompts[1] == "  name [ollama]     : "
    check activeProviders.len == 1
    check activeProviders[0].name == "ollama"
    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3.2:latest"]
    check verifiedModels.len == 0

  test "add accepts the other local presets ungated":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["local-model"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["lmstudio", "local-model", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "lmstudio"
    check activeProviders[0].url == "http://localhost:1234/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["local-model"]
    check verifiedModels.len == 0

  test "add keeps local model ids verbatim":
    # A LAN server owns its model ids: the offered list shows the raw ids
    # (no normalized aliasing) and every id the user types is stored as
    # spelled, even when two of them collapse under `normalizeModelName`.
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B", "qwen3-8b", "hf.co/a/Repo-GGUF"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["http://192.168.1.50:8080/v1", "lanbox",
      "Qwen/Qwen3-8B qwen3-8b hf.co/a/Repo-GGUF", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    let capturePath = getTempDir() / ("wizard_local_ids_" &
      $getCurrentProcessId() & ".txt")
    let savedStdout = stdout
    let captureFile = open(capturePath, fmWrite)
    stdout = captureFile
    try:
      discard handleCommand(":provider add", messages, session, prof, editor)
    finally:
      flushFile(stdout)
      stdout = savedStdout
      close(captureFile)
    let output = readFile(capturePath)
    try: removeFile(capturePath) except OSError: discard

    check output.contains("Qwen/Qwen3-8B")
    check output.contains("qwen3-8b")
    check output.contains("hf.co/a/Repo-GGUF")
    check not output.contains("repo-gguf")
    check output.contains(".3code/<family>.txt overrides the prompt")
    check output.contains("local defaults:")
    check output.contains("8192 max output")
    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders.len == 1
    check activeProviders[0].name == "lanbox"
    check activeProviders[0].url == "http://192.168.1.50:8080/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["Qwen/Qwen3-8B", "qwen3-8b",
      "hf.co/a/Repo-GGUF"]
    check verifiedModels.len == 0

  test "local add records a detected context window as [params]":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B"], "")
    localContextWindowHook = proc(url, key, model: string): int =
      if model == "Qwen/Qwen3-8B": 65536 else: 0
    inputs = @["http://192.168.1.50:8080/v1", "lanbox", "Qwen/Qwen3-8B", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    let capturePath = getTempDir() / ("wizard_local_cw_" &
      $getCurrentProcessId() & ".txt")
    let savedStdout = stdout
    let captureFile = open(capturePath, fmWrite)
    stdout = captureFile
    try:
      discard handleCommand(":provider add", messages, session, prof, editor)
    finally:
      flushFile(stdout)
      stdout = savedStdout
      close(captureFile)
    let output = readFile(capturePath)
    try: removeFile(capturePath) except OSError: discard

    check output.contains("context window: Qwen/Qwen3-8B=65536")
    check activeProviders.len == 1
    check contextWindowParam("lanbox", "Qwen/Qwen3-8B") == 65536
    let built = buildProfile(activeCurrent, activeProviders, "")
    check effectiveContextWindow(built) == 65536
    let cfg = readFile(configPath())
    check "context-window = \"65536\"" in cfg
    check "model = \"Qwen/Qwen3-8B\"" in cfg

  test "add local provider offline keeps the typed model":
    # No server reachable: the wizard says so and takes the typed ids as
    # they are, still without a key prompt or a verification ping.
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@[], "Connection refused")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    inputs = @["http://localhost:11434/v1", "ollama", "llama3.2:latest", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders.len == 1
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3.2:latest"]
    check verifiedModels.len == 0

  test "prefilled local url asks only for the name and models":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["llama3.2:latest"], "")
    inputs = @["", "llama3.2:latest", ""]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add http://localhost:11434/v1", messages,
                          session, prof, editor)

    check prompts[0] == "  name [ollama]     : "
    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders.len == 1
    check activeProviders[0].name == "ollama"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3.2:latest"]

  test ":provider list shows a local server un-greyed and its model verbatim":
    # The second category is supported and ungated: a local row is printed
    # plain (never greyed), and the current provider's bracketed model keeps
    # the server's own spelling (`hf.co/a/Repo-GGUF` must not read
    # `repo-gguf`).
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "ollama", url: "http://localhost:11434/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"]),
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault, models: @["hf.co/a/Repo-GGUF"]),
      ProviderRec(name: "acme", url: "https://api.acme.test/v1",
                  key: "acme-key", models: @["acme-1"])
    ]
    activeCurrent = "lanbox.hf.co/a/Repo-GGUF"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider", messages, session, prof,
                                   editor).body

    check body.contains("[hf.co/a/Repo-GGUF]")
    # Plain row, no style wrapper.
    check body.contains("ollama\r\n")
    # An uncurated remote provider is still greyed out in regular mode.
    check not body.contains("acme\r\n")
    check body.contains("acme")

  test "add accepts an unrecognized api key with a custom name in experimental mode":
    # The key prefix does not resolve, so the entry reads as a provider
    # name; experimental mode asks for the url and key explicitly.
    experimentalEnabled = true
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (true, "")
    inputs = @["acme2", "https://api2.example.com/v1", "weird-secret", "acme-2"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "acme2"
    check activeProviders[0].url == "https://api2.example.com/v1"
    check activeProviders[0].models == @["acme-2"]
    check verifiedModels == @["acme-2"]

  test "add accepts a free-text model in experimental mode":
    experimentalEnabled = true
    inputs = @["nvapi-add", "totally-made-up-model"]
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider add", messages, session, prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].models == @["totally-made-up-model"]
    check verifiedModels == @["totally-made-up-model"]

  test "add prefilled with an api key never enters the wizard":
    # Regression: `:provider add <key>` prefills the first field; the
    # wizard must run the key-detection path directly, never surfacing
    # "unknown provider" for the key itself.
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()
    inputs = @["glm-5.3-flash"]

    discard handleCommand(":provider add nvapi-prefilled", messages, session,
                          prof, editor)

    check activeProviders.len == 1
    check activeProviders[0].name == "nvidia"
    check activeProviders[0].key == "nvapi-prefilled"
    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]

  test "prefilled add skips the supported list":
    # `:provider add <name>` already answered the provider question;
    # printing the supported list on top is noise. The unprefilled add
    # still lists them.
    let capturePath = getTempDir() / ("wizard_prefill_capture_" &
      $getCurrentProcessId() & ".txt")

    proc runAdd(cmd: string; feed: seq[string]): string =
      inputs = feed
      activeProviders = @[]
      activeCurrent = ""
      var editor: LineEditor
      var prof: Profile
      var messages = newJArray()
      var session = Session()
      let savedStdout = stdout
      let captureFile = open(capturePath, fmWrite)
      stdout = captureFile
      try:
        discard handleCommand(cmd, messages, session, prof, editor)
      finally:
        flushFile(stdout)
        stdout = savedStdout
        close(captureFile)
      result = readFile(capturePath)

    let zaiKey = "0123456789abcdef0123456789abcdef.fedcba9876543210"
    let prefilled = runAdd(":provider add zaicode", @[zaiKey, "glm-5.3"])
    check activeProviders.len == 1
    check activeProviders[0].name == "zaicode"
    check not prefilled.contains("supported:")

    let listed = runAdd(":provider add", @["zaicode", zaiKey, "glm-5.3"])
    check activeProviders.len == 1
    check listed.contains("supported:")
    try: removeFile(capturePath) except OSError: discard

  test "first field label matches the mode":
    # Regular mode takes a provider name or api key only; the label must
    # not promise URLs it will reject. Experimental mode takes all three.
    var editor: LineEditor
    var prof: Profile
    var messages = newJArray()
    var session = Session()

    experimentalEnabled = false
    inputs = @["nvapi-key", "glm-5.3-flash"]
    discard handleCommand(":provider add", messages, session, prof, editor)
    check prompts[0] == "  provider or api key: "

    prompts = @[]
    activeProviders = @[]
    activeCurrent = ""
    experimentalEnabled = true
    inputs = @["nvapi-key2", "glm-5.3-flash"]
    discard handleCommand(":provider add", messages, session, prof, editor)
    check prompts[0] == "  provider, url, or api key: "

  test "first field completion lists catalog names only in experimental mode":
    # The completed set is the same set the wizard accepts: known-good
    # names in regular mode, the full catalog under --experimental.
    var editor: LineEditor
    var firstFieldCompletions: seq[string]
    wizardReadLineHook = proc(prompt: string, hidden, noHistory: bool): string =
      if prompt.startsWith("  provider"):
        firstFieldCompletions = editor.completionCallback(editor)
      prompts.add prompt
      if inputs.len == 0:
        raise newException(AssertionDefect, "missing wizard input for " & prompt)
      result = inputs[0]
      inputs.delete(0)

    var prof: Profile
    var messages = newJArray()
    var session = Session()

    experimentalEnabled = false
    inputs = @["nvapi-key", "glm-5.3-flash"]
    discard handleCommand(":provider add", messages, session, prof, editor)
    check "nvidia" in firstFieldCompletions
    # mistral, commandcode (open-model gateway rows), and anthropic
    # (claude rows) are known-good; hyperbolic stays catalog-only.
    check "mistral" in firstFieldCompletions
    check "commandcode" in firstFieldCompletions
    check "anthropic" in firstFieldCompletions
    check "hyperbolic" notin firstFieldCompletions

    activeProviders = @[]
    activeCurrent = ""
    firstFieldCompletions = @[]
    experimentalEnabled = true
    inputs = @["nvapi-key2", "glm-5.3-flash"]
    discard handleCommand(":provider add", messages, session, prof, editor)
    check "anthropic" in firstFieldCompletions

  test "edit rejects a free-text model in regular mode":
    # Same rule as the add wizard: without --experimental the model list
    # is closed. The first bogus entry re-prompts the whole edit loop;
    # the second, curated, pass saves.
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["", "", "totally-made-up-model", "", "", "glm-5.3-flash"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit nvidia", messages, session, prof,
                          editor)

    check activeProviders[0].models == @["z-ai/glm-5.3-flash"]
    check verifiedModels.len == 0

  test ":provider <local> switches without the experimental gate":
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi", models: @["z-ai/glm-5.3-flash"]),
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault,
                  models: @["Qwen/Qwen3-8B", "qwen3-8b"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.3-flash"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider lanbox", messages, session,
                                   prof, editor).body

    check not body.contains("experimental")
    check body.contains("Qwen/Qwen3-8B")
    check activeCurrent == "lanbox.Qwen/Qwen3-8B"
    check prof.model == "Qwen/Qwen3-8B"
    check gateExperimental(prof)

  test ":model list shows local ids verbatim and un-greyed":
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault,
                  models: @["Qwen/Qwen3-8B", "hf.co/a/Repo-GGUF"])
    ]
    activeCurrent = "lanbox.Qwen/Qwen3-8B"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":model", messages, session, prof,
                                   editor).body

    check body.contains("Qwen/Qwen3-8B")
    check body.contains("hf.co/a/Repo-GGUF")
    check not body.contains("repo-gguf")
    # A non-current local model prints as a plain row, never greyed.
    check body.contains("\r\nhf.co/a/Repo-GGUF\r\n")

  test ":model completion offers local ids verbatim":
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault,
                  models: @["Qwen/Qwen3-8B", "qwen3-8b"])
    ]
    activeCurrent = "lanbox.Qwen/Qwen3-8B"

    check completionFor(":model ") == @["Qwen/Qwen3-8B", "qwen3-8b"]
    check completionFor(":model lanbox.") ==
      @["lanbox.Qwen/Qwen3-8B", "lanbox.qwen3-8b"]

  test ":model selects a local model without the experimental gate":
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault,
                  models: @["Qwen/Qwen3-8B", "qwen3-8b"])
    ]
    activeCurrent = "lanbox.Qwen/Qwen3-8B"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":model lanbox.qwen3-8b", messages,
                                   session, prof, editor).body

    check not body.contains("experimental")
    check activeCurrent == "lanbox.qwen3-8b"
    check prof.model == "qwen3-8b"

  test ":provider new lists the ids a local server adds":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B", "hf.co/a/Repo-GGUF"], "")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault, models: @["Qwen/Qwen3-8B"])
    ]
    activeCurrent = "lanbox.Qwen/Qwen3-8B"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let body = handleCommandResult(":provider new lanbox", messages, session,
                                   prof, editor).body

    check body.contains("lanbox  1 new")
    check body.contains("hf.co/a/Repo-GGUF")
    check activeProviders[0].models == @["Qwen/Qwen3-8B"]

  test ":provider pull appends local ids verbatim without a ping":
    # Two ids that only differ in spelling are two models the server
    # serves: the pull keeps both, and the named form accepts an id the
    # live list never mentioned (the user owns the weights).
    experimentalEnabled = true
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B", "qwen3-8b", "hf.co/a/Repo-GGUF"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider pull lanbox", messages, session, prof,
                          editor)

    check activeProviders[0].models == @["llama3.2:latest", "Qwen/Qwen3-8B",
      "hf.co/a/Repo-GGUF", "qwen3-8b"]
    check verifiedModels.len == 0

    discard handleCommand(":provider pull lanbox my-own-quant", messages,
                          session, prof, editor)

    check activeProviders[0].models[^1] == "my-own-quant"
    check verifiedModels.len == 0

  test ":provider update on a local server offers the live list and no ping":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B", "qwen3-8b"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://192.168.1.50:8080/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    inputs = @["Qwen/Qwen3-8B qwen3-8b"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let capturePath = getTempDir() / ("wizard_local_update_" &
      $getCurrentProcessId() & ".txt")
    let savedStdout = stdout
    let captureFile = open(capturePath, fmWrite)
    stdout = captureFile
    try:
      discard handleCommand(":provider update lanbox", messages, session,
                            prof, editor)
    finally:
      flushFile(stdout)
      stdout = savedStdout
      close(captureFile)
    let output = readFile(capturePath)
    try: removeFile(capturePath) except OSError: discard

    check output.contains("2 available")
    check output.contains("Qwen/Qwen3-8B")
    check output.contains("qwen3-8b")
    check not output.contains("no known-good models")
    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders[0].models == @["Qwen/Qwen3-8B", "qwen3-8b"]
    check activeProviders[0].key == LocalKeyDefault
    check verifiedModels.len == 0

  test "edit local provider edits url and stays keyless without --experimental":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["qwen3-8b"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://localhost:11434/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    inputs = @["", "http://127.0.0.1:1234/v1", "qwen3-8b", ""]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit lanbox", messages, session, prof,
                          editor)

    check prompts.anyIt(it.startsWith("  url ["))
    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders[0].url == "http://127.0.0.1:1234/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["qwen3-8b"]
    check activeProviders[0].family == "other"
    check verifiedModels.len == 0

  test "edit local provider offers the existing family and keeps it on enter":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["qwen3-8b"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://localhost:11434/v1",
                  key: LocalKeyDefault, family: "glm",
                  models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    inputs = @["", "", "qwen3-8b", ""]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit lanbox", messages, session, prof,
                          editor)

    check prompts.anyIt(it.startsWith("  family [glm]"))
    check activeProviders[0].models == @["qwen3-8b"]
    check activeProviders[0].family == "glm"
    check verifiedModels.len == 0

  test "edit local provider accepts a typed model while offline":
    experimentalEnabled = false
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@[], "Connection refused")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://localhost:11434/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    inputs = @["", "", "hf.co/a/Repo-GGUF", ""]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit lanbox", messages, session, prof,
                          editor)

    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["hf.co/a/Repo-GGUF"]
    check verifiedModels.len == 0

  test "edit local provider refuses a remote url without --experimental":
    experimentalEnabled = false
    activeProviders = @[
      ProviderRec(name: "lanbox", url: "http://localhost:11434/v1",
                  key: LocalKeyDefault, models: @["llama3.2:latest"])
    ]
    activeCurrent = "lanbox.llama3.2:latest"
    inputs = @["", "https://api.acme.test/v1"]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit lanbox", messages, session, prof,
                          editor)

    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].models == @["llama3.2:latest"]
    check not prompts.anyIt(it.startsWith("  models"))
    check verifiedModels.len == 0

  test "edit remote provider to a local url drops the cloud key":
    experimentalEnabled = true
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["llama3.2:latest"], "")
    verifyProfileHook = proc(p: Profile): (bool, string) =
      verifiedModels.add p.model
      (false, "local models are not pinged")
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-old", models: @["z-ai/glm-5.2"])
    ]
    activeCurrent = "nvidia.z-ai/glm-5.2"
    inputs = @["", "http://localhost:11434/v1", "llama3.2:latest", ""]
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider edit nvidia", messages, session, prof,
                          editor)

    check prompts.anyIt(it.startsWith("  url ["))
    check not prompts.anyIt(it.startsWith("  api key"))
    check activeProviders[0].url == "http://localhost:11434/v1"
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["llama3.2:latest"]
    check verifiedModels.len == 0

suite "provider/model order":
  # nvidia's curated order is laguna-xs-2.1 before z-ai/glm-5.3-flash;
  # these providers list them reversed, so any re-ranking by
  # KnownGoodCombos would flip the results.
  var
    savedCurrent: string
    savedProviders: seq[ProviderRec]
    savedXdg: string
    hadXdg: bool
    tempConfig: string
    savedDirStore: string

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedDirStore = isolateDirStore()
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempConfig = getTempDir() / ("3code-model-order-" &
      $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempConfig)
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi",
                  models: @["poolside/laguna-xs-2.1", "z-ai/glm-5.3-flash"])
    ]
    activeCurrent = "nvidia.poolside/laguna-xs-2.1"

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    restoreDirStore(savedDirStore)
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempConfig)
    except OSError: discard


  test "switching provider defaults to the first entered model":
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider nvidia", messages, session, prof, editor)
    check activeCurrent == "nvidia.poolside/laguna-xs-2.1"
    check prof.model == "poolside/laguna-xs-2.1"

  test ":model completion cycles in entered order":
    var completions = completionFor(":model ")
    check completions == @["laguna-xs-2.1", "glm-5.3-flash"]

  test ":model list shows entered order":
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    let listing = handleCommandResult(":model", messages, session,
                                    prof, editor).body
    let i20 = listing.find("laguna-xs-2.1")
    let iglm = listing.find("glm-5.3-flash")
    check i20 >= 0 and iglm >= 0 and i20 < iglm

  test "a provider switch never writes a store into the working directory":
    # Regression: the suite ran with the checkout as its cwd, so
    # `:provider nvidia` pinned the developer's own repository to
    # nvidia.poolside/laguna-xs-2.1 and every later session there started
    # on it. The switch must land in the isolated user store only.
    check dirConfigLocation == "user"
    let projStore = getCurrentDir() / ".3code" / "config"
    activeProviders = @[ProviderRec(name: "storecanary",
      url: "https://example.test/v1", key: "k", models: @["canary-model"])]
    activeCurrent = "storecanary.canary-model"
    var editor: LineEditor
    var prof = buildProfile(activeCurrent, activeProviders, "")
    var messages = newJArray()
    var session = Session()

    discard handleCommand(":provider storecanary", messages, session, prof,
                          editor)
    check activeCurrent == "storecanary.canary-model"
    # The sticky write went to the isolated root, not to the cwd's store.
    check dirCurrentFor(getCurrentDir()) == "storecanary.canary-model"
    check not fileExists(projStore) or "storecanary" notin readFile(projStore)
