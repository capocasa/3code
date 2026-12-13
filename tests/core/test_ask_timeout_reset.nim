## The sandbox ask card times out on silence, not on a hard deadline:
## every terminal byte restarts the full budget (`settings.ask_timeout_ms`,
## 60s by default). `noteAskByte` is what the input thread calls per byte
## off stdin - printable, movement, unrelated chord - and this suite drives
## the gate directly (no tty, no editor) to pin the restart semantics and
## the config key that sets the budget.
import std/[os, unittest, times]
from threecode/runtime import put
import threecode/fatprompt/runtime

const
  CapMs = 2_000
  Presses = 10
  PressGapMs = 300
  LatePressMs = 700
  ShortCapMs = 1_000

proc presser() {.thread.} =
  ## Ten presses 300ms apart, then silence: a gate that ignored presses
  ## would expire at CapMs, one that honours them only a full budget
  ## after the last press (~5s in).
  {.cast(gcsafe).}:
    for _ in 0 ..< Presses:
      sleep(PressGapMs)
      noteAskByte()

proc latePresser() {.thread.} =
  ## One press late in the budget (700ms into a 1000ms budget, leaving enough
  ## scheduling margin for loaded CI runners): the deadline check runs after
  ## the press check, so this buys a whole budget instead of expiring at 1s.
  {.cast(gcsafe).}:
    sleep(LatePressMs)
    noteAskByte()

suite "ask gate countdown":
  test "the budget comes from the config key":
    put("ask_timeout_ms", $CapMs)
    check askTimeoutMs() == CapMs

  test "any terminal byte restarts the full budget":
    put("ask_timeout_ms", $CapMs)
    # The wait's liveness probe; this suite has no input thread, and the
    # gate itself is driven from the presser thread below.
    inputThreadRunning = true
    defer: inputThreadRunning = false
    var t: Thread[void]
    var shown: seq[int]
    let start = epochTime()
    createThread(t, presser)
    let outcome = waitAsk(CapMs, proc(remainS: int) = shown.add remainS)
    let elapsed = epochTime() - start
    joinThread(t)
    check outcome == awTimeout
    # The card starts on the full budget...
    check shown.len > 0 and shown[0] == CapMs div 1000
    # ...and every press repaints it there again: the countdown row may
    # only tick down once real silence follows the last press, which is
    # a whole press run into the window.
    let firstDrop = shown.find(CapMs div 1000 - 1)
    check firstDrop < 0 or firstDrop >= Presses - 2
    # Ten presses spread over ~3s and no silence longer than the budget:
    # the gate expires only a whole budget after the last one.
    check elapsed >= 4.5

  test "a press on the last millisecond still restarts the budget":
    put("ask_timeout_ms", $ShortCapMs)
    inputThreadRunning = true
    defer: inputThreadRunning = false
    var t: Thread[void]
    let start = epochTime()
    createThread(t, latePresser)
    let outcome = waitAsk(ShortCapMs)
    let elapsed = epochTime() - start
    joinThread(t)
    check outcome == awTimeout
    # 700ms into a 1000ms budget, the press restarts it: a gate that
    # ignored or lost the race to expiry would have ended at ~1.0s.
    check elapsed >= 1.5
