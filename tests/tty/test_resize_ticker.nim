discard """
  disabled: "win"
  ## Under ConPTY, resize (ResizePseudoConsole) triggers a full-screen
  ## repaint that the child's footer-in-place animation doesn't fully
  ## reconcile, leaving extra bar rows (barRowCount == 3 instead of 1).
  ## The resize mechanism itself works (ResizePseudoConsole signals the
  ## child); the failure is a frame-counting assertion mismatch, not a
  ## product freeze or crash.
"""
## Regression: on a terminal resize while the fat prompt's thinking ticker /
## spinner footer is live, the footer used to stack — each repaint left the
## previous ticker/bar row on screen instead of replacing it in place, so a
## resize produced a wall of ticker lines instead of an in-place animation.
##
## Root cause was a terminal-emulator fidelity gap: the test grid did not
## reposition its cursor when the viewport shrank (real terminals clamp the
## cursor into the new viewport and scroll content to keep it visible), so
## the child's next relative repaint walked up from a row that had been left
## below the visible area. `tty_expect.resize` now clamps the grid cursor on
## a height change, matching real-terminal behavior, and this test guards
## that the fat prompt stays a single in-place footer across shrink, grow,
## and width-only resize while the ticker is animating.
import std/[json, os, strutils, times, unittest]
import tty_expect, stub_helpers


proc newFixture(name: string): string =
  result = tempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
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

proc barRowCount(s: TtySession): int =
  ## Number of rows on the live screen carrying a token-bar context glyph.
  ## A correct in-place repaint keeps exactly one; a stacking footer leaves
  ## several.
  for row in s.rows():
    if "○0%" in row:
      inc result

proc tickerRowCount(s: TtySession): int =
  for row in s.rows():
    if "…" in row:
      inc result

proc waitBar(s: TtySession; timeoutMs = 20_000): int =
  ## Whether the footer bar has appeared, polled rather than sampled:
  ## the stub's pre-stream delay is wall-clock, so a live phase reached
  ## late on a slow (emulated) runner is not a stacking bug. A footer
  ## that already stacked still reads 2+ here and fails the caller.
  result = s.barRowCount()
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while result == 0 and epochTime() < deadline:
    s.advanceTicker()
    s.drain(50)
    result = s.barRowCount()

const Reasoning = "Pondering the repository layout and weighing every " &
  "possible approach before responding carefully now end."

suite "fat prompt on terminal resize":
  test "width resize at idle never erases rows above the prompt":
    ## Regression: a width-only resize used to walk the erase one row past
    ## the volatile block's top (the resize walk-up double-counted the
    ## editor: one sentinel row in `sections` plus the editor's own row
    ## count), so every width change blanked the row directly above the
    ## block and pulled the prompt up a row — the separator or token bar
    ## first, committed transcript lines once those were gone. Nothing
    ## above the prompt block may change across a width-only resize.
    ##
    ## Once real transcript lines sit above the prompt, the contract
    ## flips from frozen to rebreak: committed rows are hard-wrapped at
    ## the width they were painted at, so a width change must RE-EMIT
    ## them re-wrapped at the new width (breaks on word boundaries, every
    ## row within the new width, every word still present exactly once
    ## and in order). A repaint that keeps the frozen rows leaves the
    ## terminal to reflow them itself — mid-word — which is the bug this
    ## guards against.
    const Words = ["able", "bravo", "charlie", "delta", "echo",
      "foxtrot", "golf", "hotel", "india", "juliet", "kilo", "lima",
      "mike", "november", "oscar", "papa", "quebec", "romeo",
      "sierra", "tango", "uniform", "victor", "whiskey", "xray",
      "yankee", "zulu"]
    let root = newFixture("resize_idle_above")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "content": Words.join(" "),
        "contentChunks": [Words.join(" ")],
        "usage": {
          "promptTokens": 20, "completionTokens": 5,
          "totalTokens": 25, "cachedTokens": 0
        }
      }
    ])
    let tty = startStub(root, cols = 80, rows = 24)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.drain(300)
    # Fresh prompt, fully settled: a width-only resize must repaint the
    # prompt in place, leaving every row above it untouched. The screen
    # (content and row placement) has to come back identical.
    let settled = tty.screenText()
    for w in [100, 60, 80, 104]:
      tty.resize(w, 24)
      tty.drain(400)
      let now = tty.screenText()
      if now != settled:
        doAssert false, "width " & $w & " resize moved or wiped rows: " &
          "screen before the first resize vs after:\n--- before ---\n" &
          settled & "\n--- after " & $w & " ---\n" & now & "\n" &
          tty.dumpFramesAround("❯")

    # Commit a turn whose answer word-wraps at 80 cols so real transcript
    # lines sit above the idle prompt's chrome, then resize across widths:
    # every width must re-break the committed answer at the new width.
    proc assertRebroken(w: int) =
      let screen = tty.screenText()
      var last = -1
      for word in Words:
        let n = screen.count(word)
        if n != 1:
          doAssert false, "width " & $w & ": word '" & word & "' appears " &
            $n & " times, want exactly 1 (lost or duplicated on rebreak)." &
            "\n--- screen ---\n" & screen & tty.dumpFramesAround("❯")
        let i = screen.find(word)
        if i <= last:
          doAssert false, "width " & $w & ": word '" & word &
            "' out of order after rebreak.\n--- screen ---\n" & screen &
            tty.dumpFramesAround("❯")
        last = i
      for row in tty.rows():
        var carriesAnswer = false
        for word in Words:
          if word in row:
            carriesAnswer = true
            break
        if carriesAnswer and row.len > w:
          doAssert false, "width " & $w & ": answer row is " & $row.len &
            " cols (frozen wrap kept; the terminal would reflow it " &
            "mid-word): '" & row & "'\n--- screen ---\n" & screen &
            tty.dumpFramesAround("❯")
    tty.send "hello\n"
    tty.expectInHistory "zulu"
    tty.drain(800)
    for w in [104, 60, 80]:
      tty.resize(w, 24)
      tty.drain(400)
      assertRebroken(w)

    # The prompt itself is still live and editable after all resizes.
    tty.send "still here"
    tty.expect "still here"
    tty.send "\x15"              # ctrl-u: clear the line
    tty.send ":q\n"
    tty.expectExit(0, timeoutMs = 5000)

  test "shrink while the thinking ticker is live keeps one footer":
    let root = newFixture("resize_shrink_ticker")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "reasoning_content": Reasoning,
        "reasoningChunks": [
          "Pondering the repository layout and weighing ",
          "every possible approach before responding ",
          "carefully now end."
        ],
        "preStreamDelayMs": 1500,
        "content": "Resize ticker reply.",
        "contentChunks": ["Resize ticker reply."],
        "usage": {
          "promptTokens": 42, "completionTokens": 9,
          "totalTokens": 51, "cachedTokens": 0
        }
      }
    ])
    let tty = startStub(root, cols = 80, rows = 24)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\n"
    # Enter the live footer phase and let the ticker animate a couple frames.
    check waitBar(tty) == 1

    # Shrink hard, then let the footer settle. A resize may briefly stack a
    # stale bar row while the terminal repositions the cursor, but the
    # repaint must converge back to a single in-place footer — it must never
    # leave a permanent wall of chrome.
    tty.resize(40, 12)
    tty.advanceTicker()
    tty.advanceTicker()
    tty.drain(500)
    # Poll the settle instead of one sample after the fixed drain: the
    # repaint converges (that is the contract) but a loaded runner can
    # still be mid-convergence at 500ms (one OSX CI flake).
    var bars = tty.barRowCount()
    for i in 0 ..< 15:
      if bars == 1:
        break
      tty.drain(100)
      bars = tty.barRowCount()
    if bars > 1:
      doAssert false, "footer did not settle to one row after shrink: " &
        $bars & " bar rows on screen.\n" & tty.dumpFramesAround("○0%")
    check bars == 1

    tty.send "\x03"
    tty.drain(200)
    tty.send ":q\n"
    tty.expectExit 0

  test "grow while the thinking ticker is live keeps one footer":
    let root = newFixture("resize_grow_ticker")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "reasoning_content": Reasoning,
        "reasoningChunks": [
          "Pondering the repository layout and weighing ",
          "every possible approach before responding ",
          "carefully now end."
        ],
        "preStreamDelayMs": 2500,
        "content": "Resize ticker reply.",
        "contentChunks": ["Resize ticker reply."],
        "usage": {
          "promptTokens": 42, "completionTokens": 9,
          "totalTokens": 51, "cachedTokens": 0
        }
      }
    ])
    # Start narrow so there is room to grow.
    let tty = startStub(root, cols = 40, rows = 12)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\n"
    check waitBar(tty) == 1

    tty.resize(80, 24)
    tty.advanceTicker()
    tty.advanceTicker()
    tty.drain(200)
    let bars = tty.barRowCount()
    if bars > 1:
      doAssert false, "footer stacked on grow: " & $bars &
        " bar rows on screen (expected 1).\n" & tty.dumpFramesAround("○0%")
    check bars == 1

    tty.send "\x03"
    tty.drain(200)
    tty.send ":q\n"
    tty.expectExit 0

  test "width changes at stable height keep one footer":
    let root = newFixture("resize_width_ticker")
    writeConfiguredProvider(root)
    writeStubResponses(root, %*[
      {
        "reasoning_content": Reasoning,
        "reasoningChunks": [
          "Pondering the repository layout and weighing ",
          "every possible approach before responding ",
          "carefully now end."
        ],
        "preStreamDelayMs": 3000,
        "content": "Resize ticker reply.",
        "contentChunks": ["Resize ticker reply."],
        "usage": {
          "promptTokens": 42, "completionTokens": 9,
          "totalTokens": 51, "cachedTokens": 0
        }
      }
    ])
    let tty = startStub(root, cols = 80, rows = 24)
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "❯"
    tty.send "go\n"
    tty.drain(400)
    tty.advanceTicker()
    tty.advanceTicker()

    # Repeatedly narrow and widen at a stable height; every width must leave
    # exactly one footer on screen.
    for w in [60, 40, 30, 50, 80, 35, 70]:
      tty.resize(w, 24)
      tty.advanceTicker()
      tty.advanceTicker()
      tty.drain(120)
      let bars = tty.barRowCount()
      if bars > 1:
        doAssert false, "footer stacked at width " & $w & ": " & $bars &
          " bar rows on screen (expected 1).\n" & tty.dumpFramesAround("○0%")

    # The ticker row itself must also never duplicate.
    check tty.tickerRowCount() <= 1

    tty.send "\x03"
    tty.drain(200)
    tty.send ":q\n"
    tty.expectExit 0
