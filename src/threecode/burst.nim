## Burst mode: harness-driven parallel execution of a structured plan.
##
## Burst mode is the high-throughput sibling of cybernetic mode:
##
##   1. Planning (`bpPlanning`): the harness prompts the model to inspect the
##      codebase and either:
##      - Author `<store>/burst` with `## Background` (including explicit shared
##        interfaces/contracts and verification commands) and `## Tasks` (all
##        independent, parallel-safe `- [ ]` tasks for a single wave), OR
##      - Reject burst mode via `## Rejected` when the request is inherently
##        sequential or tightly coupled, recommending `:cyber` instead.
##   2. Plan verification: a side-call verifier checks suitability,
##      parallelizability, and plan quality. Returns `SATISFIED`, `FEEDBACK`,
##      or `BLOCKED` (recommending `:cyber` if sequential). On acceptance,
##      planning context is cleared.
##   3. Parallel execution (`bpRunning`): all pending tasks execute
##      simultaneously in isolated worker threads with isolated `.3code/bursts/`
##      workspaces sharing one immutable wave base. Each worker runs its own
##      goal-verifier loop and, upon `SATISFIED`, automatically merges back into
##      the parent via the 3-tier merge pipeline (`burstmerge.nim`).
##   4. Final plan verification (`bpFinalReview`): inspects every task's
##      verifier outcome and merge outcome. May add follow-up integration/fixup
##      tasks (`ADD_TASKS`, capped at `MaxBurstExpansionRounds`) or conclude
##      `SATISFIED` / `BLOCKED` with a summary added to `<store>/burst`.

import std/[json, options, os, sequtils, strutils]
import types, util, dirsettings, goal, cyber

const
  MaxBurstExpansionRounds* = 3
  BurstFinalEvidenceBudgetBytes* = 28000

type
  BurstPhase* = enum
    bpInactive
    bpPlanning     ## Phase 1 & 2: planning + parallelizability verification
    bpRunning      ## Phase 3: parallel worker execution + automatic merge
    bpFinalReview  ## Phase 4: final plan verifier over task + merge outcomes

  BurstTaskStatus* = enum
    btsPending     ## `- [ ]`
    btsDone        ## `- [x]`
    btsBlocked     ## `- [!]`

  BurstTask* = object
    text*: string
    status*: BurstTaskStatus

  BurstPlanDoc* = object
    valid*: bool
    rejected*: bool
    rejectReason*: string
    err*: string
    title*: string
    background*: string
    tasks*: seq[BurstTask]
    summary*: string
    hasBackground*: bool
    hasTasksSection*: bool
    hasSummary*: bool

  BurstTaskOutcome* = object
    taskIndex*: int
    workerId*: int
    taskText*: string
    verdict*: GoalVerdictKind
    verdictText*: string
    evidence*: string
    mergeTier*: string          ## "no_changes" | "clean" | "auto_resolved" | "agent_merged" | "failed" | "skipped"
    mergeNote*: string
    preservedWorkspace*: string

  BurstState* = object
    active*: bool
    phase*: BurstPhase
    prompt*: string
    expansionRounds*: int
    taskOutcomes*: seq[BurstTaskOutcome]

# ---------- paths & active state ----------

proc burstPlanPath*(dir = "."): string =
  dirsettings.storeFileFor(dir, BurstFileName)

proc burstStatePath*(dir = "."): string =
  dirsettings.storeFileFor(dir, BurstStateFileName)

proc burstPlanDisplayPath*(dir = "."): string =
  if dirsettings.dirConfigLocation == "user":
    burstPlanPath(dir)
  else:
    StoreDirName / BurstFileName

proc burstActive*(dir = "."): bool =
  fileExists(burstStatePath(dir)) or fileExists(burstPlanPath(dir))

proc readBurstPlan*(dir = "."): string =
  try: readFile(burstPlanPath(dir))
  except CatchableError: ""

# ---------- plan markdown parsing & rendering ----------

type BurstSection = enum
  bsNone, bsBackground, bsTasks, bsRejected, bsSummary

proc matchBurstHeading(l: string): BurstSection =
  let s = l.strip
  if not s.startsWith("##"): return bsNone
  let hashes = s.len - s.strip(leading = true, trailing = false, {'#'}).len
  if hashes != 2: return bsNone
  let title = s.strip(true, true, {'#'}).strip.toLowerAscii
  case title
  of "background", "background information", "context": bsBackground
  of "tasks", "task list": bsTasks
  of "rejected", "not parallelizable", "unsuitable": bsRejected
  of "summary": bsSummary
  else: bsNone

proc parseBurstTaskLine*(l: string): Option[BurstTask] =
  var s = l.strip(leading = true)
  if s.len == 0 or s[0] notin {'-', '*', '+'}: return
  s = s[1 ..^ 1].strip(leading = true)
  if s.len < 3 or s[0] != '[' or s[2] != ']': return
  let status =
    case s[1]
    of ' ': btsPending
    of 'x', 'X': btsDone
    of '!': btsBlocked
    else: return
  let text = s[3 ..^ 1].strip
  if text.len == 0: return
  some BurstTask(text: text, status: status)

proc burstStatusBox*(s: BurstTaskStatus): string =
  case s
  of btsPending: "[ ]"
  of btsDone: "[x]"
  of btsBlocked: "[!]"

proc parseBurstPlan*(body: string): BurstPlanDoc =
  result.title = "Burst Plan"
  var sec = bsNone
  var bgLines: seq[string] = @[]
  var rejLines: seq[string] = @[]
  var sumLines: seq[string] = @[]
  for raw in body.splitLines:
    let trimmed = raw.strip
    if sec == bsNone and trimmed.startsWith("# ") and not trimmed.startsWith("##"):
      let t = trimmed[2 ..^ 1].strip
      if t.len > 0: result.title = t
      continue
    if trimmed.toUpperAscii.startsWith("REJECT_BURST:"):
      result.rejected = true
      let reason = trimmed["REJECT_BURST:".len ..^ 1].strip
      if reason.len > 0: rejLines.add reason
      continue
    let nextSec = matchBurstHeading(raw)
    if nextSec != bsNone:
      sec = nextSec
      case sec
      of bsBackground: result.hasBackground = true
      of bsTasks: result.hasTasksSection = true
      of bsRejected: result.rejected = true
      of bsSummary: result.hasSummary = true
      of bsNone: discard
      continue
    case sec
    of bsBackground: bgLines.add raw
    of bsTasks:
      let t = parseBurstTaskLine(raw)
      if t.isSome: result.tasks.add t.get
    of bsRejected: rejLines.add raw
    of bsSummary: sumLines.add raw
    of bsNone: discard

  result.background = bgLines.join("\n").strip
  result.rejectReason = rejLines.join("\n").strip
  result.summary = sumLines.join("\n").strip

  if result.rejected:
    if result.rejectReason.len == 0:
      result.rejectReason =
        "This task is inherently sequential/coupled and unsuitable for single-wave parallel burst mode; use :cyber instead."
    result.valid = true
    return

  if not result.hasBackground or result.background.len == 0:
    result.err = "plan needs a non-empty ## Background section"
  elif not result.hasTasksSection or result.tasks.len == 0:
    result.err = "plan needs a ## Tasks section with `- [ ] <task>` items (or ## Rejected if unparallelizable)"
  else:
    result.valid = true

proc validateBurstPlan*(body: string; requirePending = false): string =
  let doc = parseBurstPlan(body)
  if not doc.valid: return doc.err
  if doc.rejected: return ""
  if requirePending and not doc.tasks.anyIt(it.status == btsPending):
    return "plan needs at least one pending `- [ ]` task under ## Tasks"
  ""

proc renderBurstPlan*(doc: BurstPlanDoc): string =
  let title = if doc.title.strip.len > 0: doc.title.strip else: "Burst Plan"
  result = "# " & title & "\n"
  if doc.rejected:
    result.add "\n## Rejected\n\n" & doc.rejectReason.strip & "\n"
  else:
    result.add "\n## Background\n\n"
    if doc.background.strip.len > 0:
      result.add doc.background.strip & "\n"
    result.add "\n## Tasks\n\n"
    for t in doc.tasks:
      result.add "- " & burstStatusBox(t.status) & " " & t.text & "\n"
  if doc.hasSummary or doc.summary.strip.len > 0:
    result.add "\n## Summary\n\n" & doc.summary.strip & "\n"

proc pendingBurstTaskIndices*(doc: BurstPlanDoc): seq[int] =
  for i, t in doc.tasks:
    if t.status == btsPending:
      result.add i

proc hasBlockedBurstTasks*(doc: BurstPlanDoc;
                           outcomes: seq[BurstTaskOutcome] = @[]): bool =
  for t in doc.tasks:
    if t.status == btsBlocked: return true
  for o in outcomes:
    if o.verdict == gvkBlocked or o.mergeTier == "failed": return true
  false

proc burstCountsLine*(doc: BurstPlanDoc): string =
  if doc.tasks.len == 0: return ""
  let done = doc.tasks.countIt(it.status == btsDone)
  let blocked = doc.tasks.countIt(it.status == btsBlocked)
  result = $doc.tasks.len & " task" & (if doc.tasks.len != 1: "s" else: "") &
    ", " & $done & " done"
  if blocked > 0: result.add ", " & $blocked & " blocked"

proc setBurstTaskStatus*(body: string; taskIdx: int;
                         status: BurstTaskStatus): string =
  var doc = parseBurstPlan(body)
  if taskIdx >= 0 and taskIdx < doc.tasks.len:
    doc.tasks[taskIdx].status = status
  renderBurstPlan(doc)

proc appendBurstTasks*(body: string; newTasks: seq[string]): string =
  var doc = parseBurstPlan(body)
  for t in newTasks:
    let clean = t.strip
    if clean.len > 0:
      doc.tasks.add BurstTask(text: clean, status: btsPending)
  doc.hasTasksSection = true
  renderBurstPlan(doc)

proc setBurstPlanSummary*(body: string; summary: string): string =
  var doc = parseBurstPlan(body)
  doc.summary = summary.strip
  doc.hasSummary = true
  renderBurstPlan(doc)

# ---------- harness state sidecar persistence ----------

proc burstPhaseToStr(p: BurstPhase): string =
  case p
  of bpInactive: "inactive"
  of bpPlanning: "planning"
  of bpRunning: "running"
  of bpFinalReview: "final_review"

proc burstPhaseFromStr(s: string): BurstPhase =
  case s
  of "planning": bpPlanning
  of "running": bpRunning
  of "final_review": bpFinalReview
  else: bpInactive

proc verdictToStrLocal(v: GoalVerdictKind): string =
  case v
  of gvkSatisfied: "satisfied"
  of gvkBlocked: "blocked"
  of gvkAbort: "abort"
  of gvkFeedback: "feedback"
  of gvkCancelled: "cancelled"
  of gvkNone: "none"

proc verdictFromStrLocal(s: string): GoalVerdictKind =
  case s
  of "satisfied": gvkSatisfied
  of "blocked": gvkBlocked
  of "abort": gvkAbort
  of "feedback": gvkFeedback
  of "cancelled": gvkCancelled
  else: gvkNone

proc saveBurstState*(dir: string; st: BurstState) =
  let path = burstStatePath(dir)
  createDir(path.parentDir)
  var outcomes = newJArray()
  for o in st.taskOutcomes:
    outcomes.add %*{
      "taskIndex": o.taskIndex,
      "workerId": o.workerId,
      "taskText": o.taskText,
      "verdict": verdictToStrLocal(o.verdict),
      "verdictText": o.verdictText,
      "evidence": o.evidence,
      "mergeTier": o.mergeTier,
      "mergeNote": o.mergeNote,
      "preservedWorkspace": o.preservedWorkspace
    }
  let obj = %*{
    "active": st.active,
    "phase": burstPhaseToStr(st.phase),
    "prompt": st.prompt,
    "expansionRounds": st.expansionRounds,
    "taskOutcomes": outcomes
  }
  writeFile(path, obj.pretty & "\n")

proc loadBurstState*(dir = "."): BurstState =
  let sp = burstStatePath(dir)
  if fileExists(sp):
    try:
      let obj = parseJson(readFile(sp))
      result.active = obj{"active"}.getBool(false)
      result.phase = burstPhaseFromStr(obj{"phase"}.getStr(""))
      result.prompt = obj{"prompt"}.getStr("")
      result.expansionRounds = obj{"expansionRounds"}.getInt(0)
      let outs = obj{"taskOutcomes"}
      if outs != nil and outs.kind == JArray:
        for item in outs:
          result.taskOutcomes.add BurstTaskOutcome(
            taskIndex: item{"taskIndex"}.getInt(-1),
            workerId: item{"workerId"}.getInt(0),
            taskText: item{"taskText"}.getStr(""),
            verdict: verdictFromStrLocal(item{"verdict"}.getStr("")),
            verdictText: item{"verdictText"}.getStr(""),
            evidence: item{"evidence"}.getStr(""),
            mergeTier: item{"mergeTier"}.getStr(""),
            mergeNote: item{"mergeNote"}.getStr(""),
            preservedWorkspace: item{"preservedWorkspace"}.getStr(""))
      return
    except CatchableError:
      discard
  let pp = burstPlanPath(dir)
  if fileExists(pp):
    let doc = parseBurstPlan(readBurstPlan(dir))
    result.active = true
    result.prompt = doc.title
    if pendingBurstTaskIndices(doc).len > 0:
      result.phase = bpRunning
    else:
      result.phase = bpFinalReview

proc retireBurstRun*(dir, targetName: string; summary = ""): bool =
  result = true
  let planPath = burstPlanPath(dir)
  if fileExists(planPath):
    try:
      if summary.strip.len > 0:
        let body = readFile(planPath)
        writeFile(planPath, setBurstPlanSummary(body, summary))
      let dst = dirsettings.storeFileFor(dir, targetName)
      createDir(dst.parentDir)
      moveFile(planPath, dst)
    except OSError, IOError:
      result = false
  let statePath = burstStatePath(dir)
  if fileExists(statePath):
    discard tryRemoveFile(statePath)

proc startBurstRun*(dir, prompt: string; force = false;
                    messages: JsonNode = nil;
                    steps: seq[GoalStepRecord] = @[]):
    tuple[ok: bool, err: string] =
  if prompt.strip.len == 0:
    return (false, "usage: :burst <prompt>")
  if goalActiveIn(messages, steps):
    return (false, "goal mode is already active; harness modes are mutually " &
      "exclusive - abort it first with :goal abort")
  if cyberActive(dir):
    return (false, "cybernetic mode is already active; harness modes are " &
      "mutually exclusive - abort it first with :cyber abort")
  if burstActive(dir) and not force:
    return (false, burstPlanDisplayPath(dir) & " (burst mode) is already " &
      "active; use :burst! to replace it or :burst abort to stop it")
  if burstActive(dir) and force:
    discard retireBurstRun(dir, BurstCancelledName)
  try:
    createDir(dirsettings.storeDirFor(dir))
    saveBurstState(dir, BurstState(
      active: true,
      phase: bpPlanning,
      prompt: prompt.strip,
      expansionRounds: 0))
    (true, "")
  except OSError, IOError:
    (false, getCurrentExceptionMsg())

proc abortBurstRun*(dir: string; summary = ""): tuple[ok: bool, err: string] =
  if not burstActive(dir):
    return (false, "no burst plan active")
  if retireBurstRun(dir, BurstCancelledName, summary):
    (true, "")
  else:
    (false, "could not retire " & burstPlanDisplayPath(dir))

proc recordBurstOutcome*(st: var BurstState; outcome: BurstTaskOutcome) =
  for i in 0 ..< st.taskOutcomes.len:
    if st.taskOutcomes[i].taskIndex == outcome.taskIndex:
      st.taskOutcomes[i] = outcome
      return
  st.taskOutcomes.add outcome

# ---------- harness prompts (tagged burstSent for `⚡` rendering) ----------

const
  BurstPlanLead* = "Burst planning:"
  BurstTaskLead* = "Burst task "
  BurstPlanFbLead* = "Burst plan feedback:"
  BurstTaskFbLead* = "Burst task feedback:"

proc burstPromptMsg*(content: string): JsonNode =
  %*{"role": "user", "agentSent": true, "burstSent": true, "content": content}

proc burstPlanningPrompt*(prompt, planPath: string): JsonNode =
  let content = BurstPlanLead & "\n\n" & prompt.strip &
    "\n\nYou are planning a **single-wave parallel burst run** at `" & planPath & "`.\n" &
    "Inspect the codebase as needed first. Do NOT modify any project source files " &
    "during planning — only write `" & planPath & "`.\n\n" &
    "CRITICAL CONSTRAINT — SINGLE-WAVE PARALLELISM:\n" &
    "Every task you list under `## Tasks` will execute **AT THE EXACT SAME TIME** " &
    "in its own isolated workspace copied from the current codebase, with NO shared " &
    "inter-task learnings and NO ordering between tasks. When each task finishes, its " &
    "changes are merged back into the main tree automatically.\n\n" &
    "FIRST, judge whether this request is genuinely suitable for single-wave parallel " &
    "execution:\n" &
    "- If the work is inherently sequential or tightly coupled (e.g., later steps " &
    "cannot be written or verified without earlier steps' code, or every step edits " &
    "the same core logic sequentially), DO NOT force a broken parallel plan. Instead, " &
    "write `" & planPath & "` with ONLY a `## Rejected` section explaining clearly " &
    "why it does not parallelize cleanly and recommending `:cyber` instead.\n" &
    "- Otherwise, write `" & planPath & "` with these exact two sections:\n" &
    "  1. `## Background` — goals, constraints, relevant architecture, key files, " &
    "explicit shared interface contracts/signatures that parallel tasks must agree on, " &
    "and verification commands.\n" &
    "  2. `## Tasks` — roughly 5–20 concrete, self-contained, independently verifiable " &
    "tasks using `- [ ] <task description>` checkboxes, scoped so each task owns " &
    "disjoint files or clean non-conflicting slices and can run from the starting " &
    "codebase independently.\n\n" &
    "A plan verifier will review `" & planPath & "` when this turn ends."
  burstPromptMsg(content)

proc burstPlanFeedbackPrompt*(planPath, feedback: string): JsonNode =
  let content = BurstPlanFbLead & "\n\n" & feedback.strip &
    "\n\nRevise `" & planPath & "` to address the feedback (keep `## Background` " &
    "and independent parallel `- [ ]` items under `## Tasks`, or write `## Rejected` " &
    "recommending `:cyber` if the work is inherently sequential). Do not modify " &
    "project source files yet."
  burstPromptMsg(content)

proc burstTaskKickoffPrompt*(doc: BurstPlanDoc; taskIdx, workerId: int): JsonNode =
  let total = doc.tasks.len
  let taskText =
    if taskIdx >= 0 and taskIdx < total: doc.tasks[taskIdx].text
    else: ""
  var content = BurstTaskLead & $(taskIdx + 1) & "/" & $total &
    " [worker #" & $workerId & "]: " & taskText & "\n\n"
  content.add "## Background\n\n" & doc.background.strip & "\n\n"
  content.add "## All Parallel Tasks (sibling workers are executing the others concurrently)\n"
  for i, t in doc.tasks:
    let arrow = if i == taskIdx: "-> " else: "   "
    content.add arrow & burstStatusBox(t.status) & " " & $(i + 1) & ". " & t.text & "\n"
  content.add "\nImplement ONLY task " & $(taskIdx + 1) & ": \"" & taskText & "\".\n" &
    "You are running in an isolated copy of the codebase while sibling workers execute " &
    "the other tasks simultaneously; stay strictly scoped to your task's files and " &
    "interfaces to minimize merge conflicts. Verify your work (build/tests as appropriate). " &
    "If blocked by missing external input, access, or a broken premise, state clearly " &
    "what blocks progress and end the turn."
  burstPromptMsg(content)

proc burstTaskFeedbackPrompt*(taskIdx, totalTasks: int;
                              taskText, feedback: string): JsonNode =
  let content = BurstTaskFbLead & " (task " & $(taskIdx + 1) & "/" &
    $totalTasks & ": " & taskText & ")\n\n" & feedback.strip &
    "\n\nAddress the feedback and verify your changes; the task check runs " &
    "again when this turn ends."
  burstPromptMsg(content)

proc burstDisplayText*(content: string): string =
  let c = content.strip
  if c.startsWith(BurstPlanLead):
    let parts = c.split("\n\n")
    if parts.len >= 2: return parts[1].strip
    return c
  if c.startsWith(BurstTaskLead):
    let firstLine = c.splitLines[0].strip
    return "Task " & firstLine[BurstTaskLead.len ..^ 1].strip
  if c.startsWith(BurstPlanFbLead):
    let parts = c.split("\n\n")
    if parts.len >= 2: return parts[1].strip
    return c
  if c.startsWith(BurstTaskFbLead):
    let parts = c.split("\n\n")
    if parts.len >= 2: return parts[1].strip
    return c
  c

# ---------- Phase 2: Parallelizability & Plan Verifier ----------

const BurstPlanVerifierPreamble* = """You are verifying a burst-mode implementation plan before launching ALL tasks simultaneously in parallel in a single wave.
You receive:
- The user's original prompt
- The proposed plan file (`## Background` + `## Tasks` with `- [ ]` items, OR `## Rejected`)
- Tool evidence and any file diff from the planning turn

You have no tools and exactly one reply. Judge concisely (at most 70 words):
1. Parallelizability & suitability: ALL tasks run concurrently from the SAME base snapshot with NO inter-task ordering or shared learnings.
   - If the prompt is too small/trivial, too vague, OR inherently sequential/tightly coupled so single-wave parallel execution would break dependencies or cause severe conflicts (or if the planner wrote `## Rejected` with good reason), end with:
     VERDICT: BLOCKED: <clear reason — explicitly recommend `:cyber` when the work is sequential/coupled>
2. Plan quality: check that the plan is grounded in the codebase, did not prematurely modify project source files, defines clear shared contracts in `## Background`, and breaks the work into concrete, independently verifiable, parallel-safe `- [ ]` tasks.
   - If improvements are needed, end with: VERDICT: FEEDBACK: <specific improvements needed>
   - If the plan is ready for parallel execution, end with: VERDICT: SATISFIED"""

proc buildBurstPlanVerifierPrompt*(userPrompt, planPath, planBody,
                                   evidence, sessionDiff: string): string =
  result = "Original user prompt:\n\n" & userPrompt.strip &
    "\n\nProposed burst plan file (" & planPath & "):\n\n" & planBody.strip &
    "\n\nPlanning turn tool evidence (agent prose excluded):\n\n" &
    (if evidence.strip.len > 0: evidence.strip else: "(no tool calls)")
  if sessionDiff.strip.len > 0:
    result.add "\n\nWorkspace changes during planning (project files should " &
      "not be modified during planning):\n\n" & sessionDiff.strip
  result.add "\n\nJudge parallelizability and plan quality, and end with the verdict line."

proc runBurstPlanVerify*(p: Profile; userPrompt, planPath, planBody,
                         evidence, sessionDiff: string): GoalCheckResult =
  let vp = verifierProfileFor(p)
  let prompt = buildBurstPlanVerifierPrompt(userPrompt, planPath, planBody,
                                            evidence, sessionDiff)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, BurstPlanVerifierPreamble, prompt)
    else: runVerifierSideCall(vp, BurstPlanVerifierPreamble, prompt, usage)
  if not ok:
    return GoalCheckResult(ok: false, err: err)
  let v = parseVerdict(text, allowAbort = false)
  let prose =
    if v.kind == gvkBlocked: "Burst plan rejected: " & v.feedback
    else: stripVerdictLine(text)
  let empty = v.kind == gvkNone and prose.strip.len == 0
  if not empty:
    emitGoalStep(prose, v.kind)
  GoalCheckResult(ok: true, verdict: v, prose: prose, usage: usage,
                  emptyReply: empty)

# ---------- Phase 3: Task Verifier ----------

const BurstTaskVerifierPreamble* =
  VerifierBase & "\n\n" & BlockedClause & "\n\n" & CyberAbortClause

proc buildBurstTaskGoalText*(doc: BurstPlanDoc; taskIdx: int): string =
  let total = doc.tasks.len
  let taskText =
    if taskIdx >= 0 and taskIdx < total: doc.tasks[taskIdx].text
    else: ""
  result = "Burst parallel task " & $(taskIdx + 1) & " of " & $total & ":\n" &
    taskText
  if doc.background.strip.len > 0:
    result.add "\n\nPlan background (for context):\n" &
      utf8ByteCut(doc.background.strip, 2000)

proc runBurstTaskVerify*(p: Profile; doc: BurstPlanDoc; taskIdx: int;
                         evidence, sessionDiff: string): GoalCheckResult =
  let vp = verifierProfileFor(p)
  let goalText = buildBurstTaskGoalText(doc, taskIdx)
  let prompt = verifierPrompt(goalText, evidence, sourceFile = "",
                              planFeed = "", sessionDiff = sessionDiff)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, BurstTaskVerifierPreamble, prompt)
    else: runVerifierSideCall(vp, BurstTaskVerifierPreamble, prompt, usage)
  if not ok:
    return GoalCheckResult(ok: false, err: err)
  let v = parseVerdict(text, allowAbort = true)
  let prose =
    case v.kind
    of gvkAbort: "Burst run aborted: " & v.feedback
    of gvkBlocked: "Task blocked: " & v.feedback
    else: stripVerdictLine(text)
  let empty = v.kind == gvkNone and prose.strip.len == 0
  if not empty:
    emitGoalStep(prose, v.kind)
  GoalCheckResult(ok: true, verdict: v, prose: prose, usage: usage,
                  emptyReply: empty)

# ---------- Phase 4: Final Plan Verifier ----------

const BurstFinalSatisfiedPreamble* = """You are the final plan verifier for a completed parallel burst run.
You observe the original prompt, the plan file, and the VERIFIER + MERGE OUTPUT OF EVERY TASK.
You have no tools and exactly one reply.

Determine whether the plan and original prompt were adequately addressed and cleanly integrated:
- If meaningful gaps remain, cross-task integration/wiring is needed, or follow-up verification/fixup work is needed (and additional tasks are allowed), explain briefly and end with:
  VERDICT: ADD_TASKS:
  - [ ] <concrete follow-up task 1>
- Otherwise, write a concise summary of what was accomplished, verified, and merged, and end with:
  VERDICT: SATISFIED"""

const BurstFinalBlockedPreamble* = """You are the final plan verifier for a parallel burst run where one or more tasks were BLOCKED or failed to merge.
You observe the original prompt, the plan file, and the VERIFIER + MERGE OUTPUT OF EVERY TASK.
You have no tools and exactly one reply.

Do NOT add follow-up tasks. Write a clear, concise final summary covering what was completed and merged, which task(s) were blocked or failed to merge (including any preserved workspace path), and what the user should address next.
End with exactly one line:
VERDICT: BLOCKED: <brief one-line summary of the blocker(s)>"""

proc buildBurstFinalVerifierPrompt*(st: BurstState; planBody: string;
                                    hasBlocked, canAddTasks: bool): string =
  result = "Original user prompt:\n\n" & st.prompt.strip &
    "\n\nFinal burst plan file:\n\n" & utf8ByteCut(planBody.strip, 8000) &
    "\n\nParallel task verifier & merge outputs (" & $st.taskOutcomes.len & " tasks):\n"
  let perTaskEvCap =
    if st.taskOutcomes.len > 0:
      max(400, BurstFinalEvidenceBudgetBytes div st.taskOutcomes.len)
    else: BurstFinalEvidenceBudgetBytes
  for o in st.taskOutcomes:
    let status = if o.verdict == gvkBlocked or o.mergeTier == "failed": "BLOCKED"
                 else: "SATISFIED"
    result.add "\n### Task " & $(o.taskIndex + 1) & " [worker #" & $o.workerId &
      ", " & status & ", merge=" & (if o.mergeTier.len > 0: o.mergeTier else: "n/a") &
      "]: " & o.taskText & "\n"
    if o.verdictText.strip.len > 0:
      result.add "Task verifier verdict: " & o.verdictText.strip & "\n"
    if o.mergeNote.strip.len > 0:
      result.add "Merge outcome: " & o.mergeNote.strip & "\n"
    if o.preservedWorkspace.len > 0:
      result.add "Preserved workspace: " & o.preservedWorkspace & "\n"
    let ev = o.evidence.strip
    if ev.len > 0:
      let clipped =
        if ev.len > perTaskEvCap:
          utf8ByteCut(ev, perTaskEvCap) & "\n(evidence truncated for final review)"
        else: ev
      result.add "Last evidence presented to task verifier:\n" & clipped & "\n"
  if hasBlocked:
    result.add "\nOne or more tasks were BLOCKED or failed to merge. Summarize and end with VERDICT: BLOCKED: <summary>."
  elif not canAddTasks:
    result.add "\nFollow-up expansion limit reached (" &
      $st.expansionRounds & "/" & $MaxBurstExpansionRounds &
      "). Do not add more tasks; write the final summary and end with VERDICT: SATISFIED."
  else:
    result.add "\nExpansion round " & $st.expansionRounds & "/" &
      $MaxBurstExpansionRounds &
      ". Either add follow-up tasks via VERDICT: ADD_TASKS: or write the final summary and end with VERDICT: SATISFIED."

proc runBurstFinalVerify*(p: Profile; st: BurstState; planBody: string;
                          hasBlocked: bool): FinalPlanCheckResult =
  let vp = verifierProfileFor(p)
  let canAdd = (not hasBlocked) and (st.expansionRounds < MaxBurstExpansionRounds)
  let preamble =
    if hasBlocked: BurstFinalBlockedPreamble
    else: BurstFinalSatisfiedPreamble
  let prompt = buildBurstFinalVerifierPrompt(st, planBody, hasBlocked, canAdd)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, preamble, prompt)
    else: runVerifierSideCall(vp, preamble, prompt, usage)
  if not ok:
    return FinalPlanCheckResult(ok: false, err: err)
  let verdict = parseFinalPlanVerdict(text, hasBlocked, canAdd)
  let empty = verdict.kind == fpvNone and verdict.summary.strip.len == 0
  if not empty:
    let stepVerdict =
      case verdict.kind
      of fpvSatisfied: gvkSatisfied
      of fpvBlocked: gvkBlocked
      of fpvAddTasks: gvkFeedback
      of fpvNone: gvkNone
    let shown =
      if verdict.summary.strip.len > 0: verdict.summary.strip
      elif verdict.kind == fpvAddTasks:
        "Adding " & $verdict.addedTasks.len & " follow-up task(s)"
      elif verdict.kind == fpvBlocked: "Burst run blocked"
      else: "Burst run satisfied"
    emitGoalStep(shown, stepVerdict)
  FinalPlanCheckResult(ok: true, verdict: verdict, usage: usage,
                       emptyReply: empty)
