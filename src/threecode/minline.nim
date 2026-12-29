## Multiline line editor.
##
## The editor stores the full input as a single ``string`` whose bytes may
## include ``'\n'`` to mark logical line breaks. ``position`` is a byte
## offset into that string. Cursor motion is implemented in two layers:
##
## * **Logical** — left/right step over runes (`'\n'` counts as one cell);
##   home/end snap to the current logical line; word-left/right cross
##   newlines.
## * **Visual** — up/down move by one *visual* row (which may be the
##   wrapped tail of a long logical line, or a previous logical line);
##   the column is preserved as best-effort.
##
## After a keystroke that changes the text (or anything else painted:
## selection, transient suffix, terminal width) the entire buffer is
## repainted in place. The render walks the cursor back to the row
## where the prompt was first drawn (we track the cursor's row offset
## from that anchor in ``renderRow``), erases to end of screen, prints
## the prompt, the text (wrapping at terminal width with the
## continuation prompt prefixed to each logical line), and finally
## walks the cursor to the visual position computed from the current
## ``position``.
##
## A keystroke that moves only the cursor skips all of that: every
## painted cell is already correct, so ``moveOnlyRedraw`` walks the
## terminal cursor from the old visual cell to the new one and writes
## nothing else. Vertical motion (``verticalTarget``) finds its target
## in one pass over the row model, not one ``cursorVisual`` per rune
## boundary — the quadratic scan is what made Up/Down crawl on a pasted
## multi-line draft.
##
## All terminal IO goes through the ``write``/``getCh`` procs passed to
## ``readLineWith`` — the public ``readLine`` wires them to ``stdout`` /
## ``getchr``. Tests drive the editor through the ``…With`` form against
## an in-memory grid, no PTY required.

import
  critbits,
  std/algorithm,
  std/terminal,
  unicode,
  deques,
  sequtils,
  strutils,
  tables,
  std/exitprocs,
  std/tempfiles,
  os,
  times

import signals
import threecode/unicodewidth as ucwidth
import threecode/readline
import threecode/syncoutput
import threecode/clipboard
import threecode/[attachments, attachmentstorage, pastedpaths]

# ShortcutNames is used by config.nim to validate [shortcuts] keys.
# Keeping the dependency acyclic: minline imports nothing from config.
const ShortcutNames* = [
  "cancel",
  "clear",
  "quit-if-empty",
  "home",
  "end",
  "left",
  "right",
  "word-left",
  "word-right",
  "up",
  "down",
  "history-previous",
  "history-next",
  "backspace",
  "delete",
  "insert",
  "delete-word-left",
  "delete-to-boundary-left",
  "suspend",
  "complete",
  "reverse-complete",
  "edit-in-editor",
  "insert-newline",
  "select-left",
  "select-right",
  "select-up",
  "select-down",
  "select-home",
  "select-end",
  "select-word-left",
  "select-word-right",
  "select-all",
  "select-buffer-start",
  "select-buffer-end",
  "buffer-start",
  "buffer-end",
  "cut",
  "copy",
  "paste",
  "yank",
  "yank-pop",
  "yank-last-arg",
  "delete-word-right",
  "delete-to-boundary-right",
  "delete-to-eol",
  "delete-to-bol",
  "transpose-chars",
  "undo",
  "redo",
  "revert-line",
  "isearch-backward",
  "isearch-forward",
  "nonincremental-search-backward",
  "nonincremental-search-forward",
  "history-begin",
  "history-end",
  "transpose-words",
  "upcase-word",
  "downcase-word",
  "capitalize-word",
  "set-mark",
  "exchange-point-and-mark",
  "quoted-insert",
  "char-search",
  "vi-mode",
  "allow",
  "allow-dir",
  "deny",
  "char-search-backward",
  "delete-horizontal-space",
  "tab-insert",
  "retry",
  "expand-shell",
  "show-last"
]

type KeySpec* = tuple[keys: seq[string], times: int]
  ## Parsed form of a single shortcut key token. `keys` holds the internal
  ## key name(s) used by KEYMAP/KEYSEQS ("ctrl+c", "esc", "home", ...);
  ## one entry is a plain key, several (joined by `>` in the spec, as in
  ## `CtrlX>CtrlE`) form a chord pressed in sequence. `times` is how many
  ## consecutive presses are required (1 for normal, 2 for DoubleCtrlC /
  ## DoubleESC; single keys only).

when defined(posix):
  import posix
  import std/termios

when defined(posix):
  if isatty(stdin):
    installResizeHandler()

var terminalRestoreSuppressed* = false
  ## Early-dispatch CLI children (sandbox / wall / stdio-relay / setup)
  ## run with a redirected or piped stdout; the exit-proc terminal
  ## restore would splice escape garbage into their output stream.

when defined(posix):
  const kittyKeyboardOn* = "\e[>4;2m\e[>1u"
    ## Enable xterm `modifyOtherKeys=2` and push the kitty keyboard
    ## protocol's disambiguate flag. Terminals with the kitty protocol
    ## prefer the pushed flag (reporting modifier chords like Ctrl+digit
    ## and macOS Command as `CSI <key> ; <mods> u`); terminals that only
    ## speak `modifyOtherKeys` (older iTerm2, tmux `extended-keys`, xterm,
    ## VS Code) report the same chords as `CSI 27 ; <mods> ; <key> ~`;
    ## terminals without either silently ignore both private CSI sequences.
    ## Every push must be balanced by `kittyKeyboardOff` before the
    ## terminal is handed to anything else (suspend, $VISUAL, exit).
  const kittyKeyboardOff* = "\e[<1u\e[>4;0m"

proc restoreTerminal*() {.noconv.} =
  ## Single point of terminal restore. Registered once as an exit proc
  ## and safe to call during crash teardown. Covers cursor visibility,
  ## color/style reset, bracketed-paste teardown, and kitty keyboard pop.
  ## Only emits escape bytes when stdout is a tty so redirected/piped
  ## stdout never receives terminal escape garbage.
  if terminalRestoreSuppressed: return
  if not isatty(stdout): return
  when defined(posix):
    const resetSeq = "\x1b[?25h\x1b[0m\x1b[?2004l" & kittyKeyboardOff
    discard posix.write(1.cint, resetSeq.cstring, resetSeq.len)
  else:
    try:
      stdout.write "\x1b[?25h\x1b[0m\x1b[?2004l"
      stdout.flushFile()
    except CatchableError: discard

if isatty(stdin) and isatty(stdout):
  addExitProc(restoreTerminal)

# Holds one byte read ahead by `terminalHasPendingInput` that turned out
# NOT to be an escape tail. `getchr` drains it before reading stdin, so the
# peek never loses user input.
var termPeeked*: int = -1

# Generic push-back buffer, drained before termPeeked by every read path
# below. `inputInterceptHook` uses it to replay bytes it consumed that
# turned out not to be its own.
var pushedBack*: Deque[int]

# Opt-in byte interceptor (installed by terminaldbg when armed): sees each
# byte before the editor, may consume bytes belonging to a terminal
# response (a DSR reply to the probe), and must replay anything else via
# `pushedBack`. Nil in production: zero cost.
var inputInterceptHook*: proc(b: int): bool {.closure.}

var pollStdinNowHook*: proc(): bool {.closure.}
  ## Override for tests; nil means use real pollStdinNow().

# The Windows console delivers keys as INPUT_RECORDs (see the
# `when defined(windows)` block below); the translation from one record
# to the VT byte grammar every other platform's terminal sends is plain
# arithmetic over a key's (virtual key, UTF-16 char, control-key state,
# down/up) tuple. It lives outside the platform guard so it is compiled
# and pinned by tests on every host; only the record unpacking is
# Windows-only. Virtual-key codes for letters and digits equal ASCII.

const
  shiftPressed* = 0x0010'i32
  leftAltPressed* = 0x0002'i32
  rightAltPressed* = 0x0001'i32
  leftCtrlPressed* = 0x0008'i32
  rightCtrlPressed* = 0x0004'i32
  vkHome = 0x24'i32
  vkEnd = 0x23'i32
  vkPrior = 0x21'i32
  vkNext = 0x22'i32
  vkLeft = 0x25'i32
  vkUp = 0x26'i32
  vkRight = 0x27'i32
  vkDown = 0x28'i32
  vkInsert = 0x2D'i32
  vkDelete = 0x2E'i32
  vkReturn = 0x0D'i32
  vkTab = 0x09'i32
  vkEscape = 0x1B'i32
  vkSpace = 0x20'i32
  vkDigit0 = 0x30'i32
  vkDigit9 = 0x39'i32
  vkA = 0x41'i32
  vkZ = 0x5A'i32

proc consoleModParam(mods: int32): int =
  ## kitty CSI-u modifier parameter: 1 + shift(1) + alt(2) + ctrl(4).
  1 + (if (mods and shiftPressed) != 0: 1 else: 0) +
      (if (mods and (leftAltPressed or rightAltPressed)) != 0: 2 else: 0) +
      (if (mods and (leftCtrlPressed or rightCtrlPressed)) != 0: 4 else: 0)

const
  consoleProcessedInputFlag = 0x0001'i32
  consoleLineInputFlag = 0x0002'i32
  consoleEchoInputFlag = 0x0004'i32
  consoleVtInputFlag = 0x0200'i32

func consoleRawInputMode*(mode: int32): int32 =
  ## The console input mode the prompt wants: line/echo/processed input off
  ## (the editor and its own Ctrl-C binding own those keys), and
  ## ENABLE_VIRTUAL_TERMINAL_INPUT explicitly *off*.
  ##
  ## The VT input flag is the one mode bit that costs keys. Under it the
  ## console re-encodes every key into VT byte sequences before the app
  ## can see it, and a chord with no legacy encoding has nothing to
  ## encode into, so it is dropped outright: Ctrl+1/2/4 (the sandbox ask
  ## answers) and Ctrl+Space never reach the app, and Ctrl+3 folds to
  ## a bare ESC that cancels the prompt. A record read
  ## keeps the full `(wVirtualKeyCode, UnicodeChar, dwControlKeyState)`
  ## tuple, which is what `consoleKeyVtBytes` translates into the kitty
  ## `CSI <codepoint>;<mods>u` form the ctrl+digit bindings are written
  ## for - so the reader wants the console in its native mode.
  mode and not (consoleProcessedInputFlag or consoleLineInputFlag or
                consoleEchoInputFlag or consoleVtInputFlag)

proc csiSeq(body: string): seq[int] =
  ## `ESC [ <body>` as the byte sequence the editor's decoder reads.
  result = @[27, '['.ord]
  for ch in body: result.add ch.ord

proc pasteSeq(body: string): seq[int] =
  ## One bracketed-paste block - `ESC [ 200 ~ <body> ESC [ 201 ~` - as a
  ## paste-aware terminal sends it. The editor inserts the body verbatim,
  ## which is how a newline reaches the draft without submitting it.
  result = csiSeq("200~")
  for ch in body: result.add ch.ord
  result.add csiSeq("201~")

proc navSeq(vk: int32; mods: int32): seq[int] =
  ## CSI translation for a charless navigation key, matching the
  ## KEYSEQS grammar: `CSI 1;<mod><dir>` / `CSI <n>;<mod>~`, with the
  ## `;1` omitted when no modifier is held.
  let m = consoleModParam(mods)
  if vk == vkEscape: return @[27]
  var body: string
  case vk
  of vkUp: body = "A"
  of vkDown: body = "B"
  of vkRight: body = "C"
  of vkLeft: body = "D"
  of vkHome: body = "H"
  of vkEnd: body = "F"
  of vkInsert: body = "2~"
  of vkDelete: body = "3~"
  of vkPrior: body = "5~"
  of vkNext: body = "6~"
  else: return @[]
  if m > 1:
    if body.len == 1:
      body = "1;" & $m & body      # CSI 1;<mod><letter>
    else:
      body = body[0 ..< ^1] & ';' & $m & body[^1 .. ^1]  # CSI n;<mod>~
  csiSeq(body)

var lastCtlDown: int32 = -1
  ## Char of the most recent control-char key-DOWN whose key-UP has
  ## not been seen yet. conhost under VT input delivers control chars
  ## in three shapes - paired down+up (Enter), down-only (a CSI's ESC
  ## passed through as char records), up-only (Ctrl-C, whose down is
  ## consumed by conhost's ctrl-C handling) - so a byte is emitted on
  ## the DOWN, and on an UP only when no matching DOWN preceded it.

var pendingHighSurrogate: int32 = 0
  ## UTF-16 high surrogate (0xD800..0xDBFF) waiting for its low surrogate
  ## (0xDC00..0xDFFF) from the next KEY_EVENT_RECORD so non-BMP characters
  ## (emoji) decode to valid UTF-8 instead of unpaired surrogates.

var lastSynthDownVk: int32 = -1
  ## Virtual key of the last Ctrl+digit reported on its key-DOWN (see
  ## `consoleKeyVtBytes`), whose key-UP must not report the folded
  ## control char a second time.

var pastedLastChar: int32 = 0
  ## Character of the last pasted key-DOWN record translated, so the LF that
  ## completes a CRLF paste pair is read as one line break.

const MaxConsolePasteBytes* = 512 * 1024

const consolePasteBurstDepth* = 4
  ## Records still queued behind the one just read before the reader calls
  ## the input a paste. A clipboard paste lands in the console queue as one
  ## batch - conhost synthesizes a key down/up pair per character - and the
  ## reader drains it one record per keystroke-sized step, so the depth
  ## collapses to 1 by the end of the run: the latch `consolePasteRun`
  ## keeps is what holds the closing line break inside the paste. Typing
  ## cannot reach four: that would take four keystrokes inside one repaint.

proc consolePasteRun*(queued: int32; latched: var bool) =
  ## Track whether a record reader is inside a pasted run: latch on while
  ## the batch is still queued, release once the queue has drained (and
  ## forget the CRLF pairing with it, so a later LF of its own is a break).
  if queued >= consolePasteBurstDepth:
    latched = true
  elif queued <= 0:
    latched = false
    pastedLastChar = 0

proc consoleKeyVtBytes*(vk, ch, mods: int32; down: bool;
                        pasted = false): seq[int] =
  ## One console key event translated to the VT byte grammar the editor
  ## decodes. Printables ride their key-DOWN; control chars follow
  ## `lastCtlDown`'s pairing rule; navigation keys become CSI sequences
  ## with modifier params; Ctrl+digit chords become kitty-protocol
  ## `CSI <codepoint> ; <mods> u` reports. `pasted` marks a record that
  ## came out of a pasted run of text (`consolePasteRun`) rather than off
  ## the keyboard. Key-ups of printables, modifier-only presses and
  ## non-key events carry no bytes.
  # Windows AltGr sets rightAltPressed + leftCtrlPressed to type
  # international printables (@, {, }, [, ], \, |, ~, €): never treat
  # AltGr as an ESC-prefixed Alt chord, nor as a Ctrl chord.
  let isAltGr = (mods and rightAltPressed) != 0 and
                (mods and leftCtrlPressed) != 0
  let hasAlt = (mods and (leftAltPressed or rightAltPressed)) != 0 and not isAltGr
  let hasCtrl = (mods and (leftCtrlPressed or rightCtrlPressed)) != 0 and
                not isAltGr
  if down and not pasted and hasCtrl and not hasAlt and vk >= vkDigit0 and vk <= vkDigit9:
    # Ctrl+<digit> is a chord with no legacy encoding, so the console
    # hands it over with whatever character it has - 0 for most of the
    # row, the classic C0 fold (ESC for Ctrl+3) for the rest, and the
    # unmodified digit on hosts that decode keys through Win32 input
    # mode. Reporting the character would drop the press or, for Ctrl+3,
    # cancel the line with its ESC, so report it the way a
    # kitty-protocol terminal does instead: `CSI <codepoint> ; <mods> u`
    # (the codepoint of '1' is 49). That is the spelling the ctrl+digit
    # bindings (ask answers, retry, expand-shell) are written for, and
    # Windows consoles never answer the kitty push themselves - this proc
    # is the translation - so the terminal alone could not deliver them.
    # The virtual key is the digit row on every layout, so this can never
    # swallow a printable key: no keyboard layout puts text on Ctrl+digit.
    lastSynthDownVk = vk
    return csiSeq($vk & ";" & $consoleModParam(mods) & "u")
  if vk == vkReturn and down and not pasted and not isAltGr and not hasCtrl and
      (mods and (shiftPressed or leftAltPressed or rightAltPressed)) != 0:
    # Enter is the one control key whose chords have no console spelling:
    # the record carries a bare CR whether or not a modifier is held, so
    # Shift+Enter (insert a newline) and Alt+Enter submitted the prompt
    # exactly like a plain Enter. Report the chord the way a kitty protocol
    # terminal does - `CSI 13 ; <mods> u` - the spelling the editor's
    # shift+enter / alt+enter bindings already answer to. Ctrl+Enter stays
    # a plain Enter: nothing binds the chord elsewhere, and on this
    # platform it has always submitted.
    lastSynthDownVk = vk
    return csiSeq("13;" & $consoleModParam(mods) & "u")
  if down and not pasted and hasAlt and not hasCtrl and vk == ord('V').int32:
    # Alt+V has no reliable legacy console character: conhost may report a
    # composed character or no character at all. Preserve this one new
    # binding as a kitty CSI-u chord; other Alt keys keep their legacy path.
    # AltGr was excluded above because it types international printables.
    lastSynthDownVk = vk
    return csiSeq("118;" & $consoleModParam(mods) & "u")
  if down and pasted and ch != 0:
    # A paste reaches the editor as a batch of synthesized records -
    # conhost builds one key down/up pair per character with
    # `CharToKeyEvents` - because it strips the bracketed-paste markers
    # whenever VT input is off (microsoft/terminal#18094). So the parts of
    # the text a paste-aware terminal would have wrapped in
    # `ESC [ 200 ~ ... 201 ~` arrive as keys: a line break looks like
    # Enter, a tab like the completion key. Report those two in the paste
    # grammar the editor inserts verbatim, so a pasted block lands as one
    # multi-line draft instead of submitting a prompt per line.
    let prev = pastedLastChar
    pastedLastChar = ch
    if vk in [0'i32, vkReturn, vkTab]:
      lastSynthDownVk = vk   # nothing of this press is reported on its up
      if ch == 13: return pasteSeq("\n")
      if ch == 10:
        # The LF half of a CRLF paste pair: one break, not two.
        if prev == 13: return @[]
        return pasteSeq("\n")
      if ch == 9: return pasteSeq("\t")
  if down and not pasted and hasCtrl and not hasAlt and vk == vkSpace and
      (ch == 0 or ch == 32):
    # Ctrl+Space sets the mark (readline's C-@; a legacy terminal sends
    # it as NUL). The console hands the chord over as a space character
    # with Ctrl held, which would otherwise insert a space, so report it
    # the way a kitty-protocol terminal does: `CSI 32;5u`.
    lastSynthDownVk = vk
    return csiSeq($vk & ";" & $consoleModParam(mods) & "u")
  if ch != 0 and ch >= 32:
    if not down: return @[]
    # Pair UTF-16 surrogates across consecutive KEY_EVENT_RECORDs.
    if ch >= 0xD800 and ch <= 0xDBFF:
      pendingHighSurrogate = ch
      return @[]
    var codepoint = ch
    if ch >= 0xDC00 and ch <= 0xDFFF:
      if pendingHighSurrogate != 0:
        codepoint = 0x10000 + ((pendingHighSurrogate - 0xD800) shl 10) + (ch - 0xDC00)
        pendingHighSurrogate = 0
      else:
        return @[]  # stray unpaired low surrogate
    else:
      pendingHighSurrogate = 0
    if hasAlt and not pasted:
      result = @[27]
      if codepoint > 0x7F:
        for b in toUTF8(Rune(codepoint)):
          result.add b.ord
      else:
        result.add codepoint.int
      return result
    if codepoint > 0x7F:
      result = @[]
      for b in toUTF8(Rune(codepoint)):
        result.add b.ord
      return result
    return @[codepoint.int]
  if ch != 0 and ch < 32:
    if down:
      lastCtlDown = ch
      lastSynthDownVk = -1
      return @[ch.int]
    if vk == lastSynthDownVk:
      # Up of a synthesized Ctrl+digit whose up record still carries the
      # folded control char (Ctrl+3 -> ESC): already reported on the down.
      lastSynthDownVk = -1
      return @[]
    if ch == lastCtlDown:
      lastCtlDown = -1              # this up closes its down: already sent
      return @[]
    return @[ch.int]                # up without a down (conhost quirk)
  if ch == 0 and down and not pasted:
    # Charless Ctrl+<letter>: some conhost builds deliver the control
    # code only as the virtual key with Ctrl held (no UnicodeChar).
    # Reconstruct it; `lastCtlDown` keeps a later char-carrying up
    # from doubling the byte.
    if vk >= vkA and vk <= vkZ and hasCtrl and not hasAlt:
      lastCtlDown = vk - vkA + 1
      return @[(vk - vkA + 1).int]
  if not down or ch != 0: return @[]  # never emit navSeq on key-up
  navSeq(vk, mods)

type ConsolePasteAccumulator* = object
  ## One conhost paste burst, retained until its record queue drains. The
  ## byte grammar carries the complete payload so recognition happens once,
  ## rather than independently for each character or pasted line break.
  payload: string
  active: bool
  capped: bool
  previousChar: int32
  pendingHighSurrogate: int32

proc appendConsolePasteChar(accumulator: var ConsolePasteAccumulator;
    ch: int32) =
  ## Translate one down record without bracket markers. A CR contributes a
  ## line break; its following LF is paired locally within this burst.
  let previous = accumulator.previousChar
  accumulator.previousChar = ch
  if ch == 10 and previous == 13: return
  if ch == 13 or ch == 10:
    accumulator.payload.add '\n'
    return
  if ch < 32:
    # Preserve the legacy pasted-record behavior for controls other than
    # line breaks and tabs; bracketed text insertion owns any later filtering.
    accumulator.payload.add ch.chr
    return
  var codepoint = ch
  if ch >= 0xD800 and ch <= 0xDBFF:
    accumulator.pendingHighSurrogate = ch
    return
  if ch >= 0xDC00 and ch <= 0xDFFF:
    if accumulator.pendingHighSurrogate == 0: return
    codepoint = 0x10000 + ((accumulator.pendingHighSurrogate - 0xD800) shl 10) +
      (ch - 0xDC00)
    accumulator.pendingHighSurrogate = 0
  else:
    accumulator.pendingHighSurrogate = 0
  for b in toUTF8(Rune(codepoint)): accumulator.payload.add b

proc flushConsolePaste*(accumulator: var ConsolePasteAccumulator): seq[int] =
  ## Close a completed console burst as exactly one bracketed-paste block.
  if not accumulator.active: return @[]
  result = csiSeq("200~")
  for b in accumulator.payload: result.add b.ord
  result.add csiSeq("201~")
  accumulator = ConsolePasteAccumulator()

proc consoleQueuedRecordVtBytes*(accumulator: var ConsolePasteAccumulator;
    latched: var bool; queued: int32; vk, ch, mods: int32;
    down: bool): seq[int] =
  ## Translate one console record while retaining a paste burst. The caller
  ## supplies the record count still queued after this record. No bytes are
  ## released until the burst drains, when one complete paste is emitted.
  if not accumulator.active and not latched:
    consolePasteRun(queued, latched)
    if not latched:
      return consoleKeyVtBytes(vk, ch, mods, down, pasted = false)
  # Once a burst starts, retain every subsequent record until the queue
  # drains; falling below the initial depth must not leak ordinary key bytes.
  accumulator.active = true
  latched = true
  if down and ch != 0 and not accumulator.capped:
    let oldLen = accumulator.payload.len
    accumulator.appendConsolePasteChar(ch)
    if accumulator.payload.len > MaxConsolePasteBytes:
      accumulator.payload.setLen(oldLen)
      accumulator.capped = true
  if queued <= 0:
    latched = false
    pastedLastChar = 0
    return flushConsolePaste(accumulator)
  @[]

when defined(windows):
  import winlean

  proc putchr*(c: cint): cint {.discardable, header: "<conio.h>", importc: "_putch".}
    ## Prints an ASCII character to stdout.

  const STD_INPUT_HANDLE_ML = -10'i32

  proc getConsoleMode(h: Handle; mode: ptr int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "GetConsoleMode".}
  proc getNumberOfConsoleInputEvents(hConsoleInput: Handle;
      lpcNumberOfEvents: ptr int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "GetNumberOfConsoleInputEvents".}
  proc peekConsoleInputW(hConsoleInput: Handle; lpBuffer: pointer;
      nLength: int32; lpNumberOfEventsRead: ptr int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "PeekConsoleInputW".}
  proc readConsoleInputW(hConsoleInput: Handle; lpBuffer: pointer;
      nLength: int32; lpNumberOfEventsRead: ptr int32): int32 {.stdcall,
      dynlib: "kernel32", importc: "ReadConsoleInputW".}
  proc waitForSingleObject(h: Handle; dwMilliseconds: int32): int32 {.
      stdcall, dynlib: "kernel32", importc: "WaitForSingleObject".}

  const
    keyEventRecord = 1'i32
      ## INPUT_RECORD EventType for KEY_EVENT_RECORD. KEY_EVENT_RECORD
      ## field offsets inside INPUT_RECORD (EventType@0, pad@2, union@4):
      ## bKeyDown@4, wRepeatCount@8, wVirtualKeyCode@10, UnicodeChar@14,
      ## dwControlKeyState@16. Same layout the color probe in util.nim
      ## parses; verified against 64-bit ABI padding.

  type ConsoleRecord = array[32, uint8]
    ## One INPUT_RECORD, size-padded for direct field access.

  proc recordKeyDown(rec: ptr ConsoleRecord): bool =
    (int32(rec[4]) or (int32(rec[5]) shl 8) or (int32(rec[6]) shl 16) or
        (int32(rec[7]) shl 24)) != 0

  proc recordVk(rec: ptr ConsoleRecord): int32 =
    int32(rec[10]) or (int32(rec[11]) shl 8)

  proc recordChar(rec: ptr ConsoleRecord): int32 =
    int32(rec[14]) or (int32(rec[15]) shl 8)

  proc recordModifiers(rec: ptr ConsoleRecord): int32 =
    int32(rec[16]) or (int32(rec[17]) shl 8) or (int32(rec[18]) shl 16) or
        (int32(rec[19]) shl 24)

  proc recordVtBytes(rec: ptr ConsoleRecord; pasted = false): seq[int] =
    ## One KEY_EVENT record translated to the VT byte grammar the editor
    ## decodes (`consoleKeyVtBytes`); non-key events carry no bytes.
    if int32(uint16(rec[0])) != keyEventRecord: return @[]
    consoleKeyVtBytes(recordVk(rec), recordChar(rec), recordModifiers(rec),
                      recordKeyDown(rec), pasted)

  proc consoleQueueDepth(): int32 =
    ## Key records queued right now, or 0 when the queue cannot be read.
    var pending: int32 = 0
    let h = getStdHandle(STD_INPUT_HANDLE_ML)
    if h == 0 or getNumberOfConsoleInputEvents(h, addr pending) == 0:
      return 0
    pending

  var pasteRun = false
    ## Latch from `consolePasteRun`: this reader is inside a pasted run.
  var consolePaste: ConsolePasteAccumulator

  proc recordBytesNow(rec: ptr ConsoleRecord): seq[int] =
    ## Translate one consumed record. A non-key record still participates in
    ## queue draining: if it is the last record, it must flush the paste.
    let queued = consoleQueueDepth()
    if int32(uint16(rec[0])) != keyEventRecord:
      if queued <= 0 and consolePaste.active:
        pasteRun = false
        pastedLastChar = 0
        return flushConsolePaste(consolePaste)
      return @[]
    consoleQueuedRecordVtBytes(consolePaste, pasteRun, queued,
      recordVk(rec), recordChar(rec), recordModifiers(rec), recordKeyDown(rec))

  var vtPending: Deque[int]
    ## Translated console bytes not yet returned by `getchr`. Owned by
    ## whichever thread drives the editor (the fat prompt's input thread
    ## in the app); records are consumed in batches and the bytes handed
    ## out one at a time, mirroring a POSIX read stream.

  proc consoleFillVt(timeoutMs: int32): bool

  proc consoleVtByteReady*(): bool =
    ## Whether translated input is ready, or can be made ready by draining
    ## charless records. A final key-up/non-key record flushes the paste.
    if vtPending.len > 0: return true
    discard consoleFillVt(0)
    vtPending.len > 0

  proc consoleFillVt(timeoutMs: int32): bool =
    ## Wait up to `timeoutMs` for console records (-1 = forever), consume
    ## pending records with `ReadConsoleInputW` and translate them into
    ## `vtPending`. True when at least one byte became available. Records
    ## are consumed one per call: a batched read would need the exact
    ## INPUT_RECORD ABI stride to stay aligned.
    while vtPending.len == 0:
      let h = getStdHandle(STD_INPUT_HANDLE_ML)
      if h == 0: return false
      discard waitForSingleObject(h, timeoutMs)
      while vtPending.len == 0:
        var queued: int32 = 0
        if getNumberOfConsoleInputEvents(h, addr queued) == 0 or queued <= 0:
          break  # ReadConsoleInputW blocks on an empty buffer
        var rec: ConsoleRecord
        var got: int32 = 0
        if readConsoleInputW(h, addr rec[0], 1, addr got) == 0 or got == 0:
          break
        for b in recordBytesNow(addr rec):
          vtPending.addLast b
      if vtPending.len > 0: return true
      if timeoutMs >= 0: return false
    true

  var stdinKindChecked = false
  var stdinIsConsole = true
    ## Whether stdin is a real console. A console is read as key records
    ## (`ReadConsoleInputW`); a pipe ("echo q | 3code.exe") is read as a
    ## byte stream off the handle, since a redirected stdin has no record
    ## queue and no EOF of its own. Detect once: the handle kind never
    ## changes under us.

  proc stdinConsole(): bool =
    if not stdinKindChecked:
      stdinKindChecked = true
      let h = getStdHandle(STD_INPUT_HANDLE_ML)
      var mode: int32 = 0
      stdinIsConsole = h != 0 and getConsoleMode(h, addr mode) != 0
    stdinIsConsole

  proc consoleKeyRecords*(): bool =
    ## Whether `getchr` reads stdin as console key records (translating
    ## them to the VT byte grammar in-process). True for any real console
    ## handle, in either input mode: the translator owns the record-to-byte
    ## step, so it needs no VT input mode of its own - and reading records
    ## is what keeps the chords VT input mode would drop (see
    ## `consoleRawInputMode`).
    stdinConsole()

  proc pipeByteReady(): bool =
    ## Non-blocking "is a byte waiting" probe for a piped stdin,
    ## mirroring what `_kbhit` does for a console. PeekNamedPipe returns
    ## the unread byte count without blocking.
    var avail: int32 = 0
    peekNamedPipe(getStdHandle(STD_INPUT_HANDLE_ML), nil, 0, nil,
                  addr avail, nil) and avail > 0

  proc getchr*(): cint =
    ## Retrieves an ASCII character from stdin. Drains `termPeeked` first
    ## (a byte stashed by `terminalHasPendingInput` that was not an escape
    ## tail) so it is not lost; mirrors the POSIX branch's contract.
    if termPeeked >= 0:
      result = termPeeked.cint
      termPeeked = -1
      return result
    if not consoleKeyRecords():
      # Piped stdin: read one byte straight off the handle. ReadFile
      # blocks until a byte or EOF (write end closed -> returns 0), and a
      # redirected stdin has no record queue to read keys out of.
      var ch: char
      var got: int32 = 0
      if readFile(getStdHandle(STD_INPUT_HANDLE_ML), addr ch, 1,
                  addr got, nil) != 0 and got == 1:
        return ch.ord.cint
      return -1
    # The console's key records are read with `ReadConsoleInputW` and
    # translated to the VT grammar in-process. `ReadFile` under VT input
    # would translate too, but it wedges forever when the record-queue head
    # is charless (a key-up) - later keys pile up behind it and never wake
    # it - and any bytes it has already translated sit in a kernel-side
    # buffer invisible to every readiness probe. Owning the record-to-byte
    # step makes reads and probes agree and can never wedge:
    # `ReadConsoleInputW` consumes records of every type.
    if vtPending.len == 0 and not consoleFillVt(-1):
      return -1.cint
    return vtPending.popFirst().cint
else:
  proc putchr*(c: cint) {.header: "stdio.h", importc: "putchar"} =
    ## Prints an ASCII character to stdout.
    stdout.write(c.chr)
    stdout.flushFile()

  proc getchr*(): cint =
    ## Retrieves an ASCII character from stdin.
    ##
    ## Open-coded raw-mode read (rather than `terminal.getch`) for two
    ## reasons: (1) we deliberately leave `c_oflag` alone so OPOST/ONLCR
    ## stay on — the spinner and bar-tick threads emit bare ``\n``
    ## expecting CRLF translation, and a SIGWINCH that interrupted
    ## `terminal.getch`'s `readChar` would bypass its `tcSetAttr` restore
    ## and leave OPOST permanently disabled, which manifests as the dim
    ## prompt drifting right by the bar payload's width on every repaint
    ## after a resize. (2) `try/finally` around the read guarantees the
    ## original termios is restored on signal interruption.
    ##
    ## Drains `termPeeked` first: `terminalHasPendingInput` reads one byte
    ## ahead to classify ESC tails, and a non-tail byte is stashed here so
    ## it is returned to the caller rather than lost.
    stdout.flushFile()
    when defined(posix):
      if termPeeked >= 0:
        result = termPeeked.cint
        termPeeked = -1
        return result
      let fd = getFileHandle(stdin)
      var oldMode: Termios
      if fd.tcGetAttr(addr oldMode) != 0:
        return getch().ord.cint
      var newMode = oldMode
      newMode.c_iflag = newMode.c_iflag and not Cflag(BRKINT or ICRNL or
        INPCK or ISTRIP or IXON)
      newMode.c_cflag = (newMode.c_cflag and not Cflag(CSIZE or PARENB)) or CS8
      newMode.c_lflag = newMode.c_lflag and not Cflag(ECHO or ICANON or
        IEXTEN or ISIG)
      newMode.c_cc[VMIN] = 1.char
      newMode.c_cc[VTIME] = 0.char
      if fd.tcSetAttr(TCSAFLUSH, addr newMode) != 0:
        return getch().ord.cint
      try:
        var ch: char
        if posix.read(fd.cint, addr ch, 1) == 1:
          return ch.ord.cint
        return -1
      finally:
        discard fd.tcSetAttr(TCSADRAIN, addr oldMode)
    else:
      return getch().ord.cint

# Types

type
  Key* = int
  KeySeq* = seq[Key]
  KeyCallback* = proc(ed: var LineEditor) {.closure.}
  SubmitCallback* = proc(ed: var LineEditor) {.closure.}
  HasPendingInputProc* = proc(): bool {.closure.}
  LineError* = ref Exception
  LineEditorError* = ref Exception
  LineEditorMode* = enum
    mdInsert
    mdReplace
  Line* = object
    text*: string
    position*: int
  EditorAttachment* = object
    ## One captured value and its exact display-byte span in `Line.text`.
    ## Identity comes only from this metadata, never from parsing a label.
    attachment*: DraftAttachment
    start*: int
    stop*: int
  EditorSnapshot* = object
    ## A reversible editor view. Every attachment in a stored snapshot holds
    ## one recoverable store reference; the live view holds draft references.
    text*: string
    position*: int
    selAnchor*: int
    attachments*: seq[EditorAttachment]
  LineHistory* = object
    ## Two pieces of state, deliberately separate:
    ##
    ## * ``entries`` is the persistent, on-disk log. New submissions are
    ##   appended (after dedup + skip-empty); the file mirrors it byte for
    ##   byte at all times.
    ## * The navigation view (``cursor``, ``drafts``, ``cursorPos``) is
    ##   pure in-memory state for the current ``readLine`` call. ``cursor``
    ##   is ``-1`` when the user is on their own draft, otherwise the
    ##   index into ``entries`` they're viewing. Edits the user makes
    ##   while parked on any view are stashed in ``drafts``/``cursorPos``
    ##   so navigating Up then Down brings them back exactly where they
    ##   left off (text + cursor). The view is wiped on submit.
    file*: string
    entries*: Deque[string]
    max*: int
    cursor*: int
    drafts*: Table[int, string]
    cursorPos*: Table[int, int]
    draftAttachments*: Table[int, seq[EditorAttachment]]
      ## In-memory only. Persistent history remains plain text.
  WriteProc* = proc(s: string) {.closure.}
  GetChProc* = proc(): int {.closure.}
  WidthProc* = proc(): int {.closure.}
  LineEditor* = object
    completionCallback*: proc(ed: LineEditor): seq[string] {.closure.}
    completionExtendCallback*: proc(ed: LineEditor; have: seq[string]): seq[string] {.closure.}
      ## Supplies additional lazy matches for the active completion cycle.
      ## `have` is the list of matches known so far; return only new ones.
      ## nil keeps the existing completion behavior (no lazy extension).
    onMutate*: proc(ed: var LineEditor) {.closure.}
    onSubmit*: SubmitCallback
    onCancelDeferredSubmit*: proc(ed: var LineEditor) {.closure.}
    onBackspaceAtJoin*: proc(ed: var LineEditor): bool {.closure.}
      ## Backspace at the buffer's left edge (empty buffer, or caret at
      ## position 0 of a non-empty one): the host may "join" the buffer
      ## with a line it holds above it (the runtime's queued-prompt stack)
      ## by prepending that line's text and dropping its rows from the
      ## screen, like deleting a newline between two lines of a file.
      ## Returning true consumes the keystroke; the hook owns its repaint.
    preRedraw*: proc(ed: var LineEditor) {.closure.}
    postRedraw*: proc(ed: var LineEditor) {.closure.}
    preMutate*: proc(ed: var LineEditor) {.closure.}
    postMutate*: proc(ed: var LineEditor) {.closure.}
    painter*: proc(ed: var LineEditor) {.closure.}
      ## When set, `fullRedraw` hands the repaint to this proc instead of
      ## the standalone erase-and-repaint below. The fat prompt installs a
      ## row-diffing painter here (same one every other volatile repaint
      ## uses) so typing into a long wrapped prompt rewrites only the rows
      ## that changed instead of blanking the whole editor block per
      ## keystroke. It must honor `preRedraw`/`postRedraw` itself.
    prevRowSpans*: seq[string]
      ## The row spans this editor last painted. Set by every repaint
      ## (standalone and wrapped alike); the diffing `painter` compares
      ## against it so typing one character rewrites one row.
    editInEditor*: proc(ed: var LineEditor) {.closure.}
      ## Invoked on Alt+E / Ctrl+X Ctrl+E when set; the callback owns
      ## terminal suspend/restore and buffer replacement.
    redrawWrappedExternally*: bool
    submitIcon*: string ## Icon written at end of text before submit newline (set before readLineWith).
    renderSuffix*: string ## Transient suffix rendered after the buffer, not part of submitted text.
    renderSuffixCursor*: bool ## Place caret after renderSuffix instead of inside editable text.
    pendingCaret*: bool ## Hide native caret and show a drawn glyph (renderSuffix) as the caret.
    notice*: string ## Active transient failure notice; empty when none. Rendered
      ## as an editor-owned `renderSuffix` and cleared by the next key press,
      ## expiry, or a submit reset. Never part of the buffer or submitted text.
    noticeDeadline*: float ## epochTime() when the notice expires; 0 = none.

    prefillText*: string
    prefillAttachments*: seq[EditorAttachment]
      ## Recoverable ownership while a cancelled draft is stashed.
    prefillCursor*: int       ## byte position, or -1 for the text end
    history*: LineHistory
    line*: Line
    attachments*: seq[EditorAttachment]
      ## Ordered display-byte spans; typed lookalike labels have no span.
    attachmentStore*: DraftAttachmentStore
      ## Disposable capture owner for this editor draft.
    attachmentsEnabled*: bool
      ## Hosts enable this only for conversation input, never secrets/wizards.
    mode*: LineEditorMode
    prompt*: string
    contPrompt*: string
    promptW*: int
    contPromptW*: int
    width*: int
    renderRow*: int
    write*: WriteProc
    getCh*: GetChProc
    hasPendingInput*: HasPendingInputProc
    getWidth*: WidthProc
    echoRows*: int
    submitted*: bool
    deferSubmit*: bool
    canceled*: bool
    eof*: bool
    hidechars*: bool
    maskWhen*: proc(text: string): bool {.closure.}
      ## Optional per-keystroke secret detection for otherwise visible
      ## reads (the wizard's multipurpose first field: provider name, url,
      ## or key). Consulted by the redraw path on the live buffer: the
      ## moment it answers true the line repaints masked, so at most the
      ## pre-detection prefix is ever echoed. Nil on plain reads.
    escPutback*: int           ## byte stashed by `handleEscape` when an Alt chord's letter has no KEYMAP binding; drained by the readLine loop so it prints as normal input after the cancel.
    lastKeyName*: string      ## last dispatched key name (for double-press counting)
    keyCount*: int            ## consecutive presses of lastKeyName (0 after a different key)
    chordBuf*: seq[string]    ## keys consumed so far by a chord in progress; empty when none is pending
    wizardMode*: bool         ## true while a modal provider wizard owns the editor; alters ctrl+c/ctrl+d/esc
    complPrefix*: string       ## original prefix before first completion
    complMatches*: seq[string] ## current match list
    complIndex*: int           ## current match index (-1 = none)
    selAnchor*: int            ## selection anchor byte offset; -1 = no selection
    lastKill*: string          ## last cut/copied text, for yank (head of the kill ring)
    killRing*: Deque[string]   ## readline kill ring; index 0 is the most recent kill
    killCont*: bool            ## previous editor action was a kill (append rule)
    killPt*: int               ## cursor seat the last kill left; a kill at the same seat extends the head entry
    yankCont*: bool            ## previous editor action was a yank/yank-pop (M-y validity)
    yankRingIdx*: int          ## ring slot the last yank pulled; yank-pop cycles from here
    yankStart*: int            ## byte span of the last yank, for yank-pop replacement
    yankEnd*: int
    lastArgCont*: bool         ## previous editor action was yank-last-arg (repeat walks older)
    lastArgIdx*: int           ## history index the last yank-last-arg pulled from
    lastArgStart*: int         ## byte span yank-last-arg inserted, for replacement on repeat
    lastArgEnd*: int
    undoStack*: Deque[EditorSnapshot]
      ## pre-mutation snapshots, oldest first; C-_ pops the newest
    redoStack*: Deque[EditorSnapshot]
      ## states popped by undo, newest first; redo pops the newest
    undoBytes*: int            ## total snapshot bytes, for the memory cap
    redoBytes*: int
    undoGroupOpen*: bool       ## a run of single-rune inserts is extending the top group
    undoGroupEnd*: int         ## cursor seat that run must continue at, else a new group starts
    isearchActive*: bool       ## a history search (C-r/C-s, M-p/M-n) owns the keystrokes
    isearchForward*: bool      ## search direction: newer entries (C-s) or older (C-r)
    isearchNoninc*: bool       ## M-p/M-n: query completes at Enter, no live stepping
    isearchQuery*: string
    isearchIdx*: int           ## history index currently displayed, -1 = none yet
    isearchOrigin*: int        ## last match, or the view the search started from
    isearchFailed*: bool       ## last scan found nothing; banner says so
    isearchSavedText*: string  ## pre-search state, restored by C-g
    isearchSavedPos*: int
    isearchSavedCursor*: int
    isearchSavedAnchor*: int
    isearchSavedAttachments*: seq[EditorAttachment]
      ## Recoverable ownership for the exact pre-search draft.
    isearchPrompt*: string     ## the real prompt, hidden while the banner shows
    markPos*: int              ## emacs mark (C-@/M-SPC); -1 = unset. Survives plain motion, unlike a selection anchor.
    clipboardWrite*: proc(s: string) {.closure.}
      ## Set by the host app: publishes `s` to the system clipboard
      ## (OSC 52). Nil in tests and standalone use: cut/copy still
      ## populate `lastKill` for yank, they just don't reach the OS.
    clipboardRead*: proc(): string {.closure.}
      ## Optional legacy text-reader injection for hosts and tests. Production
      ## paste uses `clipboardBackend`; this fallback cannot carry attachments.
    clipboardBackend*: clipboard.ClipboardBackend
      ## Optional typed acquisition injection. Nil selects the native backend.
    pastedPathProbe*: PastedPathProbe
      ## Optional local-file probe for deterministic bracketed-paste tests.
      ## Nil uses the native stat-only probe; no clipboard backend is involved.
  InputCancelled* = object of CatchableError
  WizardSwitched* = object of CatchableError
    ## Raised by `readLineWith` when `getCh` returns the `wizardSentinel`
    ## (-2). The input thread catches this at its outer loop and starts
    ## a wizard `readLineWith` instead. Only the input thread can raise
    ## and catch this — main-thread callers never see it.

const
  CTRL*        = {0 .. 31}
  DIGIT*       = {48 .. 57}
  LETTER*      = {65 .. 122}
  UPPERLETTER* = {65 .. 90}
  LOWERLETTER* = {97 .. 122}
  PRINTABLE*   = {32 .. 126}
  wizardSentinel* = -2
    ## Returned by the input thread's `getCh` to signal that the
    ## persistent `readLineWith` should yield to a modal wizard
    ## `readLineWith`. `readLineWith` raises `WizardSwitched` when
    ## it sees this; -1 keeps its existing EOFError meaning.
when defined(windows):
  const
    # 0/224 introduce legacy console key pairs and 27 introduces VT sequences.
    # 22 is Ctrl-V itself, not a prefix: it must reach the ordinary Ctrl
    # dispatch so the clipboard binding works in native console record mode.
    ESCAPES* = {0, 224, 27}
else:
  const
    ESCAPES* = {27}

const MaxBufferBytes* = MaxConsolePasteBytes
  ## Hard cap on the editor buffer. Generous by any human measure (8x the
  ## @file inline cap; whole-file prompts pasted verbatim fit), yet the
  ## bound is real: the per-keystroke repaint walks every visual row, so
  ## an unbounded paste would grow the render model without limit. Inserts
  ## that would cross the cap are cut at a rune boundary and belled.

const EscapeTailPollMs* = 50
  ## Wait long enough for terminal multi-byte escape tails that can be
  ## split from the leading ESC by the terminal/PTY stack. Too short a
  ## window misclassifies modified keys as bare Escape and leaves their
  ## tail bytes to be printed as normal input. Combined with
  ## `isEscapeTailByte` peeking, 50ms covers PTY/SSH burst delivery while
  ## a bare ESC (user pressed Escape, then started typing) cancels
  ## instantly: the peek rejects printable tail bytes.

type HookRawFn = proc(ed: var LineEditor, env: pointer) {.nimcall.}

template callHook*(hook, ed: untyped) =
  ## Invoke a closure-typed editor hook, skipping the call when the hook
  ## is nil. Written as a template (not an `if hook != nil: hook(ed)`)
  ## because Nim 2.2.10's `{.closure.}` codegen for that exact pattern
  ## tests only the env field and assumes the fn field is non-zero when
  ## env is non-zero; a torn write (one word nil, the other the prior
  ## value) makes that assumption false and the subsequent call jumps to
  ## nil. The template casts the closure's first word to a plain
  ## `{.nimcall.}` proc pointer, tests it, and calls through it; the
  ## plain-proc calling convention is what the underlying thunk expects
  ## on x86-64 (args in rdi, rsi), so the call lands in the right place.
  ## `readLineWith` deliberately does not nil its hook fields on exit
  ## (see the defer there) so the next readLineWith can overwrite them
  ## without a window where a concurrent fullRedraw in the other thread
  ## would observe nil and SIGSEGV through this template's call site.
  let rawArr = cast[ptr UncheckedArray[pointer]](unsafeAddr hook)
  let fnWord = rawArr[0]
  if fnWord != nil:
    let fn = cast[HookRawFn](fnWord)
    let env = rawArr[1]
    fn(ed, env)

template withMutateUnlocked(ed: var LineEditor; body: untyped) =
  ## Temporarily release the preMutate/postMutate critical section
  ## (terminalLock in the persistent input thread) across blocking I/O,
  ## subprocesses, or process suspend so background streaming and GUI
  ## rendering never stall behind user input waits.
  callHook(ed.postMutate, ed)
  try:
    body
  finally:
    callHook(ed.preMutate, ed)

proc isEscapeTailByte*(b: int): bool =
  ## True when `b` can validly be the second byte of a terminal escape
  ## sequence (the byte immediately following a leading ESC). This
  ## includes Alt+<key> chords, which terminals send as ``ESC <byte>``
  ## bursts: a printable letter is a valid tail because it is the letter
  ## half of an Alt chord (e.g. Alt+F = ``ESC f``). A bare Escape (user
  ## pressed Escape, then started typing) has no tail byte within the
  ## ``EscapeTailPollMs`` poll window, so it cancels before we ever peek.
  ##
  ## CSI (ESC [), SS3 (ESC O), Alt+Enter (ESC CR), and the digit/~
  ## continuations used by xterm/kitty function keys are the other tails.
  ## ``handleEscape`` decides what to do with an Alt chord whose letter
  ## has no KEYMAP binding: it cancels like a bare Escape and puts the
  ## letter back so it is not swallowed.
  b == 13 or b == 8 or (b >= 32 and b <= 126)

# ---------- Pure helpers (testable without IO) ----------

proc visualCols*(s: string): int =
  ## Number of cells `s` would occupy when printed. Skips ANSI CSI
  ## sequences `ESC [ ... <final>` so escape codes embedded in a
  ## colored prompt don't inflate the count. Wide CJK / emoji count as
  ## two cells; combining marks as zero.
  var i = 0
  while i < s.len:
    let b = s[i]
    if b == '\x1b' and i + 1 < s.len and s[i + 1] == '[':
      var j = i + 2
      while j < s.len and (s[j] in {'0'..'9'} or s[j] == ';' or s[j] == '?'):
        inc j
      if j < s.len: inc j  # consume final byte
      i = j
    else:
      let rl = max(1, runeLenAt(s, i))
      inc result, runeCellWidth(s.runeAt(i))
      i += rl

proc runeStartBefore(text: string, p: int): int =
  ## Returns the byte offset of the rune that ends at `p` (i.e. position
  ## one rune to the left of `p`).
  if p <= 0: return 0
  var q = p - 1
  while q > 0 and (byte(text[q]) and 0xC0'u8) == 0x80'u8:
    dec q
  q

proc runeLenSafe(text: string, i: int): int =
  if i >= text.len: return 0
  let n = runeLenAt(text, i)
  if n <= 0: 1 else: n

proc expectedSeqLen(lead: int): int =
  if lead < 0x80: 0
  elif lead < 0xC2: 0
  elif lead < 0xE0: 2
  elif lead < 0xF0: 3
  elif lead < 0xF8: 4
  else: 0

type LineSpan* = tuple[start, stop: int]

proc promptWrap*(promptW, width: int): tuple[head, firstCol: int] =
  ## Physical layout of a prompt that may be wider than the terminal
  ## row. The prompt is written verbatim (color escapes and all), so a
  ## terminal wider-than-row prompt hard-wraps over `head` full rows and
  ## the buffer text continues at `firstCol` on the next one. Those
  ## fragment rows are real painted rows the editor must erase on every
  ## repaint; a prompt narrower than the width owns no rows of its own.
  if width <= 0 or promptW < width:
    (0, promptW)
  else:
    (promptW div width, promptW mod width)

proc lineSpans*(text: string; promptW, contW, width: int): seq[LineSpan] =
  ## Visual line byte spans under greedy word-wrap: break at whitespace when
  ## possible, char-wrap words longer than the width. ``stop`` excludes the
  ## trailing break spaces and the terminating newline; the renderer re-adds
  ## the newline/continuation. ``\n`` always starts a new span.
  let head = promptWrap(promptW, width).head
  for _ in 0 ..< head:
    result.add (0, 0)
  result.add (0, 0)
  if width <= 0:
    result[0].stop = text.len
    return
  var col = promptWrap(promptW, width).firstCol
  var i = 0
  var lastBreak = -1   # byte offset of the last space available as a break
  var contentEnd = 0   # byte offset just past the last non-space on this line
  var lineEnd = 0      # contentEnd at the last space boundary (for word-wrap)
  while i < text.len:
    let rl = runeLenSafe(text, i)
    if text[i] == '\n':
      result[result.high].stop = contentEnd
      result.add (i + rl, i + rl)
      col = contW
      lastBreak = -1
      contentEnd = i + rl
      i += rl
      continue
    let rw = runeCellWidth(text.runeAt(i))
    if col + rw > width:
      if text[i] == ' ':
        # A space that overflows is itself the break, and only that one
        # space collapses into it. The rest of the run is typed content:
        # it renders on the next row (via the caret slice while trailing,
        # via the span once text follows) and the caret steps over it,
        # instead of every trailing space vanishing into the wrap.
        result[result.high].stop = contentEnd
        let s = i + runeLenSafe(text, i)
        result.add (s, s)
        i = s
        col = contW
        lastBreak = -1
        contentEnd = s
        continue
      if lastBreak >= 0 and lastBreak < i:
        # Word-wrap: the line ends at the last non-space content; the next
        # line starts after the space run beginning at lastBreak.
        result[result.high].stop = lineEnd
        var s = lastBreak
        while s < text.len and text[s] == ' ':
          s += runeLenSafe(text, s)
        result.add (s, s)
        i = s
        col = contW
        lastBreak = -1
        contentEnd = s
        continue
      # Char-wrap an over-long word.
      result[result.high].stop = contentEnd
      result.add (i, i)
      col = contW
      lastBreak = -1
      contentEnd = i
      if contW + rw > width:
        # The rune overflows even alone on a continuation row (terminal
        # narrower than the continuation prompt plus the rune): keep it
        # on this row and let the column run past the margin. Without
        # consuming it the walk re-tests the same byte forever.
        contentEnd = min(i + rl, text.len)
        inc col, rw
        i += rl
      continue
    if text[i] == ' ':
      lastBreak = i
      lineEnd = contentEnd
    else:
      # Clamped: a truncated final rune (invalid UTF-8 at end of buffer,
      # raw paste bytes) claims more bytes than exist, and an unclamped
      # span stop would send every renderer's slice past text.len.
      contentEnd = min(i + rl, text.len)
    inc col, rw
    i += rl
  result[result.high].stop = contentEnd

proc cursorVisual*(text: string, position, promptW, contW, width: int): (int, int) =
  ## (visualRow, visualCol) of the cursor when ``text[0 ..< position]``
  ## has been rendered into a ``width``-wide grid with ``promptW`` cells
  ## reserved before the first logical line and ``contW`` cells reserved
  ## before each subsequent logical line. Rows are physical: a prompt
  ## wider than the row contributes its wrapped fragment rows too, and
  ## the first content row starts at the wrapped prompt's tail column
  ## instead of ``promptW``.
  if width <= 0: return (0, 0)
  let p = min(max(position, 0), text.len)
  var row = 0
  let allSpans = lineSpans(text, promptW, contW, width)
  let head = promptWrap(promptW, width).head
  let firstCol = promptWrap(promptW, width).firstCol
  for si, sp in allSpans:
    if si < head:
      # Wrapped prompt fragment rows hold no buffer text.
      inc row
      continue
    if p <= sp.start and not (si == head and p == 0):
      # Cursor sits in the gap between spans (on a break or newline); it
      # belongs at the start of this span.
      return (row, if si == head: firstCol else: contW)
    if p <= sp.stop:
      var col = if si == head: firstCol else: contW
      var i = sp.start
      while i < p:
        inc col, runeCellWidth(text.runeAt(i))
        i += runeLenSafe(text, i)
      return (row, col)
    # p is past sp.stop — check if it's in trailing spaces of this span
    # before the next span starts (or past the end of text). Trailing
    # spaces are excluded from rendered spans; walk every character from
    # span start through p so the cursor column accounts for unrendered
    # characters (e.g. a trailing space the user just typed).
    if si + 1 >= allSpans.len or p < allSpans[si + 1].start:
      var col = if si == head: firstCol else: contW
      var i = sp.start
      while i < p:
        inc col, runeCellWidth(text.runeAt(i))
        i += runeLenSafe(text, i)
      return (row, col)
    inc row
  let lastRow = max(0, row - 1)
  (lastRow, if lastRow == head: firstCol else: contW)

proc drawnCaretVisual*(text: string; caretAt, promptW, contW,
                        width: int): (int, int) =
  ## Visual position of the DRAWN caret for a caret offset into ``text``.
  ## ``cursorVisual`` reports the margin itself (column == width, the
  ## cell a terminal's physical cursor parks on in deferred wrap); the
  ## drawn caret instead belongs one row down, at the next row's first
  ## content column, so the char that filled the last cell prints
  ## normally and the caret indicates where the next one will land.
  ## Callers that only place the physical cursor keep ``cursorVisual``.
  let (r, c) = cursorVisual(text, caretAt, promptW, contW, width)
  if width > 0 and c >= width:
    (r + 1, contW)
  else:
    (r, c)

proc spanColAt(text: string; sp: LineSpan; startCol, upto: int): int {.inline.} =
  ## Column of byte offset ``upto`` on the row ``sp`` lays out: the
  ## start column plus every cell the row's bytes occupy before it
  ## (trailing break spaces included — the caret steps over them too).
  result = startCol
  var i = sp.start
  while i < upto:
    inc result, runeCellWidth(text.runeAt(i))
    i += runeLenSafe(text, i)

proc verticalTarget*(text: string; fromPos, promptW, contW, width,
                     delta: int): int =
  ## Byte offset the caret lands on when moved by ``delta`` visual rows
  ## (−1 up, +1 down) from ``fromPos``, keeping the visual column as
  ## close as possible. Same target the per-boundary scan used to pick
  ## (first minimum of ``abs(col - curCol)`` in byte order), found in one
  ## walk of the row model instead of one ``cursorVisual`` — itself a
  ## full ``lineSpans`` pass — per rune boundary. That quadratic scan is
  ## what made Up/Down crawl on a pasted multi-line draft. ``-1`` when
  ## there is no visual row to move to.
  if width <= 0: return -1
  let spans = lineSpans(text, promptW, contW, width)
  if spans.len == 0: return -1
  let head = promptWrap(promptW, width).head
  let firstCol = promptWrap(promptW, width).firstCol
  # The caret's current row and column, read off the row model already
  # built (the same clauses `cursorVisual` applies, without its second
  # `lineSpans` pass).
  let p0 = min(max(fromPos, 0), text.len)
  var curR = 0
  var curC = firstCol
  block locate:
    for si, sp in spans:
      if si < head:
        inc curR
        continue
      let startCol = if si == head: firstCol else: contW
      if p0 <= sp.stop or (p0 <= sp.start and not (si == head and p0 == 0)) or
          si + 1 >= spans.len or p0 < spans[si + 1].start:
        curC = spanColAt(text, sp, startCol, p0)
        break locate
      inc curR
    dec curR                 # past every span: rest on the last row
    curC = if curR == head: firstCol else: contW
  let targetR = curR + delta
  if targetR < head or targetR >= spans.len:
    return -1  # a wrapped prompt's fragment rows hold no buffer text
  let sp = spans[targetR]
  let startCol = if targetR == head: firstCol else: contW
  # Candidate boundaries on the target row: every rune boundary from
  # the span start up to (excluding) the next span's start — trailing
  # break spaces included, and ``text.len`` itself on the last row. The
  # span start belongs to this row only when the row above's content
  # ended strictly before it: a char-wrapped row hands its last boundary
  # (``start == previous stop``) to the row above via ``cursorVisual``'s
  # ``p <= stop`` clause. Symmetrically, this row's own ``stop`` boundary
  # belongs HERE (not to the row below) when it coincides with the next
  # span's start — the same clause, one row down.
  var lo = sp.start
  if targetR > head and spans[targetR - 1].stop == sp.start: inc lo
  var hi = if targetR + 1 < spans.len: spans[targetR + 1].start
           else: text.len + 1
  if targetR + 1 < spans.len and sp.stop == spans[targetR + 1].start:
    inc hi
  var best = -1
  var bestDiff = high(int)
  var col = startCol
  var p = sp.start
  while p < hi:
    if p >= lo:
      let d = abs(col - curC)
      if d < bestDiff:
        bestDiff = d
        best = p
    if p >= text.len: break
    inc col, runeCellWidth(text.runeAt(p))
    inc p, runeLenSafe(text, p)
  best

proc totalRows*(text: string, promptW, contW, width: int): int =
  ## Number of visual rows the rendered buffer occupies, always ``>= 1``.
  ## Content rows only: the transient caret row a margin caret adds (see
  ## ``drawnCaretVisual``) is live editor chrome, not buffer geometry.
  if width <= 0: return 1
  lineSpans(text, promptW, contW, width).len

var CaretCellFg* = "\x1b[38;5;252m"
  ## Foreground the drawn caret cell paints in: the mode-resolved
  ## white-family tone (the `OffWhiteFg` tier). Without it the reversed
  ## cell takes the terminal's default foreground, so the caret's color
  ## is the terminal theme's, not ours (Windows Terminal's Campbell
  ## default fg #CCCCCC reads dark grey next to our 252 off-white).
  ## The app re-resolves this next to `applyPalette` at startup.

const CaretCellOff* = "\x1b[27m\x1b[39m"  ## reverse off, fg back to default

template CaretCellOn*: string = CaretCellFg & "\x1b[7m"
  ## Foreground + reverse video on: the drawn caret cell. The editor row
  ## around it is always unstyled, so `CaretCellOff` restoring the DEFAULT
  ## foreground (not some saved one) keeps the row's remaining bytes plain.

const SelCellOn* = "\x1b[7m"
  ## Selection cells: plain reverse video. Unlike the caret this is not a
  ## palette-resolved fg, so a selection reads as the terminal's own
  ## highlight color, the same cue every other selection on the screen
  ## (scrollback, browser) uses.
const SelCellOff* = "\x1b[27m"

proc selSliceBytes*(text: string; sp: LineSpan; selStart, selStop: int): string =
  ## The span's slice with the byte range ``[selStart, selStop)`` reversed
  ## for selection highlight. The range is clamped to the span; a range that
  ## does not intersect renders the plain slice. Wide runes are kept whole:
  ## the boundary walk extends a partial rune to its full width so a
  ## selection never paints half a CJK cell.
  if selStop <= sp.start or selStart >= sp.stop or selStart == selStop:
    return text[sp.start ..< sp.stop]
  var a = max(selStart, sp.start)
  var b = min(selStop, sp.stop)
  # Keep whole runes at both boundaries.
  while a > sp.start and a < text.len and (byte(text[a]) and 0xC0'u8) == 0x80'u8:
    dec a
  while b < sp.stop and b < text.len and (byte(text[b]) and 0xC0'u8) == 0x80'u8:
    inc b
  result = ""
  if a > sp.start:
    result.add text[sp.start ..< a]
  result.add SelCellOn
  result.add text[a ..< b]
  result.add SelCellOff
  if b < sp.stop:
    result.add text[b ..< sp.stop]

proc caretSliceBytes*(text: string; sp: LineSpan; caretAt: int;
                       width: int): string =
  ## The span's slice ``text[sp.start ..< sp.stop]`` with the drawn caret
  ## embedded: the rune at the caret reversed, the row's first rune when
  ## the caret sits at or before its start (line break / wrap gap), or a
  ## reverse space appended past the content (end of text, trailing break
  ## spaces). ``width`` the row width; ``width <= 0`` means single row,
  ## never wrap. A caret at the right margin never reaches this proc as
  ## an appended cell: ``drawnCaretVisual`` routes it to the row below, so
  ## the appended reverse space only ever lands where it fits. Shared by
  ## the span model and the full-repaint renderer so the two can never
  ## disagree about where the caret draws.
  if caretAt >= sp.stop:
    # The break-spaces between sp.stop and the caret are invisible cells
    # the caret still steps over: cursorVisual counts them, so the paint
    # must too or the drawn caret freezes in place while the user types
    # spaces (the caret only caught up on the next non-space).
    return text[sp.start ..< caretAt] & CaretCellOn & " " & CaretCellOff
  if caretAt <= sp.start:
    # The drawn caret can belong to a row whose span does not contain
    # its byte: deferred wrap moves it one row down past a break-space
    # gap, and that row's span may be empty or start past the caret.
    # Reverse the span's first rune, or a lone caret cell when the span
    # holds no whole rune; every slice must stay well formed either way
    # (a stop below start is a RangeDefect, not an empty string).
    let rl = min(runeLenSafe(text, sp.start), sp.stop - sp.start)
    if rl <= 0:
      return CaretCellOn & " " & CaretCellOff
    return CaretCellOn & text[sp.start ..< sp.start + rl] & CaretCellOff &
      text[sp.start + rl ..< sp.stop]
  let rl = min(runeLenSafe(text, caretAt), sp.stop - caretAt)
  return text[sp.start ..< caretAt] & CaretCellOn &
    text[caretAt ..< caretAt + rl] & CaretCellOff &
    text[caretAt + rl ..< sp.stop]

proc rowSliceBytes*(text: string; sp: LineSpan; caretAt: int;
                    selA, selB: int; width: int): string =
  ## The span's slice with BOTH the selection highlight and the drawn
  ## caret applied. The caret is a single cell (its own palette fg plus
  ## reverse); the selection is plain reverse. A caret inside a selection
  ## still reads as the caret: its cell re-emits the caret style. This is
  ## the one slice builder the renderers use, so the span model and the
  ## full-repaint bytes can never disagree about either highlight.
  if caretAt < 0:
    if selA >= 0:
      return selSliceBytes(text, sp, selA, selB)
    return text[sp.start ..< sp.stop]
  if selA < 0:
    return caretSliceBytes(text, sp, caretAt, width)
  # Both highlights land in this span. The caret cell keeps its own style;
  # the selection reverses everything else in [selA, selB).
  if caretAt >= sp.stop:
    # Caret past the content: selection styles the slice, the caret
    # cell (and any break spaces it steps over) follow.
    result = selSliceBytes(text, sp, selA, selB)
    if caretAt > sp.stop:
      result.add text[sp.stop ..< caretAt]
    result.add CaretCellOn & " " & CaretCellOff
    return result
  # Caret at or inside the span: find the caret cell's byte range.
  var caretStart = caretAt
  var caretStop = caretAt
  if caretAt <= sp.start:
    caretStart = sp.start
    let rl = min(runeLenSafe(text, sp.start), sp.stop - sp.start)
    caretStop = sp.start + max(1, rl)
  else:
    let rl = min(runeLenSafe(text, caretAt), sp.stop - caretAt)
    caretStop = caretAt + max(1, rl)
  result = ""
  if caretStart > sp.start:
    result.add selSliceBytes(text, (sp.start, caretStart), selA, selB)
  result.add CaretCellOn
  if caretStop > caretStart and caretStop <= min(sp.stop, text.len):
    result.add text[caretStart ..< caretStop]
  else:
    result.add " "
  result.add CaretCellOff
  if sp.stop > caretStop:
    result.add selSliceBytes(text, (caretStop, sp.stop), selA, selB)

proc caretRowOf*(text: string; caretAt: int; promptW, contW,
                 width: int): int =
  ## The visual row the drawn caret belongs on, or -1 for none. ``caretAt``
  ## is a byte offset into ``text`` itself (pass the combined render text
  ## when the suffix can carry the caret). A caret at the right margin
  ## belongs one row below the cell that filled it (``drawnCaretVisual``),
  ## which may be past the last content row: the renderer appends the
  ## caret-only row ``renderRowSpans``/``renderBuffer`` emit.
  if caretAt < 0: return -1
  drawnCaretVisual(text, caretAt, promptW, contW, width)[0]

proc caretByteOffset*(ed: LineEditor): int =
  ## Byte offset of the caret within the combined render text
  ## (``line.text & renderSuffix``), or -1 when no drawn caret applies.
  ## The deferred-submit state is exempt: its suffix marker glyph is the
  ## caret, and a second drawn cell would double the caret. Standalone
  ## callers (no installed painter) keep the physical-cursor contract:
  ## only the interactive app hides the cursor and draws the cell.
  if ed.pendingCaret or ed.painter == nil: return -1
  let combined = ed.line.text & ed.renderSuffix
  if ed.renderSuffixCursor: combined.len
  else: min(max(ed.line.position, 0), ed.line.text.len)

proc selRange*(ed: LineEditor): tuple[a, b: int] =
  ## Ordered selection bytes, expanded to whole attachment units.
  if ed.selAnchor < 0: return (-1, -1)
  let a = ed.selAnchor
  let b = ed.line.position
  if a == b: return (a, b)
  var lo = min(a, b)
  var hi = max(a, b)
  for span in ed.attachments:
    if span.stop > lo and span.start < hi:
      lo = min(lo, span.start)
      hi = max(hi, span.stop)
  (lo, hi)

proc hasSelection*(ed: LineEditor): bool =
  ed.selAnchor >= 0 and ed.selAnchor != ed.line.position

proc renderRowSpans*(ed: var LineEditor): seq[string] =
  ## The editor's painted cell content per visual row, top-down (no cursor
  ## controls). Both the full repaint and the diff painter use it, so the
  ## two can never drift. Index 0 is the editor's top row. The caret is a
  ## drawn reverse-video cell on its row; the physical terminal cursor
  ## stays hidden for the whole session, so a repaint can never flicker it.
  if ed.getWidth != nil:
    let w = ed.getWidth()
    if w > 0:
      ed.width = w
  let width = max(2, ed.width)
  let pw = if ed.promptW > 0: ed.promptW else: visualCols(ed.prompt)
  let cw = if ed.contPromptW > 0: ed.contPromptW else: visualCols(ed.contPrompt)
  ed.promptW = pw
  ed.contPromptW = cw
  result = @[]
  let combined = ed.line.text & ed.renderSuffix
  let caretAt = ed.caretByteOffset()
  # Same (text, position) pair the physical-cursor positioning derives:
  # the suffix carries the caret only when renderSuffixCursor says so.
  let caretRow = caretRowOf(
    if ed.renderSuffixCursor: combined else: ed.line.text,
    caretAt, pw, cw, width)
  let (selA, selB) = ed.selRange()
  let head = promptWrap(pw, width).head
  for _ in 0 ..< head:
    result.add ""          # prompt fragment row: cells the terminal wrapped
  for li, sp in lineSpans(combined, pw, cw, width):
    if li < head:
      continue             # fragment rows emitted above
    let prefix = if li == head: ed.prompt else: ed.contPrompt
    let rowCaret = if li == caretRow: caretAt else: -1
    result.add prefix & rowSliceBytes(combined, sp, rowCaret, selA, selB,
      width)
  if caretRow == result.len and caretAt >= 0:
    # The caret sits at the right margin past every content row: it gets
    # a row of its own below the content (continuation prompt + caret
    # cell, no buffer text). This is not a line break: nothing wraps
    # onto the row until a typed char actually lands there, which is the
    # row's first content cell, exactly where the caret waits.
    result.add ed.contPrompt & caretSliceBytes(combined,
      (caretAt, caretAt), caretAt, width)

proc renderBuffer*(text, prompt, cont: string, width: int,
                    caretAt = -1, sel: tuple[a, b: int] = (-1, -1)): string =
  ## Bytes that paint the buffer. Visual rows are joined with ``"\r\n"``
  ## and no trailing newline is emitted. The prompt is written verbatim
  ## (so callers can include color escapes); its display width is taken
  ## via ``visualCols``. Same for the continuation prompt. ``caretAt >= 0``
  ## draws the caret cell into its row (see ``caretSliceBytes``); the
  ## offset indexes ``text`` itself.
  let promptW = visualCols(prompt)
  let contW = visualCols(cont)
  if width <= 0:
    return prompt & (if caretAt >= 0:
      caretSliceBytes(text, (start: 0, stop: text.len), caretAt, 0)
      else: text)
  var rowCount = 0
  let caretRow = caretRowOf(text, caretAt, promptW, contW, width)
  let head = promptWrap(promptW, width).head
  result = prompt
  for li, sp in lineSpans(text, promptW, contW, width):
    inc rowCount
    if li > head:
      result.add "\r\n" & cont
    elif li > 0:
      # The wrapped prompt's last fragment shares a row with the first
      # content span; the terminal cursor is already at that column.
      discard
    let rowCaret = if li == caretRow: caretAt else: -1
    result.add rowSliceBytes(text, sp, rowCaret, sel.a, sel.b, width)
  if caretRow == rowCount and caretAt >= 0:
    # Margin caret past every content row: the caret-only row below the
    # content (see renderRowSpans).
    result.add "\r\n" & cont &
      caretSliceBytes(text, (caretAt, caretAt), caretAt, width)

# History
#
# Two responsibilities, kept separate:
#
# 1. Persistence — the file is the log of every submitted line. `historyAdd`
#    is the only mutator: it skips empty submissions, dedupes against the
#    previous entry, evicts the oldest when at capacity, and writes the
#    result. The file is shared by every running 3code (it is keyed to the
#    user, not a session or a directory), so each mutation merges into the
#    log as it stands on disk instead of rewriting this editor's own
#    snapshot over it: a prompt recorded on send must never disappear
#    because another instance happened to write its older view next.
# 2. Navigation — Up/Down walk a view over `entries` plus a virtual
#    "draft" slot at index -1 that holds the in-progress text the user
#    had typed before they started navigating. The view is `cursor` plus
#    the `drafts`/`cursorPos` tables. Both tables are keyed by the same
#    int as `cursor`, so -1 reaches the user's own draft and 0..N-1 reach
#    in-memory edits to history entries. Submit clears the view.

proc encodeHistEntry(s: string): string =
  ## Encode an entry for the on-disk history file: ``\`` -> ``\\``,
  ## newline -> ``\n``. Keeps each entry on a single physical line so
  ## the file stays human-readable (`cat ~/.local/share/.../history`).
  result = newStringOfCap(s.len + 8)
  for ch in s:
    case ch
    of '\\': result.add "\\\\"
    of '\n': result.add "\\n"
    of '\r': discard
    else: result.add ch

proc decodeHistEntry(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '\\' and i + 1 < s.len:
      case s[i + 1]
      of '\\': result.add '\\'; i += 2
      of 'n': result.add '\n'; i += 2
      else: result.add s[i]; inc i
    else:
      result.add s[i]; inc i

proc clearNav(h: var LineHistory) =
  h.cursor = -1
  h.drafts.clear()
  h.cursorPos.clear()
  h.draftAttachments.clear()

proc histReadLog(file: string): seq[string] =
  ## Decode the on-disk log, oldest entry first. A missing or unreadable
  ## file reads as empty: the log is a convenience record, never a gate
  ## on submitting a prompt.
  if file == "" or not fileExists(file): return
  var text = ""
  try: text = readFile(file)
  except CatchableError: return
  for line in text.split("\n"):
    if line == "": continue
    result.add decodeHistEntry(line)

proc histWriteLog(h: LineHistory; entries: seq[string]) =
  ## Replace the log atomically: staged through an exclusive owner-only
  ## temp file beside it, then renamed over it. Several 3code instances
  ## share the file, so a reader must never observe a half-written log,
  ## and a crash mid-write must leave the previous one intact. A failed
  ## write is reported and dropped: history is a convenience record, and
  ## raising here would take down the prompt that just submitted a line.
  if h.file == "": return
  let dir = parentDir(h.file)
  try:
    if dir.len > 0:
      createDir(dir)
    let encoded = entries.mapIt(encodeHistEntry(it)).join("\n")
    let (f, staging) = createTempFile("3code-history-", ".stage", dir)
    try:
      f.write encoded
      f.close()
      moveFile(staging, h.file)
    except CatchableError:
      try: f.close() except CatchableError: discard
      try: removeFile(staging) except OSError: discard
      raise
  except CatchableError as e:
    stderr.writeLine "3code: history save failed: " & e.msg

proc historyInit*(size = 256, file: string = ""): LineHistory =
  result.file = file
  result.entries = initDeque[string](size)
  result.max = size
  result.cursor = -1
  result.drafts = initTable[int, string]()
  result.cursorPos = initTable[int, int]()
  if file == "": return
  if result.file.fileExists:
    let lines = result.file.readFile.split("\n")
    for line in lines:
      if line == "": continue
      let entry = decodeHistEntry(line)
      # On load, drop consecutive duplicates so a previously-buggy file
      # converges to a clean state on first run.
      if result.entries.len > 0 and result.entries[result.entries.len - 1] == entry:
        continue
      if result.entries.len >= result.max:
        discard result.entries.popFirst
      result.entries.addLast entry
  else:
    result.file.writeFile("")
    when defined(posix):
      # chmod 0600 — history holds every typed prompt, pasted secrets included.
      discard posix.chmod(result.file.cstring, 0o600)

proc historyAddEntry*(ed: var LineEditor; s: string) =
  ## Append `s` — a line this editor just sent — to the persistent log.
  ## Empty submissions and consecutive duplicates are dropped: they're
  ## noise when scrolling back.
  ##
  ## Callers pass the text they captured at send time, so the entry lands
  ## the moment the line leaves the buffer, before the request goes out:
  ## it survives a request that fails, times out, or never returns. The
  ## write merges into the log read from disk, because the file is shared
  ## by every running 3code and a rewrite from one editor's snapshot used
  ## to erase a line another instance had recorded.
  if s == "": return
  let h = addr ed.history
  if h[].file == "":
    if h[].entries.len > 0 and h[].entries[h[].entries.len - 1] == s:
      return
    while h[].entries.len >= h[].max:
      discard h[].entries.popFirst
    h[].entries.addLast s
    return
  var log = histReadLog(h[].file)
  var dirty = false
  if log.len == 0 or log[log.len - 1] != s:
    log.add s
    dirty = true
  if log.len > h[].max:
    log.delete(0 .. log.len - h[].max - 1)
    dirty = true
  # The disk log is the shared truth: walking Up shows what is about to be
  # saved, not a snapshot that another instance has already superseded.
  h[].entries = initDeque[string](h[].max)
  for e in log:
    h[].entries.addLast e
  if dirty:
    histWriteLog(h[], log)

proc submissionText*(ed: LineEditor): string

proc historyAdd*(ed: var LineEditor) =
  ## Append the editor's current line: the convenience form of
  ## `historyAddEntry` for callers whose buffer still holds the text. It
  ## records the stripped form, never the metadata-owned labels: a recalled
  ## entry is plain text, so it must not show a live-looking `[Image #N]`
  ## token with no image behind it.
  ed.historyAddEntry(ed.submissionText())

proc releaseViewAttachments(ed: var LineEditor, idx: int)
proc releasePrefillAttachments*(ed: var LineEditor)

proc historyFlush*(ed: var LineEditor) =
  ## Reset navigation and release every recoverable in-memory draft view.
  for idx in toSeq(ed.history.draftAttachments.keys):
    ed.releaseViewAttachments(idx)
  ed.history.clearNav()

proc historyResetNav*(ed: var LineEditor) =
  ## Drop the navigation view without a submit. Modal (wizard) readers
  ## call this up front: they run on the main prompt's editor and would
  ## otherwise see the prompt's history entries on Up/Down.
  ed.historyFlush()

proc historyRemove*(ed: var LineEditor, s: string) =
  ## Remove the most recent matching entry from the persistent log.
  ## Used to pull a secret (an api key pasted into a command line) back
  ## out of the history file after the fact. The removal applies to the
  ## log as it stands on disk, so it scrubs the shared file rather than
  ## this editor's view of it.
  if s == "": return
  let h = addr ed.history
  var log = if h[].file != "": histReadLog(h[].file)
            else: toSeq(h[].entries.items)
  var found = -1
  for i in countdown(log.len - 1, 0):
    if log[i] == s:
      found = i
      break
  if found < 0: return
  log.delete(found)
  var kept = initDeque[string](h[].max)
  for e in log:
    kept.addLast e
  h[].entries = kept
  if h[].file != "":
    histWriteLog(h[], log)

# ---------- Render ----------

proc emitMoveDown(ed: var LineEditor, n: int) =
  if n <= 0: return
  ed.write "\x1b[" & $n & "B"

proc redrawBytes*(ed: var LineEditor; synchronized = true): string =
  ## Build a full editor repaint and update ``ed.renderRow`` to the
  ## cursor's new visual row. Callers that share a render lock with
  ## other terminal chrome can embed these bytes in a larger atomic
  ## frame; ``fullRedraw`` is the ordinary standalone writer.
  var resized = false
  if ed.getWidth != nil:
    let w = ed.getWidth()
    if w > 0:
      resized = w != ed.width
      ed.width = w
  let width = max(2, ed.width)
  let pw = if ed.promptW > 0: ed.promptW else: visualCols(ed.prompt)
  let cw = if ed.contPromptW > 0: ed.contPromptW else: visualCols(ed.contPrompt)
  ed.promptW = pw
  ed.contPromptW = cw
  # Hidden reads, and visible reads whose `maskWhen` flags the buffer as
  # a secret, draw one `*` per buffer byte — the same stand-in the
  # incremental echo writes — so a repaint (backspace, arrow, resize, the
  # mask flipping on mid-line) can never spell the cleartext onto the
  # screen. Byte-for-byte length match keeps every caret/selection offset
  # valid against the masked stand-in.
  let renderedText =
    if ed.hidechars or (ed.maskWhen != nil and ed.maskWhen(ed.line.text)):
      repeat('*', ed.line.text.len) & ed.renderSuffix
    else:
      ed.line.text & ed.renderSuffix
  let total = totalRows(renderedText, pw, cw, width)
  let cursorText =
    if ed.renderSuffixCursor: renderedText
    else: ed.line.text
  let cursorPos =
    if ed.renderSuffixCursor: renderedText.len
    else: ed.line.position
  let caretAt = ed.caretByteOffset()
  # The drawn caret (installed painter) rests where its cell was painted,
  # one row past the content when the caret sits at the right margin; the
  # standalone physical-cursor contract keeps `cursorVisual` (margin col
  # clamps at the terminal into deferred wrap, classic readline parking).
  let (targetRow, targetCol) =
    if caretAt >= 0: drawnCaretVisual(cursorText, caretAt, pw, cw, width)
    else: cursorVisual(cursorText, cursorPos, pw, cw, width)
  var buf = ""
  if synchronized:
    buf.add syncoutput.SyncBegin()
  var walkUp = ed.renderRow
  if resized:
    # A width change reflows the already-painted editor rows (on terminals
    # that reflow; others freeze them), so the tracked `renderRow` and the
    # fresh `targetRow` are two different guesses at the caret's distance
    # from the block top. Walk the taller of the two: it always reaches
    # the block top or higher, never landing mid-block (which left stale
    # rows above the live entry line). The old `+ 1` here over-walked
    # even when both counts agreed, blanking the committed row above the
    # prompt on every width change.
    walkUp = max(ed.renderRow, targetRow)
  if walkUp > 0:
    buf.add "\x1b[" & $walkUp & "A"
  buf.add "\r\x1b[J"
  buf.add renderBuffer(renderedText, ed.prompt, ed.contPrompt, width,
    caretAt, ed.selRange())
  if total - 1 > targetRow:
    buf.add "\x1b[" & $(total - 1 - targetRow) & "A"
  elif targetRow > total - 1:
    # The caret waits on its own row below the content: claim it (the
    # leading `\r` disarms a pending wrap on a full-width content row)
    # so the physical cursor rests where `renderRow` says it does.
    buf.add "\r"
    for _ in 0 ..< targetRow - (total - 1):
      buf.add "\n"
  buf.add "\r"
  if targetCol > 0:
    buf.add "\x1b[" & $targetCol & "C"
  if synchronized:
    buf.add syncoutput.SyncEnd()
  ed.renderRow = targetRow
  result = buf

proc renderedRows*(ed: LineEditor): int =
  ## Visual rows currently owned by the editor, including any transient
  ## suffix such as the buffered-submit hourglass, and the caret-only
  ## row a margin caret currently occupies (it is painted chrome the
  ## walk-up geometry must erase like any other editor row).
  let width = max(2, ed.width)
  let pw = if ed.promptW > 0: ed.promptW else: visualCols(ed.prompt)
  let cw = if ed.contPromptW > 0: ed.contPromptW else: visualCols(ed.contPrompt)
  let combined = ed.line.text & ed.renderSuffix
  result = totalRows(combined, pw, cw, width)
  let caretAt = ed.caretByteOffset()
  if caretAt >= 0:
    result = max(result, caretRowOf(combined, caretAt, pw, cw, width) + 1)

proc moveOnlyRedraw*(ed: var LineEditor; oldPos: int; hadSel: bool): bool =
  ## Pure-movement fast path: the keystroke changed nothing but
  ## ``position``, so every painted cell is still correct — walk the
  ## terminal cursor from the old visual cell to the new one and redraw
  ## nothing else (the full erase-and-repaint every motion keystroke
  ## used to pay is what made cursor movement crawl on a long pasted
  ## draft). Returns false without writing when a real repaint is
  ## needed: a selection to paint or clear, an installed painter (it
  ## owns the drawn caret), a transient suffix on screen, or a width
  ## change (the rows reflowed). Callers fall back to ``fullRedraw``.
  result = false
  if hadSel or ed.hasSelection() or ed.painter != nil or
      ed.renderSuffix.len > 0:
    return
  if ed.getWidth != nil:
    let w = ed.getWidth()
    if w > 0:
      if w != ed.width: return
      ed.width = w
  let width = max(2, ed.width)
  let pw = if ed.promptW > 0: ed.promptW else: visualCols(ed.prompt)
  let cw = if ed.contPromptW > 0: ed.contPromptW else: visualCols(ed.contPrompt)
  ed.promptW = pw
  ed.contPromptW = cw
  # The caret arithmetic mirrors `redrawBytes` exactly — same masked
  # stand-in for hidden reads (the suffix path bailed above) — so the
  # cursor lands where the full repaint would have parked it.
  let renderedText =
    if ed.hidechars or (ed.maskWhen != nil and ed.maskWhen(ed.line.text)):
      repeat('*', ed.line.text.len)
    else:
      ed.line.text
  let (newR, newC) = cursorVisual(renderedText, ed.line.position, pw, cw,
                                  width)
  let (oldR, oldC) = cursorVisual(renderedText, oldPos, pw, cw, width)
  if oldR != newR or oldC != newC:
    var buf = "\r"   # disarm a pending wrap before the row walk
    if newR < oldR:
      buf.add "\x1b[" & $(oldR - newR) & "A"
    elif newR > oldR:
      buf.add "\x1b[" & $(newR - oldR) & "B"
    if newC > 0:
      buf.add "\x1b[" & $newC & "C"
    ed.write buf
  ed.renderRow = newR
  result = true

proc fullRedraw*(ed: var LineEditor) =
  ## Wipe the previously rendered area, repaint prompt + buffer, place
  ## the cursor at the visual position derived from ``ed.line.position``.
  ## Updates ``ed.renderRow`` to match.
  ##
  ## All bytes for the repaint are coalesced into a single ``write``
  ## call so the underlying ``stdout.flushFile`` runs once per keystroke
  ## (was: ~5 flushes per redraw, visible on Windows conhost as flicker
  ## because conhost paints between flushes). The whole thing is also
  ## wrapped in DEC 2026 synchronized-output (``CSI ? 2026 h/l``) so
  ## conhost treats the repaint as one atomic frame; terminals that
  ## don't recognize the mode ignore it silently.
  if ed.painter != nil:
    callHook(ed.painter, ed)
    return
  callHook(ed.preRedraw, ed)
  let synchronized = not ed.redrawWrappedExternally
  let bytes = ed.redrawBytes(synchronized = synchronized)
  ed.prevRowSpans = ed.renderRowSpans()
  ed.write bytes
  ed.redrawWrappedExternally = false
  callHook(ed.postRedraw, ed)

proc canShowNotice(ed: LineEditor): bool =
  ## Notices never paint into a secret field: masked reads keep a redacted
  ## prompt, and a failed paste must not add a row of chrome beside it.
  not (ed.hidechars or ed.wizardMode or
    (ed.maskWhen != nil and ed.maskWhen(ed.line.text)))

const NoticePrefix* = "  · "
  ## Separator that introduces the transient editor notice.

proc clearEditorNotice*(ed: var LineEditor) =
  ## Drop the transient notice and, when the editor still owns the render
  ## suffix, its painted copy. An app-owned suffix (the deferred-submit
  ## hourglass) is left alone.
  if ed.notice.len > 0:
    if ed.renderSuffix == NoticePrefix & ed.notice:
      ed.renderSuffix = ""
    ed.notice = ""
  ed.noticeDeadline = 0.0

proc showEditorNotice*(ed: var LineEditor, text: string; ttlS = 4.0) =
  ## Brief, non-disruptive failure status: a transient suffix after the
  ## buffer, never part of the text, cleared by the next key press, expiry,
  ## or a submit reset. A nil writer (non-interactive use) records nothing.
  if text.len == 0 or ed.write == nil or not ed.canShowNotice(): return
  ed.notice = text
  ed.noticeDeadline = epochTime() + ttlS
  # The hourglass suffix outranks a notice; the notice waits for the next
  # repaint that finds the suffix free.
  if ed.renderSuffix.len == 0 or
      ed.renderSuffix == NoticePrefix & text:
    ed.renderSuffix = NoticePrefix & text
  else:
    ed.noticeDeadline = 0.0
    return
  fullRedraw(ed)

proc expireEditorNotice*(ed: var LineEditor): bool =
  ## Clear an expired notice and repaint. Input-thread tick from the
  ## raw-input wait loop, which is the only owner of the repaint there.
  if ed.notice.len == 0 or ed.noticeDeadline <= 0.0: return false
  if epochTime() < ed.noticeDeadline: return false
  ed.clearEditorNotice()
  fullRedraw(ed)
  true

proc parkAtEnd(ed: var LineEditor) =
  ## After submit, leave the cursor at column 0 of the row directly
  ## below the rendered input — the contract every external transition
  ## is written against.
  let width = max(2, ed.width)
  let total = totalRows(ed.line.text, ed.promptW, ed.contPromptW, width)
  let endRow = total - 1
  if ed.renderRow > endRow:
    # The caret waited on its own row below the content (a margin
    # caret): blank that transient row and step back onto the content's
    # last row, so the submit newline lands directly below the rendered
    # input rather than below a leftover caret row.
    ed.write "\r\x1b[K"
    let up = ed.renderRow - endRow
    if up > 0:
      ed.write "\x1b[" & $up & "A"
    ed.renderRow = endRow
  if ed.renderRow < endRow:
    emitMoveDown(ed, endRow - ed.renderRow)
  if ed.submitIcon.len > 0:
    ed.write ed.submitIcon
  ed.write "\r\n"
  ed.echoRows = total
  ed.renderRow = 0

# ---------- Edit ops (multiline-aware) ----------

proc clearSelection*(ed: var LineEditor) =
  ed.selAnchor = -1

proc attachmentSpanAt*(ed: LineEditor, position: int,
    includeStart = false): int =
  ## Metadata span containing a caret seat, or -1. Start and stop are the
  ## only ordinary caret seats; includeStart is used by forward motion and
  ## replace-mode overwrite, which must consume a unit at its start.
  for index, span in ed.attachments:
    if (position > span.start or (includeStart and position == span.start)) and
        position < span.stop:
      return index
    if not includeStart and position > span.start and position == span.stop:
      return index
  -1

proc expandedAttachmentRange*(ed: LineEditor, a, b: int): tuple[a, b: int] =
  ## Expand any intersecting range to complete metadata-owned spans. Typed
  ## label lookalikes have no spans and therefore remain ordinary text.
  result = (clamp(a, 0, ed.line.text.len), clamp(b, 0, ed.line.text.len))
  if result.a > result.b: swap(result.a, result.b)
  for span in ed.attachments:
    if span.stop > result.a and span.start < result.b:
      result.a = min(result.a, span.start)
      result.b = max(result.b, span.stop)

proc selectionText*(ed: LineEditor): string =
  ## Selected bytes, expanded to whole attachments, or "" without a selection.
  if not ed.hasSelection(): return ""
  let (a, b) = ed.selRange()
  let expanded = ed.expandedAttachmentRange(a, b)
  ed.line.text[expanded.a ..< expanded.b]

proc relabelSpans(text: string, spans: seq[EditorAttachment]):
    tuple[text: string, attachments: seq[EditorAttachment]] =
  ## Rebuild positional labels only at metadata-owned spans. Gap bytes,
  ## including literal [Image #N] lookalikes, are copied verbatim.
  var gapStart = 0
  for index, span in spans:
    result.text.add text[gapStart ..< span.start]
    let start = result.text.len
    result.text.add attachmentLabel(index + 1)
    var rebuilt = span
    rebuilt.start = start
    rebuilt.stop = result.text.len
    result.attachments.add rebuilt
    gapStart = span.stop
  result.text.add text[gapStart ..^ 1]

proc releaseRemovedDrafts(ed: var LineEditor,
    before, after: seq[EditorAttachment]) =
  ## Drop live ownership only for identities absent from the candidate.
  ## pushUndo has already retained every recoverable pre-mutation value.
  if ed.attachmentStore == nil: return
  for old in before:
    var retained = false
    for current in after:
      if current.attachment.id == old.attachment.id:
        retained = true
        break
    if not retained:
      discard ed.attachmentStore.release(old.attachment.id, daoDraft)

proc removeRange*(ed: var LineEditor, a, b: int): tuple[a, b: int] =
  ## Remove a whole-unit-expanded range without pushing undo or redrawing.
  ## The caller must snapshot first and perform its own mutation notification.
  let expanded = ed.expandedAttachmentRange(a, b)
  if expanded.a == expanded.b: return expanded
  let before = ed.attachments
  let baseText = ed.line.text[0 ..< expanded.a] & ed.line.text[expanded.b ..^ 1]
  var kept: seq[EditorAttachment]
  for span in before:
    if span.stop <= expanded.a:
      kept.add span
    elif span.start >= expanded.b:
      var shifted = span
      shifted.start -= expanded.b - expanded.a
      shifted.stop -= expanded.b - expanded.a
      kept.add shifted
  let candidate = relabelSpans(baseText, kept)
  ed.line.text = candidate.text
  ed.attachments = candidate.attachments
  ed.line.position = expanded.a
  ed.selAnchor = -1
  ed.releaseRemovedDrafts(before, candidate.attachments)
  expanded

proc deleteSelection*(ed: var LineEditor) =
  ## Remove the selected range and park the cursor at its start. No-op
  ## without a selection. Does not redraw: callers fold this into their
  ## own mutation + repaint.
  if not ed.hasSelection(): return
  let (a, b) = ed.selRange()
  discard ed.removeRange(a, b)

const KillRingMax = 64
const UndoMaxEntries = 128
const UndoMaxBytes = 2 * MaxBufferBytes

proc breakChains(ed: var LineEditor) =
  ## Drop the "previous action" state that links consecutive kills
  ## (append), yank-pop, and yank-last-arg repeats. Every editor action
  ## that is not itself one of those must run this first.
  ed.killCont = false
  ed.yankCont = false
  ed.lastArgCont = false

proc killSave*(ed: var LineEditor; text: string; atFront: bool; wasAt, nowAt: int) =
  ## Add killed `text` to the kill ring, readline-style: a kill issued
  ## with the cursor at the seat the previous kill left (`wasAt ==
  ## killPt`, no command in between) extends the head entry: backward
  ## kills prepend, forward kills append, and anything else starts a
  ## fresh entry. `wasAt`/`nowAt` of -1 force a fresh entry (selection
  ## deletes, whose span has no cursor seat).
  if text.len == 0: return
  if ed.killCont and ed.killRing.len > 0 and wasAt >= 0 and wasAt == ed.killPt:
    if atFront: ed.killRing[0] = text & ed.killRing[0]
    else: ed.killRing[0].add text
  else:
    ed.killRing.addFirst text
    if ed.killRing.len > KillRingMax: ed.killRing.popLast
  ed.lastKill = ed.killRing[0]
  ed.killCont = true
  ed.killPt = nowAt

proc releaseSnapshotAttachments(ed: var LineEditor, snap: EditorSnapshot) =
  if ed.attachmentStore == nil: return
  for span in snap.attachments:
    discard ed.attachmentStore.release(span.attachment.id, daoRecoverable)

proc captureSnapshot(ed: var LineEditor): EditorSnapshot =
  ## Retain the current identities for one independent recoverable owner.
  result = EditorSnapshot(text: ed.line.text, position: ed.line.position,
    selAnchor: ed.selAnchor, attachments: ed.attachments)
  if ed.attachmentStore == nil: return
  var retained = 0
  for span in result.attachments:
    if not ed.attachmentStore.retain(span.attachment.id, daoRecoverable):
      for index in 0 ..< retained:
        discard ed.attachmentStore.release(
          result.attachments[index].attachment.id, daoRecoverable)
      raise newException(ValueError, "attachment draft is no longer available")
    inc retained

proc clearRedo(ed: var LineEditor) =
  while ed.redoStack.len > 0:
    let snap = ed.redoStack.popLast
    ed.redoBytes -= snap.text.len
    ed.releaseSnapshotAttachments(snap)
  ed.redoBytes = 0

proc trimRedo(ed: var LineEditor) =
  while ed.redoStack.len > UndoMaxEntries or
      (ed.redoBytes > UndoMaxBytes and ed.redoStack.len > 1):
    let snap = ed.redoStack.popFirst
    ed.redoBytes -= snap.text.len
    ed.releaseSnapshotAttachments(snap)

proc pushUndo*(ed: var LineEditor; typing: bool) =
  ## Snapshot text, caret, selection, and attachment identity before mutation.
  ## A new edit invalidates redo and releases that recoverable ownership.
  ed.clearRedo()
  if typing and ed.undoGroupOpen and ed.line.position == ed.undoGroupEnd:
    ed.undoGroupEnd = -1  # armed below by the mutating caller
    return
  let snap = ed.captureSnapshot()
  ed.undoStack.addLast snap
  ed.undoBytes += snap.text.len
  while ed.undoStack.len > UndoMaxEntries or
      (ed.undoBytes > UndoMaxBytes and ed.undoStack.len > 1):
    let dropped = ed.undoStack.popFirst
    ed.undoBytes -= dropped.text.len
    ed.releaseSnapshotAttachments(dropped)
  ed.undoGroupOpen = typing

proc clearRecoverable*(ed: var LineEditor) =
  ## Release every undo/redo owner. Live and separately stashed draft views
  ## retain their own references and are deliberately not touched here.
  while ed.undoStack.len > 0:
    let snap = ed.undoStack.popLast
    ed.releaseSnapshotAttachments(snap)
  ed.undoStack.clear()
  ed.undoBytes = 0
  ed.clearRedo()
  ed.undoGroupOpen = false
  ed.undoGroupEnd = -1

proc clearUndo(ed: var LineEditor) =
  ed.clearRecoverable()

proc restoreSnapshot(ed: var LineEditor, snap: EditorSnapshot) =
  ## Transfer one recoverable snapshot to the live draft owner. The caller
  ## separately captures the displaced live view for the opposite stack.
  if ed.attachmentStore != nil:
    var retained = 0
    for span in snap.attachments:
      if not ed.attachmentStore.retain(span.attachment.id, daoDraft):
        for index in 0 ..< retained:
          discard ed.attachmentStore.release(
            snap.attachments[index].attachment.id, daoDraft)
        raise newException(ValueError, "attachment draft is no longer available")
      inc retained
  let previous = ed.attachments
  ed.line.text = snap.text
  ed.line.position = snap.position
  ed.selAnchor = snap.selAnchor
  ed.attachments = snap.attachments
  if ed.attachmentStore != nil:
    for span in previous:
      discard ed.attachmentStore.release(span.attachment.id, daoDraft)
    ed.releaseSnapshotAttachments(snap)

proc undo*(ed: var LineEditor) =
  ## Restore the complete previous view and push the displaced view to redo.
  if ed.undoStack.len == 0: return
  let target = ed.undoStack.popLast
  ed.undoBytes -= target.text.len
  let current = ed.captureSnapshot()
  ed.restoreSnapshot(target)
  ed.redoStack.addLast current
  ed.redoBytes += current.text.len
  ed.trimRedo()
  ed.undoGroupOpen = false
  breakChains(ed)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc redo*(ed: var LineEditor) =
  ## Reapply the newest undone view with the same attachment identities.
  if ed.redoStack.len == 0: return
  let target = ed.redoStack.popLast
  ed.redoBytes -= target.text.len
  let current = ed.captureSnapshot()
  ed.restoreSnapshot(target)
  ed.undoStack.addLast current
  ed.undoBytes += current.text.len
  ed.undoGroupOpen = false
  breakChains(ed)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc discardLiveAttachments*(ed: var LineEditor) =
  ## Drop the live view without manufacturing text from its labels. Any
  ## independent undo/redo/history/prefill owner keeps the bytes recoverable.
  let previous = ed.attachments
  ed.attachments = @[]
  ed.releaseRemovedDrafts(previous, ed.attachments)

proc clearEditorDraft*(ed: var LineEditor) =
  ## Host reset boundary: clear text, metadata, selection, and recoverable
  ## stacks together. Submission custody transfer is a separate later task.
  ed.discardLiveAttachments()
  ed.clearEditorNotice()
  ed.line = Line(text: "", position: 0)
  ed.selAnchor = -1
  ed.clearRecoverable()
  ed.historyFlush()
  ed.releasePrefillAttachments()
  ed.isearchSavedAttachments = @[]

proc stashPrefill*(ed: var LineEditor) =
  ## Preserve the complete current draft across a readLine reset/cancel.
  ## Retention precedes replacement so failure leaves the live draft intact.
  if ed.attachmentStore != nil:
    var retained = 0
    for span in ed.attachments:
      if not ed.attachmentStore.retain(span.attachment.id, daoRecoverable):
        for index in 0 ..< retained:
          discard ed.attachmentStore.release(
            ed.attachments[index].attachment.id, daoRecoverable)
        raise newException(ValueError, "attachment draft is no longer available")
      inc retained
  ed.releasePrefillAttachments()
  ed.prefillText = ed.line.text
  ed.prefillAttachments = ed.attachments
  ed.prefillCursor = ed.line.position
  if ed.attachmentStore != nil:
    for span in ed.prefillAttachments:
      discard ed.attachmentStore.release(span.attachment.id, daoDraft)
  ed.attachments = @[]
  ed.line = Line(text: "", position: 0)
  ed.selAnchor = -1

proc releasePrefillAttachments*(ed: var LineEditor) =
  if ed.attachmentStore == nil:
    ed.prefillAttachments = @[]
    return
  for span in ed.prefillAttachments:
    discard ed.attachmentStore.release(span.attachment.id, daoRecoverable)
  ed.prefillAttachments = @[]

proc revertLine*(ed: var LineEditor) =
  ## Reset the current view to its pristine state (Emacs M-r): the
  ## history entry as recorded (pending edits to it are discarded), or
  ## an empty draft at the fresh prompt. The view's undo history goes
  ## with it.
  breakChains(ed)
  ed.releaseViewAttachments(ed.history.cursor)
  if ed.history.cursor >= 0:
    ed.history.drafts.del(ed.history.cursor)
    ed.history.cursorPos.del(ed.history.cursor)
    ed.discardLiveAttachments()
    ed.line.text = ed.history.entries[ed.history.cursor]
  else:
    ed.discardLiveAttachments()
    ed.line.text = ""
  ed.line.position = ed.line.text.len
  ed.selAnchor = -1
  clearUndo(ed)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc leftPosition*(ed: LineEditor, position: int): int =
  ## One rune left, or the start of an attachment when crossing its stop.
  if position <= 0: return 0
  let index = ed.attachmentSpanAt(position)
  if index >= 0: return ed.attachments[index].start
  if ed.line.text[position - 1] == '\n': position - 1
  else: runeStartBefore(ed.line.text, position)

proc rightPosition*(ed: LineEditor, position: int): int =
  ## One rune right, or the stop of an attachment when crossing its start.
  if position >= ed.line.text.len: return ed.line.text.len
  let index = ed.attachmentSpanAt(position, includeStart = true)
  if index >= 0: return ed.attachments[index].stop
  if ed.line.text[position] == '\n': position + 1
  else: position + runeLenSafe(ed.line.text, position)

proc nearestAttachmentBoundary*(ed: LineEditor, position: int): int =
  ## Vertical motion and search can compute an interior byte in a wrapped
  ## label. Collapse that target to its nearest indivisible-unit seat.
  result = clamp(position, 0, ed.line.text.len)
  for span in ed.attachments:
    if result > span.start and result < span.stop:
      return if result - span.start <= span.stop - result: span.start else: span.stop

proc back*(ed: var LineEditor, n = 1) =
  ## Step left by runes/newlines and whole attachments.
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  for _ in 0 ..< n:
    let target = ed.leftPosition(ed.line.position)
    if target == ed.line.position: break
    ed.line.position = target
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc forward*(ed: var LineEditor, n = 1) =
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  for _ in 0 ..< n:
    let target = ed.rightPosition(ed.line.position)
    if target == ed.line.position: break
    ed.line.position = target
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc deletePrevious*(ed: var LineEditor) =
  breakChains(ed)
  if ed.hasSelection():
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  if ed.line.position <= 0: return
  pushUndo(ed, typing = false)
  let start = ed.leftPosition(ed.line.position)
  discard ed.removeRange(start, ed.line.position)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteNext*(ed: var LineEditor) =
  breakChains(ed)
  if ed.hasSelection():
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  if ed.line.position >= ed.line.text.len: return
  pushUndo(ed, typing = false)
  let stop = ed.rightPosition(ed.line.position)
  discard ed.removeRange(ed.line.position, stop)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc runeBoundaryAtOrBefore(s: string; n: int): int =
  ## Largest offset ``<= n`` that does not split a UTF-8 rune of ``s``.
  result = min(n, s.len)
  while result > 0 and result < s.len and
      (byte(s[result]) and 0xC0'u8) == 0x80'u8:
    dec result

proc capNotice(ed: var LineEditor) =
  if ed.write != nil: ed.write "\a"

proc replaceCandidate*(ed: var LineEditor, a, b: int, inserted: string,
    insertedAttachment: DraftAttachment = DraftAttachment()):
    tuple[text: string, position: int, attachments: seq[EditorAttachment]] =
  ## Build one complete replacement without changing live state. Any range
  ## intersecting an attachment expands to its full span; a new attachment
  ## participates in positional relabeling exactly like an existing one.
  var insertAt = clamp(a, 0, ed.line.text.len)
  var removeStop = clamp(b, insertAt, ed.line.text.len)
  if insertAt == removeStop:
    for span in ed.attachments:
      if insertAt > span.start and insertAt < span.stop:
        insertAt = span.start
        removeStop = span.stop
        break
  let expanded = ed.expandedAttachmentRange(insertAt, removeStop)
  insertAt = expanded.a
  removeStop = expanded.b
  let hasAttachment = insertedAttachment.id != AttachmentId(0)
  let placeholder = if hasAttachment: attachmentLabel(1) else: inserted
  let baseText = ed.line.text[0 ..< insertAt] & placeholder &
    ed.line.text[removeStop ..^ 1]
  var spans: seq[EditorAttachment]
  for span in ed.attachments:
    if span.stop <= insertAt:
      spans.add span
    elif span.start >= removeStop:
      var shifted = span
      shifted.start -= removeStop - insertAt - placeholder.len
      shifted.stop -= removeStop - insertAt - placeholder.len
      spans.add shifted
  if hasAttachment:
    spans.add EditorAttachment(attachment: insertedAttachment,
      start: insertAt, stop: insertAt + placeholder.len)
  spans.sort(proc(a, b: EditorAttachment): int = cmp(a.start, b.start))
  let candidate = relabelSpans(baseText, spans)
  var position = insertAt + placeholder.len
  if hasAttachment:
    for span in candidate.attachments:
      if span.attachment.id == insertedAttachment.id:
        position = span.stop
        break
  (candidate.text, position, candidate.attachments)

proc commitCandidate*(ed: var LineEditor,
    candidate: tuple[text: string, position: int,
      attachments: seq[EditorAttachment]]) =
  let previous = ed.attachments
  ed.line.text = candidate.text
  ed.line.position = candidate.position
  ed.selAnchor = -1
  ed.attachments = candidate.attachments
  ed.releaseRemovedDrafts(previous, candidate.attachments)

proc insertAttachment*(ed: var LineEditor, value: DraftAttachment): bool =
  ## Insert one captured value and its derived label as one editor unit.
  ## Capture happens before this mutation. Success takes the capture's
  ## existing draft ownership; failure leaves both draft and store intact.
  if not ed.attachmentsEnabled or ed.hidechars or ed.wizardMode or
      ed.attachmentStore == nil or value.id == AttachmentId(0) or
      value.state != dasLive:
    return false
  let stored = ed.attachmentStore.snapshot(value.id)
  if not stored.found or stored.attachment.state != dasLive:
    return false
  for attachment in ed.attachments:
    if attachment.attachment.id == value.id: return false
  let capturedValue = stored.attachment
  var a = ed.line.position
  var b = a
  if ed.hasSelection():
    let (selA, selB) = ed.selRange()
    a = selA
    b = selB
  let candidate = ed.replaceCandidate(a, b, "", capturedValue)
  if candidate.text.len > MaxBufferBytes:
    capNotice(ed)
    return false
  breakChains(ed)
  pushUndo(ed, typing = false)
  ed.commitCandidate(candidate)
  ed.undoGroupOpen = false
  callHook(ed.onMutate, ed)
  fullRedraw(ed)
  true

proc insertText*(ed: var LineEditor, s: string) =
  ## Insert ``s`` at the current position. Replace mode overwrites runes
  ## within the current logical line; newlines in ``s`` always insert.
  ## The insert is capped at ``MaxBufferBytes``: what does not fit is cut
  ## at a rune boundary and the terminal is belled, so a runaway paste
  ## lands whole up to the cap instead of growing the buffer forever.
  breakChains(ed)
  if s.len == 0: return
  var s = s
  let room = MaxBufferBytes - ed.line.text.len
  if room <= 0:
    capNotice(ed)
    return
  if s.len > room:
    s.setLen runeBoundaryAtOrBefore(s, room)
    capNotice(ed)
  pushUndo(ed, typing = s.runeLen == 1)
  var insertAt = ed.line.position
  var removeStop = insertAt
  if ed.hasSelection():
    let (a, b) = ed.selRange()
    insertAt = a
    removeStop = b
  elif ed.mode == mdReplace and not s.contains('\n'):
    # Replace whole runes (and whole attachments) up to the input length.
    var p = insertAt
    var i = 0
    while i < s.len and p < ed.line.text.len and ed.line.text[p] != '\n':
      p = ed.rightPosition(p)
      i += runeLenSafe(s, i)
    removeStop = p
  let candidate = ed.replaceCandidate(insertAt, removeStop, s)
  if candidate.text.len > MaxBufferBytes:
    capNotice(ed)
    return
  ed.commitCandidate(candidate)
  ed.undoGroupEnd = ed.line.position
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc printChar*(ed: var LineEditor, c: int) =
  ed.insertText($c.chr)

proc insertNewline*(ed: var LineEditor) =
  ed.insertText("\n")

proc changeLine*(ed: var LineEditor, s: string) =
  ## Replace the entire buffer (history recall, prefill, external
  ## editor). Same hard cap as typing: oversized content is cut at a
  ## rune boundary and belled rather than loaded unchecked.
  breakChains(ed)
  pushUndo(ed, typing = false)
  ed.selAnchor = -1
  var s = s
  if s.len > MaxBufferBytes:
    s.setLen runeBoundaryAtOrBefore(s, MaxBufferBytes)
    capNotice(ed)
  let previous = ed.attachments
  ed.line.text = s
  ed.line.position = s.len
  ed.attachments = @[]
  ed.releaseRemovedDrafts(previous, ed.attachments)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc clearLine*(ed: var LineEditor) =
  ## Empty the buffer.
  ed.selAnchor = -1
  ed.changeLine("")

proc goToStart*(ed: var LineEditor) =
  ## Move to the start of the current logical line.
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  var p = ed.line.position
  while p > 0 and ed.line.text[p - 1] != '\n':
    dec p
  ed.line.position = p
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc goToEnd*(ed: var LineEditor) =
  ## Move to the end of the current logical line.
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  var p = ed.line.position
  while p < ed.line.text.len and ed.line.text[p] != '\n':
    inc p
  ed.line.position = p
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc goToBufferStart*(ed: var LineEditor) =
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  ed.line.position = 0
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc goToBufferEnd*(ed: var LineEditor) =
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  ed.line.position = ed.line.text.len
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc isWordChar(b: char): bool {.inline.} =
  b != ' ' and b != '\t' and b != '\n'

proc wordLeftPosition*(ed: LineEditor, position: int): int =
  var p = clamp(position, 0, ed.line.text.len)
  if ed.attachments.len == 0:
    while p > 0 and not isWordChar(ed.line.text[p - 1]): dec p
    while p > 0 and isWordChar(ed.line.text[p - 1]): dec p
    return p
  # Attachments are non-whitespace word tokens. Skip separators, then one
  # plain word or one complete attachment, without entering label bytes.
  while p > 0:
    let previous = ed.leftPosition(p)
    let at = ed.attachmentSpanAt(p)
    if at >= 0: return ed.attachments[at].start
    if isWordChar(ed.line.text[previous]): break
    p = previous
  while p > 0:
    let previous = ed.leftPosition(p)
    let at = ed.attachmentSpanAt(previous, includeStart = true)
    if at >= 0: return ed.attachments[at].start
    if not isWordChar(ed.line.text[previous]): break
    p = previous
  p

proc wordRightPosition*(ed: LineEditor, position: int): int =
  var p = clamp(position, 0, ed.line.text.len)
  let n = ed.line.text.len
  if ed.attachments.len == 0:
    while p < n and isWordChar(ed.line.text[p]): inc p
    while p < n and not isWordChar(ed.line.text[p]): inc p
    return p
  # Consume the current plain word or attachment, then stop at the next
  # word/attachment start. An attachment is never entered byte-by-byte.
  let current = ed.attachmentSpanAt(p, includeStart = true)
  if current >= 0:
    p = ed.attachments[current].stop
  else:
    while p < n and isWordChar(ed.line.text[p]):
      p = ed.rightPosition(p)
  while p < n:
    if ed.attachmentSpanAt(p, includeStart = true) >= 0 or
        isWordChar(ed.line.text[p]):
      break
    p = ed.rightPosition(p)
  p

proc deleteWordRightPosition(ed: LineEditor, position: int): int =
  ## readline's forward kill skips leading separators, then deletes one
  ## plain word or one complete attachment (unlike word-right motion).
  var p = clamp(position, 0, ed.line.text.len)
  let n = ed.line.text.len
  while p < n:
    if ed.attachmentSpanAt(p, includeStart = true) >= 0 or
        isWordChar(ed.line.text[p]):
      break
    p = ed.rightPosition(p)
  while p < n:
    let at = ed.attachmentSpanAt(p, includeStart = true)
    if at >= 0: return ed.attachments[at].stop
    if not isWordChar(ed.line.text[p]): break
    p = ed.rightPosition(p)
  p

proc wordLeft*(ed: var LineEditor) =
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  ed.line.position = ed.wordLeftPosition(ed.line.position)
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc wordRight*(ed: var LineEditor) =
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  ed.line.position = ed.wordRightPosition(ed.line.position)
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc deleteWordLeft*(ed: var LineEditor) =
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, true, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let stop = ed.line.position
  let p = ed.wordLeftPosition(stop)
  if p == stop: return
  let expanded = ed.expandedAttachmentRange(p, stop)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], true, stop, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  ed.line.position = expanded.a
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteToBoundaryLeft*(ed: var LineEditor) =
  ## Delete back to the most recent non-alphanumeric boundary. Like
  ## readline's ``backward-kill-word``: first skip any non-word chars
  ## (``/``, ``.``, etc.) immediately to the left, then delete the
  ## alphanumeric run. This peels one path segment per press
  ## (``/usr/local/bin`` -> ``/usr/local/`` -> ``/usr/``) instead of
  ## stalling when the cursor lands right after a delimiter.
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, true, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  var p = ed.line.position
  let stop = ed.line.position
  if ed.attachmentSpanAt(p) >= 0:
    p = ed.leftPosition(p)
  else:
    while p > 0:
      let previous = ed.leftPosition(p)
      if ed.attachmentSpanAt(previous, includeStart = true) >= 0:
        p = previous
        break
      let c = ed.line.text[previous]
      if c.isAlphanumeric or c == '_': break
      p = previous
    while p > 0:
      let previous = ed.leftPosition(p)
      if ed.attachmentSpanAt(previous, includeStart = true) >= 0:
        p = previous
        break
      let c = ed.line.text[previous]
      if not (c.isAlphanumeric or c == '_'): break
      p = previous
  if p == stop: return
  let expanded = ed.expandedAttachmentRange(p, stop)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], true, stop, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  ed.line.position = expanded.a
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc visualUp*(ed: var LineEditor) =
  ## Move up by one visual row, preserving the visual column as best as
  ## possible. If already on the top visual row of the buffer, fall back
  ## to ``historyPrevious`` (Emacs convention).
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  let target = verticalTarget(ed.line.text, oldPos, ed.promptW,
                              ed.contPromptW, max(2, ed.width), -1)
  if target < 0:
    return  # caller decides whether to invoke history
  ed.line.position = ed.nearestAttachmentBoundary(target)
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

proc visualDown*(ed: var LineEditor) =
  breakChains(ed)
  let hadSel = ed.hasSelection()
  let oldPos = ed.line.position
  ed.clearSelection()
  let target = verticalTarget(ed.line.text, oldPos, ed.promptW,
                              ed.contPromptW, max(2, ed.width), 1)
  if target < 0: return
  ed.line.position = ed.nearestAttachmentBoundary(target)
  if not moveOnlyRedraw(ed, oldPos, hadSel): fullRedraw(ed)

# ---------- Selection ops ----------

template selectMotion(ed: LineEditor, body: untyped): untyped =
  ## Run a cursor motion as a selection extension: the first press
  ## anchors at the current cursor, every motion then moves the cursor
  ## and keeps the anchor put. A motion that lands back on the anchor
  ## drops the selection (a zero-width selection is no selection).
  breakChains(ed)
  if ed.selAnchor < 0: ed.selAnchor = ed.line.position
  body
  if ed.selAnchor == ed.line.position: ed.selAnchor = -1
  fullRedraw(ed)

proc selectLeft*(ed: var LineEditor) =
  selectMotion(ed):
    ed.line.position = ed.leftPosition(ed.line.position)

proc selectRight*(ed: var LineEditor) =
  selectMotion(ed):
    ed.line.position = ed.rightPosition(ed.line.position)

proc selectWordLeft*(ed: var LineEditor) =
  selectMotion(ed):
    ed.line.position = ed.wordLeftPosition(ed.line.position)

proc selectWordRight*(ed: var LineEditor) =
  selectMotion(ed):
    ed.line.position = ed.wordRightPosition(ed.line.position)

proc selectHome*(ed: var LineEditor) =
  selectMotion(ed):
    var p = ed.line.position
    while p > 0 and ed.line.text[p - 1] != '\n':
      dec p
    ed.line.position = p

proc selectEnd*(ed: var LineEditor) =
  selectMotion(ed):
    var p = ed.line.position
    while p < ed.line.text.len and ed.line.text[p] != '\n':
      inc p
    ed.line.position = p

proc selectUp*(ed: var LineEditor) =
  ## Extend the selection one visual row up (no history fall-through:
  ## a selection gesture never recalls history).
  if ed.selAnchor < 0: ed.selAnchor = ed.line.position
  let target = verticalTarget(ed.line.text, ed.line.position, ed.promptW,
                              ed.contPromptW, max(2, ed.width), -1)
  if target >= 0:
    ed.line.position = ed.nearestAttachmentBoundary(target)
  if ed.selAnchor == ed.line.position: ed.selAnchor = -1
  fullRedraw(ed)

proc selectDown*(ed: var LineEditor) =
  if ed.selAnchor < 0: ed.selAnchor = ed.line.position
  let target = verticalTarget(ed.line.text, ed.line.position, ed.promptW,
                              ed.contPromptW, max(2, ed.width), 1)
  if target >= 0:
    ed.line.position = ed.nearestAttachmentBoundary(target)
  if ed.selAnchor == ed.line.position: ed.selAnchor = -1
  fullRedraw(ed)

proc selectAll*(ed: var LineEditor) =
  if ed.line.text.len == 0: return
  ed.selAnchor = 0
  ed.line.position = ed.line.text.len
  fullRedraw(ed)

proc selectBufferStart*(ed: var LineEditor) =
  if ed.selAnchor < 0: ed.selAnchor = ed.line.position
  ed.line.position = 0
  if ed.selAnchor == ed.line.position: ed.selAnchor = -1
  fullRedraw(ed)

proc selectBufferEnd*(ed: var LineEditor) =
  if ed.selAnchor < 0: ed.selAnchor = ed.line.position
  ed.line.position = ed.line.text.len
  if ed.selAnchor == ed.line.position: ed.selAnchor = -1
  fullRedraw(ed)

proc copySelection*(ed: var LineEditor) =
  ## Copy the selection to the kill ring and the system clipboard.
  ## Keeps the selection and the cursor: copy is non-destructive, and
  ## unlike a kill it does not arm the consecutive-kill append rule.
  if not ed.hasSelection(): return
  let sel = ed.selectionText()
  if sel.len > 0:
    ed.killRing.addFirst sel
    if ed.killRing.len > KillRingMax: ed.killRing.popLast
    ed.lastKill = sel
  breakChains(ed)
  if ed.clipboardWrite != nil:
    ed.clipboardWrite(sel)
  else:
    ed.write clipboard.clipboardWriteOsc52(sel)

proc cutSelection*(ed: var LineEditor) =
  if not ed.hasSelection(): return
  let sel = ed.selectionText()
  pushUndo(ed, typing = false)
  killSave(ed, sel, true, -1, -1)
  if ed.clipboardWrite != nil:
    ed.clipboardWrite(sel)
  else:
    ed.write clipboard.clipboardWriteOsc52(sel)
  ed.deleteSelection()
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc nativeClipboardBackend*(): clipboard.ClipboardBackend =
  ## Select one platform backend for each acquisition. WSL uses its interop
  ## selector only when Windows interoperability is actually present; an
  ## ordinary Linux host must not probe a nonexistent powershell.exe first.
  when defined(windows):
    clipboard.nativeWindowsClipboardBackend()
  elif defined(macosx):
    clipboard.nativeMacOsClipboardBackend()
  elif defined(linux):
    if dirExists("/run/WSL") or fileExists("/proc/sys/fs/binfmt_misc/WSLInterop"):
      clipboard.nativeWslClipboardBackend()
    else:
      clipboard.nativeLinuxClipboardBackend()
  else:
    nil

proc sensitiveInput(ed: LineEditor): bool =
  ## Hidden, modal, and dynamically masked fields share the conversation
  ## editor but are not image-attachment contexts.
  ed.hidechars or ed.wizardMode or
    (ed.maskWhen != nil and ed.maskWhen(ed.line.text))

proc attachmentsAllowed(ed: LineEditor): bool =
  ## Conversation prompts opt in explicitly; sensitive fields never capture.
  ed.attachmentsEnabled and ed.attachmentStore != nil and
    not ed.sensitiveInput()

proc insertHiddenText(ed: var LineEditor, text: string) =
  ## Hidden input keeps its direct-write path so pasted secrets never reach
  ## the cleartext renderer. Keep complete UTF-8 runes, drop controls, and
  ## normalize pasted line endings exactly as the bracketed-paste path does.
  var clean = newStringOfCap(text.len)
  var prev = '\0'
  for ch in text:
    if ch == '\r':
      if prev != '\n': clean.add '\n'
    elif ch == '\n':
      if prev != '\r': clean.add '\n'
    else:
      clean.add ch
    prev = ch
  var stars = 0
  var i = 0
  while i < clean.len:
    var n = runeLenSafe(clean, i)
    if i + n > clean.len:
      # A malformed/truncated clipboard sequence is not a printable rune.
      # Drop its lead byte and let the next byte be considered independently.
      inc i
      continue
    if n > 1:
      for j in 1 ..< n:
        if (byte(clean[i + j]) and 0xC0) != 0x80:
          n = 1
          break
    if n == 1 and byte(clean[i]) >= 0x80:
      inc i
      continue
    let rune = clean[i ..< i + n]
    let codepoint = clean.runeAt(i).int
    if codepoint < 32 or (codepoint >= 0x7F and codepoint <= 0x9F) or
        codepoint == 0xA0 or codepoint == 0xFEFF:
      i += n
      continue
    if ed.line.text.len + n > MaxBufferBytes: break
    ed.line.text.add rune
    ed.line.position = ed.line.text.len
    inc stars
    i += n
  if stars > 0:
    ed.write repeat('*', stars)

proc clipboardNotice(outcome: clipboard.ClipboardOutcome): string =
  ## Brief status for a paste that attached nothing. Backend detail stays
  ## short and display-safe: never a command line or a raw helper message.
  case outcome.kind
  of ckEmpty: "clipboard is empty"
  of ckFailure:
    case outcome.failure.kind
    of cfUnavailable: "clipboard is unavailable (no helper or display)"
    of cfTimeout: "clipboard read timed out"
    of cfMalformed: "clipboard holds a malformed value"
    of cfRejected: "clipboard read was refused"
  else: ""

proc captureNotice(capture: AttachmentCaptureResult;
                   fallback = "image not attached"): string =
  if capture.message.len > 0:
    fallback & ": " & capture.message
  else:
    fallback

proc pasteClipboard*(ed: var LineEditor) =
  ## Acquire and capture outside the mutation lock, then perform one editor
  ## insertion. Empty/failed reads and failed captures insert nothing: cached
  ## clipboard, lower-priority text, and kill-ring contents are not fallbacks.
  var outcome: clipboard.ClipboardOutcome
  var capture: AttachmentCaptureResult
  var hasCapture = false
  # Snapshot the callback/store/context before yielding the mutation lock and
  # recheck context before insertion so a modal transition cannot insert an
  # image into a sensitive prompt or a different editor generation.
  let allowAttachments = ed.attachmentsAllowed()
  let backend = ed.clipboardBackend
  let legacyReader = ed.clipboardRead
  let store = ed.attachmentStore
  withMutateUnlocked(ed):
    if backend != nil:
      outcome = clipboard.acquireClipboard(backend)
    elif legacyReader != nil:
      outcome = clipboard.ClipboardOutcome(kind: ckText, text: legacyReader())
    else:
      outcome = clipboard.acquireClipboard(nativeClipboardBackend())
    if allowAttachments:
      case outcome.kind
      of ckImage:
        capture = store.captureImage(outcome.image.data, "clipboard")
        hasCapture = capture.ok
      of ckImageFile:
        capture = store.captureImageFile(outcome.file.path)
        hasCapture = capture.ok
      else:
        discard
  if allowAttachments and outcome.kind in {ckImage, ckImageFile}:
    if hasCapture and ed.attachmentsAllowed() and ed.attachmentStore == store:
      if not ed.insertAttachment(capture.attachment):
        discard store.cancel(capture.attachment.id)
        ed.showEditorNotice("image not attached")
    elif hasCapture:
      discard store.cancel(capture.attachment.id)
      ed.showEditorNotice("image not attached")
    else:
      ed.showEditorNotice(captureNotice(capture))
    return
  if outcome.kind == ckText:
    if ed.hidechars:
      ed.insertHiddenText(outcome.text)
    else:
      # Visible wizard and dynamically masked fields still accept ordinary
      # text; only image capture is forbidden there. The normal painter keeps
      # dynamic masks, while wizardMode alone does not hide ordinary text.
      ed.insertText(outcome.text)
    return
  if outcome.kind in {ckImage, ckImageFile}:
    # Attachments are unavailable here (sensitive or modal input): the image
    # is not attached and nothing is inserted, but the user is told why
    # instead of getting a silent no-op.
    ed.showEditorNotice("images are not attached in this prompt")
    return
  ed.showEditorNotice(clipboardNotice(outcome))

proc pasteText*(ed: var LineEditor, s: string) =
  ## Insert `s` at the cursor, replacing any selection (the clipboard
  ## path; `yank` routes through here too).
  if s.len == 0: return
  breakChains(ed)
  ed.insertText(s)

proc insertBracketedText(ed: var LineEditor, payload: string) =
  ## Preserve the established paste contract: only line endings normalize.
  ## The payload itself has already survived path recognition unchanged.
  if ed.hidechars:
    ed.insertHiddenText(payload)
    return
  var clean = newStringOfCap(payload.len)
  var prev = '\0'
  for ch in payload:
    if ch == '\r':
      if prev != '\n': clean.add '\n'
    elif ch == '\n':
      if prev != '\r': clean.add '\n'
    else:
      clean.add ch
    prev = ch
  ed.pasteText(clean)

proc pasteBracketedPayload*(ed: var LineEditor, payload: string) =
  ## Recognize one local image path before ordinary text insertion. Files
  ## that are missing, unreadable, or not supported images retain their exact
  ## original payload. This path never consults the system clipboard.
  if payload.len == 0: return
  var capture: AttachmentCaptureResult
  var hasCapture = false
  let allowAttachments = ed.attachmentsAllowed()
  let store = ed.attachmentStore
  let probe = ed.pastedPathProbe
  if allowAttachments:
    var recognized: PastedPathResult
    withMutateUnlocked(ed):
      recognized = if probe == nil: recognizePastedPath(payload)
                   else: recognizePastedPath(payload, probe)
      if recognized.kind == pprLocalFile:
        capture = store.captureImageFile(recognized.path)
        hasCapture = capture.ok
    if recognized.kind == pprLocalFile:
      if hasCapture and ed.attachmentsAllowed() and ed.attachmentStore == store:
        if not ed.insertAttachment(capture.attachment):
          discard store.cancel(capture.attachment.id)
          ed.insertBracketedText(payload)
      elif hasCapture:
        discard store.cancel(capture.attachment.id)
        ed.insertBracketedText(payload)
        ed.showEditorNotice("image not attached")
      else:
        ed.insertBracketedText(payload)
        ed.showEditorNotice(captureNotice(capture,
          "image file not attached"))
      return
  ed.insertBracketedText(payload)

proc yank*(ed: var LineEditor) =
  ## Insert the most recent kill-ring entry at the cursor (Emacs C-y);
  ## yank-pop (M-y) cycles older entries right after it.
  if ed.killRing.len == 0: return
  let start = ed.line.position
  ed.insertText(ed.killRing[0])
  ed.killCont = false
  ed.lastArgCont = false
  ed.yankCont = true
  ed.yankRingIdx = 0
  ed.yankStart = start
  ed.yankEnd = ed.line.position

proc yankPop*(ed: var LineEditor) =
  ## Replace the just-yanked span with the next older kill-ring entry
  ## (Emacs M-y). Valid only immediately after a yank or yank-pop.
  if not ed.yankCont or ed.killRing.len == 0: return
  pushUndo(ed, typing = false)
  ed.yankRingIdx = (ed.yankRingIdx + 1) mod ed.killRing.len
  let entry = ed.killRing[ed.yankRingIdx]
  let candidate = ed.replaceCandidate(ed.yankStart, ed.yankEnd, entry)
  ed.commitCandidate(candidate)
  ed.yankStart = candidate.position - entry.len
  ed.yankEnd = candidate.position
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc yankLastArg*(ed: var LineEditor) =
  ## Insert the last word of the previous history entry; repeated
  ## presses walk to older entries (Emacs M-.). Multi-line entries give
  ## the last word of their last non-empty line.
  if ed.history.entries.len == 0: return
  if not ed.lastArgCont:
    let refIdx =
      if ed.history.cursor == -1: ed.history.entries.len - 1
      else: ed.history.cursor - 1
    if refIdx < 0: return
    ed.lastArgIdx = refIdx
  else:
    if ed.lastArgIdx <= 0: return
    dec ed.lastArgIdx
  var lastLine = ""
  for ln in ed.history.entries[ed.lastArgIdx].split('\n'):
    if ln.strip.len > 0: lastLine = ln
  let fields = strutils.splitWhitespace(lastLine)
  if fields.len == 0: return
  let word = fields[^1]
  pushUndo(ed, typing = false)
  let a = if ed.lastArgCont and ed.lastArgStart >= 0: ed.lastArgStart
          else: ed.line.position
  let b = if ed.lastArgCont and ed.lastArgStart >= 0: ed.lastArgEnd else: a
  let candidate = ed.replaceCandidate(a, b, word)
  ed.commitCandidate(candidate)
  ed.lastArgStart = candidate.position - word.len
  ed.lastArgEnd = candidate.position
  ed.lastArgCont = true
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteWordRight*(ed: var LineEditor) =
  ## Delete the word (and trailing spaces) right of the cursor, saving
  ## it to the kill ring.
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, false, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let start = ed.line.position
  let p = ed.deleteWordRightPosition(start)
  if p == start: return
  let expanded = ed.expandedAttachmentRange(start, p)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], false, start, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  ed.line.position = expanded.a
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteToBoundaryRight*(ed: var LineEditor) =
  ## Delete forward to the next non-alphanumeric boundary: the forward
  ## twin of `deleteToBoundaryLeft`, peeling one path segment per press.
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, false, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let start = ed.line.position
  var p = start
  let n = ed.line.text.len
  if ed.attachmentSpanAt(p, includeStart = true) >= 0:
    p = ed.rightPosition(p)
  else:
    while p < n:
      if ed.attachmentSpanAt(p, includeStart = true) >= 0: break
      let c = ed.line.text[p]
      if c.isAlphanumeric or c == '_': break
      p = ed.rightPosition(p)
    while p < n:
      if ed.attachmentSpanAt(p, includeStart = true) >= 0: break
      let c = ed.line.text[p]
      if not (c.isAlphanumeric or c == '_'): break
      p = ed.rightPosition(p)
  if p == start: return
  let expanded = ed.expandedAttachmentRange(start, p)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], false, start, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  ed.line.position = expanded.a
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteToEol*(ed: var LineEditor) =
  ## Delete from the cursor to the end of the current logical line,
  ## saving it to the kill ring.
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, false, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let wasAt = ed.line.position
  var p = ed.line.position
  while p < ed.line.text.len and ed.line.text[p] != '\n':
    inc p
  if p == wasAt: return
  let expanded = ed.expandedAttachmentRange(wasAt, p)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], false, wasAt, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc deleteToBol*(ed: var LineEditor) =
  ## Delete from the start of the current logical line to the cursor,
  ## saving it to the kill ring.
  if ed.hasSelection():
    let sel = ed.selectionText()
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    killSave(ed, sel, true, -1, -1)
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let wasAt = ed.line.position
  var p = ed.line.position
  while p > 0 and ed.line.text[p - 1] != '\n':
    dec p
  if p == wasAt: return
  let expanded = ed.expandedAttachmentRange(p, wasAt)
  pushUndo(ed, typing = false)
  killSave(ed, ed.line.text[expanded.a ..< expanded.b], true, wasAt, expanded.a)
  discard ed.removeRange(expanded.a, expanded.b)
  ed.line.position = expanded.a
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc transposeChars*(ed: var LineEditor) =
  ## Swap the rune before the cursor with the one under it (Emacs C-t).
  ## At end of line swaps the last two runes before the cursor.
  breakChains(ed)
  if ed.hasSelection():
    pushUndo(ed, typing = false)
    ed.deleteSelection()
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let n = ed.line.text.len
  if ed.line.position == 0: return
  # Rune boundaries around the cursor: `left` is the rune before it,
  # `right` the rune at it. At end of buffer the swap is the last two
  # runes before the cursor (Emacs behavior).
  var rightStart = ed.line.position
  if rightStart >= n:
    rightStart = runeStartBefore(ed.line.text, rightStart)
    if rightStart <= 0: return
  var leftStart = runeStartBefore(ed.line.text, rightStart)
  if leftStart == rightStart: return
  # Transposition never splits or reorders an attachment.
  if ed.attachmentSpanAt(rightStart, includeStart = true) >= 0 or
      ed.attachmentSpanAt(leftStart, includeStart = true) >= 0:
    return
  pushUndo(ed, typing = false)
  let leftLen = rightStart - leftStart
  let rightLen = min(runeLenSafe(ed.line.text, rightStart), n - rightStart)
  let swapped = ed.line.text[rightStart ..< rightStart + rightLen] &
    ed.line.text[leftStart ..< leftStart + leftLen]
  let candidate = ed.replaceCandidate(leftStart, rightStart + rightLen, swapped)
  ed.commitCandidate(candidate)
  ed.line.position = min(rightStart + rightLen, ed.line.text.len)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc wordSpansAround(ed: LineEditor; p: int): tuple[a1, b1, a2, b2: int] =
  ## Byte spans of the word before and after `p` (runes grouped by
  ## `isWordChar`); a missing word collapses to a zero span at its side.
  result = (p, p, p, p)
  var b1 = p
  while b1 > 0 and not isWordChar(ed.line.text[b1 - 1]): dec b1
  var a1 = b1
  while a1 > 0 and isWordChar(ed.line.text[a1 - 1]): dec a1
  var a2 = p
  let n = ed.line.text.len
  while a2 < n and not isWordChar(ed.line.text[a2]): inc a2
  var b2 = a2
  while b2 < n and isWordChar(ed.line.text[b2]): inc b2
  result = (a1, b1, a2, b2)

proc transposeWords*(ed: var LineEditor) =
  ## Drag plain-text words; attachment-containing transpositions are inert.
  breakChains(ed)
  if ed.attachments.len > 0: return
  if ed.hasSelection():
    ed.deleteSelection()
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  var (a1, b1, a2, b2) = wordSpansAround(ed, ed.line.position)
  if b1 == a1 and b2 == a2: return   # no words on either side
  if b1 == a1:
    # no word before the cursor: use the word ending at the gap start
    var p = a2
    while p > 0 and not isWordChar(ed.line.text[p - 1]): dec p
    b1 = p
    while p > 0 and isWordChar(ed.line.text[p - 1]): dec p
    a1 = p
  if b2 == a2:
    # no word after the cursor: transpose the two words before it
    var p = a1
    while p > 0 and not isWordChar(ed.line.text[p - 1]): dec p
    var b0 = p
    while p > 0 and isWordChar(ed.line.text[p - 1]): dec p
    if p == b0: return
    b2 = b1
    a2 = a1
    b1 = b0
    a1 = p
  if a1 == b1 or a2 == b2: return
  pushUndo(ed, typing = false)
  let w1 = ed.line.text[a1 ..< b1]
  let w2 = ed.line.text[a2 ..< b2]
  ed.line.text = ed.line.text[0 ..< a1] & w2 &
                 ed.line.text[b1 ..< a2] & w1 &
                 ed.line.text[b2 .. ^1]
  ed.line.position = b2
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc caseWord*(ed: var LineEditor; mode: char) =
  ## Re-case plain text; labels are display metadata, not editable words.
  breakChains(ed)
  if ed.attachments.len > 0: return
  if ed.hasSelection():
    ed.deleteSelection()
    callHook(ed.onMutate, ed)
    fullRedraw(ed)
    return
  let n = ed.line.text.len
  var a = ed.line.position
  while a < n and not isWordChar(ed.line.text[a]): inc a
  var b = a
  while b < n and isWordChar(ed.line.text[b]): inc b
  if a == b: return
  pushUndo(ed, typing = false)
  var acc = ""
  var i = a
  var first = true
  while i < b:
    var r: Rune
    fastRuneAt(ed.line.text, i, r)
    let mapped =
      if mode == 'u': toUpper(r)
      elif mode == 'l': toLower(r)
      elif first: toUpper(r)
      else: toLower(r)
    acc.add $mapped
    first = false
  ed.line.text = ed.line.text[0 ..< a] & acc & ed.line.text[b .. ^1]
  ed.line.position = b
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc setMark*(ed: var LineEditor) =
  ## Drop the emacs mark at the cursor (C-@ / M-SPC). Unlike a
  ## selection anchor the mark survives plain cursor motion;
  ## exchange-point-and-mark selects back to it.
  breakChains(ed)
  ed.markPos = ed.nearestAttachmentBoundary(ed.line.position)
  fullRedraw(ed)

proc exchangePointAndMark*(ed: var LineEditor) =
  ## Swap the cursor with the mark and select the region between them
  ## (Emacs C-x C-x, bound to `CtrlX>x`). A second press swaps back, so
  ## the key pairs with `set-mark` the way readline's C-x C-x does.
  breakChains(ed)
  if ed.markPos < 0:
    ed.markPos = ed.line.position
  else:
    let m = ed.nearestAttachmentBoundary(ed.markPos)
    ed.markPos = ed.nearestAttachmentBoundary(ed.line.position)
    ed.line.position = m
    ed.selAnchor = ed.markPos
  fullRedraw(ed)

proc deleteHorizontalSpace*(ed: var LineEditor) =
  ## Delete the spaces and tabs around the cursor (readline M-\;
  ## unbound by default because ESC \ decodes as a string terminator).
  breakChains(ed)
  let n = ed.line.text.len
  var a = ed.line.position
  var b = ed.line.position
  while a > 0 and ed.line.text[a - 1] in {' ', '\t'}: dec a
  while b < n and ed.line.text[b] in {' ', '\t'}: inc b
  if a == b: return
  pushUndo(ed, typing = false)
  discard ed.removeRange(a, b)
  callHook(ed.onMutate, ed)
  fullRedraw(ed)

proc insertTab*(ed: var LineEditor) =
  ## Insert a literal tab (readline tab-insert; unbound by default).
  ed.insertText("\t")

proc releaseViewAttachments(ed: var LineEditor, idx: int) =
  if ed.attachmentStore == nil or not ed.history.draftAttachments.hasKey(idx):
    return
  for span in ed.history.draftAttachments[idx]:
    discard ed.attachmentStore.release(span.attachment.id, daoRecoverable)
  ed.history.draftAttachments.del(idx)

proc loadView(ed: var LineEditor, idx: int) =
  ## Restore a text view and, for an in-memory edited draft, its identities.
  let text =
    if idx == -1:
      ed.history.drafts.getOrDefault(-1, "")
    elif ed.history.drafts.hasKey(idx):
      ed.history.drafts[idx]
    else:
      ed.history.entries[idx]
  let pos =
    if ed.history.cursorPos.hasKey(idx): ed.history.cursorPos[idx]
    else: text.len
  let savedAttachments = ed.history.draftAttachments.getOrDefault(idx, @[])
  if ed.attachmentStore != nil:
    var retained = 0
    for span in savedAttachments:
      if not ed.attachmentStore.retain(span.attachment.id, daoDraft):
        for index in 0 ..< retained:
          discard ed.attachmentStore.release(
            savedAttachments[index].attachment.id, daoDraft)
        raise newException(ValueError, "attachment draft is no longer available")
      inc retained
  let previous = ed.attachments
  ed.line.text = text
  ed.attachments = savedAttachments
  ed.line.position = ed.nearestAttachmentBoundary(clamp(pos, 0, text.len))
  ed.selAnchor = -1
  if ed.attachmentStore != nil:
    for span in previous:
      discard ed.attachmentStore.release(span.attachment.id, daoDraft)
    ed.releaseViewAttachments(idx)
  clearUndo(ed)
  fullRedraw(ed)

proc stashView(ed: var LineEditor) =
  ## Move the live view's attachment ownership into its recoverable sidecar.
  let idx = ed.history.cursor
  ed.releaseViewAttachments(idx)
  ed.history.drafts[idx] = ed.line.text
  ed.history.cursorPos[idx] = ed.line.position
  ed.history.draftAttachments[idx] = ed.attachments
  if ed.attachmentStore != nil:
    for span in ed.attachments:
      discard ed.attachmentStore.retain(span.attachment.id, daoRecoverable)
      discard ed.attachmentStore.release(span.attachment.id, daoDraft)
  ed.attachments = @[]

proc historyPrevious*(ed: var LineEditor) =
  ## Step one entry older. From the draft slot (cursor == -1) this lands
  ## on the newest entry. Already at the oldest? Do nothing — including
  ## not stashing, so a no-op Up doesn't perturb anything.
  if ed.history.entries.len == 0: return
  let target =
    if ed.history.cursor == -1: ed.history.entries.len - 1
    elif ed.history.cursor > 0: ed.history.cursor - 1
    else: return
  ed.stashView()
  ed.history.cursor = target
  ed.loadView(target)

proc historyNext*(ed: var LineEditor) =
  ## Step one entry newer. Past the last entry, fall back to the
  ## user's draft. On the draft already? No-op.
  if ed.history.cursor == -1: return
  let target =
    if ed.history.cursor < ed.history.entries.len - 1: ed.history.cursor + 1
    else: -1
  ed.stashView()
  ed.history.cursor = target
  ed.loadView(target)

proc lineText*(ed: LineEditor): string = ed.line.text

proc restoreSubmissionAttachments*(ed: var LineEditor,
    text: string, attachments: seq[SubmittedAttachment];
    displayText = ""): bool =
  ## Rejoin a queued submission at the buffer start. Capture every value and
  ## construct the complete candidate before one commit; failure leaves the
  ## current draft untouched and releases only newly captured values.
  if attachments.len == 0:
    let candidate = ed.replaceCandidate(0, 0, text)
    ed.commitCandidate(candidate)
    ed.line.position = text.len
    return true
  if ed.attachmentStore == nil or not ed.attachmentsEnabled or ed.hidechars or
      ed.wizardMode:
    return false
  var captured: seq[DraftAttachment]
  for attachment in attachments:
    let capturedResult = ed.attachmentStore.captureImage(attachment.data,
      attachment.sourceName)
    if not capturedResult.ok:
      for value in captured: discard ed.attachmentStore.cancel(value.id)
      return false
    captured.add capturedResult.attachment

  var offsets: seq[int]
  if displayText.len > 0:
    var original = 0
    var stripped = 0
    for index, attachment in attachments:
      while original < attachment.offset and original < displayText.len:
        inc original
        inc stripped
      offsets.add stripped
      let label = attachmentLabel(index + 1)
      if original + label.len <= displayText.len and
          displayText[original ..< original + label.len] == label:
        original += label.len
    # Fall back to monotonic stripped offsets for callers without display text.
  var prefix = ""
  var spans: seq[EditorAttachment]
  var cursor = 0
  for index, attachment in attachments:
    let offset = if offsets.len == attachments.len: offsets[index]
                 else: clamp(attachment.offset, cursor, text.len)
    if offset > cursor: prefix.add text[cursor ..< offset]
    let start = prefix.len
    prefix.add attachmentLabel(index + 1)
    spans.add EditorAttachment(attachment: captured[index],
      start: start, stop: prefix.len)
    cursor = offset
  if cursor < text.len: prefix.add text[cursor ..^ 1]
  let joinPosition = prefix.len
  var combined = prefix & ed.line.text
  for span in ed.attachments:
    var moved = span
    moved.start += joinPosition
    moved.stop += joinPosition
    spans.add moved
  spans.sort(proc(a, b: EditorAttachment): int = cmp(a.start, b.start))
  let candidate = relabelSpans(combined, spans)
  if candidate.text.len > MaxBufferBytes:
    for value in captured: discard ed.attachmentStore.cancel(value.id)
    return false
  breakChains(ed)
  pushUndo(ed, typing = false)
  ed.commitCandidate((candidate.text,
    ed.nearestAttachmentBoundary(joinPosition), candidate.attachments))
  callHook(ed.onMutate, ed)
  fullRedraw(ed)
  true

proc freshSubmissionString(s: string): string =
  ## Copy bytes without retaining an ORC alias across the input/controller
  ## thread boundary. The receiver owns and destroys this payload.
  if s.len == 0: return ""
  result = newString(s.len)
  copyMem(addr result[0], unsafeAddr s[0], s.len)

proc submissionText*(ed: LineEditor): string =
  ## The prompt text with metadata-owned attachment labels removed: the form
  ## delivery, history and the persistent draft sidecar all record. Literal
  ## lookalike labels the user typed stay ordinary text. Plain-text surfaces
  ## therefore never carry a live-looking `[Image #N]` token whose image data
  ## is gone (recalled history entry, resumed draft, another session's log).
  ## Only span geometry is consulted: no store lock and no payload copy, so
  ## this is safe from a teardown flush.
  result = ed.line.text
  var removed = 0
  for span in ed.attachments:
    if span.start < 0 or span.stop < span.start or
        span.stop > ed.line.text.len or span.start < removed:
      continue
    let offset = span.start - removed
    result.delete(offset .. offset + span.stop - span.start - 1)
    removed += span.stop - span.start

proc submissionDraft*(ed: LineEditor): SubmissionDraft =
  ## Remove only spans owned by attachment metadata. Typed lookalike labels
  ## remain ordinary text. Snapshot each live value from the store so deleted
  ## identities and stale editor copies cannot reach the provider. Original
  ## editor offsets are retained for queue rejoin, which maps them through
  ## the metadata-owned labels it removes.
  result.text = freshSubmissionString(ed.line.text)
  if ed.attachmentStore == nil: return
  var removed = 0
  for span in ed.attachments:
    if span.start < 0 or span.stop < span.start or
        span.stop > ed.line.text.len or span.start < removed:
      continue
    let stored = ed.attachmentStore.snapshot(span.attachment.id)
    if not stored.found or stored.attachment.id != span.attachment.id or
        stored.attachment.state notin {dasLive, dasSubmitting}:
      continue
    let offset = span.start - removed
    result.text.delete(offset .. offset + span.stop - span.start - 1)
    result.attachments.add SubmittedAttachment(
      id: stored.attachment.id,
      offset: span.start,
      data: freshSubmissionString(stored.attachment.data),
      mimeType: freshSubmissionString(stored.attachment.mimeType),
      sourceName: freshSubmissionString(stored.attachment.sourceName))
    removed += span.stop - span.start

# ---------- History search (readline C-r/C-s, M-p/M-n) ----------

proc isearchMatchOffset(entry, query: string): int =
  ## Byte offset of `query` in `entry`, ASCII-case-insensitively, -1 when
  ## absent. `toLowerAscii` keeps byte lengths, so the offset is valid in
  ## the original string. An empty query matches at 0.
  if query.len == 0: return 0
  let at = entry.toLowerAscii.find(query.toLowerAscii)
  result = if at >= 0: at else: -1

proc isearchFindFrom(ed: var LineEditor; fromIdx: int): int =
  ## Nearest entry at or past `fromIdx` in the search direction that
  ## matches the query, -1 when there is none.
  result = -1
  let n = ed.history.entries.len
  var i = fromIdx
  while i >= 0 and i < n:
    if isearchMatchOffset(ed.history.entries[i], ed.isearchQuery) >= 0:
      return i
    if ed.isearchForward: inc i else: dec i

proc isearchPaint(ed: var LineEditor) =
  ## Repaint with the search banner in place of the prompt, the way
  ## readline's `(reverse-i-search)`query': match` line reads.
  let banner =
    if ed.isearchNoninc:
      "History search: " & ed.isearchQuery
    else:
      "(" & (if ed.isearchFailed: "failed " else: "") &
        (if ed.isearchForward: "forward-i-search" else: "reverse-i-search") &
        ")`" & ed.isearchQuery & "': "
  ed.prompt = banner
  ed.promptW = visualCols(banner)
  fullRedraw(ed)

proc isearchRestorePrompt(ed: var LineEditor) =
  ed.prompt = ed.isearchPrompt
  ed.promptW = visualCols(ed.isearchPrompt)

proc isearchShow*(ed: var LineEditor; idx: int) =
  ed.isearchIdx = idx
  ed.isearchOrigin = idx
  ed.isearchFailed = false
  ed.discardLiveAttachments()
  ed.line.text = ed.history.entries[idx]
  ed.history.cursor = idx
  ed.line.position =
    clamp(isearchMatchOffset(ed.line.text, ed.isearchQuery), 0, ed.line.text.len)

proc isearchStep(ed: var LineEditor) =
  ## Scan for the next match from the last match (or the search origin),
  ## show it, or flag the failure while keeping the last match visible.
  let n = ed.history.entries.len
  var fromIdx =
    if ed.isearchOrigin == -1 and not ed.isearchForward: n - 1
    elif ed.isearchOrigin == -1: -1
    else: ed.isearchOrigin + (if ed.isearchForward: 1 else: -1)
  let idx = isearchFindFrom(ed, fromIdx)
  if idx >= 0:
    isearchShow(ed, idx)
    isearchPaint(ed)
  else:
    ed.isearchFailed = true
    isearchPaint(ed)

proc isearchQueryChanged(ed: var LineEditor) =
  ## A non-incremental search collects its query untouched; an
  ## incremental one keeps the current match while it still matches and
  ## rescans otherwise.
  if ed.isearchNoninc:
    isearchPaint(ed)
    return
  if ed.isearchIdx >= 0:
    let off = isearchMatchOffset(ed.history.entries[ed.isearchIdx],
                                 ed.isearchQuery)
    if off >= 0:
      ed.isearchFailed = false
      ed.line.position = clamp(off, 0, ed.line.text.len)
      isearchPaint(ed)
      return
  isearchStep(ed)

proc isearchStart*(ed: var LineEditor; forward: bool; noninc = false) =
  ## Take the keystrokes over for a history search (C-r/C-s incremental,
  ## M-p/M-n completed at Enter).
  breakChains(ed)
  let origin = ed.history.cursor
  let saved = EditorSnapshot(text: ed.line.text, position: ed.line.position,
    selAnchor: ed.selAnchor, attachments: ed.attachments)
  # The history sidecar becomes the independent recoverable owner. The
  # separate saved fields alias that same view and must not retain twice.
  ed.stashView()
  ed.isearchActive = true
  ed.isearchForward = forward
  ed.isearchNoninc = noninc
  ed.isearchQuery = ""
  ed.isearchIdx = -1
  ed.isearchOrigin = origin
  ed.isearchFailed = false
  ed.isearchSavedText = ed.history.drafts.getOrDefault(origin, "")
  ed.isearchSavedPos = ed.history.cursorPos.getOrDefault(origin, saved.position)
  ed.isearchSavedCursor = origin
  ed.isearchSavedAnchor = saved.selAnchor
  ed.isearchSavedAttachments = ed.history.draftAttachments.getOrDefault(origin, @[])
  ed.isearchPrompt = ed.prompt
  isearchPaint(ed)

proc isearchAccept*(ed: var LineEditor) =
  ## End the search keeping what it shows (readline: RET accepts and
  ## executes, ESC accepts without executing). The shown entry becomes
  ## the loaded view, its pending draft superseded.
  ed.isearchActive = false
  if ed.isearchIdx < 0:
    # No match was ever shown: the visible text is still the saved draft.
    # Transfer its sidecar ownership back instead of stranding label bytes.
    let saved = EditorSnapshot(text: ed.isearchSavedText,
      position: ed.isearchSavedPos, selAnchor: ed.isearchSavedAnchor,
      attachments: ed.isearchSavedAttachments)
    ed.history.drafts.del(ed.isearchSavedCursor)
    ed.history.cursorPos.del(ed.isearchSavedCursor)
    ed.history.draftAttachments.del(ed.isearchSavedCursor)
    ed.restoreSnapshot(saved)
    ed.history.cursor = ed.isearchSavedCursor
  else:
    ed.history.drafts.del(ed.isearchIdx)
    ed.history.cursorPos.del(ed.isearchIdx)
    ed.releaseViewAttachments(ed.isearchIdx)
    ed.history.cursor = ed.isearchIdx
    ed.releaseViewAttachments(ed.isearchSavedCursor)
  ed.isearchSavedAttachments = @[]
  ed.selAnchor = -1
  isearchRestorePrompt(ed)
  fullRedraw(ed)

proc isearchAbort*(ed: var LineEditor) =
  ## End the search restoring the exact pre-search buffer, cursor, and
  ## history view (readline C-g).
  ed.isearchActive = false
  let saved = EditorSnapshot(text: ed.isearchSavedText,
    position: ed.isearchSavedPos, selAnchor: ed.isearchSavedAnchor,
    attachments: ed.isearchSavedAttachments)
  ed.history.drafts.del(ed.isearchSavedCursor)
  ed.history.cursorPos.del(ed.isearchSavedCursor)
  ed.history.draftAttachments.del(ed.isearchSavedCursor)
  # The deleted table entry and saved value alias one recoverable reference;
  # restoreSnapshot transfers that reference to the live draft atomically.
  ed.restoreSnapshot(saved)
  ed.history.cursor = ed.isearchSavedCursor
  ed.isearchSavedAttachments = @[]
  isearchRestorePrompt(ed)
  fullRedraw(ed)

proc historyBegin*(ed: var LineEditor) =
  ## Jump to the oldest history entry (readline M-<).
  if ed.history.entries.len == 0: return
  breakChains(ed)
  ed.stashView()
  ed.history.cursor = 0
  ed.loadView(0)

proc historyEnd*(ed: var LineEditor) =
  ## Jump back to the draft (readline M->).
  breakChains(ed)
  ed.stashView()
  ed.history.cursor = -1
  ed.loadView(-1)

# Key Names
var KEYNAMES* {.threadvar.}: array[0 .. 31, string]

KEYNAMES[1]    = "ctrl+a"
KEYNAMES[2]    = "ctrl+b"
KEYNAMES[3]    = "ctrl+c"
KEYNAMES[4]    = "ctrl+d"
KEYNAMES[5]    = "ctrl+e"
KEYNAMES[6]    = "ctrl+f"
KEYNAMES[7]    = "ctrl+g"
KEYNAMES[8]    = "ctrl+h"
KEYNAMES[9]    = "ctrl+i"
KEYNAMES[9]    = "tab"
KEYNAMES[10]   = "ctrl+j"
KEYNAMES[11]   = "ctrl+k"
KEYNAMES[12]   = "ctrl+l"
KEYNAMES[13]   = "ctrl+m"
KEYNAMES[14]   = "ctrl+n"
KEYNAMES[15]   = "ctrl+o"
KEYNAMES[16]   = "ctrl+p"
KEYNAMES[17]   = "ctrl+q"
KEYNAMES[18]   = "ctrl+r"
KEYNAMES[19]   = "ctrl+s"
KEYNAMES[20]   = "ctrl+t"
KEYNAMES[21]   = "ctrl+u"
KEYNAMES[22]   = "ctrl+v"
KEYNAMES[23]   = "ctrl+w"
KEYNAMES[24]   = "ctrl+x"
KEYNAMES[25]   = "ctrl+y"
KEYNAMES[26]   = "ctrl+z"
KEYNAMES[31]   = "ctrl+_"
KEYNAMES[0]    = "ctrl+@"
KEYNAMES[29]   = "ctrl+]"

var KEYSEQS* {.threadvar.}: CritBitTree[KeySeq]

# Navigation keys, VT encoding (CSI 1;<mod> <dir> for arrows/home/end,
# CSI 2/3;<mod> ~ for insert/delete). The modifier number is
# 1 + (shift 1 | alt 2 | ctrl 4). Every platform decodes this one
# grammar: POSIX terminals send it natively, and on Windows the input
# thread reads the console's key records and translates them into it
# (`consoleKeyVtBytes`). `handleEscape` still maps the old `_getch`
# 0/224-prefixed pair codes onto the same command names, which keeps
# pre-VT console builds and their tests on the one dispatch table.
KEYSEQS["up"]         = @[27, 91, 65]
KEYSEQS["down"]       = @[27, 91, 66]
KEYSEQS["right"]      = @[27, 91, 67]
KEYSEQS["left"]       = @[27, 91, 68]
KEYSEQS["home"]       = @[27, 91, 72]
KEYSEQS["end"]        = @[27, 91, 70]
KEYSEQS["insert"]     = @[27, 91, 50, 126]
KEYSEQS["delete"]     = @[27, 91, 51, 126]
KEYSEQS["shift+left"]  = @[27, 91, 49, 59, 50, 68]
KEYSEQS["shift+right"] = @[27, 91, 49, 59, 50, 67]
KEYSEQS["shift+up"]    = @[27, 91, 49, 59, 50, 65]
KEYSEQS["shift+down"]  = @[27, 91, 49, 59, 50, 66]
KEYSEQS["shift+home"]  = @[27, 91, 49, 59, 50, 72]
KEYSEQS["shift+end"]   = @[27, 91, 49, 59, 50, 70]
KEYSEQS["ctrl+shift+left"]  = @[27, 91, 49, 59, 54, 68]
KEYSEQS["ctrl+shift+right"] = @[27, 91, 49, 59, 54, 67]
KEYSEQS["ctrl+shift+home"]  = @[27, 91, 49, 59, 54, 72]
KEYSEQS["ctrl+shift+end"]   = @[27, 91, 49, 59, 54, 70]
KEYSEQS["ctrl+left"]   = @[27, 91, 49, 59, 53, 68]
KEYSEQS["ctrl+right"]  = @[27, 91, 49, 59, 53, 67]
KEYSEQS["ctrl+home"]   = @[27, 91, 49, 59, 53, 72]
KEYSEQS["ctrl+end"]    = @[27, 91, 49, 59, 53, 70]
KEYSEQS["ctrl+delete"]  = @[27, 91, 51, 59, 53, 126]
KEYSEQS["shift+delete"]  = @[27, 91, 51, 59, 50, 126]

var KEYMAP* {.threadvar.}: CritBitTree[KeyCallback]

var cancelInterruptsTurn*: proc(): bool {.closure.}
  ## Installed by the REPL frontend: true while an ongoing request holds
  ## the prompt. A key bound to cancel then interrupts even when the
  ## line holds a draft - the caller stashes the draft across the
  ## interrupt - while at the idle prompt the same key keeps its editing
  ## meaning (clear the draft, cancel only an empty line). A plain
  ## (shared) global like selfInsertHook: assigned once at startup,
  ## before input threads exist.

proc cancelTurnsNow(): bool =
  ## The runCommandList/ctrl+c gate: a bound cancel key interrupts the
  ## ongoing request even with a draft on the line.
  cancelInterruptsTurn != nil and cancelInterruptsTurn()

KEYMAP["backspace"] = proc(ed: var LineEditor) = ed.deletePrevious()
KEYMAP["delete"]    = proc(ed: var LineEditor) = ed.deleteNext()
KEYMAP["insert"]    = proc(ed: var LineEditor) =
  ed.mode = if ed.mode == mdInsert: mdReplace else: mdInsert
KEYMAP["down"]      = proc(ed: var LineEditor) =
  ## Down — visual row first; if already at the last visual row, fall
  ## through to history-next (matches readline / Emacs feel). The
  ## position probe is the history test: `visualDown` leaves it put
  ## exactly when there is no visual row below (its own single
  ## row-model pass decides; a `cursorVisual`+`totalRows` pre-pass per
  ## keystroke used to double the cost of every arrow key).
  let p0 = ed.line.position
  ed.visualDown()
  if ed.line.position == p0: ed.historyNext()
KEYMAP["up"]        = proc(ed: var LineEditor) =
  let p0 = ed.line.position
  ed.visualUp()
  if ed.line.position == p0: ed.historyPrevious()
KEYMAP["ctrl+n"]    = proc(ed: var LineEditor) = ed.historyNext()
KEYMAP["ctrl+p"]    = proc(ed: var LineEditor) = ed.historyPrevious()
KEYMAP["left"]      = proc(ed: var LineEditor) = ed.back()
KEYMAP["right"]     = proc(ed: var LineEditor) = ed.forward()
KEYMAP["ctrl+b"]    = proc(ed: var LineEditor) = ed.back()
KEYMAP["ctrl+f"]    = proc(ed: var LineEditor) = ed.forward()
KEYMAP["ctrl+u"]    = proc(ed: var LineEditor) = ed.deleteToBol()
KEYMAP["ctrl+a"]    = proc(ed: var LineEditor) = ed.goToStart()
KEYMAP["ctrl+e"]    = proc(ed: var LineEditor) = ed.goToEnd()
KEYMAP["home"]      = proc(ed: var LineEditor) = ed.goToStart()
KEYMAP["end"]       = proc(ed: var LineEditor) = ed.goToEnd()
KEYMAP["ctrl+w"]    = proc(ed: var LineEditor) = ed.deleteWordLeft()
KEYMAP["alt+b"]     = proc(ed: var LineEditor) = ed.wordLeft()
KEYMAP["alt+f"]     = proc(ed: var LineEditor) = ed.wordRight()
KEYMAP["alt+h"]     = proc(ed: var LineEditor) = ed.deleteToBoundaryLeft()
KEYMAP["ctrl+c"]    = proc(ed: var LineEditor) =
  if ed.line.text.len > 0 and not cancelTurnsNow():
    ed.clearLine()
  else:
    ed.canceled = true
    raise newException(InputCancelled, "")
when defined(posix):
  KEYMAP["ctrl+z"]  = proc(ed: var LineEditor) =
    ed.write "\n\e[?2004l"
    ed.write kittyKeyboardOff
    # The interactive app keeps the physical cursor hidden all session
    # (the caret is drawn in the editor rows); the suspended shell needs
    # a real one. Standalone callers never hid it, so they skip both.
    if ed.painter != nil:
      ed.write "\x1b[?25h"
    resetAttributes()
    stdout.flushFile()
    # Suspend and block until resumed, then repaint. requestBackground
    # returns only after SIGCONT, so this redraw runs in the foreground
    # after the shell's job-control output, not before the stop.
    requestBackground()
    ed.write "\e[?2004h"
    ed.write kittyKeyboardOn
    if ed.painter != nil:
      ed.write "\x1b[?25l"
    ed.renderRow = 0
    fullRedraw(ed)

# Command dispatch tables. After `initKeyTables()` populates defaults,
# `applyShortcuts()` rebuilds the dispatch and sequence maps from the
# user's `[shortcuts]` config. Commands map to shared KEYMAP entries
# with a "cmd:" prefix so display tweaks can wrap them independently.
var DISPATCH* {.threadvar.}: CritBitTree[seq[string]]
  ## key-name -> ordered list of command names bound to that key.
var SEQCMDS* {.threadvar.}: seq[(KeySeq, string)]
  ## key sequences for editing commands (arrows, home/end, ...).
var ESCMAP* {.threadvar.}: seq[(string, int)]
  ## "esc" key binding: list of (command, times) for the bare ESC key.
var KEYTIMES* {.threadvar.}: Table[string, int]
  ## key-name -> consecutive presses required (1 unless DoubleCtrlC etc.).
var CHORDCMDS* {.threadvar.}: Table[seq[string], seq[string]]
  ## chord (key names pressed in sequence) -> command names. Single-key
  ## bindings live in DISPATCH; a key that starts a chord defers to the
  ## chord and only runs its own DISPATCH commands while a selection
  ## makes cut/copy meaningful (see dispatchKeyName).
var cancelWatchSnapshot*: set[uint8] = {3'u8, 27'u8}
  ## Bytes the in-turn cancel watchers recognise. Updated by applyShortcuts
  ## so the watcher thread (which has empty thread-local DISPATCH) still
  ## sees the user's cancel/clear bindings.

proc cancelWatchBytes*(): set[uint8]

proc cmdCancel(ed: var LineEditor) =
  ed.canceled = true
  raise newException(InputCancelled, "")

proc cmdClear(ed: var LineEditor) =
  if ed.line.text.len == 0: return
  if not ed.hidechars and ed.history.file.len > 0:
    ed.historyAdd()
  ed.clearLine()

proc cmdQuitIfEmpty(ed: var LineEditor) =
  ## Readline's C-d. On an empty draft it asks to exit (EOFError); with
  ## text it deletes the character under the cursor, exactly like the
  ## Delete key, and at the end of a nonempty draft it does nothing. The
  ## wizard owns the key: inert there, like Ctrl-C and ESC are its
  ## aborts.
  if ed.wizardMode: return
  if ed.line.text.len == 0:
    ed.eof = true
    raise newException(EOFError, "")
  ed.deleteNext()

proc cmdHome(ed: var LineEditor) = ed.goToStart()
proc cmdEnd(ed: var LineEditor) = ed.goToEnd()
proc cmdLeft(ed: var LineEditor) = ed.back()
proc cmdRight(ed: var LineEditor) = ed.forward()
proc cmdWordLeft(ed: var LineEditor) = ed.wordLeft()
proc cmdWordRight(ed: var LineEditor) = ed.wordRight()
proc cmdUp(ed: var LineEditor) =
  let p0 = ed.line.position
  ed.visualUp()
  if ed.line.position == p0: ed.historyPrevious()
proc cmdDown(ed: var LineEditor) =
  let p0 = ed.line.position
  ed.visualDown()
  if ed.line.position == p0: ed.historyNext()
proc cmdHistoryPrevious(ed: var LineEditor) = ed.historyPrevious()
proc cmdHistoryNext(ed: var LineEditor) = ed.historyNext()
proc cmdBackspace(ed: var LineEditor) = ed.deletePrevious()
proc cmdDelete(ed: var LineEditor) = ed.deleteNext()
proc cmdInsert(ed: var LineEditor) =
  ed.mode = if ed.mode == mdInsert: mdReplace else: mdInsert
proc cmdDeleteWordLeft(ed: var LineEditor) = ed.deleteWordLeft()
proc cmdDeleteToBoundaryLeft(ed: var LineEditor) = ed.deleteToBoundaryLeft()
proc completeLine*(ed: var LineEditor) {.nimcall.}
proc reverseCompleteLine*(ed: var LineEditor) {.nimcall.}
proc cmdComplete(ed: var LineEditor) =
  ed.completeLine()
proc cmdReverseComplete(ed: var LineEditor) = ed.reverseCompleteLine()
proc cmdEditInEditor(ed: var LineEditor) =
  if ed.editInEditor != nil: ed.editInEditor(ed)

proc cmdSelectLeft(ed: var LineEditor) = ed.selectLeft()
proc cmdSelectRight(ed: var LineEditor) = ed.selectRight()
proc cmdSelectUp(ed: var LineEditor) = ed.selectUp()
proc cmdSelectDown(ed: var LineEditor) = ed.selectDown()
proc cmdSelectHome(ed: var LineEditor) = ed.selectHome()
proc cmdSelectEnd(ed: var LineEditor) = ed.selectEnd()
proc cmdSelectWordLeft(ed: var LineEditor) = ed.selectWordLeft()
proc cmdSelectWordRight(ed: var LineEditor) = ed.selectWordRight()
proc cmdSelectAll(ed: var LineEditor) = ed.selectAll()
proc cmdSelectBufferStart(ed: var LineEditor) = ed.selectBufferStart()
proc cmdSelectBufferEnd(ed: var LineEditor) = ed.selectBufferEnd()
proc cmdBufferStart(ed: var LineEditor) = ed.goToBufferStart()
proc cmdBufferEnd(ed: var LineEditor) = ed.goToBufferEnd()
proc cmdCut(ed: var LineEditor) = ed.cutSelection()
proc cmdCopy(ed: var LineEditor) = ed.copySelection()
proc cmdPaste(ed: var LineEditor) = ed.pasteClipboard()
proc cmdYank(ed: var LineEditor) = ed.yank()
proc cmdYankPop(ed: var LineEditor) = ed.yankPop()
proc cmdYankLastArg(ed: var LineEditor) = ed.yankLastArg()
proc cmdDeleteWordRight(ed: var LineEditor) = ed.deleteWordRight()
proc cmdDeleteToBoundaryRight(ed: var LineEditor) = ed.deleteToBoundaryRight()
proc cmdDeleteToEol(ed: var LineEditor) = ed.deleteToEol()
proc cmdDeleteToBol(ed: var LineEditor) = ed.deleteToBol()
proc cmdTransposeChars(ed: var LineEditor) = ed.transposeChars()
proc cmdUndo(ed: var LineEditor) = ed.undo()
proc cmdRedo(ed: var LineEditor) = ed.redo()
proc cmdRevertLine(ed: var LineEditor) = ed.revertLine()
proc cmdIsearchBackward(ed: var LineEditor) = ed.isearchStart(false)
proc cmdIsearchForward(ed: var LineEditor) = ed.isearchStart(true)
proc cmdNonincSearchBackward(ed: var LineEditor) =
  ed.isearchStart(false, noninc = true)
proc cmdNonincSearchForward(ed: var LineEditor) =
  ed.isearchStart(true, noninc = true)
proc cmdHistoryBegin(ed: var LineEditor) = ed.historyBegin()
proc cmdTransposeWords(ed: var LineEditor) = ed.transposeWords()
proc cmdUpcaseWord(ed: var LineEditor) = ed.caseWord('u')
proc cmdDowncaseWord(ed: var LineEditor) = ed.caseWord('l')
proc cmdCapitalizeWord(ed: var LineEditor) = ed.caseWord('c')
proc cmdSetMark(ed: var LineEditor) = ed.setMark()
proc cmdExchangePointAndMark(ed: var LineEditor) = ed.exchangePointAndMark()
proc cmdDeleteHorizontalSpace(ed: var LineEditor) = ed.deleteHorizontalSpace()
proc cmdInsertTab(ed: var LineEditor) = ed.insertTab()

proc readNextRune(ed: var LineEditor): string =
  ## Read one full rune from the key stream (for C-q and C-], which
  ## take their argument from the next keystroke). Release preMutate
  ## while blocking in getCh so background streaming never stalls.
  var c1 = -1
  var buf = ""
  var putback = -1
  withMutateUnlocked(ed):
    c1 = ed.getCh()
    if c1 >= 0:
      buf.add c1.char
      if c1 >= 0x80:
        let n = expectedSeqLen(c1)
        for _ in 1 ..< n:
          let b = ed.getCh()
          if b >= 0 and (b and 0xC0) == 0x80:
            buf.add b.char
          else:
            putback = b
            break
  if putback >= 0: ed.escPutback = putback
  buf

proc cmdQuotedInsert(ed: var LineEditor) =
  ## C-q: insert the next rune literally (a literal tab, an escape
  ## byte, a control character) instead of letting it act.
  let r = readNextRune(ed)
  if r.len > 0: ed.insertText(r)

proc cmdCharSearch(ed: var LineEditor; backward: bool) =
  ## C-]: read a rune, move the cursor to its next occurrence (or the
  ## previous one for the backward variant).
  breakChains(ed)
  let r = readNextRune(ed)
  if r.len == 0: return
  if backward:
    var at = -1
    var i = 0
    while true:
      let f = ed.line.text.find(r, i)
      if f < 0 or f >= ed.line.position: break
      at = f
      i = f + 1
    if at >= 0:
      let old = ed.line.position
      ed.line.position = ed.nearestAttachmentBoundary(at)
      if not moveOnlyRedraw(ed, old, false): fullRedraw(ed)
  else:
    let start = ed.rightPosition(ed.line.position)
    let f = ed.line.text.find(r, start)
    if f >= 0:
      let old = ed.line.position
      ed.line.position = ed.nearestAttachmentBoundary(f)
      if not moveOnlyRedraw(ed, old, false): fullRedraw(ed)

proc cmdCharSearchBackward(ed: var LineEditor) = cmdCharSearch(ed, true)
proc cmdHistoryEnd(ed: var LineEditor) = ed.historyEnd()
when defined(posix):
  proc cmdSuspend(ed: var LineEditor) =
    ed.write "\n\e[?2004l"
    ed.write kittyKeyboardOff
    if ed.painter != nil:
      ed.write "\x1b[?25h"
    resetAttributes()
    stdout.flushFile()
    withMutateUnlocked(ed):
      requestBackground()
    ed.write "\e[?2004h"
    ed.write kittyKeyboardOn
    if ed.painter != nil:
      ed.write "\x1b[?25l"
    ed.renderRow = 0
    fullRedraw(ed)

var
  DefaultShortcuts*: Table[string, string] = ReadlineShortcuts
  ## The readline keymap, owned by ``threecode/readline``: command
  ## names and default bindings shared by every mode. ``[shortcuts]``
  ## user overrides merge over this in ``applyShortcuts``; vi mode
  ## strips ESC from ``cancel``/``clear`` there when vi claims the key.

var CommandProcs*: Table[string, KeyCallback]
var CommandProcsAll* {.threadvar.}: Table[string, KeyCallback]

proc normalizeKeyToken(token: string): string =
  ## Convert a user shortcut token ("CtrlC", "ESC", "Home",
  ## "DoubleESC") into the internal key name DISPATCH/KEYMAP uses.
  var t = token.strip.toLowerAscii.replace("+", "")
  if t.startsWith("double"):
    t = t[6 .. ^1]
  if t == "esc" or t == "escape":
    return "esc"
  if t == "ctrlc": return "ctrl+c"
  if t == "ctrld": return "ctrl+d"
  if t == "ctrla": return "ctrl+a"
  if t == "ctrle": return "ctrl+e"
  if t == "ctrlb": return "ctrl+b"
  if t == "ctrlf": return "ctrl+f"
  if t == "ctrlg": return "ctrl+g"
  if t == "ctrlh": return "ctrl+h"
  if t == "ctrli": return "ctrl+i"
  if t == "ctrlj": return "ctrl+j"
  if t == "ctrlk": return "ctrl+k"
  if t == "ctrll": return "ctrl+l"
  if t == "ctrlm": return "ctrl+m"
  if t == "ctrln": return "ctrl+n"
  if t == "ctrlp": return "ctrl+p"
  if t == "ctrlr": return "ctrl+r"
  if t == "ctrls": return "ctrl+s"
  if t == "ctrlq": return "ctrl+q"
  if t == "ctrlo": return "ctrl+o"
  if t == "ctrlu": return "ctrl+u"
  if t == "ctrlv": return "ctrl+v"
  if t == "ctrlw": return "ctrl+w"
  if t == "ctrlt": return "ctrl+t"
  if t == "ctrlx": return "ctrl+x"
  if t == "ctrl_": return "ctrl+_"
  if t == "ctrl/": return "ctrl+/"
  if t == "ctrly": return "ctrl+y"
  if t == "ctrlz": return "ctrl+z"
  if t == "altb": return "alt+b"
  if t == "altv": return "alt+v"
  if t == "alte": return "alt+e"
  if t == "altf": return "alt+f"
  if t == "alth": return "alt+h"
  if t == "altd": return "alt+d"
  if t == "altw": return "alt+w"
  if t == "alty": return "alt+y"
  if t == "alt.": return "alt+."
  if t == "altr": return "alt+r"
  if t == "altp": return "alt+p"
  if t == "altn": return "alt+n"
  if t == "alt<": return "alt+<"
  if t == "alt>": return "alt+>"
  if t == "altt": return "alt+t"
  if t == "altu": return "alt+u"
  if t == "altl": return "alt+l"
  if t == "altc": return "alt+c"
  if t == "altspace": return "alt+space"
  if t == "ctrlspace": return "ctrl+space"
  if t == "ctrl@": return "ctrl+@"
  if t == "ctrl]": return "ctrl+]"
  # Cmd/Super chords (kitty keyboard protocol `super`, the macOS
  # Command key). Cmd+letter arrives as `CSI <code> ; 9 u`.
  for l in 'a' .. 'z':
    if t == "cmd" & l or t == "super" & l:
      return "cmd+" & l
  if t == "shift-tab" or t == "shifttab": return "shift-tab"
  if t == "shiftenter": return "shift+enter"
  if t == "altenter": return "alt+enter"
  if t == "ctrlenter": return "ctrl+enter"
  if t == "ctrlbackspace": return "ctrl+backspace"
  if t == "altbackspace": return "alt+backspace"
  if t == "shiftleft": return "shift+left"
  if t == "shiftright": return "shift+right"
  if t == "shiftup": return "shift+up"
  if t == "shiftdown": return "shift+down"
  if t == "shifthome": return "shift+home"
  if t == "shiftend": return "shift+end"
  if t == "shiftdelete": return "shift+delete"
  if t == "ctrlleft": return "ctrl+left"
  if t == "ctrlright": return "ctrl+right"
  if t == "ctrlup": return "ctrl+up"
  if t == "ctrldown": return "ctrl+down"
  if t == "ctrlhome": return "ctrl+home"
  if t == "ctrlend": return "ctrl+end"
  if t == "ctrldelete": return "ctrl+delete"
  if t == "altleft": return "alt+left"
  if t == "altright": return "alt+right"
  if t == "altup": return "alt+up"
  if t == "altdown": return "alt+down"
  if t == "althome": return "alt+home"
  if t == "altend": return "alt+end"
  if t == "altdelete": return "alt+delete"
  if t == "cmdleft" or t == "superleft": return "cmd+left"
  if t == "cmdright" or t == "superright": return "cmd+right"
  if t == "cmdup" or t == "superup": return "cmd+up"
  if t == "cmddown" or t == "superdown": return "cmd+down"
  if t == "cmdhome" or t == "superhome": return "cmd+home"
  if t == "cmdend" or t == "superend": return "cmd+end"
  if t == "cmddelete" or t == "superdelete": return "cmd+delete"
  if t == "cmdbackspace" or t == "superbackspace": return "cmd+backspace"
  # Ctrl+Shift+letter: distinct from Ctrl+letter under the kitty
  # keyboard protocol (legacy terminals collapse both to one byte).
  for l in 'a' .. 'z':
    if t == "ctrlshift" & l:
      return "ctrl+shift+" & l
  # Ctrl+digit likewise kitty-only (legacy folds them per the table in
  # the DefaultShortcuts comment).
  for d in '0' .. '9':
    if t == "ctrl" & d:
      return "ctrl+" & d
    if t == "ctrlshift" & d:
      return "ctrl+shift+" & d
  if t == "ctrlshiftleft": return "ctrl+shift+left"
  if t == "ctrlshiftright": return "ctrl+shift+right"
  if t == "ctrlshiftup": return "ctrl+shift+up"
  if t == "ctrlshiftdown": return "ctrl+shift+down"
  if t == "ctrlshifthome": return "ctrl+shift+home"
  if t == "ctrlshiftend": return "ctrl+shift+end"
  if t == "backspace": return "backspace"
  if t == "tab": return "tab"
  if t == "insert": return "insert"
  if t == "delete": return "delete"
  if t == "home": return "home"
  if t == "end": return "end"
  if t == "up": return "up"
  if t == "down": return "down"
  if t == "left": return "left"
  if t == "right": return "right"
  # A bare printable is a chord step: `CtrlX>1` is the fallback spelling
  # for Ctrl+1 on terminals that drop the chord, and `CtrlX>x` is the
  # emacs exchange-point-and-mark, which readline also accepts with Ctrl
  # held on the second key (`CtrlX>CtrlX`). Both spellings land on the
  # same step (see `chordStep`).
  if t.len == 1 and t[0] in {'0'..'9'} or
      (t.len == 1 and t[0] in {'a'..'z'}): return t
  raise newException(ValueError, token)

proc parseShortcutSpec*(spec: string): seq[KeySpec] =
  ## Parse a space-separated shortcut value into internal key specs:
  ## each token is one key (alternative binding), or a chord of keys
  ## joined by `>` (kitty-style, as in `CtrlX>CtrlE`) that must be
  ## pressed in sequence. Empty string returns an empty sequence
  ## (unbind). Unknown tokens raise ValueError with the offending token.
  if spec.strip.len == 0: return
  for token in strutils.splitWhitespace(spec):
    let double = token.toLowerAscii.startsWith("double")
    var keys: seq[string] = @[]
    var parts = token.split('>')
    if parts.len > 1 and parts[^1].len == 0:
      # `Alt>` ends in the key `>` itself (readline M->): that final
      # `>` is the key, not a chord join. Fold it back onto its part.
      parts.setLen(parts.len - 1)
      parts[^1].add '>'
    for part in parts:
      if part.len == 0:
        raise newException(ValueError, token)
      keys.add normalizeKeyToken(part)
    if double and keys.len > 1:
      raise newException(ValueError, token)
    result.add (keys: keys, times: if double: 2 else: 1)

proc defaultBindings*(): Table[string, string] = DefaultShortcuts

proc applyShortcuts*(shortcuts: Table[string, string]) =
  ## Build DISPATCH/SEQCMDS/ESCMAP from a command -> spec table.
  ## Start from the built-in defaults, then apply overrides/unbinds.
  ## Must be called after `initKeyTables()`.
  var merged = DefaultShortcuts
  for cmd, spec in shortcuts:
    if spec.strip.len == 0:
      if merged.hasKey(cmd): merged.del(cmd)
    else:
      merged[cmd] = spec
  DISPATCH = CritBitTree[seq[string]]()
  KEYTIMES = initTable[string, int]()
  CHORDCMDS = initTable[seq[string], seq[string]]()
  for cmd, spec in merged:
    for ks in parseShortcutSpec(spec):
      if ks.keys.len > 1:
        if not CHORDCMDS.hasKey(ks.keys):
          CHORDCMDS[ks.keys] = @[cmd]
        elif cmd notin CHORDCMDS[ks.keys]:
          CHORDCMDS[ks.keys].add(cmd)
        continue
      let keyName = ks.keys[0]
      if DISPATCH.hasKey(keyName):
        var cmds = DISPATCH[keyName]
        if cmd notin cmds: cmds.add(cmd)
        DISPATCH[keyName] = cmds
      else:
        DISPATCH[keyName] = @[cmd]
      KEYTIMES[keyName] = max(KEYTIMES.getOrDefault(keyName, 1), ks.times)
  # Build ESCMAP and SEQCMDS from DISPATCH.
  ESCMAP = @[]
  SEQCMDS = @[]
  var escTimes = 1
  if "cancel" in merged:
    for ks in parseShortcutSpec(merged["cancel"]):
      if ks.keys.len == 1 and ks.keys[0] == "esc": escTimes = max(escTimes, ks.times)
  if "clear" in merged:
    for ks in parseShortcutSpec(merged["clear"]):
      if ks.keys.len == 1 and ks.keys[0] == "esc": escTimes = max(escTimes, ks.times)
  for keyName, cmds in DISPATCH:
    if keyName == "esc":
      for cmd in cmds:
        ESCMAP.add (cmd, escTimes)
      continue
    if KEYSEQS.hasKey(keyName):
      # One entry per sequence; handleEscape dispatches via the key name
      # so multiple commands on the same key (if a user binds them) run
      # through runCommandsForKey rather than the first CritBit match.
      SEQCMDS.add (KEYSEQS[keyName], keyName)
  # Install command callbacks into KEYMAP so the dispatcher can invoke
  # them by name. Editing commands are looked up directly by command
  # name; "esc" keys run ESCMAP separately in handleEscape.
  if CommandProcs.len == 0:
    CommandProcs = initTable[string, KeyCallback]()
    CommandProcs["cancel"] = cmdCancel
    CommandProcs["clear"] = cmdClear
    CommandProcs["quit-if-empty"] = cmdQuitIfEmpty
    CommandProcs["home"] = cmdHome
    CommandProcs["end"] = cmdEnd
    CommandProcs["left"] = cmdLeft
    CommandProcs["right"] = cmdRight
    CommandProcs["word-left"] = cmdWordLeft
    CommandProcs["word-right"] = cmdWordRight
    CommandProcs["up"] = cmdUp
    CommandProcs["down"] = cmdDown
    CommandProcs["history-previous"] = cmdHistoryPrevious
    CommandProcs["history-next"] = cmdHistoryNext
    CommandProcs["backspace"] = cmdBackspace
    CommandProcs["delete"] = cmdDelete
    CommandProcs["insert"] = cmdInsert
    CommandProcs["delete-word-left"] = cmdDeleteWordLeft
    CommandProcs["delete-to-boundary-left"] = cmdDeleteToBoundaryLeft
    CommandProcs["complete"] = cmdComplete
    CommandProcs["reverse-complete"] = cmdReverseComplete
    CommandProcs["edit-in-editor"] = cmdEditInEditor
    CommandProcs["insert-newline"] = proc(ed: var LineEditor) =
      ed.insertNewline()
    CommandProcs["select-left"] = cmdSelectLeft
    CommandProcs["select-right"] = cmdSelectRight
    CommandProcs["select-up"] = cmdSelectUp
    CommandProcs["select-down"] = cmdSelectDown
    CommandProcs["select-home"] = cmdSelectHome
    CommandProcs["select-end"] = cmdSelectEnd
    CommandProcs["select-word-left"] = cmdSelectWordLeft
    CommandProcs["select-word-right"] = cmdSelectWordRight
    CommandProcs["select-all"] = cmdSelectAll
    CommandProcs["select-buffer-start"] = cmdSelectBufferStart
    CommandProcs["select-buffer-end"] = cmdSelectBufferEnd
    CommandProcs["buffer-start"] = cmdBufferStart
    CommandProcs["buffer-end"] = cmdBufferEnd
    CommandProcs["cut"] = cmdCut
    CommandProcs["copy"] = cmdCopy
    CommandProcs["paste"] = cmdPaste
    CommandProcs["yank"] = cmdYank
    CommandProcs["yank-pop"] = cmdYankPop
    CommandProcs["yank-last-arg"] = cmdYankLastArg
    CommandProcs["delete-word-right"] = cmdDeleteWordRight
    CommandProcs["delete-to-boundary-right"] = cmdDeleteToBoundaryRight
    CommandProcs["delete-to-eol"] = cmdDeleteToEol
    CommandProcs["delete-to-bol"] = cmdDeleteToBol
    when defined(posix):
      CommandProcs["suspend"] = cmdSuspend
    CommandProcs["transpose-chars"] = cmdTransposeChars
    CommandProcs["undo"] = cmdUndo
    CommandProcs["redo"] = cmdRedo
    CommandProcs["revert-line"] = cmdRevertLine
    CommandProcs["isearch-backward"] = cmdIsearchBackward
    CommandProcs["isearch-forward"] = cmdIsearchForward
    CommandProcs["nonincremental-search-backward"] = cmdNonincSearchBackward
    CommandProcs["nonincremental-search-forward"] = cmdNonincSearchForward
    CommandProcs["history-begin"] = cmdHistoryBegin
    CommandProcs["history-end"] = cmdHistoryEnd
    CommandProcs["transpose-words"] = cmdTransposeWords
    CommandProcs["upcase-word"] = cmdUpcaseWord
    CommandProcs["downcase-word"] = cmdDowncaseWord
    CommandProcs["capitalize-word"] = cmdCapitalizeWord
    CommandProcs["set-mark"] = cmdSetMark
    CommandProcs["exchange-point-and-mark"] = cmdExchangePointAndMark
    CommandProcs["quoted-insert"] = cmdQuotedInsert
    CommandProcs["char-search"] = proc(ed: var LineEditor) = cmdCharSearch(ed, false)
    CommandProcs["char-search-backward"] = cmdCharSearchBackward
    CommandProcs["delete-horizontal-space"] = cmdDeleteHorizontalSpace
    CommandProcs["tab-insert"] = cmdInsertTab
  CommandProcsAll = CommandProcs
  when not defined(posix):
    CommandProcsAll["suspend"] = proc(ed: var LineEditor) = discard
  for cmd, cb in CommandProcsAll:
    KEYMAP["cmd:" & cmd] = cb
  cancelWatchSnapshot = cancelWatchBytes()

proc ctrlDigitReported*(): bool =
  ## Whether this terminal reports Ctrl+digit as a key of its own: the
  ## Windows console (translated in-process) and POSIX terminals that
  ## speak the kitty keyboard protocol or xterm modifyOtherKeys do;
  ## Apple's Terminal.app and Alacritty implement neither and drop the
  ## chord before it reaches the pty. The UI then names the `CtrlX>N`
  ## fallback, which every terminal delivers as two ordinary keys.
  when defined(windows):
    consoleKeyRecords()
  else:
    getEnv("TERM_PROGRAM").toLowerAscii notin ["apple_terminal", "alacritty"]

proc runCommandList(ed: var LineEditor, cmds: seq[string]): bool =
  ## Run an ordered command list. Deterministic order: clear before
  ## cancel so a key bound to both (ESC and CtrlC by default) clears
  ## when the line has text and cancels when empty; a key bound only to
  ## cancel always cancels. While an ongoing request holds the prompt
  ## (cancelTurnsNow) a bound cancel key interrupts instead, draft or
  ## not: the app preserves the draft across the interrupt. Returns
  ## true if at least one command acted.
  var ordered: seq[string] = @[]
  if "cancel" in cmds and cancelTurnsNow():
    ordered.add "cancel"
  else:
    if "clear" in cmds: ordered.add "clear"
    if "cancel" in cmds: ordered.add "cancel"
  for cmd in cmds:
    if cmd != "clear" and cmd != "cancel": ordered.add cmd
  var ran = false
  for cmd in ordered:
    case cmd
    of "cancel":
      cmdCancel(ed); ran = true
    of "clear":
      if ed.line.text.len > 0:
        cmdClear(ed); ran = true; break
    else:
      if CommandProcsAll.hasKey(cmd):
        CommandProcsAll[cmd](ed); ran = true
  result = ran

proc runCommandsForKey*(ed: var LineEditor, keyName: string): bool =
  ## Run the commands bound to `keyName`. Returns true if at least one
  ## command was dispatched. Raises InputCancelled / EOFError as the
  ## commands dictate.
  if not DISPATCH.hasKey(keyName): return false
  # Any key press retires the transient notice the previous one left; the
  # command's own repaint then paints it away.
  ed.clearEditorNotice()
  let cmds = DISPATCH[keyName]
  # Consecutive-press requirement: DoubleCtrlC / DoubleESC set times=2.
  let minTimes = KEYTIMES.getOrDefault(keyName, 1)
  if ed.lastKeyName == keyName: inc ed.keyCount
  else: ed.keyCount = 1
  ed.lastKeyName = keyName
  if ed.keyCount < minTimes:
    # Swallow the pending press; repaint so the user sees feedback.
    fullRedraw(ed)
    return true
  result = runCommandList(ed, cmds)

type
  ChordState {.pure.} = enum csNone, csPrefix, csExact

func chordStepFold(step: string): string =
  ## Canonical form of a chord step after the first one: readline chords
  ## are pressed with or without Ctrl on the second key (`Ctrl-X x` and
  ## `Ctrl-X C-x` run the same command), so a ctrl+letter step folds to
  ## the bare letter. Nothing else folds. The first step never folds: a
  ## chord must still start on the key its spec names, so `x>y` cannot
  ## start on Ctrl-X.
  if step.len == 6 and step.startsWith("ctrl+"):
    return step[5 .. ^1]
  step

proc chordPrefix(buf, chord: seq[string]; fold: bool): bool =
  ## Whether `buf` is `chord`'s opening steps. `fold` compares later
  ## steps through `chordStepFold`, the second chance after a literal
  ## comparison failed.
  if buf.len > chord.len: return false
  for i in 0 ..< buf.len:
    if i == 0:
      if buf[0] != chord[0]: return false
    else:
      let (a, b) =
        if fold: (chordStepFold(buf[i]), chordStepFold(chord[i]))
        else: (buf[i], chord[i])
      if a != b: return false
  true

proc matchChord(buf: seq[string]; chords: seq[seq[string]]; fold: bool): int =
  ## Index into `chords` of the chord `buf` matches exactly, or of the
  ## first chord it is a proper prefix of; -1 for a dead end. An exact
  ## match wins over a longer chord's prefix, so `A>B` fires even when
  ## `A>B>C` also exists.
  var prefix = -1
  var i = 0
  for chord in chords:
    if chordPrefix(buf, chord, fold):
      if buf.len == chord.len: return i
      if prefix < 0: prefix = i
    inc i
  prefix

proc chordState(buf: seq[string]; matched: var seq[string]): ChordState =
  ## Classify `buf` against CHORDCMDS: an exact chord (its steps land in
  ## `matched`), a proper prefix of one (keep waiting), or no match (dead
  ## end). Steps are compared literally first, then with Ctrl folded off a
  ## second-key letter.
  let chords = toSeq(CHORDCMDS.keys)
  for fold in [false, true]:
    let idx = matchChord(buf, chords, fold)
    if idx < 0: continue
    matched = chords[idx]
    return if matched.len == buf.len: csExact else: csPrefix
  csNone

proc chordStarts(name: string): bool =
  for chord in CHORDCMDS.keys:
    if chord[0] == name: return true
  false

proc dispatchKeyName*(ed: var LineEditor, name: string): bool =
  ## Chord-aware dispatch door for a named key. A key that starts or
  ## continues a chord is consumed by the chord state machine: its own
  ## single-key commands are deferred. A completion that matches no chord
  ## is swallowed, like an emacs prefix key. Returns true when the key
  ## was consumed by a chord step or dispatched to commands.
  if ed.chordBuf.len > 0:
    ed.chordBuf.add name
    var matched: seq[string] = @[]
    case chordState(ed.chordBuf, matched)
    of csExact:
      let cmds = CHORDCMDS[matched]
      ed.chordBuf = @[]
      ed.lastKeyName = ""
      ed.keyCount = 1
      result = runCommandList(ed, cmds)
    of csPrefix:
      result = true
    of csNone:
      ed.chordBuf = @[]
      result = true
    return result
  if chordStarts(name):
    ed.chordBuf = @[name]
    ed.lastKeyName = ""
    ed.keyCount = 1
    return true
  runCommandsForKey(ed, name)

var configuredShortcuts*: Table[string, string]
  ## Command -> spec table set by config.nim after parsing the
  ## [shortcuts] section. Read-only after startup; every thread that
  ## calls initKeyTables() picks it up, so the input thread and wizard
  ## share the same bindings without locks.

func keyDisplayName*(key: string): string =
  ## Human label for an internal key name: "ctrl+g" -> "Ctrl-G",
  ## "esc" -> "Esc", "ctrl+@" -> "Ctrl-@", "shift+enter" ->
  ## "Shift-Enter".
  if key.len == 0: return ""
  for part in key.split('+'):
    if part.len == 0: continue
    let p =
      case part
      of "ctrl": "Ctrl"
      of "alt": "Alt"
      of "shift": "Shift"
      of "cmd", "super": "Cmd"
      else:
        if part.len == 1: part.toUpperAscii
        else: part[0].toUpperAscii & part[1 .. ^1]
    if result.len > 0: result.add '-'
    result.add p

proc shortcutSpec*(command: string): string =
  ## The active key spec for `command`: the user's `[shortcuts]` value
  ## when the config set one (an empty value is an explicit unbind), the
  ## built-in default otherwise. Both tables are read-only once the
  ## input thread starts, so any thread may ask.
  if configuredShortcuts.hasKey(command): configuredShortcuts[command]
  else: DefaultShortcuts.getOrDefault(command, "")

proc keyLabel*(command: string): string =
  ## Display label of the first plain (single-press) key bound to
  ## `command` in the active table -- "Ctrl-G", "Ctrl-O", "Esc" -- or
  ## "" when it has none (unbound, or reachable only through a chord).
  ## The ask card and the retry notice name their keys from here, so a
  ## user override shows up in the hints instead of the default.
  let spec = shortcutSpec(command)
  if spec.strip.len == 0: return ""
  for ks in parseShortcutSpec(spec):
    if ks.keys.len == 1 and ks.times == 1:
      return keyDisplayName(ks.keys[0])

var selfInsertHook*: proc(ed: var LineEditor, c1: int): bool {.closure.}
  ## Installed by threecode/vim when vi editing is active. Called for
  ## each printable byte before the readline self-insert path; returning
  ## true consumes the byte. A plain (shared) global rather than a
  ## threadvar: the hook itself dispatches on per-thread vi state, and
  ## it is assigned once at startup before input threads exist.

var askPendingHook*: proc(): bool {.closure.}
  ## Installed by the prompt runtime: true while a sandbox ask is waiting
  ## for an answer, one card generation at a time. While it is, ESC is
  ## the card's key (see `runEscCommands`) instead of the line's. A plain
  ## global for the same reason as `selfInsertHook`: assigned once,
  ## before the input thread exists.

proc askPending(): bool =
  ## Whether an answerable ask owns the keys right now.
  askPendingHook != nil and askPendingHook()

proc denyOnEsc(): bool =
  ## Whether ESC answers a displayed ask (the `deny` command is bound to
  ## it). Respects user overrides: moving `deny` off ESC or unbinding it
  ## leaves ESC its readline meaning.
  DISPATCH.hasKey("esc") and "deny" in DISPATCH["esc"]

proc runEscCommands(ed: var LineEditor) =
  ## Run ESCMAP commands. Default: ESC clears a non-empty line (adding
  ## the text to history) and cancels only an empty one - unless an
  ## ongoing request holds the prompt (cancelTurnsNow), when it cancels
  ## outright. Double-ESC requires two presses. Unbound ESC still
  ## cancels (historical). While a sandbox ask card waits, ESC answers
  ## it (`deny`): one key answers the displayed request, and the draft,
  ## its cursor and its selection are left exactly as they were.
  if askPending() and denyOnEsc():
    discard runCommandList(ed, @["deny"])
    return
  if runCommandsForKey(ed, "esc"): return
  cmdCancel(ed)

proc cancelWatchBytes*(): set[uint8] =
  ## Derive the set of raw bytes the cancel watchers should recognise
  ## from the currently active shortcuts. Includes ESC (27) when either
  ## cancel or clear is bound to ESC, and the first byte of any bound
  ## single-byte key.
  result = {}
  for keyName, cmds in DISPATCH:
    if keyName == "esc":
      if "cancel" in cmds or "clear" in cmds:
        result.incl(27'u8)
    elif keyName == "ctrl+c":
      if "cancel" in cmds or "clear" in cmds:
        result.incl(3'u8)
    elif keyName == "ctrl+d":
      if "quit-if-empty" in cmds:
        result.incl(4'u8)
  # Fallback: if dispatch is empty (before init), keep the legacy bytes.
  if result == {}:
    result = {3'u8, 27'u8}

proc initKeyTables*() =
  ## ``KEYNAMES``, ``KEYSEQS`` and ``KEYMAP`` are thread-local because
  ## display code may temporarily override callbacks. New input threads
  ## therefore must populate their own copies before reading keys.
  if KEYMAP.hasKey("ctrl+c") and KEYSEQS.hasKey("left"):
    # Main thread already has the module-level KEYMAP entries, so the
    # populate path is skipped. cmd:* entries still come from applyShortcuts.
    if not KEYMAP.hasKey("cmd:up"):
      applyShortcuts(configuredShortcuts)
    return
  KEYNAMES[1]    = "ctrl+a"
  KEYNAMES[2]    = "ctrl+b"
  KEYNAMES[3]    = "ctrl+c"
  KEYNAMES[4]    = "ctrl+d"
  KEYNAMES[5]    = "ctrl+e"
  KEYNAMES[6]    = "ctrl+f"
  KEYNAMES[7]    = "ctrl+g"
  KEYNAMES[8]    = "ctrl+h"
  KEYNAMES[9]    = "tab"
  KEYNAMES[10]   = "ctrl+j"
  KEYNAMES[11]   = "ctrl+k"
  KEYNAMES[12]   = "ctrl+l"
  KEYNAMES[13]   = "ctrl+m"
  KEYNAMES[14]   = "ctrl+n"
  KEYNAMES[15]   = "ctrl+o"
  KEYNAMES[16]   = "ctrl+p"
  KEYNAMES[17]   = "ctrl+q"
  KEYNAMES[18]   = "ctrl+r"
  KEYNAMES[19]   = "ctrl+s"
  KEYNAMES[20]   = "ctrl+t"
  KEYNAMES[21]   = "ctrl+u"
  KEYNAMES[22]   = "ctrl+v"
  KEYNAMES[23]   = "ctrl+w"
  KEYNAMES[24]   = "ctrl+x"
  KEYNAMES[25]   = "ctrl+y"
  KEYNAMES[26]   = "ctrl+z"
  KEYNAMES[31]   = "ctrl+_"
  KEYNAMES[0]    = "ctrl+@"
  KEYNAMES[29]   = "ctrl+]"

  KEYSEQS["up"]         = @[27, 91, 65]
  KEYSEQS["down"]       = @[27, 91, 66]
  KEYSEQS["right"]      = @[27, 91, 67]
  KEYSEQS["left"]       = @[27, 91, 68]
  KEYSEQS["home"]       = @[27, 91, 72]
  KEYSEQS["end"]        = @[27, 91, 70]
  KEYSEQS["insert"]     = @[27, 91, 50, 126]
  KEYSEQS["delete"]     = @[27, 91, 51, 126]
  KEYSEQS["shift+left"]  = @[27, 91, 49, 59, 50, 68]
  KEYSEQS["shift+right"] = @[27, 91, 49, 59, 50, 67]
  KEYSEQS["shift+up"]    = @[27, 91, 49, 59, 50, 65]
  KEYSEQS["shift+down"]  = @[27, 91, 49, 59, 50, 66]
  KEYSEQS["shift+home"]  = @[27, 91, 49, 59, 50, 72]
  KEYSEQS["shift+end"]   = @[27, 91, 49, 59, 50, 70]
  KEYSEQS["ctrl+shift+left"]  = @[27, 91, 49, 59, 54, 68]
  KEYSEQS["ctrl+shift+right"] = @[27, 91, 49, 59, 54, 67]
  KEYSEQS["ctrl+shift+home"]  = @[27, 91, 49, 59, 54, 72]
  KEYSEQS["ctrl+shift+end"]   = @[27, 91, 49, 59, 54, 70]
  KEYSEQS["ctrl+left"]   = @[27, 91, 49, 59, 53, 68]
  KEYSEQS["ctrl+right"]  = @[27, 91, 49, 59, 53, 67]
  KEYSEQS["ctrl+home"]   = @[27, 91, 49, 59, 53, 72]
  KEYSEQS["ctrl+end"]    = @[27, 91, 49, 59, 53, 70]
  KEYSEQS["ctrl+delete"]  = @[27, 91, 51, 59, 53, 126]
  KEYSEQS["shift+delete"]  = @[27, 91, 51, 59, 50, 126]

  KEYMAP["backspace"] = proc(ed: var LineEditor) = ed.deletePrevious()
  KEYMAP["delete"]    = proc(ed: var LineEditor) = ed.deleteNext()
  KEYMAP["insert"]    = proc(ed: var LineEditor) =
    ed.mode = if ed.mode == mdInsert: mdReplace else: mdInsert
  KEYMAP["down"]      = proc(ed: var LineEditor) =
    let p0 = ed.line.position
    ed.visualDown()
    if ed.line.position == p0: ed.historyNext()
  KEYMAP["up"]        = proc(ed: var LineEditor) =
    let p0 = ed.line.position
    ed.visualUp()
    if ed.line.position == p0: ed.historyPrevious()
  KEYMAP["ctrl+n"]    = proc(ed: var LineEditor) = ed.historyNext()
  KEYMAP["ctrl+p"]    = proc(ed: var LineEditor) = ed.historyPrevious()
  KEYMAP["left"]      = proc(ed: var LineEditor) = ed.back()
  KEYMAP["right"]     = proc(ed: var LineEditor) = ed.forward()
  KEYMAP["ctrl+b"]    = proc(ed: var LineEditor) = ed.back()
  KEYMAP["ctrl+f"]    = proc(ed: var LineEditor) = ed.forward()
  KEYMAP["ctrl+u"]    = proc(ed: var LineEditor) = ed.deleteToBol()
  KEYMAP["ctrl+a"]    = proc(ed: var LineEditor) = ed.goToStart()
  KEYMAP["ctrl+e"]    = proc(ed: var LineEditor) = ed.goToEnd()
  KEYMAP["home"]      = proc(ed: var LineEditor) = ed.goToStart()
  KEYMAP["end"]       = proc(ed: var LineEditor) = ed.goToEnd()
  KEYMAP["ctrl+w"]    = proc(ed: var LineEditor) = ed.deleteWordLeft()
  KEYMAP["alt+b"]     = proc(ed: var LineEditor) = ed.wordLeft()
  KEYMAP["alt+f"]     = proc(ed: var LineEditor) = ed.wordRight()
  KEYMAP["alt+h"]     = proc(ed: var LineEditor) = ed.deleteToBoundaryLeft()
  KEYMAP["ctrl+c"]    = proc(ed: var LineEditor) =
    # Ctrl-C clears the line if text is present, otherwise cancels.
    # While an ongoing request holds the prompt (cancelTurnsNow) it
    # cancels regardless of the draft: the app preserves the draft
    # across the interrupt.
    if ed.line.text.len > 0 and not cancelTurnsNow():
      ed.clearLine()
    else:
      ed.canceled = true
      raise newException(InputCancelled, "")
  when defined(posix):
    KEYMAP["ctrl+z"]  = proc(ed: var LineEditor) =
      ed.write "\n\e[?2004l"
      ed.write kittyKeyboardOff
      if ed.painter != nil:
        ed.write "\x1b[?25h"
      resetAttributes()
      stdout.flushFile()
      requestBackground()
      ed.write "\e[?2004h"
      ed.write kittyKeyboardOn
      if ed.painter != nil:
        ed.write "\x1b[?25l"
      ed.renderRow = 0
      fullRedraw(ed)
  applyShortcuts(configuredShortcuts)

# ---------- Completion ----------

proc complCurrentWord(ed: LineEditor): string =
  let position = ed.line.position
  let words = ed.line.text[0 ..< position].split({' ', '\n'})
  if words.len > 0: words[^1] else: ""

proc complAdvance(ed: var LineEditor; offset: int) =
  ## Move completion by `offset` steps (+1 forward, -1 backward).
  ## Completion is text-only; never byte-delete through attachment labels.
  if ed.attachments.len > 0: return
  ## Initialises state on first call; cycles on subsequent calls.
  ## A unique match inserted at the end of the line gains a trailing
  ## space (shell-style) so command args can be typed straight away;
  ## directory completions already end in `/` and are left alone so
  ## completion keeps descending into them.
  if ed.completionCallback.isNil: return
  let word = ed.complCurrentWord()
  # Fresh cycle: user just typed a new prefix
  if ed.complIndex < 0 or ed.complIndex >= ed.complMatches.len or word != ed.complMatches[ed.complIndex]:
    ed.complPrefix = word
    ed.complMatches = ed.completionCallback(ed)
      .filterIt(it.toLowerAscii.startsWith(ed.complPrefix.toLowerAscii))
    if ed.complMatches.len == 0:
      ed.complIndex = -1
      return
    var extended = false
    if ed.complMatches.len == 1 and not ed.completionExtendCallback.isNil:
      let prefix = ed.complPrefix.toLowerAscii
      for extra in ed.completionExtendCallback(ed, ed.complMatches):
        if extra.toLowerAscii.startsWith(prefix) and extra notin ed.complMatches:
          ed.complMatches.add(extra)
          extended = true
    ed.complIndex = 0
    if ed.complPrefix.len > 0:
      for _ in 0 ..< ed.complPrefix.len: ed.deletePrevious()
    ed.insertText(ed.complMatches[0])
    if not extended and ed.complMatches.len == 1 and
        ed.line.position == ed.line.text.len and
        ed.complMatches[0].len > 0 and ed.complMatches[0][^1] != '/':
      ed.insertText(" ")
    return
  # Continue existing cycle
  if ed.complMatches.len == 0: return
  let oldIdx = ed.complIndex
  var nextIdx = oldIdx + offset
  if offset > 0 and nextIdx >= ed.complMatches.len and
      not ed.completionExtendCallback.isNil:
    let prefix = ed.complPrefix.toLowerAscii
    let before = ed.complMatches.len
    for extra in ed.completionExtendCallback(ed, ed.complMatches):
      if extra.toLowerAscii.startsWith(prefix) and extra notin ed.complMatches:
        ed.complMatches.add(extra)
    if ed.complMatches.len > before:
      nextIdx = before
  ed.complIndex = (nextIdx + ed.complMatches.len) mod ed.complMatches.len
  for _ in 0 ..< ed.complMatches[oldIdx].len: ed.deletePrevious()
  ed.insertText(ed.complMatches[ed.complIndex])

proc completeLine*(ed: var LineEditor) =
  ## Tab: insert the first match; each further Tab cycles forward. The
  ## keystroke that breaks the cycle is NOT intercepted: it flows through
  ## the normal readLineWith dispatch on the next iteration, so Enter
  ## submits and any other key acts immediately on the completed line.
  ed.complAdvance(+1)

proc reverseCompleteLine*(ed: var LineEditor) =
  ed.complAdvance(-1)

# ---------- Bracketed paste ----------

proc readBracketedPaste(ed: var LineEditor): string =
  # Read characters until the bracketed paste end sequence ESC [ 201 ~
  # The previous implementation built the entire string and used
  # `endsWith` on each iteration, which can be inefficient for large
  # pastes. Here we detect the terminator by checking the last five
  # characters directly, avoiding a full scan each loop.
  # Accumulation stops at MaxBufferBytes (the insert itself is capped
  # too): the bytes are still drained so the pty queue empties, but a
  # runaway paste can never grow memory without bound. The terminator
  # is tracked in its own tail window so detection survives the cap.
  const endSeq = "\e[201~"
  const endLen = endSeq.len
  var tail = ""
  var capped = false
  withMutateUnlocked(ed):
    while true:
      let b = ed.getCh()
      if b < 0:
        break
      if not capped:
        if result.len >= MaxBufferBytes:
          capped = true
        else:
          result.add b.chr
      tail.add b.chr
      if tail.len > endLen:
        tail = tail[tail.len - endLen ..< tail.len]
      if tail == endSeq:
        # Remove the terminator and return the paste content. Only the
        # uncapped run can end with it: past the cap nothing was appended.
        if not capped and result.len >= endLen:
          result.setLen(result.len - endLen)
        break

proc stdinHasByteNow*(): bool =
  ## Return true if stdin has at least one byte available right now
  ## (0ms poll). Used to detect paste bursts: when bytes arrive with
  ## no inter-byte gap, we're in a paste, and a newline should be
  ## treated as part of the paste rather than as submit.
  if pollStdinNowHook != nil:
    return pollStdinNowHook()
  when defined(posix):
    if isatty(0.cint) != 0:
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, 0.cint)
      return r > 0 and (pfd.revents and POLLIN) != 0
  when defined(windows):
    # Pipe stdin: byte-burst probe so a piped newline submits on arrival
    # rather than waiting for a later key that never comes.
    if not stdinConsole():
      return pipeByteReady()
  false

# Terminal reply sequences (`CSI ... final`) the editor must never see:
# DSR cursor reports (final 'R', both `CSI row;col R` and the DECXCPR
# `CSI ? row;col R` form) and primary/secondary DA replies (final 'c').
# They arrive unsolicited whenever anything queries the terminal while the
# persistent reader owns stdin; without filtering they surface as phantom
# keystrokes (the terminaldbg probe hit this live).
var replyCaptureHook*: proc(bytes: string) {.closure.}

template consumeTerminalReplyImpl*(readByteExpr: untyped): string =
  ## With the leading ESC already read, consume a terminal reply sequence
  ## if one follows. Returns the reply bytes, or "" when the input is
  ## anything else — consumed bytes are replayed via `pushedBack`, and the
  ## leading ESC is left for the caller to return. `readByteExpr` is an
  ## expression yielding the next byte (int, -1 on none); callers gate on
  ## `stdinHasByteNow()` before each read so it never blocks mid-burst.
  var replyAcc {.gensym.} = ""
  block scan:
    if not stdinHasByteNow(): break scan
    let b1 = readByteExpr
    if b1 < 0: break scan
    if b1 != '['.ord:
      pushedBack.addFirst(b1)  # Alt chord / SS3: replay, not ours
      break scan
    replyAcc = "\x1b["
    var isReply {.gensym.} = false
    while replyAcc.len < 24 and stdinHasByteNow():
      let c = readByteExpr
      if c < 0: break
      replyAcc.add c.chr
      if c.chr in {'R', 'c'}:
        isReply = true
        break
      if not (c.chr in {'0'..'9'} or c.chr in {';', '?'}):
        break  # some other CSI final byte: not a reply we own
    # A reply is `CSI [?] digits[;digits...] R|c`. Modified arrows
    # share final 'R' (CSI 1;5R = Ctrl+Right), so validate the body
    # shape, not just the final byte.
    if isReply:
      let body = replyAcc[2 ..< ^1]
      for i, ch in body:
        let okDigit = ch in {'0'..'9'}
        let okSep = ch == ';' and i > 0
        let okPriv = ch == '?' and i == 0
        if not (okDigit or okSep or okPriv):
          isReply = false
          break
    if not isReply:
      for i in countdown(replyAcc.high, 1):
        pushedBack.addFirst(replyAcc[i].ord.int)
      replyAcc = ""
  replyAcc

template noteReplyCaptured*(reply: string) =
  if replyCaptureHook != nil:
    replyCaptureHook(reply)

proc terminalHasPendingInput*(): bool =
  ## Return whether stdin has a pending byte that could be the tail of an
  ## ESC-prefixed escape sequence. Polls briefly for burst-delivered
  ## sequences (Alt chords, CSI/SS3 function keys), then peeks at the
  ## byte. A bare Escape (no byte within the poll window) reports no
  ## tail so `handleEscape` cancels; any byte that arrives — including
  ## printable Alt-chord letters — is stashed and reported as a tail.
  when defined(windows):
    # Same contract as the POSIX branch below, through the record reader:
    # wait one burst window for a translatable byte; a bare ESC (no second
    # byte in time) reports no tail. Bytes already translated sit in
    # `vtPending`, so the peek is exact for split CSI sequences; on a pipe
    # PeekNamedPipe is the readiness probe.
    if termPeeked >= 0:
      return true
    if not stdinConsole():
      return pipeByteReady()
    if consoleKeyRecords():
      if consoleFillVt(EscapeTailPollMs.cint):
        return vtPending.len > 0 and isEscapeTailByte(vtPending[0])
    return false

  when defined(posix):
    if isatty(0.cint) != 0:
      var pfd: TPollfd
      pfd.fd = 0.cint
      pfd.events = POLLIN
      let r = poll(addr pfd, 1.Tnfds, EscapeTailPollMs.cint)
      if r > 0 and (pfd.revents and POLLIN) != 0:
        var ch: char
        if posix.read(0.cint, addr ch, 1) == 1:
          if inputInterceptHook != nil and inputInterceptHook(ch.ord.int):
            return false
          if ch == '\x1b':
            let reply = consumeTerminalReplyImpl:
              var b2: char
              if posix.read(0.cint, addr b2, 1) == 1: b2.ord.int else: -1
            if reply.len > 0:
              noteReplyCaptured(reply)
              return false
          termPeeked = ch.ord.int
          return isEscapeTailByte(ch.ord.int)
      return false
  true

# ---------- readLine driver ----------

proc initEditor*(mode = mdInsert, historySize = 256, historyFile: string = ""): LineEditor =
  result.mode = mode
  result.history = historyInit(historySize, historyFile)
  result.width = 80
  result.contPrompt = "  "
  result.escPutback = -1
  result.selAnchor = -1
  result.chordBuf = @[]
  result.attachmentStore = newDraftAttachmentStore()
  result.killRing = initDeque[string]()
  result.undoStack = initDeque[EditorSnapshot]()
  result.redoStack = initDeque[EditorSnapshot]()
  result.prefillCursor = -1
  result.isearchSavedAnchor = -1

proc resetForRead(ed: var LineEditor, prompt: string, hidechars: bool) =
  ed.discardLiveAttachments()
  ed.historyFlush()
  ed.isearchSavedAttachments = @[]
  if ed.prefillText.len > 0 or ed.prefillAttachments.len > 0:
    let restored = ed.prefillAttachments
    if ed.attachmentStore != nil:
      var retained = 0
      for span in restored:
        if not ed.attachmentStore.retain(span.attachment.id, daoDraft):
          for index in 0 ..< retained:
            discard ed.attachmentStore.release(
              restored[index].attachment.id, daoDraft)
          raise newException(ValueError, "attachment draft is no longer available")
        inc retained
    ed.line = Line(text: ed.prefillText,
      position: if ed.prefillCursor >= 0: ed.prefillCursor else: ed.prefillText.len)
    ed.attachments = restored
    ed.line.position = ed.nearestAttachmentBoundary(ed.line.position)
    ed.prefillText = ""
    ed.prefillCursor = -1
    ed.releasePrefillAttachments()
  else:
    ed.line = Line(text: "", position: 0)
    ed.attachments = @[]
    ed.releasePrefillAttachments()
  ed.prompt = prompt
  if ed.contPrompt.len == 0:
    ed.contPrompt = "  "
  ed.promptW = visualCols(prompt)
  ed.contPromptW = visualCols(ed.contPrompt)
  ed.renderRow = 0
  ed.echoRows = 0
  ed.submitted = false
  ed.renderSuffix = ""
  ed.renderSuffixCursor = false
  ed.pendingCaret = false
  ed.notice = ""
  ed.noticeDeadline = 0.0
  ed.canceled = false
  ed.eof = false
  ed.hidechars = hidechars
  ed.prevRowSpans = @[]
  ed.complIndex = -1
  ed.complMatches = @[]
  ed.complPrefix = ""
  ed.selAnchor = -1
  ed.chordBuf = @[]
  # New session: vi (threecode/vim) starts every line in insert mode,
  # like readline's vi-mode. The sentinel c1 = -1 tells the installed
  # self-insert hook a fresh read is beginning.
  if selfInsertHook != nil:
    discard selfInsertHook(ed, -1)
  clearUndo(ed)
  ed.isearchActive = false
  if ed.getWidth != nil:
    let w = ed.getWidth()
    if w > 0: ed.width = w

proc modifiedKeyName(base: string; modParam: int): string =
  ## CSI modifier parameter (1 + bitmask) -> key name for a nav/edit
  ## key: 2 shift, 3 alt, 5 ctrl, 6 ctrl+shift, 9 cmd (super on macOS).
  case modParam
  of 2: "shift+" & base
  of 3: "alt+" & base
  of 5: "ctrl+" & base
  of 6: "ctrl+shift+" & base
  of 9: "cmd+" & base
  else: ""

proc handleIsearchKey(ed: var LineEditor; c1: int): bool

func kittyKeyBase(key: int): string =
  ## Map a Unicode/kitty/modifyOtherKeys key codepoint to the internal
  ## key name base used by DISPATCH/KEYMAP.
  case key
  of 2: "insert"
  of 3: "delete"
  of 7: "home"
  of 8: "end"
  of 127: "backspace"
  of 29, 93: "]"
  of 46: "."
  of 47: "/"
  of 48..57: $key.char
  of 57399..57408: $(48 + (key - 57399)).char  # kitty numpad KP_0..KP_9
  of 60: "<"
  of 64: "@"
  of 62: ">"
  of 65..90: $(key + 32).char  # uppercase ASCII from modifyOtherKeys+Shift
  of 95: "_"
  of 97..122: $key.char
  else: ""

proc optionVPasteBinding*(): bool =
  ## Whether raw macOS Option-V may alias the active Alt-V paste binding.
  ## Custom maps remain authoritative: moving or unbinding paste also moves
  ## or removes this compatibility alias. It is not a separate command.
  when defined(macosx):
    DISPATCH.hasKey("alt+v") and "paste" in DISPATCH["alt+v"]
  else:
    false

proc dispatchKittyKey(ed: var LineEditor, nums: seq[int];
                      baseLayoutKey = 0) =
  ## Decode a kitty keyboard protocol `CSI <key> ; <mods> u` report (or an
  ## xterm modifyOtherKeys `CSI 27 ; <mods> ; <key> ~` report mapped to the
  ## same `(key, mods)` pair) into a key name and dispatch it. Modifier
  ## bits (param minus 1): 1 shift, 2 alt, 4 ctrl, 8 super (the Command
  ## key on macOS). Plain Enter, Tab, text, and plain arrows keep their
  ## legacy encodings under the disambiguate flag, so they never arrive
  ## here unless reported by modifyOtherKeys.
  when defined(macosx):
    # Option-V can be reported by its composed keysym instead of physical V.
    # Handle it before base-key lookup, which intentionally ignores non-ASCII.
    if nums.len > 0 and nums[0] == 0x221A:
      let optionBits = (if nums.len > 1: nums[1] else: 1) - 1
      if (optionBits and 2) != 0 and (optionBits and 4) == 0 and
          optionVPasteBinding() and not ed.sensitiveInput() and
          not ed.isearchActive:
        discard dispatchKeyName(ed, "alt+v")
        return
  if nums.len == 0: return
  let key = nums[0]
  let bits = (if nums.len > 1: nums[1] else: 1) - 1
  let modMask = bits and 0x0F
  if ed.isearchActive:
    if key == 27 and modMask == 0:
      isearchAccept(ed)
      return
    if modMask == 4:
      let low = if key in 65..90: key + 32 else: key
      case low
      of 103:  # Ctrl-G: abort isearch
        isearchAbort(ed)
        return
      of 114:  # Ctrl-R: step backward
        discard handleIsearchKey(ed, 18)
        return
      of 115:  # Ctrl-S: step forward
        discard handleIsearchKey(ed, 19)
        return
      of 119:  # Ctrl-W: pull word into query
        discard handleIsearchKey(ed, 23)
        return
      else: discard
    isearchAccept(ed)
  if key == 27:
    if modMask == 0:
      runEscCommands(ed)
    return
  if key == 13:
    var name = ""
    if (bits and 1) != 0: name = "shift+enter"
    elif (bits and 2) != 0: name = "alt+enter"
    elif (bits and 4) != 0: name = "ctrl+enter"
    if name.len > 0:
      discard dispatchKeyName(ed, name)
    return
  if key == 9:
    discard dispatchKeyName(ed,
      if (bits and 1) != 0: "shift-tab" else: "tab")
    return
  var base = ""
  if key == 32:
    # Shift+Space stays a space: kitty-protocol terminals report it as
    # `CSI 32;2 u` (space has no shifted glyph to send as text), and
    # modifyOtherKeys sends `CSI 27;2;32 ~`. Keep other modifiers (such
    # as Alt+Space = set-mark) flowing into key dispatch below.
    if bits == 0 or bits == 1:
      ed.printChar(32)
      return
    base = "space"
  else:
    base = kittyKeyBase(key)
    if base.len == 0 and baseLayoutKey > 0:
      base = kittyKeyBase(baseLayoutKey)
    if base.len == 0: return    # F-keys, keypad-enter, etc.: nothing bound
  var prefix = ""
  if (bits and 4) != 0: prefix.add "ctrl+"
  if (bits and 2) != 0: prefix.add "alt+"
  if (bits and 8) != 0: prefix.add "cmd+"
  if prefix.len == 0 and (bits and 1) != 0:
    prefix = "shift+"          # shift+delete and friends
  var name = prefix & base
  if (bits and 4) != 0 and (bits and 1) != 0 and (bits and 2) == 0 and
      (bits and 8) == 0:
    # ctrl+shift+letter is a distinct key under this protocol. When nothing
    # binds the distinct name, the shift bit drops and the press keeps its
    # readline ctrl+letter meaning, so C-S-e still ends the line on a
    # kitty-protocol terminal.
    if dispatchKeyName(ed, "ctrl+shift+" & base):
      return
    name = "ctrl+" & base
  # Same dispatch + KEYMAP fallback the legacy control-byte path uses:
  # a binding that lives only in KEYMAP (never registered as a command)
  # must not silently die under the kitty protocol. This exact hole is
  # how Ctrl-Z stopped backgrounding on kitty-protocol terminals.
  if not dispatchKeyName(ed, name) and KEYMAP.hasKey(name):
    KEYMAP[name](ed)

proc hasPendingEscapeTail(ed: LineEditor): bool =
  ## POSIX terminals send a bare Escape with the same leading byte used
  ## by arrow-key CSI sequences. Wait briefly for a tail byte; if none
  ## arrives, treat it as a standalone cancel key.
  # An embedded editor (tests, harnesses) supplies its own pending-byte
  # probe via `hasPendingInput`; the fat prompt on Windows passes none,
  # and the fallback used to be `true` (a phantom tail), so ESC fell
  # through to a blocking read for a second byte that never comes and
  # froze the input thread until the next keystroke. Both fallbacks are
  # honest now: the POSIX poll and the console record peek.
  if ed.hasPendingInput != nil:
    ed.hasPendingInput()
  else:
    terminalHasPendingInput()

proc handleEscape*(ed: var LineEditor, c1: int): bool =
  ## Process a single escape sequence starting just after the leading
  ## prefix byte ``c1`` (POSIX: ESC = 27; Windows console: 0 or 224 for
  ## extended keys). Returns ``true`` if the sequence requested a submit
  ## (Shift+Enter / Alt+Enter — these now insert a real newline rather
  ## than backslash-continuation).
  if c1 == 27 and not ed.hasPendingEscapeTail():
    # Bare ESC: dispatch via configured ESCMAP instead of hardcoded
    # cancel.  If ESC is unbound, fall back to historical cancel.
    # With a chord prefix pending, ESC abandons the chord instead of
    # clearing the line.
    if ed.chordBuf.len > 0:
      ed.chordBuf = @[]
      return false
    runEscCommands(ed)
    return false

  template escCh(retries: int = 3): int =
    block:
      var r = ed.getCh()
      if r < 0 and ed.deferSubmit:
        for _ in 0 ..< retries:
          r = ed.getCh()
          if r >= 0:
            break
      r

  template acceptIsearchIfActive() =
    if ed.isearchActive:
      isearchAccept(ed)

  let c2 = escCh()
  if c2 < 0:
    ed.canceled = true
    raise newException(InputCancelled, "")
  # Two-byte sequences. On Windows legacy consoles arrows / nav keys
  # arrive as ``[224, X]`` (``[0, X]`` for a few function keys); the
  # pair codes map straight onto the same command names the VT grammar
  # uses, so both console modes dispatch identically. On POSIX KEYSEQS
  # values are 3+ bytes so the SEQCMDS match below is a no-op there.
  var s = @[c1.Key, c2.Key]
  for (seq, keyName) in SEQCMDS:
    if s == seq:
      acceptIsearchIfActive()
      discard dispatchKeyName(ed, keyName)
      return false
  when defined(windows):
    if c1 == 224 or c1 == 0:
      let pairName =
        case c2
        of 72: "up"
        of 80: "down"
        of 77: "right"
        of 75: "left"
        of 71: "home"
        of 79: "end"
        of 82: "insert"
        of 83: "delete"
        else: ""
      if pairName.len > 0:
        acceptIsearchIfActive()
        discard dispatchKeyName(ed, pairName)
        return false
  if s == KEYSEQS["left"]:   acceptIsearchIfActive(); ed.back();             return false
  if s == KEYSEQS["right"]:  acceptIsearchIfActive(); ed.forward();          return false
  if s == KEYSEQS["up"]:     acceptIsearchIfActive(); KEYMAP["up"](ed);      return false
  if s == KEYSEQS["down"]:   acceptIsearchIfActive(); KEYMAP["down"](ed);    return false
  if s == KEYSEQS["home"]:   acceptIsearchIfActive(); ed.goToStart();        return false
  if s == KEYSEQS["end"]:    acceptIsearchIfActive(); ed.goToEnd();          return false
  if s == KEYSEQS["delete"]: acceptIsearchIfActive(); ed.deleteNext();       return false
  if s == KEYSEQS["insert"]: acceptIsearchIfActive(); KEYMAP["insert"](ed);  return false
  # Everything below is POSIX-specific (ESC + CR for Alt/Shift+Enter,
  # CSI ``ESC [`` sequences, XMod, bracketed paste, kitty
  # extensions). Windows' 0/224 prefixes have no further structure.
  if c1 != 27: return false
  if c2 == 13:
    acceptIsearchIfActive()
    discard dispatchKeyName(ed, "alt+enter")
    return false
  # Alt+<key> two-byte sequences: ESC followed by the key's byte.
  # A real Alt chord arrives as a burst so `hasPendingEscapeTail` saw
  # the letter as a tail and routed us here; a bare Escape (human-paced)
  # already canceled at the top of this proc.
  const StructuralTail = {91, 79, 48..57, 126, 92, 93, 94, 95}
    ## Second bytes that introduce a longer structural escape sequence
    ## (CSI ``[``, SS3 ``O``, xterm/kitty digit-``~`` tails, etc.). These
    ## have explicit handlers below and must NOT be treated as Alt-chord
    ## letters even though they fall in the printable range.
  var altName: string
  if c2 == 8: altName = "alt+h"        # Ctrl+Alt+H = ESC + backspace byte
  elif c2 == 32: altName = "alt+space"   # M-SPC (set-mark)
  elif c2 in 32..126 and c2 notin StructuralTail:
    altName = "alt+" & c2.char.toLowerAscii
  if altName.len > 0:
    if ed.isearchActive:
      isearchAccept(ed)
    if dispatchKeyName(ed, altName):
      return false
    if KEYMAP.hasKey(altName):
      KEYMAP[altName](ed)
      return false
    # ESC + printable letter with no KEYMAP binding: treat the ESC as a bare
    # cancel and put the letter back so the readLine loop prints it instead
    # of swallowing it. Structural tails (CSI, SS3, digit/~) fall through to
    # their own handlers below.
    ed.escPutback = c2
    ed.canceled = true
    raise newException(InputCancelled, "")
  if c2 == 93:  # OSC: `ESC ] ... (BEL | ESC \\)`
    # A terminal control reply (e.g. the OSC 11 background-color answer)
    # that arrived after the app stopped listening for it. It is not user
    # input: swallow the whole sequence so it never repaints the prompt as
    # a ghost `]11;rgb:...` line. Terminated by BEL or ST (ESC backslash);
    # read until either, bounded so a malformed tail can't hang the read.
    var prev = -1
    for _ in 0 ..< 128:
      let ch = escCh()
      if ch < 0: break
      if ch == 7: break                          # BEL
      if prev == 27 and ch == 92: break          # ST: ESC \
      prev = ch
    return false
  if c2 == 91:  # CSI
    let c3 = escCh(25)
    if c3 < 0: return false
    s.add c3.Key
    for (seq, keyName) in SEQCMDS:
      if s == seq:
        acceptIsearchIfActive()
        discard dispatchKeyName(ed, keyName)
        return false
    if s == KEYSEQS["right"]:  acceptIsearchIfActive(); ed.forward(); return false
    if s == KEYSEQS["left"]:   acceptIsearchIfActive(); ed.back();    return false
    if s == KEYSEQS["up"]:     acceptIsearchIfActive(); KEYMAP["up"](ed);   return false
    if s == KEYSEQS["down"]:   acceptIsearchIfActive(); KEYMAP["down"](ed); return false
    if s == KEYSEQS["home"]:   acceptIsearchIfActive(); ed.goToStart(); return false
    if s == KEYSEQS["end"]:    acceptIsearchIfActive(); ed.goToEnd();   return false
    if c3 == 90:
      acceptIsearchIfActive()
      # Shift+Tab: reverse completion
      discard dispatchKeyName(ed, "shift-tab")
      return false
    if c3 in 48..57:
      # Numeric CSI: `Pm[:Ps...] ; Pm[:Ps...]` parameters then a final byte.
      # Legacy `~` keys, xterm modifyOtherKeys, bracketed paste, modified
      # arrows, and kitty CSI u reports (with optional `:` subparameters
      # for shifted/base-layout keys and event types) all share this shape,
      # so parse once and dispatch on (params, final).
      var nums: seq[int]
      var subs: seq[seq[int]]
      var curSubs: seq[int]
      var n = 0
      var haveNum = false
      var ch = c3
      while true:
        if ch >= 48 and ch <= 57:
          n = n * 10 + (ch - 48)
          haveNum = true
        elif ch == 58:
          curSubs.add(if haveNum: n else: 0)
          n = 0
          haveNum = false
        elif ch == 59:
          curSubs.add(if haveNum: n else: 1)
          nums.add curSubs[0]
          subs.add curSubs
          curSubs = @[]
          n = 0
          haveNum = false
        else:
          break
        ch = escCh()
        if ch < 0: return false
      if haveNum or curSubs.len > 0:
        curSubs.add(if haveNum: n else: 0)
        nums.add curSubs[0]
        subs.add curSubs
      let first = if nums.len > 0: nums[0] else: -1
      case ch
      of 117:
        # kitty keyboard protocol: `CSI <key>[:<shifted>[:<base>]] ; <mods>[:<event>] u`
        # Event type 3 is a key release; ignore it so keys never double-fire.
        if subs.len >= 2 and subs[1].len >= 2 and subs[1][1] == 3:
          return false
        let baseLayout =
          if subs.len >= 1 and subs[0].len >= 3: subs[0][2] else: 0
        dispatchKittyKey(ed, nums, baseLayout)
        return false
      of 65, 66, 67, 68, 72, 70:
        if ed.isearchActive: isearchAccept(ed)
        # `CSI [1 ;] <mod> <dir>`: modified (or explicit-1 plain)
        # arrows / home / end. The bare `CSI <dir>` forms already
        # matched the plain KEYSEQS comparisons above.
        let dirName =
          case ch
          of 65: "up"
          of 66: "down"
          of 67: "right"
          of 68: "left"
          of 72: "home"
          else: "end"
        if first == 1 and nums.len == 1:
          discard dispatchKeyName(ed, dirName)
          return false
        if first == 1 and nums.len == 2:
          let keyName = modifiedKeyName(dirName, nums[1])
          if keyName.len > 0:
            discard dispatchKeyName(ed, keyName)
            return false
          # Unbound modified key: fall back to the plain key's binding
          # (a terminal that reports a modifier the user never asked for
          # should not strand the arrow).
          discard dispatchKeyName(ed, dirName)
          return false
        return false
      of 126:
        case first
        of 200:
          if ed.isearchActive: isearchAccept(ed)
          # bracketed paste start: ESC [ 200 ~
          ed.chordBuf = @[]  # a paste abandons any pending chord prefix
          let paste = readBracketedPaste(ed)
          ed.pasteBracketedPayload(paste)
          return false
        of 2:
          if ed.isearchActive: isearchAccept(ed)
          discard dispatchKeyName(ed, "insert")
        of 3:
          if ed.isearchActive: isearchAccept(ed)
          # `CSI 3 ; <mod> ~`: (modified) delete
          if nums.len == 2:
            let keyName = modifiedKeyName("delete", nums[1])
            if keyName.len > 0:
              discard dispatchKeyName(ed, keyName)
          else:
            discard dispatchKeyName(ed, "delete")
        of 27:
          # xterm modifyOtherKeys: ESC [ 27 ; <mod> ; <key> ~
          # Same keycode + (1 + modifier bitmask) encoding as kitty CSI u,
          # so route through `dispatchKittyKey` (handles Ctrl+1/2/4/5/8/9,
          # Shift+Enter, Shift+Space, Ctrl+letter, Alt+letter, etc.).
          if nums.len == 3:
            dispatchKittyKey(ed, @[nums[2], nums[1]])
        else: discard  # page keys, F-keys: nothing bound
        return false
      else:
        return false  # unknown CSI: swallow
    return false
  return false

proc handleIsearchKey(ed: var LineEditor; c1: int): bool =
  ## One keystroke while a search is active. True = consumed by the
  ## search. False = the search has ended (accept or abort) and the key
  ## should process itself against the resulting buffer: Enter accepts
  ## and then submits, exactly like readline's RET.
  if c1 == 27:
    if not ed.hasPendingEscapeTail():
      isearchAccept(ed)
      return true
    # Escape sequence (arrows, Alt+key, or kitty/modifyOtherKeys ESC/Ctrl-G/
    # Ctrl-R/Ctrl-S/Ctrl-W): let `handleEscape` decode it before deciding
    # whether to stay in isearch or accept and act on the recalled match.
    return false
  if c1 == 7:  # C-g
    isearchAbort(ed)
    return true
  if c1 == 18 or c1 == 19:  # C-r / C-s: step, flipping direction
    if ed.isearchNoninc:
      ed.isearchForward = (c1 == 19)
      isearchPaint(ed)
      return true
    ed.isearchForward = (c1 == 19)
    isearchStep(ed)
    return true
  if c1 == 8 or c1 == 127:  # backspace: shrink the query, exit when empty
    if ed.isearchQuery.len > 0:
      var cut = ed.isearchQuery.len - 1
      while cut > 0 and
          (byte(ed.isearchQuery[cut]) and 0xC0'u8) == 0x80'u8:
        dec cut
      ed.isearchQuery.setLen cut
      isearchQueryChanged(ed)
    else:
      isearchAccept(ed)
    return true
  if c1 == 23:  # C-w: pull the word before the match into the query
    var p = ed.line.position
    while p > 0 and ed.line.text[p - 1] in {' ', '\t', '\n'}: dec p
    let wend = p
    while p > 0 and ed.line.text[p - 1] notin {' ', '\t', '\n'}: dec p
    if wend > p:
      ed.isearchQuery.add ed.line.text[p ..< wend]
      isearchQueryChanged(ed)
    return true
  if c1 == 10 or c1 == 13:  # Enter
    if ed.isearchNoninc:
      isearchStep(ed)
      isearchAccept(ed)
      return true
    isearchAccept(ed)
    return false
  if c1 in PRINTABLE:
    ed.isearchQuery.add c1.char
    isearchQueryChanged(ed)
    return true
  if c1 >= 0x80:
    var buf = ""
    buf.add c1.char
    let n = expectedSeqLen(c1)
    for _ in 1 ..< n:
      let b = ed.getCh()
      if b >= 0 and (b and 0xC0) == 0x80:
        buf.add b.char
      else:
        if b >= 0: ed.escPutback = b
        return true
    ed.isearchQuery.add buf
    isearchQueryChanged(ed)
    return true
  # Anything else ends the search keeping the shown match, then acts
  # on the buffer itself: readline terminates on any unowned control
  # key (ENDSRCH_CHAR) and re-executes it, so Right/Left recall the
  # match for editing instead of snapping back to the draft.
  isearchAccept(ed)
  return false

proc readLineWith*(ed: var LineEditor, prompt: string,
                   getCh: GetChProc, write: WriteProc,
                   hidechars = false, noHistory = false,
                   getWidth: WidthProc = nil,
                   hasPendingInput: HasPendingInputProc = nil): string =
  ## Pluggable form of ``readLine``. Provides the same behavior as
  ## ``readLine`` but with explicit IO procs so tests can drive the
  ## editor against a fake terminal.
  initKeyTables()
  ed.getCh = getCh
  ed.write = write
  ed.getWidth = getWidth
  ed.hasPendingInput = hasPendingInput
  defer:
    # Leave ed.getCh, ed.write, ed.getWidth, ed.hasPendingInput set:
    # the wizard and the input thread both overwrite them on their next
    # readLineWith, and nilling them here races with a concurrent
    # fullRedraw or getCh call in the other thread (the nil fn pointer
    # is observable to the other thread's redraw, which then calls
    # through nil).
    discard
  resetForRead(ed, prompt, hidechars)
  # Bracketed paste is enabled by the caller (the input thread
  # enables once in its termios setup; the test-only `readLine`
  # enables once after its own termios setup) and disabled on
  # process exit by `restoreTerminal` (registered as an exit
  # proc). The per-read toggle used to live here but was
  # idempotent noise — the host terminal only cares whether
  # bracketed paste is on or off at the moment a paste arrives,
  # and we want it on for the entire editor lifetime so the
  # shell doesn't briefly see a literal `[200~…[201~` sequence
  # between the disable (in the old defer) and the next read's
  # enable.
  fullRedraw(ed)
  applyShortcuts(configuredShortcuts)
  var c1: int
  var putback = -1
  # Repaint + show caret. Used to clear a just-cancelled deferred-submit
  # suffix when the keystroke handler itself did not redraw (no-op arrow,
  # insert toggle, unknown byte). Handlers that DO redraw already show the
  # caret via the postRedraw hook, so this only runs for the no-redraw paths.
  proc paintIfCleared(ed: var LineEditor; cleared: var bool) =
    if cleared:
      cleared = false
      fullRedraw(ed)
      # Standalone (painter-less) callers still use the physical cursor;
      # the interactive app keeps it hidden all session and draws the
      # caret cell instead.
      if ed.painter == nil:
        ed.write "\x1b[?25h"
  while true:
    var suffixJustCleared = false
    if ed.escPutback >= 0:
      c1 = ed.escPutback
      ed.escPutback = -1
    elif putback >= 0:
      c1 = putback
      putback = -1
    else:
      while true:
        try:
          c1 = ed.getCh()
          break
        except IOError:
          if consumeResizePending():
            fullRedraw(ed)
            continue
          raise
    if c1 == wizardSentinel:
      # The input thread is signalling a modal wizard wants the
      # editor. Yield this readLineWith so the wizard can start.
      raise newException(WizardSwitched, "")
    if c1 < 0:
      ed.eof = true
      raise newException(EOFError, "")
    # Serialize editor mutation + redraw with the background render threads
    # (spinner/barTick) that read the same editor state under the terminal
    # write lock. The mutation below (ed.line.text, ed.renderSuffix, ...) is
    # otherwise unsynchronized with those readers and corrupts the heap.
    callHook(ed.preMutate, ed)
    try:
      if ed.isearchActive:
        if handleIsearchKey(ed, c1):
          paintIfCleared(ed, suffixJustCleared)
          continue
      if c1 == 10 or c1 == 13:
        # Hidden-mode (api key) paste burst detection: when a newline
        # arrives immediately after other bytes (no inter-byte gap),
        # it's part of a paste, not an Enter press. Drop it so the
        # user doesn't submit a truncated key. Real Enter has a human
        # pause before it — pollStdinNow() catches paste bursts only.
        if hidechars and ed.line.text.len > 0 and stdinHasByteNow():
          continue
        if ed.deferSubmit:
          ed.submitted = true
          callHook(ed.onSubmit, ed)
          fullRedraw(ed)
          if not noHistory and not hidechars:
            ed.historyAdd()
          ed.historyFlush()
          continue
        parkAtEnd(ed)
        ed.selAnchor = -1
        if not noHistory and not hidechars:
          ed.historyAdd()
        ed.historyFlush()
        ed.submitted = true
        return ed.line.text
      if ed.pendingCaret:
        # Typing after a queued submit cancels the queue but keeps the
        # buffered text and cursor position, so the new keystroke edits in
        # place rather than starting over. Drop the pending glyph, restore
        # the native caret, and recompute the editor height from the text
        # alone (the suffix is gone). State only: no redraw here. The
        # keystroke handler below (printChar, deletePrevious, etc.) already
        # calls fullRedraw, so painting now would clear-and-repaint the
        # whole footer region twice per keystroke. On terminals without
        # DEC 2026 synchronized output that double clear is visible as a
        # per-keystroke flash. Defer the single repaint to the handler; if
        # the byte is ignored (no handler redraws), paint once below.
        #
        # Design contract: a prompt queued during a turn shows the
        # hourglass. Cancelling the current turn with Ctrl-C or a bare ESC
        # must send that queued prompt as the next user message, not drop
        # it. So cancel keys raise InputCancelled *before* the teardown
        # below drops the queue. If the user does not want it sent they
        # delete the queued text first (any editing keystroke runs the
        # teardown, cancels the queue, and lets them edit or clear the
        # line before interrupting).
        if c1 == 27 and askPending() and denyOnEsc():
          # A displayed ask card owns ESC: deny the request and leave the
          # queued submit and the draft alone.
          discard runCommandList(ed, @["deny"])
          paintIfCleared(ed, suffixJustCleared)
          continue
        if c1 == 3 or (c1 == 27 and not ed.hasPendingEscapeTail()):
          ed.canceled = true
          raise newException(InputCancelled, "")
        ed.pendingCaret = false
        ed.renderSuffix = ""
        ed.renderSuffixCursor = false
        callHook(ed.onCancelDeferredSubmit, ed)
        ed.echoRows = totalRows(ed.line.text, ed.promptW, ed.contPromptW,
                                max(2, ed.width))
        suffixJustCleared = true
      if ed.chordBuf.len > 0 and (c1 == 10 or c1 == 13 or c1 in PRINTABLE):
        # Any printable extends a pending prefix: `CtrlX>1` is the
        # universal spelling of Ctrl+1 (terminals that drop Ctrl+digit
        # still send Ctrl-X and the digit), and `CtrlX>x` spells the
        # emacs exchange-point-and-mark. A printable the chord does not
        # take is a dead end and is swallowed, the way an emacs prefix
        # key behaves.
        if c1 in PRINTABLE:
          if dispatchKeyName(ed, $char(c1)):
            paintIfCleared(ed, suffixJustCleared)
            continue
        # Enter (and any other byte) can never extend a chord: abandon
        # the pending prefix and swallow the key.
        ed.chordBuf = @[]
        continue
      if c1 == 8 or c1 == 127:
        # Backspace at the buffer's left edge has nothing to delete
        # backward, but the host may hold a queued line above it:
        # backspace joins the two (deleting the newline between them,
        # file-editing style). The hook prepends the queued text, drops
        # its rows, and repaints inside the keystroke's lock window.
        if ed.chordBuf.len == 0 and
            (ed.line.text.len == 0 or ed.line.position == 0) and
            ed.onBackspaceAtJoin != nil and ed.onBackspaceAtJoin(ed):
          paintIfCleared(ed, suffixJustCleared)
          continue
        if dispatchKeyName(ed, "backspace"):
          paintIfCleared(ed, suffixJustCleared)
          continue
        continue
      if c1 == 9:
        if dispatchKeyName(ed, "tab"):
          paintIfCleared(ed, suffixJustCleared)
          continue
        continue
      if c1 == 0xE2 and optionVPasteBinding() and not ed.sensitiveInput() and
          not ed.isearchActive and ed.chordBuf.len == 0:
        # macOS Option-V composes U+221A before the editor sees a key chord.
        # Recognize only that complete raw rune, never runes inside bracketed
        # paste (which has its own reader) or quoted insert (its own reader).
        var buf = ""
        buf.add c1.char
        let n = expectedSeqLen(c1)
        var bad = n != 3
        if not bad:
          withMutateUnlocked(ed):
            for _ in 1 ..< n:
              let b = ed.getCh()
              if b >= 0 and (b and 0xC0) == 0x80:
                buf.add b.char
              else:
                putback = b
                bad = true
                break
        if not bad and buf == "√":
          discard dispatchKeyName(ed, "alt+v")
        elif not bad:
          ed.insertText(buf)
        paintIfCleared(ed, suffixJustCleared)
        continue
      if c1 in PRINTABLE:
        if hidechars:
          ed.line.text.add c1.chr
          inc ed.line.position
          ed.write "*"
        else:
          if selfInsertHook != nil and selfInsertHook(ed, c1):
            paintIfCleared(ed, suffixJustCleared)
            continue
          ed.printChar(c1)
        continue
      if c1 in ESCAPES:
        discard handleEscape(ed, c1)
        paintIfCleared(ed, suffixJustCleared)
        continue
      if c1 in CTRL:
        let name =
          if c1 >= 0 and c1 <= 31: KEYNAMES[c1] else: ""
        if name.len > 0:
          if dispatchKeyName(ed, name):
            paintIfCleared(ed, suffixJustCleared)
            continue
          if KEYMAP.hasKey(name):
            KEYMAP[name](ed)
            paintIfCleared(ed, suffixJustCleared)
            continue
      # Multi-byte UTF-8: decode the full sequence and insert it.
      if c1 >= 0x80:
        var buf = ""
        buf.add c1.char
        let n = expectedSeqLen(c1)
        var bad = n == 0
        if n > 1:
          withMutateUnlocked(ed):
            for _ in 1 ..< n:
              let b = ed.getCh()
              if b >= 0 and (b and 0xC0) == 0x80:
                buf.add b.char
              else:
                putback = b
                bad = true
                break
        # Only commit a complete sequence; a truncated one would leave a
        # malformed (invalid-UTF-8) buffer that breaks rune walking.
        if not bad: ed.insertText(buf)
        paintIfCleared(ed, suffixJustCleared)
        continue
      # Unknown byte: ignore. If we just cleared a deferred-submit suffix
      # and no handler above redrew, paint once so the suffix glyph is gone.
      paintIfCleared(ed, suffixJustCleared)
  
    finally:
      callHook(ed.postMutate, ed)
proc readLine*(ed: var LineEditor, prompt = "", hidechars = false,
               noHistory = false): string =
  let write: WriteProc = proc(s: string) =
    stdout.write s
    stdout.flushFile()
  let getWidth: WidthProc = proc(): int =
    try: terminalWidth() except CatchableError: 80
  when defined(posix):
    # Set raw mode ONCE for the whole line read; restore on exit. The
    # previous getchr() flipped termios in/out of raw mode per byte,
    # which leaves the terminal in cooked mode between reads with ECHO
    # + ICANON + ISIG. That visibly echoed paste bytes onscreen (so
    # bracketed-paste `[200~…[201~` showed up next to the api-key
    # prompt instead of being captured atomically), and could turn a
    # signal-interrupted read into a spurious EOF that aborted the
    # wizard with "3code: aborted".
    let fd = getFileHandle(stdin)
    var oldMode: Termios
    var haveOldMode = false
    if isatty(fd) != 0 and fd.tcGetAttr(addr oldMode) == 0:
      haveOldMode = true
      recordCookedMode()
      var rawMode = oldMode
      rawMode.c_iflag = rawMode.c_iflag and not Cflag(BRKINT or ICRNL or
        INPCK or ISTRIP or IXON)
      rawMode.c_cflag = (rawMode.c_cflag and not Cflag(CSIZE or PARENB)) or CS8
      rawMode.c_lflag = rawMode.c_lflag and not Cflag(ECHO or ICANON or
        IEXTEN or ISIG)
      rawMode.c_cc[VMIN] = char(1)
      rawMode.c_cc[VTIME] = char(0)
      discard fd.tcSetAttr(TCSANOW, addr rawMode)
      recordRawMode()
      # Enable bracketed paste. The production path (the input
      # thread) enables once in its termios setup; the test-only
      # `readLine` proc owns its own terminal, so it enables
      # here. `restoreTerminal` (registered as an exit proc)
      # disables on clean exit. The local `write` closure (the
      # one passed to `ed.readLineWith`) is used instead of
      # `stdout.write` directly so the bracketed-paste enable
      # flows through the same path as the rest of the editor
      # output.
      write("\x1b[?2004h")
      write(kittyKeyboardOn)
    defer:
      when defined(posix):
        if haveOldMode:
          write("\x1b[?2004l")
          write(kittyKeyboardOff)
      if haveOldMode:
        discard fd.tcSetAttr(TCSADRAIN, addr oldMode)
      clearRawMode()
    let getCh: GetChProc = proc(): int =
      stdout.flushFile()
      if pushedBack.len > 0:
        return pushedBack.popFirst()
      if termPeeked >= 0:
        result = termPeeked.int
        termPeeked = -1
        return result
      while true:
        var ch: char
        let n = posix.read(fd.cint, addr ch, 1)
        if n == 1:
          if inputInterceptHook != nil and inputInterceptHook(ch.ord.int):
            if pushedBack.len > 0:
              return pushedBack.popFirst()
            continue
          if ch == '\x1b':
            let reply = consumeTerminalReplyImpl:
              var b2: char
              if posix.read(fd.cint, addr b2, 1) == 1: b2.ord.int else: -1
            if reply.len > 0:
              noteReplyCaptured(reply)
              if pushedBack.len > 0:
                return pushedBack.popFirst()
              continue
            # Not a reply: return the leading ESC first; any tail bytes the
            # scan consumed stay at the front of pushedBack in original order.
            return 27
          return ch.ord.int
        # EINTR from SIGWINCH (and friends): retry. The outer driver
        # uses `resizePending` to redraw on the next iteration; we
        # surface EINTR as IOError so it can do that.
        if n < 0 and errno == EINTR:
          if consumeResizePending():
            markResizePending()
            raise newException(IOError, "interrupted")
          continue
        return -1
    ed.readLineWith(prompt, getCh, write, hidechars = hidechars,
                    noHistory = noHistory, getWidth = getWidth,
                    hasPendingInput = terminalHasPendingInput)
  else:
    let getCh: GetChProc = proc(): int = getchr().int
    ed.readLineWith(prompt, getCh, write, hidechars = hidechars,
                    noHistory = noHistory, getWidth = getWidth,
                    hasPendingInput = terminalHasPendingInput)

proc password*(ed: var LineEditor, prompt = ""): string =
  ed.readLine(prompt, true)

when isMainModule:
  proc test() =
    var ed = initEditor(historyFile = "")
    while true:
      let s = ed.readLine("-> ")
      stdout.writeLine "got: " & s.replace("\n", "\\n")
  test()
