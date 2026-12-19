# Task 18 verification: documentation and final contract review

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Host: Linux amd64, Nim 2.4.4, ORC

`.3code/cyber` was not edited by this report's commands (the learnings are
appended separately). No full suite was run. `plan.md` and `CHANGELOG.md` were
not touched.

## Documentation changed

| Surface | Change |
|---|---|
| `src/threecode/prompts.nim` (`HelpText`, printed by `:help`) | `ctrl+q` is now documented as quoted-insert alone, with separate entries for `ctrl+v / alt+v` (clipboard pipeline, formats from bytes, Windows Terminal interception, macOS Option `√`, SSH), `drag / paste` (bracketed paste of one local image path, Alacritty limitation) and `[Image #N]` (one editing unit; unsent images never survive a restart) |
| `docs/manual.md` key table | Split `Ctrl+Q or Ctrl+V | insert the next key literally` into `Ctrl+Q` (quoted-insert) and `Ctrl+V or Alt+V` (clipboard pipeline with image, copied file, else text) |
| `docs/manual.md`, Selecting text | Corrected the stale claim that the clipboard read ships unbound: copy is Alt+W, paste is Ctrl+V/Alt+V, cut is still unbound, and terminal-owned paste arrives as bracketed paste |
| `docs/manual.md`, Images | New third entry point (**Paste**) and a new `### Pasting an image` section with `#### Platform notes`: helpers per OS, Windows Terminal Ctrl+V interception, macOS Option behavior, SSH limitations, Alacritty drag-and-drop limitation, formats, limits, refusal behavior, and what survives history/resume |
| `docs/reference.md` key bindings | Same split as the manual's table, with the macOS Option+V note |
| `README.md` feature line | Notes pasting or dropping an image as a third way to get one in front of the model |

Verified that the `:help` text still renders as intended by compiling a probe
that prints the new block from `HelpText` (see the output quoted below), and
that the production build still links (`nim c -d:noNotify -d:providerStub
--threads:on src/threecode.nim`, exit 0).

```text
  ctrl+v / alt+v
                paste the clipboard: a clipboard image attaches as
                [Image #N], a copied local image file attaches the same
                way, and anything else pastes as text. The format comes
                from the bytes (png, jpeg, gif, webp, bmp), never the
                file name. Windows Terminal keeps Ctrl+V for itself (its
                paste arrives as text), so alt+v is the key that reads
                images and files there; on macOS Option+V either sends
                Alt+V or composes √, which pastes too (ctrl+q √ types a
                literal one). Over SSH this machine has no clipboard
                helper: ctrl+v says so and terminal paste still delivers
                text
  drag / paste  one quoted local image path delivered by the terminal's
                bracketed paste (a file dropped on the window, or a
                pasted path) attaches as [Image #N]; prose, code and
                several paths stay text. Alacritty inserts nothing for a
                dropped file, so copy the image itself or paste its path
                as text there
  [Image #N]    one attachment at the caret: backspace, delete, word
                motion, selection, cut, undo and redo treat it as one
                unit. An unsent image never leaves this process, so a
                recalled history entry or a resumed draft keeps only
                your words
```

`docs/index.html` and `docs/htmldocs/manual.html` are generated artifacts built
outside this repository (no build script or CI step for them exists here), so
they were **not** regenerated; the markdown sources and the in-app help are
the updated surfaces.

## Contract review against `plan.md`

Every requirement was checked against the implementation and the per-task
verification reports (`docs/imgpaste-task1-baseline.md` through
`docs/imgpaste-task17-verification.md`). No requirement was found
unimplemented. The mapping:

| Plan task | Where it lives | Verification surface |
|---|---|---|
| 1 Baseline | `docs/imgpaste-task1-baseline.md` | focused editor/image tests, Linux |
| 2 Contracts (`AttachmentId`, draft values, ownership) | `src/threecode/attachments.nim`, `attachmentstorage.nim` | `test_attachment_contracts` (8), `test_attachment_storage` (12), Linux + Windows + macOS |
| 3 Content identification (PNG/JPEG/GIF/WebP/BMP, dims, magic bytes) | `src/threecode/images.nim` | `test_images` (19), Linux |
| 4 Conservative pasted-path parser | `src/threecode/pastedpaths.nim` | `test_pastedpaths` (12), Linux + Windows + macOS |
| 5 Draft storage, mutation/deletion independence, limits | `src/threecode/attachmentstorage.nim` | `test_attachment_storage` (12), Linux + Windows + macOS |
| 6 Clipboard orchestration (image > file > text; failures explicit) | `src/threecode/clipboard.nim` | `test_clipboard` (27), Linux + Windows + macOS |
| 7 Linux clipboard (Wayland, X11, xsel, CLIPBOARD only) | `clipboard_linux.nim`, `clipboard_process.nim` | `test_linux_clipboard`, real Sway + Xvfb runner 29/29 |
| 8 macOS clipboard (pasteboard, Finder refs, `pngpaste`) | `clipboard_macos.nim` | `test_macos_clipboard` (20) native on `stefani` + task 8 runner |
| 9 Windows/WSL2 clipboard (STA PowerShell, DIB to PNG) | `clipboard_windows.nim`, `clipboard_wsl.nim`, `clipboard_process_windows.nim` | `test_windows_clipboard` (7) native on `beck` + task 9 probe |
| 10 Atomic inline token editing | `minline.nim` | `test_inline_attachments` (63 Linux, 64 Windows, 67 macOS) |
| 11 Editing semantics (motion, selection, cut, undo, resize) | `minline.nim`, `vim.nim` | `test_inline_attachments`, `test_vim` (49) |
| 12 Paste keybindings (Ctrl+V, Alt+V, macOS `√`, Ctrl+Q kept) | `readline.nim`, `minline.nim`, `fatprompt/runtime.nim` | `test_inline_attachments`, `test_windows_keys` (45), native macOS/Windows in task 12 |
| 13 Drag-and-drop / bracketed paste path recognition | `minline.nim`, `pastedpaths.nim` | `test_inline_attachments`, extended shakedown turns 6-8 |
| 14 Delivery through the vision pipeline | `ui.nim` `buildUserMessage`, `threecode.nim` | `test_attach` (34), `test_vision_wire` (3), ttty + real HTTP (7) |
| 15 Capability limits and recoverable failures | `minline.nim` notices, `turns.nim` status line, `threecode.nim` refusals | `test_inline_attachments` notice suite, ttty refusal cases |
| 16 Lifecycle with conversation state | `minline.submissionText`, `runtime.nim` history and sidecar | `test_attachment_lifecycle` (8), ttty history/interrupt/sidecar cases |
| 17 Cross-platform acceptance | shakedown, clipboard runner, native VM suites | `docs/imgpaste-task17-verification.md` |
| 18 Documentation and this review | this file | `:help` probe output, production link |

Requirement-by-requirement spot checks of the wording in `plan.md` that could
have slipped through:

- "restored prompts cannot display live-looking attachment tokens without
  corresponding image data" (task 16): history and the draft sidecar now record
  `submissionText`; literal lookalike labels the user typed stay text on every
  surface, which is task 10's documented contract.
- "Confirm draft cleanup never removes persistent session images": pinned by
  `test_attachment_lifecycle` check 7 (file list, bytes and `.3log` compared
  before and after `clearEditorDraft` plus `store.close`).
- "Verify that one paste produces exactly one editor operation and never
  submits the prompt" (task 13): `test_inline_attachments` case
  `one image paste is one editor operation and EOF does not submit it`.
- "Verify that changing the clipboard, modifying the source file or deleting
  it after attachment leaves the captured image unchanged" (task 5):
  `test_attachment_storage` overwrite-then-delete case.
- "Confirm that a literal `√` inside pasted text remains text and that
  sensitive prompts never acquire attachments" (task 12): task 12's suite
  (Linux + native macOS + native Windows).
- "The entry is recorded the moment the line leaves the buffer" (history
  contract): unchanged, and now in delivered-text form.

## Discrepancies found in the final review

Three were found during task 17 and fixed there, all recorded in
`docs/imgpaste-task17-verification.md`:

1. `test_pastedpaths` was not platform-correct on Windows (POSIX-only forms
   asserted natively). Fixed with a `when defined(posix)` guard and an explicit
   Windows expectation.
2. `findResizer()` trusted `convert` on Windows, where that name resolves to
   `C:\Windows\System32\convert.exe`, so image encoding failed on a bare
   Windows host. Fixed with `legacyConvertIsMagick()`.
3. The manual and `:help` still described Ctrl+V as quoted-insert after task
   12 rebound it, and the manual claimed the clipboard read ships unbound.
   Fixed in this task.

Accepted residues, documented rather than fixed:

- A refused submission that also carried `@file` images has already encoded
  those mentions, so unreferenced `NNN.jpeg` staging files remain in the
  session image directory. They are never linked into a message and no cleanup
  path deletes session images, which is the safer side of that trade.
- History records every submitted line, including one later refused, so
  resubmitting after fixing the cause appends a second entry. Consecutive
  duplicates are dropped.
- An image in an *unsent* draft does not survive process exit: the sidecar is
  plain text, so the words survive and the token does not. An image-only draft
  leaves no sidecar at all.
- A yanked or typed `[Image #N]` is plain text by design (task 10): it renders
  like a token and delivers as words, never as an image.

## Final focused evidence for this task

| Target | Result | Log |
|---|---:|---|
| `tests/core/test_command_prefixes.nim` | **17 OK, 0 failed**, exit 0 | `testresults/imgpaste-task18-command_prefixes.log` |
| `tests/core/test_inline_attachments.nim` | **63 OK, 0 failed**, exit 0 | `testresults/imgpaste-task18-inline_attachments.log` |
| `tests/core/test_attachment_lifecycle.nim` | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task18-attachment_lifecycle.log` |
| Production build (`-d:noNotify -d:providerStub --threads:on`) | exit 0 | `testresults/imgpaste-task18-production.log` |

`tests/core/test_command_prefix.nim` still reports its pre-existing 18 OK /
10 failed in this worktree (live `.3code/cyber` answering "cybernetic mode is
already active"), as recorded in tasks 14, 15 and 16; it was not investigated.

## Genuinely unverified platform behavior

- **Live real-terminal rendering of the attachment token.** A real xterm on a
  private Xvfb display renders the app's welcome screen, prompt and transcript
  commits, but does not show its editor repaints on this host (evidence and
  replays in `docs/imgpaste-task17-verification.md` section 2). The token's
  physical rendering is therefore established by replaying the app's own bytes
  through a real xterm and by the `ttty` model, not by a live-session capture.
- **Windows Terminal / conhost interception in a physical console.** Native
  Windows evidence covers the real platform-conditional record translator,
  path handling, clipboard backend and the vision-pipeline fix; no physical
  Windows Terminal session or end-to-end Ctrl+V image paste inside the editor
  was driven.
- **macOS Terminal.app / ghostty interactive session.** Native macOS evidence
  covers the parser, storage, clipboard backend and editor logic; a physical
  Option+V press, a Finder copy and a drag into a real macOS terminal were not
  exercised here (task 8's native clipboard runner is the record for the
  pasteboard itself).
- **Alacritty drag-and-drop.** Documented as a limitation (Alacritty inserts
  nothing for a dropped file, and lacks kitty/modifyOtherKeys so some chords
  arrive as Ctrl-X sequences); not exercised in an Alacritty window here.
- **WSL2.** No WSL2 host was available; `test_clipboard` and the Linux matrix
  cover the WSL2 branch logic, and the real Sway/Xvfb runner covers the
  "interop disabled/unavailable" fallbacks, but Windows-to-WSL2 clipboard
  interoperability was not run natively.
- **Real SSH session.** The SSH limitation in the manual (no clipboard helper
  on the remote host, text-only terminal paste) is derived from the backend's
  explicit `clipboard is unavailable (no helper or display)` outcome, which the
  clipboard tests pin; no separate SSH-hosted run was performed for this task.
