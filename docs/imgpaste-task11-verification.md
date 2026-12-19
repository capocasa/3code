# Task 11 verification: complete attachment editing semantics

Date: 2026-12-19  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Compiler: Nim 2.4.4, Linux amd64, ORC

`.3code/cyber` was not edited. No full suite was run. Existing uncommitted
changes from tasks 1–10 were preserved. No native Windows (`beck`), native
macOS (`stefani`), WSL2, or physical-terminal run is claimed; visual checks
use the existing in-memory `ttty` grid.

## Result

Attachment editing is now atomic across cursor and word motion, selection,
backspace, forward delete, range kills, cut/copy, text and attachment
replacement, replace mode, undo, and redo. Stable `AttachmentId` values and
captured bytes survive reversible operations. Live, undo/redo, history,
search, and prefill owners use the existing counted draft-store ownership;
resources are released when the final recoverable reference disappears.

Principal changes:

- `src/threecode/minline.nim:1910` adds metadata-based attachment boundary
  lookup and whole-span range expansion. Literal `[Image #N]` text remains
  ordinary text because only metadata-owned spans are expanded or relabelled.
- `src/threecode/minline.nim:1970` centralizes range removal and positional
  relabeling. `replaceCandidate`/`commitCandidate` at lines 2303/2346 build a
  complete candidate before mutation, including `#9`→`#10` width changes.
- `src/threecode/minline.nim:2065` adds attachment-carrying undo snapshots,
  redo snapshots, eviction, and ownership transfer. New edits invalidate redo
  and release its recoverable references.
- `src/threecode/minline.nim:2218` adds atomic left/right targets;
  lines 2501–2556 add word motion and forward-kill boundaries. Vertical
  motion, selection, character search, and mark exchange normalize targets to
  attachment boundaries.
- `src/threecode/minline.nim:3136` preserves identities through in-memory
  history sidecars without changing the plain-text persistent history format.
  Search accept/abort at lines 3291–3360 transfers or releases the same
  ownership, including the no-match case.
- `src/threecode/minline.nim:2148` adds explicit live-discard, host-reset,
  and prefill stash/restore boundaries. `resetForRead` clears stale live,
  history, search, and recoverable state without manufacturing attachments
  from plain prefill text.
- `src/threecode/vim.nim` routes normal-mode movement, deletion, replacement,
  paste, line change, and join through the same attachment-safe primitives.
- `src/threecode/readline.nim` adds configurable `redo`, default
  `CtrlShiftR`; existing undo and revert-line bindings are unchanged.
- `src/threecode/engine.nim:1635` and `src/threecode/fatprompt/runtime.nim`
  use the explicit reset/prefill helpers instead of clearing only `Line.text`.
  External-editor replacement is refused with a bell when attachments are
  present, because arbitrary external text cannot preserve their identity.

Task 14 submission stripping/delivery and task 16 submission custody transfer
remain separate. This task does not claim end-to-end image submission.

## Failing coverage before implementation

The task-10 baseline first passed all 9 existing attachment cases:

```text
testresults/imgpaste-task11-baseline-inline.log
[Suite] minline editor: inline attachment drafts
  9 [OK], 0 [FAILED]
```

The new focused suite was then run before the editing/redo implementation.
It failed compilation at the missing `redoStack` API, exit status 1:

```text
testresults/imgpaste-task11-red.log
tests/core/test_inline_attachments.nim(201, 7) Error: undeclared field: 'redoStack'
```

Intermediate behavioral runs exposed and fixed real candidate-span and
ownership bugs rather than weakening assertions. Representative logs are
`testresults/imgpaste-task11-run-2.log` through `run-5.log`,
`imgpaste-task11-minline-1.log` (forward-word compatibility), and
`imgpaste-task11-check-inline.log` (final green run).

## Final behavioral evidence

### Feedback rerun from current sources

All five focused targets and the production link were rerun after the feedback
request. No product or test source changed during this rerun. Every command
used `--skipParentCfg:on`, this worktree's `src` and `tests`, `--noNimblePath`,
the locked dependency paths from `docs/imgpaste-task1-baseline.md`, and fresh,
distinct nimcaches. Storage and contract tests used only the isolated
source/test paths.

| Focused target | Observed result | Fresh log |
|---|---:|---|
| `tests/core/test_inline_attachments.nim` | **25 OK, 0 failed**, exit 0 | `testresults/imgpaste-task11-feedback-inline.log` |
| `tests/core/test_minline.nim` | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task11-feedback-minline.log` |
| `tests/core/test_vim.nim` | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task11-feedback-vim.log` |
| `tests/core/test_attachment_storage.nim` | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task11-feedback-storage.log` |
| `tests/core/test_attachment_contracts.nim` | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task11-feedback-contracts.log` |

Total: **346 passing checks, 0 failures**. `git diff --check` exited 0.
The complete inline visual output, including every `[OK]` case, is recorded in
`testresults/imgpaste-task11-feedback-inline.log`.

A fresh production build of `src/threecode.nim` with `-d:noNotify
-d:providerStub --threads:on` exited 0. Its complete output is in
`testresults/imgpaste-task11-feedback-production.log`; observed linker output:

```text
CC: threecode/orchestrator.nim
CC: threecode.nim
Hint:  [Link]
Hint: mm: orc; threads: on; opt: none (DEBUG BUILD, `-d:release` generates faster code)
11075 lines; 30.659s; 16.234MiB peakmem; proj: /home/carlo/p/3code/dev/imgpaste/src/threecode.nim; out: /tmp/imgpaste-task11-feedback-3code [SuccessX]
```

`file /tmp/imgpaste-task11-feedback-3code` independently identified the result
as an `ELF 64-bit LSB pie executable, x86-64`. This is a compile/link check,
not counted as behavioral evidence.

The exact production-link command was:

```sh
ROOT=/home/carlo/p/3code/dev/imgpaste
nim c --skipParentCfg:on \
  --path:$ROOT/src --path:$ROOT/tests \
  -d:ssl -d:testPlainHttp -d:noNotify -d:providerStub --threads:on \
  --noNimblePath \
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
  --nimcache:/tmp/imgpaste-nimcache/task11-feedback-production \
  --out:/tmp/imgpaste-task11-feedback-3code \
  $ROOT/src/threecode.nim
```

### Original final run

The pre-feedback run also passed the same **346 checks** and linked
successfully; its logs remain `imgpaste-task11-check-inline.log`,
`imgpaste-task11-final-{minline,vim,storage,contracts}.log`, and
`imgpaste-task11-check-production.log`.

### Representative command

Run from the worktree:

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
  --nimcache:/tmp/imgpaste-nimcache/task11-feedback-inline \
  tests/core/test_inline_attachments.nim
```

The other editor targets used the same flags and separate nimcaches.
Storage/contracts used:

```sh
nim c -r --skipParentCfg:on \
  --path:$PWD/src --path:$PWD/tests --noNimblePath \
  --nimcache:/tmp/imgpaste-nimcache/task11-feedback-storage \
  tests/core/test_attachment_storage.nim
```

## Visual and ownership cases exercised

The 25 attachment cases include the original 9 insertion cases plus:

1. Left/right crossing consecutive attachments as whole units.
2. Word motion in both directions and whole-unit selection in both directions.
3. Adjacent attachments retaining separate identities during word motion.
4. Backspace and forward delete removing exactly one unit, then undo restoring
   the same ID and bytes.
5. Selection cut, undo, redo, redo invalidation, and final resource release.
6. Interior programmatic selections expanding to complete attachment spans.
7. Replace-mode overwrite consuming a whole attachment, not one label byte.
8. History navigation stashing/restoring live identity without duplication.
9. Search abort restoring the exact draft and search accept releasing it.
10. Search accept with no match restoring rather than stranding the draft.
11. Bounded undo/redo activity followed by complete host-reset cleanup.
12. Multiline content at width 12, resize to width 19, wrapped label fragments,
    selection, and cursor row checked against `cursorVisual` after each layout.
13. Cancel/prefill round trip preserving ID, bytes, and exact cursor position.
14. Configurable redo key dispatch and plain-text prefill lookalike safety.

The vi suite independently covers normal-mode atomic delete/replace and undo.

## Newly discovered constraints and remaining boundaries

- Attachments behave as non-whitespace word tokens for motion, but forward
  word deletion retains readline's distinct leading-separator/one-word kill
  behavior. The two operations must not share one target helper.
- A selection or computed vertical/search target can be inside a displayed
  label even when ordinary caret motion cannot enter it. Range expansion and
  `nearestAttachmentBoundary` are therefore required at those boundaries.
- Search sidecars and their saved fields alias one ownership reference. They
  must not independently retain/release the same value; accept releases the
  sidecar, while abort/no-match accept transfers it back to live.
- Reset must clear live attachments, undo/redo, history sidecars, search state,
  and prefill together. Clearing only `Line.text` strands labels or resources.
- External text editing cannot prove preservation of metadata-owned label
  spans. Attachment-containing external edits are refused rather than silently
  dropping images; a future identity-preserving handoff can replace that policy.
- Cut/copy/yank remain text-only kill-ring operations. They never manufacture
  an attachment from a copied label; task 14/16 must define any richer transfer.
- These are `ttty` model checks, not proof of physical terminal wrap, scrollback,
  or cursor behavior. Native Windows/macOS editing and real-terminal resizing
  remain for task 17.
