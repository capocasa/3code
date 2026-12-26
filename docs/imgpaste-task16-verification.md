# Task 16 verification: attachment lifecycle with conversation state

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Development host: Linux amd64, Nim 2.4.4, ORC

`.3code/cyber` was not edited by this report's commands (the learnings are
appended separately). No full suite was run. Tasks 1-15 stayed as they were
except where this task's change to plain-text prompt storage required it.

## What was wrong before this task

Three plain-text surfaces persisted, or could persist, the editor's
label-bearing buffer rather than the prompt the user would actually send:

| Surface | Before | Now |
|---|---|---|
| Prompt history (in-memory `LineHistory` and the on-disk history file) | Recorded `look[Image #1]`: recalling it showed a live-looking token with no image behind it, and resubmitting sent the literal token to the provider | Records `look` (`submissionText`); a recalled entry is the typed words alone |
| Persistent draft sidecar (`saveDraft`, written by the debounced save and the exit flush) | Wrote the buffer, so a crash or SIGTERM left `look[Image #1]` to be prefilled by the next launch or resume | Writes the stripped text: the words survive, the image does not, and no token claims otherwise |
| Kill ring / typed lookalikes | Unchanged by design: text is never parsed into identity, so `[Image #N]` typed, pasted or yanked stays plain text | Same |

The fix is one new helper, `minline.submissionText` (`src/threecode/minline.nim`),
which removes exactly the metadata-owned attachment spans and leaves literal
lookalike labels as ordinary text. It reads span geometry only, never the
draft store: no lock and no payload copy, so the teardown flush can call it
from the exit-proc path that must not block. Callers:

- `historyAdd` (used by `cmdClear`, `showLastKey`, the queued-submit path and
  `readLineWith`'s own post-submit record) records the stripped text, so all
  history writers agree.
- `submitIdleLine` captures `ed.submissionText()` beside the echoed line
  before any command cleanup and records that.
- `snapshotAndSaveDraft` and the debounced `maybeSaveDraft`
  (`fatprompt/runtime.nim`) save the stripped text.

Nothing else needed to change: delivery already used the stripped text
(`submissionDraft`), the transcript echo keeps the label (it accompanies the
message that really does carry the image), and `restoreSubmissionAttachments`
still re-creates the live metadata for a refused or queued prompt, where the
image data still exists.

## Custody ordering, as verified

The interactive submit path already satisfies the contract in this order, and
task 16's tests pin it:

1. `submissionEvent` copies the captured bytes into the event
   (payload-fresh), so the controller owns the delivered value.
2. `buildUserMessage` encodes them into `sessionImageDir`; `saveSession`
   writes content-addressed `<sha1-16>.<fmt>` files plus `image path= sha1=`
   records, before the turn's request.
3. Only then does the editor's commit call `clearEditorDraft`, which drops the
   draft owner; a retained `daoSubmitting` owner keeps the bytes alive until
   the controller releases them, and the last release empties the store.

Draft teardown touches only the disposable in-process store. The session image
directory is a different owner: no cleanup path globs it, so a draft cancel,
failure, shutdown or store `close` cannot remove a persistent session image.

## Refused prompts and history (task 15 reconciliation)

Task 15 noted that a refused idle prompt was already recorded in history. That
is now the intended contract and is pinned: history is the log of prompts the
user submitted, recorded the moment the line leaves the buffer, so a request
that fails, times out or is refused still leaves it recallable after a
restart. What changed here is what the entry contains: the delivered text form.
A refused prompt with an image is therefore recorded as its words, never as a
token whose image was refused; resubmitting after fixing the cause appends the
new attempt as its own entry (consecutive duplicates are still dropped).

## Final behavioral evidence

Every command used `--skipParentCfg:on`, explicit worktree `src`/`tests`, and
an isolated nimcache/output. Editor, delivery and provider targets also used
`--noNimblePath`, `-d:ssl -d:testPlainHttp` and the locked dependency paths
recorded in `docs/imgpaste-task1-baseline.md`. Logs are in `testresults/`
(Git-ignored), one per target below.

| Surface | Observed final result | Log |
|---|---:|---|
| Attachment lifecycle (new) | **8 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-attachment_lifecycle.log` |
| Inline editor, history/recall surfaces | **63 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-inline_attachments.log` |
| History navigation and persistence | **24 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-history.log` |
| Draft sidecar debounce | **3 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-draft_debounce.log` |
| Minline regression | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-minline.log` |
| Vim attachment editing | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-vim.log` |
| `buildUserMessage` delivery | **34 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-attach.log` |
| Session image persistence | **5 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-images_persist.log` |
| Image identification/encoding | **19 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-images.log` |
| Provider-wire vision content | **3 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-vision_wire.log` |
| Attachment storage / contracts / pasted paths | **12 + 8 + 12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-attachment_storage.log`, `-attachment_contracts.log`, `-pastedpaths.log` |
| Clipboard orchestration | **27 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-clipboard.log` |
| Windows console record translation | **45 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-windows_keys.log` |
| Interactive delivery over real HTTP | **7 OK, 0 failed**, exit 0 | `testresults/imgpaste-task16-tty.log` |

Total: **564 passing checks, 0 failures** across fifteen focused targets, plus
the seven tty delivery cases. `git diff --check` exited 0, and a production
build of `src/threecode.nim` with `-d:noNotify -d:providerStub --threads:on`
exited 0; the tty binary is the same source built without `-d:providerStub`.

The eight new core checks (`tests/core/test_attachment_lifecycle.nim`) assert:

```text
[OK] history records the stripped prompt text, not the labels
[OK] a recalled submitted prompt carries no token and no identity
[OK] literal lookalike labels stay text in history and delivery
[OK] cancelling a draft releases the store and records no history
[OK] delivery hands off custody before the draft owner is released
[OK] the persistent draft sidecar records the stripped prompt text
[OK] draft teardown never removes persistent session images
[OK] an interrupted turn resumes and a retry still carries the image
```

The three new interactive cases drive the real binary over ttty against a
local HTTP capture server:

```text
[OK] recalling a submitted image prompt yields plain text
[OK] an interrupted image turn retries with the same image
[OK] an unsent image draft leaves no attachment token in the sidecar
```

They assert, respectively: the prompt row after Up shows `look` with no
`[Image #` and the second request carries `look` as a plain string with zero
image blocks; Ctrl-C during a held response produces `interrupted by user`,
the prompt returns, and `:retry` re-sends a user message whose image block is
byte-identical to the first, with the session log holding `image path=` and
`sha1=` records, no `3code-draft-` staging name, and at least one `.img` file;
and SIGTERM with an image still in the editor leaves a sidecar whose whole
content is `unsent words`.

## Verification checklist from the plan

| Plan requirement | Verified by |
|---|---|
| Normal submission | `attachment_lifecycle` checks 1, 5; tty delivery cases 1-2 |
| Cancellation | `attachment_lifecycle` check 4 (store empty, no history entry) |
| Prompt history | `attachment_lifecycle` checks 1-3; tty "recalling a submitted image prompt yields plain text" |
| Interrupted generation | `attachment_lifecycle` check 8; tty "an interrupted image turn retries with the same image" |
| Retries | same tty case (`:retry` re-sends the same image bytes) |
| Session save/resume | `attachment_lifecycle` check 8; `test_images_persist` (5) |
| Process exit | tty "an unsent image draft leaves no attachment token in the sidecar"; `attachment_lifecycle` check 7 |
| Draft store empties after successful delivery | `attachment_lifecycle` checks 4-5 |
| Draft cleanup never removes persistent session images | `attachment_lifecycle` check 7 (file list, bytes and `.3log` compared before/after teardown and store close) |

## Constraints discovered here

- The draft sidecar is plain text and cannot carry image bytes, so an unsent
  draft that held an image restores its words only. That is the honest
  outcome: the alternative is a restored prompt advertising an image the
  process no longer has. An image-only draft therefore leaves no sidecar at
  all (`saveDraft` removes it for empty text).
- `historyAddEntry`'s consecutive-duplicate rule means a recalled prompt that is
  resubmitted unchanged adds no new history entry, while a changed one adds
  its own.
- The history file has no trailing newline (entries are joined with `\n`), and
  `historyInit` creates the empty file eagerly, so "no entries" is an empty
  file rather than an absent one.

## Not verified here

No native Windows (`beck`), macOS (`stefani`), real clipboard or real
terminal capture was exercised for this task. Linux ttty plus a real local
HTTP server is the verification surface; native and real-terminal acceptance
remain task 17.
