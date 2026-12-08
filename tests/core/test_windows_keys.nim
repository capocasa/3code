## Windows console key dispatch tests.
##
## On Windows, arrow / nav keys arrive as a 2-byte sequence: a
## prefix byte (224 for arrows / nav, 0 for some function keys)
## followed by a key code. KEYSEQS["up"] etc. on Windows hold those
## 2-byte shapes.
##
## We can't trigger the windows ``if c1 in ESCAPES`` branch in
## ``readLineWith`` from Linux (the const set is platform-baked),
## so this suite drives ``handleEscape`` directly with a Windows
## prefix and a temporarily Windows-shaped KEYSEQS. The test
## confirms the seq dispatch works end-to-end through the editor's
## state (cursor position, history navigation, etc.).
##
## The console record -> VT byte translation (`consoleKeyVtBytes`) is
## platform-independent and driven here from the raw record fields, so
## the Windows-only key paths (Ctrl+digit chords included) are pinned on
## every host instead of only inside a Windows CI run.

import std/[unittest, deques, critbits, tables]
import threecode/minline
import threecode/fatprompt/runtime
import ttty
import minline_testutils as mtu

# Inline driver: feeds the leftover bytes (everything after the
# prefix) through `ttty.Terminal` so handleEscape reads them from the
# same input queue shape used by the line-editor tests.
proc wire(ed: var LineEditor, terminal: Terminal) =
  ed.getCh = proc(): int = terminal.read()
  ed.write = proc(s: string) =
    terminal.write s
  ed.getWidth = proc(): int = 80

proc setupWindowsLikeKEYSEQS() =
  # Mirror Windows console codes for nav keys.
  KEYSEQS["up"]     = @[224, 72]
  KEYSEQS["down"]   = @[224, 80]
  KEYSEQS["left"]   = @[224, 75]
  KEYSEQS["right"]  = @[224, 77]
  KEYSEQS["home"]   = @[224, 71]
  KEYSEQS["end"]    = @[224, 79]
  KEYSEQS["delete"] = @[224, 83]
  KEYSEQS["insert"] = @[224, 82]

proc seedHistory(ed: var LineEditor, entries: seq[string]) =
  for e in entries: ed.history.entries.addLast e
  ed.history.cursor = -1

proc resetEditorBuffer(ed: var LineEditor, text: string) =
  ed.line.text = text
  ed.line.position = text.len
  ed.promptW = 2
  ed.contPromptW = 2
  ed.width = 80
  ed.renderRow = 0

suite "windows console key dispatch":
  setup:
    setupWindowsLikeKEYSEQS()

  test "Windows up arrow [224, 72] triggers history previous":
    var ed = initEditor()
    seedHistory(ed, @["older"])
    resetEditorBuffer(ed, "draft")
    let terminal = newTerminal(width = 80)
    terminal.push [72] # second byte; first byte (224) is c1 to handleEscape
    ed.wire terminal
    discard handleEscape(ed, 224)
    check ed.line.text == "older"

  test "Windows down arrow [224, 80] returns to draft":
    var ed = initEditor()
    seedHistory(ed, @["older"])
    resetEditorBuffer(ed, "draft")
    let terminal = newTerminal(width = 80)
    terminal.push [72]
    ed.wire terminal
    discard handleEscape(ed, 224)  # up — saves draft, shows "older"
    check ed.line.text == "older"
    terminal.push [80]
    discard handleEscape(ed, 224)  # down — restore draft
    check ed.line.text == "draft"

  test "Windows left/right arrows move cursor":
    var ed = initEditor()
    resetEditorBuffer(ed, "abc")
    check ed.line.position == 3
    let terminal = newTerminal(width = 80)
    ed.wire terminal
    terminal.push [75] # left
    discard handleEscape(ed, 224)
    check ed.line.position == 2
    terminal.push [77] # right
    discard handleEscape(ed, 224)
    check ed.line.position == 3

  test "Windows home/end snap to logical line":
    var ed = initEditor()
    resetEditorBuffer(ed, "hello")
    let terminal = newTerminal(width = 80)
    ed.wire terminal
    terminal.push [71] # home
    discard handleEscape(ed, 224)
    check ed.line.position == 0
    terminal.push [79] # end
    discard handleEscape(ed, 224)
    check ed.line.position == 5

  test "Windows delete removes next char":
    var ed = initEditor()
    resetEditorBuffer(ed, "abcd")
    ed.line.position = 1
    let terminal = newTerminal(width = 80)
    terminal.push [83] # delete
    ed.wire terminal
    discard handleEscape(ed, 224)
    check ed.line.text == "acd"

  test "Windows prefix that doesn't match a known key is a no-op":
    var ed = initEditor()
    resetEditorBuffer(ed, "abc")
    let terminal = newTerminal(width = 80)
    terminal.push [99] # arbitrary unmapped second byte
    ed.wire terminal
    discard handleEscape(ed, 224)
    check ed.line.text == "abc"
    check ed.line.position == 3

# ---------------- Console record -> VT bytes ----------------

proc asStr(bytes: seq[int]): string =
  for b in bytes: result.add chr(b)

proc digitRecord(digit: char; mods = leftCtrlPressed;
                 ch = 0'i32; down = true): seq[int] =
  ## The record Windows delivers for a Ctrl+<digit> press: the virtual
  ## key of the digit (VK codes for the digit row equal ASCII) and, for
  ## most of the row, no character at all.
  consoleKeyVtBytes(vk = ord(digit).int32, ch = ch, mods = mods, down = down)

suite "windows console Ctrl+digit chords":
  test "Ctrl+1/2/4 report the kitty CSI-u form the ask bindings use":
    check asStr(digitRecord('1')) == "\e[49;5u"
    check asStr(digitRecord('2')) == "\e[50;5u"
    check asStr(digitRecord('4')) == "\e[52;5u"

  test "Ctrl+5/8/9 and Ctrl+0 report their kitty CSI-u form too":
    check asStr(digitRecord('5')) == "\e[53;5u"
    check asStr(digitRecord('8')) == "\e[56;5u"
    check asStr(digitRecord('9')) == "\e[57;5u"
    check asStr(digitRecord('0')) == "\e[48;5u"

  test "Ctrl+shift+digit reports the ctrl+shift modifier":
    check asStr(digitRecord('1', mods = leftCtrlPressed or shiftPressed)) ==
      "\e[49;6u"

  test "Ctrl+3 folds to ESC in the console but reports as Ctrl+3":
    # conhost's classic C0 table gives Ctrl+3 the ESC character, which
    # used to reach the editor as a bare Escape and cancel the line.
    check asStr(digitRecord('3', ch = 27)) == "\e[51;5u"
    # Its key-up repeats the fold: already reported, must stay silent.
    check digitRecord('3', ch = 27, down = false).len == 0

  test "Ctrl+digit reports as a chord even when the record has the digit":
    # Hosts that decode keys through Win32 input mode (Windows Terminal)
    # hand the console the unmodified digit together with the Ctrl state;
    # it is still the chord, not a printable press.
    check asStr(digitRecord('1', ch = ord('1').int32)) == "\e[49;5u"
    check digitRecord('1', ch = ord('1').int32, down = false).len == 0

  test "Ctrl+digit key-up carries no bytes":
    check digitRecord('1', down = false).len == 0
    # An up that carries a control char with no synthesized down before it
    # keeps the old up-only quirk (Ctrl-C style): the byte is reported.
    discard digitRecord('1', ch = 27, down = false)

  test "AltGr+digit still types its printable":
    # AltGr is right-alt + left-ctrl: never a Ctrl chord.
    check consoleKeyVtBytes(vk = ord('2').int32, ch = ord('@').int32,
                            mods = rightAltPressed or leftCtrlPressed,
                            down = true) == @[ord('@')]
    check consoleKeyVtBytes(vk = ord('2').int32, ch = ord('@').int32,
                            mods = rightAltPressed or leftCtrlPressed,
                            down = false).len == 0

  test "plain digits and Ctrl+letter are untouched":
    check consoleKeyVtBytes(vk = ord('1').int32, ch = ord('1').int32,
                            mods = 0, down = true) == @[ord('1')]
    check consoleKeyVtBytes(vk = ord('A').int32, ch = 1,
                            mods = leftCtrlPressed, down = true) == @[1]
    check consoleKeyVtBytes(vk = ord('A').int32, ch = 1,
                            mods = leftCtrlPressed, down = false).len == 0

  test "nav keys still translate to the CSI grammar":
    const vkUp = 0x26'i32    # VK_UP
    const vkLeft = 0x25'i32  # VK_LEFT
    check asStr(consoleKeyVtBytes(vk = vkUp, ch = 0, mods = 0, down = true)) ==
      "\e[A"
    check asStr(consoleKeyVtBytes(vk = vkLeft, ch = 0,
                                  mods = leftCtrlPressed, down = true)) ==
      "\e[1;5D"

# ---------------- Record -> editor, end to end ----------------

var fired: seq[string]

proc answerRecorder(cmd: string): KeyCallback =
  ## One distinct closure per command: capturing a loop variable directly
  ## would leave every handler recording the last command's name.
  result = proc(ed: var LineEditor) = fired.add cmd

proc recordAnswer(answers: seq[string]) =
  ## Install the app's Ctrl+digit handlers the way `fatprompt/runtime.nim`
  ## does before its first `readLineWith`.
  initKeyTables()
  for cmd in answers:
    CommandProcs[cmd] = answerRecorder(cmd)

suite "windows console Ctrl+digit records drive the editor":
  setup:
    fired = @[]

  test "Ctrl+1 record answers through the app's `allow` binding":
    recordAnswer(@["allow", "allow-dir", "deny"])
    var ed = initEditor()
    let d = mtu.newDriver()
    d.push digitRecord('1')
    d.push mtu.Enter
    discard d.run(ed, prompt = "> ")
    check fired == @["allow"]

  test "Ctrl+2 and Ctrl+4 records answer their own bindings":
    recordAnswer(@["allow", "allow-dir", "deny"])
    var ed = initEditor()
    let d = mtu.newDriver()
    d.push digitRecord('2')
    d.push mtu.Enter
    discard d.run(ed, prompt = "> ")
    check fired == @["allow-dir"]

    var ed2 = initEditor()
    let d2 = mtu.newDriver()
    d2.push digitRecord('4')
    d2.push mtu.Enter
    discard d2.run(ed2, prompt = "> ")
    check fired == @["allow-dir", "deny"]

  test "Ctrl+9 record reaches the retry binding":
    recordAnswer(@["retry"])
    var ed = initEditor()
    let d = mtu.newDriver()
    d.push digitRecord('9')
    d.push mtu.Enter
    discard d.run(ed, prompt = "> ")
    check fired == @["retry"]

  test "Ctrl+3 record does not cancel the typed line":
    var ed = initEditor()
    let d = mtu.newDriver()
    d.pushString "keep"
    d.push digitRecord('3', ch = 27)
    d.push digitRecord('3', ch = 27, down = false)
    d.push mtu.Enter
    check d.run(ed, prompt = "> ") == "keep"

suite "windows console input mode":
  test "the prompt's console mode clears VT input, line, echo and processed":
    # Ctrl+<digit> has no legacy VT encoding. Under
    # ENABLE_VIRTUAL_TERMINAL_INPUT the console re-encodes keys into VT
    # byte sequences and drops such a chord outright, so the bindings
    # never fired (the ask card's Ctrl-1/2/4 among them); the record read
    # the translator needs only happens in the console's native mode.
    const rawBits = 0x0001'i32 or 0x0002'i32 or 0x0004'i32 or 0x0200'i32
    check consoleRawInputMode(rawBits) == 0
    # Unrelated mode bits (mouse input, window input, extended flags,
    # quick-edit) survive untouched: only the four bits the editor owns
    # are cleared.
    const otherBits = 0x0010'i32 or 0x0040'i32 or 0x0080'i32 or 0x0080'i32
    check consoleRawInputMode(otherBits) == otherBits
    check consoleRawInputMode(rawBits or otherBits) == otherBits

  test "the records the native-mode console delivers answer and never cancel":
    # The mode the prompt sets keeps a chord's virtual key and control
    # state, so a charless Ctrl+1 and a Ctrl+3 the host folded to ESC both
    # translate to their kitty report - the ask card answers, and Ctrl+3
    # no longer cancels the line as a bare Escape.
    check asStr(consoleKeyVtBytes(vk = ord('1').int32, ch = 0,
                                  mods = leftCtrlPressed, down = true)) ==
      "\e[49;5u"
    check asStr(consoleKeyVtBytes(vk = ord('3').int32, ch = 27,
                                  mods = leftCtrlPressed, down = true)) ==
      "\e[51;5u"

suite "windows console Ctrl+digit records answer the sandbox ask gate":
  test "the Ctrl+1 record posts the allow decision the ask card waits on":
    # The whole Windows path in one assertion: the console record for
    # Ctrl+1 is translated to its kitty report, the `allow` binding runs,
    # and the decision lands in the gate the ask card's wait returns from.
    initKeyTables()
    let allowKey: KeyCallback = proc(ed: var LineEditor) =
      {.cast(gcsafe).}:
        postAskAnswer('a')
    CommandProcs["allow"] = allowKey
    var ed = initEditor()
    let d = mtu.newDriver()
    d.push digitRecord('1')
    d.push mtu.Enter
    discard d.run(ed, prompt = "> ")
    CommandProcs.del("allow")
    check waitAskKey(200) == 'a'

  test "the Ctrl-4 record posts the deny decision instead":
    initKeyTables()
    let denyKey: KeyCallback = proc(ed: var LineEditor) =
      {.cast(gcsafe).}:
        postAskAnswer('d')
    CommandProcs["deny"] = denyKey
    var ed = initEditor()
    let d = mtu.newDriver()
    d.push digitRecord('4')
    d.push mtu.Enter
    discard d.run(ed, prompt = "> ")
    CommandProcs.del("deny")
    check waitAskKey(200) == 'd'
