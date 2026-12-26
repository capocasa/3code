# Task 14 verification: deliver pasted images through the vision pipeline

Date: 2026-12-19  
Worktree: `/home/carlo/p/3code/dev/imgpaste`  
Development host: Linux amd64, Nim 2.4.4, ORC

`.3code/cyber` was not edited. No full suite was run. Existing uncommitted changes from tasks 1–13 were preserved. Task 15 recoverable failures/visible status and task 16 submission custody/session lifecycle remain separate.

## Result

Draft attachments now cross idle, queued, and defensive direct interactive submission as payload-fresh captured bytes. `buildUserMessage` resolves them through the existing vision encoder and `imageContentBlocks`, with the existing `MaxAttachPerMessage = 3` cap applied to `@file` and draft images together. Image-only and mixed text/image prompts are supported. Metadata-owned labels are removed from model text but retained separately for transcript display; typed lookalike labels remain text. Deleted attachments are absent from the submission snapshot.

Provider block order is the existing pipeline order: **`@file` images first in mention order, then draft images in editor order**. The implementation does not claim byte-level interleaving between those two sources. Draft order itself is exact and covered on the provider wire.

Principal locations in the final source:

- `src/threecode/attachments.nim:49` — `SubmittedAttachment` and `SubmissionDraft`; offsets refer to original label-bearing editor text and support queue rejoin.
- `src/threecode/types.nim:530` — `InputEvent.text`, separate `displayText`, and ordered attachment payloads (fields at lines 532–536).
- `src/threecode/minline.nim:3444` — atomic queued-draft restoration, including image recapture and exact label spans.
- `src/threecode/minline.nim:3521` — `submissionDraft`: store-fresh snapshots, metadata-only label removal, original offsets.
- `src/threecode/images.nim:306` — `encodeBytesForVision`: securely-created short-lived input, existing `encodeForVision`, staging removal in `finally`, and staging-path sanitization in errors.
- `src/threecode/ui.nim:2424` — `buildUserMessage(..., attachments=...)`: existing `@file` resolution followed by ordered draft encoding and shared content blocks/limit.
- `src/threecode/fatprompt/runtime.nim:1077` — payload-fresh queue copies; controller consumes queue ownership with `move`.
- `src/threecode/fatprompt/runtime.nim:3245` — one `submissionEvent` contract for idle, queued, and direct fallback producers.
- `src/threecode.nim:1385` and `src/threecode.nim:1852` — queued and idle controller paths; the actual `buildUserMessage` attachment arguments are at lines 1456 and 2023.

## Failing coverage before implementation

The initial new tests failed because the submission and delivery interfaces did not exist:

- `testresults/imgpaste-task14-red-inline.log`, exit 1: `attempting to call undeclared routine: 'submissionDraft'`.
- `testresults/imgpaste-task14-red-attach.log`, exit 1: `unknown named parameter: attachments` for `buildUserMessage`.

A later ordering regression also failed before its fix (`testresults/imgpaste-task14-red-tie.log`, exit 1). That experiment established that stripped offsets alone cannot define `@file`/draft interleaving. The final contract therefore keeps the established `@file`-then-draft order instead of claiming an unsupported interleaving guarantee. Intermediate debug logs are not final evidence.

## Final behavioral evidence

Every final command used `--skipParentCfg:on`, explicit worktree `src`/`tests`, `--noNimblePath`, the locked dependency paths from `docs/imgpaste-task1-baseline.md`, and a distinct nimcache/output. Tests ran from the worktree root so fixtures resolved correctly.

| Surface | Observed final result | Authoritative log |
|---|---:|---|
| Inline editor, submission events, queue rejoin | **56 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-inline.log` |
| `buildUserMessage` attachment/@file delivery | **33 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-attach.log` |
| Provider-wire vision content | **3 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-wire.log` |
| Image recognition/encoding/content blocks | **19 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-images.log` |
| Minline regression | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-minline.log` |
| Draft attachment storage/ownership | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-storage.log` |
| Attachment contracts | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-contracts.log` |
| Existing session image persistence | **5 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-persist.log` |
| Pasted-path recognition | **12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-pastedpaths.log` |
| Vim attachment editing | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-vim.log` |
| Windows console record translation | **45 OK, 0 failed**, exit 0 | `testresults/imgpaste-task14-final-windowskeys.log` |

Total: **494 passing checks, 0 failures** across the eleven final behavioral targets. No final log contains `[FAILED]`.

Directly observed required cases include:

```text
[OK] image-only and mixed submissions strip only metadata-owned labels
[OK] deleted attachments never enter the submission payload
[OK] queue rejoin restores ordered images and preserves the current draft
[OK] input queue preserves image bytes, offsets, and separate display text
[OK] editor submission event carries stripped text and fresh image bytes
[OK] submissionEvent keeps command-looking captions as image prompts
[OK] image-only prompt delivers exact encoder bytes without a source path
[OK] mixed prompt preserves text, @file, and draft order and exact bytes
[OK] @file images precede drafts and drafts retain editor order
[OK] draft and @file images share the three-image per-message limit
[OK] invalid captured data reports an error without staging or source paths
[OK] captured draft images reach the provider in exact order and format
```

The provider-wire test builds a real `buildUserMessage` content array from two different captured fixtures, sends it through `callModel` with the HTTP stub, and compares the recorded request's exact block count, order, data URIs, and decoded bytes against independent `encodeForVision` outputs. It also checks that private source names and `3code-draft-` staging names are absent from the request and that no staging file remains.

The editor-to-queue test clears the source editor/store before polling the event and still observes both original images, proving the queued payload owns independent bytes rather than borrowing draft-store storage. Full controller custody and post-delivery draft release remain task 16. Queue pop/restoration retains the original terminal-write → input-state lock nesting, and queue ownership moves between threads rather than destroying producer-owned ORC payloads in the consumer.

## Production and diff checks

A fresh production build of `src/threecode.nim` with `-d:noNotify -d:providerStub --threads:on` exited 0. Output: `testresults/imgpaste-task14-final-production.log`. `/tmp/imgpaste-task14-3code-final` was independently identified as an ELF 64-bit x86-64 executable. This is compile/link evidence, not end-to-end terminal behavior.

`git diff --check` exited 0. No `3code-draft-*.img` staging files remained under the searched `/tmp` depth. Temporary diagnostic source/binaries and test executables created inside the source tree were removed.

## Representative command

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
  --nimcache:/tmp/imgpaste-nimcache/task14-final12-wire \
  --out:/tmp/imgpaste-task14-wire \
  $ROOT/tests/stream/test_vision_wire.nim
```

The other targets used the same flags with their own source, cache, and output names. The production command replaced `c -r` with `c`, added `-d:noNotify -d:providerStub --threads:on`, targeted `$ROOT/src/threecode.nim`, and used `/tmp/imgpaste-nimcache/task14-final12-production`.

## Newly discovered constraints and remaining limits

Note (task 15): the non-vision, combined-cap, and encode-failure cases described below became refusals that keep the editable draft; see `docs/imgpaste-task15-verification.md`.


- Existing `encodeForVision` may transcode to JPEG and resize/recompress. Exact-content assertions therefore compare the provider payload with the established encoder's delivered bytes, not necessarily the original capture bytes.
- Existing provider content blocks cap the **combined** `@file` plus draft sequence at three. Excess drafts are still encoded before `imageContentBlocks` applies that cap; task 15 owns the user-facing recoverable-limit behavior and avoiding unnecessary work where appropriate.
- `@file` images precede draft images; drafts retain editor order. No arbitrary `@file`/draft interleaving is claimed. Original editor offsets are retained for queue rejoin, not used to invent a new provider ordering contract.
- `InputEvent.displayText` is only for transcript/history/echo. Model text is stripped independently, so labels never become provider text and temporary/source paths never become attachment identity.
- Cross-thread queue publication deep-copies payloads before locking; consumption moves sole queue ownership. Queue readers use indexed access under the lock rather than ORC-copying queue elements during iteration.
- Queue rejoin holds the established terminal-write/input-state lock nesting through restoration, preventing the controller from draining an event between pop and editor recovery. Failed recapture leaves the event queued and the current draft unchanged.
- Attachment-bearing command-looking captions remain prompts at producer and controller boundaries; plain commands retain existing behavior.
- Non-vision and encode failures currently degrade to explanatory text, matching existing `@file` behavior. Preserving the editable draft and visible failure status is task 15, not claimed here.
- Submission custody transfer, failed-submission restoration, persistent history, retry/interruption cleanup, and session ownership are task 16. Existing `test_images_persist.nim` passes, but no new end-to-end draft persistence claim is made.
- No native Windows (`beck`) or macOS (`stefani`) run, real clipboard/terminal test, full TTY shakedown, or full suite was performed in this task. Linux `ttty` and HTTP-stub results are model/wire evidence, not physical-terminal proof. Native and real-terminal acceptance remain task 17.
