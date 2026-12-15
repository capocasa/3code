## Reproduction: several prompts queued behind a running turn, then a bare
## Esc cancels the turn. Every queued prompt must be sent, in order - not
## just the newest one.
import std/[json, os, strutils, times, unittest]
import tty_expect, stub_helpers


proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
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

proc writeStubResponses(root: string; responses: JsonNode) =
  writeFile(root / "run" / "stub_responses.json", $responses)

proc stubReply(content: string): JsonNode =
  %*{
    "content": content,
    "contentChunks": [content],
    "usage": {
      "promptTokens": 20, "completionTokens": 5,
      "totalTokens": 25, "cachedTokens": 0
    }
  }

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

proc sessionLog(root: string): string =
  var log = ""
  for p in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
    log.add readFile(p)
  log

suite "queued esc flush":
  test "bare Esc sends every queued prompt, not just the newest":
    let root = newFixture("queued_esc_flush")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {"promptTokens": 100, "completionTokens": 10,
                  "totalTokens": 110, "cachedTokens": 0}
      },
      stubReply("Reply to first."),
      stubReply("Reply to second."),
      stubReply("Reply to third.")
    ])

    let tty = startStub(root, cols = 80, rows = 30)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    for q in ["first queued", "second queued", "third queued"]:
      tty.send q
      tty.expect q
      tty.send "\n"
      tty.drain(50)
    tty.expectInHistory "❯ first queued ⧖"
    tty.expectInHistory "❯ second queued ⧖"
    tty.expectInHistory "❯ third queued ⧖"

    # Bare Esc cancels the running turn. All three queued prompts must run.
    tty.send "\x1b"
    tty.expectInHistory "interrupted by user"
    tty.expectAlive()

    let deadline = epochTime() + 20.0
    while epochTime() < deadline:
      let log = sessionLog(root)
      if "third queued" in log and "Reply to third." in log: break
      tty.drain(100)

    let log = sessionLog(root)
    for q in ["first queued", "second queued", "third queued"]:
      check q in log
    for r in ["Reply to first.", "Reply to second.", "Reply to third."]:
      check r in log

    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)

  test "a mashed Esc does not eat the queued prompts behind it":
    # Regression: the press after the one that cancelled the held turn landed
    # while the drain was running the FIRST queued prompt. It aborted that
    # turn before its request went out, so the prompt rode along in the next
    # prompt's request - its own turn, echo and answer lost, which reads as
    # "Esc sent only the most recent message". A repeat press inside the
    # cancel gesture (api.CancelPressRepeatMs) must not re-arm the interrupt.
    let root = newFixture("queued_esc_mash")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "waitForTestContinue": true,
        "content": "Holding turn open.",
        "contentChunks": ["Holding turn open."],
        "usage": {"promptTokens": 100, "completionTokens": 10,
                  "totalTokens": 110, "cachedTokens": 0}
      },
      # The first drained turn holds its request open, so the second press
      # lands while that request is in flight - the exact window the eaten
      # prompt used to be lost in.
      {"role": "assistant", "preStreamDelayMs": 2500,
       "content": "Reply to first.", "contentChunks": ["Reply to first."],
       "usage": {"promptTokens": 20, "completionTokens": 5,
                 "totalTokens": 25, "cachedTokens": 0}},
      stubReply("Reply to second."),
      stubReply("Reply to third.")
    ])

    let tty = startStub(root, cols = 80, rows = 30)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "start turn\n"
    tty.expect "start turn"
    for q in ["first queued", "second queued", "third queued"]:
      tty.send q
      tty.expect q
      tty.send "\n"
      tty.drain(50)
    tty.expectInHistory "❯ third queued ⧖"

    tty.send "\x1b"
    tty.expectInHistory "interrupted by user"
    # Second press, 200ms on: the drain's first turn is in flight by now.
    tty.drain(200)
    tty.send "\x1b"
    tty.expectAlive()

    let deadline = epochTime() + 25.0
    while epochTime() < deadline:
      let text = sessionLog(root)
      if "Reply to third." in text: break
      tty.drain(100)

    let log = sessionLog(root)
    for r in ["Reply to first.", "Reply to second.", "Reply to third."]:
      check r in log
    # Each queued prompt got its own request: no two user lines back to back
    # (a merged pair is exactly what an eaten drain turn leaves behind).
    var prevUser = false
    for line in log.splitLines():
      let s = line.strip
      if s == "user":
        check not prevUser
        prevUser = true
      elif s.len > 0 and not s.startsWith(" "):
        prevUser = false

    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)
