# Task 12 verification: clipboard paste keybindings

Date: 2026-12-19  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Development host: Linux amd64, Nim 2.4.4, ORC  
Native hosts: `stefani` (macOS 14.8.7, Nim 2.2.10), `beck`/`WIN-08CQVFDPB0K` (Windows 11)

`.3code/cyber` was not edited. No full suite was run. Existing uncommitted changes from tasks 1–11 were preserved. Task 13 bracketed-paste image-path recognition, task 14 submission/delivery, and task 15 visible failure status remain separate.

## Feedback rerun: authoritative final evidence

The earlier `imgpaste-task12-native-mac-inline-build.log` and `imgpaste-task12-native-mac-inline.log` files are **historical setup-failure logs**, not final results: the first omitted `streamhttp`, and the second omitted `-d:ssl`. Other `red`/`run*` logs record the required pre-implementation failures and intermediate fixes. They are not claimed as passing evidence.

Fresh feedback runs were then made from the current sources with explicit isolated paths, distinct nimcaches, output binaries outside the source tree, and recorded exit statuses. **No product source changed during this feedback rerun.** One focused test was added for dynamic secret detection before and during clipboard acquisition; it passed on all three platforms.

| Surface | Required coverage | Observed final result | Authoritative log |
|---|---|---:|---|
| Linux editor | Legacy Ctrl-V/Alt-V, Ctrl-Q, failure recovery | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task12-feedback-minline.log` |
| Linux inline/input | Legacy + kitty + modifyOtherKeys, custom maps, image/file capture, literal `√`, sensitive prompts | **41 OK, 0 failed**, exit 0 | `testresults/imgpaste-task12-feedback-inline.log` |
| Linux Windows translator | Console records, key-ups, pasted `√`, input mode | **40 OK, 0 failed**, exit 0 | `testresults/imgpaste-task12-feedback-windows-keys.log` |
| Native macOS `stefani` | Raw Option-V `√`, composed kitty/modifyOtherKeys reports, custom maps, literal `√`, sensitive prompts | **45 OK, 0 failed**, exit 0, zero compiler errors | `testresults/imgpaste-task12-feedback-native-macos.log` |
| Native Windows `beck` | Windows-conditional Ctrl-V dispatch, console records, pasted `√` | **40 OK, 0 failed**, exit 0 | `testresults/imgpaste-task12-feedback-native-windows-keys.log` |
| Native Windows `beck` | Clipboard pipeline, image/file capture, literal `√`, sensitive prompts | **41 OK, 0 failed**, exit 0 | `testresults/imgpaste-task12-feedback-native-windows-inline.log` |
| Linux production | `src/threecode.nim` compile/link | **exit 0**, `[SuccessX]`, ELF x86-64 | `testresults/imgpaste-task12-feedback-production.log` |
| Native macOS production | `src/threecode.nim` compile/link | **exit 0**, `[SuccessX]`, Mach-O x86-64, zero compiler errors | `testresults/imgpaste-task12-feedback-native-macos-production.log` |

The six behavioral rows in this feedback matrix total **459 passing checks, 0 failures** (252 + 41 + 40 + 45 + 40 + 41), plus two successful production builds. The earlier broader focused run also passed 493 checks; the matrix above is the explicit feedback evidence requested here.

The Windows logs contain a PowerShell profile execution-policy message emitted by `vmssh` before the test executable starts. It is host-shell noise, not a Nim/compiler/test error. Both executables printed only `[OK]` cases, zero `[FAILED]` cases, and `COMMAND_EXIT=0`.

### Directly observed required cases

The fresh logs include all of these passing cases:

```text
[OK] Ctrl-V pastes the clipboard instead of consuming the next key
[OK] Ctrl-Q still quoted-inserts
[OK] legacy Ctrl-V and Alt-V both use the typed clipboard pipeline
[OK] kitty and modifyOtherKeys Ctrl-V and Alt-V use the same bindings
[OK] custom paste and quoted-insert bindings replace the defaults
[OK] a literal Option-V rune inside bracketed paste remains text
[OK] macOS quoted insert keeps a literal Option-V rune as text
[OK] macOS Option-V raw and enhanced reports use the Alt-V paste binding
[OK] macOS raw runes sharing the Option-V lead byte remain text
[OK] macOS Option-V pastes text when attachments are not enabled
[OK] macOS Option-V follows custom bindings and sensitive context
[OK] hidden wizard and dynamically masked prompts never capture images
[OK] dynamic secret detection before and during acquisition blocks images
[OK] sensitive prompts still paste ordinary text without attachments
[OK] visible wizard and masked fields paste text but never images
[OK] sensitive Unicode text remains exact and masked
[OK] Ctrl-V and Alt-V records translate to their editor key encodings
[OK] a literal square-root rune in a pasted record stays text
[OK] Windows Ctrl-V and Alt-V records drive the configured paste command
```

The native macOS log begins with `NATIVE_HOST=stefani.local`, Nim 2.2.10, and the isolated locked Sandwall path, and ends with `TEST_COMMAND_EXIT=0`. The native macOS production log ends with:

```text
Hint: [Link]
174305 lines; 51.452s; 518.66MiB peakmem; proj: /private/tmp/imgpaste-task12-feedback-macos/src/threecode.nim; out: /tmp/imgpaste-task12-feedback-macos/3code [SuccessX]
PRODUCTION_COMMAND_EXIT=0
/tmp/imgpaste-task12-feedback-macos/3code: Mach-O 64-bit executable x86_64
```

The Linux production log likewise records `COMMAND_EXIT=0` and identifies `/tmp/imgpaste-task12-feedback-3code` as an ELF 64-bit x86-64 executable.

## Implementation

- `src/threecode/readline.nim:81` binds `paste = CtrlV AltV`; line 109 leaves `quoted-insert = CtrlQ`. `src/threecode/minline.nim:3880` accepts the `AltV` config token.
- `src/threecode/minline.nim:2791` selects the existing native Windows/macOS/Linux/WSL backend. `pasteClipboard` at line 2863 uses `acquireClipboard`, preserving raw-image → file-reference → text priority. Image/file capture occurs before one editor insertion; failed captures produce no label and no lower-priority text fallback. Legacy `clipboardRead` remains only an explicit host/test text fallback.
- Acquisition and capture run inside `withMutateUnlocked`; insertion occurs after reacquiring it. Callback/store/context are snapshotted before the unlock and attachment context is rechecked before insertion. A context change cancels the unused capture.
- `src/threecode/display.nim:1318` opts only the conversation editor into attachments. `src/threecode/fatprompt/runtime.nim:3871-3924` disables them for modal wizards and restores the prior value afterward. Hidden, wizard, and dynamically masked inputs never capture images; visible wizard/masked fields still accept ordinary text.
- macOS raw Option+V (`UTF-8 E2 88 9A`, U+221A) is recognized only in the ordinary raw-rune decoder at `src/threecode/minline.nim:5471`. Composed enhanced-key reports are handled at lines 4823-4844. The alias exists only while `paste` is bound to `alt+v`, so custom maps remain authoritative. Bracketed paste and quoted insert use separate readers and retain literal `√`.
- Windows `ESCAPES` at `src/threecode/minline.nim:929` no longer misclassifies byte `0x16` as an escape prefix. `consoleKeyVtBytes` synthesizes CSI `118;3u` for a non-pasted Alt+V record, suppresses chord synthesis for pasted records, and leaves other Alt-letter behavior unchanged.
- Hidden clipboard/bracketed text shares a bounded Unicode-aware direct-write helper at `src/threecode/minline.nim:2818`: CR/LF normalization, control/NBSP/BOM filtering, malformed/truncated UTF-8 rejection, no cleartext repaint, and masking.

## Build and test configuration

Linux editor commands used:

```sh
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
  --nimcache:/tmp/imgpaste-nimcache/task12-feedback-inline \
  --out:/tmp/imgpaste-task12-feedback-inline \
  tests/core/test_inline_attachments.nim
```

`test_minline.nim` and `test_windows_keys.nim` used the same flags with distinct caches/output names. Production used the same dependency pins plus `-d:noNotify -d:providerStub --threads:on` and `nim c` rather than `nim c -r`.

For native macOS, the exact current `src`, focused test/helper, image fixtures, and provider-stub fixture were streamed to an isolated `/tmp` directory. The worktree’s locked Sandwall 0.5.38 was also streamed there. Both test and production commands used `--skipParentCfg:on`, explicit worktree `src`/`tests`, `-d:ssl -d:testPlainHttp`, `--noNimblePath`, and the host’s other locked support packages. This avoided both the earlier missing-`streamhttp`/`-d:ssl` setup errors and the host’s older Sandwall, which lacks `akReadAsk`. No host package or parent 3code checkout was used or modified.

Windows executables were cross-compiled with the same isolated Linux pins plus `--os:windows --cpu:amd64 --cc:gcc`, MinGW, and `-static`, then transferred to `beck` and executed directly (not Wine). Local/remote SHA-256 values matched. Temporary executables, fixtures, and macOS build directories were removed after the runs.

## Earlier red/green discipline

Before implementation, the changed Ctrl+V regression failed because Ctrl+V still quoted-inserted Tab (`testresults/imgpaste-task12-red-minline.log`). The new suites then failed compilation because `LineEditor.clipboardBackend` did not exist (`imgpaste-task12-red-inline.log`, `imgpaste-task12-red-windows.log`). Intermediate runs exposed and fixed the Windows `0x16` prefix bug, hidden-text NBSP compatibility, and test-global key-table/fixture setup errors without weakening the original assertions.

## Remaining limits and constraints

- Native tests execute the real platform-conditional decoder/editor with scripted clipboard outcomes in the `ttty` model. They are not physical Option+V/Ctrl+V keypresses, physical clipboard-owner tests, or real-terminal rendering proof. Those remain task 17.
- The Windows SSH session has redirected input/output; no physical Windows console or Windows Terminal interception claim is made.
- A raw terminal byte stream cannot distinguish macOS Option+V from another input method producing exactly U+221A. With Alt+V bound to paste, raw `√` intentionally pastes on macOS. Bracketed paste, quoted insert, sensitive contexts, non-macOS platforms, and custom maps removing Alt+V do not invoke the alias.
- Hidden/wizard/masked contexts may read clipboard **text**, but never capture an image. Dynamic secret detection is checked both before acquisition and again before insertion.
- The store has no capture-hook injection. The lock test directly observes backend acquisition; capture is in the same `withMutateUnlocked` region, followed by insertion after relocking. The modal-transition test proves cleanup, not arbitrary cross-thread editor mutation safety.
- Task 13 still owns bracketed-paste local-image-path recognition and the shared Windows console-paste capture route. Task 12 leaves bracketed payloads as ordinary text and never consults the system clipboard from that path.
- No WSL2 endpoint or full suite was run. `git diff --check` exited 0.
