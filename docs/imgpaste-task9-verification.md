# Task 9 verification: Windows and WSL2 clipboard support

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Development host: Linux amd64, Nim 2.4.4, ORC
Native Windows host: `vmssh admin@beck`, `WIN-08CQVFDPB0K`, Windows 11
(10.0.26200), Windows PowerShell 5.1.26100.10248, STA

`.3code/cyber` was not edited. No full suite was run. No Wine execution was
used or claimed. The native Windows executables were cross-compiled with
MinGW on the development host and then executed directly on the real Windows
host through `vmssh admin@beck`.

## Final-source feedback rerun (authoritative latest evidence)

After the latest feedback, all probes were rebuilt from the **current final
sources** in `/tmp/imgpaste-task9-final-feedback-20261219`; no older binary was
reused. No production source changed during this rerun. The exact source hashes
are in Git-ignored
`testresults/imgpaste-task9-final-feedback-source-sha256.log`; principal values:

```text
049a764afb9a25fb1e0d6e7c2841dc358ee0da28c20430f80799c4dd1d5acae7  src/threecode/clipboard.nim
b7468d1918f860b9f4374ea7873e04ea1c7a30d7fe970378769b20c2a49b99db  src/threecode/clipboard_process.nim
cef837b748819a891a578dc65d9469083c914764b6bbd350ffd006c3f77bb966  src/threecode/clipboard_process_windows.nim
f8eb2bd7e6506b818a958a12f187d172d64d8ee69f594d93cbd673bb42da43d4  src/threecode/clipboard_windows.nim
42b769558f56958e2bfe1b96d6c70faccfa06345c452975123c709ec5ba6c22b  src/threecode/clipboard_wsl.nim
ccde48cb42c82cbfe2341dedaf531b9757d78dc7cd68037cb62962270177e312  src/threecode/clipboard_linux.nim
dccc67403768be6c22df64b11207214375b5337df058f5b6ac4e9c6610156177  src/threecode/pastedpaths.nim
98bf4eea476ce58d9e0b0a6890957b7426f492020aaed4f83b985cf93a4546a4  tests/core/test_windows_clipboard.nim
69642684955490e303e46116c6949a1eeeda0f34298790555405144f271b4d85  tests/tools/windows_clipboard_probe.nim
562264ce431accfc719bc8d22f3bd112c9b134f43c16d741354934cc5a93d33e  tests/tools/windows_clipboard_fixture.ps1
741b398444cf9d09c0518679426691a75796d237e18f42dabb6eda82d7d6fce9  tests/tools/run_windows_clipboard_real.ps1
055843decd9ffcfb04eb11fb3b44209f10e64a872c9e4c594043f04e36e3a71d  tests/tools/linux_clipboard_probe.nim
708c58c6a15349b31993e7d108fe4f1cfed78f514bf1aef80fafaf161c9792d5  tests/tools/run_linux_clipboard_real.sh
553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6  testdata/images/tiny.png
e9f616332697db71a51b740e6418ed516673b9df728e813bcfd11a81dab7df2a  testdata/images/tiny.bmp
```

Build commands (each used an isolated nimcache and the worktree's own paths):

```sh
ROOT=/home/carlo/p/3code/dev/imgpaste
OUT=/tmp/imgpaste-task9-final-feedback-20261219

nim c --skipParentCfg:on --path:"$ROOT/src" --path:"$ROOT/tests" \
  --noNimblePath --os:windows --cpu:amd64 --cc:gcc \
  --gcc.exe:x86_64-w64-mingw32-gcc \
  --gcc.linkerexe:x86_64-w64-mingw32-gcc --passL:-static \
  --nimcache:/tmp/imgpaste-nimcache/task9-final-feedback-test \
  --out:"$OUT/test_windows_clipboard.exe" \
  "$ROOT/tests/core/test_windows_clipboard.nim"

nim c --skipParentCfg:on --path:"$ROOT/src" --path:"$ROOT/tests" \
  --noNimblePath --os:windows --cpu:amd64 --cc:gcc \
  --gcc.exe:x86_64-w64-mingw32-gcc \
  --gcc.linkerexe:x86_64-w64-mingw32-gcc --passL:-static \
  --nimcache:/tmp/imgpaste-nimcache/task9-final-feedback-probe \
  --out:"$OUT/windows_clipboard_probe.exe" \
  "$ROOT/tests/tools/windows_clipboard_probe.nim"

nim c --skipParentCfg:on --path:"$ROOT/src" --path:"$ROOT/tests" \
  --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task9-final-feedback-linux-probe \
  --out:"$OUT/linux_clipboard_probe" \
  "$ROOT/tests/tools/linux_clipboard_probe.nim"
```

All three builds exited 0. Local and remote SHA-256 values matched after
`vmscp`; remote evidence is
`testresults/imgpaste-task9-final-feedback-remote-hashes.log`:

```text
663b068ba9166aa5279cdb8e9509d9ef6a0d3a5a4200afbf6f3a08cb46b2339b  test_windows_clipboard.exe
2cab10b4faec78033ff213e827642601a87584b8e826addb486abd0cae91183f  windows_clipboard_probe.exe
ef4a2abb5646d214828ed17e0b85b1b2c0d9d27d27b621906430275a2ef6fcec  linux_clipboard_probe
562264ce431accfc719bc8d22f3bd112c9b134f43c16d741354934cc5a93d33e  windows_clipboard_fixture.ps1
553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6  tiny.png
e9f616332697db71a51b740e6418ed516673b9df728e813bcfd11a81dab7df2a  tiny.bmp
```

### Native `beck` DIB/file-drop/PNG/Unicode-path probes

The freshly built test executable was run directly on Windows (not Wine):

```sh
vmssh admin@beck C:/Users/admin/AppData/Local/Temp/imgpaste-task9-test.exe
```

Result: **7 OK, 0 failed**, exit 0. Log:
`testresults/imgpaste-task9-final-feedback-native-test.log`.

The current `run_windows_clipboard_real.ps1` was encoded with the transferred
probe/fixture paths and run using:

```sh
vmssh admin@beck powershell -NoProfile -NonInteractive -STA \
  -EncodedCommand "$(cat /tmp/imgpaste-task9-final-feedback-runner-encoded)"
```

Result: **26/26 cases**, `failures=False`, `REAL_MATRIX_STATUS=0`. Log:
`testresults/imgpaste-task9-final-feedback-native-real.log`.

| Requested probe | Fresh final-source result on `admin@beck` |
|---|---|
| Bitmap | Case 4: valid **134-byte PNG, 16x12**, exit 0. |
| DIB | Case 6: raw CF_DIB converted to valid **136-byte PNG, 16x12**, exit 0. |
| DIBV5 | Case 8: DIBV5 converted to valid **136-byte PNG, 16x12**, exit 0. |
| PNG binary transport | Cases 10–11: **312 bytes, 16x12** and independent byte comparison passed, exit 0. |
| Unicode file-drop path | Case 13 returned exact `✓ image #1 'quoted' $(not-run).png`; case 14 proved source unchanged. |
| File drop plus thumbnail | Case 16 returned the file path, not the thumbnail image. |
| Multiple file drops | Case 18 returned explicit `cfRejected` (`multiple clipboard file references`), not fallback text. |
| Unicode text | Case 20 preserved exact 48-byte multiline `✓`/`√` text; case 22 preserved explicit empty text. |
| Legacy text and empty | Case 24 preserved exact 46-byte ASCII CF_TEXT; case 26 returned empty clipboard. |
| Cleanup | Original clipboard restoration verified and runner workdir removed. |

### Final-source disabled-interop recovery probes

The freshly built Linux probe was run with the current real-helper runner:

```sh
bash "$ROOT/tests/tools/run_linux_clipboard_real.sh" \
  /tmp/imgpaste-task9-final-feedback-20261219/linux_clipboard_probe \
  "$ROOT/testresults/imgpaste-task9-final-feedback-linux-real.log"
```

Result: **29/29 cases**, `real-matrix-status=0`. Log:
`testresults/imgpaste-task9-final-feedback-linux-real.log`.

- Case 8: explicit disabled interop returned current Wayland CLIPBOARD text
  `WSL-DISABLED-FALLBACK`.
- Case 20: explicit disabled interop returned current X11 CLIPBOARD text
  `WSL-DISABLED-FALLBACK-X11`.
- Case 21: unavailable PowerShell returned `WSL-UNAVAILABLE-FALLBACK`.
- Case 22: disabled first read returned `DISABLED-FIRST`.
- Case 23: after changing the clipboard and removing the opt-out, unavailable
  interop returned new `RECOVERED-SECOND`, explicitly rejecting stale data.
- Cases 24–26: independent PRIMARY/CLIPBOARD values proved only explicit
  CLIPBOARD was read.
- Cleanup stopped private Sway/Xvfb and left pre-existing host X entries
  unchanged. No task processes remained.

These are real Linux fallback/recovery probes through the production WSL
selector on a non-WSL host. They do **not** claim native Windows-to-WSL
transport. A fresh availability probe again reported WSL not installed on
`beck`; see
`testresults/imgpaste-task9-final-feedback-wsl-availability.log`.

The final-source focused regression run also passed **112 checks, 0 failures**
and Windows semantic compilation exited 0. Commands/results:
`testresults/imgpaste-task9-final-feedback-summary.log` and
`testresults/imgpaste-task9-final-feedback-semantic.log`.

## Result

Implemented Windows and WSL2 acquisition behind the existing
`ClipboardBackend`/`acquireClipboard` contract:

- Windows uses built-in `powershell.exe` with `-NoProfile -NonInteractive -STA
  -EncodedCommand`. The fixed script is UTF-16LE/base64 transport; clipboard
  values are never interpolated into PowerShell or a shell.
- One WinForms `IDataObject` read handles a single file drop, bitmap/DIB/DIBV5
  data, supported encoded images, Unicode text with legacy CF_TEXT fallback,
  explicit empty text, and an empty clipboard. A copied file accompanied by a bitmap thumbnail returns the file,
  not the thumbnail. A genuine bitmap without a file remains a raw image.
- Bitmap, CF_DIB, and DIBV5 data are decoded with GDI+ and normalized to PNG.
  Raw DIB receives a synthetic 14-byte BMP file header, including palette/bitfield
  offset handling. Dimensions are bounded to 40,000,000 pixels and encoded
  output to 16 MiB before transport. DIB input is bounded before allocating a
  BMP header. Task-5 magic-byte/dimension capture remains authoritative.
- Raw PNG transport is binary-safe and byte-identical. Other supported encoded
  formats retain their actual MIME type. Responses use a bounded, magic-versioned,
  little-endian length-prefixed binary frame written directly to stdout, not
  console text encoding. Unicode paths and exact CRLF/multiline/empty text are
  preserved. Invalid UTF-8, truncation, trailing bytes, bad frame kinds, and
  oversized fields fail closed.
- Multiple file references, malformed data, unavailable PowerShell, timeout,
  oversize, and rejected clipboard operations remain distinct outcomes. No
  clipboard result is cached and no kill-ring state is consulted.
- Native Windows process execution uses direct argument arrays, separate
  stdout/stderr, nonblocking `PeekNamedPipe` draining, output caps while data
  arrives, a monotonic deadline, and termination/wait cleanup. Verbose stderr
  is truncated and drained rather than blocking the child. Early pipe close is
  handled. Process-start failure is distinguished from failure after start so
  WSL cannot mix a failed Windows generation with a Linux generation.
- Windows PowerShell has a firm 10-second per-invocation deadline. Most direct
  measurements on `beck` were approximately 1.4–2.9 seconds. Isolated timeouts
  occurred at both 5 and 10 seconds while the host was heavily loaded; three
  subsequent full matrices passed, so intermittent cold-start timeout recovery
  is not claimed as eliminated. Output/resource limits are independent of this
  deadline.
- WSL2 invokes `powershell.exe` through the same backend and converts returned
  Windows paths with direct `wslpath -a -u PATH` arguments before the ordinary
  POSIX regular-file probe. Converted paths must be absolute, single-line,
  valid structured POSIX paths. Missing `wslpath`, conversion failure, and
  malformed output remain attached to the explicit file offer.
- WSL fallback selects the existing Linux CLIPBOARD backend only when interop
  is disabled, `powershell.exe` is absent, or process creation fails. A started
  helper's timeout/malformed/rejected/I/O failure never falls through to another
  clipboard generation. Never reads Linux PRIMARY.
- Interop disablement recognizes `/proc/sys/fs/binfmt_misc/WSLInterop` =
  `disabled`, `/etc/wsl.conf` `[interop] enabled=false`, and the explicit
  `THREECODE_WSL_CLIPBOARD_DISABLED=1` opt-out. Unset `WSL_INTEROP` is not
  treated as disabled because Microsoft documents PID/ancestor discovery.
- This task provides acquisition only. Editor attachment tokens, Ctrl-V/Alt-V,
  drag-and-drop, delivery, visible failure status, and draft lifecycle remain
  tasks 10–16.

### Files

- `src/threecode/clipboard_windows.nim`: STA PowerShell script, binary frame
  parser, Windows backend, DIB/PNG and file/text acquisition.
- `src/threecode/clipboard_process_windows.nim`: bounded native Windows process
  adapter and shared helper types.
- `src/threecode/clipboard_wsl.nim`: WSL2 backend, `wslpath` conversion,
  interop-disabled detection, and Linux fallback selection.
- `src/threecode/clipboard_process.nim`: helper results now record whether the
  process started, allowing selectors to distinguish exec failure from later
  I/O failure without changing the existing result variants.
- `src/threecode/clipboard.nim`: selects Windows process/backend support and
  Linux + WSL2 support; existing POSIX/macOS selection remains intact.
- `tests/core/test_windows_clipboard.nim`: deterministic protocol/backend/WSL
  tests and native Windows process-adapter tests.
- `tests/tools/windows_clipboard_probe.nim`: opt-in native acquisition probe.
- `tests/tools/windows_clipboard_fixture.ps1`: real Win32 fixtures and complete
  backup/restore support. Backup publication is all-or-nothing; restoration
  constructs one data object before clearing the live clipboard.
- `tests/tools/run_windows_clipboard_real.ps1`: opt-in real-host matrix. It
  preserves the only known-good backup if restoration fails instead of deleting
  it during cleanup.
- `tests/tools/linux_clipboard_probe.nim` and
  `tests/tools/run_linux_clipboard_real.sh`: feedback follow-up modes exercise
  the production WSL selector with real Wayland/X11 helpers for disabled and
  unavailable interop, plus current-generation recovery. No production backend
  behavior changed during the feedback pass.

## Regression evidence

The new test initially failed because `threecode/clipboard_windows` did not
exist (`testresults/imgpaste-task9-red.log`). Early red runs also exposed and
fixed test-harness errors; those are not counted as behavioral evidence.

Final development-host focused runs all exited 0:

| Suite | Observed result |
|---|---:|
| `tests/core/test_windows_clipboard.nim` | **14 OK, 0 failed** |
| `tests/core/test_clipboard.nim` | **27 OK, 0 failed** |
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed** |
| `tests/core/test_linux_clipboard.nim` | **20 OK, 0 failed** |
| `tests/core/test_macos_clipboard.nim` | **19 OK, 0 failed** |

Total: **112 passing checks, 0 failures**. The feedback rerun reproduced the
same 112/0 result; logs are Git-ignored
`testresults/imgpaste-task9-feedback-*.log` and
`testresults/imgpaste-task9-feedback-summary.log`. The earlier final logs are
`testresults/imgpaste-task9-final-*.log` and
`testresults/imgpaste-task9-final-summary.log`.

Representative command (run from the worktree):

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task9-final-test_windows_clipboard \
  tests/core/test_windows_clipboard.nim
```

The other six suites used the same flags, their own source file, and distinct
nimcaches. `git diff --check` exited 0. Windows semantic compilation and both
Windows executable links also exited 0; logs are
`testresults/imgpaste-task9-compat-win-build.log` and
`testresults/imgpaste-task9-compat-win-probe-build.log`.

The Windows test executable was built with:

```sh
nim c --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --os:windows --cpu:amd64 --cc:gcc \
  --gcc.exe:x86_64-w64-mingw32-gcc \
  --gcc.linkerexe:x86_64-w64-mingw32-gcc --passL:-static \
  --nimcache:/tmp/imgpaste-nimcache/task9-compat-win-test \
  --out:/tmp/imgpaste-task9-win/test_windows_clipboard.exe \
  tests/core/test_windows_clipboard.nim
```

The probe used the same target flags with its own nimcache/output and
`tests/tools/windows_clipboard_probe.nim`.

## Native `vmssh admin@beck` verification

The exact final test executable was transferred with `vmscp` and executed on
Windows, not Wine. It reported **7 OK, 0 failed**, exit 0. This includes six
deterministic Windows transport tests and the native process-adapter test.
The native adapter proved:

- direct arguments containing spaces, quotes, Unicode, backslashes, and shell
  metacharacters arrive unchanged and are not executed;
- an 8 KiB stdout stream against a 1 KiB cap returns `hprTooLarge`;
- 64 KiB stderr is drained/truncated to 4 KiB while `done` stdout survives;
- early stdout/stderr close followed by delayed process exit returns `done`
  and exit 0;
- a blocked child reaches `hprTimeout` within the bound and the opened child
  process handle waits to `WAIT_OBJECT_0`, proving termination.

Log: `testresults/imgpaste-task9-compat-native-test.log`.
Final test executable SHA-256:
`2ca9a35a5258bb5e7690906611754276180822ed8d87fe01696ed5de0509d5b1`.

The final expanded real matrix was run three consecutive times. Each executed
**26/26 cases with exit 0**, `failures=False`, and `REAL_MATRIX_STATUS=0`
(78/78 total case executions):

| Required behavior | Observed native evidence |
|---|---|
| Empty clipboard | Initial and final probes returned `empty ok`. |
| Bitmap | WinForms bitmap fixture returned valid **134-byte PNG, 16x12**. |
| Raw DIB / DIBV5 | Raw CF_DIB and DIBV5 fixtures each returned valid **136-byte PNG, 16x12**. |
| Binary-safe raw image | Raw PNG fixture returned **312 bytes, 16x12**; independent byte comparison passed. Fixture SHA-256 is `553db925f5e4d2783ed067724fbe23e472a7e361ac400d337f15a29e640e1ae6`. |
| Unicode file drop | Exact path `✓ image #1 'quoted' $(not-run).png` returned; source hash stayed unchanged. |
| File plus thumbnail | The file path won over the simultaneously offered bitmap. |
| Multiple files | Explicit **`cfRejected`**, with `multiple clipboard file references`; a timeout does not satisfy this assertion. |
| Multiline Unicode text | Exact 48-byte `first line\r\nsecond ✓ line\nthird √ [Image #1]` returned. |
| Legacy CF_TEXT | Exact 46-byte ASCII multiline fallback returned; full Unicode remains covered through UnicodeText. |
| Explicit empty text | Returned `text ok bytes=0 value=""`, distinct from empty clipboard. |
| Cleanup/restoration | `cleanup clipboard-restored-verified=yes`, `cleanup workdir-removed=yes`. |

Logs: `testresults/imgpaste-task9-compat-native-real2.log`,
`testresults/imgpaste-task9-compat-native-real3.log`, and
`testresults/imgpaste-task9-compat-native-real4.log`.
Final probe executable SHA-256:
`8e12f4adea356bdd7dba01607db6ee4b2e74952a9f49183b3f4d05dd6b325dfc`.

The runner used trusted fixture script blocks because the host execution policy
blocks `-File` scripts. It did not change execution policy or install helpers.
The production backend itself uses `-EncodedCommand` and was exercised through
the compiled Nim probe/process adapter. Transferred executables, fixtures, and
logs were removed from `beck` after evidence was captured; a final remote search
reported no task processes, workdirs, or `imgpaste-task9*` temporary files.

For a future native rerun, build the probe with the isolated Windows flags,
transfer the probe/fixture/runner/tiny fixtures, and invoke the runner as an
encoded PowerShell command on Windows. Do not use Wine as native evidence.

## Discovery and correction record

Native testing exposed issues that deterministic mocks did not catch:

- WinForms presence/fetch must use the registered format **name** consistently.
  Fetching DIB by numeric ID returned null on this host even when presence by
  name was true. This initially produced `unsupported DIB representation`.
- CF_DIB starts at `BITMAPINFOHEADER` after stripping exactly the 14-byte BMP
  file header. `bfOffBits` is the pixel offset, not the DIB header location.
  The first DIB fixture used it incorrectly and was rejected as corrupt.
- DIB palette/bitfield offsets matter; a fixed `14 + 40` pixel offset is not
  sufficient for the 1-bit fixture. The implementation now computes the offset
  and checks dimensions before GDI+ conversion. DIBV5 offers are also accepted
  and passed the same native 16x12 conversion check.
- Legacy CF_TEXT converted `✓` to `?` and `√` to `v` inside Windows before the
  backend read it. The fallback test therefore uses exact ASCII text; Unicode
  preservation is tested through UnicodeText and is not falsely attributed to
  the ANSI format.
- Cold PowerShell commonly took 1.4–2.9 seconds on `beck`. One 5-second read
  and, in a later frozen-candidate run, one initial 10-second read timed out.
  The deadline remains a firm 10 seconds. Twelve subsequent isolated probes and
  six subsequent full matrices passed, but the isolated 10-second timeout is
  retained as an unresolved intermittent constraint, not hidden by the green
  reruns. The development host load average was approximately 10–12 during
  investigation; causation is not proven. The final expanded matrix subsequently
  passed three consecutive 26/26 runs without a timeout.
- PowerShell 5.1 host quirks affected the test runner (`$LASTEXITCODE` staleness,
  empty `SetText`, `-File` execution policy, and array binding), not the typed
  acquisition contract. The final runner avoids those host-specific traps and
  preserves backups on failed restoration.
- Early adapter drafts could sleep after process exit or reopen a PID after
  osproc closed its handle. The final adapter uses only documented osproc
  lifecycle operations, drains pipes to EOF, and never reopens a potentially
  recycled PID. Native early-close and termination cases cover these paths.

Earlier failing logs remain in Git-ignored `testresults/imgpaste-task9-*.log`;
only the final logs named above are claimed as passing evidence. The isolated
10-second failure is specifically retained in
`testresults/imgpaste-task9-release-native-real.log` (initial empty probe
`cfTimeout`; all later cases passed; restoration verified).

## WSL2 verification and blocker

### Feedback follow-up: availability and real fallback/recovery checks

WSL availability was checked again after the feedback. The complete command
output is retained in Git-ignored
`testresults/imgpaste-task9-feedback-wsl-availability.log`:

- Development host: `Linux lucien 7.3.5-2-cachyos`, not Microsoft/WSL; no
  `powershell.exe`, `wslpath`, `/run/WSL`, or WSLInterop entry was available.
- `vmssh admin@beck powershell -NoProfile -NonInteractive -Command
  'wsl.exe --status; wsl.exe -l -v'`: both reported **The Windows Subsystem for
  Linux is not installed**.
- `david`, `martin.ismo`, and `ismo` returned ordinary `Linux`;
  `david.ismo`, `jules`, `gregory`, `masakazu`, `ravi`, and `jan` were
  unavailable. No WSL2 endpoint was found, so no native WSL run is claimed.

The Linux real-clipboard probe and runner were extended to exercise the
**production `nativeWslClipboardBackend` selector** with real helpers. These
are real Linux fallback/recovery checks on a non-WSL host, not substitutes for
native Windows-to-WSL transport:

| Check | Observed result |
|---|---|
| `THREECODE_WSL_CLIPBOARD_DISABLED=1`, private Wayland CLIPBOARD | Case 8 returned exact `WSL-DISABLED-FALLBACK`, exit 0. |
| Same opt-out, private X11 CLIPBOARD | Case 20 returned exact `WSL-DISABLED-FALLBACK-X11`, exit 0. |
| PowerShell unavailable through restricted PATH, X11 | Case 21 returned exact `WSL-UNAVAILABLE-FALLBACK`, exit 0. |
| Disabled first generation | Case 22 returned `DISABLED-FIRST`, exit 0. |
| Clipboard changed and opt-out removed; PowerShell still unavailable | Case 23 returned new `RECOVERED-SECOND`, explicitly rejecting stale `DISABLED-FIRST`, exit 0. |
| PRIMARY versus CLIPBOARD | Independent values remained distinct; backend returned `CLIPBOARD-EXPLICIT`, never PRIMARY. |
| Cleanup | Sway/Xvfb stopped; pre-existing host X entries unchanged; `real-matrix-status=0`. |

The complete real matrix passed **29/29 cases**, including binary PNG compared
by `cmp` and SHA-256, Unicode paths/text, empty clipboard, missing helpers, and
unavailable displays. Log:
`testresults/imgpaste-task9-feedback-linux-real-final.log`.

Commands used from the worktree:

```sh
nim c --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task9-feedback-linux-probe-final \
  --out:/tmp/imgpaste-task9-feedback-bin/linux_clipboard_probe \
  tests/tools/linux_clipboard_probe.nim

bash tests/tools/run_linux_clipboard_real.sh \
  /tmp/imgpaste-task9-feedback-bin/linux_clipboard_probe \
  "$PWD/testresults/imgpaste-task9-feedback-linux-real-final.log"
```

The focused feedback command for deterministic WSL behavior was:

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task9-feedback-test_windows_clipboard \
  tests/core/test_windows_clipboard.nim
```

It passed **14 OK, 0 failed**. Windows semantic compilation also exited 0;
see `testresults/imgpaste-task9-feedback-semantic.log`.

### Deterministic coverage and native-WSL limitation

Deterministic WSL tests cover image/text pass-through, Windows-to-POSIX path
conversion before the real probe, exact `wslpath -a -u` arguments, Unicode and
spaces, missing converter/helper, timeout/oversize/malformed output, explicit
interop opt-out, unavailable interop with Linux recovery, recovery on a later
successful read, and the rule that a started helper failure never mixes in a
Linux generation. Interop parser tests cover `enabled`, `disabled`,
`[interop] enabled=false`, unrelated sections, and explicit opt-out.

**End-to-end WSL2 interoperability is unverified.** No separate WSL2 endpoint
was available. The development host is native CachyOS Linux, not WSL;
`vmssh admin@beck` reports `The Windows Subsystem for Linux is not installed`.
Other reachable SSH hosts checked were not WSL. WSL was not installed and VM
configuration was not changed. `/home/carlo/vm/windows-11-init.md` records that
nested Hyper-V/WSL2 previously wedged this host's kernel 7.3.x and that the
current disk is a stock reinstall; reinstalling WSL would be a risky external
change outside this task.

Microsoft references used to correct the implementation assumptions:

- WSL interop technical documentation: `WSL_INTEROP` is optional, sockets live
  under `/run/WSL`, and unset variables use PID/ancestor discovery.
- Microsoft Learn filesystem/interop documentation: Windows executables run
  through binfmt; `/proc/sys/fs/binfmt_misc/WSLInterop` controls disablement;
  `/etc/wsl.conf` has `[interop] enabled`.
- Microsoft WSL release notes/source for `wslpath`: `-a` forces absolute form
  and `-u` selects Windows-to-WSL conversion.

These sources establish configuration semantics, not a claim of real WSL
clipboard execution. Real `powershell.exe` transport through WSL binfmt, real
`wslpath` output, DrvFs file probing, WSLg/Linux fallback interaction, and
physical interop-disabled recovery through the Windows/WSL boundary remain to
be exercised on a suitable WSL2 host. Real Linux fallback and current-data
recovery were exercised separately as documented above.

## Remaining verification limits and new constraints

- Physical Explorer Ctrl-C, Snipping Tool/Win-Shift-S, and drag-and-drop were
  not automated. Real WinForms bitmap, raw DIB, raw PNG, file-drop, thumbnail,
  text, and empty clipboard objects were exercised through the actual Windows
  clipboard and compiled backend.
- Clipboard backup/restore covers formats that can be represented safely by the
  fixture. It refuses unknown object-only formats rather than risking loss; the
  final run's original clipboard was supported and restoration was verified by
  a second backup and recursive name/SHA-256 comparison.
- The 10-second deadline applies per PowerShell invocation. Output, decoded
  text, DIB input, pixel count, and PNG size have independent bounds. One
  initial read still hit that deadline in a frozen-candidate run; 12 later
  isolated probes and six full matrices passed (three 22-case and three final
  26-case runs). Intermittent cold-start timeout behavior remains unresolved;
  callers must preserve the editable
  draft and allow a later retry (editor status/retry UI is task 15).
- Windows and WSL helpers are separate process operations. A clipboard owner
  can change between fixture setup and acquisition or between path conversion
  and the later filesystem probe; explicit failures remain fail-closed.
- Native Windows executables were built with development-host Nim 2.4.4/MinGW
  and run on Windows. This is real Windows behavior, but not a build performed
  by the host's installed Nim 2.4.2.
- No real WSL2, editor integration, real-terminal attachment rendering, full
  suite, or full visual shakedown is claimed.
