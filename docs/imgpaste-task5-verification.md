# Task 5 verification: draft attachment storage

Date: 2026-12-18  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Compiler: Nim 2.4.4, Linux amd64, ORC

## Result

Fresh focused `nim c -r` runs against the final source all exited 0:

| Test | Result | Raw log (Git-ignored) |
|---|---:|---|
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed** | `testresults/imgpaste-task5-final-storage.log` |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed** | `testresults/imgpaste-task5-final-contracts.log` |
| `tests/core/test_images.nim` | **19 OK, 0 failed** | `testresults/imgpaste-task5-final-images.log` |
| `tests/core/test_pastedpaths.nim` | **12 OK, 0 failed** | `testresults/imgpaste-task5-final-paths.log` |

Total: **51 passing tests/checks, 0 failures**. The new test initially failed
to compile because the storage types did not exist
(`testresults/imgpaste-task5-red.log`), establishing the regression before
implementation. An intermediate behavioral run exposed failed-submission
custody loss; the implementation now returns that ownership to the editable
draft. A subsequent review added coverage proving independent undo states
retain bytes until their final release.

`git diff --check` passed. Windows and macOS cross-target `nim check` runs
also exited 0; logs are `testresults/imgpaste-task5-check-windows.log` and
`testresults/imgpaste-task5-check-macos.log`. These are semantic compilation
checks, not native execution.

## Commands

Run from `/home/carlo/p/3code/dev/imgpaste`.

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task5-verified-storage \
  tests/core/test_attachment_storage.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task5-final-contracts \
  tests/core/test_attachment_contracts.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task5-final-images \
  tests/core/test_images.nim

nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task5-final-paths \
  tests/core/test_pastedpaths.nim
```

Cross-target semantic checks used the same paths with `nim check`, a distinct
nimcache, and `--os:windows --cpu:amd64` or `--os:macosx --cpu:amd64`.

## Implementation and coverage

- New `src/threecode/attachmentstorage.nim` keeps storage separate from the
  task-2 identity contract, clipboard acquisition, path recognition, editor,
  and delivery. Captures use private in-memory strings; no temporary filename
  is created or exposed.
- `captureImage` requires both shared magic-byte recognition and positive
  dimensions from `imageDimensionsFromData`. It covers PNG, JPEG, GIF, WebP,
  and BMP independently of the diagnostic source name or filename suffix.
- Limits are explicit and positive: default 32 attachments per draft, 16 MiB
  per attachment, 64 MiB aggregate per draft, and 40,000,000 source pixels.
  Byte/count/aggregate checks occur before image-header work and again under
  the store lock before insertion. Pixel multiplication is overflow-safe.
  These are draft-resource limits, not replacements for the existing vision
  encoding budget or `MaxAttachPerMessage = 3` delivery cap.
- `captureImageFile` stats before opening, accepts only regular files, checks
  size before allocation, and reads through a fixed 64 KiB buffer with a
  one-byte over-limit probe. POSIX opens use `O_NONBLOCK` and the opened handle
  is stat'ed again, preventing a path-swap from turning capture into a FIFO
  read. Missing/unreadable, non-regular, oversized, and non-image inputs fail
  without consuming storage or identity.
- Captured and returned `DraftAttachment.data` values are payload-fresh copies.
  Tests mutate the original clipboard buffer, a returned capture, and a
  snapshot; stored bytes remain unchanged. They also modify and delete a
  source file after capture and verify the captured bytes and detected format
  remain unchanged.
- The store serializes operations with a lock but does not perform file I/O
  while holding it. Editor callers must still invoke acquisition/capture via
  `withMutateUnlocked` or before acquiring the editor mutation lock.
- Ownership counts distinguish draft, recoverable, and submitting references.
  Multiple undo states can independently retain the same identity. Cancellation
  releases only the draft reference; the final owner releases the bytes.
  Repeated cleanup is harmless. Failed submission returns the same identity
  and bytes to the editable draft. Successful submission transfer is task 16.
- `close` is idempotent, rejects subsequent operations, and releases all values
  still owned by the disposable store. Capture failure and normal shutdown
  tests verify zero remaining entries/bytes. A same-named persistent image
  remains untouched; the store has no session-image path or cleanup operation.

## Verification limits and new constraints

- No native Windows (`beck`), macOS (`stefani`), desktop clipboard, real
  terminal, or full-suite run was performed. No clipboard backend was added;
  simulated clipboard-buffer mutation is not desktop clipboard verification.
- The store's lock prevents concurrent store mutation, but Nim ORC values must
  still be handed across threads as payload-fresh copies with destruction in
  the receiving owner's critical section. `snapshot` and capture results use
  fresh payloads; a bare alias outside this API is not a safe handoff.
- A `close` releases the store's remaining custody. Task 16 must ensure a
  successfully delivered image has independent controller/session ownership
  before closing or releasing its draft reference.
- Header/dimension validation is intentionally the existing shared sniffer,
  not full pixel decoding. Encoding failures remain a later delivery concern.
- `.3code/cyber` was not edited.
