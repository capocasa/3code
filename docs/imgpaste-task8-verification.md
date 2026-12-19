# Task 8 verification: macOS clipboard support

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Native host: `stefani`, Darwin x86_64, macOS 14.8.7 (23J520)
Native compiler: Nim 2.2.10, ORC, Apple Clang
Development-host compiler: Nim 2.4.4, Linux amd64, ORC

`.3code/cyber` was not edited. No full suite was run.

## Result

Implemented native macOS clipboard acquisition behind the existing task-6
`ClipboardBackend`/`acquireClipboard` contract:

- Built-in `/usr/bin/osascript` JXA accesses `NSPasteboard.generalPasteboard`;
  there is no mandatory external dependency and no Rust toolchain.
- Raw PNG, JPEG, GIF, WebP and BMP representations retain their actual MIME
  type. TIFF screenshot representations are decoded and converted to PNG by
  `NSBitmapImageRep`, with positive dimensions and the existing 40,000,000-pixel
  budget checked before conversion. Authoritative magic-byte/dimension capture
  remains in task-5 storage.
- Optional `pngpaste -` acceleration reads binary stdout directly. If an
  installed `pngpaste` rejects an offer, the backend falls back to JXA. Process
  failure/timeout/oversize remains an explicit failure.
- Finder `NSFilenamesPboardType` references and URL-only `public.file-url`
  references are supported. Exactly one local regular file is accepted;
  multiple files, missing/non-regular files, remote hosts, userinfo, ports,
  queries, fragments, malformed paths, and path/URI disagreement fail closed.
- Finder file references take precedence over Finder thumbnails and basename
  text, preventing an icon from being attached instead of the copied file.
  Actual raw images retain priority over text when no file reference exists.
- Ordinary multiline Unicode text and explicit empty text are preserved.
  Empty pasteboards are `ckEmpty`; helper absence, timeout, malformed data and
  rejected reads are distinct failures. No kill-ring or previous clipboard
  value is consulted.
- Native URL parsing proves path/URI agreement without applying the
  deliberately conservative pasted-text URI grammar to structured AppKit data.
  This is required for valid POSIX filenames containing literal backslashes or
  apostrophes. `nativeNormalized` is set only after that native proof; remote
  and non-local URL components remain rejected.
- All helper execution uses direct argument arrays, never a shell. Clipboard
  values are returned as data, not interpolated into JavaScript. Stdout/stderr
  are drained with nonblocking poll/read and bounded while arriving. Image
  transport is base64 with strict alphabet/padding and decoded-size checks;
  metadata bounds allow worst-case JSON escaping while decoded text retains
  the 512 KiB contract. Raw images retain the 16 MiB contract.
- JXA calls have a firm 5 s deadline; `pngpaste` retains the shared 2 s helper
  deadline. Cold `osascript` startup on `stefani` was observed near 2 s, so the
  original shared deadline produced real intermittent timeouts.
- The backend creates no temporary files. TIFF conversion reads the pasteboard
  inside JXA rather than passing large base64 through argv (`stefani` ARG_MAX
  is 1,048,576 bytes). Timeout/oversize cleanup kills and directly reaps the
  child. This task does not wire the backend into editor keybindings or draft
  attachment editing; those remain tasks 10–16.

### Files

- `src/threecode/clipboard_macos.nim`: macOS backend and JXA scripts.
- `src/threecode/clipboard_process.nim`: shared bounded POSIX process adapter,
  moved without intended behavior changes from the Linux include.
- `src/threecode/clipboard_linux.nim`: Linux backend now uses that shared
  adapter; Wayland/X11 selection and PRIMARY avoidance are unchanged.
- `src/threecode/clipboard.nim`: includes shared POSIX support and selects the
  macOS backend on `defined(macosx)`; adds the explicit native-normalization
  bit to structured file references.
- `tests/core/test_macos_clipboard.nim`: deterministic backend tests plus a
  native-only real subprocess adapter test.
- `tests/tools/macos_clipboard_probe.nim`: opt-in native acquisition probe.
- `tests/tools/macos_clipboard_fixture.jxa` and
  `tests/tools/macos_clipboard_backup.jxa`: native fixture and pasteboard
  preservation helpers.
- `tests/tools/run_macos_clipboard_real.sh`: real macOS matrix with cleanup and
  byte-for-byte pasteboard restoration verification.

## Regression evidence

The new test initially failed because `threecode/clipboard_macos` did not exist
(`testresults/imgpaste-task8-red.log`), and the native probe initially failed
because `nativeMacOsClipboardBackend` was undeclared
(`testresults/imgpaste-task8-red-probe.log`).

Final development-host focused runs all exited 0:

| Suite | Observed result |
|---|---:|
| `tests/core/test_macos_clipboard.nim` | **19 OK, 0 failed** |
| `tests/core/test_clipboard.nim` | **27 OK, 0 failed** |
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed** |
| `tests/core/test_linux_clipboard.nim` | **20 OK, 0 failed** |

Total: **98 passing checks, 0 failures**. Logs are Git-ignored
`testresults/imgpaste-task8-definitive-*.log` and
`testresults/imgpaste-task8-definitive-summary.log`.

The same macOS test file was then compiled and executed natively on `stefani`:
**20 OK, 0 failed**, exit 0. The additional native test exercises direct
arguments containing spaces/metacharacters, an 8 KiB output against a 1 KiB
cap, a real 100 ms blocked-helper timeout, and `waitpid(..., WNOHANG) == -1`
with `ECHILD` proving child reaping. Its log is
`testresults/imgpaste-task8-native-test-final.log`.

Representative isolated command (run from the worktree):

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task8-definitive-test_macos_clipboard \
  tests/core/test_macos_clipboard.nim
```

The other five suites used the same flags, their own source file and a distinct
nimcache. No dependency flags are needed for these clipboard/path/contract/
storage tests. `git diff --check` exited 0. Bash syntax checking was available
locally; authoritative `zsh -n` and execution were performed on `stefani`.

## Native `stefani` verification

### Required results visible for feedback rerun

A fresh run of the current source was performed on `stefani` after the feedback.
The native test binary reported **20 OK, 0 failed**. The real runner exited **0**
with **28 case statuses equal to 0 and zero nonzero statuses**. The following
are the direct observed results, not inferred from compilation:

| Required check | Native case(s) | Observed result |
|---|---|---|
| Screenshot | `real-screencapture`, `real-screenshot-probe`, `real-screenshot-cmp-metadata` (cases 3–6) | **PASS**: real `screencapture -c -S -x`; `image ok bytes=45313`; independent and acquired images both `pixelWidth: 1920`, `pixelHeight: 1080`; all four case exits 0. |
| Copied image file | `raw-png-probe`, `raw-png-cmp`, `raw-png-sha` (cases 8–10) | **PASS**: `image ok bytes=312`; `cmp` exit 0; fixture and acquired SHA-256 both `553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6`. |
| Unicode filename / copied-file reference | `unicode-file-probe`, `url-only-file-probe` (cases 19 and 21) | **PASS**: both exited 0 and returned `file ok path=/tmp/imgpaste-task8-real.M0xlhj/✓ image #1 'quoted' \ name.png`. Finder filename-list and URL-only forms both preserved the exact path. |
| Multiline text | `unicode-multiline-probe` (case 15) | **PASS**, exit 0: `text ok bytes=47 value="first line\x0Asecond \xE2\x9C\x93 line\x0Athird \xE2\x88\x9A [Image #1]"` (exact `first line\nsecond ✓ line\nthird √ [Image #1]`). |
| Empty clipboard | `initial-empty-probe`, `final-empty-probe` (cases 2 and 27) | **PASS**: both exited 0 with `empty ok`. Explicit empty text also remained text in case 17: `text ok bytes=0 value=""`. |
| Temporary-resource cleanup | `temporary-resource-cleanup` (case 28) and runner teardown | **PASS**: case exit 0; `cleanup clipboard-restored-verified=yes`; `cleanup workdir-removed=yes`; `REAL_MATRIX_STATUS=0`. A post-run remote search found no task workdirs or probe processes. |

The fresh console log is Git-ignored
`testresults/imgpaste-task8-feedback-real-console.log`; the detailed output
containing the values above is
`testresults/imgpaste-task8-feedback-real-detail.log`. Native test output is
`testresults/imgpaste-task8-feedback-native-tests.log`.

The exact source/test subset was transferred over an SSH tarball stream because
`scp` closed the connection on this host. The probe and test compiled natively
with:

```sh
/Users/carlo/.choosenim/toolchains/nim-2.2.10/bin/nim c \
  --skipParentCfg:on \
  --path:/tmp/imgpaste-task8-final/src \
  --path:/tmp/imgpaste-task8-final/tests \
  --noNimblePath \
  --nimcache:/tmp/imgpaste-task8-final/nimcache \
  --out:/tmp/imgpaste-task8-final/macos_clipboard_probe \
  tests/tools/macos_clipboard_probe.nim
```

The real runner was executed on the Mac itself:

```sh
cd /tmp/imgpaste-task8-final
zsh tests/tools/run_macos_clipboard_real.sh \
  /tmp/imgpaste-task8-final/macos_clipboard_probe \
  /tmp/imgpaste-task8-final-real-4.log
```

Observed runner exit: **0**. All **28/28 cases exited 0**, `failures=0`, and
`REAL_MATRIX_STATUS=0`. The complete detailed log was copied to Git-ignored
`testresults/imgpaste-task8-native-real-final.log`; console output is in
`testresults/imgpaste-task8-real-console-final-2.log`.

Observed cases covered:

1. Initial empty pasteboard and empty probe.
2. Real noninteractive `/usr/sbin/screencapture -c -S -x` screenshot, an
   independent file capture, backend acquisition, and dimension comparison.
   Both images were **1920x1080**; the clipboard result was 45,313 bytes.
3. Raw PNG fixture and probe, `cmp`, and SHA-256. Both fixture and acquired
   bytes were 312 bytes with SHA-256
   `553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6`.
4. TIFF fixture and conversion. Output was valid 929-byte PNG; independent
   `sips` metadata showed both source and result were **16x12**.
5. Exact multiline Unicode text, including `✓`, literal `√` and
   `[Image #1]`: 47 bytes returned unchanged. Explicit empty text remained
   `ckText` with zero bytes.
6. Finder file reference and URL-only reference for
   `✓ image #1 'quoted' \ name.png`; both returned that exact path.
7. Source-reference non-modification and cleanup.
8. Final empty pasteboard/probe and before/after temporary-name comparison.

Cleanup observed:

```text
cleanup clipboard-restored-verified=yes
cleanup workdir-removed=yes
REAL_MATRIX_STATUS=0
```

Restoration was verified by taking a second binary pasteboard backup and
recursively comparing it with the original, not merely by checking the restore
exit status. No real-run workdirs or probe processes remained. Temporary
transfer/build directories created during development were removed after logs
were copied locally; a final remote search found no task temporary paths or
probe processes.

For future native runs, build `tests/tools/macos_clipboard_probe.nim` with the
worktree's isolated paths and invoke:

```sh
zsh tests/tools/run_macos_clipboard_real.sh /path/to/macos_clipboard_probe LOG
```

The runner must execute on macOS. It refuses to run if backup fails, restores
on every exit, and returns nonzero on any failed case or cleanup mismatch.

## Discovery and correction record

Native testing exposed issues that deterministic mocks alone did not catch:

- JXA Objective-C nil checks are method calls (`isNil()`), and absent
  `NSURL` components can bridge as functions. Components are now normalized
  with `ObjC.deepUnwrap` before strict local-URL checks.
- `osascript` file-script and `-e` argv handling differs. Image scripts now
  receive exactly one UTI argument; diagnostic mode labels are not passed as
  extra image arguments.
- JavaScript `undefined || null` collapsed explicit empty text. Metadata now
  distinguishes absent text from `""`.
- Cold JXA startup could exceed 2 s. macOS scripts have a separate bounded
  5 s deadline; this was based on observed timeouts, not a disabled timeout.
- Finder automation using AppleScript `tell application "Finder" to set the
  clipboard` hung and was terminated. It is not used as evidence. Native
  AppKit file references and URL-only references were tested instead; actual
  interactive Finder Cmd-C remains unverified.
- Early runner drafts had fixture/backup API errors and a Zsh `print` option
  error. Those runs are not claimed as passing evidence. The final runner and
  log above are the authoritative result.

## Verification limits and new constraints

- `pngpaste` is **not installed on `stefani`**. Its exact `pngpaste -` binary
  stdout path, fallback and failures are covered by injected tests, but no real
  `pngpaste` execution is claimed.
- Actual interactive Finder Cmd-C was not automated successfully. Native
  `NSFilenamesPboardType` and `public.file-url` pasteboards were exercised,
  including Unicode and literal backslashes; this is not a claim of physical
  Finder keyboard validation.
- The screenshot was generated by real `screencapture` on the logged-in Mac,
  not by pressing Ctrl-Shift-Command-4. The resulting system pasteboard and
  acquisition path are real; physical shortcut behavior was not tested.
- AppKit metadata and image fetches are separate processes, and optional
  `pngpaste` adds another read. A clipboard owner can change between them.
  Explicit disappeared offers fail closed, but the protocol race cannot be
  made atomic through these helpers.
- The 5 s deadline applies per JXA invocation, not to an entire multi-process
  read. Output and decoded resource budgets remain independently enforced.
- This is acquisition only. Editor attachment tokens, Ctrl-V/Alt-V/Option-V,
  drag-and-drop, delivery, user-visible failure status and draft lifecycle are
  later tasks. No real-terminal editor integration is claimed.
- No Windows/`beck`, WSL2, full-suite, or full visual shakedown run was performed.
- Native compilation used the host's Nim 2.2.10 while development-host tests
  used Nim 2.4.4. Both passed; this is recorded rather than treating the
  compiler versions as identical.
