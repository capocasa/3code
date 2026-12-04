discard """
  disabled: "win"
  ## Hangs under ConPTY: the long retry-backoff window + continuous typing
  ## stress hits a ConPTY output-pipe buffer-full deadlock that doesn't
  ## manifest on POSIX (POSIX PTY writes don't block the writer the same
  ## way). Not a product bug; a harness/ConPTY throughput limitation.
"""
## Stress: type continuously into the buffered editor while the spinner is
## running through a 429 retry backoff. The spinner thread repaints the live
## editor (via renderFooter -> redrawBytes) while the input thread mutates the
## same LineEditor (typing). Without synchronization this is a data race that
## corrupts the heap and crashes with SIGSEGV in the allocator. Repeated
## runs across many backoff windows surface the crash reliably.
import std/[json, os, unittest]
import tty_expect, stub_helpers, spinner_stress_helpers

suite "spinner runs through backoff while typing":
  test "no SIGSEGV when typing during backoff backoff":
    for iteration in 1 .. 20:
      let root = newSpinnerFixture("spinner_race_" & $iteration)
      writeSpinnerConfig(root)
      var responses = newJArray()
      # Several 429s so the backoff window is long enough to type into.
      for _ in 0 ..< 3:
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
                              env = spinnerStubEnv(root, root / "run" / "stub_responses.json"))
      defer:
        tty.close()
      tty.expect "\u276f"
      tty.send "go"
      tty.expect "go"
      tty.send "\n"
      tty.expectNoticeRow("429")
      # Hammer the buffered editor with keystrokes throughout the backoff.
      for burst in 1 .. 40:
        tty.send "abcdefghij"
        tty.advanceTicker()
        tty.drain(5, recordFrame = false)
      tty.expectAlive()
      tty.send "\x03"
      tty.drain(200)
      # The child must survive the backoff without crashing.
      tty.expectAlive()
    echo "  PASS: spinner + typing during backoff did not crash"
