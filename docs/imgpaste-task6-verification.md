# Task 6 verification: clipboard acquisition orchestration

Date: 2026-12-18
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Compiler: Nim 2.4.4, Linux amd64, ORC

## Result

### Fresh feedback rerun (recorded test execution)

After the review feedback, both affected suites were recompiled and rerun with
`nim c -r`. The commands streamed their complete output through `tee`; both
pipelines returned the Nim process's exit status 0. The resulting test binaries
were also rerun directly and both exited 0.

| Suite | Observed result | Exit status |
|---|---:|---:|
| `tests/core/test_clipboard.nim` | **27 `[OK]`, 0 `[FAILED]`** | 0 |
| `tests/core/test_minline.nim` | **252 `[OK]`, 0 `[FAILED]`** | 0 |

The acquisition run visibly reported all of the following:

```text
[Suite] clipboard acquisition priority
  [OK] raw image wins when image, file, and text are offered together
  [OK] lower-priority malformed offerings cannot displace an image
  [OK] a file reference wins over simultaneously offered text
  [OK] malformed text cannot displace a valid file reference
  [OK] unavailable image and empty file stages reach current text
  [OK] empty text remains text rather than becoming a stale fallback

[Suite] clipboard acquisition failures and recovery
  [OK] an entirely empty backend is explicitly empty
  [OK] a default snapshot is empty and a missing backend is unavailable
  [OK] a whole-backend timeout and unavailable result stay explicit
  [OK] all unavailable stages return unavailable without cached text
  [OK] malformed image data fails closed instead of using lower priority text
  [OK] a timed-out image backend fails closed and does not reuse older text
  [OK] rejected and timed-out file stages do not get replaced by text
  [OK] malformed and timed-out text stages remain explicit failures
  [OK] repeated reads recover without returning an earlier clipboard generation
```

The editor run visibly reported:

```text
[Suite] minline editor: clipboard failure recovery
  [OK] empty and failed clipboard reads never insert stale kill-ring text
  [OK] clipboard acquisition runs outside the mutation critical section
```

These are observed test names/results, not compile-only evidence. The recovery
test sequences image -> timeout -> fresh text -> empty and checks every outcome;
the editor test seeds `lastKill = "stale kill-ring contents"`, verifies an empty
read leaves the draft unchanged, then verifies a fresh read inserts only fresh
clipboard text and another empty read inserts nothing.

Fresh logs are `testresults/imgpaste-task6-feedback-clipboard.log` and
`testresults/imgpaste-task6-feedback-minline.log`. That directory is Git-ignored,
so the relevant output and exact status are recorded here in the tracked report.

### Complete focused regression set

Fresh focused `nim c -r` runs against the final source all exited 0:

| Test | Result | Raw log (Git-ignored) |
|---|---:|---|
| `tests/core/test_clipboard.nim` | **27 OK, 0 failed** | `testresults/imgpaste-task6-definitive-clipboard.log` |
| `tests/core/test_minline.nim` | **252 OK, 0 failed** | `testresults/imgpaste-task6-definitive-minline.log` |
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** | `testresults/imgpaste-task6-definitive-paths.log` |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** | `testresults/imgpaste-task6-definitive-contracts.log` |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed** | `testresults/imgpaste-task6-definitive-storage.log` |

Total: **311 passing tests/checks, 0 failures**. The new acquisition test
initially failed to compile because `ClipboardSnapshot`/`ClipboardBackend` did
not exist (`testresults/imgpaste-task6-red.log`). Intermediate runs exposed and
fixed two real boundary errors: structured paths were incorrectly reparsed as
shell-like text, and URI validation probed the filesystem before establishing
path/URI agreement.

A mutation check temporarily restored the old `lastKill` fallback. The new
editor test failed with `draftstale kill-ring contents`, proving the regression
is non-vacuous (`testresults/imgpaste-task6-mutation-minline.log`). The temporary
mutation was reverted and the definitive 252-check run passed.

`git diff --check` and trailing-whitespace checks on the new files passed.
Windows and macOS cross-target `nim check` runs exited 0 for the clipboard test
and module (`testresults/imgpaste-task6-definitive-check-{windows,macos}.log`).
Cross-target `nim check` of `test_minline.nim` also exited 0 on both targets
(`testresults/imgpaste-task6-release-check-minline-{windows,macos}.log`). These
are semantic compilation checks, not native execution.

## Commands

Run from `/home/carlo/p/3code/dev/imgpaste`.

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task6-definitive-clipboard \
  tests/core/test_clipboard.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task6-definitive-paths \
  tests/core/test_pastedpaths.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task6-definitive-contracts \
  tests/core/test_attachment_contracts.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task6-definitive-storage \
  tests/core/test_attachment_storage.nim
```

The feedback rerun used the same acquisition command with nimcache
`/tmp/imgpaste-nimcache/task6-feedback-clipboard`. Its minline command was:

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
  --nimcache:/tmp/imgpaste-nimcache/task6-feedback-minline \
  tests/core/test_minline.nim
```

Both feedback commands were piped through `tee` and checked with
`${PIPESTATUS[0]}`. Direct reruns of `tests/core/test_clipboard` and
`tests/core/test_minline` then returned `clipboard=0` and `minline=0`.

The earlier minline run used the same locked dependency flags and isolated
configuration from `docs/imgpaste-task1-baseline.md`, with nimcache
`/tmp/imgpaste-nimcache/task6-definitive-minline`.

Cross-target semantic checks used `nim check`, the same isolated paths,
`--os:windows --cpu:amd64` or `--os:macosx --cpu:amd64`, and distinct nimcaches.
The editor checks additionally used the locked dependency flags from task 1.

## Implementation and coverage

- `clipboard.nim` now defines `ClipboardSnapshot` and injectable
  `ClipboardBackend`. A backend returns all offerings from one current clipboard
  operation, avoiding the generation-mixing risk of independent image/file/text
  calls. Optional fields distinguish “not offered” from an explicit `ckEmpty`.
  A whole-operation `failure` represents backend timeout/unavailability and
  cannot be mixed with representation fields.
- `acquireClipboard` selects raw image, then copied local image-file reference,
  then text. A selected valid higher-priority representation is not displaced by
  malformed lower-priority offerings. Unavailable/unsupported higher stages can
  fall through. Malformed, rejected, and timed-out selected representations fail
  closed rather than silently becoming lower-priority text.
- Empty text remains `ckText`; an actually empty clipboard remains `ckEmpty`;
  nil backends and wholly unavailable backends remain `cfUnavailable`. No result
  is cached, and repeated scripted reads prove image -> timeout -> fresh text ->
  empty recovery never returns an earlier clipboard generation.
- Image bytes are bounded at 16 MiB and text at 512 KiB at this boundary. Native
  backends must also bound subprocess execution/output before constructing these
  values. Image format/dimension recognition remains deliberately deferred to
  task-5 capture; a missing MIME hint does not bypass or replace content checks.
- File references reuse conservative URI recognition and validate normalized
  structured paths separately. Structured paths treat spaces, quotes, and POSIX
  backslashes literally rather than as shell syntax. URI-only references are
  normalized; when path and URI are both present they must agree. Filesystem
  probing happens once after syntax/agreement checks and accepts only regular
  files. POSIX and explicit Windows path/URI cases are covered, including spaces,
  literal quotes/backslashes, remote hosts, mismatches, UNC rejection, missing
  files, and nil probes. No clipboard value is interpolated into a script.
- `pastedpaths.nim` adds `recognizeStructuredPath` for this distinct structured
  backend boundary. Existing bracketed-payload recognition and exact-text
  fallback are unchanged.
- `minline.nim` gains an optional legacy text-reader injection and removes the
  implicit `lastKill` fallback from `pasteClipboard`. Empty/failed reads leave
  the draft untouched; a later fresh read inserts only fresh text. Explicit yank
  still uses the kill ring. A lock-state test proves clipboard I/O occurs inside
  `withMutateUnlocked`, outside the editor mutation critical section.
- Keybindings, attachment editing/insertion, native platform helpers, bracketed
  paste routing, and submission remain later tasks. The orchestration API is not
  yet connected to image capture or the interactive host.

## Verification limits and new constraints

- No native Windows (`beck`), macOS (`stefani`), WSL2, Wayland, X11, SSH,
  desktop clipboard, helper subprocess, real terminal, or full-suite run was
  performed. Simulated timeout/malformed outcomes verify orchestration only;
  they do not prove native deadline enforcement. Tasks 7–9 must implement and
  test bounded platform I/O behind `ClipboardBackend`.
- Explicit `pppWindows` tests run on Linux and are not native Windows filesystem
  proof. Cross-OS `nim check` is not runtime validation.
- A single backend snapshot is intentional: independent staged subprocesses can
  observe different clipboard generations. Native implementations should obtain
  a coherent snapshot where the OS permits it, or document any unavoidable
  per-representation race rather than hiding it in the editor.
- Fail-closed handling of an explicit malformed/rejected higher-priority offer
  is deliberate: silently pasting lower-priority text could disclose or insert
  the wrong representation. Task 15 must present this as brief non-disruptive
  status while preserving the editable draft.
- The legacy string reader still collapses empty/failure to `""`; the editor no
  longer treats that as permission to insert kill-ring data. Task 12 must route
  the new typed backend rather than reconstructing outcomes from that string.
- `.3code/cyber` was not edited.
