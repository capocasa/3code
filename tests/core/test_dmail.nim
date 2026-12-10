## D-mail: model-initiated context pruning. The harness tags assistant
## messages with `[checkpoint N]` markers (kimi family only), and a
## `dmail(checkpoint, message)` tool call truncates the conversation to
## just before that checkpoint and appends the dmail as a user message.

import std/[json, strutils, unittest]
import threecode/turns
import threecode/types

proc assistantMsg(content: string): JsonNode =
  %*{"role": "assistant", "content": content}

suite "checkpoint tagging":
  test "tags string content":
    let m = assistantMsg("hello")
    tagCheckpoint(m, 3)
    check m{"content"}.getStr == "[checkpoint 3]\nhello"

  test "skips null content (tool-call-only messages)":
    let m = %*{"role": "assistant", "content": newJNull(),
               "tool_calls": %*[]}
    tagCheckpoint(m, 0)
    check m{"content"}.kind == JNull

  test "skips missing content":
    let m = %*{"role": "assistant"}
    tagCheckpoint(m, 0)
    check m{"content"} == nil

suite "revert history":
  test "truncates before the tagged assistant message":
    var msgs = %*[
      %*{"role": "system", "content": "sys"},
      %*{"role": "user", "content": "task"},
      assistantMsg("[checkpoint 0]\nfirst"),
      %*{"role": "tool", "tool_call_id": "a", "content": "huge output"},
      assistantMsg("[checkpoint 1]\nsecond"),
      %*{"role": "tool", "tool_call_id": "b", "content": "more output"},
      assistantMsg("[checkpoint 2]\nthird, asks for dmail"),
      %*{"role": "tool", "tool_call_id": "c", "content": "dmail ack"},
    ]
    check revertHistory(msgs, 1)
    # Everything from "[checkpoint 1]" onward is gone; the tool result
    # after checkpoint 0's message is kept (its owner survives the cut).
    check msgs.len == 4
    check msgs[^1]{"role"}.getStr == "tool"
    check msgs[^1]{"tool_call_id"}.getStr == "a"

  test "picks the latest matching checkpoint":
    var msgs = %*[
      %*{"role": "system", "content": "sys"},
      %*{"role": "user", "content": "task"},
      assistantMsg("[checkpoint 0]\nfirst"),
      assistantMsg("[checkpoint 0]\nfirst again"),
      assistantMsg("[checkpoint 1]\nsecond"),
    ]
    check revertHistory(msgs, 0)
    check msgs.len == 3

  test "unknown checkpoint leaves the conversation untouched":
    var msgs = %*[
      %*{"role": "system", "content": "sys"},
      %*{"role": "user", "content": "task"},
      assistantMsg("[checkpoint 0]\nfirst"),
    ]
    check not revertHistory(msgs, 7)
    check msgs.len == 3

  test "tool result before the marker is kept with its owner":
    # Keeping a prefix never orphans a tool result: the assistant owner
    # sits immediately before it and survives the cut too.
    var msgs = %*[
      %*{"role": "system", "content": "sys"},
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": newJNull(),
         "tool_calls": %*[{"id": "a"}]},
      %*{"role": "tool", "tool_call_id": "a", "content": "out"},
      assistantMsg("[checkpoint 1]\nsecond"),
    ]
    check revertHistory(msgs, 1)
    check msgs.len == 4
    check msgs[^1]{"role"}.getStr == "tool"
    check msgs[^2]{"tool_calls"} != nil

import threecode/display

suite "checkpoint marker display stripping":
  test "drops a leading marker line":
    check stripCheckpointMarkers("[checkpoint 3]\nhello") == "hello"

  test "drops several echoed marker lines":
    # Marker lines drop; the blank lines between them are paragraph
    # breaks and stay (the live stream's trailing-blank suppression
    # handles the tail).
    check stripCheckpointMarkers("[checkpoint 14]\n\n[checkpoint 14]\n\n[checkpoint 14]\n") == "\n\n"

  test "keeps prose, drops echoed markers":
    check stripCheckpointMarkers("[checkpoint 1]\nDone. [checkpoint 2] More.") ==
      "Done.  More."

  test "leaves marker-free content untouched":
    check stripCheckpointMarkers("plain text\nmore text") == "plain text\nmore text"

  test "leaves non-numeric bracket text untouched":
    check stripCheckpointMarkers("[checkpoint soon] hi") == "[checkpoint soon] hi"

suite "truncated trailing marker cut":
  # A stream can END mid-marker (kimi dmail tag echoed by the model, then
  # the reply stops): the live painter held the partial tail back, so the
  # final commit, emptiness checks, notifications, and library reply text
  # must cut it too, or a stray `● [` row paints at end of turn.
  test "cuts a bare truncated open bracket tail":
    check cutPartialTrailingMarker(stripCheckpointMarkers("[checkpoint 8]\nhello\n[checkpoint")) == "hello"

  test "cuts a truncated numeric tail":
    check cutPartialTrailingMarker(stripCheckpointMarkers("[checkpoint 8]\nhello\n[checkpoint 12")) == "hello"

  test "cuts a truncated tail with trailing space":
    check cutPartialTrailingMarker(stripCheckpointMarkers("[checkpoint 8]\nhello\n[checkpoint ")) == "hello"

  test "keeps prose that merely looks like a marker":
    check cutPartialTrailingMarker(stripCheckpointMarkers("see [checkpoints] docs")) == "see [checkpoints] docs"

  test "cuts a bare open bracket tail (kimi echo loop cut at the output cap)":
    # Field shape, session 20260907T182657: the model parroted its
    # `[checkpoint N]` tag in a loop until the output budget killed the
    # stream mid-marker. The live painter holds a lone `[` back (any
    # prefix of the marker open can still grow into one), so the commit
    # must cut it too, or the reply renders as a stray `● [` row.
    let echoLoop = repeat("[checkpoint 3]\n", 612) & "["
    check cutPartialTrailingMarker(stripCheckpointMarkers(echoLoop)) == ""

  test "cuts any partial prefix of the marker open":
    for partial in ["[", "[c", "[che", "[checkpo", "[checkpoint"]:
      check cutPartialTrailingMarker(
        stripCheckpointMarkers("hello\n" & partial)) == "hello"

  test "keeps prose whose bracket text diverges from the marker open":
    # `[checked` stops matching `[checkpoint ` at the 7th byte, so it is
    # prose and survives; a bare trailing `[` does not survive (it can
    # still grow into a marker, so the live painter holds it back and
    # the commit must match).
    check cutPartialTrailingMarker(stripCheckpointMarkers("see [checked")) == "see [checked"
    check cutPartialTrailingMarker(stripCheckpointMarkers("see [check]")) == "see [check]"

  test "marker-only reply with truncated tail renders nothing":
    check renderAssistantContentBytes("[checkpoint 3]\n[checkpoint") == ""

  test "turn-finished body treats truncated tail as bookkeeping":
    let msgs = %*[
      {"role": "user", "content": "task"},
      {"role": "assistant", "content": "[checkpoint 3]\n[checkpoint"},
    ]
    check turnFinishedBody(msgs) == ""

suite "turn-finished notification body":
  test "checkpoint marker never reaches the notification":
    let msgs = %*[
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": "[checkpoint 0]\nAll checks pass."},
    ]
    check turnFinishedBody(msgs) == "All checks pass."

  test "marker-only reply sends no notification":
    let msgs = %*[
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": "[checkpoint 3]"},
    ]
    check turnFinishedBody(msgs) == ""

  test "empty-reply marker sends no notification":
    let msgs = %*[
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": EmptyReplyMsg},
    ]
    check turnFinishedBody(msgs) == ""

  test "dmail bookkeeping turn sends no notification":
    # A dmail revert ends the messages array on the injected user note,
    # not an assistant message, so no notification fires at all.
    let msgs = %*[
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": "[checkpoint 0]\nfirst"},
      %*{"role": "user", "content":
        "[dmail from your future self] folded the bloat"},
    ]
    check turnFinishedBody(msgs) == ""

  test "plain reply passes through untouched":
    let msgs = %*[
      %*{"role": "user", "content": "task"},
      %*{"role": "assistant", "content": "plain reply"},
    ]
    check turnFinishedBody(msgs) == "plain reply"

suite "yielded tool results":
  test "owed while the results are still in the conversation":
    var msgs = %*[
      %*{"role": "user", "content": "go"},
      %*{"role": "assistant", "content": newJNull(),
         "tool_calls": [%*{"id": "c1", "type": "function",
           "function": {"name": "bash", "arguments": "{}"}}]},
      %*{"role": "tool", "tool_call_id": "c1", "content": "ok"},
    ]
    turnYieldedToolIds = @["c1"]
    check yieldedToolResultsPending(msgs)
    # A deferred command that appends its own note (`:sandbox allow ...`
    # prints as a user message) must not cancel the follow-up.
    msgs.add %*{"role": "user", "content": "sandbox allow /tmp/x",
                "agentSent": true}
    check yieldedToolResultsPending(msgs)

  test "a rewrite of the conversation drops the debt":
    turnYieldedToolIds = @["c1"]
    let cleared = %*[%*{"role": "user", "content": "fresh"}]
    check not yieldedToolResultsPending(cleared)
    # No yield recorded: nothing is owed.
    turnYieldedToolIds.setLen 0
    check not yieldedToolResultsPending(%*[
      %*{"role": "tool", "tool_call_id": "c1", "content": "ok"}])
