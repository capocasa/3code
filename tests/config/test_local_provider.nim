## Local-host predicate helpers: `isLocalUrl`, `isLocalProvider`,
## `isLocalProfile`. Local/LAN hosts are the second provider category:
## supported and ungated, but not known-good. The host classifier is
## `util.plainHttpHost`; these tests pin the config-level wrappers and
## the scheme-independence decision and the keyless-local rules.

import std/[json, os, strutils, tables, unittest]
import threecode/[api, config, prompts, providerops, types]

suite "config: local-host predicates":
  test "loopback hosts are local":
    for url in ["http://localhost:11434/v1", "https://localhost/v1",
                "http://127.0.0.1:1234/v1", "http://127.9.9.9/v1",
                "http://[::1]:8080/v1",
                "http://sub.localhost:8000/v1"]:
      check isLocalUrl(url)

  test "mDNS names are local":
    for url in ["http://macbook.local:11434/v1",
                "http://box.localdomain/v1"]:
      check isLocalUrl(url)

  test "private and link-local IPs are local":
    for url in ["http://10.0.0.5:11434/v1", "http://192.168.1.20:1234/v1",
                "http://172.16.0.1:8000/v1", "http://172.31.255.1:8000/v1",
                "http://169.254.1.1/v1", "http://[fd00::1]:8080/v1",
                "http://[fe80::1%25en0]:8080/v1"]:
      check isLocalUrl(url)

  test "public hosts are not local":
    for url in ["https://api.openai.com/v1",
                "https://openrouter.ai/api/v1",
                "https://172.32.0.1/v1", "https://8.8.8.8/v1",
                "http://nas.lan:8080/v1", "http://example.com/v1"]:
      check not isLocalUrl(url)

  test "empty and malformed urls are not local":
    check not isLocalUrl("")
    check not isLocalUrl("not a url")

  test "scheme does not affect the predicate":
    check isLocalUrl("https://127.0.0.1:11434/v1") ==
      isLocalUrl("http://127.0.0.1:11434/v1")

  test "provider wrapper mirrors url predicate":
    let local = ProviderRec(name: "ollama", url: "http://localhost:11434/v1")
    let remote = ProviderRec(name: "openai", url: "https://api.openai.com/v1")
    check isLocalProvider(local)
    check not isLocalProvider(remote)
    check not isLocalProvider(ProviderRec(name: "empty", url: ""))

  test "profile wrapper mirrors url predicate":
    let local = Profile(name: "ollama.llama3", url: "http://localhost:11434/v1")
    let remote = Profile(name: "openai.gpt", url: "https://api.openai.com/v1")
    check isLocalProfile(local)
    check not isLocalProfile(remote)
    check not isLocalProfile(Profile(name: "empty", url: ""))

suite "config: local profiles are ungated":
  test "local profile passes the experimental gate without the flag":
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    experimentalEnabled = false
    for url in ["http://localhost:11434/v1", "http://127.0.0.1:1234/v1",
                "http://192.168.1.20:8000/v1"]:
      let p = Profile(name: "local.custom-model",
                      url: url, model: "custom-model")
      check not isKnownGood(p)
      check gateExperimental(p)

  test "remote unknown profile still requires the flag":
    var saved = experimentalEnabled
    defer: experimentalEnabled = saved
    experimentalEnabled = false
    let p = Profile(name: "acme.custom-model",
                    url: "https://api.acme.test/v1", model: "custom-model")
    check not isKnownGood(p)
    check not gateExperimental(p)
    experimentalEnabled = true
    check gateExperimental(p)

suite "config: local providers are keyless":
  var tmp = ""

  setup:
    tmp = getTempDir() / ("3code-test-local-keyless-" &
      $getCurrentProcessId() & ".ini")

  teardown:
    try: removeFile(tmp)
    except OSError: discard

  test "parse canonicalizes an empty key on a local provider only":
    writeFile(tmp, "[provider]\nname = \"ollama\"\n" &
      "url = \"http://localhost:11434/v1\"\nmodels = \"llama3\"\n\n" &
      "[provider]\nname = \"acme\"\nurl = \"https://api.acme.test/v1\"\n" &
      "models = \"custom-model\"\n")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers.len == 2
    check providers[0].name == "ollama"
    check providers[0].key == LocalKeyDefault
    check not keyRequired(providers[0])
    check providers[1].name == "acme"
    check providers[1].key == ""
    check keyRequired(providers[1])

  test "parse keeps an explicit key on a local provider":
    writeFile(tmp, "[provider]\nname = \"ollama\"\n" &
      "url = \"http://127.0.0.1:11434/v1\"\nkey = \"sk-mine\"\n" &
      "models = \"llama3\"\n")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].key == "sk-mine"

  test "parse leaves an oauth login keyless":
    writeFile(tmp, "[provider]\nname = \"chatgpt\"\n" &
      "url = \"https://chatgpt.com/backend-api/codex\"\n" &
      "auth = \"oauth\"\nmodels = \"gpt-5.4\"\n")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    check providers[0].key == ""
    check not keyRequired(providers[0])

  test "a parsed keyless local provider builds a profile":
    writeFile(tmp, "[provider]\nname = \"ollama\"\n" &
      "url = \"http://localhost:11434/v1\"\nmodels = \"llama3\"\n")
    let (current, providers, _, _, _, _) = parseConfigFile(tmp)
    let prof = buildProfile(current, providers, "ollama.llama3")
    check prof.name == "ollama.llama3"
    check prof.key == LocalKeyDefault
    check prof.url == "http://localhost:11434/v1"

  test "an unparsed keyless local rec still builds a profile":
    let rec = ProviderRec(name: "ollama", url: "http://localhost:11434/v1",
                          models: @["llama3"])
    check not keyRequired(rec)
    let prof = buildProfile("ollama.llama3", @[rec], "")
    check prof.name == "ollama.llama3"
    check prof.key == LocalKeyDefault

  test "a remote rec without a key still fails completeness":
    let rec = ProviderRec(name: "acme", url: "https://api.acme.test/v1",
                          models: @["custom-model"])
    check keyRequired(rec)
    check buildProfile("acme.custom-model", @[rec], "").name == ""

  test "a keyless local provider builds a verifier profile":
    writeFile(tmp, "[provider]\nname = \"ollama\"\n" &
      "url = \"http://localhost:11434/v1\"\nmodels = \"llama3\"\n")
    let (_, providers, _, _, _, _) = parseConfigFile(tmp)
    let (prof, err) = buildVerifierProfile("ollama.llama3", providers)
    check err == ""
    check prof.name == "ollama.llama3"
    check prof.key == LocalKeyDefault

  test "a remote provider without a key still fails verifier build":
    let rec = ProviderRec(name: "acme", url: "https://api.acme.test/v1",
                          models: @["custom-model"])
    let (_, err) = buildVerifierProfile("acme.custom-model", @[rec])
    check err == "provider 'acme': key not set"

suite "providerops: local providers are keyless":
  var
    savedCurrent: string
    savedProviders: seq[ProviderRec]
    savedExperimental: bool

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedExperimental = experimentalEnabled
    activeCurrent = ""
    activeProviders = @[]
    experimentalEnabled = false

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    experimentalEnabled = savedExperimental

  test "a local url entry resolves with no key and no flag":
    # A pasted preset url takes the preset name, not `localhost`.
    let prov = resolveProviderEntry("http://localhost:11434/v1", "")
    check prov.name == "ollama"
    check prov.url == "http://localhost:11434/v1"
    check prov.key == LocalKeyDefault

  test "a dotted-quad local url entry resolves keyless":
    let prov = resolveProviderEntry("http://127.0.0.1:1234/v1", "")
    check prov.name == "ip-127-0-0-1"
    check prov.key == LocalKeyDefault

  test "an explicit key on a local url entry is kept":
    let prov = resolveProviderEntry("http://localhost:11434/v1", "sk-mine")
    check prov.key == "sk-mine"

  test "a local preset name resolves keyless and ungated":
    let prov = resolveProviderEntry("ollama", "")
    check prov.name == "ollama"
    check prov.url == "http://localhost:11434/v1"
    check prov.key == LocalKeyDefault

  test "the other preset names resolve to their base urls":
    check resolveProviderEntry("lmstudio", "").url == "http://localhost:1234/v1"
    check resolveProviderEntry("vllm", "").url == "http://localhost:8000/v1"
    check resolveProviderEntry("llamacpp", "").url == "http://localhost:8080/v1"
    check resolveProviderEntry("LMStudio", "").name == "lmstudio"

  test "a preset name with an explicit key keeps it":
    let prov = resolveProviderEntry("ollama", "sk-mine")
    check prov.key == "sk-mine"

  test "ollama preset follows OLLAMA_HOST":
    let saved = getEnv("OLLAMA_HOST")
    defer:
      if saved == "": delEnv("OLLAMA_HOST") else: putEnv("OLLAMA_HOST", saved)
    putEnv("OLLAMA_HOST", "192.168.1.9:11434")
    let prov = resolveProviderEntry("ollama", "")
    check prov.url == "http://192.168.1.9:11434/v1"
    check isLocalProvider(prov)

  test "local providers accept arbitrary model ids verbatim":
    let prov = resolveProviderEntry("ollama", "")
    check resolveProviderModels(prov, "llama3.2:latest some/odd-id") ==
      @["llama3.2:latest", "some/odd-id"]

  test "local providers discover their model list when none is passed":
    let prov = resolveProviderEntry("ollama", "")
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      if url == "http://localhost:11434/v1" and key == LocalKeyDefault:
        (@["llama3.2:latest", "Qwen/Qwen3-8B", "llama3.2:latest"], "")
      else:
        (@[], "unexpected " & url)
    defer: fetchModelsHook = nil
    check resolveProviderModels(prov, "") ==
      @["llama3.2:latest", "Qwen/Qwen3-8B"]

  test "local providers fail with guidance when discovery fails":
    let prov = resolveProviderEntry("ollama", "")
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@[], "connection refused")
    defer: fetchModelsHook = nil
    var msg = ""
    try:
      discard resolveProviderModels(prov, "")
    except ValueError as e:
      msg = e.msg
    check "no models for ollama" in msg
    check "connection refused" in msg
    check "--models" in msg

  test "an empty discovery still asks for --models":
    let prov = resolveProviderEntry("ollama", "")
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@[], "")
    defer: fetchModelsHook = nil
    expect ValueError:
      discard resolveProviderModels(prov, "")

  test "remote providers still reject unknown model ids":
    let prov = ProviderRec(name: "acme", url: "https://api.acme.test/v1",
                           key: "sk-acme")
    expect ValueError:
      discard resolveProviderModels(prov, "acme-made-up")
  test "a remote url entry still needs a key":
    experimentalEnabled = true
    expect ValueError:
      discard resolveProviderEntry("https://api.acme.test/v1", "")

  test "a remote url entry still needs --experimental":
    expect ValueError:
      discard resolveProviderEntry("https://api.acme.test/v1", "sk-acme")

suite "config: local provider presets":
  test "the preset table lists the four local servers with local urls":
    var names: seq[string]
    for (n, u) in LocalProviderPresets:
      names.add n
      check isLocalUrl(u)
    check names == @["ollama", "lmstudio", "vllm", "llamacpp"]

  test "preset names stay out of the curated and catalog sets":
    for (n, _) in LocalProviderPresets:
      check curatedFor(n).len == 0
      check catalogUrl(n) == ""
      check not isKnownGood(Profile(name: n & ".some-model", url: ""))

  test "localPresetUrl resolves the defaults case-insensitively":
    check localPresetUrl("ollama") == "http://localhost:11434/v1"
    check localPresetUrl("LMStudio") == "http://localhost:1234/v1"
    check localPresetUrl(" vllm ") == "http://localhost:8000/v1"
    check localPresetUrl("llamacpp") == "http://localhost:8080/v1"
    check localPresetUrl("openai") == ""
    check localPresetUrl("") == ""

  test "localBaseFromAddr normalizes an ollama-style address to a /v1 base":
    check localBaseFromAddr("127.0.0.1:11434") == "http://127.0.0.1:11434/v1"
    check localBaseFromAddr("http://host.local:8080") == "http://host.local:8080/v1"
    check localBaseFromAddr("http://localhost:11434/") == "http://localhost:11434/v1"
    check localBaseFromAddr("https://localhost:11434/v1") == "https://localhost:11434/v1"
    check localBaseFromAddr("  ") == ""

  test "OLLAMA_HOST overrides the ollama default only":
    let saved = getEnv("OLLAMA_HOST")
    defer:
      if saved == "": delEnv("OLLAMA_HOST") else: putEnv("OLLAMA_HOST", saved)
    putEnv("OLLAMA_HOST", "127.0.0.1:11500")
    check localPresetUrl("ollama") == "http://127.0.0.1:11500/v1"
    check localPresetUrl("lmstudio") == "http://localhost:1234/v1"
    check localPresets() == @[("ollama", "http://127.0.0.1:11500/v1"),
                              ("lmstudio", "http://localhost:1234/v1"),
                              ("vllm", "http://localhost:8000/v1"),
                              ("llamacpp", "http://localhost:8080/v1")]
    check localPresetsLine().contains("ollama (http://127.0.0.1:11500/v1)")
    delEnv("OLLAMA_HOST")
    check localPresetUrl("ollama") == "http://localhost:11434/v1"

  test "localPresetNameForUrl names a pasted preset url":
    check localPresetNameForUrl("http://localhost:11434/v1") == "ollama"
    check localPresetNameForUrl("http://localhost:11434/v1/") == "ollama"
    check localPresetNameForUrl("http://localhost:1234/v1") == "lmstudio"
    check localPresetNameForUrl("http://localhost:9999/v1") == ""
    check localPresetNameForUrl("") == ""

  test "the printed local line is separate from the supported list":
    let line = localPresetsLine()
    check line.startsWith("  local: ")
    for (n, u) in LocalProviderPresets:
      check line.contains(n & " (" & u & ")")
    check not line.contains("supported:")

suite "config: local model id splitting":
  test "splitModelsExact keeps spellings the curated splitter collapses":
    # Local servers own their model ids: `Qwen/Qwen3-8B` and `qwen3-8b` are
    # two ids a local server can serve side by side.
    check splitModelsExact("Qwen/Qwen3-8B qwen3-8b hf.co/a/Repo-GGUF") ==
      @["Qwen/Qwen3-8B", "qwen3-8b", "hf.co/a/Repo-GGUF"]
    check splitModels("Qwen/Qwen3-8B qwen3-8b") == @["Qwen/Qwen3-8B"]

  test "splitModelsExact accepts commas and drops only exact repeats":
    check splitModelsExact("m1, m2  m1 M1") == @["m1", "m2", "M1"]
    check dedupModelsExact(@["m1", "m1", "M1"]) == @["m1", "M1"]
    check splitModelsExact("  ").len == 0

suite "providerops: local provider lifecycle":
  var
    savedCurrent: string
    savedProviders: seq[ProviderRec]
    savedExperimental: bool
    savedBaselineCurrent: string
    savedBaselineProviders: seq[ProviderRec]
    savedOrigins: Table[string, seq[string]]
    savedParams: seq[ParamsRec]
    savedContextHook: LocalContextWindowHook
    savedXdg: string
    hadXdg: bool
    tempConfig: string

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedExperimental = experimentalEnabled
    savedBaselineCurrent = baselineCurrent
    savedBaselineProviders = baselineProviders
    savedOrigins = providerOrigins
    savedParams = activeParams
    savedContextHook = localContextWindowHook
    localContextWindowHook = proc(url, key, model: string): int = 0
    activeParams = @[]
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    tempConfig = getTempDir() / ("3code-test-local-ops-" &
      $getCurrentProcessId())
    putEnv("XDG_CONFIG_HOME", tempConfig)
    activeCurrent = ""
    activeProviders = @[]
    experimentalEnabled = false
    baselineCurrent = ""
    baselineProviders = @[]
    providerOrigins = initTable[string, seq[string]]()
    discard tryLoadStateOrEmpty(configPath())

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    experimentalEnabled = savedExperimental
    baselineCurrent = savedBaselineCurrent
    baselineProviders = savedBaselineProviders
    providerOrigins = savedOrigins
    activeParams = savedParams
    localContextWindowHook = savedContextHook
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")
    try: removeDir(tempConfig / "3code")
    except OSError: discard
    try: removeDir(tempConfig)
    except OSError: discard

  test "addProvider on a preset adds a keyless provider and writes reloadable config":
    let (err, prov) = addProvider("ollama", "", "llama3.2:latest qwen2.5-coder:7b")
    check err == ""
    check prov.name == "ollama"
    check prov.url == "http://localhost:11434/v1"
    check prov.key == LocalKeyDefault
    check activeProviders.len == 1
    check activeCurrent == "ollama.llama3.2:latest"
    check not keyRequired(activeProviders[0])
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "ollama.llama3.2:latest"
    check provs.len == 1
    check provs[0].name == "ollama"
    check provs[0].key == LocalKeyDefault
    check provs[0].models == @["llama3.2:latest", "qwen2.5-coder:7b"]

  test "addProvider records detected local context windows as [params]":
    localContextWindowHook = proc(url, key, model: string): int =
      if model == "llama3.2:latest": 32768 else: 0
    let (err, prov) = addProvider("ollama", "", "llama3.2:latest")
    check err == ""
    check prov.name == "ollama"
    check contextWindowParam("ollama", "llama3.2:latest") == 32768
    let prof = buildProfile("ollama.llama3.2:latest", activeProviders, "")
    check effectiveContextWindow(prof) == 32768
    let (_, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    let reloaded = buildProfile("ollama.llama3.2:latest", provs, "")
    check effectiveContextWindow(reloaded) == 32768

  test "setProviderModels detects windows for the replacement models":
    localContextWindowHook = proc(url, key, model: string): int =
      if model == "new-model": 65536 else: 0
    discard addProvider("ollama", "", "llama3.2:latest")
    check setProviderModels("ollama", @["new-model"]) == ""
    check contextWindowParam("ollama", "new-model") == 65536
    let prof = buildProfile("ollama.new-model", activeProviders, "")
    check effectiveContextWindow(prof) == 65536

  test "addProvider on a local url keeps arbitrary model ids verbatim":
    let (err, prov) = addProvider("http://127.0.0.1:1234/v1", "",
                                  "some/odd-id MLX-Qwen3.6:latest")
    check err == ""
    check prov.name == "ip-127-0-0-1"
    check prov.url == "http://127.0.0.1:1234/v1"
    check prov.key == LocalKeyDefault
    check prov.models == @["some/odd-id", "MLX-Qwen3.6:latest"]
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "ip-127-0-0-1.some/odd-id"
    check provs.len == 1
    check provs[0].models == @["some/odd-id", "MLX-Qwen3.6:latest"]

  test "addProvider local without models errors and adds nothing":
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@[], "connection refused")
    defer: fetchModelsHook = nil
    let (err, _) = addProvider("ollama", "", "")
    check err == "no models for ollama (connection refused); pass --models"
    check activeProviders.len == 0

  test "addProvider discovers local models live when --models is omitted":
    fetchModelsHook = proc(url, key: string): (seq[string], string) =
      (@["Qwen/Qwen3-8B", "qwen3-8b", "llama3.2:latest"], "")
    defer: fetchModelsHook = nil
    let (err, prov) = addProvider("ollama", "", "")
    check err == ""
    check prov.name == "ollama"
    check prov.models == @["Qwen/Qwen3-8B", "qwen3-8b", "llama3.2:latest"]
    check prov.key == LocalKeyDefault
    check activeCurrent == "ollama.Qwen/Qwen3-8B"
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "ollama.Qwen/Qwen3-8B"
    check provs[0].models == @["Qwen/Qwen3-8B", "qwen3-8b", "llama3.2:latest"]

  test "setCurrentSpec allow an ungated local model while remote needs the flag":
    discard addProvider("ollama", "", "totally/custom:7b")
    check setCurrentSpec("ollama.totally/custom:7b") == ""
    check activeCurrent == "ollama.totally/custom:7b"
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "ollama.totally/custom:7b"
    check provs[0].key == LocalKeyDefault
    activeProviders.add ProviderRec(name: "acme",
      url: "https://api.acme.test/v1", key: "sk-acme",
      models: @["custom-model"])
    check setCurrentSpec("acme.custom-model").contains("--experimental")
    check activeCurrent == "ollama.totally/custom:7b"

  test "setCurrentSpec skips short-model rewriting for local ids":
    discard addProvider("lmstudio", "", "mlx-community/Qwen3.6-30B-A3B:latest")
    check setCurrentSpec("lmstudio.mlx-community/Qwen3.6-30B-A3B:latest") == ""
    check activeCurrent == "lmstudio.mlx-community/Qwen3.6-30B-A3B:latest"
    check activeProviders[0].currentModel ==
      "mlx-community/Qwen3.6-30B-A3B:latest"

  test "setProviderModels replaces a local list verbatim and reconciles current":
    discard addProvider("ollama", "", "llama3.2:latest")
    check setProviderModels("ollama", @["qwen2.5-coder:7b", "my/model:v2"]) == ""
    check activeProviders[0].models == @["qwen2.5-coder:7b", "my/model:v2"]
    check activeCurrent == "ollama.qwen2.5-coder:7b"
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "ollama.qwen2.5-coder:7b"
    check provs[0].models == @["qwen2.5-coder:7b", "my/model:v2"]

  test "look-alike local model ids survive a config round trip":
    # A local server owns its ids: `Qwen/Qwen3-8B` and `qwen3-8b` are two
    # models it serves, so neither the write nor the next parse collapses
    # them (a remote provider still folds twin spellings).
    check addProvider("ollama", "",
                      "Qwen/Qwen3-8B qwen3-8b hf.co/a/Repo-GGUF").err == ""
    check activeProviders[0].models ==
      @["Qwen/Qwen3-8B", "qwen3-8b", "hf.co/a/Repo-GGUF"]
    let (_, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check provs[0].models ==
      @["Qwen/Qwen3-8B", "qwen3-8b", "hf.co/a/Repo-GGUF"]

  test "upsertProviderRec canonicalizes a local form's empty key":
    let err = upsertProviderRec(ProviderRec(name: "lmstudio",
      url: "http://localhost:1234/v1", models: @["qwen2.5:7b"]),
      keepMissingSecrets = true)
    check err == ""
    check activeProviders.len == 1
    check activeProviders[0].key == LocalKeyDefault
    check not keyRequired(activeProviders[0])
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == "lmstudio.qwen2.5:7b"
    check provs[0].key == LocalKeyDefault

  test "upsertProviderRec edits an existing local provider keylessly":
    discard addProvider("ollama", "", "llama3.2:latest")
    let err = upsertProviderRec(ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", models: @["my/model:v2"]),
      keepMissingSecrets = true)
    check err == ""
    check activeProviders.len == 1
    check activeProviders[0].key == LocalKeyDefault
    check activeProviders[0].models == @["my/model:v2"]
    check activeCurrent == "ollama.my/model:v2"
    let (_, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check provs[0].models == @["my/model:v2"]

  test "moving a local provider to a remote url drops the placeholder key":
    discard addProvider("ollama", "", "llama3.2:latest")
    discard tryLoadStateOrEmpty(configPath())
    let err = upsertProviderRec(ProviderRec(name: "ollama",
      url: "https://api.acme.test/v1", models: @["custom-model"]),
      keepMissingSecrets = true)
    check err == ""
    check activeProviders[0].key == ""
    check keyRequired(activeProviders[0])
    let (_, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check provs[0].key == ""

  test "moving a remote provider to a local url replaces its key":
    discard upsertProviderRec(ProviderRec(name: "acme",
      url: "https://api.acme.test/v1", key: "sk-acme",
      models: @["custom-model"]), keepMissingSecrets = false)
    discard tryLoadStateOrEmpty(configPath())
    let err = upsertProviderRec(ProviderRec(name: "acme",
      url: "http://localhost:11434/v1", models: @["llama3.2:latest"]),
      keepMissingSecrets = true)
    check err == ""
    check activeProviders[0].key == LocalKeyDefault
    check not keyRequired(activeProviders[0])
    let (_, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check provs[0].key == LocalKeyDefault

  test "removeProvider drops a local provider":
    discard addProvider("ollama", "", "llama3.2:latest")
    # Callers load before editing (the providerops contract): refresh the
    # writeConfigFile baseline so the removal is seen as this session's edit.
    discard tryLoadStateOrEmpty(configPath())
    check removeProvider("ollama") == ""
    check activeProviders.len == 0
    check activeCurrent == ""
    let (cur, provs, _, loadErr) = tryLoadStateOrEmpty(configPath())
    check loadErr == ""
    check cur == ""
    check provs.len == 0

suite "config: local family and token defaults":
  var
    savedCurrent: string
    savedProviders: seq[ProviderRec]
    savedParams: seq[ParamsRec]
    savedXdg: string
    hadXdg: bool

  setup:
    savedCurrent = activeCurrent
    savedProviders = activeProviders
    savedParams = activeParams
    hadXdg = existsEnv("XDG_CONFIG_HOME")
    savedXdg = getEnv("XDG_CONFIG_HOME")
    activeCurrent = ""
    activeProviders = @[]
    activeParams = @[]

  teardown:
    activeCurrent = savedCurrent
    activeProviders = savedProviders
    activeParams = savedParams
    if hadXdg:
      putEnv("XDG_CONFIG_HOME", savedXdg)
    else:
      delEnv("XDG_CONFIG_HOME")

  test "a local profile resolves family to other by default":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      models: @["llama3"])
    let prof = buildProfile("ollama.llama3", @[rec], "")
    check prof.name == "ollama.llama3"
    check prof.family == "other"

  test "a local provider's family override wins and lowercases":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      family: " Local-Coding ", models: @["llama3"])
    let prof = buildProfile("ollama.llama3", @[rec], "")
    check prof.family == "local-coding"

  test "a local profile keeps the off-table token defaults":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      models: @["llama3"])
    let prof = buildProfile("ollama.llama3", @[rec], "")
    check effectiveContextWindow(prof) == 128_000
    check effectiveMaxOutputTokens(prof) == 8192
    check maxTokensField(prof) == "max_tokens"
    check knownGoodGeneration(prof).temperature < 0.0
    var body = %*{}
    applyGenerationDefaults(prof, body)
    check not body.hasKey("temperature")
    check body["max_tokens"].getInt == 8192

  test "a local model's heuristic window still clamps the output budget":
    let rec = ProviderRec(name: "ollama",
      url: "http://localhost:11434/v1", key: LocalKeyDefault,
      models: @["qwen3-coder:30b", "unknown-model"])
    let coder = buildProfile("ollama.qwen3-coder:30b", @[rec], "")
    check effectiveContextWindow(coder) == 262_144
    check effectiveMaxOutputTokens(coder) == 8192
    let unknown = buildProfile("ollama.unknown-model", @[rec], "")
    check effectiveContextWindow(unknown) == 128_000

  test "local family and [params] token overrides parse end to end":
    let tmp = getTempDir() / ("3code-local-defaults-" &
      $getCurrentProcessId() & ".ini")
    defer: removeFile(tmp)
    writeFile(tmp, """
[settings]
current = "ollama.llama3"

[provider]
name = "ollama"
url = "http://localhost:11434/v1"
key = "local"
family = "Local-Coding"
models = "llama3"

[params]
provider = "ollama"
model = "llama3"
temperature = "0.3"
max-tokens = "4096"
context-window = "32768"
""")
    let (cur, provs, _, _, _, _) = parseConfigFile(tmp)
    let prof = buildProfile(cur, provs, "")
    check prof.name == "ollama.llama3"
    check prof.family == "local-coding"
    check effectiveContextWindow(prof) == 32768
    check effectiveMaxOutputTokens(prof) == 4096
    var body = %*{}
    applyGenerationDefaults(prof, body)
    check body.hasKey("temperature")
    check abs(body["temperature"].getFloat - 0.3) < 1e-6
    check body["max_tokens"].getInt == 4096

  test "[params] context-window alone clamps the default output budget":
    let tmp = getTempDir() / ("3code-local-window-" &
      $getCurrentProcessId() & ".ini")
    defer: removeFile(tmp)
    writeFile(tmp, """
[settings]
current = "ollama.llama3"

[provider]
name = "ollama"
url = "http://localhost:11434/v1"
key = "local"
models = "llama3"

[params]
provider = "ollama"
context-window = "4096"
""")
    let (cur, provs, _, _, _, _) = parseConfigFile(tmp)
    let prof = buildProfile(cur, provs, "")
    check effectiveContextWindow(prof) == 4096
    check effectiveMaxOutputTokens(prof) == 4096
    check maxTokensField(prof) == "max_tokens"

  test "localDefaultsLine surfaces the off-table token defaults":
    let line = localDefaultsLine()
    check line.contains("128k context")
    check line.contains("8192 max output")
    check line.contains("no temperature")
    check line.contains("[params] overrides")
