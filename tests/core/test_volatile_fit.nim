## Regression: a volatile block taller than the terminal duplicated its rows
## into scrollback on every repaint.
##
## The block (live content, tool viewport, pinned queue, footer, editor) is
## repainted in place by walking up from the caret. When the block is taller
## than the screen that walk clamps at the top row while the row separators
## below still advance the cursor, so each repaint scrolls the screen past
## the bottom and pushes the rows that changed since the last tick — the
## rotating bash command symbol, the elapsed-second counter — into a fresh
## scroll position: a wall of duplicated lines in scrollback. A width resize
## triggers it as soon as long output lines re-wrap into more rows than the
## terminal holds, because the viewport caps logical lines, not rows.
##
## No PTY here: the engine's row budget comes from the `[test] term_rows`
## pin, the paint's bytes are replayed through the ttty grid (the same cell
## model the tty suite asserts on), and a correct paint leaves the screen
## exactly one screenful with every row present once.

import std/[os, strutils, unittest]

when not defined(windows):
  import std/posix

import threecode/[engine, minline, runtime]
import threecode/fatprompt/rendering
import ttty/grid

const TermW = 80
const TermH = 24
const Symbols = ["$", "€", "£", "¥"]
const Command = "cd ~/p/3code/ctrl && timeout 570 bash -c 'while :; do " &
  "out=$(gh api \"repos/capocasa/3code/commits/94f80888/check-runs?" &
  "per_page=100\" --jq \"[.check_runs[] | \\(.name)|\\(.st\\)]|join(\",\")\"); " &
  "echo \"$(date +%H:%M:%S) $out\"; sleep 20; done'"

proc captureStdout(body: proc()): string =
  ## Swap the `stdout` var for a temp file around the call (same pattern as
  ## test_sync_frames.nim), so the frame's bytes can be replayed.
  when defined(windows):
    body()
    return ""
  else:
    let outPath = getTempDir() / ("3code_volatile_fit_" &
      $getCurrentProcessId())
    let saved = stdout
    let f = open(outPath, fmWrite)
    stdout = f
    try:
      body()
      stdout.flushFile()
    finally:
      stdout = saved
      close(f)
    result = readFile(outPath)
    removeFile(outPath)

proc newEditor(): minline.LineEditor =
  result = minline.initEditor(historyFile = "")
  result.prompt = "❯ "
  result.contPrompt = "  "
  result.width = TermW

proc wrapped(prefix, text: string; width: int): seq[string] =
  ## The viewport's own wrap rule: the banner/continuation prefix, then
  ## break the body at `width`, so every painted row fits the terminal.
  let bodyW = max(20, width - 3)
  var rest = text
  var first = true
  while rest.len > 0:
    let take = min(bodyW, rest.len)
    result.add (if first: prefix else: "  ") & rest[0 ..< take]
    rest = rest[take .. ^1]
    first = false

proc viewportAt(symbol: string; poll, width: int): seq[string] =
  ## The running bash viewport at `width`: the wrapped command banner, then
  ## a capped tail of poll lines — each far wider than the terminal, so the
  ## row count runs away as the terminal narrows.
  result.add wrapped(symbol & " ", Command, width)
  for i in 0 ..< 8:
    result.add wrapped("  ", "poll" & align($poll, 2) & ":" & align($i, 2) &
      " build|completed|skipped," & repeat($i, 200), width)

proc bannerCount(symbol: string; poll, width: int): int =
  wrapped(symbol & " ", Command, width).len

proc tick(grid: Grid; ed: ptr minline.LineEditor;
          poll, width: int): int =
  ## One 80ms GUI tick: the viewport re-derived at `width`, painted through
  ## the same entry point the controller uses.
  let rows = viewportAt(Symbols[poll mod Symbols.len], poll, width)
  let banners = bannerCount(Symbols[poll mod Symbols.len], poll, width)
  let frame = tokenBarFrame("○4%  ↑229  ↻45.6k  ↓377  " & $poll & "s")
  grid.width = width
  let bytes = captureStdout(proc() =
    renderToolViewport(rows, frame, true, ed, width, bannerRows = banners))
  grid.feed(bytes)
  banners

suite "volatile block fits the terminal":
  runtime.put("term_rows", $TermH)
  engineOutputEnabled = true

  when not defined(windows):
    test "a viewport taller than the screen repaints in place":
      defaultEngine = TerminalEngine()
      var ed = newEditor()
      var grid = newGrid()
      grid.width = TermW
      grid.height = TermH
      grid.scrollback = 500

      for poll in 0 ..< 6:
        discard tick(grid, addr ed, poll, TermW)

      # One screenful: the block was clipped to the terminal instead of
      # scrolling a duplicate copy of the changed rows into scrollback.
      check grid.rows.len <= TermH
      var banners = 0
      var bars = 0
      var newest = 0
      for r in 0 ..< grid.rows.len:
        let row = grid.rowText(r)
        if "cd ~/p/3code/ctrl" in row: inc banners
        if "○4%" in row: inc bars
        if "poll 5: 7 " in row: inc newest
      # The banner stays (it names the running command), and only one copy
      # of it, of the bar and of the newest output row is on screen: a
      # scrolling repaint stranded a copy per tick.
      check banners == 1
      check bars == 1
      check newest == 1
      # The caret's editor row survives at the bottom of the block.
      check grid.rowText(grid.rows.len - 1).strip.startsWith("❯")

    test "a width resize that re-wraps output past the screen keeps one copy":
      defaultEngine = TerminalEngine()
      var ed = newEditor()
      var grid = newGrid()
      grid.width = 140
      grid.height = TermH
      grid.scrollback = 500

      for poll in 0 ..< 3:
        discard tick(grid, addr ed, poll, 140)
      check grid.rows.len <= TermH

      # Narrowing the terminal re-wraps every output line into more rows:
      # the block now outgrows the screen, which used to scroll a duplicate
      # of each changed row into scrollback on every tick.
      for poll in 3 ..< 8:
        discard tick(grid, addr ed, poll, 48)
      check grid.rows.len <= TermH
      var banners = 0
      for r in 0 ..< grid.rows.len:
        if "cd ~/p/3code/ctrl" in grid.rowText(r): inc banners
      check banners == 1
      check grid.rowText(grid.rows.len - 1).strip.startsWith("❯")

      # Widening back shrinks the block to fewer rows than the screen: the
      # repaint must land on one coherent block again, caret row last.
      for poll in 8 ..< 12:
        discard tick(grid, addr ed, poll, 140)
      check grid.rows.len <= TermH
      banners = 0
      var newestRows = 0
      for r in 0 ..< grid.rows.len:
        let row = grid.rowText(r)
        if "cd ~/p/3code/ctrl" in row: inc banners
        if "poll11: 7 " in row: inc newestRows
      check banners == 1
      check newestRows == 1
      check grid.rowText(grid.rows.len - 1).strip.startsWith("❯")

    test "the sandbox ask card paints bright white, and back":
      # The permission request (banner) and its key-combo lines are
      # bright white while the card is up, never the magenta
      # error/warning tone nor the off-white/grey tool tones;
      # clearing the card restores them.
      defaultEngine = TerminalEngine()
      var ed = newEditor()
      var grid = newGrid()
      grid.width = TermW
      grid.height = TermH
      grid.scrollback = 500
      let frame = tokenBarFrame("○1%  ↑12  ↻3.1k  ↓40  1s")
      let askRows = @["▤ cat ~/vault/notes/x.md", "",
        "  Ctrl-G or :a      allow ~/vault/notes/x.md",
        "  Ctrl-O or :f      allow ~/vault/notes",
        "  Esc or :d         deny  ~/vault/notes/x.md", "",
        "  auto-deny in 60s"]
      proc askTick(alert: bool) =
        grid.width = TermW
        let bytes = captureStdout(proc() =
          renderToolViewport(askRows, frame, true, addr ed, TermW,
                             bannerRows = 1, alert = alert))
        grid.feed(bytes)
      proc rowFg(needle: string): Color =
        for r in 0 ..< grid.rows.len:
          let row = grid.rowText(r)
          let at = row.find(needle)
          if at >= 0:
            return grid.rows[r][at].fgColor
        colDefault
      askTick(true)
      check rowFg("cat ~/vault") == colBrightWhite
      check rowFg("Ctrl-G or :a") == colBrightWhite
      check rowFg("Ctrl-O or :f") == colBrightWhite
      check rowFg("Esc or :d") == colBrightWhite
      check rowFg("auto-deny") == colBrightWhite
      # A repaint with the card still up keeps the tone (no stale row,
      # no duplicated row), and clearing it restores the tool tones.
      askTick(true)
      check rowFg("Ctrl-G or :a") == colBrightWhite
      askTick(false)
      check rowFg("cat ~/vault") == col256
      check rowFg("Ctrl-G or :a") == col256
      var banners = 0
      for r in 0 ..< grid.rows.len:
        if "cat ~/vault" in grid.rowText(r): inc banners
      check banners == 1

    test "a width resize re-emits the committed tail exactly once":
      defaultEngine = TerminalEngine()
      var ed = newEditor()
      var grid = newGrid()
      grid.width = TermW
      grid.height = TermH
      grid.scrollback = 500

      # The rebreak window source: what the controller renders from the
      # committed transcript tail at the new width. A resize repaints it
      # above the volatile block instead of letting the terminal reflow the
      # frozen rows it already holds.
      const Tail = ["committed answer alpha", "committed answer beta",
                    "committed answer gamma"]
      transcriptTailRows = proc(width, budget: int): seq[string] =
        if budget <= 0 or width < 20: return @[]
        @Tail

      proc smallTick(poll, width: int) =
        var rows = @[Symbols[poll mod Symbols.len] & " make -j8"]
        rows.add "  8 jobs, 12.4s"
        let frame = tokenBarFrame("○1%  ↑12  ↻3.1k  ↓40  " & $poll & "s")
        grid.width = width
        let bytes = captureStdout(proc() =
          renderToolViewport(rows, frame, true, addr ed, width, bannerRows = 1))
        grid.feed(bytes)

      smallTick(0, TermW)
      for w in [60, 96, 50]:
        smallTick(1, w)
        smallTick(2, w)
        for row in Tail:
          var seen = 0
          for r in 0 ..< grid.rows.len:
            if row in grid.rowText(r): inc seen
          check seen <= 1
        check grid.rows.len <= TermH
        check grid.rowText(grid.rows.len - 1).strip.startsWith("❯")
      transcriptTailRows = nil

    test "a terminal that got shorter repaints the block in place":
      defaultEngine = TerminalEngine()
      var ed = newEditor()
      var grid = newGrid()
      grid.width = TermW
      grid.height = 40
      grid.scrollback = 500

      # A 40-row terminal holds the whole block; the pinned height then
      # drops to 24 like a window dragged shorter, which clips it.
      runtime.put("term_rows", "40")
      for poll in 0 ..< 3:
        discard tick(grid, addr ed, poll, TermW)
      check grid.rows.len <= 40

      runtime.put("term_rows", $TermH)
      grid.resize(TermW, TermH)
      for poll in 3 ..< 7:
        discard tick(grid, addr ed, poll, TermW)

      var banners = 0
      var newestRows = 0
      for r in max(0, grid.rows.len - TermH) ..< grid.rows.len:
        let row = grid.rowText(r)
        if "cd ~/p/3code/ctrl" in row: inc banners
        if "poll 6: 7 " in row: inc newestRows
      check banners == 1
      check newestRows == 1
      check grid.rowText(grid.rows.len - 1).strip.startsWith("❯")
