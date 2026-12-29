import std/[deques, os, unittest, strutils, sequtils, tables, unicode]
import threecode/fatprompt
import threecode/minline
import threecode/signals
import threecode/ui
import minline_testutils
import ttty
import ttty/grid

## Multiline editor tests.
##
## Two kinds of assertions:
##
## * **Pure helper checks** — ``visualCols``, ``cursorVisual``,
##   ``totalRows``, ``renderBuffer`` against hand-computed expectations.
## * **Driver checks** — feed a synthetic keystroke stream into
##   ``readLineWith``, capture the editor's output through an inline
##   terminal grid, then assert on cell content / cursor position / final
##   ``echoRows`` / returned text.
##
## Layout invariants (mirror the spec in CLAUDE.md, multiline-aware):
##
## * The buffer is one logical string with embedded ``'\n'`` markers.
## * Each logical line is prefixed with the prompt (line 0) or
##   continuation prompt (lines 1+).
## * Auto line wrap at terminal width is rendered as additional visual
##   rows with **no** prefix — wraps are not logical lines.
## * Arrow keys navigate by *visual* row (so a long wrapped line still
##   feels like multiple rows from the user's perspective).
## * Home/End act on the current logical line.
## * Word-left / word-right cross newlines.
## * Plain Enter submits; Shift/Alt+Enter inserts a real ``'\n'``.

# ---------------- Pure helper tests ----------------

suite "minline pure helpers":
  test "visualCols counts runes":
    check visualCols("") == 0
    check visualCols("abc") == 3
    check visualCols("❯ ") == 2

  test "cursorVisual: empty buffer, prompt-only":
    let (r, c) = cursorVisual("", 0, 2, 2, 80)
    check r == 0
    check c == 2

  test "cursorVisual: simple ASCII at end":
    let (r, c) = cursorVisual("hello", 5, 2, 2, 80)
    check r == 0
    check c == 7  # 2 (prompt) + 5

  test "cursorVisual: across logical newline":
    let (r, c) = cursorVisual("a\nbc", 4, 2, 2, 80)
    check r == 1
    check c == 4  # contW(2) + "bc"(2)

  test "cursorVisual: visual wrap when col reaches width":
    # width = 5, prompt = 2, contW = 2 -> 3 data cells per row.
    let (r0, c0) = cursorVisual("abc", 3, 2, 2, 5)
    check r0 == 0
    check c0 == 5  # cursor parked one past last cell of row 0
    let (r1, c1) = cursorVisual("abcd", 4, 2, 2, 5)
    check r1 == 1
    check c1 == 3  # 'd' on row 1 after cont(2), cursor at contW+1 = 3

  test "totalRows: empty is 1":
    check totalRows("", 2, 2, 80) == 1

  test "totalRows: counts logical newlines":
    check totalRows("a\nb", 2, 2, 80) == 2
    check totalRows("a\nb\nc", 2, 2, 80) == 3

  test "totalRows: wraps long line at width":
    # width 5, prompt 2, contW 2 -> 3 data cells per row.
    check totalRows("abc", 2, 2, 5) == 1   # exactly fills row 0
    check totalRows("abcd", 2, 2, 5) == 2  # 'd' wraps to row 1
    check totalRows("abcdefgh", 2, 2, 5) == 3  # 'abc','def','gh'
    check totalRows("abcdefghi", 2, 2, 5) == 3 # 'abc','def','ghi'

  test "visualCols: CJK counts as 2 cells":
    check visualCols("\u4E2D") == 2   # '中' East Asian Wide

  test "visualCols: emoji counts as 2 cells":
    check visualCols(Rune(0x1F600).toUTF8) == 2   # '😀'

  test "visualCols: combining mark is zero-width":
    check visualCols("a\u0301") == 1   # 'a' + combining acute

  test "totalRows: wide rune wraps at right margin":
    # width 4, prompt 1, contW 1 -> 3 data cells per row. A 2-cell CJK
    # rune fills cells 1-2; a second one (cells 3-4) doesn't fit, wraps.
    check totalRows("\u4E2D\u4E2D", 1, 1, 4) == 2

  test "cursorVisual: wide rune occupies two cells":
    # prompt 0, one CJK rune: cursor advances 2 cells.
    let (r, c) = cursorVisual("\u4E2D", 3, 0, 0, 80)
    check r == 0
    check c == 2

  test "renderBuffer: prompt + text, joined by \\r\\n on wrap":
    let bytes = renderBuffer("abcd", "P ", "  ", 5)
    # 'P abc' on row 0, continuation + 'd' on row 1 (after \r\n).
    check bytes == "P abc\r\n  d"

  test "renderBuffer: continuation prompt for logical lines":
    let bytes = renderBuffer("ab\ncd", "P ", "..", 80)
    check bytes == "P ab\r\n..cd"

  test "renderBuffer: wraps at whitespace, not mid-word":
    # width 7, prompt 2, contW 2 -> 5 data cells per row. "alpha beta"
    # would char-wrap as "alpha"/" beta"; word-wrap keeps "beta" whole.
    let bytes = renderBuffer("alpha beta", "P ", "  ", 7)
    check bytes == "P alpha\r\n  beta"

  test "totalRows: word-wrap keeps words intact":
    # width 7, prompt 2 -> 5 data cells. "aa bb cc" -> "aa bb"/" cc" (2 rows)
    # rather than "aa bb"/" cc" mid-word; "aaa bbb" -> "aaa"/" bbb" (2 rows).
    check totalRows("aa bb cc", 2, 2, 7) == 2
    check totalRows("aaa bbb", 2, 2, 7) == 2

  test "cursorVisual: lands after the word that wrapped":
    # width 7, prompt 2 -> 5 data cells. "alpha beta" wraps after "alpha";
    # cursor at end (position 10) is on row 1, after contW(2) + "beta"(4) = 6.
    let (r, c) = cursorVisual("alpha beta", 10, 2, 2, 7)
    check r == 1
    check c == 6

  test "totalRows: prompt wider than the row contributes fragment rows":
    # The chatgpt signup wizard's models prompt is ~251 cols wide; at
    # width 120 the terminal wraps it over 2 full rows plus a 11-col
    # tail. Those fragment rows are real painted rows: the editor must
    # count them or every keystroke repaints below the stale prompt.
    check totalRows("", 251, 2, 120) == 3
    check totalRows("x", 251, 2, 120) == 3
    check totalRows("", 120, 2, 120) == 2
    check totalRows("", 119, 2, 120) == 1
    check totalRows("", 242, 2, 120) == 3  # exactly 2 full rows, tail at col 2

  test "cursorVisual: wrapped prompt shifts rows and columns":
    # 251-col prompt at width 120: 2 fragment rows, content starts at
    # col 11 on the third row.
    let (r0, c0) = cursorVisual("", 0, 251, 2, 120)
    check r0 == 2
    check c0 == 11
    let (r1, c1) = cursorVisual("x", 1, 251, 2, 120)
    check r1 == 2
    check c1 == 12
    # A narrow prompt keeps the classic behavior.
    let (r2, c2) = cursorVisual("hello", 5, 2, 2, 80)
    check r2 == 0 and c2 == 7

  test "renderBuffer: wrapped prompt's first content span shares its tail row":
    # The prompt bytes wrap on their own (11 cols at width 5 = 2 fragment
    # rows + tail col 1); the first content span continues on the tail row
    # at the wrapped column, so no \r\n separates it from the prompt.
    check renderBuffer("x", "MMMMMMMMMMM", "  ", 5) == "MMMMMMMMMMMx"
    # Text long enough to wrap past the tail row joins later rows with
    # \r\n + cont as usual.
    check renderBuffer("abcdef", "MMMMMMMMMMM", "..", 5) ==
      "MMMMMMMMMMMabcd\r\n..ef"

  test "renderBuffer: over-long word still char-wraps":
    # width 5, prompt 2 -> 3 data cells. "abcdef" has no space; must
    # char-wrap as "abc"/"def" rather than overflow.
    let bytes = renderBuffer("abcdef", "P ", "  ", 5)
    check bytes == "P abc\r\n  def"

  test "totalRows: word-wrap break counts for whitespace edge cases":
    # These inputs previously disagreed between the editor geometry
    # (lineSpans) and the transcript display wrap (rendering.wrapPlain):
    # trailing spaces, overflow spaces, and multi-space runs were counted
    # differently. Pin the geometry row counts that the display must match.
    check totalRows("hello world", 0, 0, 5) == 2      # overflow space is the break
    check totalRows("hello world foo bar baz", 0, 0, 5) == 5
    check totalRows("a b c d e f g h", 0, 0, 5) == 3
    check totalRows("multiple   spaces   here", 0, 0, 5) == 5   # multi-space run
    check totalRows("trailing space ", 0, 0, 5) == 4  # trailing space after wrap
    check totalRows(" leading space", 0, 0, 5) == 4   # leading space at row 0
    check totalRows("x y z  w", 0, 0, 5) == 2         # double space before last word
    check totalRows("a        b", 0, 0, 5) == 2       # long space run

  test "totalRows: char-wrap fallback for words longer than width":
    # No break opportunity: the whole buffer is one over-long word that
    # char-wraps every `width` cells.
    check totalRows("supercalifragilisticexpialidocious word", 0, 0, 5) == 8
    check totalRows("verylongwordwithnobreaks", 0, 0, 5) == 5
    check totalRows("supercalifragilisticexpialidocious word", 0, 0, 2) == 19

  test "renderBuffer: overflow space is the break, not kept on next row":
    # width 5, prompt 0: "hello" fills the row, the space overflows and is
    # itself the break, so "world" starts clean on row 1 (no leading space).
    let bytes = renderBuffer("hello world", "", "", 5)
    check bytes == "hello\r\nworld"

  test "renderBuffer: multi-space run keeps all but one space":
    # width 5: "a" then 8 spaces then "b". Exactly one space collapses
    # into the wrap (the first that overflows the row); the rest are
    # content the user typed: the ones that still fit row 0 are blank
    # cells beyond the painted slice, the others render leading row 1.
    let bytes = renderBuffer("a        b", "", "", 5)
    check bytes == "a\r\n   b"

  test "renderBuffer: word-wrap does not duplicate fragment on original line":
    # width 30, prompt 2, contW 2 -> 28 data cells per row.
    # "This is a word that was broken" wraps after "was"; the fragment
    # "brok" must NOT remain on row 0.
    let bytes = renderBuffer("This is a word that was broken", "P ", "  ", 30)
    check bytes == "P This is a word that was\r\n  broken"

  test "editor prompt marker uses same default style as typed text":
    let d = newDriver()
    d.terminal.write renderBuffer("x", EditorPromptBytes, "  ", 80)
    let prompt = d.grid.cellAt(0, 0)
    let typed = d.grid.cellAt(0, 2)
    check prompt.text == "❯"
    check typed.text == "x"
    check prompt.fgColor == typed.fgColor
    check uint16(prompt.attrs) == uint16(typed.attrs)

# ---------------- Driver: basic typing & submit ----------------

suite "minline drawn caret spans":
  # The drawn caret applies to the interactive app's editors (painter
  # installed); standalone callers keep the physical cursor.
  proc withPainter(ed: var LineEditor) =
    ed.painter = proc(e: var LineEditor) = discard

  test "empty editor draws a reverse space after the prompt":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "\u276f "
    ed.width = 80
    let rows = ed.renderRowSpans()
    check rows.len == 1
    check rows[0] == "\u276f " & CaretCellOn & " " & CaretCellOff

  test "caret mid-text reverses the rune under it":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "hello", position: 2)
    let rows = ed.renderRowSpans()
    check rows == @["P he" & CaretCellOn & "l" & CaretCellOff & "lo"]

  test "caret at end of text appends a reverse space":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "hello", position: 5)
    let rows = ed.renderRowSpans()
    check rows == @["P hello" & CaretCellOn & " " & CaretCellOff]

  test "caret at position 0 reverses the first rune":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "hi", position: 0)
    let rows = ed.renderRowSpans()
    check rows == @["P " & CaretCellOn & "h" & CaretCellOff & "i"]

  test "caret follows logical lines":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.contPrompt = ".."
    ed.width = 80
    ed.line = Line(text: "ab\ncd", position: 3)
    let rows = ed.renderRowSpans()
    check rows == @["P ab", ".." & CaretCellOn & "c" & CaretCellOff & "d"]

  test "caret at the right margin moves to the row below":
    # width 7, prompt 2 -> 5 data cells; "alpha beta" wraps after
    # "alpha". Position 5 sits in the break space between the spans:
    # cursorVisual puts it on row 0 at column 7 == width. The caret
    # belongs where the next typed char lands: the start of the row
    # below (its first rune reversed), never parked on the last cell of
    # the full row (which hid the char the user just typed).
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 7
    ed.line = Line(text: "alpha beta", position: 5)
    let rows = ed.renderRowSpans()
    check rows == @["P alpha", "  " & CaretCellOn & "b" & CaretCellOff & "eta"]

  test "caret at a full row's margin gets a caret-only row below":
    # width 12, prompt 2 -> 10 data cells. Content that fills the row
    # exactly, and trailing spaces typed up to the margin, both land the
    # caret at column == width: the char prints normally and the caret
    # waits on a row of its own below the content: no line break, no
    # content wrapped onto that row until a typed char lands there.
    block contentFillsRow:
      var ed = initEditor()
      withPainter ed
      ed.prompt = "P "
      ed.width = 12
      ed.line = Line(text: "0123456789", position: 10)
      let rows = ed.renderRowSpans()
      check rows == @["P 0123456789", "  " & CaretCellOn & " " & CaretCellOff]
    block spacesReachMargin:
      var ed = initEditor()
      withPainter ed
      ed.prompt = "P "
      ed.width = 12
      ed.line = Line(text: "abcdefg   ", position: 10)
      let rows = ed.renderRowSpans()
      check rows == @["P abcdefg", "  " & CaretCellOn & " " & CaretCellOff]
    block renderBufferAppendsCaretRow:
      let bytes = renderBuffer("0123456789", "P ", "  ", 12, caretAt = 10)
      check bytes == "P 0123456789\r\n  " & CaretCellOn & " " & CaretCellOff

  test "caret advances past a just-typed trailing space":
    # lineSpans excludes trailing break-spaces from the painted slice
    # (contentEnd stops at the last non-space); the caret cell must still
    # step over them or typing a space leaves the caret frozen in place.
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "hello ", position: 6)
    let rows = ed.renderRowSpans()
    check rows == @["P hello " & CaretCellOn & " " & CaretCellOff]

  test "caret advances past trailing spaces before a newline":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.contPrompt = ".."
    ed.width = 80
    ed.line = Line(text: "ab \ncd", position: 3)
    let rows = ed.renderRowSpans()
    check rows == @["P ab " & CaretCellOn & " " & CaretCellOff, "..cd"]

  test "standalone editor (no painter) draws no caret cell":
    var ed = initEditor()
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "hello", position: 2)
    let rows = ed.renderRowSpans()
    check rows == @["P hello"]

  test "deferred submit draws no caret cell":
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 80
    ed.line = Line(text: "queued", position: 6)
    ed.renderSuffix = " \u29D6"
    ed.pendingCaret = true
    let rows = ed.renderRowSpans()
    check rows == @["P queued \u29D6"]

  test "caret deferred onto an empty gap span draws a lone cell":
    # Regression (release-build RangeDefect crash): after a wide rune
    # fills a row's last cells, the drawn caret moves one row down onto
    # a row whose span is an empty break-space gap. The slice arithmetic
    # used to go negative there (newString(-1)) and killed the input
    # thread mid-keystroke on large wrapped prompts. Positions 22-24 all
    # hit it; 24 is a plain rune-aligned caret typed after the rune.
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.contPrompt = "  "
    ed.width = 4
    ed.renderSuffix = " X"
    ed.line = Line(text: "aa \u8A9E\u8A9E b\ncc \u8A9E\u8A9E\u8A9E   dd",
                   position: 24)
    let rows = ed.renderRowSpans()
    check rows == @[
      "P aa",
      "  \u8A9E",
      "  \u8A9E",
      "  b",
      "  cc",
      "  \u8A9E",
      "  \u8A9E",
      "  \u8A9E",
      "  " & CaretCellOn & " " & CaretCellOff,
      "  dd",
      "  X",
    ]
    # Mid-rune byte offsets (an unaligned position no healthy editor
    # produces, but a corrupted history entry can) render, not crash.
    ed.line = Line(text: "aa \u8A9E\u8A9E b\ncc \u8A9E\u8A9E\u8A9E   dd",
                   position: 22)
    let rows22 = ed.renderRowSpans()
    check rows22[8] == "  " & CaretCellOn & " " & CaretCellOff
    check rows22.len == rows.len

  test "lineSpans clamps a truncated final rune to the buffer":
    # A bracketed paste can deliver raw bytes; when the buffer ends
    # mid-rune the walk's last span used to claim bytes past text.len
    # and every renderer sliced out of bounds reading it.
    let spans = lineSpans("\xE8\xAA", 2, 2, 10)
    check spans == @[(start: 0, stop: 2)]
    discard renderBuffer("\xE8\xAA", "P ", "  ", 10, caretAt = 2)
    discard renderBuffer("\xE8", "P ", "  ", 10, caretAt = 1)
    var ed = initEditor()
    withPainter ed
    ed.prompt = "P "
    ed.width = 10
    ed.renderSuffix = ""
    ed.line = Line(text: "ok\xE8", position: 3)
    discard ed.renderRowSpans()

  test "lineSpans terminates when no rune fits after the prompt":
    # Width 2 with a 2-cell continuation prompt leaves no content cell;
    # the char-wrap branch used to re-test the same byte forever, so a
    # narrow-terminal resize hung the input thread inside lineSpans.
    # Now each over-wide rune owns its row and the walk advances.
    let spans = lineSpans("\u8A9E\u8A9E\u8A9E", 2, 2, 2)
    check spans == @[(start: 0, stop: 0), (start: 0, stop: 3),
                     (start: 3, stop: 6), (start: 6, stop: 9)]

  test "caret resting in a break-space gap draws a lone caret cell (gh #59)":
    # A caret typed into a trailing space run sits past the wrap margin,
    # so the drawn caret belongs one row below - on a span that starts
    # past the caret and holds no whole rune. caretSliceBytes used to
    # slice text[sp.start + rl ..< sp.stop] with rl from the rune at
    # sp.start and no clamp to the span: the empty span (8, 8) over
    # "cac c    " produced text[9 ..< 8], a negative-length slice that
    # raised RangeDefect on every repaint through that row.
    var ed = initEditor()
    withPainter ed
    ed.prompt = "ppp"
    ed.contPrompt = "cccc"
    ed.width = 10
    ed.line = Line(text: "cac c    ", position: 7)
    let rows = ed.renderRowSpans()
    check rows.len == 2
    check rows[0] == "pppcac c"
    check rows[1] == "cccc" & CaretCellOn & " " & CaretCellOff

suite "minline editor: basic typing":
  test "type 'hello' + Enter returns 'hello'":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push Enter
    let got = d.run(ed, prompt = "> ")
    check got == "hello"
    check ed.echoRows == 1

  test "first row contains prompt + typed text":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push Enter
    discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0).startsWith("> hello")

  test "buffer is empty after backspace clears every char":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abc"
    d.push Backspace
    d.push Backspace
    d.push Backspace
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

# ---------------- Driver: completion cycling ----------------

suite "minline editor: completion cycle":
  test "Enter right after Tab-cycled completion submits the line":
    # Regression: completeLine used to intercept the keystroke that broke
    # the Tab cycle and only re-printed it when printable, so Enter (and
    # every other non-printable key) was swallowed and the user had to
    # press it twice.
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":modes", ":modem"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model"

  test "Enter after a second Tab (cycled off the first match) submits":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":modes", ":modem"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":modes"

  test "printable key after Tab-cycled completion is kept":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":modes", ":modem"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.pushString "!"
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model!"

  test "backspace after Tab-cycled completion edits the completed word":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":modes", ":modem"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.push Backspace
    d.push Enter
    check d.run(ed, prompt = "> ") == ":mode"

  test "unique completion appends a space so args can be typed":
    # Only one candidate survives the prefix filter: the completed
    # command lands with a trailing space, exactly like a shell.
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":misc"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.pushString "x"
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model x"

  test "directory completion keeps its slash, no space":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @["@alpha/", "@amber/"]
    let d = newDriver()
    d.pushString "@alp"
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "@alpha/"

  test "completion with the cursor mid-line adds no space":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":misc"]
    let d = newDriver()
    d.pushString ":mod zz"
    d.push Left
    d.push Left
    d.push Left
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model zz"

  test "Tab after a space-completed command completes the arg":
    # The trailing space moves the cursor into the arg word; a fresh
    # Tab cycle there completes against that position's candidates.
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      if ' ' in ed.lineText: @["sonnet4", "sonnet45"]
      else: @[":model", ":misc"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model sonnet45"

  test "Tab keeps cycling and wraps around":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":modes", ":modem"]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":modem"
    # Fourth Tab wraps back to the first match.
    d.pushString ":mod"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model"

suite "minline editor: lazy completion extension":
  test "first Tab shows the first match, later Tabs extend, exhaustion wraps":
    var ed = initEditor()
    let all = @["alpha1", "alpha2", "alpha3"]
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @["alpha1"]
    ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
      for m in all:
        if m notin have:
          return @[m]
      return @[]
    let d = newDriver()
    d.pushString "alpha"
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha1"
    # Each later Tab reaches the next lazily discovered match.
    d.pushString "alpha"
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha2"
    d.pushString "alpha"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha3"
    # Past the last match the cycle wraps back to the first.
    d.pushString "alpha"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha1"

  test "unique match with an empty extend result keeps its trailing space":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model", ":misc"]
    ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
      @[]
    let d = newDriver()
    d.pushString ":mod"
    d.push Tab
    d.pushString "x"
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model x"

  test "extend is not called until the last initial match is passed":
    var ed = initEditor()
    var extendCalls = 0
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @["beta1", "beta2"]
    ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
      inc extendCalls
      @[]
    let d = newDriver()
    # Two Tabs stay inside the initial matches: extend is never called.
    d.pushString "beta"
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "beta2"
    check extendCalls == 0
    # The third Tab would wrap past the last known match: that is when
    # the extend hook runs, and an empty result keeps the existing wrap.
    d.pushString "beta"
    d.push Tab
    d.push Tab
    d.push Tab
    d.push Enter
    check d.run(ed, prompt = "> ") == "beta1"
    check extendCalls == 1

# ---------------- Driver: cursor navigation ----------------

suite "minline editor: cursor navigation":
  test "isEscapeTailByte classifies escape continuations":
    # CSI and SS3 introducers are valid tails.
    check minline.isEscapeTailByte(91)   # '['
    check minline.isEscapeTailByte(79)   # 'O'
    # Alt+Enter (ESC CR).
    check minline.isEscapeTailByte(13)
    # Digit and '~' continuations (xterm/kitty function keys).
    check minline.isEscapeTailByte(48)   # '0'
    check minline.isEscapeTailByte(57)   # '9'
    check minline.isEscapeTailByte(126)  # '~'
    # Printable letters ARE valid tails: a real Alt chord (Alt+F, Alt+B,
    # ...) arrives as an ESC + letter burst, so the letter half must be
    # recognized as a continuation. `handleEscape` decides per-binding
    # whether to dispatch the chord or fall back to a bare-Esc cancel.
    check minline.isEscapeTailByte('f'.ord)
    check minline.isEscapeTailByte('b'.ord)
    check minline.isEscapeTailByte('a'.ord)
    check minline.isEscapeTailByte('z'.ord)
    check minline.isEscapeTailByte('A'.ord)
    check minline.isEscapeTailByte('w'.ord)
    check minline.isEscapeTailByte(' '.ord)
    # Ctrl+Alt+H arrives as ESC + backspace byte (0x08).
    check minline.isEscapeTailByte(8)

  test "bare Escape clears a non-empty line, cancels an empty one":
    block nonEmpty:
      # ESC on a non-empty line clears the draft (like Ctrl-C); it does
      # NOT cancel. Distinguishing proof: the read continues and ends with
      # EOF (input exhausted) rather than the InputCancelled a cancel
      # would raise; the draft is gone.
      var ed = initEditor()
      let d = newDriver()
      d.pushString "draft"
      d.push Esc
      expect EOFError:
        discard d.run(ed, prompt = "> ")
      check ed.line.text.len == 0
    block empty:
      var ed = initEditor()
      let d = newDriver()
      d.push Esc
      expect InputCancelled:
        discard d.run(ed, prompt = "> ")

  test "Ctrl+C with text clears the line and erases nothing above it":
    # Ctrl-C on a non-empty line clears the draft in place (it does NOT
    # cancel). The editor owns only its own rendered rows; the row above
    # the prompt is scrollback it must never touch.
    var ed = initEditor()
    let d = newDriver()
    d.terminal.write "previous line\r\n"
    d.pushString "hello"
    d.push CtrlC
    d.push Esc        # line is now empty; ESC cancels and ends the read
    expect InputCancelled:
      discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0) == "previous line"

  test "bare ESC with text clears the draft without erasing scrollback":
    var ed = initEditor()
    let d = newDriver()
    d.terminal.write "previous line\r\n"
    d.pushString "hello"
    d.push Esc        # clear the draft in place (no cancel)
    expect EOFError:  # ESC left the line empty; the read then hits EOF
      discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0) == "previous line"

  test "Ctrl+D exits only from an empty prompt":
    block nonEmpty:
      var ed = initEditor()
      let d = newDriver()
      d.pushString "draft"
      d.push CtrlD
      d.push Enter
      check d.run(ed, prompt = "> ") == "draft"
    block empty:
      var ed = initEditor()
      let d = newDriver()
      d.push CtrlD
      expect EOFError:
        discard d.run(ed, prompt = "> ")

  test "left arrow before middle character, then insert":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    # Move cursor between b and c.
    d.push Left; d.push Left
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abXcd"

  test "Home jumps to start of current logical line":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "first"
    d.push AltEnter   # newline
    d.pushString "second"
    d.push Home
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "first\nXsecond"

  test "End jumps to end of current logical line, not buffer end":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push AltEnter
    d.pushString "cd"
    d.push Up         # to line 1
    d.push Home
    d.push End        # end of line 1 == position 2 (just 'ab')
    d.pushString "Z"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abZ\ncd"

  test "Ctrl+Right and Ctrl+Left jump words across newlines":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar"
    d.push AltEnter
    d.pushString "baz qux"
    # Cursor at end. Ctrl+Left x4 should land at start of "foo".
    d.push CtrlLeft  # before 'qux'
    d.push CtrlLeft  # before 'baz'
    d.push CtrlLeft  # before 'bar'
    d.push CtrlLeft  # before 'foo'
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "<foo bar\nbaz qux"

  test "Alt+F moves forward to start of next word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar baz"
    d.push CtrlA          # start of line
    d.push AltF           # forward -> start of 'bar' (pos 4)
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "foo <bar baz"

  test "Alt+F at last word lands at end of buffer":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar"
    d.push CtrlA          # start
    d.push AltF           # -> start of 'bar' (pos 4)
    d.push AltF           # -> end (pos 7)
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "foo bar<"

  test "Alt+B moves backward to start of previous word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar baz"
    # cursor at end (pos 11); Alt+B x2 lands at start of 'bar' (pos 4)
    d.push AltB           # back -> start of 'baz' (pos 8)
    d.push AltB           # back -> start of 'bar' (pos 4)
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "foo <bar baz"

  test "Alt+B at first word lands at start of buffer":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar"
    d.push AltB           # back -> start of 'bar' (pos 4)
    d.push AltB           # back -> start of 'foo' (pos 0)
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "<foo bar"

  test "Alt+F then Alt+B round-trips to buffer start":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "alpha beta"
    d.push CtrlA          # pos 0
    d.push AltF           # -> start of 'beta' (pos 6)
    d.push AltB           # -> start of 'alpha' (pos 0)
    d.pushString "<"
    d.push Enter
    check d.run(ed, prompt = "> ") == "<alpha beta"

  test "Ctrl+Alt+H deletes back to the most recent word boundary":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "/usr/local/bin"
    d.push CtrlAltH       # delete 'bin' back to '/'
    d.push Enter
    check d.run(ed, prompt = "> ") == "/usr/local/"

  test "Ctrl+Alt+H peels one segment at a time":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "a/b/c"
    d.push CtrlAltH       # delete 'c'
    d.push CtrlAltH       # delete 'b'
    d.push Enter
    check d.run(ed, prompt = "> ") == "a/"

  test "Ctrl+Alt+H stops at non-alphanumeric, keeps the boundary char":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "name.value"
    d.push CtrlAltH       # delete 'value' back to '.'
    d.push Enter
    check d.run(ed, prompt = "> ") == "name."

# ---------------- Driver: multiline newlines ----------------

suite "minline editor: newline insertion (multiline)":
  test "Alt+Enter inserts a real newline, Enter submits":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "first"
    d.push AltEnter
    d.pushString "second"
    d.push Enter
    check d.run(ed, prompt = "> ") == "first\nsecond"
    check ed.echoRows == 2

  test "Kitty Shift+Enter sequence inserts a newline":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "a"
    d.push Kitty: Shift + Enter
    d.pushString "b"
    d.push Enter
    check d.run(ed, prompt = "> ") == "a\nb"

  test "XMod Shift+Enter sequence inserts a newline":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "x"
    d.push XMod: Shift + Enter
    d.pushString "y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "x\ny"
    check rowText(d.grid, 0) == "> x"
    check rowText(d.grid, 1).startsWith("  y")

  test "bare Escape with no pending tail clears the draft in place":
    # `pendingInput` reports no escape tail, so the leading ESC is bare:
    # it clears the draft (like Ctrl-C) and the read continues, letting
    # the next keystroke start a fresh line. The old draft must be gone.
    var ed = initEditor()
    let d = newDriver()
    d.pendingInput = proc(): bool = false
    d.pushString "x"
    d.push Esc
    d.pushString "y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "y"
    check rowText(d.grid, 0) == "> y"

  test "a late OSC 11 reply is swallowed, never painted into the prompt":
    # A terminal that answers the background-color query after the app
    # stopped listening delivers `ESC ] 11 ; rgb:..BEL` into the editor's
    # input. It must be dropped whole, not echoed byte-by-byte around the
    # prompt (which would surface `]11;rgb:0000/0000/0000` as ghost text).
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hi"
    d.push @[27, ']'.ord, '1'.ord, '1'.ord, ';'.ord, 'r'.ord, 'g'.ord,
      'b'.ord, ':'.ord, '0'.ord, '0'.ord, '0'.ord, '0'.ord, '/'.ord,
      '0'.ord, '0'.ord, '0'.ord, '0'.ord, '/'.ord, '0'.ord, '0'.ord,
      '0'.ord, '0'.ord, 7]
    d.pushString "!"
    d.push Enter
    check d.run(ed, prompt = "> ") == "hi!"
    check rowText(d.grid, 0) == "> hi!"
    for r in 0..<d.grid.rows.len:
      check "rgb" notin rowText(d.grid, r)

  test "trailing backslash stays literal — no continuation":
    # The old behaviour appended `\` to the line and re-prompted for a
    # continuation. Now `\` is just text and the line submits.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abc\\"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc\\"

  test "deferred submit keeps multiline editor open and suffix is editable":
    var ed = initEditor()
    var submits: seq[string]
    ed.deferSubmit = true
    ed.onSubmit = proc(e: var LineEditor) =
      submits.add e.line.text
      e.line.position = e.line.text.len
      e.renderSuffix = " (queued)\n"
      e.renderSuffixCursor = true
    ed.onMutate = proc(e: var LineEditor) =
      e.renderSuffix = ""
      e.renderSuffixCursor = false

    let d = newDriver()
    d.pushString "line1"
    d.push AltEnter
    d.pushString "line2"
    d.push Enter
    d.pushString " edited"
    d.push Enter

    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check submits == @["line1\nline2", "line1\nline2 edited"]
    check ed.line.text == "line1\nline2 edited"
    check rowText(d.grid, 1).contains("line2 edited (queued)")
    check rowText(d.grid, 2).strip.len == 0
    check len(ed.history.entries) == 2
    check ed.history.entries[0] == "line1\nline2"
    check ed.history.entries[1] == "line1\nline2 edited"

  test "typing after a queued submit edits the text instead of wiping it":
    # Models the runtime's turn-active submit: Enter queues the text, hides
    # the native caret (pendingCaret), and shows the hourglass suffix. The
    # next keystroke must cancel the queue and keep editing the same text
    # with the cursor where it was, not wipe the line.
    var ed = initEditor()
    var cancelled = 0
    ed.deferSubmit = true
    ed.onSubmit = proc(e: var LineEditor) =
      e.line.position = e.line.text.len
      e.pendingCaret = true
      e.renderSuffix = " ⏣"
    ed.onCancelDeferredSubmit = proc(e: var LineEditor) =
      inc cancelled

    let d = newDriver()
    d.pushString "hello"
    d.push Enter      # queue; pendingCaret on, suffix shown, caret hidden
    d.pushString " world"  # cancels the queue, edits in place
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check cancelled == 1
    check ed.line.text == "hello world"
    check ed.line.position == 11
    check rowText(d.grid, 0).contains("hello world")
    check not rowText(d.grid, 0).contains("⏣")

  test "backspace after a queued submit edits the text, cursor stays":
    var ed = initEditor()
    var cancelled = 0
    ed.deferSubmit = true
    ed.onSubmit = proc(e: var LineEditor) =
      e.line.position = e.line.text.len
      e.pendingCaret = true
      e.renderSuffix = " ⏣"
    ed.onCancelDeferredSubmit = proc(e: var LineEditor) =
      inc cancelled

    let d = newDriver()
    d.pushString "hello"
    d.push Enter      # queue; caret parked at end
    d.push Backspace  # cancels queue, deletes trailing 'o'
    d.pushString "o!"
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check cancelled == 1
    check ed.line.text == "hello!"
    check ed.line.position == 6

  test "first keystroke after a queued submit repaints once, not twice":
    # Regression: the cancel block used to call fullRedraw, then the
    # keystroke handler (printChar -> insertText) called fullRedraw again.
    # Two clear-and-repaints per keystroke flash on terminals without
    # DEC 2026 synchronized output. The fix defers the cancel's repaint to
    # the handler so only one clear (`\x1b[J`) fires for the keystroke.
    var ed = initEditor()
    ed.deferSubmit = true
    ed.onSubmit = proc(e: var LineEditor) =
      e.line.position = e.line.text.len
      e.pendingCaret = true
      e.renderSuffix = " \u2363"
    ed.onCancelDeferredSubmit = proc(e: var LineEditor) = discard

    let d = newDriver()
    d.pushString "hi"
    d.push Enter       # queue; pendingCaret on
    d.pushString " "   # first keystroke after queue: cancels + inserts
    var clearsAfterCancel = 0
    var suffixPainted = false
    let write: WriteProc = proc(s: string) =
      if "\u2363" in s: suffixPainted = true
      # Count clears in frames that no longer show the suffix glyph: those
      # are repaints after the queue was cancelled, i.e. the typed keystroke.
      # The Enter that painted the suffix is excluded (it contains the glyph).
      if suffixPainted and "\u2363" notin s and "\x1b[J" in s:
        inc clearsAfterCancel
      d.terminal.write s
    let getCh: GetChProc = proc(): int = d.terminal.read()
    let widthProc: WidthProc = proc(): int = d.width
    let hasPendingInput: HasPendingInputProc = proc(): bool =
      d.terminal.hasPendingInput()
    expect EOFError:
      discard ed.readLineWith("> ", getCh, write, getWidth = widthProc,
                              hasPendingInput = hasPendingInput)
    check clearsAfterCancel == 1

  test "backspace at start of second logical line joins lines":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push AltEnter
    d.pushString "cd"
    d.push Home     # cursor at start of "cd"
    d.push Backspace     # remove the newline
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"

  test "Up arrow moves to previous visual row, preserving column":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push AltEnter
    d.pushString "efgh"
    # Cursor at end of "efgh" (col 6 with prompt "> ").
    d.push Up
    # Now should be at end of "abcd" (col 6) — same column.
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcdX\nefgh"

  test "Down arrow moves to next visual row":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push AltEnter
    d.pushString "efgh"
    d.push Home
    d.push Up        # row 0, col 0 (would go to history) — actually
                      # falls through to historyPrevious at top row;
                      # since history is empty, no change.
    d.push Down      # back to row 1 col 0
    d.pushString "Y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd\nYefgh"

# ---------------- Driver: visual wrap ----------------

suite "minline editor: terminal-width wrap":
  test "long line wraps to additional rows":
    var ed = initEditor()
    let d = newDriver(width = 10)
    # Prompt "> " (width 2) leaves 8 cells on row 0.
    # Type 12 chars: first 8 on row 0, next 4 on row 1.
    d.pushString "abcdefghijkl"
    d.push Enter
    discard d.run(ed, prompt = "> ")
    check ed.echoRows == 2
    check rowText(d.grid, 0) == "> abcdefgh"
    check rowText(d.grid, 1).startsWith("  ijkl")

  test "edit on wrapped row updates layout in place":
    var ed = initEditor()
    let d = newDriver(width = 10)
    # width 10, prompt "> " (2) -> 8 cells fit on row 0.
    # 10 chars span row 0 ("abcdefgh") + row 1 ("ij").
    d.pushString "abcdefghij"
    d.push Left               # cursor between i and j, on row 1
    d.pushString "X"           # text becomes abcdefghiXj
    d.push Enter
    discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0) == "> abcdefgh"
    check rowText(d.grid, 1).startsWith("  iXj")

  test "Up arrow on wrapped row moves to previous visual row, same logical line":
    var ed = initEditor()
    let d = newDriver(width = 10)
    d.pushString "abcdefghijkl"  # row 0: "abcdefgh", row 1: "ijkl"
    d.push Up                   # cursor on row 0
    d.pushString "?"
    d.push Enter
    # Cursor was at end (after 'l') -> visual col 6 on row 1
    # (contW=2 + "ijkl" -> cols 2..6). Up to row 0 col 6 -> after 'd'
    # (prompt 0..1, 'a'=2, 'b'=3, 'c'=4, 'd'=5, col 6 is after 'd').
    let result = d.run(ed, prompt = "> ")
    check result == "abcd?efghijkl"

  test "Left into a trailing space run at the wrap margin survives (gh #59)":
    # Typing spaces past the margin parks the caret in a break-space
    # run; moving back into it repaints the row whose span starts past
    # the caret. 0.8.0 raised RangeDefect (value out of range: -1 notin
    # 0 .. high) from back() -> fullRedraw -> renderRowSpans ->
    # caretSliceBytes and the editor died mid-keystroke.
    var ed = initEditor()
    ed.contPrompt = "    "
    # The app installs a painter; a plain driver run has none and skips
    # the drawn-caret path the crash lives in. This one mirrors the
    # fatprompt diff painter closely enough to hit renderRowSpans.
    ed.painter = proc(e: var LineEditor) =
      e.prevRowSpans = e.renderRowSpans()
      e.write e.redrawBytes(synchronized = true)
    let d = newDriver(width = 10)
    d.pushString "cac c"
    d.pushString "    "
    d.push Left
    d.push Left
    d.push End
    d.push Enter
    check d.run(ed, prompt = "ppp") == "cac c    "

# ---------------- Driver: terminal resize ----------------

suite "minline editor: terminal resize":
  test "buffer survives a width change mid-edit":
    var ed = initEditor()
    let d = newDriver(width = 20)
    d.pushString "abcdefghijklmnop"
    # All fits on one row at width 20.
    d.push Left
    d.push Left  # cursor between n and o
    # Resize: shrink the terminal.
    d.width = 8
    # Insert a char — triggers re-render at new width.
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcdefghijklmnXop"

  test "echoRows reflects post-resize layout":
    var ed = initEditor()
    let d = newDriver(width = 80)
    d.pushString "abcdefghijklmnop"
    d.width = 8
    d.pushString " "  # trigger re-render
    d.push Enter
    discard d.run(ed, prompt = "> ")
    # After resize: prompt "> " (2) + 17 chars. Row 0 holds 6 chars,
    # row 1 holds 8, row 2 holds 3.
    check ed.echoRows >= 2

# ---------------- Driver: rendered prompt + content ----------------

suite "minline editor: render correctness":
  test "second logical line is prefixed with continuation prompt '  '":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push AltEnter
    d.pushString "cd"
    d.push Enter
    discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0).startsWith("> ab")
    check rowText(d.grid, 1).startsWith("  cd")

  test "Ctrl+U clears the buffer in place":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcdef"
    d.push CtrlU
    d.pushString "xy"
    d.push Enter
    check d.run(ed, prompt = "> ") == "xy"

  test "Ctrl+W deletes the previous word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar baz"
    d.push CtrlW
    d.push Enter
    check d.run(ed, prompt = "> ") == "foo bar "

# ---------------- Driver: bracketed paste ----------------

suite "minline editor: buffer cap":
  test "insertText caps at MaxBufferBytes on a rune boundary and bells":
    var ed = initEditor()
    var outp = ""
    ed.write = proc(s: string) = outp.add s
    ed.insertText repeat("\u8A9E", 200_000)   # 600000 bytes, 524288 fit
    check ed.line.text.len == 524_286         # 174762 whole 3-byte runes
    check ed.line.text == repeat("\u8A9E", 174_762)
    check ed.line.position == ed.line.text.len
    check outp.contains "\a"
    # A full buffer refuses further inserts with just the bell: no
    # repaint bytes follow it because nothing changed.
    ed.line.text = repeat('a', MaxBufferBytes)
    ed.line.position = MaxBufferBytes
    outp.setLen 0
    ed.insertText "more"
    check ed.line.text == repeat('a', MaxBufferBytes)
    check outp == "\a"

  test "changeLine caps oversized replacements":
    var ed = initEditor()
    var outp = ""
    ed.write = proc(s: string) = outp.add s
    ed.changeLine repeat('x', MaxBufferBytes + 5)
    check ed.line.text.len == MaxBufferBytes
    check ed.line.position == MaxBufferBytes
    check outp.contains "\a"

suite "minline editor: bracketed paste":
  test "paste past the cap keeps MaxBufferBytes bytes":
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString repeat('a', MaxBufferBytes + 100)
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    check d.run(ed, prompt = "> ").len == MaxBufferBytes

  test "paste with embedded newline lands as a newline in the buffer":
    var ed = initEditor()
    let d = newDriver()
    # ESC [ 200 ~  PASTE  ESC [ 201 ~
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString "line1\nline2"
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    check d.run(ed, prompt = "> ") == "line1\nline2"
    check ed.echoRows == 2

  test "paste with CRLF line endings keeps one break per line":
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString "line1\r\nline2\r\nline3"
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    check d.run(ed, prompt = "> ") == "line1\nline2\nline3"
    check ed.echoRows == 3

  test "paste with bare-CR line endings keeps breaks (not collapsed)":
    # Regression: a bracketed paste whose content uses bare CR (0x0D) as
    # the line separator — classic Mac, some terminals/clipboards — used
    # to collapse to one line because the clean step stripped every CR.
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString "line1\rline2\rline3"
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    check d.run(ed, prompt = "> ") == "line1\nline2\nline3"
    check ed.echoRows == 3

  test "hidechars: bracketed paste captures key, screen shows only `*`s":
    # Regression for the Ghostty-on-macOS auth-failure report. Pasting an
    # api key in hidden mode must:
    #   1. Land the full key in `ed.line.text` (no early submit on
    #      embedded CR/LF, no silent drops of high UTF-8 bytes from a
    #      stray NBSP/BOM in the clipboard).
    #   2. Render only `*` masks on screen, never the cleartext key.
    var ed = initEditor()
    let d = newDriver()
    # ESC [ 200 ~  "sk-abc<NBSP>123\n"  ESC [ 201 ~  Enter
    d.push @[27, 91, 50, 48, 48, 126]
    d.pushString "sk-abc"
    d.push @[0xC2, 0xA0]  # UTF-8 NBSP, must be silently dropped
    d.pushString "123\n"  # trailing newline inside paste, must NOT submit
    d.push @[27, 91, 50, 48, 49, 126]
    d.push Enter
    let got = d.run(ed, prompt = "> ", hidechars = true)
    check got == "sk-abc123"
    # Screen must not contain the key plaintext; just `*`s after the prompt.
    let row0 = rowText(d.grid, 0)
    check "sk-abc" notin row0
    check "123" notin row0
    check row0.startsWith("> *********")  # 9 stars: sk-abc + 123

  test "hidechars: per-byte typed key still works (no bracketed paste)":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "secret42"
    d.push Enter
    check d.run(ed, prompt = "> ", hidechars = true) == "secret42"
    check rowText(d.grid, 0).startsWith("> ********")

  test "hidechars: paste with trailing newline dropped, Enter submits":
    # When bracketed paste is NOT active and a paste contains a trailing
    # newline (common when copying from browsers/password managers), the
    # per-byte handler must drop the embedded newline instead of submitting
    # the key early. The paste burst is detected because further input
    # (the real Enter) is still pending in stdin.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "sk-ant-key\n"  # paste with trailing newline
    d.push Enter                  # real Enter press
    let got = d.run(ed, prompt = "> ", hidechars = true)
    check got == "sk-ant-key"
    check rowText(d.grid, 0).startsWith("> *********")  # 9 stars

  test "hidechars: typed key with Enter submits normally":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "sk-ant-key"
    d.push Enter
    check d.run(ed, prompt = "> ", hidechars = true) == "sk-ant-key"
    check rowText(d.grid, 0).startsWith("> *********")  # 9 stars

# ---------------- SIGWINCH / EINTR ----------------

suite "minline editor: SIGWINCH EINTR":
  test "SIGWINCH before first keypress recovers":
    var ed = initEditor()
    ed.width = 20
    var keys: seq[int] = @[-1]
    keys.add toSeq("hello".mapIt(it.ord))
    keys.add Enter
    var ki = 0
    let getCh: GetChProc = proc(): int =
      let idx = ki; inc ki
      if keys[idx] == -1:
        markResizePending()
        raise newException(IOError, "Interrupted system call")
      result = keys[idx]
    let write = proc(s: string) = discard
    let result = ed.readLineWith("> ", getCh, write)
    check result == "hello"

  test "SIGWINCH mid-input rewraps and continues":
    var ed = initEditor()
    ed.width = 20
    var keys: seq[int] = toSeq("abcdefghij".mapIt(it.ord))
    keys.add -1  # SIGWINCH: shrink width
    keys.add toSeq("kl".mapIt(it.ord))
    keys.add Enter
    var ki = 0
    let getCh: GetChProc = proc(): int =
      let idx = ki; inc ki
      if keys[idx] == -1:
        markResizePending()
        ed.width = 10
        raise newException(IOError, "Interrupted system call")
      result = keys[idx]
    var grid: seq[string]
    let write = proc(s: string) =
      for line in s.split("\r\n"):
        grid.add(line)
    let result = ed.readLineWith("> ", getCh, write)
    check result == "abcdefghijkl"
    check ed.echoRows >= 2

  test "rapid consecutive SIGWINCH recovers":
    var ed = initEditor()
    ed.width = 80
    var keys: seq[int] = @[-1, -1]
    keys.add toSeq("x".mapIt(it.ord))
    keys.add Enter
    var ki = 0
    let getCh: GetChProc = proc(): int =
      let idx = ki; inc ki
      if keys[idx] == -1:
        markResizePending()
        raise newException(IOError, "Interrupted system call")
      result = keys[idx]
    let write = proc(s: string) = discard
    let result = ed.readLineWith("> ", getCh, write)
    check result == "x"

  test "non-SIGWINCH IOError re-raises":
    var ed = initEditor()
    ed.width = 80
    let getCh: GetChProc = proc(): int =
      raise newException(IOError, "real I/O error")
    let write = proc(s: string) = discard
    expect IOError:
      discard ed.readLineWith("> ", getCh, write)
suite "minline editor: unicode input":
  proc feedBytes(bytes: openArray[int]; width = 80): string =
    var ed = initEditor()
    ed.width = width
    var keys: seq[int] = @bytes
    keys.add Enter
    var ki = 0
    let getCh: GetChProc = proc(): int =
      let idx = ki; inc ki
      result = keys[idx]
    let write = proc(s: string) = discard
    ed.readLineWith("> ", getCh, write)

  test "typed multibyte (2-byte) survives":
    # "\xC3\xA9" = 'é'
    check feedBytes([0xC3, 0xA9]) == "\xc3\xa9"

  test "typed CJK (3-byte) survives":
    # "\xE4\xB8\xAD" = '中'
    check feedBytes([0xE4, 0xB8, 0xAD]) == "\xe4\xb8\xad"

  test "typed emoji (4-byte) survives":
    # "\xF0\x9F\x98\x80" = '😀'
    check feedBytes([0xF0, 0x9F, 0x98, 0x80]) == "\xf0\x9f\x98\x80"

  test "mixed ASCII and multibyte":
    # "a\xC3\xA9z"
    let bytes = toSeq("a".items).mapIt(it.ord) & @[0xC3, 0xA9] &
      toSeq("z".items).mapIt(it.ord)
    check feedBytes(bytes) == "a\xc3\xa9z"

  test "malformed lead byte with no continuation is dropped":
    # 0xC3 is a 2-byte lead; a following ASCII byte (not a continuation)
    # makes the sequence invalid. The lead is discarded and the ASCII byte
    # is typed normally.
    check feedBytes([0xC3, 0x41]) == "A"

# ---------------- termPeeked draining ----------------

suite "minline editor: termPeeked drain":
  test "getchr drains termPeeked before reading stdin":
    termPeeked = 'Z'.ord
    let c = getchr()
    check c == 'Z'.ord.cint
    check termPeeked == -1

  test "readLineWith getCh drains termPeeked first":
    termPeeked = 'X'.ord
    var ed = initEditor()
    let d = newDriver()
    d.push Enter
    let got = d.run(ed, prompt = "> ")
    check got == "X"
    check termPeeked == -1

  test "unbound Alt chord cancels and puts the letter back":
    # ESC + a printable letter with no KEYMAP binding behaves like a
    # bare Escape (cancel) but the letter is stashed in `escPutback` so
    # the next readLineWith prints it instead of swallowing it. This is
    # the burst-chord equivalent of bare-Esc-then-typing.
    termPeeked = -1
    var ed = initEditor()
    let d = newDriver()
    d.pendingInput = proc(): bool =
      if d.terminal.input.hasPendingInput:
        let b = d.terminal.input.read()
        if isEscapeTailByte(b):
          termPeeked = b
          return true
        termPeeked = b
        return false
      return false
    d.push Esc
    d.pushString "x"
    expect InputCancelled:
      discard d.run(ed, prompt = "> ")
    # 'x' is a printable tail, so it was consumed as the chord letter and
    # stashed in escPutback (not termPeeked) for the next readLineWith.
    check ed.escPutback == 'x'.ord
    d.push Enter
    let got = d.run(ed, prompt = "> ")
    check got == "x"
    check ed.escPutback == -1

  test "peeked tail byte feeds escape sequence":
    termPeeked = -1
    var ed = initEditor()
    let d = newDriver()
    d.pendingInput = proc(): bool =
      if d.terminal.input.hasPendingInput:
        let b = d.terminal.input.read()
        if isEscapeTailByte(b):
          termPeeked = b
          return true
        termPeeked = b
        return false
      return false
    d.pushString "abc"
    d.push Left   # Esc [ D
    d.pushString "X"
    d.push Enter
    let got = d.run(ed, prompt = "> ")
    # Cursor moved left before 'X', so X is inserted between 'b' and 'c'.
    check got == "abXc"
    check termPeeked == -1

suite "minline editor: terminal reply filtering":
  test "unsolicited DSR reply is dropped, not fed to the editor":
    # A cursor-position report (`CSI row ; col R`) arriving mid-input —
    # e.g. something queried the terminal while the reader owns stdin —
    # must not surface as phantom keystrokes. The terminaldbg probe hit
    # this live: its own DSR answer raced the reader.
    termPeeked = -1
    pushedBack.clear()
    var captured: seq[string] = @[]
    let prevHook = replyCaptureHook
    replyCaptureHook = proc(bytes: string) = captured.add bytes
    defer: replyCaptureHook = prevHook
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hi"
    d.pushString "\x1b[12;3R"
    d.push Enter
    let got = d.run(ed, prompt = "> ")
    check got == "hi"
    check captured == @["\x1b[12;3R"]

  test "DSR reply between typed chars leaves input intact":
    termPeeked = -1
    pushedBack.clear()
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.pushString "\x1b[1;1R"
    d.pushString "cd"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"

  test "arrow keys and Alt chords still work past the filter":
    # The filter must replay non-reply escape sequences: CSI finals other
    # than R/c (arrows) and Alt chords (ESC + printable) reach the editor.
    termPeeked = -1
    pushedBack.clear()
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abc"
    d.push Left
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abXc"

suite "minline editor: shortcuts":
  const CtrlG = @[7]
  const CtrlT = @[20]
  var histFile = ""

  setup:
    histFile = getTempDir() / "3code-shortcuts-hist-" & $getCurrentProcessId()
    removeFile(histFile)

  teardown:
    minline.configuredShortcuts = initTable[string, string]()
    removeFile(histFile)

  test "remap clear to CtrlG":
    var ed = initEditor(historyFile = histFile)
    let d = newDriver()
    minline.configuredShortcuts = {"clear": "CtrlG"}.toTable
    d.pushString "abc"
    d.push CtrlG
    d.push Enter
    check d.run(ed, prompt = "> ") == ""
    check ed.history.entries.len == 1
    check ed.history.entries[^1] == "abc"

  test "DoubleCtrlC requires two presses on empty line":
    var ed = initEditor(historyFile = histFile)
    let d = newDriver()
    minline.configuredShortcuts = {"cancel": "DoubleCtrlC", "clear": ""}.toTable
    d.push CtrlC
    d.push CtrlC
    expect InputCancelled:
      discard d.run(ed, prompt = "> ")

  test "clear adds text to history":
    var ed = initEditor(historyFile = histFile)
    let d = newDriver()
    minline.configuredShortcuts = {"clear": "CtrlG"}.toTable
    d.pushString "hello"
    d.push CtrlG
    d.push Up
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello"
    check ed.history.entries[^1] == "hello"

  test "unbinding clear makes Esc cancel instead of clear":
    var ed = initEditor(historyFile = histFile)
    let d = newDriver()
    minline.configuredShortcuts = {"clear": ""}.toTable
    d.pushString "hello"
    d.push Esc
    expect InputCancelled:
      discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0) == "> hello"

  test "unbound ctrl keys are swallowed, never literal characters":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[15]     # Ctrl+O: never bound, must not insert or cancel
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"

  test "plain CtrlE is end-of-line, not edit-in-editor":
    # The default spec once read "AltE CtrlX CtrlE" with no chord
    # grammar, which bound bare Ctrl+E to the editor on top of
    # end-of-line. Ctrl+E must only move the cursor.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlA
    d.pushString "X"
    d.push CtrlE
    d.pushString "Y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "XabY"

  test "chord: two keys in sequence run one command":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts =
      {"transpose-chars": "CtrlG>CtrlT"}.toTable
    d.pushString "ab"
    d.push CtrlG
    d.push CtrlT
    d.push Enter
    check d.run(ed, prompt = "> ") == "ba"

  test "chord prefix defers without selection, dead end swallowed":
    var ed = initEditor()
    let d = newDriver()
    # Default CtrlX starts the CtrlX>CtrlE chord: with no selection it
    # must defer, and a dead-end completion is swallowed.
    d.pushString "ab"
    d.push @[24]     # chord prefix
    d.push CtrlE    # named dead end: swallowed
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"

  test "chord: CtrlX then a digit runs the binding (Ctrl+digit fallback)":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts =
      {"transpose-chars": "CtrlX>0"}.toTable
    d.pushString "ab"
    d.push @[24]     # Ctrl-X: the universal prefix
    d.pushString "0" # the digit extends it to CtrlX>0
    d.push Enter
    check d.run(ed, prompt = "> ") == "ba"

  test "chord: an unbound digit after CtrlX is swallowed, typing resumes":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = initTable[string, string]()
    d.pushString "ab"
    d.push @[24]     # Ctrl-X starts the default CtrlX>CtrlE chord
    d.pushString "7" # no CtrlX>7 binding: dead end, swallowed
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"

  test "chord abandoned by Esc and by a printable":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts =
      {"transpose-chars": "CtrlT CtrlG>CtrlT"}.toTable
    d.pushString "ab"
    d.push CtrlG
    d.pushString "z"    # printable while pending: swallowed, chord gone
    d.push CtrlT         # no chord pending: the single-key binding runs
    d.push Enter
    check d.run(ed, prompt = "> ") == "ba"

    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "ab"
    d2.push CtrlG
    d2.push Esc          # bare Esc abandons the chord, no line clear
    expect EOFError:     # queue drained: nothing else was pushed
      discard d2.run(ed2, prompt = "> ")
    check not ed2.canceled
    check ed2.line.text == "ab"

  test "one input, several trigger keys: plain, chord, and cmd":
    # A value lists alternative triggers: any one of them fires the
    # command. Plain key, chord, and kitty-protocol Cmd key mixed.
    minline.configuredShortcuts =
      {"transpose-chars": "CtrlT CtrlG>CtrlT CmdT"}.toTable
    block:
      var ed = initEditor()
      let d = newDriver()
      d.pushString "ab"
      d.push CtrlT
      d.push Enter
      check d.run(ed, prompt = "> ") == "ba"
    block:
      var ed = initEditor()
      let d = newDriver()
      d.pushString "ab"
      d.push CtrlG
      d.push CtrlT
      d.push Enter
      check d.run(ed, prompt = "> ") == "ba"
    block:
      var ed = initEditor()
      let d = newDriver()
      d.pushString "ab"
      d.push @[27, 91, 49, 49, 54, 59, 57, 117]  # CSI 116;9 u = cmd+t
      d.push Enter
      check d.run(ed, prompt = "> ") == "ba"
    minline.configuredShortcuts = initTable[string, string]()

  test "chord with a longer alternative: exact wins over prefix":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts =
      {"transpose-chars": "CtrlG>CtrlT", "home": "CtrlG>CtrlT>CtrlA"}.toTable
    d.pushString "xy"
    d.push CtrlG
    d.push CtrlT    # exact A>B fires even though A>B>C also exists
    d.push Enter
    check d.run(ed, prompt = "> ") == "yx"

# ---------------- Driver: kitty keyboard protocol ----------------

const
  KittyCtrlA* = @[27, 91, 57, 55, 59, 53, 117]       # CSI 97;5 u
  KittyCmdA* = @[27, 91, 57, 55, 59, 57, 117]       # CSI 97;9 u
  KittyCtrlE* = @[27, 91, 49, 48, 49, 59, 53, 117]   # CSI 101;5 u
  KittyCmdT* = @[27, 91, 49, 49, 54, 59, 57, 117]    # CSI 116;9 u
  KittyEsc* = @[27, 91, 50, 55, 117]                  # CSI 27 u
  KittyShiftEnter* = @[27, 91, 49, 51, 59, 50, 117]  # CSI 13;2 u
  KittyAltBackspace* = @[27, 91, 49, 50, 55, 59, 51, 117]  # CSI 127;3 u
  KittyCmdBackspace* = @[27, 91, 49, 50, 55, 59, 57, 117]  # CSI 127;9 u
  CmdLeftSeq* = @[27, 91, 49, 59, 57, 68]            # CSI 1;9 D
  XModShiftSpace* = @[27, 91, 50, 55, 59, 50, 59, 51, 50, 126]  # CSI 27;2;32 ~

suite "minline editor: kitty keyboard protocol":
  test "CSI u ctrl+letter maps to the control key":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push KittyCtrlA   # ctrl+a -> home
    d.pushString "X"
    d.push KittyCtrlE   # ctrl+e -> end
    d.pushString "Y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "XabY"

  test "CSI u cmd+letter is a bindable key":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"transpose-chars": "CmdT"}.toTable
    d.pushString "ab"
    d.push KittyCmdT
    d.push Enter
    check d.run(ed, prompt = "> ") == "ba"
    minline.configuredShortcuts = initTable[string, string]()

  test "CSI u cmd+a selects all by default":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push KittyCmdA
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.selAnchor == 0
    check ed.line.position == 5

  test "CSI u cmd+a: typing replaces the whole buffer":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two"
    d.push KittyCmdA
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "X"

  test "unbound cmd+a is a dead key":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"select-all": ""}.toTable
    d.pushString "one two"
    d.push KittyCmdA
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "one twoX"
    minline.configuredShortcuts = initTable[string, string]()

  test "CSI 27 u behaves like the Esc key":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"clear": ""}.toTable
    d.pushString "hello"
    d.push KittyEsc
    expect InputCancelled:
      discard d.run(ed, prompt = "> ")
    minline.configuredShortcuts = initTable[string, string]()

  test "CSI 13;2 u inserts a newline (Shift+Enter)":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push KittyShiftEnter
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab\nc"

  test "CSI 32;2 u inserts a space (Shift+Space)":
    # kitty-protocol terminals report shift+space as `CSI 32;2 u` because
    # space has no shifted glyph; the press must still type a space.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[27, 91, 51, 50, 59, 50, 117]  # CSI 32;2 u
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab c"

  test "CSI 32 u (report-all-keys space) inserts a space":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[27, 91, 51, 50, 117]  # CSI 32 u
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab c"

  test "CSI 32;6 u (ctrl+shift+space) stays unbound":
    # Only shift may keep space's text meaning; real modifier chords
    # (ctrl+shift here) remain dead keys like other unbound CSI u codes.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[27, 91, 51, 50, 59, 54, 117]  # CSI 32;6 u
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"

  test "xterm modifyOtherKeys shift+space inserts a space":
    # `CSI 27;2;32 ~` (iTerm2/xterm with modifyOtherKeys): shift+space
    # must type a space there too, not vanish.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push XModShiftSpace
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab c"

  test "cmd+left is bindable (no default)":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"home": "CmdLeft"}.toTable
    d.pushString "ab"
    d.push CmdLeftSeq
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "Xab"
    minline.configuredShortcuts = initTable[string, string]()

    # Without a binding the chord is dead: the buffer is untouched.
    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "ab"
    d2.push CmdLeftSeq
    d2.pushString "X"
    d2.push Enter
    check d2.run(ed2, prompt = "> ") == "abX"

  test "alt+backspace and cmd+backspace are bindable":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts =
      {"delete-word-left": "AltBackspace",
       "delete-to-bol": "CmdBackspace"}.toTable
    d.pushString "one two"
    d.push KittyAltBackspace
    d.push Enter
    check d.run(ed, prompt = "> ") == "one "

    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "hello"
    d2.push KittyCmdBackspace
    d2.push Enter
    check d2.run(ed2, prompt = "> ") == ""
    minline.configuredShortcuts = initTable[string, string]()

  when defined(posix):
    test "suspend is a registered command, not just a legacy keymap key":
      # Regression lock for Ctrl-Z dying on kitty-protocol terminals: the
      # kitty CSI-u decoder dispatches by command name only, so a command
      # that exists in the shortcut defaults but has no registered handler
      # is a silent no-op there (the legacy 0x1a path masked it by falling
      # back to KEYMAP). "suspend" must resolve in the command table.
      var ed = initEditor()
      let d = newDriver()
      d.push Enter
      discard d.run(ed, prompt = "> ")
      check minline.CommandProcsAll.hasKey("suspend")

  test "CSI u ctrl+shift+letter is a bindable key":
    # CSI 107;6 u = ctrl+shift+k. The distinct ctrl+shift name must reach
    # a command bound to it (delete-to-eol here); the buffer survives
    # when nothing is bound (next test).
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"delete-to-eol": "CtrlShiftK"}.toTable
    d.pushString "one two"
    d.push CtrlA  # cursor home: delete-to-eol must empty the line
    d.push @[27, 91, 49, 48, 55, 59, 54, 117]
    d.push Enter
    check d.run(ed, prompt = "> ") == ""
    minline.configuredShortcuts = initTable[string, string]()

  test "CSI u ctrl+shift+letter falls back to the ctrl+letter meaning":
    # CSI 101;6 u = ctrl+shift+e. Nothing binds ctrl+shift+e, so the
    # shift bit drops and the press keeps its readline meaning (C-e:
    # end of line) instead of dying as an unbound key.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[27, 91, 49, 48, 49, 59, 54, 117]
    d.pushString "Y"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abY"

  test "CSI u ctrl+9 does not reach retry (Ctrl-G does)":
    # CSI 57;5 u. DefaultShortcuts binds "retry" to Ctrl-G now; the
    # digit reports are consumed by the editor as ordinary (unbound)
    # keys, so even an installed handler never fires on ctrl+9.
    var ed = initEditor()
    let d = newDriver()
    ed.history.entries.addLast "older entry"
    d.push @[27, 91, 53, 55, 59, 53, 117]
    d.pushString "older"
    d.push Enter
    check d.run(ed, prompt = "> ") == "older"
    var fired = 0
    let retryKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc fired
    minline.CommandProcs["retry"] = retryKey
    minline.CommandProcsAll["retry"] = retryKey
    var ed2 = initEditor()
    let d2 = newDriver()
    d2.push @[27, 91, 53, 55, 59, 53, 117]
    d2.push Enter
    discard d2.run(ed2, prompt = "> ")
    check fired == 0
    # Ctrl-G (BEL, 0x07) is the retry key by default: the same handler
    # runs there.
    var ed3 = initEditor()
    let d3 = newDriver()
    d3.push @[7]
    d3.push Enter
    discard d3.run(ed3, prompt = "> ")
    check fired == 1
    minline.CommandProcs.del("retry")
    minline.CommandProcsAll.del("retry")

  test "CSI u ctrl+8 and ctrl+5 both run expand-shell":
    # CSI 56;5 u (ctrl+8) and CSI 53;5 u (ctrl+5): `expand-shell` is bound
    # to both, so a terminal that reports either digit expands the live
    # shell viewport. Nothing installed yet: the press is inert and the
    # typed line survives.
    var fires = 0
    let expandShellKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc fires
    minline.CommandProcs["expand-shell"] = expandShellKey
    minline.CommandProcsAll["expand-shell"] = expandShellKey
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 53, 54, 59, 53, 117]   # ctrl+8
    d.push @[27, 91, 53, 51, 59, 53, 117]   # ctrl+5
    d.pushString "ok"
    d.push Enter
    check d.run(ed, prompt = "> ") == "ok"
    check fires == 2
    minline.CommandProcs.del("expand-shell")
    minline.CommandProcsAll.del("expand-shell")

# ---------------- Driver: selection ----------------

const
  ShiftLeft* = @[27, 91, 49, 59, 50, 68]
  ShiftRight* = @[27, 91, 49, 59, 50, 67]
  ShiftHome* = @[27, 91, 49, 59, 50, 72]
  ShiftEnd* = @[27, 91, 49, 59, 50, 70]
  CtrlShiftLeft* = @[27, 91, 49, 59, 54, 68]
  CtrlShiftRight* = @[27, 91, 49, 59, 54, 67]
  CtrlK* = @[11]
  CtrlT* = @[20]
  CtrlY* = @[25]
  CtrlU* = @[21]
  AltD* = @[27, 100]
  AltW* = @[27, 119]
  AltY* = @[27, 121]
  AltDot* = @[27, 46]
  AltR* = @[27, 114]
  AltP* = @[27, 112]
  AltN* = @[27, 110]
  AltLess* = @[27, 60]
  AltGreater* = @[27, 62]
  CtrlUnderscore* = @[31]
  CtrlR* = @[18]
  CtrlS* = @[19]
  CtrlG* = @[7]
  CtrlQ* = @[17]
  AltT* = @[27, 116]
  AltU* = @[27, 117]
  AltL* = @[27, 108]
  AltC* = @[27, 99]
  AltSpace* = @[27, 32]
  CtrlAt* = @[0]
  CtrlCloseBracket* = @[29]

proc selCells*(g: Grid, r: int): int =
  ## Count reverse-video cells on row `r` (the selection highlight).
  var c = 0
  while c < g.width:
    if g.cellAttr(r, c).hasAttr(saReverse): inc result
    inc c

suite "minline editor: selection":
  test "shift+left selects the previous char":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push ShiftLeft
    d.push ShiftLeft
    d.push Enter
    discard d.run(ed, prompt = "> ")
    check ed.selAnchor == -1  # submit clears the view state
    # Re-run without submit to inspect the live selection.
    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "hello"
    d2.push ShiftLeft
    d2.push ShiftLeft
    d2.pushString ""  # no-op
    expect EOFError:
      discard d2.run(ed2, prompt = "> ")
    check ed2.selAnchor == 5
    check ed2.line.position == 3
    check selCells(d2.grid, 0) == 2

  test "typing replaces the selection":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push ShiftHome
    d.pushString "H"
    d.push Enter
    check d.run(ed, prompt = "> ") == "H"

  test "backspace deletes the selection":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push ShiftHome
    d.push Backspace
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

  test "plain motion drops the selection":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push ShiftLeft
    d.push ShiftLeft
    d.push Left
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    # Left cleared the anchor; the text is intact.
    check ed.selAnchor == -1
    check ed.line.text == "hello"

  test "CSI u ctrl+digit keys bind (ctrl+1/2/4 ask-answer defaults)":
    # CSI 49;5 u = ctrl+1. DefaultShortcuts binds "allow" to Ctrl1; with
    # no handler installed the press is inert; with one installed it
    # runs, and typing after it is untouched text.
    var fired = false
    let allowKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      fired = true
    minline.CommandProcs["allow"] = allowKey
    minline.CommandProcsAll["allow"] = allowKey
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 52, 57, 59, 53, 117]  # CSI 49;5 u = ctrl+1
    d.pushString "x"
    d.push Enter
    check d.run(ed, prompt = "> ") == "x"
    check fired
    minline.CommandProcs.del("allow")
    minline.CommandProcsAll.del("allow")

  test "xterm modifyOtherKeys ctrl+digit keys bind (ctrl+1/2/4/8)":
    # Older iTerm2, xterm, tmux (`extended-keys`), and VS Code report
    # Ctrl+digit as `CSI 27 ; 5 ; <ascii> ~` instead of kitty CSI u.
    var fired: seq[string]
    proc makeCb(tag: string): minline.KeyCallback =
      result = proc(ed: var minline.LineEditor) =
        fired.add tag
    for name in ["allow", "allow-dir", "deny", "expand-shell"]:
      let cb = makeCb(name)
      minline.CommandProcs[name] = cb
      minline.CommandProcsAll[name] = cb
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 50, 55, 59, 53, 59, 52, 57, 126]  # CSI 27;5;49 ~ (ctrl+1)
    d.push @[27, 91, 50, 55, 59, 53, 59, 53, 48, 126]  # CSI 27;5;50 ~ (ctrl+2)
    d.push @[27, 91, 50, 55, 59, 53, 59, 53, 50, 126]  # CSI 27;5;52 ~ (ctrl+4)
    d.push @[27, 91, 50, 55, 59, 53, 59, 53, 54, 126]  # CSI 27;5;56 ~ (ctrl+8)
    d.pushString "x"
    d.push Enter
    check d.run(ed, prompt = "> ") == "x"
    check fired == @["allow", "allow-dir", "deny", "expand-shell"]
    for name in ["allow", "allow-dir", "deny", "expand-shell"]:
      minline.CommandProcs.del(name)
      minline.CommandProcsAll.del(name)

  test "CSI u subparameters (event type, base layout key) and numpad digits":
    # `CSI 49;5:1 u` (press) fires, `CSI 49;5:3 u` (release) is ignored,
    # `CSI 38::49;5 u` (non-US layout base key '1') fires, and
    # `CSI 57400;5 u` (kitty numpad KP_1) fires.
    var fires = 0
    let allowKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc fires
    minline.CommandProcs["allow"] = allowKey
    minline.CommandProcsAll["allow"] = allowKey
    var ed = initEditor()
    let d = newDriver()
    d.push @[27, 91, 52, 57, 59, 53, 58, 49, 117]          # CSI 49;5:1 u
    d.push @[27, 91, 52, 57, 59, 53, 58, 51, 117]          # CSI 49;5:3 u (release)
    d.push @[27, 91, 51, 56, 58, 58, 52, 57, 59, 53, 117]  # CSI 38::49;5 u
    d.push @[27, 91, 53, 55, 52, 48, 48, 59, 53, 117]      # CSI 57400;5 u
    d.pushString "z"
    d.push Enter
    check d.run(ed, prompt = "> ") == "z"
    check fires == 3
    minline.CommandProcs.del("allow")
    minline.CommandProcsAll.del("allow")

  test "isearch accepts on kitty ESC and aborts on modifyOtherKeys Ctrl+G":
    var ed = initEditor()
    ed.history.entries.addLast "alpha beta"
    let d = newDriver()
    d.push CtrlR
    d.pushString "alp"
    d.push KittyEsc     # CSI 27 u accepts the match without clearing
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha beta"

    var ed2 = initEditor()
    ed2.history.entries.addLast "alpha beta"
    let d2 = newDriver()
    d2.pushString "draft"
    d2.push @[27, 91, 50, 55, 59, 53, 59, 49, 49, 52, 126]  # CSI 27;5;114 ~ (ctrl+r)
    d2.pushString "alp"
    d2.push @[27, 91, 50, 55, 59, 53, 59, 49, 48, 51, 126]  # CSI 27;5;103 ~ (ctrl+g)
    d2.push Enter
    check d2.run(ed2, prompt = "> ") == "draft"

  test "ctrl+x no longer cuts the selection":
    # Ctrl-X is the emacs prefix again. A Ctrl-X press with a selection
    # active must not cut: it opens the chord (or dies as a dead end)
    # and leaves the text, the selection and the kill ring alone.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello world"
    d.push CtrlA
    d.push ShiftRight
    d.push ShiftRight
    d.push ShiftRight
    d.push ShiftRight
    d.push ShiftRight
    d.push @[24]        # Ctrl-X: chord prefix, not a cut
    d.pushString "x"    # CtrlX>x: exchange point and mark
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello world"
    check ed.lastKill == ""

  test "a user-bound cut key still cuts the selection":
    # Cut ships unbound (Ctrl-X is the prefix), but binding it in
    # [shortcuts] keeps the text-widget behavior: with a selection the
    # key cuts instead of acting on the line.
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"cut": "CtrlG"}.toTable
    d.pushString "hello world"
    d.push CtrlA
    d.push ShiftEnd
    d.push @[7]   # Ctrl-G: this session's cut key
    d.push Enter
    check d.run(ed, prompt = "> ") == ""
    check ed.lastKill == "hello world"

  test "alt+w copies without deleting":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push ShiftHome
    d.push AltW
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello"
    check ed.lastKill == "hello"

  test "ctrl+y yanks the kill ring":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push ShiftHome
    d.push @[11]   # Ctrl-K kills to end of line
    d.push CtrlY
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"

  test "shift+home/end select within the logical line":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push AltEnter
    d.pushString "cdef"
    d.push ShiftHome
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.selAnchor == 7
    check ed.line.position == 3

  test "ctrl+shift+left/right select by word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two"
    d.push CtrlShiftLeft
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.selAnchor == 7
    check ed.line.position == 4

  test "selection renders across a wrap":
    var ed = initEditor()
    let d = newDriver(width = 10)
    d.pushString "abcdefghij"
    d.push ShiftHome
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check selCells(d.grid, 0) > 0
    check selCells(d.grid, 1) > 0

  test "selection survives rebind of select-left":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"select-left": "CtrlG"}.toTable
    d.pushString "xy"
    d.push @[7]
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.selAnchor == 2
    check ed.line.position == 1
    minline.configuredShortcuts = initTable[string, string]()

suite "minline editor: new edit ops":
  test "ctrl+k deletes to end of line":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push CtrlA
    d.push @[1]  # already at start; move right twice
    d.push Right
    d.push Right
    d.push CtrlK
    d.push Enter
    check d.run(ed, prompt = "> ") == "he"

  test "ctrl+u deletes to start of line":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push CtrlA
    d.push Right
    d.push Right
    d.push CtrlU
    d.push Enter
    check d.run(ed, prompt = "> ") == "llo"

  test "ctrl+u from end of line clears it":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push CtrlU
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

  test "ctrl+u spares other logical lines":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one"
    d.push AltEnter
    d.pushString "two"
    d.push CtrlU
    d.push Enter
    check d.run(ed, prompt = "> ") == "one\n"

  test "ctrl+w then ctrl+y restores the killed word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello world"
    d.push CtrlW
    d.push CtrlY
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello world"

  test "consecutive ctrl+w kills append into one ring entry":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two three"
    d.push CtrlW
    d.push CtrlW
    d.push CtrlW
    d.push CtrlY
    d.push Enter
    check d.run(ed, prompt = "> ") == "one two three"

  test "a cursor move between kills breaks the append":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two three"
    d.push CtrlW     # kills "three"
    d.push Left      # any non-kill action breaks the chain
    d.push CtrlW     # kills "two " as its own entry
    d.push CtrlY     # yanks the most recent kill only
    d.push Enter
    check d.run(ed, prompt = "> ") == "one two "

  test "ctrl+k then ctrl+u kills append across directions":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello world"
    d.push CtrlA
    for _ in 1 .. 5: d.push Right
    d.push CtrlK     # kills " world", cursor parks at 5
    d.push CtrlU     # kills "hello" at the same seat: prepends
    d.push CtrlY
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello world"

  test "alt+y cycles the kill ring after a yank":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one"
    d.push CtrlU     # ring: [one]
    d.pushString "two"
    d.push CtrlU     # ring: [two, one]
    d.push CtrlY     # inserts "two"
    d.push AltY      # replaces with "one"
    d.push AltY      # wraps back to "two"
    d.push Enter
    check d.run(ed, prompt = "> ") == "two"

  test "kills are rune-safe through yank":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "héllo wörld"
    d.push CtrlW
    d.push CtrlY
    d.push Enter
    check d.run(ed, prompt = "> ") == "héllo wörld"

  test "alt+. yanks the last arg, repeats walk older entries":
    var ed = initEditor()
    seedHistory(ed, @["alpha beta", "gamma delta"])
    let d = newDriver()
    d.push AltDot    # last word of the newest entry: "delta"
    d.push AltDot    # replaced by the older entry's "beta"
    d.push Enter
    check d.run(ed, prompt = "> ") == "beta"

  test "alt+d deletes the word after the cursor":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two three"
    d.push CtrlA
    d.push AltD
    d.push Enter
    check d.run(ed, prompt = "> ") == " two three"

  test "ctrl+t transposes chars":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlT
    d.push Enter
    check d.run(ed, prompt = "> ") == "ba"

  test "ctrl+delete deletes the word after the cursor":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two"
    d.push CtrlA
    d.push @[27, 91, 51, 59, 53, 126]
    d.push Enter
    check d.run(ed, prompt = "> ") == " two"

  test "ctrl+left moves by word":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two"
    d.push CtrlLeft
    d.push Enter
    discard d.run(ed, prompt = "> ")
    # position was 4 before submit; verify via a live run
    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "one two"
    d2.push CtrlLeft
    expect EOFError:
      discard d2.run(ed2, prompt = "> ")
    check ed2.line.position == 4

# ---------------- Vertical motion: O(n) target, repaint-free move ----------------

suite "minline editor: repaint-free cursor motion":
  proc refTarget(text: string; fromPos, pw, cw, width, delta: int): int =
    ## The pre-optimization scan, kept as the reference: one
    ## `cursorVisual` (itself a full `lineSpans` pass) per rune
    ## boundary. Quadratic, but faithful to `cursorVisual` by
    ## construction — `verticalTarget` must pick the same byte.
    let (curR, curC) = cursorVisual(text, fromPos, pw, cw, width)
    if delta < 0 and curR <= promptWrap(pw, width).head: return -1
    if delta > 0 and curR >= totalRows(text, pw, cw, width) - 1: return -1
    var best = -1
    var bestDiff = high(int)
    var i = 0
    while i <= text.len:
      let (r, c) = cursorVisual(text, i, pw, cw, width)
      if r == curR + delta:
        let d = abs(c - curC)
        if d < bestDiff:
          bestDiff = d
          best = i
      elif delta < 0 and r >= curR: break
      elif delta > 0 and r > curR + 1: break
      if i < text.len:
        if text[i] == '\n': inc i
        else: i += max(1, text.runeLenAt(i))
      else:
        inc i
    best

  proc isCursorOnlyBytes(s: string): bool =
    ## `\r` followed by any run of CSI cursor moves (A/B/C) and nothing
    ## else — the exact byte shape of a repaint-free motion keystroke.
    var i = 0
    if i < s.len and s[i] == '\r': inc i
    while i < s.len:
      if s[i] != '\x1b' or i + 1 >= s.len or s[i + 1] != '[': return false
      inc i, 2
      while i < s.len and s[i] in {'0'..'9'}: inc i
      if i >= s.len or s[i] notin {'A', 'B', 'C'}: return false
      inc i
    true

  proc runCaptured(keys: seq[int]): tuple[captured: string; mark: int;
                                            ed: LineEditor] =
    ## Drive readLineWith with byte-capture IO; `mark` is the capture
    ## offset at the moment the (last) Up key is read, so
    ## `captured[mark ..^ 1]` is exactly the bytes that keystroke wrote.
    var pos = 0
    var captured = ""
    var mark = -1
    let getCh: GetChProc = proc(): int =
      if pos >= keys.len: raise newException(EOFError, "eof")
      result = keys[pos]
      if pos + Up.len <= keys.len and keys[pos .. pos + Up.len - 1] == Up:
        mark = captured.len
      inc pos
    let write: WriteProc = proc(s: string) = captured.add s
    var ed = initEditor()
    expect EOFError:
      # Queue-aware pending input: an ESC prefix must be read as a
      # chord (Alt+Enter inserts a newline) exactly like a terminal
      # whose key queue still holds the tail bytes.
      discard ed.readLineWith("> ", getCh, write,
                              getWidth = proc(): int = 40,
                              hasPendingInput = proc(): bool = pos < keys.len)
    (captured, mark, ed)

  test "verticalTarget matches the per-boundary reference scan":
    let texts = [
      "", "a", "\n", "\n\n", "a\nb", "ab\ncd\nef", "aaaaaaaaaaaaaa",
      "word word word word word", "ab   cd   ", "   leading spaces",
      "a\n\nb", "a\n", "\na", "中文测试\nabc", "αβγ δεζ ζηθ",
      "one two\nthree four five\nsix\n", "abcdef\n\n\nghij",
      "supercalifragilistic word\nwrap"
    ]
    let combos = [(0, 0), (2, 2), (1, 3), (4, 2)]
    for text in texts:
      for width in [3, 5, 7, 10, 24]:
        for (pw, cw) in combos:
          for p in 0 .. text.len:
            for delta in [-1, 1]:
              let got = verticalTarget(text, p, pw, cw, width, delta)
              let want = refTarget(text, p, pw, cw, width, delta)
              check got == want

  test "arrow up after multiline input emits cursor moves only":
    var keys: seq[int] = @[]
    for ch in "alpha": keys.add ord(ch)
    keys.add AltEnter
    for ch in "beta": keys.add ord(ch)
    keys.add Up
    let (captured, mark, ed) = runCaptured(keys)
    check mark >= 0
    let tail = captured[mark ..^ 1]
    # One row up, column preserved: end of "beta" (col 6) -> end of
    # "alpha" (col 6). Nothing else may be written: no erase, no rows,
    # no prompt re-emit.
    check tail == "\r\x1b[1A\x1b[6C"
    check isCursorOnlyBytes(tail)
    check ed.line.position == 4
    check ed.renderRow == 0

  test "arrow up on a big pasted buffer writes O(1) bytes":
    var keys: seq[int] = @[]
    for b in @[27, 91, 50, 48, 48, 126]: keys.add b
    var pasted = ""
    for i in 0 ..< 40:
      pasted.add "line number " & $i & " of the pasted block\n"
    for ch in pasted: keys.add ord(ch)
    for b in @[27, 91, 50, 48, 49, 126]: keys.add b
    keys.add Up
    let (captured, mark, ed) = runCaptured(keys)
    check mark >= 0
    let tail = captured[mark ..^ 1]
    # 40 pasted lines, one keystroke: the move must cost a handful of
    # cursor-control bytes, not a repaint of the whole block.
    check tail.len < 24
    check isCursorOnlyBytes(tail)
    check ed.line.text.len > 1000
    # Caret was at the end of the last line; Up lands one row above it.
    check ed.renderRow == 39

  test "up then down returns the caret to the same spot":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "alpha"
    d.push AltEnter
    d.pushString "beta"
    d.push Up
    d.push Down
    d.pushString "!"
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha\nbeta!"
    check ed.echoRows == 2

  test "home on a middle line moves the cursor without a repaint":
    var keys: seq[int] = @[]
    for ch in "alpha": keys.add ord(ch)
    keys.add AltEnter
    for ch in "beta": keys.add ord(ch)
    keys.add Home
    var mark = -1
    # Mark the Home keystroke by hand: runCaptured marks Up only.
    var pos = 0
    var captured = ""
    let homeSeq = Home
    let getCh: GetChProc = proc(): int =
      if pos >= keys.len: raise newException(EOFError, "eof")
      result = keys[pos]
      if pos + homeSeq.len <= keys.len and
          keys[pos .. pos + homeSeq.len - 1] == homeSeq:
        mark = captured.len
      inc pos
    let write: WriteProc = proc(s: string) = captured.add s
    var ed = initEditor()
    expect EOFError:
      discard ed.readLineWith("> ", getCh, write,
                              getWidth = proc(): int = 40,
                              hasPendingInput = proc(): bool = pos < keys.len)
    check mark >= 0
    let tail = captured[mark ..^ 1]
    check isCursorOnlyBytes(tail)
    check ed.line.position == 6
    check ed.renderRow == 1

suite "minline editor: undo":
  test "ctrl+_ retracts a typed run as one step":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello"
    d.push CtrlUnderscore
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

  test "a cursor move between typed chars splits the undo groups":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlA      # move: ends the first typing group
    d.pushString "c"  # new group
    d.push CtrlUnderscore
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"

  test "ctrl+_ restores after a kill with the cursor parked":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "hello world"
    d.push CtrlW      # kills "world"
    d.push CtrlUnderscore
    d.push Enter
    check d.run(ed, prompt = "> ") == "hello world"

  test "ctrl+_ undoes an escape-clear":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "keep"
    d.push Esc        # clears the non-empty line
    d.push CtrlUnderscore
    d.push Enter
    check d.run(ed, prompt = "> ") == "keep"

  test "undo does not cross history views":
    var ed = initEditor()
    seedHistory(ed, @["old"])
    let d = newDriver()
    d.pushString "draft"
    d.push Up         # stash draft, load "old" (undo stack resets)
    d.push Down       # back to the draft
    d.push CtrlUnderscore  # nothing to undo on this view
    d.push Enter
    check d.run(ed, prompt = "> ") == "draft"

  test "alt+r reverts edits to a recalled entry":
    var ed = initEditor()
    seedHistory(ed, @["original"])
    let d = newDriver()
    d.push Up
    d.pushString "XX"
    d.push AltR
    d.push Enter
    check d.run(ed, prompt = "> ") == "original"

  test "alt+r empties the fresh draft":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "junk"
    d.push AltR
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

  test "undo is rune-safe":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "héllo"
    d.push CtrlW      # rune-safe kill ends the typing group
    d.pushString "!"  # a fresh group of one
    d.push CtrlUnderscore  # undoes the "!" insert (buffer empty)
    d.push CtrlUnderscore  # undoes the kill: bytes come back whole
    d.push Enter
    check d.run(ed, prompt = "> ") == "héllo"

  test "a typed run through a kill retracts together":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "héllo!"   # one consecutive insert run
    d.push CtrlUnderscore    # retracts the whole run, like readline
    d.push Enter
    check d.run(ed, prompt = "> ") == ""

suite "minline editor: history search":
  test "ctrl+r query then enter accepts and submits the match":
    var ed = initEditor()
    seedHistory(ed, @["apple pie", "banana split"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "ban"
    d.push Enter
    check d.run(ed, prompt = "> ") == "banana split"

  test "ctrl+r steps to older matches on repeat":
    var ed = initEditor()
    seedHistory(ed, @["one alpha", "two alpha", "three alpha"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "alpha"   # newest match: "three alpha"
    d.push CtrlR           # step older: "two alpha"
    d.push Enter
    check d.run(ed, prompt = "> ") == "two alpha"

  test "ctrl+g aborts and restores the draft":
    var ed = initEditor()
    seedHistory(ed, @["keepme"])
    let d = newDriver()
    d.pushString "draft text"
    d.push CtrlR
    d.pushString "keep"    # match loads over the draft
    d.push CtrlG
    d.push Enter
    check d.run(ed, prompt = "> ") == "draft text"

  test "escape accepts the match without submitting":
    var ed = initEditor()
    seedHistory(ed, @["hello there"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "there"
    d.push Esc            # accept; the run ends at input exhaustion
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    # accepted, not submitted: the real prompt is back and the match
    # stayed in the editor
    check rowText(d.grid, 0).strip == "> hello there"

  test "a failed search shows the failure banner":
    var ed = initEditor()
    seedHistory(ed, @["abc"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "zzz"
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0).startsWith "(failed reverse-i-search)"
    check "`zzz'" in rowText(d.grid, 0)

  test "the search banner shows the query and the match":
    var ed = initEditor()
    seedHistory(ed, @["apple pie"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "app"
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check rowText(d.grid, 0).startsWith "(reverse-i-search)`app': "
    check "apple pie" in rowText(d.grid, 0)

  test "ctrl+s searches forward from an older entry":
    var ed = initEditor()
    seedHistory(ed, @["alpha one", "alpha two"])
    let d = newDriver()
    d.push Up
    d.push Up            # parked on the oldest entry
    d.push CtrlS
    d.pushString "alpha"
    d.push Enter
    check d.run(ed, prompt = "> ") == "alpha two"

  test "search is ascii-case-insensitive":
    var ed = initEditor()
    seedHistory(ed, @["Hello World"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "world"
    d.push Enter
    check d.run(ed, prompt = "> ") == "Hello World"

  test "an unowned key accepts the search and then acts":
    var ed = initEditor()
    seedHistory(ed, @["stash me"])
    let d = newDriver()
    d.pushString "typed"
    d.push CtrlR
    d.pushString "stash"  # match replaces the buffer
    d.push CtrlA          # not a search key: accept, keep the match, then move
    d.push Enter
    check d.run(ed, prompt = "> ") == "stash me"

  test "right during ctrl+r accepts the match for editing":
    var ed = initEditor()
    seedHistory(ed, @["apple pie", "banana split"])
    let d = newDriver()
    d.pushString "draft words"
    d.push CtrlR
    d.pushString "banana"  # the match loads over the draft
    d.push Right           # accept and edit: like the command line
    d.push CtrlE           # jump to the end of the recalled match
    d.pushString " today"
    d.push Enter
    check d.run(ed, prompt = "> ") == "banana split today"

  test "left during ctrl+r accepts the match for editing":
    var ed = initEditor()
    seedHistory(ed, @["abcdef"])
    let d = newDriver()
    d.pushString "draft"
    d.push CtrlR
    d.pushString "cd"     # the cursor sits on the match (offset 2)
    d.push Left            # accept, then move back one
    d.pushString "X"
    d.push Enter
    check d.run(ed, prompt = "> ") == "aXbcdef"

  test "right during a failed ctrl+r keeps the last match":
    var ed = initEditor()
    seedHistory(ed, @["apple pie", "banana split"])
    let d = newDriver()
    d.pushString "draft"
    d.push CtrlR
    d.pushString "banana"  # match found
    d.pushString "zzz"    # query now fails; the last match stays shown
    d.push Right
    d.push Enter
    check d.run(ed, prompt = "> ") == "banana split"

  test "right with no match yet leaves the draft":
    var ed = initEditor()
    seedHistory(ed, @["apple pie"])
    let d = newDriver()
    d.pushString "draft"
    d.push CtrlR           # empty query, nothing matched yet
    d.push Right
    d.push Enter
    check d.run(ed, prompt = "> ") == "draft"

  test "alt+p jumps non-incrementally at enter":
    var ed = initEditor()
    seedHistory(ed, @["foo bar", "baz qux"])
    let d = newDriver()
    d.push AltP
    d.pushString "qux"
    d.push Enter          # completes the query and jumps (no submit)
    d.push Enter          # now submits the jumped-to entry
    check d.run(ed, prompt = "> ") == "baz qux"

  test "alt+< and alt+> jump to the history extremes":
    var ed = initEditor()
    seedHistory(ed, @["a", "b", "c"])
    let d = newDriver()
    d.push AltLess
    d.push Enter
    check d.run(ed, prompt = "> ") == "a"
    var ed2 = initEditor()
    seedHistory(ed2, @["a", "b", "c"])
    let d2 = newDriver()
    d2.pushString "x"
    d2.push AltGreater    # back to the draft
    d2.push Enter
    check d2.run(ed2, prompt = "> ") == "x"

suite "minline editor: readline word and mark commands":
  test "alt+t transposes the last two words at the end":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "one two"
    d.push AltT
    d.push Enter
    check d.run(ed, prompt = "> ") == "two one"

  test "alt+t mid-line drags the word before the cursor over the next":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "foo bar"
    d.push CtrlA
    for _ in 1 .. 3: d.push Right   # cursor inside the gap
    d.push AltT
    d.push Enter
    check d.run(ed, prompt = "> ") == "bar foo"

  test "alt+u upcases the word at the cursor":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abc def"
    d.push CtrlA
    d.push AltU
    d.push Enter
    check d.run(ed, prompt = "> ") == "ABC def"

  test "alt+l downcases, alt+c capitalizes":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ABC def"
    d.push CtrlA
    d.push AltL      # "ABC" -> "abc", cursor before the space
    d.push AltC      # skips the space, capitalizes "def"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc Def"

  test "case commands are rune-safe":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "héllö"
    d.push CtrlA
    d.push AltU
    d.push Enter
    check d.run(ed, prompt = "> ") == "HÉLLÖ"

  test "ctrl+q inserts the next key literally":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "a"
    d.push CtrlQ
    d.push Tab       # a literal tab, not completion
    d.pushString "b"
    d.push Enter
    check d.run(ed, prompt = "> ") == "a\tb"

  test "ctrl+] jumps to the next occurrence of the typed char":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "aXbXc"
    d.push CtrlA
    d.push CtrlCloseBracket
    d.pushString "X"
    d.push CtrlCloseBracket
    d.pushString "X"
    d.push CtrlK     # kills from the second X to the end
    d.push Enter
    check d.run(ed, prompt = "> ") == "aXb"

  test "set-mark survives plain motion, exchange selects back":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"exchange-point-and-mark": "CtrlO"}.toTable
    d.pushString "abcd"
    d.push CtrlAt      # mark at 4
    d.push CtrlA       # plain motion: the mark must survive
    d.push @[15]       # Ctrl+O: exchange, select back to the mark
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.markPos == 0
    check ed.line.position == 4
    check ed.selAnchor == 0
    check selectionText(ed) == "abcd"
    minline.configuredShortcuts = initTable[string, string]()

  test "delete-horizontal-space strips the gap at the cursor":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"delete-horizontal-space": "CtrlO"}.toTable
    d.pushString "a  b"
    d.push CtrlA
    d.push Right
    d.push Right      # parked between the two spaces
    d.push @[15]
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"
    minline.configuredShortcuts = initTable[string, string]()

  test "tab-insert puts a literal tab in the buffer":
    var ed = initEditor()
    let d = newDriver()
    minline.configuredShortcuts = {"tab-insert": "CtrlO"}.toTable
    d.pushString "a"
    d.push @[15]
    d.push Enter
    check d.run(ed, prompt = "> ") == "a\t"
    minline.configuredShortcuts = initTable[string, string]()

# ---------------- Driver: classic keyboard defaults ----------------
#
# The unconfigured terminal's primary editing keys: readline's C-d/C-h/
# C-i/C-v/C-@/C-x vocabulary, and the sandbox card's Ctrl-G / Ctrl-O /
# Esc answers.

const
  CtrlL* = @[12]
  CtrlV* = @[22]
  CtrlN* = @[14]
  CtrlXByte* = @[24]
  KittyCtrlH* = @[27, 91, 49, 48, 52, 59, 53, 117]   # CSI 104;5u
  KittyCtrlI* = @[27, 91, 49, 48, 53, 59, 53, 117]   # CSI 105;5u
  KittyCtrlSpace* = @[27, 91, 51, 50, 59, 53, 117]   # CSI 32;5u

suite "minline editor: Ctrl-D":
  test "an empty draft still exits":
    var ed = initEditor()
    let d = newDriver()
    d.push CtrlD
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.eof

  test "with text it deletes the character under the cursor":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abc"
    d.push CtrlA
    d.push CtrlD
    d.push Enter
    check d.run(ed, prompt = "> ") == "bc"

  test "deleting a newline joins the two lines":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push AltEnter
    d.pushString "cd"
    d.push Left       # Home/End act on the logical line, so walk back
    d.push Left
    d.push Left       # parked on the '\n' between the lines
    d.push CtrlD
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"

  test "it is rune-safe":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ébc"
    d.push CtrlA
    d.push CtrlD
    d.push Enter
    check d.run(ed, prompt = "> ") == "bc"

  test "at the end of a nonempty draft it does nothing":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlD      # cursor is already past the last character
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"

  test "the wizard keeps Ctrl-D inert":
    var ed = initEditor()
    ed.wizardMode = true
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlA
    d.push CtrlD
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"
    check not ed.eof

suite "minline editor: Ctrl-H and Ctrl-I":
  test "raw byte 08 deletes backward like Backspace":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[8]
    d.push Enter
    check d.run(ed, prompt = "> ") == "a"

  test "an enhanced Ctrl-H report deletes backward too":
    # A kitty-protocol / modifyOtherKeys terminal names Ctrl-H as a chord
    # of its own instead of sending 08.
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push KittyCtrlH
    d.push Enter
    check d.run(ed, prompt = "> ") == "a"

  test "raw byte 09 completes like Tab":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model"]
    let d = newDriver()
    d.pushString ":mod"
    d.push @[9]
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model "

  test "an enhanced Ctrl-I report completes too":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] =
      @[":model"]
    let d = newDriver()
    d.pushString ":mod"
    d.push KittyCtrlI
    d.push Enter
    check d.run(ed, prompt = "> ") == ":model "

  test "an enhanced Ctrl-I does not insert a literal i":
    var ed = initEditor()
    ed.completionCallback = proc(ed: LineEditor): seq[string] = @[]
    let d = newDriver()
    d.pushString "ab"
    d.push KittyCtrlI
    d.pushString "c"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"

suite "minline editor: Ctrl-L and Ctrl-V":
  test "Ctrl-L is free: it neither clears the screen nor the draft":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlL
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"
    check "\x1b[2J" notin d.terminal.output
    check rowText(d.grid, 0) == "> ab"

  test "Ctrl-V pastes the clipboard instead of consuming the next key":
    var ed = initEditor()
    ed.clipboardRead = proc(): string = "clipboard"
    let d = newDriver()
    d.pushString "a"
    d.push CtrlV
    d.push @[9]       # ordinary completion after paste, not quoted input
    d.push Enter
    check d.run(ed, prompt = "> ") == "aclipboard"

  test "Ctrl-Q still quoted-inserts":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "a"
    d.push CtrlQ
    d.push @[9]
    d.push Enter
    check d.run(ed, prompt = "> ") == "a\t"

suite "minline editor: clipboard failure recovery":
  test "empty and failed clipboard reads never insert stale kill-ring text":
    var ed = initEditor()
    ed.line = Line(text: "draft", position: 5)
    ed.lastKill = "stale kill-ring contents"
    ed.write = proc(_: string) = discard
    var reads = 0
    ed.clipboardRead = proc(): string =
      inc reads
      ""

    ed.pasteClipboard()
    check ed.line.text == "draft"
    check ed.lastKill == "stale kill-ring contents"

    ed.clipboardRead = proc(): string = "fresh clipboard text"
    ed.pasteClipboard()
    check ed.line.text == "draftfresh clipboard text"
    check reads == 1

    ed.clipboardRead = proc(): string = ""
    ed.pasteClipboard()
    check ed.line.text == "draftfresh clipboard text"
    check "stale kill-ring contents" notin ed.line.text

  test "clipboard acquisition runs outside the mutation critical section":
    var ed = initEditor()
    ed.write = proc(_: string) = discard
    var locked = false
    var readWhileLocked = false
    ed.preMutate = proc(_: var LineEditor) = locked = true
    ed.postMutate = proc(_: var LineEditor) = locked = false
    ed.clipboardRead = proc(): string =
      readWhileLocked = locked
      "clipboard"

    ed.pasteClipboard()
    check not readWhileLocked
    check locked
    check ed.line.text == "clipboard"

suite "minline editor: mark and exchange":
  test "NUL (Ctrl-@) sets the mark":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push CtrlAt     # mark at 4
    d.push CtrlA      # plain motion keeps it
    d.push CtrlXByte
    d.pushString "x"  # C-x C-x: exchange
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"
    check ed.line.position == 4
    check ed.markPos == 0

  test "an enhanced Ctrl-Space report sets the mark too":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push KittyCtrlSpace
    d.push CtrlA
    d.push CtrlXByte
    d.pushString "x"
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check ed.line.position == 4
    check ed.selAnchor == 0
    check selectionText(ed) == "abcd"

  test "Ctrl-X x swaps twice and comes back":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push CtrlAt
    d.push CtrlA
    d.push CtrlXByte
    d.pushString "x"
    d.push CtrlXByte
    d.pushString "x"   # second exchange: point back at 0, mark at 4
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"
    check ed.line.position == 0
    check ed.markPos == 4

  test "Ctrl-X x accepts Ctrl held on the second key":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push CtrlAt
    d.push CtrlA
    d.push CtrlXByte
    d.push @[24]      # Ctrl-X C-x: the same chord
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"
    check ed.line.position == 4

  test "Ctrl-X x with an active selection swaps back":
    var ed = initEditor()
    let d = newDriver()
    d.pushString "abcd"
    d.push CtrlAt
    d.push CtrlA
    d.push ShiftRight # selection over "a", point at 1
    d.push CtrlXByte
    d.pushString "x"
    d.push CtrlXByte
    d.pushString "x"
    d.push Enter
    check d.run(ed, prompt = "> ") == "abcd"
    check ed.line.position == 1

  test "Ctrl-X e edits the draft in the editor without sending it":
    var ed = initEditor()
    var calls = 0
    ed.editInEditor = proc(ed: var LineEditor) =
      inc calls
      ed.line.text = ed.line.text & " (edited)"
      ed.line.position = ed.line.text.len
    let d = newDriver()
    d.pushString "draft"
    d.push CtrlXByte
    d.pushString "e"
    d.push Enter
    check d.run(ed, prompt = "> ") == "draft (edited)"
    check calls == 1

  test "Ctrl-X e accepts Ctrl held on the second key":
    var ed = initEditor()
    var calls = 0
    ed.editInEditor = proc(ed: var LineEditor) =
      inc calls
    let d = newDriver()
    d.pushString "draft"
    d.push CtrlXByte
    d.push @[5]       # Ctrl-X C-e
    d.push Enter
    check d.run(ed, prompt = "> ") == "draft"
    check calls == 1

suite "minline editor: the ask card owns its answer keys":
  test "Esc denies a displayed ask and leaves the draft alone":
    # One key answers the card: the deny handler runs once and the line,
    # its cursor and its selection are untouched (the read ends at EOF
    # with the draft still in place).
    var denied = 0
    let denyKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc denied
    minline.CommandProcs["deny"] = denyKey
    minline.CommandProcsAll["deny"] = denyKey
    minline.askPendingHook = proc(): bool = true
    var ed = initEditor()
    let d = newDriver()
    d.pushString "half a draft"
    d.push CtrlA
    d.push Right
    d.push Right
    d.push ShiftRight
    d.push Esc
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check denied == 1
    check ed.line.text == "half a draft"
    check ed.line.position == 3
    check ed.selAnchor == 2
    minline.askPendingHook = nil
    minline.CommandProcs.del("deny")
    minline.CommandProcsAll.del("deny")

  test "Esc keeps clearing when no card is displayed":
    var denied = 0
    let denyKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc denied
    minline.CommandProcs["deny"] = denyKey
    minline.CommandProcsAll["deny"] = denyKey
    minline.askPendingHook = proc(): bool = false
    var ed = initEditor()
    let d = newDriver()
    d.pushString "dropped"
    d.push Esc
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check denied == 0
    check ed.line.text == ""
    minline.askPendingHook = nil
    minline.CommandProcs.del("deny")
    minline.CommandProcsAll.del("deny")

  test "an unbuffered Esc still interrupts an empty draft while a card shows":
    # A displayed card owns Esc only as its deny key; with `deny` moved
    # off Esc the key keeps its readline meaning (clear, else cancel).
    var denied = 0
    let denyKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc denied
    minline.CommandProcs["deny"] = denyKey
    minline.CommandProcsAll["deny"] = denyKey
    minline.configuredShortcuts = {"deny": "Ctrl4"}.toTable
    minline.askPendingHook = proc(): bool = true
    var ed = initEditor()
    let d = newDriver()
    d.pushString "draft"
    d.push Esc
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check denied == 0
    minline.askPendingHook = nil
    minline.configuredShortcuts = initTable[string, string]()
    minline.CommandProcs.del("deny")
    minline.CommandProcsAll.del("deny")

  test "Esc during a history search accepts the match, not the card":
    var denied = 0
    let denyKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      inc denied
    minline.CommandProcs["deny"] = denyKey
    minline.CommandProcsAll["deny"] = denyKey
    minline.askPendingHook = proc(): bool = true
    var ed = initEditor()
    ed.seedHistory(@["older prompt"])
    let d = newDriver()
    d.push CtrlR
    d.pushString "older"
    d.push Esc        # editor-local: ends the search keeping the match
    expect EOFError:
      discard d.run(ed, prompt = "> ")
    check denied == 0
    check ed.line.text == "older prompt"
    minline.askPendingHook = nil
    minline.CommandProcs.del("deny")
    minline.CommandProcsAll.del("deny")

  test "Ctrl-G and Ctrl-O reach the card's answer commands":
    # The keys only ever run while the app's handler accepts them (it
    # gates on the card being on screen); the editor's job is to
    # dispatch them without touching the draft.
    var fired: seq[string]
    proc makeCb(tag: string): minline.KeyCallback =
      result = proc(ed: var minline.LineEditor) =
        fired.add tag
    for name in ["allow", "allow-dir"]:
      let cb = makeCb(name)
      minline.CommandProcs[name] = cb
      minline.CommandProcsAll[name] = cb
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[7]       # Ctrl-G: allow
    d.push @[15]      # Ctrl-O: allow the directory
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"
    check fired == @["allow", "allow-dir"]
    for name in ["allow", "allow-dir"]:
      minline.CommandProcs.del(name)
      minline.CommandProcsAll.del(name)

  test "Ctrl-O is show-last, the elision row's expand key":
    # The elision row names Ctrl-O: `:show` as a key, on the one byte
    # every terminal delivers. The ask card's `allow-dir` shares that
    # byte; the app's handlers decide which of the two acts (the card
    # keeps it while it waits, `show-last` stands down).
    var fired: seq[string]
    let cb: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      fired.add "show-last"
    minline.CommandProcs["show-last"] = cb
    minline.CommandProcsAll["show-last"] = cb
    defer:
      minline.CommandProcs.del("show-last")
      minline.CommandProcsAll.del("show-last")
    var ed = initEditor()
    let d = newDriver()
    d.push @[15]      # Ctrl-O
    d.push Enter
    check d.run(ed, prompt = "> ") == ""
    check fired == @["show-last"]
    check minline.keyLabel("show-last") == "Ctrl-6"   # Ctrl-6 stays primary

  test "ask answer keys are rebindable per action in [shortcuts]":
    # Each ask action (allow / allow-dir / deny) has its own binding:
    # rebinding or unbinding one leaves the others at their defaults,
    # and the rebound key reaches only its own command while the old
    # default key goes inert for it. The card label follows the same
    # table (`keyLabel`), so hints rename with the binding.
    var fired: seq[string]
    proc makeCb(tag: string): minline.KeyCallback =
      result = proc(ed: var minline.LineEditor) =
        fired.add tag
    for name in ["allow", "allow-dir", "deny"]:
      let cb = makeCb(name)
      minline.CommandProcs[name] = cb
      minline.CommandProcsAll[name] = cb
    defer:
      for name in ["allow", "allow-dir", "deny"]:
        minline.CommandProcs.del(name)
        minline.CommandProcsAll.del(name)
      minline.configuredShortcuts = initTable[string, string]()
    # Defaults first: Ctrl-G allow, Ctrl-O allow-dir, Esc deny.
    check minline.keyLabel("allow") == "Ctrl-G"
    check minline.keyLabel("allow-dir") == "Ctrl-O"
    check minline.keyLabel("deny") == "Esc"
    # Rebind allow alone onto Cmd-G: the label follows, the other two
    # stay put, and only Cmd-G reaches allow now (plain g types).
    minline.configuredShortcuts = {"allow": "CmdG"}.toTable
    check minline.keyLabel("allow") == "Cmd-G"
    check minline.keyLabel("allow-dir") == "Ctrl-O"
    check minline.keyLabel("deny") == "Esc"
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push @[27, 91, 49, 48, 51, 59, 57, 117]  # Cmd-G (CSI 103;9 u): allow, rebound
    d.pushString "c"
    d.push @[7]             # Ctrl-G: allow moved to Cmd-G (no retry handler here)
    d.push Enter
    check d.run(ed, prompt = "> ") == "abc"
    check fired == @["allow"]
    fired = @[]
    # Unbind allow-dir entirely: label goes empty (the card falls back
    # to its written :f), Ctrl-O goes inert, allow keeps its rebind.
    minline.configuredShortcuts = {"allow": "CmdG", "allow-dir": ""}.toTable
    check minline.keyLabel("allow-dir") == ""
    var ed2 = initEditor()
    let d2 = newDriver()
    d2.pushString "x"
    d2.push @[15]           # Ctrl-O: unbound, inert
    d2.push @[27, 91, 49, 48, 51, 59, 57, 117]  # Cmd-G: allow still fires
    d2.push Enter
    check d2.run(ed2, prompt = "> ") == "x"
    check fired == @["allow"]

  test "Ctrl-X still opens chords, so Ctrl-X digit answers reach the card":
    var fired: seq[string]
    let allowKey: minline.KeyCallback = proc(ed: var minline.LineEditor) =
      fired.add "allow"
    minline.CommandProcs["allow"] = allowKey
    minline.CommandProcsAll["allow"] = allowKey
    var ed = initEditor()
    let d = newDriver()
    d.pushString "ab"
    d.push CtrlXByte
    d.pushString "1"  # CtrlX>1: the digit alias for Ctrl-1
    d.push Enter
    check d.run(ed, prompt = "> ") == "ab"
    check fired == @["allow"]
    minline.CommandProcs.del("allow")
    minline.CommandProcsAll.del("allow")

# ---------------- Driver: filesystem completion through the live wiring ----------------

## Temp cwd fixture for the filesystem-completion suites below. The name
## carries `tag` so each test gets its own cache key in `ui`'s single-entry
## file-completion state (and its own directory on disk).
template withFileComplCwd(tag: string; body: untyped) =
  block:
    let prev = try: getCurrentDir() except OSError: "/"
    let root = getTempDir() / ("minline_compl_" & tag & "_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root)
    defer:
      try: setCurrentDir(prev) except OSError: discard
      removeDir(root)
    setCurrentDir(root)
    body

suite "minline editor: filesystem completion via the live wiring":
  test "first TAB inserts the first file and a second TAB cycles to another":
    withFileComplCwd("cycle"):
      writeFile("zzfile_a.txt", "")
      writeFile("zzfile_b.txt", "")
      var ed = initEditor()
      ed.completionCallback = proc(ed: LineEditor): seq[string] =
        completionFor(ed.lineText, ed.line.position)
      ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
        completionExtendFor(have)
      let d = newDriver()
      d.pushString "zzfile_"
      d.push Tab
      d.push Enter
      let first = d.run(ed, prompt = "> ")
      check first in ["zzfile_a.txt", "zzfile_b.txt"]
      # The second TAB cycles off the first match to the other file.
      d.pushString "zzfile_"
      d.push Tab
      d.push Tab
      d.push Enter
      let second = d.run(ed, prompt = "> ")
      check second in ["zzfile_a.txt", "zzfile_b.txt"]
      check second != first
      # A third TAB wraps back to the first match.
      d.pushString "zzfile_"
      d.push Tab
      d.push Tab
      d.push Tab
      d.push Enter
      check d.run(ed, prompt = "> ") == first

  test "unique file match gains a trailing space":
    withFileComplCwd("unique"):
      writeFile("uniquef.txt", "")
      var ed = initEditor()
      ed.completionCallback = proc(ed: LineEditor): seq[string] =
        completionFor(ed.lineText, ed.line.position)
      ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
        completionExtendFor(have)
      let d = newDriver()
      d.pushString "uniquef"
      d.push Tab
      d.push Enter
      check d.run(ed, prompt = "> ") == "uniquef.txt "

  test "matching directory gains a trailing slash without a space":
    withFileComplCwd("dir"):
      createDir("dircand")
      var ed = initEditor()
      ed.completionCallback = proc(ed: LineEditor): seq[string] =
        completionFor(ed.lineText, ed.line.position)
      ed.completionExtendCallback = proc(ed: LineEditor; have: seq[string]): seq[string] =
        completionExtendFor(have)
      let d = newDriver()
      d.pushString "dircan"
      d.push Tab
      d.push Enter
      check d.run(ed, prompt = "> ") == "dircand/"
