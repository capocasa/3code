discard """
  disabled: "win"
  ## Hangs under ConPTY (same throughput deadlock as test_spinner_race_stress).
"""
## Stress: cancel queued prompts and buffered drafts while the guiLoop spinner
## repaints live stream content. Split from test_spinner_race_stress so the
## stress scenarios balance across CI shards without losing iterations.
import std/[json, os, unittest]
import tty_expect, stub_helpers, spinner_stress_helpers

suite "spinner runs through stream cancels":
  test "no SIGSEGV when cancelling a queued prompt during live stream repaint":
    # The guiLoop spinner repaints the volatile block through
    # repaintLiveContent while live content streams, the input thread
    # cancels a queued prompt (ESC/CTRL-C clears the draft editor state)
    # and the debounced draft save snapshots the editor buffer, all
    # against the same LineEditor. The save path used to read `line.text` under
    # inputStateLock instead of the terminal write lock, racing the
    # string payload's refcount with the input thread's mutation and
    # corrupting the heap (guiLoop repaintLiveContent SIGSEGV in
    # eqStrings). Repeated queued-prompt cancels during streaming surface
    # the race; the child must survive every iteration.
    for iteration in 1 .. 12:
      let root = newSpinnerFixture("cancel_stream_" & $iteration)
      writeSpinnerConfig(root)
      var chunks = newJArray()
      for i in 0 ..< 20:
        chunks.add %*("chunk-" & $i & " ")
      # A cancel now interrupts the turn and its queued prompt fires as
      # the next request, so every burst consumes a fresh stub response
      # (the stub quits the process on an out-of-range index); a burst
      # whose ESC lands before the first chunk also triggers the
      # empty-reply resend, so keep a generous pool.
      let oneResponse = %*{
        "role": "assistant", "preStreamDelayMs": 200,
        "content": "done", "contentChunks": chunks,
        "contentChunkDelayMs": 80,
        "usage": {"promptTokens": 5, "completionTokens": 1,
                  "totalTokens": 6, "cachedTokens": 0}}
      var responses = newJArray()
      for i in 0 ..< 24:
        responses.add oneResponse
      writeFile(root / "run" / "stub_responses.json", $responses)
      let stub = ensureStubBinary()
      let tty = newTtySession(stub,
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = spinnerStubEnv(root, root / "run" / "stub_responses.json",
                                                   guiLive = true))
      defer:
        tty.close()
      tty.expect "\u276f"
      tty.send "go"
      tty.expect "go"
      tty.send "\n"
      # Wait until the stream is live: the first chunks are visible.
      tty.expect "chunk-1"
      # Queue a prompt (pending caret), keep typing, then cancel with
      # ESC/CTRL-C while the stream repaint keeps flowing.
      for burst in 1 .. 8:
        rawSend(tty, "followup text ")
        tty.drain(60, recordFrame = false)
        rawSend(tty, "\n")
        tty.drain(60, recordFrame = false)
        rawSend(tty, "abcd")
        tty.drain(40, recordFrame = false)
        # Cancel mid-stream: the interrupt tears the request down with the
        # buffered draft on the line, and the queued prompt fires as the
        # next turn (which the next burst then interrupts the same way).
        rawSend(tty, if burst mod 2 == 1: "\x1b" else: "\x03")
        tty.drain(120, recordFrame = false)
        tty.expectInHistory "interrupted by user"
        tty.expectAlive()
      # Let the last queued turn finish and the idle prompt return.
      settle(tty, 4000)
      tty.expectAlive()
    echo "  PASS: cancel during live stream did not crash"

  test "no SIGSEGV when buffered-text cancel resets editor during live ticks":
    # Same family, the next window over: cancelling buffered text mid-turn
    # runs in the input thread's `except InputCancelled` handler, OUTSIDE
    # readLineWith's preMutate..postMutate terminal-lock window. The handler
    # reassigns `ed.line`, `renderSuffix`, `renderSuffixCursor`, `renderRow`
    # unlocked; the gui tick's repaintLiveContent walks those same fields
    # (renderRowSpans, editorSig, prevRowSpans reassignment at the paint's
    # editor block) under the terminal write lock. The unlocked reassign
    # decs the old string payloads' ORC cells while the gui thread holds
    # uncounted borrows of them, freeing rows mid-walk: SIGSEGV in
    # visualCols/diffRowBytes on the gui thread (release manifests; dev
    # raises a Defect or survives on timing). Each cancel is one window,
    # so every iteration is a fresh turn driven to a dense cancel.
    for iteration in 1 .. 12:
      let root = newSpinnerFixture("cancel_reset_" & $iteration)
      writeSpinnerConfig(root)
      let chunks = block:
        var cs = newJArray()
        for i in 0 ..< 40:
          cs.add %*("chunk-" & $i & " ")
        cs
      let responses = %*[
        {"role": "assistant", "preStreamDelayMs": 100,
         "content": "done", "contentChunks": chunks,
         "contentChunkDelayMs": 80,
         "usage": {"promptTokens": 5, "completionTokens": 1,
                   "totalTokens": 6, "cachedTokens": 0}}]
      writeFile(root / "run" / "stub_responses.json", $responses)
      let tty = newTtySession(ensureStubBinary(),
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = spinnerStubEnv(root, root / "run" / "stub_responses.json",
                                                   guiLive = true))
      defer:
        tty.close()
      tty.expect "\u276f"
      tty.send "go"
      tty.expect "go"
      tty.send "\n"
      tty.expect "chunk-1"
      # Type buffered text, cancel it (mid-turn: prefill stash + reset),
      # retype, cancel with the other chord. Tight cycles so each 80ms
      # gui tick overlaps an except-handler window as often as possible.
      for burst in 1 .. 6:
        rawSend(tty, "buffered draft text " & $burst)
        tty.drain(40, recordFrame = false)
        rawSend(tty, if burst mod 2 == 1: "\x1b" else: "\x03")
        tty.drain(40, recordFrame = false)
        tty.expectAlive()
        rawSend(tty, "retyped " & $burst)
        tty.drain(40, recordFrame = false)
        rawSend(tty, if burst mod 2 == 1: "\x03" else: "\x1b")
        tty.drain(40, recordFrame = false)
        tty.expectAlive()
      settle(tty, 1500)
      tty.expectAlive()
    echo "  PASS: buffered-cancel reset during live ticks did not crash"
