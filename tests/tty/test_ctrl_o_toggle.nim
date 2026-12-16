## Ctrl-O (`show-last`) is a toggle for the running tool call: the first
## press expands the live follow (`:show`), the next collapses it back to
## the capped tail (`:unshow`), and the follow's stop hint names that same
## key instead of a Ctrl+digit chord the terminal may never report.
import std/[json, os, strutils, times, unittest]
import tty_expect, stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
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

proc toolCall(id, name: string, args: JsonNode; stub: JsonNode): JsonNode =
  result = %*{
    "id": id,
    "type": "function",
    "function": {
      "name": name,
      "arguments": $args
    }
  }
  result["stub"] = stub

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_responses", val: responsesPath),
  ]

proc startStub(root: string; cols = DefaultTtyCols; rows = DefaultTtyRows): TtySession =
  newTtySession(ensureStubBinary(), args = ["-x", "-i"], cwd = root / "run",
                env = stubEnv(root, root / "run" / "stub_responses.json"),
                cols = cols, rows = rows)

suite "Ctrl-O toggles the live follow":
  test "Ctrl-O expands a running call and the next press collapses it":
    let root = newFixture("ctrl_o_toggle")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    # 14 streamed lines at 250ms: a mid-stream keystroke window long
    # enough for the press, the collapse and a re-expand.
    var stream: seq[JsonNode] = @[]
    var output = ""
    for i in 1 .. 14:
      stream.add %("toggle-" & $i)
      output.add "toggle-" & $i & "\n"
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {
        "role": "assistant",
        "content": "Running the toggle check.",
        "contentChunks": ["Running the toggle check."],
        "tool_calls": [toolCall("call_toggle", "bash", %*{
          "command": "printf 'toggle-1\\n'"
        }, %*{
          "stream": stream,
          "streamDelayMs": 250,
          "output": output,
          "code": 0
        })],
        "usage": {"promptTokens": 40, "completionTokens": 8,
                  "totalTokens": 48, "cachedTokens": 0}
      },
      {
        "role": "assistant",
        "content": "Toggle ok.",
        "contentChunks": ["Toggle ok."],
        "usage": {"promptTokens": 60, "completionTokens": 5,
                  "totalTokens": 65, "cachedTokens": 0}
      }
    ]))
    # 40 rows: the capped viewport tail (8 lines) leaves >8 streamed lines
    # behind an omitted row, so the collapse is visible on the grid.
    let tty = startStub(root, cols = 80, rows = 40)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "run it\n"
    require tty.waitForText("toggle-2", 10_000)
    # Ctrl-O mid-stream: expand, and the stop hint names the same key.
    var seen = tty.countInHistory("following T1 live")
    tty.send "\x0f"
    tty.expectNewInHistory "following T1 live · :unshow or Ctrl-O to stop", seen
    # Ctrl-O again: collapse back to the capped tail.
    seen = tty.countInHistory("stopped following T1")
    tty.send "\x0f"
    tty.expectNewInHistory "stopped following T1", seen
    require tty.waitForText("toggle-9", 10_000)
    tty.drain(200)
    check tty.rowContaining("lines omitted") >= 0
    # Ctrl-O a third time: the follow comes back, so the one key is the
    # toggle and not a one-way trip.
    seen = tty.countInHistory("following T1 live")
    tty.send "\x0f"
    tty.expectNewInHistory "following T1 live", seen
    tty.expectInHistory "toggle-14", 15_000
    tty.expectInHistory "Toggle ok.", 15_000

    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)
