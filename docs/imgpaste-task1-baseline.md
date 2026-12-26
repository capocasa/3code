# Task 1 baseline: inline image attachments

Date: 2026-12-18  
Worktree: `/home/carlo/p/3code/dev/imgpaste` at `5e6fa8f6`  
Compiler: Nim 2.4.4, Linux amd64, ORC

No product or test source was changed. `.3code/cyber` was not edited. `plan.md` was already untracked before this task and was left untouched.

## Result

All requested focused tests passed after isolating this worktree from its parent checkouts' Nim configuration:

| Test | Result |
|---|---:|
| `tests/core/test_minline.nim` | 250 OK, 0 failed |
| `tests/core/test_images.nim` | 15 OK, 0 failed |
| `tests/core/test_attach.nim` | 26 OK, 0 failed |
| `tests/core/test_images_persist.nim` | 5 OK, 0 failed (also compiled by its `action: compile` metadata) |
| `tests/stream/test_vision_wire.nim` | 2 OK, 0 failed |
| `tests/tty/test_tty_functional.nim` | 60 OK, 0 failed; includes the existing full-REPL shakedown |

Total: **358 passing checks, 0 failures**. Raw logs are retained locally in `testresults/imgpaste-task1-*.log` (that directory is Git-ignored); this report is the visible baseline record. All six targets were rerun after moving the report into `docs/`, with the same 358/0 result.

This is a Linux PTY/model-stub baseline, not real-terminal or native Windows/macOS verification. No clipboard image behavior exists yet, so screenshot paste, copied-file paste, drag-and-drop image capture, and image editing were not testable.

## Working test configuration

A plain invocation from this worktree is currently broken by configuration inheritance, not by product code. Nim reads `/home/carlo/p/3code/config.nims` and `/home/carlo/p/3code/dev/config.nims` before this worktree's `config.nims`. Those parent files prepend their own `src` directories. The worktree also has no `nimble.paths`, so its fallback scans every installed package and can select an older Sandwall. The observed failure in `test_minline`, `test_attach`, `test_images_persist`, and `test_vision_wire` was:

```text
src/threecode/util.nim(6, 28) Error: undeclared identifier: 'msysDrivePath'
```

`test_images` passes even without isolation because it imports only `threecode/images`.

The working focused-test form is:

```sh
cd /home/carlo/p/3code/dev/imgpaste
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests \
  -d:ssl -d:testPlainHttp --noNimblePath \
  --path:/home/carlo/.nimble/pkgs2/zippy-0.10.20-fae5430d597432ea2916a6d45dee53542784d51e \
  --path:/home/carlo/.nimble/pkgs2/streamhttp-0.5.0-23fffcb82d36cb26d3f55795ae461b40ad328a66 \
  --path:/home/carlo/.nimble/pkgs2/ttty-0.5.4-d4c0160eea16f68b6e6b341cf6a22e1ea21d032d \
  --path:/home/carlo/.nimble/pkgs2/libsha-1.0-d03f6cd5cdc1ba8b4dbfeb7ed8d297acbff2f50b \
  --path:/home/carlo/.nimble/pkgs2/sandwall-0.5.38-d5d6ab45f2df6a5c454af26d46df7365c94e84e2 \
  --path:/home/carlo/.nimble/pkgs2/unicodedb-0.14.1-a9dc8cfd3c0546957d1a99d2c6ace8fc5034f330 \
  --path:/home/carlo/.nimble/pkgs2/tinotify-0.1.5-55d124b7910cf4ea5362502cb390457b2f292ea9 \
  --path:/home/carlo/.nimble/pkgs2/x11-1.2-6db9aa495a228e9e68faa80acf301f60accd8e5a \
  --path:/home/carlo/.nimble/pkgs2/ws-0.6.0-b854365c3c985dc6be7cf36337aa0d4dce7e1f33 \
  --path:/home/carlo/.nimble/pkgs2/nimdiff-0.1.0-fd980bfdb5ad74cc9c092c3f86d6ec0b70ea1d16 \
  --nimcache:/tmp/imgpaste-nimcache/TEST \
  tests/core/test_minline.nim
```

Replace the final source with `tests/core/test_images.nim`, `tests/core/test_attach.nim`, `tests/core/test_images_persist.nim`, or `tests/stream/test_vision_wire.nim`, using a distinct nimcache per test. The per-test `.nims` file is still loaded: `test_vision_wire.nims` adds `-d:httpStub`.

These dependency paths are the pins in `/home/carlo/p/3code/nimble.paths`, matching this worktree's `nimble.lock` (including Sandwall 0.5.38). They are environment-specific; on another checkout, generate a local `nimble.paths` from the lockfile rather than copying these absolute paths. Do not use an unpinned recursive package-directory scan: it selects stale duplicate packages.

### PTY shakedown command used

The TTY test and stub application were first compiled with the same flags plus `--out` and separate nimcaches. The application build additionally used `-d:noNotify -d:providerStub --threads:on`. The test binary was then run from the worktree root with the exact unittest filter:

```sh
cd /home/carlo/p/3code/dev/imgpaste
printf '%s\n' /tmp/imgpaste-baseline-bin/3code_stub > build/prebuilt-stub
/tmp/imgpaste-baseline-bin/tty_functional \
  'shakedown: one session exercises the full REPL contract'
rm build/prebuilt-stub
```

Despite the single filter, this unittest version ran the file's 60 checks; all passed. The temporary `build/prebuilt-stub` marker was removed afterward. `build/prebuilt-stub` is the supported `ensureStubBinary` override and avoids its helper re-entering the broken parent-config build. Running the test binary outside the worktree root is invalid: its helper expects `tests/tools/build_binary.sh` and test fixtures relative to cwd.

The file metadata disables this mega-suite on macOS and Windows because of known hangs. The passing Linux `ttty` result does not establish real-terminal rendering, clipboard integration, or native console behavior.

## End-to-end baseline and interfaces

### 1. Clipboard reads and writes

- `src/threecode/clipboard.nim:27` — `osc52Wrap*(s)` and `clipboardWriteOsc52*(s)` emit best-effort OSC 52 writes, capped at 96 KiB on a rune boundary.
- `src/threecode/clipboard.nim:45` — `clipboardRead*(): string` is text-only. It uses `execCmdEx`: macOS `pbpaste`; Windows `powershell -NoProfile -Command Get-Clipboard`; POSIX `wl-paste`, then `xclip -selection clipboard -o`, then `xsel --clipboard --output`. Failure, empty output, and unavailable helpers all collapse to `""`.
- There is no binary-safe read API, image/file-reference representation, timeout, exit-status distinction, input bound, or injectable backend. `execCmdEx` is shell-based and currently unbounded.
- Linux explicitly names `clipboard`, not PRIMARY. WSL2 has no `powershell.exe` branch.
- `src/threecode/minline.nim:2392` — `pasteClipboard*` already releases the editor mutation critical section with `withMutateUnlocked` around `clipboardRead`, then inserts text. Empty clipboard falls back to `ed.lastKill`; this conflicts with the new requirement that clipboard failure must not inject stale kill-ring contents.
- `src/threecode/readline.nim` — default `"paste": ""`; `"quoted-insert": "CtrlQ CtrlV"`. `src/threecode/minline.nim:3170` maps `paste` to `cmdPaste`/`pasteClipboard`. Tests at `tests/core/test_minline.nim:3033` explicitly pin current Ctrl-V and Ctrl-Q quoted-insert behavior, so task 12 must update that regression expectation deliberately.

### 2. Bracketed paste and raw input

- `src/threecode/minline.nim:3991` — `readBracketedPaste` reads through `ESC [ 201 ~`, caps payload accumulation at `MaxBufferBytes` (512 KiB), drains excess input, and runs under `withMutateUnlocked`.
- `src/threecode/minline.nim:4554` — `CSI 200 ~` calls `readBracketedPaste`; normal input normalizes CRLF/bare CR to LF and calls `ed.insertText(clean)`. Hidden input strips non-printables and writes `*` directly. There is no path recognition and no clipboard consultation.
- `src/threecode/fatprompt/runtime.nim:3743` onward enables `ESC [ ? 2004 h` once for the input-thread lifetime; `src/threecode/minline.nim:168` disables it in `restoreTerminal`. Standalone `readLine` has its own setup/teardown at `minline.nim:4925`.
- Windows console paste is separately synthesized by `consolePasteRun`/`consoleKeyVtBytes` at `minline.nim:340`; conhost can strip bracket markers. Image-path integration must cover both this route and literal bracketed payloads without double handling.

### 3. Editor state, rendering, undo, and sensitive prompts

- `src/threecode/minline.nim:729` — `Line` is only `{text: string, position: int}`; `position` is a byte offset. `LineEditor` owns text, selection, kill ring, history, and undo snapshots. There is no attachment identity or attachment-owned storage.
- `lineText*` at `minline.nim:2791` returns only `ed.line.text`. Rendering, cursor geometry, selection, word motion, delete, cut/yank, history, external-editor handoff, and `resetForRead` all derive from that string. Undo snapshots at `minline.nim:840` contain only `(text, position, selAnchor)`; there is no redo stack (`undo` documentation at `minline.nim:1927`).
- `insertText` at `minline.nim:2039` owns selection replacement, undo push, mutation hook, and redraw. `fullRedraw` at `minline.nim:1811` delegates to the installed fat-prompt painter or computes rows from text. Literal labels therefore currently have no semantic meaning; the future representation must not parse labels back into attachments.
- `resetForRead` at `minline.nim:4160` clears/restores only text and text cursor state. Cancel paths preserve drafts through `prefillText`, also text-only. History and draft sidecars are text-only (`session.nim:1623-1754`). Attachment restoration needs an explicit policy so restored text cannot look live without bytes.
- `hidechars`, `wizardMode`, and modal `wizardReadLine` share the same `LineEditor` and bracketed-paste dispatcher. Image capture must be gated to the conversation prompt, not merely added to generic `insertText` or all clipboard commands.

### 4. Thread and ownership boundaries

- The main/controller thread owns `messages`, `Session`, `Profile`, and prompt submission. `src/threecode.nim:1102-1105` publishes pointers to them as `inputMessages`, `inputSession`, `inputProfile`, and `inputEditor`.
- `src/threecode/fatprompt/runtime.nim:3276` — `inputThreadProc` is the sole persistent stdin/termios owner and mutates the live `LineEditor`. A separate GUI animation thread reads editor/footer state. Other streaming/render paths also cross these boundaries.
- `src/threecode/minline.nim:4767` wraps each key's mutation/redraw in `preMutate`/`postMutate`; runtime installs these as terminal-write acquire/release at `runtime.nim:3739`. `src/threecode/terminal.nim:30` defines the reentrant `terminalLock` and warns never to join a rendering thread while holding it.
- `withMutateUnlocked` at `minline.nim:924` is the established block-I/O escape hatch. Clipboard subprocesses, file reads, image recognition/encoding, and other slow acquisition must happen there or before reacquiring the mutation lock, never while `terminalLock` is held.
- Submission crosses from input thread to controller through `InputState.eventQueue`, guarded by `inputStateLock` (`types.nim:535`, `runtime.nim:1077`). `InputEvent` currently carries only `kind`, `text`, `echoRows`, and `echoed` (`types.nim:518`). `submitIdleLine` (`runtime.nim:3207`) and mid-turn `onSubmit` (`runtime.nim:3577`) are the producers; `pollInputEvent`/`consumeQueuedInput` (`runtime.nim:1096`, `1129`), `ui.readInput` (`ui.nim:2614`), and `handleBufferedAfterTurn` (`threecode.nim:1360`) are consumers.
- Both idle and queued/mid-turn submission must carry the same ordered attachment payload. Queue echo, backspace-to-rejoin, cancellation, and deferred commands currently manipulate only text and will need attachment-aware ownership.
- Nim ORC payloads are not freely shareable between these threads. `runtime.nim:686` documents and implements `freshString`: cross-thread handoff must make payload-fresh owned copies and perform refcount destruction in the owning critical section. An attachment handoff needs the same discipline for byte strings, sequences, and any reference-containing storage; a plain copied `seq[string]` or shared mutable draft object is insufficient.
- `inputIdleLinePending`, `inputTurnActive`, `inputModalActive`, and `replParkedAtInput` coordinate when the controller may consume input or renderers may read conversation state. Attachment cleanup must not race a queued event or a renderer still referencing draft state.

### 5. Prompt submission and vision encoding

- Idle submission: `src/threecode.nim:2010` calls `buildUserMessage(messages, line, vision=prof.vision, imgDir=sessionImageDir(session.savePath), ...)`, appends the resulting user message, saves before model I/O, echoes `line & imageAttachEcho()`, clears the text draft, and runs the turn.
- Queued submission: `src/threecode.nim:1450` repeats the same build/save/turn sequence in `handleBufferedAfterTurn`. Initial CLI prompts use `runInitialPrompt` at `threecode.nim:1637`. These are distinct call sites that must not diverge.
- `src/threecode/ui.nim:2423` — `buildUserMessage` accepts only text plus config/context values. It creates a local `seq[ImageInfo]`, calls `inlineAtFiles`, and returns either a JSON string or `imageContentBlocks`.
- `src/threecode/ui.nim:2317` — `inlineAtFiles` resolves whitespace-delimited `@path` mentions. Existing regular files with image extensions go through `encodeForVision(path, imgDir, nextImageIndex(imgDir))` only on vision profiles. Non-vision images become explanatory text; encode failures become text notes. Pasted attachments should enter this same ordered `seq[ImageInfo]`/content-block path with one combined limit, not a second encoder.
- `src/threecode/images.nim:101` — `imageDimensionsFromData` recognizes PNG/JPEG/GIF/WebP by content. `isImagePath` at line 116 is extension-only and includes BMP, but there is no BMP dimension parser. `encodeForVision` at line 173 still reads the source path and chooses fallback format partly by extension.
- Existing budgets: 190 KiB base64 per delivered image, 1280-pixel long edge, deterministic JPEG/PNG encoding through ImageMagick or `sips`, `MaxAttachPerMessage = 3` per user message (`images.nim:251`). `MaxImagesPerTurn = 4` applies separately to tool image reads in `turns.nim:2743`; it is not currently a prompt-attachment limit.
- `imageContentBlocks` emits text first, then at most three `image_url` data URIs and notes extras. `buildUserMessage` records global `lastImageAttachments`; `imageAttachEcho` is global derived state, not part of the submitted event.

### 6. Session persistence and recovery

- `sessionImageDir` at `src/threecode/session.nim:117` maps a `.3log` to a sibling `<session-id>.img` directory (or temp storage when there is no session path).
- `renderSegment` at `session.nim:1233` decodes each user-message data URI with `imageRefFromUri`, hashes the exact delivered bytes, writes `<sha-prefix>.<fmt>` under the session image directory if absent, and emits an `image path=... sha1=... fmt=... size=...` record. Base64 is not written to the transcript.
- `saveSession` at `session.nim:1578` renders image files before atomically replacing the transcript. Image staging failure raises `SessionSaveError` and preserves the prior transcript. The interactive submit wrapper reports the error but continues with the in-memory conversation (`threecode.nim:1324`).
- `loadSessionFile` at `session.nim:1885` verifies path and SHA-1, then reconstructs byte-identical data URIs using `imageDataUri`; missing/changed data becomes an `[image stale: ...]` text note.
- Persistence already copies bytes out of the wire message into content-addressed session storage. Draft capture should remain separate and disposable; only successfully built/submitted message bytes should become persistent. Draft cleanup must never remove `<session-id>.img` content.

## Attachment travel contract implied by the baseline

1. **Acquisition (input thread, mutation lock released):** backend returns a typed outcome containing owned image bytes, a file reference, text, empty, or failure. Bracketed paste remains an independent payload path.
2. **Capture (before editor insertion):** validate recognizably supported content and copy bytes into immutable draft-owned storage. Source paths and later clipboard/file changes are not ownership.
3. **Editor (input thread, terminal-write lock):** stable attachment ID plus ordered draft references travel with text editing, selection, undo/history/cancel state. Display labels are derived rendering only.
4. **Submission handoff (input thread -> controller):** transfer payload-fresh ownership and ordering through `InputEvent` under `inputStateLock`, for both idle and queued paths. Do not reconstruct attachments from prompt text.
5. **Delivery (controller thread):** resolve captured draft bytes through `encodeForVision`/`ImageInfo`, merge with `@file` images in order, enforce the shared per-message cap, and append the existing content-array user message.
6. **Persistence (controller thread):** existing `saveSession` copies delivered bytes into session-owned content-addressed storage. Only after the submitted message owns its delivered data may draft references be released.
7. **Cleanup:** cancellation, deleted/unrecoverable edits, failed submission, queue rejoin, shutdown, and process exit each need explicit draft-reference cleanup; persistent session images have a different owner and lifetime.

## Newly discovered constraints for later tasks

- Fix or deliberately supply local dependency configuration before using the repository's normal build helpers in this worktree; otherwise tests can compile a parent checkout instead of this one.
- Existing `pasteClipboard` kill-ring fallback must change for the new failure semantics, and current Ctrl-V tests encode the old binding.
- Text-only `Line`, undo, history, prefill, external-editor, draft-sidecar, queue-echo, and `InputEvent` representations are pervasive boundaries, not isolated helper details.
- Windows console paste may not contain bracket markers; POSIX bracketed paste and Windows synthesized paste need separate recognition entry points feeding one capture/editor operation.
- Hidden/modal prompts share the editor and paste parser, so conversation-only gating is mandatory.
- Cross-thread ORC ownership requires fresh payload copies, not just lock-protected aliases.
- Existing non-vision and encode-failure behavior currently degrades `@file` images to text. Pasted attachments must preserve an editable draft rather than silently inheriting that drop behavior.
- `test_images_persist.nim` is marked `action: compile`; its explicit `nim c -r` run above supplied runtime evidence in addition to the metadata's compile-only CI behavior.
- No native Windows (`beck`), macOS (`stefani`), WSL2, Wayland, X11, SSH, or real-terminal clipboard validation was performed in task 1.
