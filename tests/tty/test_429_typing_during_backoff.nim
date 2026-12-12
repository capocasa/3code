discard """
  disabled: "win"
  ## Hangs under ConPTY (same throughput deadlock as test_spinner_race_stress;
  ## the long backoff window + typing stress fills the ConPTY output pipe).
"""
## Regression: text typed into the buffered editor while a 429 retry is in
## flight must not disturb the retry. A cancel key (Ctrl-C or ESC) with a
## non-empty draft clears the draft into history instead of interrupting
## the turn, so the backoff keeps retrying and the typed text is
## recoverable from history.
##
## The empty-editor cancel case is covered by
## `test_interrupt_prestream_freeze`. This file covers the 429 path
## specifically (its own backoff schedule, rateRetryLevel capped at 90s),
## which is the path users actually hit.
import std/[json, os, strutils, times, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "data"); createDir(result / "run")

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

proc stubEnv(root, responsesPath: string): seq[EnvVar] =
  let data = root / "data"
  createDir(root / "tmp")
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "test.stub_responses", val: responsesPath),
  ]

suite "retry countdown keys":
  test "Ctrl-X 9 cuts a live backoff short":
    let root = newFixture("retry_key")
    writeConfiguredProvider(root)
    # A 429 with a long Retry-After: only a key can end that wait early.
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"failure": "429", "retryAfter": "20", "delayMs": 0,
       "body": "{\"error\":\"rate limit\"}"},
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "recovered", "contentChunks": ["recovered"],
       "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}},
      # The `:retry` empty submit below consumes a row of its own, and
      # the follow-up turn ("again") needs one too: an exhausted stub
      # script is a fatal provider error, and the app would exit
      # instead of showing it still takes prompts.
      {"role": "assistant",
       "content": "second reply", "contentChunks": ["second reply"],
       "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}},
      {"role": "assistant",
       "content": "third reply", "contentChunks": ["third reply"],
       "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}}
    ]))
    let tty = newTtySession(ensureStubBinary(),
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root, root / "run" / "stub_responses.json"))
    defer:
      tty.writeFrameArtifact(root / "retry_key_frames.txt")
      tty.close()

    tty.expect "\u276f"
    tty.send "go"
    tty.expect "go"
    tty.send "\n"
    # The notice row and its Ctrl-G hint: the countdown the key answers.
    # Both are live-row content, painted only by the gui thread, so they need
    # the ticker handshake (expectNoticeRow). Scrollback never carries the
    # countdown by design: it is a live notice row, not log noise.
    tty.expectNoticeRow("retry 2/", 15_000)
    tty.expectNoticeRow("Ctrl-9", 5_000)
    let t0 = epochTime()
    # Ctrl-X then 9: the chord every terminal delivers (Ctrl-G belongs
    # to the sandbox ask alone and must not cut a backoff short).
    tty.send "\x18"
    tty.drain(50)
    tty.send "9"
    tty.expectInHistory "recovered", 12_000
    let elapsed = epochTime() - t0
    doAssert elapsed < 8.0,
      "Ctrl-X 9 did not cut the 20s backoff short: took " &
      formatFloat(elapsed, ffDecimal, 1) & "s"
    # One press, one retry: with the countdown gone a later press
    # queues the `:retry` empty submit (never a second cut), and the
    # session keeps taking prompts. Wait for that submit's turn
    # ("second reply") before typing, or the follow-up races it.
    tty.send "\x18"
    tty.drain(50)
    tty.send "9"
    tty.expectInHistory "second reply", 12_000
    tty.drain(200)
    tty.send "again"
    tty.send "\n"
    tty.expectInHistory "again", 10_000
    tty.expectAlive()
    echo "  PASS: Ctrl-X 9 retried in ", formatFloat(elapsed, ffDecimal, 2), "s"

suite "429 backoff with buffered typing":
  test "ESC during 429 backoff cancels the retrying request, draft survives":
    let root = newFixture("429_typed_esc")
    writeConfiguredProvider(root)
    # 1x 429 then a normal reply. The 429 triggers one rate backoff (~1s
    # under fastStubRetries); ESC with a typed draft cancels the
    # retrying request outright - the user's stop - and the draft comes
    # back prefilled on the prompt that follows the interrupt.
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"failure": "429", "body": "{\"error\":\"rate limit\"}"},
      {"role": "assistant", "preStreamDelayMs": 50,
       "content": "recovered", "contentChunks": ["recovered"],
       "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}}
    ]))
    let stub = ensureStubBinary(extraDefines = "-d:fastStubRetries")
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root, root / "run" / "stub_responses.json"))
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "\u276f"
    tty.send "go"
    tty.expect "go"
    tty.send "\n"
    # Wait for the retry notice to land in scrollback so the spinner is
    # mid-backoff when we type.
    tty.expectNoticeRow("429")
    tty.drain(50)
    # Type the follow-up. The text lives in `ed.line.text` while a turn
    # is running; the editor paints it on top of the spinner so the
    # user can see what they're typing.
    tty.send "next prompt"
    tty.expect "next prompt"
    tty.drain(100)
    # ESC with a non-empty draft cancels the request mid-backoff.
    tty.send "\x1b"
    tty.drain(300)
    tty.expectAlive()
    tty.expectInHistory "interrupted by user"
    # The draft comes back prefilled on the prompt after the interrupt:
    # the user keeps what they typed, the request stays cancelled (the
    # turn does not resume into "recovered").
    tty.expectTypedAtPrompt "next prompt"
    tty.expectNeverInHistory "recovered"
    echo "  PASS: 429+ESC cancelled the request and preserved the draft"

  test "429 budget exhaustion preserves the typed follow-up prompt":
    let root = newFixture("429_typed_exhaust")
    writeConfiguredProvider(root)
    # 3x 429 = StubMaxAttempts (2, via -d:fastStubRetries) + 1 follow-up.
    # The 2nd 429 exhausts the budget and surfaces an ApiError; the
    # controller's catch path renders the error and finalizes the turn.
    # A clean retry-budget-exhaust (no Ctrl-C) is the second of the two
    # ending paths the user reported: "either cancelling backoff with
    # Ctrl-C or waiting for it to complete".
    var responses = newJArray()
    for _ in 0 ..< 2:
      responses.add %*{"failure": "429", "body": "{\"error\":\"rate limit\"}"}
    responses.add %*{"role": "assistant", "preStreamDelayMs": 50,
                    "content": "recovered", "contentChunks": ["recovered"],
                    "usage": {"promptTokens": 5, "completionTokens": 1,
                              "totalTokens": 6, "cachedTokens": 0}}
    writeFile(root / "run" / "stub_responses.json", $responses)
    let stub = ensureStubBinary(extraDefines = "-d:fastStubRetries")
    let tty = newTtySession(stub,
                            args = ["-x", "-i"],
                            cwd = root / "run",
                            env = stubEnv(root, root / "run" / "stub_responses.json"))
    defer:
      tty.writeFrameArtifact(root / "frames.txt")
      tty.close()

    tty.expect "\u276f"
    tty.send "go"
    tty.expect "go"
    tty.send "\n"
    # Wait long enough for the first retry notice to land AND for the
    # user to type a follow-up while the spinner is still ticking
    # through the second backoff.
    tty.expectNoticeRow("429")
    tty.drain(50)
    tty.send "next prompt"
    tty.expect "next prompt"
    # Now wait for the budget to exhaust. 2 retries with rateRetryLevel
    # backoffs (1s, then 1s) take ~2s; allow a generous ceiling for
    # busy CI runners.
    tty.drain(4000)
    tty.expectAlive()
    tty.drain(500)
    # Same contract as the Ctrl-C case: typed text + glyph on the caret
    # row, caret past the typed text.
    let f = tty.frames[^1]
    doAssert f.cursorHidden,
      "REGRESSION: physical cursor visible after 429 budget exhaustion with buffered text"
    let caretRow = f.rows[f.cursorRow]
    doAssert caretRow.contains("next prompt"),
      "REGRESSION: buffered 'next prompt' not on caret row " &
        $f.cursorRow & " after 429 budget exhaustion, got: '" & caretRow & "'"
    doAssert caretRow.contains("\u276f"),
      "REGRESSION: prompt glyph \u276f missing from caret row " &
        $f.cursorRow & " after 429 budget exhaustion, got: '" & caretRow & "'"
    doAssert f.cursorCol > 12,
      "REGRESSION: caret at col " & $f.cursorCol &
        " but should be past the typed 'next prompt' (>= 13); row: '" &
        caretRow & "'"
    # The preserved follow-up must actually be sent on Enter.
    tty.send "\n"
    tty.expectInHistory "recovered"
    echo "  PASS: 429 budget exhaustion kept the buffered follow-up"