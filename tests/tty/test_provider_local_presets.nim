## The `:provider add` wizard advertises the local-server presets
## (ollama, lmstudio, vllm, llamacpp) on their own `local:` line beneath
## the known-good `supported:` list. Local models are the second provider
## category: supported and ungated, but never mixed into the curated
## list the user reads as known-good.

import std/[os, strutils, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "run")

proc writeConfiguredProvider(root: string) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc stubEnv(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
  ]

suite "provider wizard: local presets line":
  test ":provider add lists local presets apart from supported":
    let root = newFixture("local_presets")
    writeConfiguredProvider(root)
    let stub = ensureStubBinary()
    # Wide enough for the whole `local:` line to land on one grid row.
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root),
                            cols = 240, rows = 60,
                            keepHistory = false)
    defer: tty.close()

    tty.expect "❯"
    tty.send ":provider add"
    tty.send "\r"
    tty.expect "supported:"
    tty.drain(300)

    let rows = tty.rows()
    var supportedIdx = -1
    var localIdx = -1
    for i, row in rows:
      if supportedIdx < 0 and row.contains("supported:"): supportedIdx = i
      if localIdx < 0 and row.strip().startsWith("local: "): localIdx = i
    check supportedIdx >= 0
    check localIdx > supportedIdx

    # The curated list must not gain local presets.
    for i in supportedIdx ..< localIdx:
      check not rows[i].contains("ollama")
      check not rows[i].contains("lmstudio")

    # The local line names each preset with its base url.
    let localRow = rows[localIdx]
    check localRow.contains("ollama (http://localhost:11434/v1)")
    check localRow.contains("lmstudio (http://localhost:1234/v1)")
    check localRow.contains("vllm (http://localhost:8000/v1)")
    check localRow.contains("llamacpp (http://localhost:8080/v1)")

    tty.send "\x03"
    tty.drain(300)
    tty.expect "❯"
    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test ":provider edit a local server edits url and skips the key":
    # The edit path is ungated for the second category: the url field is
    # editable without --experimental, no api key is asked for, and a
    # typed model id is accepted verbatim.
    let root = newFixture("local_edit")
    createDir(root / "xdg" / "3code")
    writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[provider]
name = "lanbox"
url = "http://127.0.0.1:9/v1"
key = "local"
models = "llama3.2:latest"
""")
    let stub = ensureStubBinary()
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root),
                            cols = 200, rows = 60,
                            keepHistory = false)
    defer: tty.close()

    tty.expect "❯"
    tty.send ":provider edit lanbox"
    tty.send "\r"
    tty.expect "editing 'lanbox'"
    tty.expect "name [lanbox]"
    tty.send "\r"
    tty.expect "url [http://127.0.0.1:9/v1]"
    tty.send "http://127.0.0.1:10/v1"
    tty.send "\r"
    tty.expect "models ["
    tty.send "Qwen/Qwen3-8B"
    tty.send "\r"
    tty.expect "family [other]"
    tty.expect "local defaults:"
    tty.send "\r"
    tty.expect "updated lanbox"
    tty.drain(300)
    tty.expectNo "api key"
    tty.expectNo "--experimental"

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

    let cfg = readFile(root / "xdg" / "3code" / "config")
    check cfg.contains("http://127.0.0.1:10/v1")
    check cfg.contains("Qwen/Qwen3-8B")
    check cfg.contains("key = \"local\"")
    check cfg.contains("family = \"other\"")

  test ":provider add ollama completes without --experimental":
    let root = newFixture("local_preset_add")
    writeConfiguredProvider(root)
    let stub = ensureStubBinary()
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root),
                            keepHistory = false)
    defer: tty.close()

    tty.expect "❯"
    tty.send ":provider add ollama"
    tty.send "\r"
    # The preset url is unreachable, and the model list probe can stall for
    # both of its timeouts before the wizard asks (a refused loopback
    # connect is not instant on Windows), so wait for the prompt itself
    # instead of the `fetching models...` hint.
    tty.expect "models (space-sep.)", timeoutMs = 90_000
    tty.send "llama3"
    tty.send "\r"
    tty.expect ".3code/<family>.txt overrides the prompt"
    tty.expect "local defaults:"
    tty.expect "family [other]"
    tty.send "\r"
    tty.expect "added ollama"
    tty.drain(300)
    tty.expectNo "--experimental"
    tty.expectNo "not known-good"

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test ":provider add a local url needs no key and no flag":
    # A pasted loopback/LAN url is the ungated second category: the wizard
    # asks for a name and the models, never for an api key, and the
    # unreachable test port leaves the typed id accepted verbatim.
    let root = newFixture("local_url_add")
    writeConfiguredProvider(root)
    let stub = ensureStubBinary()
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root),
                            keepHistory = false)
    defer: tty.close()

    tty.expect "❯"
    tty.send ":provider add http://127.0.0.1:9/v1"
    tty.send "\r"
    tty.expect "name"
    tty.send "lanbox"
    tty.send "\r"
    tty.expect "models (space-sep.)", timeoutMs = 90_000
    tty.send "llama3.2:latest"
    tty.send "\r"
    tty.expect "family [other]"
    tty.send "\r"
    tty.expect "added lanbox"
    tty.drain(300)
    tty.expectNo "--experimental"
    tty.expectNo "api key"
    tty.expectNo "not known-good"

    tty.send ":show"
    tty.send "\r"
    tty.expect "lanbox"
    tty.drain(300)

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)

  test ":provider and :model select a configured local server ungated":
    # The second category is visible and selectable in the REPL: the
    # `:provider` listing names it, `:provider <name>` switches, `:model`
    # lists the server's ids verbatim, and no step asks for
    # --experimental.
    let root = newFixture("local_select")
    createDir(root / "xdg" / "3code")
    writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[provider]
name = "lanbox"
url = "http://127.0.0.1:11434/v1"
key = "local"
models = "Qwen/Qwen3-8B qwen3-8b"
""")
    let stub = ensureStubBinary()
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root),
                            cols = 200, rows = 60,
                            keepHistory = false)
    defer: tty.close()

    tty.expect "❯"
    tty.send ":provider"
    tty.send "\r"
    tty.expect "lanbox"
    tty.drain(300)
    tty.expectNo "--experimental"

    tty.send ":provider lanbox"
    tty.send "\r"
    tty.expect "model     "
    tty.expect "Qwen/Qwen3-8B"
    tty.drain(300)
    tty.expectNo "experimental"

    tty.send ":model"
    tty.send "\r"
    tty.expect "qwen3-8b"
    tty.drain(300)

    tty.send ":model lanbox.qwen3-8b"
    tty.send "\r"
    tty.expect "model     "
    tty.expect "qwen3-8b"
    tty.drain(300)
    tty.expectNo "experimental"

    tty.send ":q"
    tty.send "\r"
    tty.drain(300)
    tty.expectExit(0, timeoutMs = 5000)
