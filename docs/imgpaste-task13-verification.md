# Task 13 verification: drag-and-drop and bracketed paste

Date: 2026-12-19  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Development host: Linux amd64, Nim 2.4.4, ORC  
Native hosts: `stefani` (macOS 14.8.7, Nim 2.2.10), `beck` (Windows 11)

`.3code/cyber` was not edited. No full suite was run. Existing uncommitted changes from tasks 1–12 were preserved. Task 14 submission/delivery, task 15 visible failure status, and task 16 persistence remain separate.

## Result

Completed bracketed-paste payloads now go through conservative local-path recognition before ordinary text insertion. A recognized regular file is captured through the existing bounded, content-validating `captureImageFile` pipeline. Success inserts exactly one attachment through `insertAttachment`; missing files, non-images, unreadable files, ambiguous/multiline payloads, and insertion/context failure pass the original payload to the existing text-paste behavior. Bracketed paste never reads the system clipboard.

Recognition and file capture run inside `withMutateUnlocked`; insertion happens after reacquiring the mutation lock. Attachment context and store identity are rechecked before insertion. A discarded capture is cancelled before exact-text fallback. Sensitive hidden, wizard, and dynamically masked inputs bypass recognition and retain their existing text/masking behavior.

Windows console input has a separate entry into the same payload handler. `ConsolePasteAccumulator` retains a conhost burst until its input queue drains, preserves UTF-16 surrogate pairs, CRLF/LF and control-byte behavior, caps the payload at 512 KiB, and emits one `ESC[200~ ... ESC[201~` block. The readiness path drains trailing key-up/non-key records so they cannot strand a completed payload. A following real Enter remains a submit key.

Principal locations in the final source:

- `src/threecode/minline.nim:490` — bounded console-burst accumulator and UTF-16 translation.
- `src/threecode/minline.nim:534` — queued-record translation and one-block flush.
- `src/threecode/minline.nim:623` — native console record drain, including trailing non-key records.
- `src/threecode/minline.nim:647` — readiness drains charless records instead of discarding them.
- `src/threecode/minline.nim:968` — injectable stat-only pasted-path probe for deterministic tests.
- `src/threecode/minline.nim:2980` — existing line-ending normalization and text-paste fallback.
- `src/threecode/minline.nim:3001` — shared bracketed-payload recognition/capture/insertion handler.
- `src/threecode/minline.nim:5277` — CSI 200 dispatch through that handler.

## Failing coverage before implementation

The new inline tests were run before product implementation. Image-path cases failed because the literal path was inserted and no attachment existed; the pre-existing multiline and sensitive-input cases passed. The log is `testresults/imgpaste-task13-red-inline.log` (exit 1). Representative observed failure:

```text
Check failed: d.run(ed, prompt = "> ") == attachmentLabel(1)
d.run(ed, prompt = "> ") was "/tmp/imgpaste-task13-.../my picture.png"
attachmentLabel(1) was [Image #1]
Check failed: ed.attachments.len == 1
ed.attachments.len was 0
[FAILED] quoted, escaped-space, and file-URI image paths become one attachment
```

The new console-framing test initially failed compilation because `ConsolePasteAccumulator` did not exist (`testresults/imgpaste-task13-red-windows.log`, exit 1). Intermediate logs record implementation/setup failures and are not claimed as final evidence.

## Final behavioral evidence

All final commands used `--skipParentCfg:on`, explicit worktree `src`/`tests`, `--noNimblePath`, the locked dependency paths from `docs/imgpaste-task1-baseline.md`, and distinct nimcaches/output files. Native bundles were isolated under `/tmp` (macOS) and `C:\Users\admin\imgpaste-task13` (Windows), with the worktree's locked Sandwall 0.5.38 on macOS.

| Surface | Observed final result | Authoritative log |
|---|---:|---|
| Linux inline attachments/input | **48 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-final-inline_attachments.log` |
| Linux Windows-record translator | **44 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-final-windows_keys.log` |
| Linux minline | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-minline.log` |
| Linux pasted paths | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-pastedpaths.log` |
| Linux attachment storage | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-attachment_storage.log` |
| Linux attachment contracts | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-attachment_contracts.log` |
| Linux images | **19 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-images.log` |
| Linux Vim editing | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-focused-vim.log` |
| Native macOS `stefani` inline/input | **52 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-native-macos.log` |
| Native Windows `beck` inline/input | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-native-windows-inline.log` |
| Native Windows `beck` console records | **44 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-native-windows-keys.log` |

The eleven behavioral rows total **589 passing checks, 0 failures** (48 + 44 + 252 + 12 + 12 + 8 + 19 + 49 + 52 + 49 + 44). The native tests execute the real platform-conditional parser/editor/console translation with scripted input and `ttty`; they are not physical-key or real-terminal rendering proof.

Directly observed required cases include:

```text
[OK] quoted, escaped-space, and file-URI image paths become one attachment
[OK] a native unquoted Windows image path becomes one attachment
[OK] multiline prose, source code, missing paths, and non-images stay exact text
[OK] path recognition and capture run outside the mutation lock
[OK] a modal transition during capture preserves the original text fallback
[OK] one image paste is one editor operation and EOF does not submit it
[OK] one multiline text paste never submits before the following Enter
[OK] sensitive bracketed paste never recognizes or captures an image path
[OK] a complete console burst is framed once for image-path capture
[OK] console down-up records flush one paste before a real Enter
[OK] LF-only and control bytes retain their pasted-record meaning
[OK] a trailing key-up flushes the complete paste and Unicode survives
```

The tests also verify that changing the source file after capture does not change attachment bytes, one paste creates one `onMutate` notification and one undo snapshot, bracketed paste makes zero clipboard-backend calls, CRLF/bare-CR fallback retains the editor's existing normalization, and non-image/missing payloads create no store entries or phantom labels.

### Production and diff checks

A fresh production build of `src/threecode.nim` with `-d:noNotify -d:providerStub --threads:on` exited 0. Its complete output is `testresults/imgpaste-task13-production.log`; the resulting `/tmp/imgpaste-task13-3code` was independently identified as an ELF 64-bit x86-64 executable. This is compile/link evidence, not behavioral evidence. `git diff --check` exited 0.

### Representative Linux command

```sh
ROOT=/home/carlo/p/3code/dev/imgpaste
nim c -r --skipParentCfg:on \
  --path:$ROOT/src --path:$ROOT/tests \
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
  --nimcache:/tmp/imgpaste-nimcache/task13-final4-inline \
  --out:/tmp/imgpaste-task13-final4-inline \
  $ROOT/tests/core/test_inline_attachments.nim
```

The other Linux targets used the same flags with their own source, cache, and output names. Windows cross-builds added `--os:windows --cpu:amd64 --cc:gcc --gcc.exe:x86_64-w64-mingw32-gcc --gcc.linkerexe:x86_64-w64-mingw32-gcc --passL:-static`; the resulting PE32+ executables were transferred to `beck` and run directly, not under Wine. Local/remote SHA-256 values matched. The Windows key-test runner prepended `C:\Users\admin` to its process `PATH` so the host's OpenSSL 1.1 DLLs could load; an initial run without that test-environment setup failed before tests with `SSL_library_init` not found and is not counted as a product result.

The macOS command used `/Users/carlo/.choosenim/toolchains/nim-2.2.10/bin/nim`, the isolated `/tmp/imgpaste-task13-native/src` and `tests`, `-d:ssl -d:testPlainHttp`, the host's locked support packages, and `/tmp/imgpaste-task13-native/sandwall` containing this worktree's locked Sandwall 0.5.38. Its log ends in `TEST_COMMAND_EXIT=0`.

## Task-feedback rerun

The feedback requested fresh one-operation/no-submit and build evidence plus resolution of the Windows failure. No product-source change was needed in this rerun. One missing regression was added at `tests/core/test_windows_keys.nim:300`: a complete console image-path paste followed by EOF, asserting `not ed.submitted`, one attachment, one `onMutate`, and one undo snapshot before any Enter.

Fresh results from the current sources:

| Surface | Result | Log |
|---|---:|---|
| Linux inline attachments | **48 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-feedback-inline_attachments.log` |
| Linux Windows console, including new EOF case | **45 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-feedback-windows_keys.log` |
| Linux minline | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task13-feedback-minline.log` |
| Native Windows `beck`, console + inline | **94 OK, 0 failed**, both exit 0 | `testresults/imgpaste-task13-feedback-native-windows.log` |
| Linux production `src/threecode.nim` | build/link exit 0, ELF x86-64 | `testresults/imgpaste-task13-feedback-production.log` |
| Windows production `src/threecode.nim` | cross-build/link exit 0, PE32+ x86-64 | `testresults/imgpaste-task13-feedback-winbuild-production.log` |

The native Windows log explicitly contains:

```text
[OK] one console image paste does not submit before Enter
WINDOWS_KEYS_EXIT=0
[OK] one image paste is one editor operation and EOF does not submit it
[OK] one multiline text paste never submits before the following Enter
INLINE_EXIT=0
```

The earlier Windows `SSL_library_init` failure was reproduced and explained: the test executable was launched from a subdirectory while the host's OpenSSL 1.1 DLLs were in `C:\Users\admin`, so Nim's dynamic SSL initialization failed before any test ran. Prepending that directory to the test process `PATH` resolved it; the same native binaries then passed. It was a test-environment DLL search-path issue, not a bracketed-paste or editor failure. The final feedback run used that environment and passed 45 console plus 49 inline checks. The Windows production cross-build also passed. `git diff --check` exited 0.

Physical conhost/Windows Terminal input remains unverified because the SSH session is redirected and non-interactive; the passing native Windows evidence covers the real platform-conditional record translator and path/editor code with scripted input, not a physical paste.

## Newly discovered constraints and remaining limits

- A conhost paste is a queue burst, not a self-delimiting bracketed payload. Recognition must wait until the queue drains; translating each record independently would prevent whole-path recognition and could produce multiple editor operations. Trailing key-up/non-key records must participate in that drain.
- The initial burst threshold is only an entry condition. Once latched, lower remaining queue depths must stay in the accumulator or ordinary key bytes leak out of the paste.
- The Windows test SSH session reported `[Console]::IsInputRedirected == True`, `IsOutputRedirected == True`, and `UserInteractive == False`. Therefore no physical conhost/Windows Terminal paste, real clipboard-owner drag-and-drop, or real-terminal rendering claim is made. Native record translation and native path handling passed on `beck`; physical console interception remains task 17.
- Native macOS used scripted bracketed payloads in `ttty`, not a physical Finder drag or Terminal paste. Real drag-and-drop and terminal-specific behavior remain task 17.
- Exact fallback means the original payload is retained until the existing text handler; that handler intentionally retains its pre-existing CR/LF normalization and hidden-input filtering. No path is shell-interpolated or executed.
- No WSL2 endpoint, full suite, or production image submission was run. Submission/delivery and visible failure reporting are intentionally left to tasks 14 and 15.
