# Task 4 verification: conservative pasted-path recognition

Date: 2026-12-18
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Compiler: Nim 2.4.4, Linux amd64, ORC

## Result

Fresh focused `nim c -r` runs against the final source all exited 0:

| Test | Result | Raw log (Git-ignored) |
|---|---:|---|
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** | `testresults/imgpaste-task4-final-paths.log` |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** | `testresults/imgpaste-task4-final-contracts.log` |
| `tests/core/test_minline.nim` | **250 OK, 0 failed** | `testresults/imgpaste-task4-final-minline.log` |

Total: **270 passing tests/checks, 0 failures**. The new test initially failed
to compile because `threecode/pastedpaths` did not exist
(`testresults/imgpaste-task4-red.log`), establishing the regression before
implementation. An intermediate implementation run also caught acceptance of
raw spaces in file URIs; that case is now covered and rejected.

`git diff --check` passed. Trailing-whitespace checks on both new Nim files
passed. The existing modified files from tasks 2–3 were not changed by task 4.

## Commands

Run from `/home/carlo/p/3code/dev/imgpaste`.

New parser test and existing attachment contracts:

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task4-final-paths \
  tests/core/test_pastedpaths.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task4-final-contracts \
  tests/core/test_attachment_contracts.nim
```

The minline run used the full locked dependency flags and isolated configuration
from `docs/imgpaste-task1-baseline.md`, with nimcache
`/tmp/imgpaste-nimcache/task4-final-minline`.

Semantic checks, not native execution:

```sh
nim check --skipParentCfg:on --path:$PWD/src --path:$PWD/tests \
  --noNimblePath --os:windows --cpu:amd64 \
  --nimcache:/tmp/imgpaste-nimcache/task4-check-windows-tests \
  tests/core/test_pastedpaths.nim

nim check --skipParentCfg:on --path:$PWD/src --noNimblePath \
  --os:macosx --cpu:amd64 \
  --nimcache:/tmp/imgpaste-nimcache/task4-check-macos \
  src/threecode/pastedpaths.nim
```

Both exited 0. Logs are `testresults/imgpaste-task4-check-windows-tests.log`
and `testresults/imgpaste-task4-check-macos.log`.

## Implementation and coverage

- New `src/threecode/pastedpaths.nim` is independent of clipboard, editor,
  image decoding, and delivery. `recognizePastedPath` accepts an injected
  filesystem probe and explicit POSIX/Windows/native path semantics.
- `PastedPathResult.originalText` is populated from the exact input on every
  path. `pprText` has no parsed path; `pprLocalFile` has a normalized path only
  after the probe reports an existing regular file. Rejection tests compare the
  complete original string byte-for-byte, including surrounding whitespace.
- Accepted forms include surrounding whitespace, matching single/double quotes,
  conservative backslash-space escaping on POSIX, relative paths, native drive
  paths, and strictly percent-decoded local `file://` URIs. Empty and
  case-insensitive `localhost` authorities are accepted; other authorities,
  userinfo, ports, query strings, fragments, raw URI whitespace, and backslashes
  are rejected. `+` is not converted to space.
- UTF-8 validation rejects overlong sequences, surrogates, truncated sequences,
  invalid continuation bytes, and values above U+10FFFF. NUL/control characters,
  malformed percent escapes, dangling escapes, unmatched/mismatched quotes,
  multiline payloads, unquoted multiple-path whitespace, and payloads over
  32 KiB are rejected before probing.
- Windows parsing explicitly rejects drive-relative/rooted/UNC/device paths,
  alternate data streams, reserved characters and device names, and trailing
  dot/space path components. Windows file URIs require the `/C:/...` drive form.
  These rules are tested through `pppWindows` on Linux; this is not native
  Windows filesystem proof.
- The default probe uses `getFileInfo(..., followSymlink = true)` and accepts
  only non-special `pcFile`. Real temporary-file tests cover ordinary files,
  spaces and percent encoding, directories, missing paths, a POSIX FIFO, and a
  symlink to a regular file. Recognition does not inspect the filename suffix
  or decide whether the file is an image; capture remains task 5.
- No editor or clipboard call site was integrated. Task 13 will route bracketed
  paste through this parser and insert `result.originalText` unchanged on
  `pprText`; task 6 will use the same parser for clipboard file references.

## Verification limits and new constraints

- No native Windows (`beck`), macOS (`stefani`), desktop clipboard, real
  terminal, or full-suite run was performed. Cross-OS `nim check` establishes
  semantic compilation only.
- Nim case objects do not receive automatic equality; the tests compare the
  result discriminant and `originalText` explicitly rather than using `==`.
- POSIX escaping is deliberately not a shell grammar: no expansion, command
  substitution, or general backslash escaping is performed. Windows whitespace
  requires matching quotes rather than backslash escaping.
- A symlink is accepted only when its target is a regular file. Capture must
  still copy bytes at attachment time; this parser provides no ownership or
  protection against subsequent source changes.
- `.3code/cyber` was not edited.
