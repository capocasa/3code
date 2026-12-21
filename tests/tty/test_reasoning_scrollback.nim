discard """
  disabled: "win"
"""
## `show_reasoning` makes model reasoning a first-class scrollback item: when
## the setting is on, reasoning streams into scrollback as its own `✻` item
## and the thinking ticker stays off.
import std/[json, os, strutils, unittest]
import tty_expect, stub_helpers


proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result):
    removeDir(result)
  createDir(result)
  createDir(result / "data")
  createDir(result / "run")

proc writeConfiguredProvider(root: string; extraSettings = "") =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
""" & extraSettings & """
[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc writeStubResponses(root: string; responses: JsonNode) =
  writeFile(root / "run" / "stub_responses.json", $responses)

proc stubEnv(root: string): seq[EnvVar] =
  createDir(root / "tmp")
  @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_responses", val: root / "run" / "stub_responses.json"),
  ]

proc startStub(root: string; args: seq[string] = @["-x", "-i"];
               cols = DefaultTtyCols; rows = DefaultTtyRows): TtySession =
  newTtySession(ensureStubBinary(), args = args, cwd = root / "run",
                env = stubEnv(root), cols = cols, rows = rows)

proc rowIndex(rows: seq[string]; needle: string): int =
  for i, row in rows:
    if needle in row: return i
  -1

proc firstFrameWith(s: TtySession; needle: string): int =
  for i, frame in s.frames:
    for row in frame.rows:
      if needle in row: return i
  -1

suite "show_reasoning scrollback items":
  test "setting on streams reasoning as a scrollback item with the ticker off":
    let root = newFixture("reasoning_stream")
    writeConfiguredProvider(root, "show_reasoning = \"on\"\n")
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "reasoning_content": "First thought line.\nSecond thought line.",
        "reasoningChunks": [
          "First thought ", "line.\n", "Second ", "thought line."
        ],
        "content": "Answer after reasoning.",
        "contentChunks": ["Answer after reasoning."],
        "usage": {
          "promptTokens": 40, "completionTokens": 12,
          "totalTokens": 52, "cachedTokens": 0
        }
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\r"
    # Wait for the reply before the idle check: the turn-state event is only
    # a signal once the turn has started, so an immediate expectIdleCaret can
    # pass on the pre-turn idle state and race the whole turn.
    tty.expectInHistory "Answer after reasoning.", timeoutMs = 10000
    tty.expectIdleCaret(timeoutMs = 10000)
    tty.drain(150)

    # The reasoning item is ordinary scrollback: it persists after the turn
    # settles, led by the `✻` marker with a two-space continuation indent,
    # ahead of the reply item.
    let rows = tty.rows()
    let rFirst = rowIndex(rows, "✻ First thought line.")
    let rSecond = rowIndex(rows, "  Second thought line.")
    let rAnswer = rowIndex(rows, "Answer after reasoning.")
    check rFirst >= 0
    check rSecond == rFirst + 1
    check rAnswer > rSecond

    # Streamed live in order: the reasoning item paints before the reply it
    # precedes, one chunk at a time - an intermediate frame captures the
    # first line mid-stream, before its terminating newline.
    let firstReasoningFrame = tty.firstFrameWith("First thought line.")
    let firstAnswerFrame = tty.firstFrameWith("Answer after reasoning.")
    check firstReasoningFrame >= 0
    check firstAnswerFrame > firstReasoningFrame
    var sawPartial = false
    for i in 0 ..< firstReasoningFrame:
      for row in tty.frames[i].rows:
        if "✻ First thought" in row and "line." notin row:
          sawPartial = true
    check sawPartial

    # Ticker auto off: reasoning never scrubs the ticker row (`  … <tail>`),
    # so no frame paints an ellipsis ticker.
    for i, frame in tty.frames:
      for r, row in frame.rows:
        doAssert "…" notin row,
          "reasoning ticker scrub painted on frame " & $i & " row " & $r &
          ": " & row & "\n" & tty.dumpFramesAround("")

    tty.ctrlD()
    tty.expectExit(0, timeoutMs = 5000)

  test "setting off (default) keeps the ticker scrub and no reasoning item":
    let root = newFixture("reasoning_default_off")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "reasoning_content": "First thought line.\nSecond thought line.",
        "reasoningChunks": [
          "First thought ", "line.\n", "Second ", "thought line."
        ],
        "content": "Answer after reasoning.",
        "contentChunks": ["Answer after reasoning."],
        "usage": {
          "promptTokens": 40, "completionTokens": 12,
          "totalTokens": 52, "cachedTokens": 0
        }
      }
    ])
    let tty = startStub(root)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\r"
    tty.expectInHistory "Answer after reasoning.", timeoutMs = 10000
    tty.expectIdleCaret(timeoutMs = 10000)
    tty.drain(150)

    # Default off: the reply still lands in scrollback as before, but no
    # reasoning item is committed - no `✻` marker, no reasoning rows.
    let rows = tty.rows()
    check rowIndex(rows, "Answer after reasoning.") >= 0
    check rowIndex(rows, "✻") < 0
    check rowIndex(rows, "First thought line.") < 0
    check rowIndex(rows, "  Second thought line.") < 0
    tty.expectNeverInHistory("✻")

    # Today's behavior: the reasoning scrubber still paints the ticker row
    # (`  … <tail>` of the accumulated reasoning) instead.
    var sawScrub = false
    for frame in tty.frames:
      for row in frame.rows:
        if "… First thought" in row:
          sawScrub = true
    check sawScrub

    tty.ctrlD()
    tty.expectExit(0, timeoutMs = 5000)

  test "resume renders past reasoning from the session log":
    let root = newFixture("reasoning_resume")
    # Default off in the live session: the reasoning is never displayed, only
    # persisted. The log's `reasoning` record is what makes it show up later.
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "role": "assistant",
        "reasoning_content": "First thought line.\nSecond thought line.",
        "reasoningChunks": [
          "First thought ", "line.\n", "Second ", "thought line."
        ],
        "content": "Answer after reasoning.",
        "contentChunks": ["Answer after reasoning."],
        "usage": {
          "promptTokens": 40, "completionTokens": 12,
          "totalTokens": 52, "cachedTokens": 0
        }
      }
    ])
    block:  # phase 1: live session with the setting off
      let tty = startStub(root)
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()
      tty.expect "❯"
      tty.send "go\r"
      tty.expectInHistory "Answer after reasoning.", timeoutMs = 10000
      tty.expectIdleCaret(timeoutMs = 10000)
      tty.drain(150)
      # Off: the reply lands, no reasoning item is displayed.
      let rows = tty.rows()
      check rowIndex(rows, "Answer after reasoning.") >= 0
      check rowIndex(rows, "✻") < 0
      tty.ctrlD()
      tty.expectExit(0, timeoutMs = 5000)

    # Reasoning is a scrollback item in the session log too: its own record
    # ahead of the assistant record it belongs to, written whether or not the
    # setting displayed it live.
    var logs: seq[string] = @[]
    for path in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
      logs.add readFile(path)
    check logs.len == 1
    check "reasoning\n  First thought line.\n  Second thought line.\n\n" &
          "assistant\n  Answer after reasoning.\n\n" in logs[0]

    # Phase 2: the setting only affects tokens going forward, so the past
    # reasoning becomes visible because resuming replays the log with the
    # setting on.
    writeConfiguredProvider(root, "show_reasoning = \"on\"\n")
    let tty = startStub(root, args = @["-x", "-i", "-r"])
    defer:
      tty.writeFrameArtifact(root / "resume_frames.txt")
      tty.close()
    tty.expectIdleCaret(timeoutMs = 8000)
    tty.drain(300)

    let rows = tty.rows()
    let rFirst = rowIndex(rows, "✻ First thought line.")
    let rSecond = rowIndex(rows, "  Second thought line.")
    let rAnswer = rowIndex(rows, "Answer after reasoning.")
    check rFirst >= 0
    check rSecond == rFirst + 1
    check rAnswer > rSecond

    tty.ctrlD()
    tty.expectExit(0, timeoutMs = 5000)
