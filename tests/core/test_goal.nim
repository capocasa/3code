## Goal mode: transcript-state activation (the kickoff message arms,
## verifier steps retire), the verdict-line contract, the
## harness-autosent continuation marking, and the transcript-only
## evidence builder. The verdict being a text line plus the
## `goalCheckHook` seam make the whole loop testable with canned
## verdicts and no provider.

import std/[json, os, sequtils, strutils, tables, tempfiles, unittest]
import threecode/goal
import threecode/display
import threecode/util except dumpIssue
import threecode/api except callModel
import threecode/session
import threecode/types
import threecode/turns
import threecode/fatprompt
import threecode/actions
import threecode/dirsettings
import threecode/snap

proc withGoalDir(body: proc (dir: string)) =
  let dir = createTempDir("goal-test-", "")
  defer: removeDir(dir)
  let old = getCurrentDir()
  setCurrentDir(dir)
  defer: setCurrentDir(old)
  body(dir)

suite "goal mode":
  test "activation is the kickoff message in the conversation":
    check not goalActiveIn(nil, @[])
    check buildGoalEvidence(%*[{"role": "user", "content": "hi"}]) ==
      "(no tool calls this turn)"
    let msgs = %*[{"role": "system", "content": "sys"},
                  goalKickoffMessage("# anything\n")]
    check goalActiveIn(msgs, @[])
    check goalTextFromMessages(msgs) == "# anything"
    check lastGoalKickoff(msgs) == 1

  test "a satisfied or cancelled step after the kickoff retires it":
    let msgs = %*[{"role": "system", "content": "sys"},
                  goalKickoffMessage("ship it")]
    # FEEDBACK and informational steps keep the goal live.
    check goalActiveIn(msgs, @[GoalStepRecord(after: 2,
      step: GoalStep(prose: "not yet", verdict: gvkFeedback))])
    check goalActiveIn(msgs, @[GoalStepRecord(after: 2,
      step: GoalStep(prose: "check unavailable", verdict: gvkNone))])
    check not goalActiveIn(msgs, @[GoalStepRecord(after: 2,
      step: GoalStep(prose: "all done", verdict: gvkSatisfied))])
    check not goalActiveIn(msgs, @[GoalStepRecord(after: 2,
      step: GoalStep(verdict: gvkCancelled))])

  test "a concrete blocker retires the goal without marking it satisfied":
    let v = parseVerdict("VERDICT: BLOCKED: Please supply the input file")
    check v.kind != gvkNone
    check v.kind != gvkSatisfied
    check v.feedback == "Please supply the input file"
    check goalVerdictWord(v.kind) == "blocked"
    let msgs = %*[goalKickoffMessage("convert my input file")]
    check not goalActiveIn(msgs, @[GoalStepRecord(after: 1,
      step: GoalStep(verdict: goalVerdictFromWord("blocked")))])
    check parseVerdict("VERDICT: BLOCKED:").kind == gvkNone

  test "steps before the last kickoff retire only the older goal":
    # A re-arm supersedes: the older goal's retirement step anchors
    # before the new kickoff, so the new goal is live.
    let msgs = %*[goalKickoffMessage("first"),
                 {"role": "assistant", "content": "did it"},
                 goalKickoffMessage("second")]
    check goalActiveIn(msgs, @[GoalStepRecord(after: 1,
      step: GoalStep(prose: "", verdict: gvkSatisfied))])
    check goalTextFromMessages(msgs) == "second"
    check not goalActiveIn(msgs, @[GoalStepRecord(after: 3,
      step: GoalStep(prose: "", verdict: gvkSatisfied))])

  test "a cybernetic kickoff is not a goal kickoff":
    check not isGoalKickoffMsg(%*{"role": "user", "agentSent": true,
      "cyberSent": true, "content": "Cybernetic planning:\n\nbuild it"})
    check not isGoalKickoffMsg(%*{"role": "user", "agentSent": true,
      "cyberSent": true, "content": "Goal armed: cyber"})
    check isGoalKickoffMsg(goalKickoffMessage("mine"))
    # A session saved before the goalSent marker: the content lead is
    # the witness.
    var old = goalKickoffMessage("old school")
    old.delete("goalSent")
    check isGoalKickoffMsg(old)
    check goalActiveIn(%*[old], @[])

  test "verdict contract: final non-empty line decides":
    check parseVerdict("prose about the repo.\nVERDICT: SATISFIED").kind ==
      gvkSatisfied
    check parseVerdict("VERDICT: SATISFIED\n\n\n").kind == gvkSatisfied
    # Fixed words match case-insensitively; the shape stays strict.
    check parseVerdict("verdict: satisfied").kind == gvkSatisfied
    let fb = parseVerdict("I checked the tree.\nVERDICT: FEEDBACK: tests fail")
    check fb.kind == gvkFeedback
    check fb.feedback == "tests fail"
    let long = parseVerdict(
      "VERDICT: FEEDBACK: goal.md wants tests; none were run this turn")
    check long.kind == gvkFeedback
    check long.feedback == "goal.md wants tests; none were run this turn"

  test "verdict contract: junk last line never satisfies":
    check parseVerdict("Everything is done, trust me.").kind == gvkNone
    check parseVerdict("").kind == gvkNone
    # Trailing punctuation breaks the exact-line contract.
    check parseVerdict("VERDICT: SATISFIED.").kind == gvkNone
    # A verdict line buried mid-output is not the final line.
    check parseVerdict("VERDICT: SATISFIED\nthanks, bye").kind == gvkNone
    # Feedback with no content after the colon carries nothing to act on.
    check parseVerdict("VERDICT: FEEDBACK:  ").kind == gvkNone
    check parseVerdict("VERDICT: FEEDBACK:").kind == gvkNone

  test "verdict contract: contract words ending the prose line count":
    # The deviation a live verifier made: the verdict terminating its
    # prose line instead of owning a line. It is still the reply's last
    # words, so it is the verdict - refusing it painted a red-x step
    # quoting `VERDICT: SATISFIED` it would not honor, and the goal
    # never retired.
    let pasted = parseVerdict(
      "The diff adds the rows across providers, tests passed. " &
      "Catalog goal shown complete. VERDICT: SATISFIED")
    check pasted.kind == gvkSatisfied
    check stripVerdictLine(
      "The diff adds the rows. VERDICT: SATISFIED") ==
      "The diff adds the rows."
    let fb = parseVerdict("Checked the tree. VERDICT: FEEDBACK: run tests")
    check fb.kind == gvkFeedback
    check fb.feedback == "run tests"
    check stripVerdictLine(
      "Checked the tree. VERDICT: FEEDBACK: run tests") ==
      "Checked the tree."
    # The icon row honors the inline verdict: green check, no contract
    # text on screen.
    let step = goalStepBytes(GoalStep(
      prose: stripVerdictLine("All rows verified. VERDICT: SATISFIED"),
      verdict: parseVerdict("All rows verified. VERDICT: SATISFIED").kind))
    check "\u2713" in step
    check "\u2717" notin step
    check "VERDICT" notin step
    # The marker quoted mid-sentence, not ending the reply, is prose.
    check parseVerdict(
      "I would only write VERDICT: SATISFIED with proof").kind == gvkNone

  test "verdict contract: whitespace inside the contract words is free":
    # Strip the line's ends, match the words case-insensitively, and
    # allow any or no whitespace between them: the spellings a live
    # verifier produces around the fixed contract words.
    for spell in ["VERDICT:SATISFIED", "VERDICT : SATISFIED",
                  "verdict:\tsatisfied", "Verdict:  Satisfied",
                  "VERDICT: SATISFIED   "]:
      check parseVerdict("Work done. " & spell).kind == gvkSatisfied
    check parseVerdict("VERDICT:SATISFIED").kind == gvkSatisfied
    check stripVerdictLine("Work done. VERDICT :SATISFIED") ==
      "Work done."
    let fb = parseVerdict("Checked. verdict:feedback: run tests")
    check fb.kind == gvkFeedback
    check fb.feedback == "run tests"
    check stripVerdictLine("Checked. VERDICT:\tFEEDBACK: run tests") ==
      "Checked."
    # The freedom is between the words, not after them: a satisfied
    # marker that does not end the reply is still prose.
    check parseVerdict(
      "I write VERDICT : SATISFIED only with proof").kind == gvkNone

  test "completion is the satisfied step; a new goal arms again":
    # The retirement record a SATISFIED check writes through the step
    # hook is exactly what goalActiveIn reads back on resume: the
    # whole state machine round-trips through the .3log's two inputs.
    var session: Session
    let msgs = %*[goalKickoffMessage("the goal")]
    check goalActiveIn(msgs, session.goalSteps)
    session.goalSteps.add GoalStepRecord(after: msgs.len,
      step: GoalStep(prose: "all done", verdict: gvkSatisfied))
    check not goalActiveIn(msgs, session.goalSteps)
    # completeMode on a transcript mode cannot fail: there is no file
    # to rename, the step is the record.
    check completeMode(goalMode)
    # The next goal arms in the same conversation, after the record.
    var again = msgs
    again.add goalKickoffMessage("the next goal")
    check goalActiveIn(again, session.goalSteps)

  test "feedback continuation is marked harness-autosent":
    let msg = goalFeedbackMessage("write the tests")
    check msg{"role"}.getStr == "user"
    check msg{"agentSent"}.getBool(false)
    check msg{"goalSent"}.getBool(false)
    check "write the tests" in msg{"content"}.getStr
    # The markers never reach a provider (same strip as flail notes).
    let wire = stripInternalFields(%*[msg])
    check "agentSent" notin $wire
    check "goalSent" notin $wire
    # The persisted session renders it `user +agent +goal`, so replay
    # shows a `⚑` item instead of a user echo.
    var session: Session
    check "user +agent +goal" in renderSession(session, %*[msg])

  test "kickoff continuation is marked harness-autosent":
    let msg = goalKickoffMessage("ship the feature")
    check msg{"role"}.getStr == "user"
    check msg{"agentSent"}.getBool(false)
    check msg{"goalSent"}.getBool(false)
    let content = msg{"content"}.getStr
    check content.startsWith("Goal armed: the session's goal is now:")
    check "ship the feature" in content
    check "Start working toward it now" in content
    # The markers never reach a provider (same strip as flail notes).
    let wire = stripInternalFields(%*[msg])
    check "agentSent" notin $wire
    check "goalSent" notin $wire
    var session: Session
    check "user +agent +goal" in renderSession(session, %*[msg])

  test "kickoff display is the goal text alone":
    # The wire message carries the `Goal armed:` scaffold and the
    # trailing instruction paragraph; the scrollback item shows the
    # flag plus the goal text alone - the byte-shape inverse of the
    # kickoff builder, with the full content as fallback for a
    # hand-edited or foreign message.
    let content = goalKickoffMessage(
      "fix the login bug\n\nthen ship it"){"content"}.getStr
    check kickoffDisplayText(content) == "fix the login bug\n\nthen ship it"
    check kickoffDisplayText("Goal armed: goal.md\n\nshort goal") ==
      "short goal"                      # single-paragraph goal
    check kickoffDisplayText(content) != content
    check kickoffDisplayText("an ordinary steer") == "an ordinary steer"

  test "kickoff witness: the stanza is fed once, never re-fed on resume":
    # `modeKickoffIn` is the resume guard: a conversation that already
    # carries a mode kickoff (any mode, any marker vintage - the
    # `Goal armed:` content lead is the witness) must not be fed the
    # stanza again.
    check not modeKickoffIn(nil)
    check not modeKickoffIn(%*[{"role": "user", "content": "go"}])
    check not modeKickoffIn(%*[
      {"role": "user", "content": "Goal check: keep going.",
       "agentSent": true, "goalSent": true}])  # feedback is not a kickoff
    let marked = %*[goalKickoffMessage("ship the feature")]
    check modeKickoffIn(marked)
    var preMarker = marked[0]
    preMarker.delete("goalSent")          # a session saved before the mark
    check modeKickoffIn(%*[preMarker])

  test "a verdict step landing in scrollback re-owns the work":
    # `stepLandsInScrollback` is the one place a step enters scrollback,
    # so the work-owed latch changes nowhere else: the step is anchored
    # to the messages it judged and the latch clears.
    var steps: seq[GoalStepRecord] = @[]
    var owed = true
    stepLandsInScrollback(steps, owed,
      GoalStep(prose: "not yet", verdict: gvkFeedback), after = 4)
    check steps.len == 1
    check steps[0].after == 4
    check steps[0].step.verdict == gvkFeedback
    check not owed
    # The cleared latch survives the session round trip: a launch reads
    # the state the live session left, not a reconstruction.
    var session = Session(cwd: ".")
    stepLandsInScrollback(session.goalSteps, session.goalNotified,
      GoalStep(prose: "not yet", verdict: gvkFeedback), after = 1)
    check not ("goal_notified=1" in renderSession(session, newJArray()).
      splitLines()[0])

  test "the launch rule: open goal and a completed reply start work":
    # The four states a goal session can be reopened in, as one rule:
    # work starts for an open goal whose last turn completed, and never
    # for a cancelled turn or a satisfied goal.
    let goal = %*[
      {"role": "system", "content": "sys"},
      goalKickoffMessage("ship it"),
      {"role": "assistant", "content": "work done"}]
    let cancelledTurn = %*[
      {"role": "system", "content": "sys"},
      goalKickoffMessage("ship it"),
      {"role": "assistant", "content": "work done"},
      goalFeedbackMessage("keep going"),
      {"role": "user", "content": "interrupted"}]
    # `launchOwes` is the production call: the armed mode the session
    # derives from its own scrollback, plus the persisted latch.
    proc launchOwes(session: Session; msgs: JsonNode): bool =
      modeWorkOwedOnLaunch(
        activeMode(session.cwd, msgs, session.goalSteps), session, msgs)
    var open = Session(cwd: ".")
    # An open goal, last turn completed: work is owed.
    check goalActiveIn(goal, open.goalSteps)
    check launchOwes(open, goal)
    # A verdict step (an unsuccessful check) re-owns the work: the
    # launch picks it up again.
    var failed = Session(cwd: ".", goalNotified: true)
    stepLandsInScrollback(failed.goalSteps, failed.goalNotified,
      GoalStep(prose: "check unavailable", verdict: gvkNone), after = 3)
    check goalActiveIn(goal, failed.goalSteps)
    check launchOwes(failed, goal)
    # A cancelled turn: the user's stop stands, the launch idles - both
    # because the prompt went unanswered and because the cancel latched.
    var cancelled = Session(cwd: ".")
    check not launchOwes(cancelled, cancelledTurn)
    cancelled.goalNotified = true
    check not launchOwes(cancelled, goal)
    # A satisfied goal is retired: no mode, no work.
    var retired = Session(cwd: ".")
    stepLandsInScrollback(retired.goalSteps, retired.goalNotified,
      GoalStep(prose: "all good", verdict: gvkSatisfied), after = 3)
    check not goalActiveIn(goal, retired.goalSteps)
    check not launchOwes(retired, goal)
    # A cancelled goal is retired the same way.
    var givenUp = Session(cwd: ".")
    stepLandsInScrollback(givenUp.goalSteps, givenUp.goalNotified,
      GoalStep(prose: "", verdict: gvkCancelled), after = 3)
    check not launchOwes(givenUp, goal)
    # No mode at all: nothing to start.
    check not modeWorkOwedOnLaunch(ModeDesc(), open, goal)

  test "a launch owes the work unless the last prompt went unanswered":
    # `workOwedOnLaunch` is the resume half of the auto-start rule: only a
    # transcript ending on a completed reply owes the work. An unanswered
    # prompt or a tool result with no reply after it is a turn the user
    # cancelled, or a session killed mid-turn - left alone.
    check workOwedOnLaunch(nil)
    check workOwedOnLaunch(newJArray())
    check not workOwedOnLaunch(%*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"}])
    check not workOwedOnLaunch(%*[
      {"role": "user", "content": "go", "agentSent": true,
       "goalSent": true}])
    check not workOwedOnLaunch(%*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "", "tool_calls": [
        {"id": "c1", "type": "function",
         "function": {"name": "bash", "arguments": "{}"}}]},
      {"role": "tool", "tool_call_id": "c1", "content": "out"}])
    check workOwedOnLaunch(%*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "done"}])

  test "the goalNotified latch round-trips through the session file":
    # The latch says the goal's work is not owed right now; it persists
    # in the session record and restores on load.
    proc loadTmp(text: string): Session =
      let (f, path) = createTempFile("goal-latch-", ".3log")
      f.write text
      f.close()
      defer: removeFile(path)
      result = loadSessionFile(path)[0]
    var session = Session(cwd: ".")
    session.goalNotified = true
    check "goal_notified=1" in renderSession(session, newJArray()).
      splitLines()[0]
    check loadTmp(renderSession(session, newJArray())).goalNotified
    check not loadTmp(renderSession(Session(cwd: "."),
      newJArray())).goalNotified

  test "evidence builder: last turn's tool calls, no model prose":
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "earlier turn"},
      {"role": "assistant", "content": newJNull(),
       "tool_calls": [{"id": "old", "type": "function",
        "function": {"name": "bash",
          "arguments": "{\"command\":\"echo stale\"}"}}]},
      {"role": "tool", "tool_call_id": "old", "content": "stale"},
      {"role": "user", "content": "do the work"},
      {"role": "assistant", "content": "I will now do the work perfectly.",
       "tool_calls": [
        {"id": "c1", "type": "function",
         "function": {"name": "bash",
           "arguments": "{\"command\":\"nim c src/x.nim\"}"}},
        {"id": "c2", "type": "function",
         "function": {"name": "write",
           "arguments": "{\"path\":\"src/goal.nim\",\"body\":\"x\"}"}}]},
      {"role": "tool", "tool_call_id": "c1",
       "content": "compiled fine\nmiddle noise\ntests: 12/12 green"},
      {"role": "tool", "tool_call_id": "c2", "content": "wrote 1 bytes"},
      {"role": "assistant", "content": "All done, I promise."}
    ]
    let ev = buildGoalEvidence(msgs)
    check "nim c src/x.nim" in ev
    check "compiled fine" in ev
    # The result tail surfaces too: verdict lines (tests, failures)
    # live at the END of command output, and that is the line a
    # toolless verifier must be able to see.
    check "tests: 12/12 green" in ev
    check "write: src/goal.nim (1 bytes)" in ev
    # The turn boundary is the last user message: earlier-turn calls are
    # out of scope, and assistant prose is never evidence.
    check "stale" notin ev
    check "perfectly" notin ev
    check "promise" notin ev

  test "evidence builder: patch digest, missing result, cap":
    let msgs = %*[
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": newJNull(),
       "tool_calls": [{"id": "p1", "type": "function",
        "function": {"name": "patch",
          "arguments": "{\"path\":\"a.nim\",\"edits\":[{\"search\":\"a\"," &
            "\"replace\":\"b\"},{\"search\":\"c\",\"replace\":\"d\"}]}"}}]},
      {"role": "assistant", "content": newJNull(),
       "tool_calls": [{"id": "p2", "type": "function",
        "function": {"name": "bash",
          "arguments": "{\"command\":\"rg goal\"}"}}]},
      {"role": "tool", "tool_call_id": "p2", "content": "src/goal.nim:1"}
    ]
    let ev = buildGoalEvidence(msgs)
    check "patch: a.nim (2 edits)" in ev
    check "rg goal" in ev
    check "src/goal.nim:1" in ev
    check "(no result recorded)" in ev  # p1 has no tool result in the slice
    # Many oversized calls hit the byte cap and the summary says so.
    var big = %*[{"role": "user", "content": "go"}]
    for i in 1 .. 80:
      big.add %*{"role": "assistant", "content": newJNull(),
        "tool_calls": [{"id": "c" & $i, "type": "function",
          "function": {"name": "bash",
            "arguments": "{\"command\":\"echo line " & $i & "\"}"}}]}
      big.add %*{"role": "tool", "tool_call_id": "c" & $i,
        "content": "x".repeat(150) & " out " & $i}
    let capped = buildGoalEvidence(big)
    check capped.len <= EvidenceCapBytes + 200
    check "evidence cap reached" in capped
    check "echo line 80" notin capped

  test "verifier prompt carries goal text and evidence only":
    let p = verifierPrompt("ship it", "bash: ran tests\n  => ok")
    check "ship it" in p
    check "bash: ran tests" in p
    check "the session's goal, armed with :goal" in p
    # A file mode's prompt still cites its file.
    check "from cyber in the repo root" in
      verifierPrompt("ship it", "", sourceFile = CyberFileName)
    # No change log yet: the section is absent, not an empty header, and
    # no git feed exists to fall back to — the change log is the record.
    check "diff" notin p
    check "Working-tree" notin p

  test "preamble makes the sufficiency deal explicit":
    # "Fully satisfied" plus "do not infer" leaves an honest model no
    # path to SATISFIED on runtime goals; the preamble must state when
    # the inputs are confirmation ENOUGH.
    check "Accept SATISFIED" in VerifierPreamble
    check "do not demand proof" in VerifierPreamble
    # The verdict contract instruction survives the edit.
    check "End with exactly one line" in VerifierPreamble

  test "verifier prompt carries the session change log, never a git feed":
    let p = verifierPrompt("ship it", "bash: ran tests\n  => ok",
                           sessionDiff = "--- a/w.txt\n+++ b/w.txt\n@@ +1 @@\n+done\n")
    check "Changes this session" in p
    check "+done" in p
    check p.find("Changes this session") > p.find("bash: ran tests")
    check "Working-tree diff vs HEAD" notin p

suite "startGoal (the :goal arm validation)":
  test "empty text is a usage error":
    let r = startGoal("   ")
    check not r.ok
    check r.err.startsWith("usage")

  test "arms against the conversation, writes nothing to disk":
    withGoalDir proc (dir: string) =
      check startGoal("  make it so  ").ok
      # No file is the protocol: the arm lands when the controller
      # appends the kickoff message; nothing appears in the store.
      check not fileExists(".3code" / "goal")
      check not fileExists("goal.md")

  test "refuses to clobber a live goal without force":
    let msgs = %*[goalKickoffMessage("first")]
    let r = startGoal("second", messages = msgs)
    check not r.ok
    check r.err == "a goal is already active; use :goal! to replace it"
    check goalTextFromMessages(msgs) == "first"

  test "force replaces the live goal":
    let msgs = %*[goalKickoffMessage("first")]
    check startGoal("second", force = true, messages = msgs).ok

suite "retireGoalCancelled (the :goal! exit)":
  test "cancel writes the retirement step the resume state reads":
    var session: Session
    let msgs = %*[goalKickoffMessage("doomed")]
    check retireGoalCancelled(session, msgs)
    check not goalActiveIn(msgs, session.goalSteps)
    check session.goalSteps.len == 1
    check session.goalSteps[0].step.verdict == gvkCancelled
    check session.goalSteps[0].after == msgs.len
    # The step persists as a goal_check record and replays as a row.
    check "goal_check verdict=cancelled" in
      renderSession(session, msgs)

  test "cancel without a live goal is a no-op":
    var session: Session
    check not retireGoalCancelled(session, %*[])

  test "a goal after a cancel is active again":
    var session: Session
    let msgs = %*[goalKickoffMessage("doomed")]
    check retireGoalCancelled(session, msgs)
    # The next goal arms in the same conversation, after the record.
    var re = msgs
    re.add goalKickoffMessage("the next one")
    check goalActiveIn(re, session.goalSteps)

suite "goal check loop (canned verdicts, no provider)":
  let prof = Profile(name: "stub", family: "glm", model: "stub-model")

  test "satisfied verdict flows through runGoalCheck":
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      # The seam carries exactly what would go on the wire.
      check preamble == VerifierPreamble
      check "ship it" in prompt
      check "evidence line" in prompt
      check "the session's goal, armed with :goal" in prompt
      (true, "looks complete\nVERDICT: SATISFIED", "")
    defer: goalCheckHook = nil
    let r = runGoalCheck(prof, goalMode, "ship it", "evidence line", "")
    check r.ok
    check r.verdict.kind == gvkSatisfied

  test "feedback verdict carries the verifier's words":
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      (true, "VERDICT: FEEDBACK: run the tests", "")
    defer: goalCheckHook = nil
    let r = runGoalCheck(prof, goalMode, "ship it", "", "")
    check r.ok
    check r.verdict.kind == gvkFeedback
    check r.verdict.feedback == "run the tests"

  test "side-call failure surfaces as ok=false with the reason":
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      (false, "", "network down")
    defer: goalCheckHook = nil
    let r = runGoalCheck(prof, goalMode, "ship it", "", "")
    check not r.ok
    check r.err == "network down"
    check r.verdict.kind == gvkNone

  test "junk verdict output is not satisfaction":
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      (true, "all good, no verdict line", "")
    defer: goalCheckHook = nil
    let r = runGoalCheck(prof, goalMode, "ship it", "", "")
    check r.ok
    check r.verdict.kind == gvkNone
    check not r.emptyReply

  test "an empty verifier reply is flagged for the retry loop":
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      (true, "", "")
    defer: goalCheckHook = nil
    let r = runGoalCheck(prof, goalMode, "ship it", "", "")
    check r.ok
    check r.verdict.kind == gvkNone
    check r.emptyReply

suite "verifier steps in scrollback":
  test "the check is a white quote block cut by an icon-colored verdict bar":
    # The icon and the indent line carry the verdict in the same plain
    # green or red, and the prose is bright white like any other model
    # reply:
    #   ✓ │ lorem ipsum
    #     │ dolor sit amet
    let ok = goalStepBytes(GoalStep(prose: "checked.", verdict: gvkSatisfied))
    check ok == VerdictOkFg & "✓" & Reset & " " & VerdictOkFg & VerdictBar &
      Reset & " " & AssistantTextStyle & "checked." & Reset & "\r\n"
    check VerdictFailFg notin ok
    check GreyFg notin ok
    check "|" notin ok
    let no = goalStepBytes(GoalStep(prose: "checked.", verdict: gvkFeedback))
    check no == VerdictFailFg & "✗" & Reset & " " & VerdictFailFg & VerdictBar &
      Reset & " " & AssistantTextStyle & "checked." & Reset & "\r\n"
    check VerdictOkFg notin no
    check GreyFg notin no
    for b in [ok, no]:
      check "VERDICT" notin b

  test "wrapped rows keep the two-space indent":
    # A long prose wraps; every row after the first indents two spaces
    # so the block reads as one quote under the icon, and the verdict
    # bar spans all of it.
    let words = repeat("word ", 60)
    let b = goalStepBytes(GoalStep(prose: words, verdict: gvkSatisfied))
    let rows = b.split("\r\n").filterIt(it.len > 0)
    check rows.len > 1
    check rows[0].startsWith(VerdictOkFg & "✓" & Reset & " " & VerdictOkFg & VerdictBar)
    for row in rows[1 ..^ 1]:
      check row.startsWith("  " & VerdictOkFg & VerdictBar)
      check AssistantTextStyle & "word" in row
      check VerdictFailFg notin row
      check GreyFg notin row
      check "|" notin row
    # A note with no verdict reads as not-yet: red ✗, never a green ✓.
    let note = goalStepBytes(GoalStep(prose: "verifier off"))
    check VerdictFailFg & "✗" in note
    check VerdictFailFg & VerdictBar in note
    check "✓" notin note

  test "verdict prose renders markdown in the assistant white":
    # The verifier answers in markdown like any other model prose:
    # inline emphasis and code render, markers dropped, and every span
    # stays bright white under the verdict bar.
    let b = goalStepBytes(GoalStep(
      prose: "**checked** `diff` and _rest_", verdict: gvkSatisfied))
    check VerdictOkFg & "✓" & Reset & " " & VerdictOkFg & VerdictBar &
      Reset & " " & AssistantTextStyle & "\x1b[1mchecked\x1b[22m" in b
    check "`diff`" notin b
    check "**" notin b
    check "_rest_" notin b
    check GreyFg notin b
    # A heading drops its `## ` scaffold and renders bold under the bar.
    let h = goalStepBytes(GoalStep(prose: "## Summary\ndone", verdict: gvkFeedback))
    check VerdictFailFg & "✓" notin h
    check "##" notin h
    check "Summary" in h
    for row in h.split("\r\n").filterIt(it.len > 0)[1 ..^ 1]:
      check row.startsWith("  " & VerdictFailFg & VerdictBar)

  test "the verdict line is stripped from the reply before display":
    check stripVerdictLine("all done\nVERDICT: SATISFIED") == "all done"
    check stripVerdictLine("notes\nVERDICT: FEEDBACK: run tests") == "notes"
    check stripVerdictLine("VERDICT: SATISFIED") == ""
    # No contract line means nothing to strip.
    check stripVerdictLine("all good, no verdict line") ==
      "all good, no verdict line"

  test "a bare-verdict reply still shows its verdict icon":
    check goalStepBytes(GoalStep(prose: "", verdict: gvkSatisfied)) ==
      VerdictOkFg & "✓" & Reset
    check goalStepBytes(GoalStep(prose: "", verdict: gvkFeedback)) ==
      VerdictFailFg & "✗" & Reset

suite "verifier token accounting":
  test "check tokens add to the ledger and the bar, never replace them":
    var session: Session
    session.savePath = ""
    # The turn's own calls are already ledgered (100/20) and its final
    # call's usage lives inline on the wire (the streamed-reply turn end
    # consumed the pending hint into its receipt); the check then spends
    # 30 more in, 5 more out.
    session.usage = Usage(promptTokens: 100, completionTokens: 20,
      totalTokens: 120, cachedTokens: 0)
    var messages = %*[
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "done",
       "usage": {"promptTokens": 100, "completionTokens": 20,
                  "totalTokens": 120, "cachedTokens": 0}}]
    emitFatPromptEvent clearPendingHintEvent()
    accountSideCallUsage(session, messages,
      Usage(promptTokens: 30, completionTokens: 5, totalTokens: 35), 1_000)
    # The ledger gets the same += a main call's usage gets.
    check session.usage.promptTokens == 130
    check session.usage.completionTokens == 25
    check session.usage.totalTokens == 155
    # The resting bar carries the turn's numbers with the check's added
    # on - not the check's numbers in place of them.
    check fatPromptState.footer.barLabel ==
      contextLabel(130, 1_000) & "  ↑130  ↓25"
    check fatPromptState.footer.restingLabel == contextLabel(130, 1_000)
    # The check's prompt size never reaches the next call's gauge.
    check session.lastPromptTokens == 0

  test "several side calls at one rest all sum onto the bar":
    var session: Session
    session.savePath = ""
    session.usage = Usage(promptTokens: 100, completionTokens: 20,
      totalTokens: 120, cachedTokens: 0)
    var messages = %*[
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "done",
       "usage": {"promptTokens": 100, "completionTokens": 20,
                  "totalTokens": 120, "cachedTokens": 0}}]
    emitFatPromptEvent clearPendingHintEvent()
    # Two side calls before the next main call - a verifier check plus
    # a :btw answer, or a retried check after a failed one: each must
    # add onto the rest's total, never replace what the last one put
    # there. The first falls back to the wire's inline usage; the second
    # must pick up the re-armed hint the first left.
    accountSideCallUsage(session, messages,
      Usage(promptTokens: 30, completionTokens: 5, totalTokens: 35), 1_000)
    accountSideCallUsage(session, messages,
      Usage(promptTokens: 40, completionTokens: 8, totalTokens: 48), 1_000)
    check session.usage.totalTokens == 203
    check fatPromptState.footer.barLabel ==
      contextLabel(170, 1_000) & "  ↑170  ↓33"
    # The sum is the rest's record too, not just the live paint: the
    # next submit's receipt and the submit-time resting gauge read the
    # same pending hint, so they must carry the summed numbers as well.
    check fatPromptState.footer.pendingHint.usage.totalTokens == 203
    check fatPromptState.footer.pendingHint.usage.promptTokens == 170
    check fatPromptState.footer.restingLabel == contextLabel(170, 1_000)

  test "a check that spent nothing changes nothing":
    var session: Session
    session.savePath = ""
    session.usage = Usage(promptTokens: 100, completionTokens: 20,
      totalTokens: 120)
    var messages = %*[{"role": "assistant", "content": "done",
      "usage": {"promptTokens": 100, "completionTokens": 20,
                 "totalTokens": 120}}]
    emitFatPromptEvent setBarEvent("○ 10%")
    accountSideCallUsage(session, messages, Usage(), 1_000)
    check session.usage.totalTokens == 120
    check fatPromptState.footer.barLabel == "○ 10%"

  test "a rest whose main call painted no usage still shows the side spend":
    var session: Session
    session.savePath = ""
    var messages = %*[{"role": "user", "content": "go"}]
    emitFatPromptEvent clearPendingHintEvent()
    emitFatPromptEvent clearBarEvent()
    accountSideCallUsage(session, messages,
      Usage(promptTokens: 30, completionTokens: 5, totalTokens: 35), 1_000)
    check session.usage.totalTokens == 35
    # No main-call usage this rest (provider reported none): the side
    # call's tokens are still the rest's whole spend, and the bar is the
    # sum of what is known - it never drops real spend from display.
    check fatPromptState.footer.barLabel ==
      contextLabel(30, 1_000) & "  ↑30  ↓5"
    check fatPromptState.footer.pendingHint.usage.totalTokens == 35

suite "goal store layout (goal/prompt + goal/baseline)":
  test "fresh dir: the goal prompt path is goal/prompt, never a goal file":
    withGoalDir proc (dir: string) =
      let p = modePathForName("goal.md", ".")
      check absolutePath(p) == absolutePath(".3code/goal/prompt")
      check p.lastPathPart == "prompt"
      # Lookup arms nothing and creates nothing.
      check not fileExists(p)
      check not dirExists(".3code")
      check modeLabelForName("goal.md", ".") == "goal.md"
      check noMode(activeMode(".", %*[], @[]))

  test "an empty goal directory does not arm a goal":
    withGoalDir proc (dir: string) =
      createDir(".3code/goal")
      check not fileExists(modePathForName("goal.md", "."))
      check noMode(activeMode(".", %*[], @[]))
      check modeLabelForName("goal.md", ".") == "goal.md"
      discard dirsettings.migrateGoalPrompt(".")
      check not fileExists(".3code/goal/prompt")

  test "legacy root goal.md stays readable and untouched":
    withGoalDir proc (dir: string) =
      writeFile("goal.md", "ship it\n")
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath("goal.md")
      check modeLabelForName("goal.md", ".") == "goal.md"
      # The upgrade never moves or deletes the hand-written root file.
      discard dirsettings.migrateGoalPrompt(".")
      check fileExists("goal.md")
      check readFile("goal.md") == "ship it\n"
      check not fileExists(".3code/goal/prompt")

  test "armed upgrade moves the legacy goal file to goal/prompt":
    withGoalDir proc (dir: string) =
      createDir(".3code")
      writeFile(".3code/goal", "ship the thing\n")
      writeFile("work.txt", "w\n")
      createDir(".3code/snapshot")
      writeFile(".3code/snapshot/work.txt", "old\n")
      # An old-layout armed goal reads from the legacy store file.
      check fileExists(modePathForName("goal.md", "."))
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath(".3code/goal")
      check modeLabelForName("goal.md", ".") == ".3code/goal"
      # Arming upgrades the prompt into the goal store.
      check startGoal("ship the thing").ok
      check dirExists(".3code/goal")
      check not fileExists(".3code/goal")  # the store dir, no longer a file
      check fileExists(".3code/goal/prompt")
      check readFile(".3code/goal/prompt") == "ship the thing\n"
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath(".3code/goal/prompt")
      check modeLabelForName("goal.md", ".") == ".3code/goal/prompt"
      check not fileExists(".3code/goal.prompt.tmp")
      # The arm's baseline refresh lands beside the prompt, never on it,
      # and retires the legacy mirror only once the new one is complete.
      let cache = newReadCache()
      check armManifest(cache, ".")
      check fileExists(".3code/goal/baseline/work.txt")
      check readFile(".3code/goal/baseline/work.txt") == "w\n"
      check not dirExists(".3code/snapshot")
      check readFile(".3code/goal/prompt") == "ship the thing\n"
      # The goal armed in the conversation stays armed across the upgrade.
      let msgs = %*[goalKickoffMessage("ship the thing")]
      check activeMode(".", msgs, @[]).name == "goal"
      check readModeText(goalMode, ".", msgs) == "ship the thing"

  test "interrupted prompt migration keeps the goal armed and resumes":
    withGoalDir proc (dir: string) =
      # Crash after the legacy file was staged and removed, before the
      # goal directory was created: only the staging copy remains.
      createDir(".3code")
      writeFile(".3code/goal.prompt.tmp", "half migrated\n")
      check fileExists(modePathForName("goal.md", "."))
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath(".3code/goal.prompt.tmp")
      check modeLabelForName("goal.md", ".") == ".3code/goal"
      check dirsettings.migrateGoalPrompt(".")
      check fileExists(".3code/goal/prompt")
      check readFile(".3code/goal/prompt") == "half migrated\n"
      check not fileExists(".3code/goal.prompt.tmp")

  test "interrupted prompt migration: stale staging beside live prompt":
    withGoalDir proc (dir: string) =
      createDir(".3code/goal")
      writeFile(".3code/goal/prompt", "live\n")
      writeFile(".3code/goal.prompt.tmp", "stale\n")
      # The published prompt wins and the stale copy is dropped.
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath(".3code/goal/prompt")
      discard dirsettings.migrateGoalPrompt(".")
      check readFile(".3code/goal/prompt") == "live\n"
      check not fileExists(".3code/goal.prompt.tmp")

  test "interrupted prompt migration: legacy file plus staging copy":
    withGoalDir proc (dir: string) =
      createDir(".3code")
      writeFile(".3code/goal", "newest text\n")
      writeFile(".3code/goal.prompt.tmp", "older text\n")
      # Both left by an interruption between copy and removal: the
      # legacy file is still the armed source, and the upgrade takes
      # its current bytes.
      check absolutePath(modePathForName("goal.md", ".")) ==
        absolutePath(".3code/goal")
      check dirsettings.migrateGoalPrompt(".")
      check readFile(".3code/goal/prompt") == "newest text\n"
      check not fileExists(".3code/goal.prompt.tmp")

  test "interrupted baseline migration resumes from the legacy mirror":
    withGoalDir proc (dir: string) =
      createDir(".3code/snapshot/sub")
      writeFile(".3code/snapshot/sub/a.txt", "a\n")
      # A previous run died mid-copy: staging dir present, baseline absent.
      createDir(".3code/goal/baseline.tmp")
      writeFile(".3code/goal/baseline.tmp/partial.txt", "partial\n")
      check dirsettings.migrateGoalBaseline(".")
      check fileExists(".3code/goal/baseline/sub/a.txt")
      check readFile(".3code/goal/baseline/sub/a.txt") == "a\n"
      check not fileExists(".3code/goal/baseline/partial.txt")
      check not dirExists(".3code/goal/baseline.tmp")
      check not dirExists(".3code/snapshot")

  test "interrupted baseline migration: legacy left after publish":
    withGoalDir proc (dir: string) =
      createDir(".3code/goal/baseline")
      writeFile(".3code/goal/baseline/keep.txt", "keep\n")
      createDir(".3code/snapshot")
      writeFile(".3code/snapshot/stale.txt", "stale\n")
      check dirsettings.migrateGoalBaseline(".")
      # The published baseline is authoritative; the legacy leftover goes.
      check readFile(".3code/goal/baseline/keep.txt") == "keep\n"
      check not fileExists(".3code/goal/baseline/stale.txt")
      check not dirExists(".3code/snapshot")

  test "the prompt survives baseline refresh and disarm cleanup":
    withGoalDir proc (dir: string) =
      createDir(".3code/goal")
      writeFile(".3code/goal/prompt", "keep me\n")
      writeFile("f.txt", "f\n")
      let cache = newReadCache()
      # fresh arm, re-arm and disarm all own only goal/baseline/
      check armManifest(cache, ".")
      check fileExists(".3code/goal/baseline/f.txt")
      writeFile("g.txt", "g\n")
      check armManifest(cache, ".")
      check fileExists(".3code/goal/baseline/g.txt")
      syncManifest(cache, ".", "", false)
      check not dirExists(".3code/goal/baseline")
      check fileExists(".3code/goal/prompt")
      check readFile(".3code/goal/prompt") == "keep me\n"
      # Re-arm through syncManifest's mode-active gate too.
      syncManifest(cache, ".", "", true)
      check fileExists(".3code/goal/baseline/f.txt")
      check fileExists(".3code/goal/prompt")

  test "legacy mirror stays a readable fallback for before-bytes":
    withGoalDir proc (dir: string) =
      writeFile("a.txt", "before-a\n")
      writeFile("b.txt", "before-b\n")
      let cache = newReadCache()
      check armManifest(cache, ".")
      check fileExists(".3code/goal/baseline/a.txt")
      check fileExists(".3code/goal/baseline/b.txt")
      # Simulate arm-time copies that only the legacy mirror still holds,
      # and a published baseline copy that must win over the legacy one.
      removeDir(".3code/goal/baseline")
      createDir(".3code/snapshot")
      writeFile(".3code/snapshot/a.txt", "legacy before\n")
      writeFile(".3code/snapshot/b.txt", "legacy b\n")
      createDir(".3code/goal/baseline")
      writeFile(".3code/goal/baseline/b.txt", "published\n")
      writeFile("a.txt", "after-a\n")
      writeFile("b.txt", "after-b\n")
      foldManifest(cache)
      check cache.changes["a.txt".absolutePath()].before == "legacy before\n"
      check cache.changes["b.txt".absolutePath()].before == "published\n"

  test "external user store holds goal/prompt and goal/baseline":
    withGoalDir proc (dir: string) =
      let oldLoc = dirsettings.dirConfigLocation
      let oldXdg = getEnv("XDG_CONFIG_HOME")
      let oldData = getEnv("XDG_DATA_HOME")
      putEnv("XDG_CONFIG_HOME", dir / "cfg")
      putEnv("XDG_DATA_HOME", dir / "data")
      dirsettings.dirConfigLocation = "user"
      defer:
        dirsettings.dirConfigLocation = oldLoc
        if oldXdg.len > 0: putEnv("XDG_CONFIG_HOME", oldXdg)
        else: delEnv("XDG_CONFIG_HOME")
        if oldData.len > 0: putEnv("XDG_DATA_HOME", oldData)
        else: delEnv("XDG_DATA_HOME")
      let store = dirsettings.storeDirFor(dir)
      check store.startsWith(dir / "cfg" / "3code" / "dirs")
      check absolutePath(modePathForName("goal.md", dir)) ==
        absolutePath(store / "goal" / "prompt")
      # Legacy files in the project store upgrade into the external store.
      createDir(dir / ".3code")
      writeFile(dir / ".3code" / "goal", "external goal\n")
      writeFile(dir / "w.txt", "w\n")
      createDir(dir / ".3code" / "snapshot")
      writeFile(dir / ".3code" / "snapshot" / "w.txt", "legacy\n")
      check startMode(goalMode, "external goal", dir = dir).ok
      check fileExists(store / "goal" / "prompt")
      check readFile(store / "goal" / "prompt") == "external goal\n"
      check absolutePath(modePathForName("goal.md", dir)) ==
        absolutePath(store / "goal" / "prompt")
      check absolutePath(snapshotDir(dir)) ==
        absolutePath(store / "goal" / "baseline")
      let cache = newReadCache()
      check armManifest(cache, dir)
      check fileExists(store / "goal" / "baseline" / "w.txt")
      check not dirExists(dir / ".3code" / "snapshot")
      check not dirExists(dir / ".3code" / "goal")
      syncManifest(cache, dir, "", false)
      check not dirExists(store / "goal" / "baseline")
      check readFile(store / "goal" / "prompt") == "external goal\n"

  test "a goal inside a snap never replaces the snap's merge base":
    withGoalDir proc (dir: string) =
      let snapRoot = dir / ".3code" / "snaps" / "s1"
      createDir(snapRoot / ".3code" / "snapshot")
      writeFile(snapRoot / ".3code" / "snapshot" / "w.txt", "merge base\n")
      writeFile(snapRoot / "w.txt", "arm\n")
      # A goal armed inside the snap upgrades its own store only.
      writeFile(snapRoot / ".3code" / "goal", "snap goal\n")
      check dirsettings.insideSnapWorkspace(snapRoot)
      check startMode(goalMode, "snap goal", force = true,
                      dir = snapRoot).ok
      check fileExists(snapRoot / ".3code" / "goal" / "prompt")
      check readFile(snapRoot / ".3code" / "goal" / "prompt") ==
        "snap goal\n"
      let cache = newReadCache()
      check armManifest(cache, snapRoot)
      # Goal baseline is its own directory; the merge base stays put.
      check fileExists(snapRoot / ".3code" / "goal" / "baseline" / "w.txt")
      check readFile(snapRoot / ".3code" / "goal" / "baseline" / "w.txt") ==
        "arm\n"
      check fileExists(snapRoot / ".3code" / "snapshot" / "w.txt")
      check readFile(snapRoot / ".3code" / "snapshot" / "w.txt") ==
        "merge base\n"
      # Fold before-bytes come from the goal baseline, not the base.
      writeFile(snapRoot / "w.txt", "after\n")
      foldManifest(cache)
      check cache.changes[snapRoot / "w.txt"].before == "arm\n"
      # Disarm cleanup owns only goal/baseline/.
      syncManifest(cache, snapRoot, "", false)
      check not dirExists(snapRoot / ".3code" / "goal" / "baseline")
      check fileExists(snapRoot / ".3code" / "goal" / "prompt")
      check readFile(snapRoot / ".3code" / "snapshot" / "w.txt") ==
        "merge base\n"
