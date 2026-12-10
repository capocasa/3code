discard """
  disabled: "win"
  ## tty tests are POSIX-only by convention (ConPTY timing); the repro
  ## needs the turn to hold while the tool runs.
"""
## A mid-turn `:sandbox` command must not strand the turn. Safe commands
## (`:sandbox show`) run inline and never count as queued input; the
## policy verbs (`:sandbox allow ...`) defer to the turn boundary and then
## append their own note as a user message. Either way the yielded tool
## results are still owed to the model, so the drain must send it back in.
import std/[json, os, times, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = tempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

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
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
  ]

proc toolReply(name, argsJson: string): JsonNode =
  %*{"role": "assistant", "preStreamDelayMs": 50, "content": "",
     "tool_calls": [{"id": "c1", "type": "function",
       "function": {"name": name, "arguments": argsJson}}],
     "usage": {"promptTokens": 100, "completionTokens": 5,
               "totalTokens": 105, "cachedTokens": 0}}

proc textReply(text, marker: string): JsonNode =
  %*{"role": "assistant", "preStreamDelayMs": 50,
     "content": text, "contentChunks": [text],
     "markerPath": marker,
     "usage": {"promptTokens": 100, "completionTokens": 5,
               "totalTokens": 105, "cachedTokens": 0}}

proc midTurnSandbox(label, cmd, receipt: string) =
  ## Run a turn whose first reply is a slow bash call, type `cmd` while it
  ## runs, and prove the model's follow-up call goes out afterwards.
  let root = newFixture(label)
  writeConfiguredProvider(root)
  let marker = root / "run" / "followup_marker"
  writeFile(root / "run" / "stub_responses.json", $(%*[
    toolReply("bash", """{"command": "sleep 2"}"""),
    textReply("AFTER_TOOL_CALL", marker),
  ]))
  let tty = newTtySession(ensureStubBinary(), args = ["-x", "-i"],
                          cwd = root / "run", env = stubEnv(root))
  defer: tty.close()
  tty.expect "❯"
  tty.send "go"
  tty.send "\n"
  sleep(700)
  tty.send cmd
  tty.send "\n"
  tty.expectInHistory receipt
  tty.expectInHistory "AFTER_TOOL_CALL", timeoutMs = 15000
  check fileExists(marker)
  tty.expectPromptLive()
  tty.expectAlive()
  tty.send ":q\n"
  tty.expectExit(0)

suite "mid-turn :sandbox keeps the turn":
  test "safe `:sandbox` show runs inline and the turn continues":
    midTurnSandbox("sandbox_safe", ":sandbox", "▤")

  test "the deferred policy verb still sends the model back in":
    midTurnSandbox("sandbox_verb", ":sandbox allow /tmp/sb-midturn-allow",
                   "allow")
