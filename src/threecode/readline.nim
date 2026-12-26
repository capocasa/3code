## The readline (emacs) keymap for the line editor.
##
## This module owns the default ``[shortcuts]`` table — the command
## names and key bindings every editor session starts with. It is pure
## data on purpose: ``minline`` imports it to seed its dispatch tables,
## ``threecode/vim`` layers vi command mode over the same command
## names, and ``config.nim`` validates user overrides against the
## command vocabulary defined here. The command names mirror GNU
## readline's bindable functions (``cancel``, ``yank-pop``,
## ``isearch-backward``, ...) so bash/readline users can map their
## muscle memory one to one.
##
## The table maps command -> space-separated key list; an empty value
## unbinds. See ``docs/manual.md`` for the user-facing syntax.

import tables

const ReadlineShortcuts* = {
    # ESC and CtrlC cancel the ongoing request even when the line holds
    # a typed draft (the app preserves the draft across the interrupt);
    # at the idle prompt they clear a non-empty line (discarding the
    # text into history) and only cancel when it is empty. While a
    # sandbox ask card waits, ESC answers it (`deny`) instead of
    # touching the line: one key, one prompt, draft intact. Up/Down move
    # by visual row and fall through to history at the boundary;
    # CtrlP/CtrlN are history-only.
    "cancel": "ESC CtrlC",
    "clear": "ESC CtrlC",
    # Readline's C-d: end-of-file on an empty draft, delete the character
    # under the cursor otherwise (nothing happens at the end of a
    # nonempty draft). The provider wizard keeps its own no-op.
    "quit-if-empty": "CtrlD",
    "home": "Home CtrlA",
    "end": "End CtrlE",
    "left": "Left CtrlB",
    "right": "Right CtrlF",
    "word-left": "AltB CtrlLeft",
    "word-right": "AltF CtrlRight",
    "up": "Up",
    "down": "Down",
    "history-previous": "CtrlP",
    "history-next": "CtrlN",
    # Ctrl-H and Ctrl-I are the classic bytes for Backspace and Tab:
    # legacy terminals send 08/09 for them, and a terminal that speaks
    # the kitty keyboard protocol reports them as distinct chords
    # (`CSI 104;5u` / `CSI 105;5u`) instead. Both spellings reach the
    # same command, so the keys work everywhere.
    "backspace": "Backspace CtrlH",
    "delete": "Delete",
    "insert": "Insert",
    "delete-word-left": "CtrlW",
    "delete-to-boundary-left": "AltH",
    "suspend": "CtrlZ",
    "complete": "Tab CtrlI",
    "reverse-complete": "ShiftTab",
    "edit-in-editor": "AltE CtrlX>e",
    "insert-newline": "ShiftEnter AltEnter",
    "select-left": "ShiftLeft",
    "select-right": "ShiftRight",
    "select-up": "ShiftUp",
    "select-down": "ShiftDown",
    "select-home": "ShiftHome",
    "select-end": "ShiftEnd",
    "select-word-left": "CtrlShiftLeft",
    "select-word-right": "CtrlShiftRight",
    "select-all": "CmdA",
    "select-buffer-start": "CtrlShiftHome",
    "select-buffer-end": "CtrlShiftEnd",
    "buffer-start": "",
    "buffer-end": "",
    # Cut is app-local (no default key): Ctrl-X is the emacs prefix, and
    # a bare Ctrl-X press must not cut under the user's hands while it
    # waits for the chord's second key. Copy stays on Alt-W; the kill
    # ring (Ctrl-K/Ctrl-U/Ctrl-Y) is untouched.
    "cut": "",
    "copy": "AltW",
    # Read the platform clipboard directly. Terminal-generated bracketed
    # paste remains an independent input path. Ctrl-Q retains readline's
    # quoted-insert meaning; macOS Option-V is handled as an Alt-V alias
    # only when its composed square-root rune arrives as raw input.
    "paste": "CtrlV AltV",
    "yank": "CtrlY",
    "yank-pop": "AltY",
    "yank-last-arg": "Alt.",
    "delete-word-right": "AltD CtrlDelete",
    "delete-to-boundary-right": "",
    "delete-to-eol": "CtrlK",
    "delete-to-bol": "CtrlU",
    "transpose-chars": "CtrlT",
    "undo": "Ctrl_ Ctrl/",
    "redo": "CtrlShiftR",
    "revert-line": "AltR",
    "isearch-backward": "CtrlR",
    "isearch-forward": "CtrlS",
    "nonincremental-search-backward": "AltP",
    "nonincremental-search-forward": "AltN",
    "history-begin": "Alt<",
    "history-end": "Alt>",
    "transpose-words": "AltT",
    "upcase-word": "AltU",
    "downcase-word": "AltL",
    "capitalize-word": "AltC",
    # Ctrl-@ is NUL, which is also what a legacy terminal sends for
    # Ctrl-Space; an enhanced keyboard report names Ctrl-Space as its own
    # chord (`CSI 32;5u`). Both spellings set the mark. M-SPC keeps its
    # emacs meaning.
    "set-mark": "Ctrl@ CtrlSpace AltSpace",
    "exchange-point-and-mark": "CtrlX>x",
    "quoted-insert": "CtrlQ",
    "char-search": "Ctrl]",
    "char-search-backward": "",
    "delete-horizontal-space": "",
    "tab-insert": "",
    # The browser hard-reload analogue: retry the in-flight request now.
    # Ctrl-G is the classic "go again now" key and every terminal
    # delivers it; it acts only while a retry countdown is on screen:
    # with no wait showing the press does nothing at all (it never queues
    # the `:retry` empty submit). The sandbox ask's `allow` shares Ctrl-G;
    # while a countdown shows the allow key stands down, so one press is
    # never both. The app installs the handler.
    "retry": "CtrlG",
    # Expand/collapse the ongoing live shell viewport to a bit less than
    # the terminal height. Same Ctrl+digit story as the ask answers; the
    # app installs the handler.
    "expand-shell": "Ctrl5 Ctrl8 CtrlX>5 CtrlX>8",
    # `:show` as a key: the latest tool call expanded inline (followed
    # live while it still runs). Ctrl-O is the elision row's spelling of
    # it (every terminal delivers that byte); while a sandbox ask card
    # waits, the card's `allow-dir` owns Ctrl-O and this key stands down,
    # exactly as Ctrl-G splits retry and allow. Same Ctrl+digit story as
    # the ask answers; the app installs the handler.
    "show-last": "Ctrl6 CtrlO CtrlX>6",
    # Sandbox ask answers, armed only while an ask asks: the card's
    # answers as keys, gated on a card being on screen (the handlers
    # gate on the ask gate + the card's generation). Ctrl-G allows the
    # requested path, Ctrl-O the containing directory, Esc denies the
    # request (not the turn). While a card waits Ctrl-O answers it and
    # `show-last` stands down, so the byte is never both. Ctrl+digit and
    # the CtrlX>N chord stay as the digit aliases; the typed
    # :allow/:deny/:f remain everywhere.
    # HARD RULE (3CODE.md): these keys only ever post the decision to
    # the waiting gate. They must never submit the same-named system
    # command (no ieCommand, no activeCommandHook, no prompt fill or
    # echo), and with no ask ongoing they do nothing at all.
    "allow": "CtrlG Ctrl1 CtrlX>1",
    "allow-dir": "CtrlO Ctrl2 CtrlX>2",
    "deny": "Esc Ctrl4 CtrlX>4"
  }.toTable

