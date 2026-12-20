discard """
  # Spawns the 3code binary for the end-to-end exit-code checks; the
  # in-process validateConfig checks run everywhere.
  disabled: "win"
"""
import std/[os, osproc, strtabs, strutils, tables, times, unittest]
import threecode/config

const binName = when defined(windows): "3code.exe" else: "3code"

proc binPath(): string = getCurrentDir() / binName

const ProbeTimeoutMs = 30_000
  ## A config-error probe answers in milliseconds; anything slower is a
  ## wedged child, and its case fails instead of stalling the file.

suite "config validation: schema (in-process)":
  const P = "/tmp/cfg.ini"

  test "clean config returns empty string":
    let entries = @[
      ("settings", "current", "p.m", 2),
      ("provider", "name", "x", 5),
      ("provider", "url", "https://api.x.com", 6),
      ("provider", "key", "sk-x", 7),
      ("provider", "models", "m1 m2", 8),
      ("search", "engine", "brave", 11),
      ("search", "brave-key", "bk", 12),
      ("colors", "bright-white", "\\x1b[37m", 15),
      ("colors", "bright-white-light", "\\x1b[30m", 16),
    ]
    check validateConfig(P, entries) == ""

  test "unknown section is reported with path:line":
    let entries = @[("foo", "bar", "baz", 3)]
    let m = validateConfig(P, entries)
    check m == P & ":3: unknown section [foo]"

  test "unknown key in [settings] warns instead of erroring":
    let entries = @[("settings", "foo", "bar", 4)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":4: unknown key 'foo' in [settings] (ignored)"]

  test "unknown key in [search] warns instead of erroring":
    let entries = @[("search", "foo", "bar", 4)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":4: unknown key 'foo' in [search] (ignored)"]

  test "unknown key in [colors] warns instead of erroring":
    let entries = @[("colors", "hot-pink", "\\x1b[31m", 3)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":3: unknown key 'hot-pink' in [colors] (ignored)"]

  test "unknown key in [provider] warns instead of erroring":
    let entries = @[("provider", "foo", "bar", 4)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":4: unknown key 'foo' in [provider] (ignored)"]

  test "every unknown key warns and real errors still surface":
    let entries = @[
      ("settings", "foo", "x", 2),
      ("settings", "bar", "y", 3),
      ("settings", "notify", "maybe", 4),
    ]
    check configWarnings(P, entries).len == 2
    let m = validateConfig(P, entries)
    check m == P & ":4: bad value 'maybe' for 'notify' " &
          "(expected on/off/true/false/yes/no/1/0)"

  test "unknown key with an empty value warns only":
    let entries = @[("settings", "foo", "", 2)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries).len == 1

  test "permitted [colors] -light suffix is accepted":
    let entries = @[("colors", "off-white-light", "\\x1b[38;5;238m", 3)]
    check validateConfig(P, entries) == ""

  test "unknown search engine value is reported":
    let entries = @[("search", "engine", "foo", 3)]
    let m = validateConfig(P, entries)
    check m == P & ":3: unknown search engine 'foo' (expected one of: exa, parallel, brave)"

  test "permitted search engines are accepted":
    for eng in ["exa", "parallel", "brave", "Brave", "EXA"]:
      let entries = @[("search", "engine", eng, 3)]
      check validateConfig(P, entries) == ""

  test "unknown tone value is reported":
    for key in ["tone", "mode"]:
      let entries = @[("settings", key, "purple", 3)]
      let m = validateConfig(P, entries)
      check m == P & ":3: unknown tone 'purple' (expected one of: auto, dark, light)"

  test "permitted tone values are accepted":
    for md in ["auto", "dark", "light", "bright", "Light"]:
      for key in ["tone", "mode"]:
        let entries = @[("settings", key, md, 3)]
        check validateConfig(P, entries) == ""

  test "bad boolean value for notify is reported":
    let entries = @[("settings", "notify", "maybe", 3)]
    let m = validateConfig(P, entries)
    check m == P & ":3: bad value 'maybe' for 'notify' (expected on/off/true/false/yes/no/1/0)"

  test "bad boolean value for streaming is reported":
    let entries = @[("settings", "streaming", "perhaps", 3)]
    let m = validateConfig(P, entries)
    check "bad value 'perhaps' for 'streaming'" in m

  test "bad boolean value for sandbox is reported":
    let entries = @[("settings", "sandbox", "sometimes", 3)]
    let m = validateConfig(P, entries)
    check "bad value 'sometimes' for 'sandbox'" in m

  test "bad boolean value for tab-title is reported":
    let entries = @[("settings", "tab-title", "maybe", 3)]
    let m = validateConfig(P, entries)
    check "bad value 'maybe' for 'tab-title'" in m

  test "allow-empty-prompt and allow_empty_prompt are permitted keys":
    let entries = @[
      ("settings", "allow-empty-prompt", "off", 3),
      ("settings", "allow_empty_prompt", "off", 4)
    ]
    check validateConfig(P, entries) == ""

  test "bad boolean value for allow-empty-prompt is reported":
    let entries = @[("settings", "allow-empty-prompt", "maybe", 3)]
    let m = validateConfig(P, entries)
    check "bad value 'maybe' for 'allow-empty-prompt'" in m

  test "bad boolean value for patient_retry is reported":
    let entries = @[("settings", "patient_retry", "maybe", 3)]
    let m = validateConfig(P, entries)
    check "bad value 'maybe' for 'patient_retry'" in m

  test "permitted boolean values are accepted":
    for b in ["on", "off", "true", "false", "yes", "no", "1", "0",
              "ON", "Off", "True"]:
      let entries = @[("settings", "notify", b, 3)]
      check validateConfig(P, entries) == ""

  test "empty value is reported":
    let entries = @[("provider", "url", "", 4)]
    let m = validateConfig(P, entries)
    check m == P & ":4: empty value for 'url' in [provider]"

  test "whitespace-only value is reported as empty":
    let entries = @[("provider", "url", "   ", 4)]
    let m = validateConfig(P, entries)
    check m == P & ":4: empty value for 'url' in [provider]"

  test "first violation wins (section before key)":
    let entries = @[
      ("foo", "bar", "baz", 3),
      ("settings", "bad", "x", 5),
    ]
    let m = validateConfig(P, entries)
    check m == P & ":3: unknown section [foo]"

  test "auto-update is a permitted settings key":
    let entries = @[("settings", "auto-update", "true", 3)]
    check validateConfig(P, entries) == ""

  test "auto_update warns as an unknown key":
    let entries = @[("settings", "auto_update", "true", 3)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":3: unknown key 'auto_update' in [settings] (ignored)"]

  test "sandbox_enabled is a permitted settings key":
    let entries = @[("settings", "sandbox_enabled", "off", 3)]
    check validateConfig(P, entries) == ""

  test "patient_retry and patient-retry are permitted settings keys":
    let entries = @[
      ("settings", "patient_retry", "off", 3),
      ("settings", "patient-retry", "on", 4)
    ]
    check validateConfig(P, entries) == ""

  test "bash_path and bash-path are permitted settings keys":
    let entries = @[
      ("settings", "bash_path", "C:\\bash.exe", 3),
      ("settings", "bash-path", "C:\\bash.exe", 4),
    ]
    check validateConfig(P, entries) == ""

  test "user_agent and user-agent are permitted settings keys":
    let entries = @[
      ("settings", "user_agent", "3code $version", 3),
      ("settings", "user-agent", "3code-test", 4),
    ]
    check validateConfig(P, entries) == ""

  test "bash is a permitted settings key":
    let entries = @[
      ("settings", "bash", "auto", 3),
      ("settings", "bash", "/usr/local/bin/bash", 4),
    ]
    check validateConfig(P, entries) == ""

  test "model_prefix is a permitted provider key":
    let entries = @[("provider", "model_prefix", "openai/", 4)]
    check validateConfig(P, entries) == ""

  test "family and reasoning and reasonings are permitted provider keys":
    let entries = @[
      ("provider", "family", "glm", 4),
      ("provider", "reasoning", "high", 5),
      ("provider", "reasonings", "low medium high", 6),
    ]
    check validateConfig(P, entries) == ""

  test "family accepts one relative filename component, mixed case included":
    # Shape only: lowercase happens when the value is stored, not here.
    # Built-in names (other, glm, gpt-oss, 0xalpha) must stay legal.
    for name in ["local-coding", "Local-Coding", "LOCAL-CODING",
                 "glm", "GLM", "other", "Other", "gpt-oss", "GPT-OSS",
                 "0xalpha", "local.coding", "local_coding", "a",
                 "  local-coding  "]:
      let entries = @[("provider", "family", name, 4)]
      check validateConfig(P, entries) == ""

  test "family rejects separators, dotdot, dot, and absolute paths":
    proc familyErr(value: string, line = 4): string =
      P & ":" & $line & ": bad value '" & value & "' for 'family' " &
        "in [provider] (expected a single relative filename " &
        "component like local-coding)"
    for bad in ["/", "\\", "..", ".", "/etc/passwd", "foo/bar",
                "foo\\bar", "../secret", "./local-coding",
                "C:\\Windows", "C:/Windows", "\\\\server\\share",
                "local coding", "-leading", ".hidden", "foo/../bar",
                "local-coding/extra", "foo:bar", "*star", " .. "]:
      let entries = @[("provider", "family", bad, 9)]
      check validateConfig(P, entries) == familyErr(bad, 9)

  test "empty family is the empty-value error and stays unset":
    # A blank line is not an override and not a filename. Absence of the
    # key is what leaves family unset; an explicit empty value is still
    # a schema error, same as any other present-but-blank provider key.
    for blank in ["", "   "]:
      let entries = @[("provider", "family", blank, 4)]
      check validateConfig(P, entries) ==
        P & ":4: empty value for 'family' in [provider]"

  test "clean [params] entries are accepted":
    let entries = @[
      ("params", "provider", "zai", 7),
      ("params", "model", "glm-5.2", 8),
      ("params", "model", "", 9),
      ("params", "temperature", "0.4", 10),
      ("params", "max-tokens", "16384", 11),
      ("params", "max_tokens", "4096", 12),
      ("params", "think-back", "turn", 13),
      ("params", "think_back", "all", 14),
      ("params", "context-window", "250000", 15),
      ("params", "context_window", "128000", 16),
    ]
    check validateConfig(P, entries) == ""

  test "empty provider in [params] is reported":
    let entries = @[("params", "provider", "", 7)]
    let m = validateConfig(P, entries)
    check m == P & ":7: empty value for 'provider' in [params]"

  test "unknown key in [params] warns instead of erroring":
    let entries = @[("params", "top_p", "0.9", 7)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":7: unknown key 'top_p' in [params] (ignored)"]

  test "non-numeric temperature is reported":
    let entries = @[("params", "temperature", "warm", 8)]
    let m = validateConfig(P, entries)
    check m == P & ":8: bad value 'warm' for 'temperature' " &
          "in [params] (expected a number like 0.4)"

  test "non-integer max-tokens is reported":
    let entries = @[("params", "max-tokens", "lots", 9)]
    let m = validateConfig(P, entries)
    check m == P & ":9: bad value 'lots' for 'max-tokens' " &
          "in [params] (expected a whole number of tokens)"

  test "unknown think-back mode is reported":
    let entries = @[("params", "think-back", "sometimes", 10)]
    let m = validateConfig(P, entries)
    check m == P & ":10: unknown think-back mode 'sometimes' " &
          "(expected one of: none, turn, all)"

suite "config validation: network-quiet-timeout":
  const P = "/tmp/cfg.ini"

  proc quietErr(key, value: string; line = 4): string =
    P & ":" & $line & ": bad value '" & value & "' for '" & key &
      "' in [settings] (expected a non-negative whole number of " &
      "seconds whose millisecond form fits in an int; 0 means unlimited)"

  test "both spellings are permitted and not unknown-key warnings":
    for key in ["network-quiet-timeout", "network_quiet_timeout"]:
      let entries = @[("settings", key, "300", 3)]
      check validateConfig(P, entries) == ""
      check configWarnings(P, entries).len == 0

  test "0, a positive integer, and the millisecond boundary are accepted":
    for value in ["0", "7200", "  300  ", $(high(int) div 1000)]:
      let entries = @[("settings", "network-quiet-timeout", value, 4)]
      check validateConfig(P, entries) == ""

  test "negative is rejected":
    for bad in ["-1", "-5", " -2 "]:
      let entries = @[("settings", "network-quiet-timeout", bad, 4)]
      check validateConfig(P, entries) == quietErr("network-quiet-timeout", bad)

  test "non-integer is rejected":
    for bad in ["1.5", "300s", "lots", "1e3", "7200.0", "+"]:
      let entries = @[("settings", "network_quiet_timeout", bad, 6)]
      check validateConfig(P, entries) == quietErr("network_quiet_timeout", bad, 6)

  test "millisecond overflow and parseInt overflow are rejected":
    let over = $(high(int) div 1000 + 1)
    let huge = $high(int)
    let unparsable = "99999999999999999999"
    for bad in [over, huge, unparsable]:
      let entries = @[("settings", "network-quiet-timeout", bad, 8)]
      check validateConfig(P, entries) == quietErr("network-quiet-timeout", bad, 8)

  test "empty and whitespace are the empty-value error":
    for blank in ["", "   "]:
      let entries = @[("settings", "network-quiet-timeout", blank, 4)]
      check validateConfig(P, entries) ==
        P & ":4: empty value for 'network-quiet-timeout' in [settings]"

suite "config validation: end-to-end exit code":
  var tmp = ""

  setup:
    tmp = getTempDir() / ("3code-cfgval-" & $getCurrentProcessId() & ".ini")

  teardown:
    removeFile(tmp)

  proc runWithConfig(content: string): tuple[output: string, exitCode: int] =
    writeFile(tmp, content)
    # Point 3code at the temp config via an isolated XDG_CONFIG_HOME so it
    # reads only this file. The binary loads ~/.config/3code/config under
    # XDG_CONFIG_HOME, so we place it at <tmpdir>/3code/config.
    let cfgDir = getTempDir() / ("3code-cfgval-xdg-" & $getCurrentProcessId())
    createDir(cfgDir / "3code")
    copyFile(tmp, cfgDir / "3code" / "config")
    defer: removeDir(cfgDir)
    # A prompt argument forces a config load (parseConfigFile) before any
    # turn work; a bad config dies at load with ExitConfig (3). Run in an
    # isolated cwd so the dir lock (acquired before config load) doesn't
    # collide with a real 3code session in the test runner's cwd.
    let workDir = getTempDir() / ("3code-cfgval-cwd-" & $getCurrentProcessId())
    createDir(workDir)
    defer: removeDir(workDir)
    # Redirected to a file rather than piped: a child that wedges (a
    # preloaded sandbox shim denying its own config read, say) must not
    # leave the reader blocked on a pipe that never closes. `exec` makes
    # the shell replace itself, so the handle we time out on is 3code
    # itself and the kill reaches the process that is spinning.
    let logPath = workDir / "probe.log"
    var env = newStringTable(modeCaseSensitive)
    for k, v in envPairs(): env[k] = v
    env["XDG_CONFIG_HOME"] = cfgDir
    let p = startProcess("exec " & binPath().quoteShell & " hi >" &
                         logPath.quoteShell & " 2>&1",
                         workingDir = workDir, env = env,
                         options = {poEvalCommand, poUsePath})
    var exitCode = 0
    var wedged = false
    let deadline = epochTime() + ProbeTimeoutMs.float / 1000
    while p.running:
      if epochTime() > deadline:
        wedged = true
        p.terminate()
        if p.running: p.kill()
        break
      sleep(10)
    exitCode = if wedged: -1 else: p.waitForExit()
    p.close()
    var output = ""
    try: output = readFile(logPath)
    except CatchableError: discard
    if wedged:
      # A wedged child fails the case instead of hanging the whole file:
      # the case reports what it printed before it stopped answering.
      output &= "\n[test harness] 3code hi did not exit within " &
                $(ProbeTimeoutMs div 1000) & "s; killed"
    (output, exitCode)

  test "bad section exits with ExitConfig (3)":
    let r = runWithConfig("[foo]\nbar = \"baz\"\n")
    check r.exitCode == 3
    check "unknown section [foo]" in r.output

  test "unknown settings key warns instead of dying at load":
    let r = runWithConfig("[settings]\ncurrent = \"p.m\"\nfoo = \"bar\"\n")
    check "warning" in r.output
    check "unknown key 'foo' in [settings] (ignored)" in r.output
    # Startup proceeded past the config schema: the exit-3 is the missing
    # provider, not the unknown key.
    check r.exitCode == 3
    check "no [provider] section" in r.output

  test "bad search engine exits with ExitConfig (3)":
    let r = runWithConfig("[search]\nengine = \"foo\"\n")
    check r.exitCode == 3
    check "unknown search engine 'foo'" in r.output

  test "empty value exits with ExitConfig (3)":
    let r = runWithConfig("[provider]\nname = \"x\"\nurl = \"\"\n")
    check r.exitCode == 3
    check "empty value for 'url'" in r.output

  test "[shortcuts] unknown command warns and is dropped":
    let r = runWithConfig("[settings]\ncurrent = \"p.m\"\n\n[shortcuts]\nfoo = \"CtrlC\"\ncancel = \"CtrlG\"\n")
    check "unknown key 'foo' in [shortcuts] (ignored)" in r.output
    check r.exitCode == 3
    check "no [provider] section" in r.output

  test "[shortcuts] unknown key spec rejected":
    let r = runWithConfig("[settings]\ncurrent = \"p.m\"\n\n[shortcuts]\ncancel = \"MetaX\"\n")
    check r.exitCode == 3
    check "invalid shortcut value" in r.output

  test "[params] unknown key warns instead of dying at load":
    let r = runWithConfig("[settings]\ncurrent = \"p.m\"\n\n[params]\nprovider = \"zai\"\ntop_p = \"0.9\"\n")
    check "unknown key 'top_p' in [params] (ignored)" in r.output
    check r.exitCode == 3
    check "no [provider] section" in r.output

suite "config validation: [shortcuts] schema (in-process)":
  const P = "/tmp/cfg-shortcuts.ini"

  test "shortcuts accepted with valid command and key spec":
    let entries = @[
      ("settings", "current", "p.m", 2),
      ("shortcuts", "cancel", "CtrlC", 5),
      ("shortcuts", "clear", "ESC", 6),
      ("shortcuts", "home", "Home", 7),
    ]
    check validateConfig(P, entries) == ""

  test "shortcuts unknown command warns instead of erroring":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "foo", "CtrlC", 5)]
    check validateConfig(P, entries) == ""
    check configWarnings(P, entries) ==
        @[P & ":5: unknown key 'foo' in [shortcuts] (ignored)"]

  test "parseConfigFile drops unknown shortcut commands":
    let tmp = getTempDir() / "3code-cfgval-drop.ini"
    writeFile(tmp, "[shortcuts]\nfoo = \"CtrlC\"\ncancel = \"CtrlG\"\n")
    defer: removeFile(tmp)
    let (_, _, _, _, _, shortcuts) = parseConfigFile(tmp)
    check not shortcuts.hasKey("foo")
    check shortcuts["cancel"] == "CtrlG"
    check activeConfigWarnings.len == 1
    check "unknown key 'foo' in [shortcuts] (ignored)" in activeConfigWarnings[0]

  test "shortcuts invalid key spec rejected":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "cancel", "MetaX", 5)]
    let m = validateConfig(P, entries)
    check "invalid shortcut value" in m

  test "shortcuts empty value allowed":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "clear", "", 5)]
    check validateConfig(P, entries) == ""

  test "shortcuts chord spec accepted":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "edit-in-editor", "AltE CtrlX>CtrlE", 5)]
    check validateConfig(P, entries) == ""

  test "shortcuts Cmd and Super key names accepted":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "end", "CmdRight SuperLeft", 5)]
    check validateConfig(P, entries) == ""

  test "ask answer commands rebind per action in [shortcuts]":
    # allow / allow-dir / deny are first-class shortcut commands:
    # each validates and parses on its own, an unbind is accepted,
    # and a bad spec for one is rejected like any other command.
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "allow", "CmdG", 5),
                    ("shortcuts", "allow-dir", "AltB", 6),
                    ("shortcuts", "deny", "Ctrl4", 7)]
    check validateConfig(P, entries) == ""
    let tmp = getTempDir() / "3code-cfgval-ask.ini"
    writeFile(tmp, "[shortcuts]\nallow = \"CmdG\"\nallow-dir = \"\"\ndeny = \"Ctrl4\"\n")
    defer: removeFile(tmp)
    let (_, _, _, _, _, shortcuts) = parseConfigFile(tmp)
    check shortcuts["allow"] == "CmdG"
    check shortcuts["allow-dir"] == ""
    check shortcuts["deny"] == "Ctrl4"
    let bad = @[("settings", "current", "p.m", 2),
                ("shortcuts", "allow", "MetaX", 5)]
    check "invalid shortcut value" in validateConfig(P, bad)

  test "shortcuts chord with a bad member rejected":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "cancel", "CtrlX>MetaX", 5)]
    check "invalid shortcut value" in validateConfig(P, entries)

  test "shortcuts Double chord rejected":
    let entries = @[("settings", "current", "p.m", 2),
                    ("shortcuts", "cancel", "DoubleCtrlX>CtrlE", 5)]
    check "invalid shortcut value" in validateConfig(P, entries)
