## Unit tests for cybernetic mode: plan parsing/rendering, task status &
## protection, state sidecar persistence, out-of-tree `.3code` paths,
## verdicts (`ABORT`, `ADD_TASKS`, `BLOCKED`), evidence budgeting, and
## `:cyber` / `:goal abort` verb handling. The mode sits behind the
## `cyberneticBuild` switch, so a default build compiles this module to a
## passing no-op.

import threecode/types
when cyberneticBuild:
  import std/[json, os, strutils, unittest]
  import threecode/[dirsettings, goal, cyber, ui, transcript]

when cyberneticBuild:
  proc newTempDir(tag: string): string =
    result = getTempDir() / ("3code_cyber_test_" & tag & "_" & $getCurrentProcessId())
    if dirExists(result): removeDir(result)
    createDir(result)

  const SamplePlan = """# Build Feature X

## Background

Project uses Nim 2.4. Build with `nimble build` and test with `nimble test`.

## Tasks

- [ ] Add parser module
- [ ] Wire parser into CLI
- [ ] Add unit tests

## Implementation Learnings
"""

  suite "cybernetic plan format and protection":
    test "parseCyberPlan extracts all three sections cleanly":
      let doc = parseCyberPlan(SamplePlan)
      check doc.valid
      check doc.err == ""
      check doc.title == "Build Feature X"
      check "Nim 2.4" in doc.background
      check doc.tasks.len == 3
      check doc.tasks[0] == CyberTask(text: "Add parser module", status: ctsPending)
      check doc.tasks[2] == CyberTask(text: "Add unit tests", status: ctsPending)
      check doc.learnings == ""
      check nextPendingTaskIndex(doc) == 0
      check cyberCountsLine(doc) == "3 tasks, 0 done"

    test "validateCyberPlan rejects missing sections or missing pending tasks":
      check "Background" in validateCyberPlan("## Tasks\n- [ ] a\n## Implementation Learnings\n")
      check "Tasks" in validateCyberPlan("## Background\ninfo\n## Implementation Learnings\n")
      check "Implementation Learnings" in validateCyberPlan("## Background\ninfo\n## Tasks\n- [ ] a\n")
      let allDone = SamplePlan.replace("- [ ]", "- [x]")
      check validateCyberPlan(allDone, requirePending = false) == ""
      check "pending" in validateCyberPlan(allDone, requirePending = true)

    test "setTaskStatus, appendCyberTasks, and setPlanSummary round-trip":
      var body = setTaskStatus(SamplePlan, 0, ctsDone)
      body = setTaskStatus(body, 1, ctsBlocked)
      var doc = parseCyberPlan(body)
      check doc.tasks[0].status == ctsDone
      check doc.tasks[1].status == ctsBlocked
      check doc.tasks[2].status == ctsPending
      check nextPendingTaskIndex(doc) == 2
      check hasBlockedTasks(doc)
      check blockedTaskCount(doc) == 1
      check cyberCountsLine(doc) == "3 tasks, 1 done, 1 blocked"

      body = appendCyberTasks(body, @["Add integration test", "Update docs"])
      doc = parseCyberPlan(body)
      check doc.tasks.len == 5
      check doc.tasks[4] == CyberTask(text: "Update docs", status: ctsPending)

      body = setPlanSummary(body, "All done except task 2.")
      doc = parseCyberPlan(body)
      check doc.hasSummary
      check doc.summary == "All done except task 2."

    test "restoreCanonicalTasks protects ## Tasks while keeping updater edits":
      let canonical = parseCyberPlan(setTaskStatus(SamplePlan, 0, ctsDone)).tasks
      let modelEdited = """# Build Feature X

## Background

Project uses Nim 2.4. Clarified: parser must support UTF-8.

## Tasks

- [x] Model accidentally deleted other tasks

## Implementation Learnings

Parser lives in src/parser.nim; run `nim c -r tests/test_parser.nim`.
"""
      let protected = restoreCanonicalTasks(modelEdited, canonical)
      let doc = parseCyberPlan(protected)
      check doc.tasks == canonical
      check "Clarified: parser must support UTF-8." in doc.background
      check "Parser lives in src/parser.nim" in doc.learnings

  suite "cybernetic state sidecar and out-of-tree .3code":
    test "startCyberRun, save/loadCyberState, and retireCyberRun work out-of-tree":
      let root = newTempDir("outoftree")
      let xdg = root / "xdg"
      let proj = root / "proj"
      createDir(xdg)
      createDir(proj)
      let prevXdg = getEnv("XDG_CONFIG_HOME")
      putEnv("XDG_CONFIG_HOME", xdg)
      dirsettings.dirConfigLocation = "user"
      defer:
        dirsettings.dirConfigLocation = "project"
        putEnv("XDG_CONFIG_HOME", prevXdg)
        removeDir(root)

      let (ok, err) = startCyberRun(proj, "Implement feature X")
      check ok
      check err == ""
      check cyberActive(proj)
      check fileExists(cyberStatePath(proj))
      check cyberPlanPath(proj).startsWith(xdg)
      check cyberPlanDisplayPath(proj) == cyberPlanPath(proj)

      var st = loadCyberState(proj)
      check st.active
      check st.phase == cpPlanning
      check st.prompt == "Implement feature X"

      recordTaskOutcome(st, CyberTaskOutcome(
        taskIndex: 0, taskText: "Add parser module",
        verdict: gvkSatisfied, verdictText: "Tests green",
        evidence: "- bash: nimble test\n  => 5 passed"))
      st.phase = cpTask
      st.currentTaskIndex = 1
      saveCyberState(proj, st)

      let reloaded = loadCyberState(proj)
      check reloaded.phase == cpTask
      check reloaded.currentTaskIndex == 1
      check reloaded.taskOutcomes.len == 1
      check reloaded.taskOutcomes[0].verdictText == "Tests green"

      writeFile(cyberPlanPath(proj), SamplePlan)
      check retireCyberRun(proj, CyberConfirmedName, "Shipped cleanly.")
      check not cyberActive(proj)
      check not fileExists(cyberStatePath(proj))
      let retired = dirsettings.storeFileFor(proj, CyberConfirmedName)
      check fileExists(retired)
      check "Shipped cleanly." in readFile(retired)

    test "mutual exclusion with goal mode works during planning":
      let root = newTempDir("mutex")
      defer: removeDir(root)
      let goalMsgs = %*[goalKickoffMessage("finish goal")]
      let (ok, err) = startCyberRun(root, "plan something", messages = goalMsgs)
      check not ok
      check "goal mode is already active" in err

      let (cok, _) = startCyberRun(root, "plan something")
      check cok
      check modeArmed(cyberneticMode, root, newJArray(), @[])
      let (gok, gerr) = startMode(goalMode, "my goal", dir = root)
      check not gok
      check "cybernetic" in gerr

  suite "cybernetic verdicts and verifiers":
    test "parseVerdict supports ABORT only when allowAbort is true":
      let txt = "Missing database credentials invalidate the whole plan.\nVERDICT: ABORT: DB unreachable"
      let vNo = parseVerdict(txt, allowAbort = false)
      check vNo.kind == gvkNone
      let vYes = parseVerdict(txt, allowAbort = true)
      check vYes.kind == gvkAbort
      check vYes.feedback == "DB unreachable"
      check stripVerdictLine(txt) == "Missing database credentials invalidate the whole plan."

    test "parseFinalPlanVerdict handles SATISFIED, ADD_TASKS, and BLOCKED precedence":
      let addReply = """Gap found: CLI flag is missing help docs.
VERDICT: ADD_TASKS:
- [ ] Document --flag in README
- [ ] Add CLI help test"""
      let vAdd = parseFinalPlanVerdict(addReply, hasBlocked = false, canAddTasks = true)
      check vAdd.kind == fpvAddTasks
      check vAdd.addedTasks == @["Document --flag in README", "Add CLI help test"]
      check "Gap found" in vAdd.summary

      # Blocked tasks forbid follow-up tasks even if the reply mentions ADD_TASKS.
      let vBlocked = parseFinalPlanVerdict(
        "Task 2 was blocked by missing API key.\nVERDICT: BLOCKED: missing API key",
        hasBlocked = true, canAddTasks = false)
      check vBlocked.kind == fpvBlocked
      check "Task 2 was blocked" in vBlocked.summary
      check vBlocked.addedTasks.len == 0

      let vSat = parseFinalPlanVerdict("Everything verified cleanly.\nVERDICT: SATISFIED",
                                       hasBlocked = false, canAddTasks = true)
      check vSat.kind == fpvSatisfied
      check vSat.summary == "Everything verified cleanly."

    test "buildFinalVerifierPrompt budgets large task evidences while keeping verdicts":
      var st = CyberState(active: true, phase: cpFinalReview, prompt: "Big refactor")
      for i in 0 ..< 15:
        st.taskOutcomes.add CyberTaskOutcome(
          taskIndex: i,
          taskText: "Task number " & $(i + 1),
          verdict: gvkSatisfied,
          verdictText: "Verified task " & $(i + 1) & " cleanly",
          evidence: repeat("E", 5000))
      let prompt = buildFinalVerifierPrompt(st, SamplePlan, hasBlocked = false,
                                            canAddTasks = true)
      check prompt.len < FinalEvidenceBudgetBytes + 15000
      for i in 0 ..< 15:
        check ("Verified task " & $(i + 1) & " cleanly") in prompt

    test "runPlanVerify, runCyberTaskVerify, and runFinalPlanVerify use goalCheckHook":
      var capturedSteps: seq[GoalStep] = @[]
      goalStepHook = proc (s: GoalStep) = capturedSteps.add s
      defer:
        goalStepHook = nil
        goalCheckHook = nil
      let prof = Profile(name: "test.m", model: "test-model")

      goalCheckHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, "Too small for a cybernetic session.\nVERDICT: BLOCKED: trivial one-line task", "")
      let pr = runPlanVerify(prof, "fix typo", ".3code/cyber", SamplePlan, "", "")
      check pr.ok
      check pr.verdict.kind == gvkBlocked
      check capturedSteps[^1].verdict == gvkBlocked

      let doc = parseCyberPlan(SamplePlan)
      goalCheckHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        check "VERDICT: ABORT:" in preamble
        (true, "Core repo missing.\nVERDICT: ABORT: repo broken", "")
      let tr = runCyberTaskVerify(prof, doc, 0, "no files", "", 0)
      check tr.ok
      check tr.verdict.kind == gvkAbort
      check capturedSteps[^1].verdict == gvkAbort

      var st = CyberState(active: true, phase: cpFinalReview, prompt: "Build X")
      st.taskOutcomes.add CyberTaskOutcome(
        taskIndex: 0, taskText: "Add parser", verdict: gvkSatisfied,
        verdictText: "Parser tests passed", evidence: "- bash: nimble test\n  => ok")
      goalCheckHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        check "Parser tests passed" in prompt
        (true, "All requirements satisfied.\nVERDICT: SATISFIED", "")
      let fr = runFinalPlanVerify(prof, st, SamplePlan, hasBlocked = false)
      check fr.ok
      check fr.verdict.kind == fpvSatisfied
      check fr.verdict.summary == "All requirements satisfied."
      check capturedSteps[^1].verdict == gvkSatisfied

    test "cyberDisplayText formats harness prompts concisely with diamond marker":
      let planMsg = cyberPlanningPrompt("Build a compiler", ".3code/cyber")
      check agentPromptMarker(planMsg) == CyberPromptMarker
      check cyberDisplayText(planMsg{"content"}.getStr) == "Build a compiler"
      let planBody = planMsg{"content"}.getStr
      check "complete specification" in planBody
      check "harness source code" in planBody
      check "single `- [ ] <description>` line" in planBody
      check "```markdown" in planBody
      check "update_plan" in planBody
      check "intentionally empty" in planBody
      check "placeholder" in planBody
      check "cyber-state.json" in planBody
      check "harness-internal state" in planBody

      check "intentionally empty" in PlanVerifierPreamble
      check "placeholder to be filled in by implementors" in PlanVerifierPreamble
      check "must NOT be flagged" in PlanVerifierPreamble
      check "harness-internal or harness-mutated state" in PlanVerifierPreamble

      let fbMsg = cyberPlanFeedbackPrompt(".3code/cyber", "Add more detail")
      check "harness/verifier internals" in fbMsg{"content"}.getStr
      check "cyber-state.json" in fbMsg{"content"}.getStr
      check "intentionally empty" in fbMsg{"content"}.getStr
      check cyberDisplayText(fbMsg{"content"}.getStr) == "Add more detail"

      let doc = parseCyberPlan(SamplePlan)
      let taskMsg = cyberTaskKickoffPrompt(doc, 1, ".3code/cyber")
      check agentPromptMarker(taskMsg) == CyberPromptMarker
      check cyberDisplayText(taskMsg{"content"}.getStr) == "Task 2/3: Wire parser into CLI"
      check "cyber-state.json" in taskMsg{"content"}.getStr

      let updMsg = cyberUpdaterPrompt(".3code/cyber", 0, 3, "Add parser module",
                                      gvkSatisfied, "All tests green")
      check agentPromptMarker(updMsg) == CyberPromptMarker
      check "Update learnings" in cyberDisplayText(updMsg{"content"}.getStr)

  suite "cyber and goal abort verbs":
    test ":cyber and :goal support abort subcommand":
      let root = newTempDir("verbs")
      defer: removeDir(root)
      var sess = Session(cwd: root)
      var msgs = %*[{"role": "system", "content": "sys"}]
      let rArm = cyberVerbResult(@["build", "it"], "build it", false, sess, msgs)
      check rArm.ok and rArm.armed and rArm.armText == "build it"
      check cyberActive(root)
      check not modeArmWrite(":cyber abort")
      check not modeArmWrite(":goal abort")
      let rAbort = cyberVerbResult(@["abort"], "abort", false, sess, msgs)
      check rAbort.ok and not rAbort.armed
      check "aborted" in rAbort.line
      check not cyberActive(root)

      # :goal abort retires an active transcript goal
      msgs.add goalKickoffMessage("ship feature")
      check goalActiveIn(msgs, sess.goalSteps)
      let gAbort = modeVerbResult(goalMode, @["abort"], "abort", false, sess, msgs)
      check gAbort.ok
      check not goalActiveIn(msgs, sess.goalSteps)
