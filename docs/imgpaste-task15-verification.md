# Task 15 verification: capability limits and recoverable failures

Date: 2026-12-19
Worktree: `/home/carlo/p/3code/dev/imgpaste`
Development host: Linux amd64, Nim 2.4.4, ORC

`.3code/cyber` was not edited by this report's commands (the learnings are
appended separately). No full suite was run. Uncommitted work from tasks 1-14
was preserved, and task 14's own report now describes behavior that this task
replaces (see "Replaced task-14 degradation" below).

## Result

Every failure the plan names now has an informative, non-disruptive outcome,
and no path silently drops a pasted image:

| Failure | Behavior |
|---|---|
| Empty clipboard | Brief editor notice `clipboard is empty`; nothing inserted, draft untouched. |
| Clipboard helper/display unavailable (headless, SSH with no helper) | Notice `clipboard is unavailable (no helper or display)`; nothing inserted. |
| Clipboard backend timeout | Notice `clipboard read timed out`; nothing inserted. |
| Malformed or refused clipboard | Notice `clipboard holds a malformed value` / `clipboard read was refused`; nothing inserted. |
| Unsupported, corrupt, oversized, or too-many draft attachments | Notice `image not attached: <capture reason>`; the existing draft and kill ring are untouched. |
| Pasted local image path that will not capture (task 13 path) | Payload still inserted as literal text (unchanged), plus `image file not attached: <reason>`. |
| Image offered in a sensitive/hidden prompt | No capture and no notice (nothing is painted beside a masked prompt). |
| Non-vision model with pasted attachments | Submission refused, `this model cannot see images: N pasted image(s) not sent`; the draft stays editable. |
| More than `MaxAttachPerMessage` combined `@file` + draft images | Submission refused, `one message carries at most 3 images (N attached)`; the draft stays editable. |
| Encoding failure for a pasted attachment | Submission refused, `image #N could not be encoded: <err>`; the draft stays editable. |

Two mechanisms carry the status:

- **Editor notice** (`minline.nim` `notice`/`noticeDeadline`, `showEditorNotice`,
  `clearEditorNotice`, `expireEditorNotice`): a plain-text suffix
  (`"  · " & text`) written into the existing `renderSuffix` slot so every
  geometry model (editor `renderedRows`/`redrawBytes`, engine `editorSig`,
  `paintVolatileRegion`, the diff painter) already accounts for it. It is never
  part of `line.text`, so it cannot reach submission, history, or the provider.
  It retires on the next key press (`runCommandsForKey`), on a submit/reset
  (`clearEditorDraft`, `resetForRead`), or on expiry. Freshly discovered limit:
  an app-owned suffix (the deferred-submit hourglass) outranks a notice, so a
  paste failing while a submit is pending paints nothing rather than replacing
  the hourglass.
- **Controller status line** (`turns.nim` `showBriefStatus`/`pumpBriefStatus`):
  the established ephemeral grey system line, committed above the prompt for an
  already-submitted prompt that had to be refused, and erased by the idle read
  loop once its four-second window passes.

Delivery refusal happens in `buildUserMessage` (`ui.nim`) via
`lastDeliveryProblem`; `threecode.nim` checks it before appending the user
message. The idle path leaves the draft in the editor (nothing has cleared it
at that point) and releases the idle-submit park. The post-turn drain path
restores an already-echoed queued prompt with
`restoreRefusedSubmission` (editor mutation under the terminal write lock,
images re-captured into the draft, caret at the end) and drops its hourglass
rows with `dropQueuedEcho`. A failed restore is reported honestly as
`(draft not restored)`.

Expiry runs from the input thread's raw-input wait loop
(`runtime.nim` `discard edPtr[].expireEditorNotice()` in both the POSIX poll
timeout and the Windows console readiness loop), so an idle notice clears
without a keystroke and without a second timer thread.

## Replaced task-14 degradation

`buildUserMessage` previously degraded a non-vision or unencodable pasted
attachment to explanatory text inside the sent message. That is now a refusal
(`lastDeliveryProblem`) for pasted attachments. `@file` mentions keep their
established behavior, including the `imageContentBlocks` overflow note; the
`tests/core/test_attach.nim` case that asserted the old note for a *draft*
overflow now asserts the refusal instead, and a new case pins that `@file`-only
overflow still produces the note.

## Final behavioral evidence

Every command used `--skipParentCfg:on`, explicit worktree `src`/`tests`, and
an isolated nimcache/output. Editor, delivery and provider targets also used
`--noNimblePath`, `-d:ssl -d:testPlainHttp` and the locked dependency paths
recorded in `docs/imgpaste-task1-baseline.md`. Logs are in `testresults/`
(Git-ignored), one per target below.

| Surface | Observed final result | Log |
|---|---:|---|
| Inline editor, clipboard/paste notices, submission handoff | **63 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-inline_attachments.log` |
| `buildUserMessage` delivery problems and `@file`/draft cap | **34 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-attach.log` |
| Interactive delivery over real HTTP, refusal + queued refusal | **4 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-tty.log` |
| Minline regression | **252 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_minline.log` |
| Vim attachment editing | **49 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_vim.log` |
| Image identification/encoding | **19 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_images.log` |
| Session image persistence | **5 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_images_persist.log` |
| Provider-wire vision content | **3 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_vision_wire.log` |
| Windows console record translation | **45 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_windows_keys.log` |
| Attachment storage / contracts / pasted paths | **12 + 8 + 12 OK, 0 failed**, exit 0 | `testresults/imgpaste-task15-test_attachment_storage.log`, `-test_attachment_contracts.log`, `-test_pastedpaths.log` |

Total: **502 passing checks, 0 failures** across eleven focused targets, plus
the four tty delivery cases. `git diff --check` exited 0, and a production
build of `src/threecode.nim` with `-d:noNotify -d:providerStub --threads:on`
exited 0 (`testresults/imgpaste-task15-production.log`); the tty delivery binary is
the same source built *without* `-d:providerStub`, since the stub replaces the
real HTTP call the capture server observes.

The two new interactive cases drive the real binary over ttty against a local
HTTP capture server:

```text
[OK] a refused submission keeps the draft and says why
[OK] a refused queued submission returns its draft to the prompt
```

They assert there are **zero** provider requests after a refused submission,
that `this model cannot see images` paints above the prompt and later erases
itself, that the draft (text plus `[Image #1]`) is still editable and accepts
typing, and that the queued variant returns the echo-cleared item as a draft at
the prompt.

## Known unrelated failure observed

`tests/core/test_command_prefix.nim` reports **18 OK, 10 failed** in this
worktree, identically to the log already recorded in task 14
(`testresults/imgpaste-task14-check-prefix.log`). The failures come from the
live `.3code/cyber` plan file this worktree carries, so `:goal` answers
`cybernetic mode is already active`. They are environment-dependent and not
caused by this change; they are reported here briefly and not investigated.

## Newly discovered constraints and remaining limits

- A notice is plain text: ANSI styling inside `renderSuffix` would be counted
  as visible cells by the editor's wrap/caret math, so the notice cannot be
  grey. It carries the `  · ` prefix instead.
- `showEditorNotice` requires a writer (`ed.write != nil`) and refuses
  sensitive inputs; non-interactive hosts therefore get silence rather than an
  error.
- A refused submission still encodes its `@file` mentions before the refusal is
  known (the combined-cap case). Those staged images are unreferenced files in
  the session image dir; nothing links them into the conversation.
- A refused idle prompt is already recorded in in-memory history (the input
  thread adds it at submit time), so resubmitting after a fix adds a second
  entry. History keeps its current text-only contract; task 16 owns that
  reconciliation.
- Refusal status for a queued prompt is painted at the drain, i.e. when the
  active turn ends, not at queue time. A queued item cannot be refused earlier
  because the model profile may change mid-turn (`:model`).
- No native Windows (`beck`) or macOS (`stefani`) run, no real terminal capture
  and no real clipboard were exercised here. Linux `ttty` plus a real local
  HTTP server is the verification surface; native and real-terminal acceptance
  remain task 17.
