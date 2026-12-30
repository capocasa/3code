## `:setting`: change any `[settings]` key live and persist it to the
## config file, sharing the file parser's schema validation and the
## existing write path.

import std/[json, os, strutils, tables, unittest]
import threecode/[config, dirsettings, minline, runtime, types, ui, util,
  vim]

proc withSettingState(body: proc ()) =
  ## Snapshot the process globals a `:setting` test can move and put them
  ## back whatever the body did.
  let saved = snapshotSettings()
  let (savedCurrent, savedProviders, savedLayers, savedCleared) =
    (activeCurrent, activeProviders, configLayers, configCleared)
  let tmp = getTempDir() / "3code-test-setting.ini"
  removeFile(tmp)
  clearConfigLayers(tmp)
  activeCurrent = "test.model-a"
  activeProviders = @[ProviderRec(name: "test",
    url: "https://api.test.com", key: "sk-test", models: @["model-a"])]
  body()
  restoreSettings(saved)
  activeExtraConf = @[]
  activeCurrent = savedCurrent
  activeProviders = savedProviders
  configLayers = savedLayers
  configCleared = savedCleared
  removeFile(tmp)

suite "setting value schema":
  test "accepts legal values":
    check validateSettingValue("notify", "off") == ""
    check validateSettingValue("max_timeout", "900") == ""
    check validateSettingValue("tone", "dark") == ""
    check validateSettingValue("editing-mode", "vim") == ""
    check validateSettingValue("dirconfig", "user") == ""
    check validateSettingValue("verifier_model", "test.model-a") == ""

  test "rejects bad values with the parser's words":
    check "bad value 'maybe'" in validateSettingValue("notify", "maybe")
    check "whole number of seconds" in
      validateSettingValue("max_timeout", "lots")
    check "whole number of lines, 1 or more" in
      validateSettingValue("banner_lines", "0")
    check "unknown tone" in validateSettingValue("tone", "blue")
    check "unknown editing mode" in
      validateSettingValue("editing-mode", "nano")
    check "expected provider.model" in
      validateSettingValue("verifier_model", "no-dot")
    check "expected one of: project, user" in
      validateSettingValue("dirconfig", "elsewhere")

suite "setSetting applies live":
  test "boolean, integer and enum keys":
    withSettingState:
      check setSetting("notify", "off") == ""
      check not notifyEnabled
      check settingValue("notify") == "off"
      check setSetting("max_timeout", "900") == ""
      check maxTimeoutSetting == 900
      check settingValue("max_timeout") == "900"
      check setSetting("tone", "light") == ""
      check colorModePref == cmLight
      check settingValue("tone") == "light"
      check setSetting("banner_lines", "4") == ""
      check bannerLinesSetting == 4
      check setSetting("network-quiet-timeout", "0") == ""
      check networkQuietTimeoutSetting == 0
      check setSetting("system-command-prefixes", ":/") == ""
      check commandPrefixes == ":/"

  test "aliases resolve to the same global":
    withSettingState:
      check setSetting("sandbox_enabled", "off") == ""
      check not sandboxEnabled
      check settingValue("sandbox_enabled") == "off"
      check setSetting("mode", "dark") == ""
      check colorModePref == cmDark
      check settingValue("tone") == "dark"

  test "editing-mode reconfigures the keymap":
    withSettingState:
      vim.editingMode = vim.emReadline
      check setSetting("editing-mode", "vim") == ""
      check vim.editingMode == vim.emVim
      check settingValue("editing-mode") == "vim"
      check setSetting("editing-mode", "readline") == ""
      check vim.editingMode == vim.emReadline

  test "non-dedicated keys move their globals":
    withSettingState:
      check setSetting("bash", "/bin/zsh") == ""
      check bashSourcePref == "/bin/zsh"
      check setSetting("bash_path", "/opt/bash") == ""
      check bashPathOverride == "/opt/bash"
      check setSetting("limitproviders", "test, openrouter") == ""
      check providerWhitelist == @["test", "openrouter"]
      check settingValue("limitproviders") == "test, openrouter"
      check setSetting("auto-update", "off") == ""
      check autoUpdateSetting == "off"
      check settingValue("auto-update") == "off"

  test "verifier_model enables the verifier like the parse does":
    withSettingState:
      verifierEnabled = false
      verifierExplicitSeen = false
      verifierModelSpec = ""
      check setSetting("verifier_model", "test.model-a") == ""
      check verifierModelSpec == "test.model-a"
      check verifierEnabled

  test "runtime knobs land in the runtime store":
    withSettingState:
      check setSetting("rpc", "off") == ""
      check runtime.get("rpc") == "off"
      check settingValue("rpc") == "off"

  test "rejects unknown keys, empty values and current":
    withSettingState:
      check "unknown setting: nope" in setSetting("nope", "on")
      check "empty value" in setSetting("notify", "  ")
      check ":model" in setSetting("current", "test.model-a")

suite "setSetting persists to disk":
  test "every class of key round-trips through the config file":
    withSettingState:
      check setSetting("notify", "off") == ""
      check setSetting("max_timeout", "900") == ""
      check setSetting("editing-mode", "both") == ""
      check setSetting("bash", "/bin/zsh") == ""
      check setSetting("bash_path", "/opt/bash") == ""
      check setSetting("limitproviders", "test") == ""
      check setSetting("auto-update", "off") == ""
      check setSetting("rpc", "off") == ""
      writeConfigFile(configPath(), activeCurrent, activeProviders)
      let body = readFile(configPath())
      check "notify = \"off\"" in body
      check "max_timeout = 900" in body
      check "editing-mode = \"both\"" in body
      check "bash = \"/bin/zsh\"" in body
      check "bash_path = \"/opt/bash\"" in body
      check "limitproviders = \"test\"" in body
      check "auto-update = \"off\"" in body
      check "rpc = \"off\"" in body
      # A fresh parse lands on the same live values.
      notifyEnabled = true
      maxTimeoutSetting = 0
      vim.editingMode = vim.emReadline
      bashSourcePref = ""
      bashPathOverride = ""
      providerWhitelist = @[]
      autoUpdateSetting = ""
      runtime.put("rpc", "on")
      discard parseConfigFile(configPath())
      check not notifyEnabled
      check maxTimeoutSetting == 900
      check vim.editingMode == vim.emBoth
      check bashSourcePref == "/bin/zsh"
      check bashPathOverride == "/opt/bash"
      check providerWhitelist == @["test"]
      check autoUpdateSetting == "off"
      check runtime.get("rpc") == "off"

  test "defaults are omitted again after being reset":
    withSettingState:
      check setSetting("editing-mode", "vim") == ""
      check setSetting("editing-mode", "readline") == ""
      check setSetting("bash", "/bin/zsh") == ""
      check setSetting("bash", "auto") == ""
      writeConfigFile(configPath(), activeCurrent, activeProviders)
      let body = readFile(configPath())
      check "editing-mode" notin body
      check "bash = " notin body

  test "an unset non-dedicated key never leaks into the user config":
    withSettingState:
      providerWhitelist = @["test"]
      writeConfigFile(configPath(), activeCurrent, activeProviders)
      check "limitproviders" notin readFile(configPath())

  test "parsed non-dedicated lines round-trip on an unrelated write":
    withSettingState:
      writeFile(configPath(), "[settings]\ncurrent = \"test.model-a\"\n" &
        "bash = \"/bin/zsh\"\nediting-mode = \"both\"\n" &
        "limitproviders = \"test\"\nauto-update = \"off\"\n")
      discard parseConfigFile(configPath())
      writeConfigFile(configPath(), activeCurrent, activeProviders)
      let body = readFile(configPath())
      check "bash = \"/bin/zsh\"" in body
      check "editing-mode = \"both\"" in body
      check "auto-update = \"off\"" in body
      # limitproviders is never written by 3code on its own.
      check "limitproviders" notin body

  test "a reset key does not resurrect its old file line":
    withSettingState:
      writeFile(configPath(), "[settings]\ncurrent = \"test.model-a\"\n" &
        "editing-mode = \"vim\"\n")
      discard parseConfigFile(configPath())
      check setSetting("editing-mode", "readline") == ""
      writeConfigFile(configPath(), activeCurrent, activeProviders)
      check "editing-mode" notin readFile(configPath())

suite ":setting command":
  var messages = %* []
  var session = Session()
  var prof = Profile()
  var editor: LineEditor

  setup:
    messages = %*[{"role": "system", "content": "s"}]
    session = Session()
    prof = Profile()

  test "sets, shows and lists":
    withSettingState:
      let set1 = handleCommandResult(":setting streaming off", messages,
        session, prof, editor)
      check set1.recognized and set1.ok
      check not streamingEnabled
      check "streaming = \"off\"" in readFile(configPath())
      let show = handleCommandResult(":setting streaming", messages, session,
        prof, editor)
      check show.ok and "streaming = off" in show.body
      let list = handleCommandResult(":setting", messages, session, prof,
        editor)
      check list.ok and "max_timeout" in list.body and "tone" in list.body

  test "quoted values keep their spaces":
    withSettingState:
      let r = handleCommandResult(":setting bash_path \"/my bash/bin/sh\"",
        messages, session, prof, editor)
      check r.ok
      check bashPathOverride == "/my bash/bin/sh"
      check "bash_path = \"/my bash/bin/sh\"" in readFile(configPath())

  test "unknown key and bad value are errors that touch nothing":
    withSettingState:
      let bad = handleCommandResult(":setting nope on", messages, session,
        prof, editor)
      check bad.recognized and "unknown setting" in bad.body
      let val = handleCommandResult(":setting max_timeout soon", messages,
        session, prof, editor)
      check val.recognized and "whole number of seconds" in val.body
      check maxTimeoutSetting == 0
      check not fileExists(configPath())

  test "classification: reads are safe, writes queue":
    check classifyCommand(":setting") == ckSafeImmediate
    check classifyCommand(":setting notify") == ckSafeImmediate
    check classifyCommand(":setting notify off") == ckMutating
