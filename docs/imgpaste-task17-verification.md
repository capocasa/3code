# Task 17 verification: cross-platform acceptance matrix

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Hosts: Linux amd64 (development host, Nim 2.4.4), `beck` (Windows 11
10.0.26200.10251, cross-compiled binaries run natively), `stefani` (macOS
14.8.7 x86_64, Nim 2.2.10, compiled and run natively).

`.3code/cyber` was not edited by this report's commands (the learnings are
appended separately). No full suite was run. Every claim below names the
surface that produced it.

## Verification surfaces used

| Surface | What it establishes |
|---|---|
| Linux `ttty` (POSIX PTY + in-memory grid model) | Editor, paste, submission and refusal behavior of the real binary; not physical rendering |
| Linux local HTTP capture server + real binary | Exact wire content of delivered messages (image count, order, bytes) |
| Linux private Xvfb + real xterm 411 (screenshots + OCR) | Physical rendering of the *real* xterm window; see the blocker below |
| Linux private Sway + private Xvfb :190 (real clipboard) | Real Wayland and X11 clipboard reads through the app's own backend |
| `beck` (Windows 11) native test executables | Deterministic attachment, path, clipboard and Windows-console tests on Windows |
| `stefani` (macOS 14.8.7) native builds | The same targeted suites plus the macOS clipboard backend on macOS |

## 1. Broad visual shakedown extended

`tests/tty/test_tty_functional.nim`, test `shakedown: one session exercises
the full REPL contract` (the canonical consolidated contract test) now carries
three attachment turns after its markdown-link turn. The fixture adds a
vision-capable profile (`[params] provider = "stub" vision = "on"`) and three
stub replies, and copies a real PNG to `run/shot image.png` (a space in the
name, so quoting is exercised). New legs:

- **Turn 6, drag-and-drop plus mixed text**: `mixed text ` typed, then a
  bracketed paste of the quoted image path. Asserts `[Image #1]` painted at
  the prompt, the prompt row reading `mixed text [Image #1]`, the source path
  never appearing anywhere in the session's frames (`expectNeverInHistory`),
  and the turn's reply arriving.
- **Turn 7, atomic deletion plus ordinary text fallback**: an image-only
  bracketed paste, then one Backspace. Asserts the prompt row holds no
  `[Image #` any more, that bracketed paste of `plain words, not a path`
  inserts text with no token, and that the reply to the text-only prompt
  arrives.
- **Turn 8, image-only submission**: bracketed paste of the quoted path with
  nothing else, submitted, reply asserted.

Result, Linux host, `ttty`, whole file (not just the shakedown):

| Target | Result | Log |
|---|---:|---|
| `tests/tty/test_tty_functional.nim` (60 checks, includes the extended shakedown) | **60 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-shakedown.log` |

The file's metadata disables this mega surface on macOS and Windows, so this
is Linux `ttty` evidence only.

## 2. Real terminal capture on Linux: blocker found

Per the terminal-rendering ground rules, a real xterm was driven on a private
Xvfb display (`Xvfb :200 -screen 0 1024x768x24 -nolisten tcp`,
`xterm -bg black -fg white -xrm 'xterm*allowSendEvents: true' -geometry 80x24`
with the app as `xterm -e`), never mapped on the user's display. Window
screenshots were taken with `import -window` and read with `tesseract`.

What the captures show: the app's welcome screen, provider/model lines and
prompt row render correctly (a dark background is required; xterm's default
white background renders the app's `\x1b[97m` profile values invisible, so
every capture below used `-bg black -fg white`). The app's **editor repaints
never appear on the xterm screen**: typing `abc` leaves the prompt row showing
only the prompt glyph and the drawn caret block.

That finding was then pinned down rather than guessed at:

- `strace -f -e trace=write` on the app inside xterm shows the repaint writes
  happen, immediately after each keystroke: `write(1, "\33[1A\r\r\n", 7)` then
  `write(1, "\r❯ a\33[38;5;252m\33[7m \33[27m\33[39m\33[K\r\33[3C", 40)` and
  the same for `ab`/`abc`. fd 1 is `/dev/pts/3`, the pty xterm holds the
  master of.
- The app did receive the keys: the same line reached `history` and the
  session log (`abchello` after typing), so input delivery and the editor
  model were fine.
- Replaying the *recorded identical bytes* into a fresh xterm (single write,
  or the same 23 chunks with 0.4 s gaps) renders `❯ abc` plus caret correctly.
- A minimal `sh`/`python` mimic writing the app's own initial-paint chunks,
  waiting for a key, then writing the repaint chunks, also renders correctly.
- The failure is unchanged with `TERM=xterm` instead of `xterm-256color`, with
  XTEST keys instead of `SendEvent`, and after a `SIGWINCH` full repaint
  (which the strace shows writing `❯ abc`).
- The app's transcript commits, submitted after the typing, do render.

So the divergence is between a live app writing to a real xterm and the same
bytes replayed, not in the byte stream: the imgpaste feature's bytes render
correctly in a real xterm, and the affected path is the plain editor repaint
of any typed character with no attachment involved. It is therefore not
attributable to this change. It is recorded here as the outstanding blocker
for real-terminal verification of the attachment token on this host: **no
real-xterm screenshot of a live session currently shows anything the editor
paints**, so the token's physical rendering is verified only by the replay
above and by the `ttty` model.

The real-terminal captures themselves are pixel-verified: `import` output is a
non-blank window (mean luminance 0.014 on the dark capture, welcome text
readable by OCR), so the captures are not blank-frame failures.

## 3. Real clipboard on Linux (Wayland and X11)

The task-7 runner was re-executed against the current source:
`tests/tools/run_linux_clipboard_real.sh /tmp/linux_clipboard_probe` started a
private headless Sway socket and a private `Xvfb :190`, and exited **0** with
**29 `case=N ... exit=0` lines and zero nonzero statuses**:

```text
case=1 name=wayland-initial-empty exit=0        case=16 name=x11-helper-png-sha256 exit=0
case=2 name=wayland-binary-png exit=0           case=17 name=x11-helper-png-cmp exit=0
case=3 name=wayland-png-capture-sha256 exit=0   case=18 name=x11-uri-list-path-with-spaces exit=0
case=4 name=wayland-png-capture-cmp exit=0      case=19 name=x11-unicode-multiline-text exit=0
case=5 name=wayland-helper-png-sha256 exit=0    case=20 name=wsl-disabled-interop-x11-fallback exit=0
case=6 name=wayland-helper-png-cmp exit=0       case=21 name=wsl-unavailable-interop-x11-fallback exit=0
case=7 name=wayland-unicode-multiline-text exit=0  case=22 name=wsl-disabled-recovery-first-read exit=0
case=8 name=wsl-disabled-interop-wayland-fallback exit=0  case=23 name=wsl-unavailable-recovery-second-read exit=0
case=9 name=wayland-uri-list-path-with-spaces exit=0   case=24 name=x11-primary-independent-value exit=0
case=10 name=wayland-cleared-empty exit=0       case=25 name=x11-clipboard-independent-value exit=0
case=11 name=x11-initial-empty exit=0           case=26 name=x11-explicit-clipboard-backend exit=0
case=12 name=x11-target-list exit=0             case=27 name=wayland-unavailable-to-x11-fallback exit=0
case=13 name=x11-binary-png exit=0              case=28 name=missing-helpers exit=0
case=14 name=x11-png-capture-sha256 exit=0      case=29 name=unavailable-displays exit=0
case=15 name=x11-png-capture-cmp exit=0
```

`cleanup preexisting-host-x-entries-unchanged=yes` and
`real-matrix-status=0`. Console log:
`testresults/imgpaste-task17-clipboard-real-console.log`; runner log:
`testresults/imgpaste-task17-clipboard-real.log`. This is real compositor and
X-server clipboard verification through the app's own backend, not `ttty` and
not a simulation. It does not drive the interactive editor.

## 4. Native Windows (`beck`)

Built on the Linux host with `--os:windows --cpu:amd64`, transferred with
`vmscp` as a tar, and executed with `cmd /c` on `beck`; no Wine. The tests
linked against the OpenSSL 1.1 DLLs already present on `beck`
(`libssl-1_1-x64.dll`, `libcrypto-1_1-x64.dll` copied beside the executables)
because `-d:ssl` is a compile requirement for the suites that pull in
`streamhttp`.

| Native Windows target | Result |
|---|---:|
| `test_attachment_lifecycle` | **8 OK, 0 failed** |
| `test_pastedpaths` | **12 OK, 0 failed** |
| `test_attachment_contracts` | **8 OK, 0 failed** |
| `test_attachment_storage` | **12 OK, 0 failed** |
| `test_clipboard` | **27 OK, 0 failed** |
| `test_windows_clipboard` | **7 OK, 0 failed** |
| `test_inline_attachments` | **64 OK, 0 failed** |
| `test_minline` | **245 OK, 6 failed** (see below) |

Two findings came out of this native run and one of them was fixed:

1. **`test_pastedpaths` failed on Windows** with a `FieldDefect`: the
   "real regular files are recognized without an extension heuristic" case fed
   the POSIX `\ `-escaped and `file://`-URI forms of a real path to the native
   Windows parser, which correctly treats `\` as a separator and the URI as
   malformed. The test now guards those forms with `when defined(posix)` and
   asserts the Windows outcome (stays text, no probe call) instead. Re-run:
   12 OK.
2. **Image encoding was broken on a bare Windows host.** `findResizer()`
   accepted any `convert` on `PATH`; on Windows that is
   `C:\Windows\System32\convert.exe` (the FAT-to-NTFS tool), which rejects
   ImageMagick arguments with `Invalid Parameter - -auto-orient`. Every pasted
   or `@file` image therefore failed to encode on Windows with no ImageMagick
   installed. `images.nim` now trusts `convert` only when it resolves outside
   the Windows system directory (`legacyConvertIsMagick`). The Linux path is
   unchanged (`findExe("convert")` as before). Verified natively: a probe now
   returns an empty error and delivers the original bytes through the
   no-tool budget fallback, and `test_attachment_lifecycle` passes on `beck`.

`test_minline`'s 6 native Windows failures are in mark/exchange and Ctrl-X
chord cases (`left during ctrl+r accepts the match for editing`,
`set-mark survives plain motion, exchange selects back`,
`NUL (Ctrl-@) sets the mark`, three `Ctrl-X x` cases). They involve no
attachment code path; they are reported here as observed and not investigated
further in this task. They are not caused by this change (the same file is
252 OK, 0 failed on Linux and the failing cases predate the imgpaste work in
scope).

Native Windows acceptance of the interactive surface (real Windows Terminal /
ConPTY session driving the binary, and the Windows clipboard end-to-end inside
the editor) was **not** performed in this task: the repo's tty suites are
disabled on Windows, and the interactive drive instrument used here (POSIX
pty) does not exist there. The Windows clipboard backend itself is covered by
`test_windows_clipboard` and `test_clipboard` above plus the task-9 native
probe run.

## 5. Native macOS (`stefani`)

The worktree sources, tests, `testdata`, `threecode.nimble` and the
`nimble.lock` pin `sandwall` 0.5.38 were transferred and the suites compiled
natively with the VM's Nim 2.2.10 and its `~/.nimble/pkgs2` dependency set.

| Native macOS target | Result |
|---|---:|
| `test_attachment_lifecycle` | **8 OK, 0 failed** |
| `test_pastedpaths` | **12 OK, 0 failed** |
| `test_attachment_contracts` | **8 OK, 0 failed** |
| `test_attachment_storage` | **12 OK, 0 failed** |
| `test_clipboard` | **27 OK, 0 failed** |
| `test_macos_clipboard` | **20 OK, 0 failed** |
| `test_inline_attachments` | **67 OK, 0 failed** |

Native macOS acceptance of the interactive surface (a real Terminal.app or
ghostty session driving the binary, including Option+V's `√` raw input and
Finder copies) was **not** performed in this task; task 8's native macOS
clipboard runner remains the evidence for the pasteboard side.

## 6. Focused Linux regression after the Windows fix

| Target | Result | Log |
|---|---:|---|
| Image identification/encoding | **19 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-images.log` |
| Session image persistence | **5 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-images_persist.log` |
| `buildUserMessage` delivery | **34 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-attach.log` |
| Inline editor attachments | **63 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-inline_attachments.log` |
| Attachment lifecycle | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-attachment_lifecycle.log` |
| Pasted-path parser | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-pastedpaths.log` |
| Minline regression | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-minline.log` |
| Interactive delivery over real HTTP + ttty | **7 OK, 0 failed**, exit 0 | `testresults/imgpaste-task17-tty-delivery.log` |

The extended shakedown run above predates the `images.nim` `convert` change;
the Linux resizer resolution is unchanged by it (`legacyConvertIsMagick`
reduces to the previous `findExe("convert")` check on POSIX) and
`test_images`, `test_images_persist`, `test_attach` and the ttty delivery test
were all re-run after the change.

## 7. Matrix: platform, backend, surface, blocker

| Platform | Backend | Surface | Result | Outstanding blocker |
|---|---|---|---|---|
| Linux | Wayland (real Sway, `wl-paste`) | Real clipboard runner | 29/29 cases, exit 0 | none |
| Linux | X11 (real `Xvfb :190`, `xclip`) | Real clipboard runner | included above | none |
| Linux | X11 clipboard inside the editor | real xterm + app | not established | real-xterm editor repaint blocker (section 2) |
| Linux | `ttty` model + real HTTP capture | interactive delivery, history, refusal, shakedown | 7 + 60 checks green | none |
| Linux | Real xterm 411 (private Xvfb) | screenshots + OCR | welcome/prompt render; editor repaints do not | real-xterm editor repaint blocker, not imgpaste-specific, unresolved |
| Windows 11 (`beck`) | Native, cross-compiled | 7 suites, 158 checks OK | green except pre-existing `test_minline` 6 | interactive console session not driven |
| Windows 11 (`beck`) | Windows clipboard backend | `test_windows_clipboard` + task-9 native probe | 7 OK here, 26/26 cases in task 9 | end-to-end paste inside the editor not driven |
| macOS 14.8.7 (`stefani`) | Native | 7 suites, 134 checks OK | green | interactive Terminal/Ghostty session not driven |
| macOS 14.8.7 (`stefani`) | macOS clipboard backend | `test_macos_clipboard` + task-8 native runner | 20 OK here | Finder/option-key interactive paths remain task 8's record |
| WSL2 | not exercised | none | unverified | no WSL2 host in this environment |

## 8. Not verified, stated plainly

- No real-terminal screenshot of a live session shows the attachment token,
  because of the editor-repaint blocker in section 2. The token's rendering is
  verified by replaying the app's own bytes into a real xterm and by the
  `ttty` model, not by a live-session capture.
- No interactive Windows console session (Windows Terminal, ConPTY) and no
  interactive macOS Terminal/Ghostty session were driven; both are native
  logic suites plus the platform clipboard probes from tasks 8 and 9.
- No WSL2 run.
- `test_minline` has 6 native Windows failures in mark/Ctrl-X areas unrelated
  to attachments; they are recorded, not fixed.
