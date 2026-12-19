# Task 10 verification: atomic inline attachment editing

Date: 2026-12-19  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Compiler: Nim 2.4.4, Linux amd64, ORC

`.3code/cyber` was not edited. No full suite was run. Existing uncommitted
changes from tasks 1–9 were preserved. No native Windows (`beck`), native
macOS (`stefani`), or physical-terminal run is claimed; the visual checks use
the existing in-memory `ttty` grid.

## Result

Added attachment-aware editor draft state in `src/threecode/minline.nim` and
focused visual coverage in `tests/core/test_inline_attachments.nim`.

- `LineEditor.attachments` is an ordered sequence of `EditorAttachment`
  values. Each carries the captured `DraftAttachment` (including its stable
  nonzero `AttachmentId` and bytes) and its exact `[Image #N]` display-byte
  span in `Line.text`.
- `LineEditor.attachmentStore` owns the existing disposable draft store.
  `insertAttachment` validates that the ID is already captured by that store,
  rejects duplicate insertion, and takes the capture's existing draft
  ownership only on success. The stored payload-fresh snapshot, not mutable
  caller fields, supplies the inserted value.
- `attachmentsEnabled` defaults to false. Insertion also rejects hidden and
  wizard editors. No clipboard, path, or keybinding acquisition was added in
  this task.
- Insertion builds a complete candidate text/span sequence before changing
  the live draft. It supports empty/populated prompts, middle insertion,
  consecutive attachments, and forward or reverse plain-text selection
  replacement. It refuses to split an existing attachment or replace a
  selection intersecting one; complete attachment selection/deletion belongs
  to task 11.
- Display numbers are positional, but identities are not. Rebuilding after
  middle insertion derives new labels only at metadata-owned spans. Literal
  user-typed `[Image #N]` text is never parsed and remains unchanged even
  when it equals a derived label.
- Existing rendering and cursor geometry consume `Line.text` unchanged, so
  standalone and fat-prompt painters render the same labels without source
  paths or temporary filenames. Ordinary insert-mode text insertion shifts
  subsequent attachment spans.

## Failing coverage before implementation

The new focused suite was run before `insertAttachment` and the editor fields
existed. It failed compilation with:

```text
tests/core/test_inline_attachments.nim(18, 20) Error: undeclared field: 'attachmentStore'
```

Exit status was 1. Log: `testresults/imgpaste-task10-red.log` (Git-ignored).
An intermediate implementation run also exposed and fixed middle-insertion
ordering; that log is `testresults/imgpaste-task10-inline-1.log`.

The pre-implementation existing editor baseline passed **252 OK, 0 failed**:
`testresults/imgpaste-task10-baseline-minline.log`.

## Final behavioral evidence

All commands used isolated parent configuration, this worktree's `src` and
`tests`, `--noNimblePath`, the locked dependency paths from
`docs/imgpaste-task1-baseline.md`, and distinct nimcaches.

| Focused target | Observed result | Log |
|---|---:|---|
| `tests/core/test_inline_attachments.nim` | **9 OK, 0 failed**, exit 0 | `testresults/imgpaste-task10-feedback-inline_attachments.log` |
| `tests/core/test_minline.nim` | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task10-feedback-minline.log` |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task10-feedback-attachment_contracts.log` |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task10-feedback-attachment_storage.log` |

Total: **281 passing checks, 0 failures**. `git diff --check` exited 0.
A fresh production build of `src/threecode.nim` with `-d:noNotify
-d:providerStub --threads:on` exited 0. Its complete output is in
`testresults/imgpaste-task10-feedback-production-build.log`; the final linker
output was:

```text
CC: threecode/orchestrator.nim
CC: threecode.nim
Hint:  [Link]
Hint: mm: orc; threads: on; opt: none (DEBUG BUILD, `-d:release` generates faster code)
11075 lines; 45.410s; 16.234MiB peakmem; proj: /home/carlo/p/3code/dev/imgpaste/src/threecode.nim; out: /tmp/imgpaste-task10-feedback-3code [SuccessX]
```

This is a compile/link check, not counted as behavioral evidence.

### Feedback rerun: observed passing output

The feedback rerun executed all four focused targets again from the current
sources. Every command exited 0 and produced zero `[FAILED]` lines. The
attachment contract and immutable-storage output was:

```text
[Suite] clipboard outcome contract
  [OK] an injected reader preserves every distinct outcome
  [OK] a nil reader is an explicit unavailable result
  [OK] outcome variants cannot mix representations
  [OK] empty text, empty clipboard, and failures are not equal

[Suite] draft attachment identity contract
  [OK] identity is stable, nonzero, and independent of display labels
  [OK] identities are draft-local and never reused within a draft
  [OK] draft values carry identity and state, not label-derived identity
  [OK] all lifecycle states are explicit

[Suite] draft attachment capture and immutable storage
  [OK] all supported formats are validated by content and copied
  [OK] changing the clipboard buffer cannot change a captured image
  [OK] modifying and deleting the source file cannot change a capture
  [OK] invalid and truncated images fail without consuming storage or identity
  [OK] byte, count, aggregate, and pixel limits are explicit
  [OK] file capture rejects missing, non-regular, oversized, and non-image inputs

[Suite] draft attachment ownership and cleanup
  [OK] cancellation releases an unreferenced value and is idempotent
  [OK] cancellation preserves recoverable and submitting owners until release
  [OK] deletion retains undo data until the recoverable owner releases it
  [OK] independent undo states retain bytes until the final release
  [OK] failed submission returns the same editable bytes
  [OK] capture failure and normal shutdown leave no draft resources
```

The complete visual regression output was:

```text
[Suite] minline editor: inline attachment drafts
  [OK] attachment insertion into an empty prompt renders one stable label
  [OK] attachment insertion into populated prompts preserves text and position
  [OK] attachment insertion replaces only the selected text
  [OK] consecutive attachments retain distinct identities and insertion order
  [OK] repeated redraws are byte-stable and never duplicate attachments
  [OK] reverse text selection is replaced at its visual start
  [OK] disabled and hidden prompts reject attachments without phantom labels
  [OK] positional relabeling preserves identity across the two-digit boundary
  [OK] literal lookalike labels remain text and never gain identity
```

The existing editor regression target independently reported **252 `[OK]`
lines and zero `[FAILED]` lines**. The machine-readable rerun summary is
`testresults/imgpaste-task10-feedback-summary.log`:

```text
inline_attachments exit=0 OK=9 FAILED=0
attachment_contracts exit=0 OK=8 FAILED=0
attachment_storage exit=0 OK=12 FAILED=0
minline exit=0 OK=252 FAILED=0
```

Representative command (run from the worktree):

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
  --nimcache:/tmp/imgpaste-nimcache/task10-final-inline \
  tests/core/test_inline_attachments.nim
```

The other test targets used the same flags and separate nimcaches.

### Visual cases exercised

The grid assertions cover:

1. Empty prompt: exactly `> [Image #1]`, stable ID/bytes, and no diagnostic
   source path on screen.
2. Populated prompt: insertion before existing text, following text entry,
   and middle insertion with correct positional labels and preserved IDs.
3. Selected-text replacement in both selection directions, with the caret
   after the inserted label and no remaining selection.
4. Consecutive attachments: adjacent spans, two distinct IDs, and exactly
   `[Image #1][Image #2]`.
5. Four repeated full redraws: identical text and row spans, no duplicated
   attachment, and no internal source names.
6. Literal lookalikes before, after, and between real attachments: no label
   parser manufactures identity and positional relabeling leaves typed text
   untouched.
7. Disabled and hidden prompts: rejected insertion produces no label or
   attachment metadata.
8. Ten attachments with middle insertion: the `#9`/`#10` width transition
   preserves every original ID and every metadata-owned span.

## Newly discovered constraints and remaining boundaries

- A zero-width text anchor cannot represent consecutive attachments or the
  caret seats on their two sides. The implemented representation therefore
  uses explicit nonzero display-byte spans plus identity metadata. A private
  control-byte marker was considered and rejected because it would leak into
  existing text-only submission/history/host paths.
- Labels are derived display state, not identity. Any later editing operation
  that reorders attachments must rebuild positional labels from ordered
  metadata while retaining each `DraftAttachment.id`; it must never search or
  replace label syntax globally.
- Attachment-aware cursor/word movement, whole-unit selection/deletion, cut,
  undo/redo, resource release, multiline/wrapped-token behavior, and resize
  coverage remain task 11. Existing undo snapshots and history views are
  still text-only, so task 10 does not claim attachment-safe undo/history.
- Clipboard/keybinding acquisition remains tasks 12–13. Submission stripping
  of metadata-owned label spans and ordered image delivery remain task 14;
  lifecycle transfer and cancellation cleanup remain task 16.
- The new tests prove the editor's in-memory terminal model, not physical
  terminal wrapping/cursor behavior or native Windows/macOS integration.
