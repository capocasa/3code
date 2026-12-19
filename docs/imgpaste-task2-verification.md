# Task 2 verification: attachment and clipboard contracts

Date: 2026-12-18  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Compiler: Nim 2.4.4, Linux amd64, ORC

## Observed results

Both commands below were rerun after the task-feedback request. Each exited
with status 0. These are fresh compile-and-run results, not inferred from an
earlier log.

| Test | Result | Raw log (Git-ignored) |
|---|---:|---|
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** | `testresults/imgpaste-task2-feedback-contract.log` |
| `tests/core/test_minline.nim` | **250 OK, 0 failed** | `testresults/imgpaste-task2-feedback-minline.log` |

The focused run compiled `threecode/attachments.nim`,
`threecode/clipboard.nim`, and `test_attachment_contracts.nim`, linked the
test executable, and printed all eight `[OK]` results. Its coverage includes
all clipboard outcome variants, empty text versus empty clipboard, backend
failure variants, injected and nil readers, draft-local identity allocation,
label-independent identity, and explicit lifecycle states.

The regression run compiled and ran the existing editor suite. All 250
checks passed, including the existing Ctrl-V/Ctrl-Q behavior; task 2 did not
change keybindings or editor behavior.

## Commands

Run from `/home/carlo/p/3code/dev/imgpaste`.

Focused contract test:

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task2-feedback-contract \
  tests/core/test_attachment_contracts.nim
```

Existing editor regression (locked dependency paths are the same as the task
1 baseline):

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
  --nimcache:/tmp/imgpaste-nimcache/task2-feedback-minline \
  tests/core/test_minline.nim
```

`--skipParentCfg:on`, explicit worktree source/test paths, `--noNimblePath`,
and the locked dependency paths are required here to avoid compiling a parent
checkout or selecting an older dependency, as documented in the task 1
baseline.

## Scope and newly confirmed constraints

- No desktop clipboard, platform helper, subprocess, terminal, or network is
  used by the focused test; its reader is a scripted injected closure.
- Task 2 defines types and ownership rules only. Capture/storage, acquisition
  priority, native platform readers, editor integration, and submission are
  deliberately left to their later tasks.
- Nim case-object fields can compile even when inactive; accessing one raises
  `FieldDefect` at runtime. The test asserts that observed behavior rather
  than incorrectly expecting a compile error.
- Attachment IDs are draft-local. Cross-thread delivery still needs a draft
  owner plus payload-fresh ORC copies, as stated in `attachments.nim`.
- Cleanup semantics are documented as ownership release, not guaranteed
  secure erasure of memory.
- No native Windows, macOS, WSL2, Wayland, X11, SSH, or real-terminal
  clipboard validation was performed. No full suite was run.
