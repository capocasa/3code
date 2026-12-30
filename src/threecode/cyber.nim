## Cybernetic mode: harness-orchestrated multi-task autonomous execution.
##
## Cybernetic mode replaces context compaction with deliberate, per-task
## context isolation backed by a structured plan file (`<store>/cyber`, via
## `dirsettings.storeFileFor` so out-of-tree `.3code` stores work seamlessly):
##
##   1. Planning (`cpPlanning`): the harness prompts the model to inspect the
##      codebase and author `<store>/cyber` with 3 sections: freeform
##      `## Background`, an ordered `## Tasks` list (~10-20 tasks), and an
##      empty `## Implementation Learnings` section. The harness-managed
##      `<store>/cyber-state.json` sidecar is internal state that advances
##      as the run progresses, so plans must never assert on it.
##   2. Plan verification: a side-call verifier checks the plan, returning
##      `SATISFIED`, `FEEDBACK` (sent back for revision), or `BLOCKED`
##      (unsuitable/too small/too vague -> abort and return to prompt).
##      On acceptance, context is cleared in-session.
##   3. Task loop (`cpTask` -> `cpUpdating` -> context clear):
##      - Harness picks the next pending (`- [ ]`) task in order.
##      - Task executes and verifies using the same goal-mode machinery,
##        except output uses the `◈` cybernetic marker and the task verifier
##        may also return `ABORT` (ends the entire cybernetic run).
##      - Once the task is `SATISFIED` (`- [x]`) or `BLOCKED` (`- [!]`), a
##        tool-using updater prompt runs in the task's context to consolidate
##        learnings into `## Implementation Learnings` (and clarify
##        `## Background` where discoveries warrant it) while the harness
##        protects `## Tasks`. Then context is cleared in-session.
##   4. Final plan verification (`cpFinalReview`): once all tasks are complete
##      or blocked, a plan verifier inspects each task's last verifier evidence
##      and verdict text. If any task is blocked, it concludes `BLOCKED` with a
##      summary (no follow-up tasks). Otherwise it may add follow-up tasks
##      (looping back to step 3) or conclude `SATISFIED` with a summary added
##      to `<store>/cyber` and presented to the user.

import std/[json, options, os, sequtils, strutils]
import types, util, dirsettings, goal

const
  MaxCyberExpansionRounds* = 3
    ## Safety cap on how many times Phase 4's final plan verifier may append
    ## additional follow-up tasks before concluding.
  FinalEvidenceBudgetBytes* = 28000
    ## Total byte ceiling for per-task tool evidence digests passed to the
    ## Phase 4 final plan verifier (task titles and verdict texts are always
    ## preserved in full).

type
  CyberPhase* = enum
    cpInactive
    cpPlanning     ## Phase 1 & 2: planning + plan verification
    cpTask         ## Phase 3a: implementing & verifying currentTaskIndex
    cpUpdating     ## Phase 3b: updater editing learnings/background before clear
    cpFinalReview  ## Phase 4: final plan verifier observing task verifier outputs

  CyberTaskStatus* = enum
    ctsPending     ## `- [ ]`
    ctsDone        ## `- [x]`
    ctsBlocked     ## `- [!]`

  CyberTask* = object
    text*: string
    status*: CyberTaskStatus

  CyberPlanDoc* = object
    valid*: bool
    err*: string
    title*: string
    background*: string
    tasks*: seq[CyberTask]
    learnings*: string
    summary*: string
    hasBackground*: bool
    hasTasksSection*: bool
    hasLearnings*: bool
    hasSummary*: bool

  CyberTaskOutcome* = object
    ## Persisted verifier output of one completed or blocked task, fed to
    ## Phase 4's final plan verifier.
    taskIndex*: int
    taskText*: string
    verdict*: GoalVerdictKind   ## gvkSatisfied or gvkBlocked
    verdictText*: string        ## task verifier's prose verdict
    evidence*: string           ## last evidence presented to the task verifier

  CyberState* = object
    active*: bool
    phase*: CyberPhase
    prompt*: string
    currentTaskIndex*: int
    expansionRounds*: int
    taskOutcomes*: seq[CyberTaskOutcome]
    canonicalTasks*: seq[CyberTask]

  FinalPlanVerdictKind* = enum
    fpvNone
    fpvSatisfied
    fpvBlocked
    fpvAddTasks

  FinalPlanVerdict* = object
    kind*: FinalPlanVerdictKind
    summary*: string
    addedTasks*: seq[string]

  FinalPlanCheckResult* = object
    ok*: bool
    err*: string
    verdict*: FinalPlanVerdict
    usage*: Usage
    emptyReply*: bool

# ---------- paths & active state ----------

proc cyberPlanPath*(dir = "."): string =
  ## Resolved path to `<store>/cyber` (in-tree `.3code/cyber` or out-of-tree
  ## under `~/.config/3code/dirs/<mangled>/cyber`).
  dirsettings.storeFileFor(dir, CyberFileName)

proc cyberStatePath*(dir = "."): string =
  ## Resolved path to the harness-managed state sidecar `<store>/cyber-state.json`.
  dirsettings.storeFileFor(dir, CyberStateFileName)

proc cyberPlanDisplayPath*(dir = "."): string =
  ## Path string shown to the model and user: `.3code/cyber` when in-tree,
  ## or the full resolved path when `dirconfig = "user"` places the store
  ## out-of-tree (so tool calls target the exact writable path).
  if dirsettings.dirConfigLocation == "user":
    cyberPlanPath(dir)
  else:
    StoreDirName / CyberFileName

proc cyberActive*(dir = "."): bool =
  ## True whenever a cybernetic run is live (either state sidecar or plan
  ## file exists in `dir`'s store).
  fileExists(cyberStatePath(dir)) or fileExists(cyberPlanPath(dir))

proc readCyberPlan*(dir = "."): string =
  try: readFile(cyberPlanPath(dir))
  except CatchableError: ""

# ---------- plan markdown parsing & rendering ----------

type PlanSection = enum
  psNone, psBackground, psTasks, psLearnings, psSummary

proc matchSectionHeading(l: string): PlanSection =
  ## Recognize a level-2+ markdown heading naming one of the cybernetic plan
  ## sections (case-insensitive). Level-3+ subheadings inside Background or
  ## Implementation Learnings stay part of the current section unless they
  ## explicitly name another top section.
  let s = l.strip
  if not s.startsWith("##"): return psNone
  let hashes = s.len - s.strip(leading = true, trailing = false, {'#'}).len
  let title = s.strip(true, true, {'#'}).strip.toLowerAscii
  if hashes == 2:
    case title
    of "background", "background information", "context": psBackground
    of "tasks", "task list": psTasks
    of "implementation learnings", "implementation notes", "learnings": psLearnings
    of "summary": psSummary
    else: psNone
  else:
    psNone

proc parseCyberTaskLine*(l: string): Option[CyberTask] =
  ## Parse a markdown task bullet: `- [ ]`, `- [x]`/`- [X]`, or `- [!]`.
  var s = l.strip(leading = true)
  if s.len == 0 or s[0] notin {'-', '*', '+'}: return
  s = s[1 ..^ 1].strip(leading = true)
  if s.len < 3 or s[0] != '[' or s[2] != ']': return
  let status =
    case s[1]
    of ' ': ctsPending
    of 'x', 'X': ctsDone
    of '!': ctsBlocked
    else: return
  let text = s[3 ..^ 1].strip
  if text.len == 0: return
  some CyberTask(text: text, status: status)

proc statusBox*(s: CyberTaskStatus): string =
  case s
  of ctsPending: "[ ]"
  of ctsDone: "[x]"
  of ctsBlocked: "[!]"

proc parseCyberPlan*(body: string): CyberPlanDoc =
  ## Parse `<store>/cyber` into its structured components:
  ## `## Background`, `## Tasks`, `## Implementation Learnings`, and optional
  ## `## Summary`.
  result.title = "Cybernetic Plan"
  var sec = psNone
  var bgLines: seq[string] = @[]
  var learnLines: seq[string] = @[]
  var sumLines: seq[string] = @[]
  for raw in body.splitLines:
    let trimmed = raw.strip
    if sec == psNone and trimmed.startsWith("# ") and not trimmed.startsWith("##"):
      let t = trimmed[2 ..^ 1].strip
      if t.len > 0: result.title = t
      continue
    let nextSec = matchSectionHeading(raw)
    if nextSec != psNone:
      sec = nextSec
      case sec
      of psBackground: result.hasBackground = true
      of psTasks: result.hasTasksSection = true
      of psLearnings: result.hasLearnings = true
      of psSummary: result.hasSummary = true
      of psNone: discard
      continue
    case sec
    of psBackground: bgLines.add raw
    of psTasks:
      let t = parseCyberTaskLine(raw)
      if t.isSome: result.tasks.add t.get
    of psLearnings: learnLines.add raw
    of psSummary: sumLines.add raw
    of psNone: discard
  result.background = bgLines.join("\n").strip
  result.learnings = learnLines.join("\n").strip
  result.summary = sumLines.join("\n").strip
  if not result.hasBackground or result.background.len == 0:
    result.err = "plan needs a non-empty ## Background section"
  elif not result.hasTasksSection or result.tasks.len == 0:
    result.err = "plan needs a ## Tasks section with `- [ ] <task>` items"
  elif not result.hasLearnings:
    result.err = "plan needs an ## Implementation Learnings section (intentionally empty placeholder for implementors)"
  else:
    result.valid = true

proc validateCyberPlan*(body: string; requirePending = false): string =
  let doc = parseCyberPlan(body)
  if not doc.valid: return doc.err
  if requirePending and not doc.tasks.anyIt(it.status == ctsPending):
    return "plan needs at least one pending `- [ ]` task under ## Tasks"
  ""

proc renderCyberPlan*(doc: CyberPlanDoc): string =
  let title = if doc.title.strip.len > 0: doc.title.strip else: "Cybernetic Plan"
  result = "# " & title & "\n\n## Background\n\n"
  if doc.background.strip.len > 0:
    result.add doc.background.strip & "\n"
  result.add "\n## Tasks\n\n"
  for t in doc.tasks:
    result.add "- " & statusBox(t.status) & " " & t.text & "\n"
  result.add "\n## Implementation Learnings\n"
  if doc.learnings.strip.len > 0:
    result.add "\n" & doc.learnings.strip & "\n"
  if doc.hasSummary or doc.summary.strip.len > 0:
    result.add "\n## Summary\n\n" & doc.summary.strip & "\n"

proc nextPendingTaskIndex*(doc: CyberPlanDoc): int =
  for i, t in doc.tasks:
    if t.status == ctsPending: return i
  -1

proc hasBlockedTasks*(doc: CyberPlanDoc;
                      outcomes: seq[CyberTaskOutcome] = @[]): bool =
  for t in doc.tasks:
    if t.status == ctsBlocked: return true
  for o in outcomes:
    if o.verdict == gvkBlocked: return true
  false

proc blockedTaskCount*(doc: CyberPlanDoc): int =
  for t in doc.tasks:
    if t.status == ctsBlocked: inc result

proc cyberCountsLine*(doc: CyberPlanDoc): string =
  if doc.tasks.len == 0: return ""
  let done = doc.tasks.countIt(it.status == ctsDone)
  let blocked = doc.tasks.countIt(it.status == ctsBlocked)
  result = $doc.tasks.len & " task" & (if doc.tasks.len != 1: "s" else: "") &
    ", " & $done & " done"
  if blocked > 0: result.add ", " & $blocked & " blocked"

proc setTaskStatus*(body: string; taskIdx: int; status: CyberTaskStatus): string =
  ## Update task `taskIdx`'s status in `## Tasks` and re-render cleanly.
  var doc = parseCyberPlan(body)
  if taskIdx >= 0 and taskIdx < doc.tasks.len:
    doc.tasks[taskIdx].status = status
  renderCyberPlan(doc)

proc restoreCanonicalTasks*(body: string; canonical: seq[CyberTask]): string =
  ## Protect `## Tasks` across the tool-using updater step: preserve the
  ## model's updated `## Background` and `## Implementation Learnings`, while
  ## guaranteeing the task list and statuses remain harness-authoritative.
  if canonical.len == 0: return body
  var doc = parseCyberPlan(body)
  if doc.tasks == canonical and doc.valid:
    return body
  doc.tasks = canonical
  doc.hasTasksSection = true
  doc.hasLearnings = true
  doc.hasBackground = true
  renderCyberPlan(doc)

proc appendCyberTasks*(body: string; newTasks: seq[string]): string =
  var doc = parseCyberPlan(body)
  for t in newTasks:
    let clean = t.strip
    if clean.len > 0:
      doc.tasks.add CyberTask(text: clean, status: ctsPending)
  doc.hasTasksSection = true
  renderCyberPlan(doc)

proc setPlanSummary*(body: string; summary: string): string =
  var doc = parseCyberPlan(body)
  doc.summary = summary.strip
  doc.hasSummary = true
  renderCyberPlan(doc)

# ---------- harness state sidecar persistence ----------

proc phaseToStr(p: CyberPhase): string =
  case p
  of cpInactive: "inactive"
  of cpPlanning: "planning"
  of cpTask: "task"
  of cpUpdating: "updating"
  of cpFinalReview: "final_review"

proc phaseFromStr(s: string): CyberPhase =
  case s
  of "planning": cpPlanning
  of "task": cpTask
  of "updating": cpUpdating
  of "final_review": cpFinalReview
  else: cpInactive

proc taskStatusToStr(s: CyberTaskStatus): string =
  case s
  of ctsPending: "pending"
  of ctsDone: "done"
  of ctsBlocked: "blocked"

proc taskStatusFromStr(s: string): CyberTaskStatus =
  case s
  of "done": ctsDone
  of "blocked": ctsBlocked
  else: ctsPending

proc verdictToStr(v: GoalVerdictKind): string =
  case v
  of gvkSatisfied: "satisfied"
  of gvkBlocked: "blocked"
  of gvkAbort: "abort"
  of gvkFeedback: "feedback"
  of gvkCancelled: "cancelled"
  of gvkNone: "none"

proc verdictFromStr(s: string): GoalVerdictKind =
  case s
  of "satisfied": gvkSatisfied
  of "blocked": gvkBlocked
  of "abort": gvkAbort
  of "feedback": gvkFeedback
  of "cancelled": gvkCancelled
  else: gvkNone

proc saveCyberState*(dir: string; st: CyberState) =
  let path = cyberStatePath(dir)
  createDir(path.parentDir)
  var outcomes = newJArray()
  for o in st.taskOutcomes:
    outcomes.add %*{
      "taskIndex": o.taskIndex,
      "taskText": o.taskText,
      "verdict": verdictToStr(o.verdict),
      "verdictText": o.verdictText,
      "evidence": o.evidence
    }
  var canon = newJArray()
  for t in st.canonicalTasks:
    canon.add %*{"text": t.text, "status": taskStatusToStr(t.status)}
  let obj = %*{
    "active": st.active,
    "phase": phaseToStr(st.phase),
    "prompt": st.prompt,
    "currentTaskIndex": st.currentTaskIndex,
    "expansionRounds": st.expansionRounds,
    "taskOutcomes": outcomes,
    "canonicalTasks": canon
  }
  writeFile(path, obj.pretty & "\n")

proc loadCyberState*(dir = "."): CyberState =
  let sp = cyberStatePath(dir)
  if fileExists(sp):
    try:
      let obj = parseJson(readFile(sp))
      result.active = obj{"active"}.getBool(false)
      result.phase = phaseFromStr(obj{"phase"}.getStr(""))
      result.prompt = obj{"prompt"}.getStr("")
      result.currentTaskIndex = obj{"currentTaskIndex"}.getInt(-1)
      result.expansionRounds = obj{"expansionRounds"}.getInt(0)
      let outs = obj{"taskOutcomes"}
      if outs != nil and outs.kind == JArray:
        for item in outs:
          result.taskOutcomes.add CyberTaskOutcome(
            taskIndex: item{"taskIndex"}.getInt(-1),
            taskText: item{"taskText"}.getStr(""),
            verdict: verdictFromStr(item{"verdict"}.getStr("")),
            verdictText: item{"verdictText"}.getStr(""),
            evidence: item{"evidence"}.getStr(""))
      let canon = obj{"canonicalTasks"}
      if canon != nil and canon.kind == JArray:
        for item in canon:
          result.canonicalTasks.add CyberTask(
            text: item{"text"}.getStr(""),
            status: taskStatusFromStr(item{"status"}.getStr("")))
      return
    except CatchableError:
      discard
  # Fallback: `<store>/cyber` exists on disk without a sidecar (e.g. hand-authored
  # or edited plan). Synthesize a live task-phase state at the first pending task.
  let pp = cyberPlanPath(dir)
  if fileExists(pp):
    let doc = parseCyberPlan(readCyberPlan(dir))
    let nextIdx = nextPendingTaskIndex(doc)
    result.active = true
    result.prompt = doc.title
    if nextIdx >= 0:
      result.phase = cpTask
      result.currentTaskIndex = nextIdx
    else:
      result.phase = cpFinalReview
      result.currentTaskIndex = -1

proc retireCyberRun*(dir, targetName: string; summary = ""): bool =
  ## Retire the active cybernetic run: optionally append `## Summary` to
  ## `<store>/cyber`, rename `<store>/cyber` to `<store>/<targetName>`, and
  ## delete `<store>/cyber-state.json`.
  result = true
  let planPath = cyberPlanPath(dir)
  if fileExists(planPath):
    try:
      if summary.strip.len > 0:
        let body = readFile(planPath)
        writeFile(planPath, setPlanSummary(body, summary))
      let dst = dirsettings.storeFileFor(dir, targetName)
      createDir(dst.parentDir)
      moveFile(planPath, dst)
    except OSError, IOError:
      result = false
  let statePath = cyberStatePath(dir)
  if fileExists(statePath):
    discard tryRemoveFile(statePath)

proc startCyberRun*(dir, prompt: string; force = false;
                    messages: JsonNode = nil;
                    steps: seq[GoalStepRecord] = @[]): tuple[ok: bool, err: string] =
  ## Validate mutual exclusion and initialize `<store>/cyber-state.json` in
  ## `cpPlanning`. Also ensures the store directory exists so sandboxed tools
  ## can write `<store>/cyber` immediately.
  if prompt.strip.len == 0:
    return (false, "usage: :cyber <prompt>")
  if goalActiveIn(messages, steps):
    return (false, "goal mode is already active; harness modes are mutually " &
      "exclusive - abort it first with :goal abort")
  if cyberActive(dir) and not force:
    return (false, cyberPlanDisplayPath(dir) & " (cybernetic mode) is already " &
      "active; use :cyber! to replace it or :cyber abort to stop it")
  if cyberActive(dir) and force:
    discard retireCyberRun(dir, CyberCancelledName)
  try:
    createDir(dirsettings.storeDirFor(dir))
    saveCyberState(dir, CyberState(
      active: true,
      phase: cpPlanning,
      prompt: prompt.strip,
      currentTaskIndex: -1,
      expansionRounds: 0))
    (true, "")
  except OSError, IOError:
    (false, getCurrentExceptionMsg())

proc abortCyberRun*(dir: string; summary = ""): tuple[ok: bool, err: string] =
  if not cyberActive(dir):
    return (false, "no cybernetic plan active")
  if retireCyberRun(dir, CyberCancelledName, summary):
    (true, "")
  else:
    (false, "could not retire " & cyberPlanDisplayPath(dir))

proc recordTaskOutcome*(st: var CyberState; outcome: CyberTaskOutcome) =
  for i in 0 ..< st.taskOutcomes.len:
    if st.taskOutcomes[i].taskIndex == outcome.taskIndex:
      st.taskOutcomes[i] = outcome
      return
  st.taskOutcomes.add outcome

# ---------- harness prompts (all tagged cyberSent for `◈` rendering) ----------

const
  CyberPlanLead* = "Cybernetic planning:"
  CyberTaskLead* = "Cybernetic task "
  CyberUpdateLead* = "Cybernetic learnings update:"
  CyberPlanFbLead* = "Cybernetic plan feedback:"
  CyberTaskFbLead* = "Cybernetic task feedback:"
  CyberAddTasksLead* = "Cybernetic follow-up tasks added:"

proc cyberPromptMsg*(content: string): JsonNode =
  %*{"role": "user", "agentSent": true, "cyberSent": true, "content": content}

proc cyberPlanningPrompt*(prompt, planPath: string): JsonNode =
  let content = CyberPlanLead & "\n\n" & prompt.strip &
    "\n\nWrite the implementation plan file at `" & planPath & "`.\n\n" &
    "This prompt is the complete specification for the plan format and " &
    "review criteria — do NOT search for cybernetic-mode docs, skills, " &
    "templates, or harness source code. Inspect only the project files " &
    "relevant to the request above so the plan is grounded in actual files, " &
    "symbols, and build/test commands. Do NOT modify any project source " &
    "files during planning and do NOT call `update_plan` — only write `" &
    planPath & "`.\n\n" &
    "The harness-managed state sidecar `cyber-state.json` beside the plan " &
    "file is internal to the harness: its `phase` and `currentTaskIndex` " &
    "advance when the plan is accepted and between tasks. Do not read it " &
    "and do not write tasks that assert on it, on plan-file checkboxes, " &
    "or on any other harness-internal state — every task must verify " &
    "concrete project work.\n\n" &
    "Use this exact markdown structure:\n\n" &
    "```markdown\n" &
    "# <Short plan title>\n\n" &
    "## Background\n\n" &
    "<Goals, constraints, relevant architecture, key files/symbols, and " &
    "build/test commands. Subheadings (###) are allowed.>\n\n" &
    "## Tasks\n\n" &
    "- [ ] <Concrete, self-contained, verifiable single-line task 1>\n" &
    "- [ ] <Concrete, self-contained, verifiable single-line task 2>\n\n" &
    "## Implementation Learnings\n" &
    "```\n\n" &
    "Format and execution rules:\n" &
    "- Keep the exact three `##` headings: `## Background`, `## Tasks`, " &
    "and `## Implementation Learnings`.\n" &
    "- Under `## Tasks`, write an ordered list of roughly 10-20 tasks (or " &
    "an appropriate count for the scope). Each task MUST be a single " &
    "`- [ ] <description>` line — no sub-bullets or continuation lines " &
    "(the parser only reads `- [ ]` lines).\n" &
    "- Each task runs in its own fresh context window receiving " &
    "`## Background`, `## Implementation Learnings`, and the task list, " &
    "so make `## Background` and every task self-contained with concrete " &
    "paths, symbols, and checks.\n" &
    "- Leave `## Implementation Learnings` intentionally empty for now; it " &
    "is a placeholder that implementors fill in as each task completes.\n\n" &
    "When this turn ends, a plan verifier checks `" & planPath & "` for: " &
    "request suitability, exact format with an intentionally empty " &
    "`## Implementation Learnings` placeholder, no project source edits, and grounded, " &
    "well-ordered, independently verifiable tasks."
  cyberPromptMsg(content)

proc cyberPlanFeedbackPrompt*(planPath, feedback: string): JsonNode =
  let content = CyberPlanFbLead & "\n\n" & feedback.strip &
    "\n\nRevise `" & planPath & "` to address the feedback. Keep the exact " &
    "three sections (`## Background`, `## Tasks` with single-line `- [ ]` " &
    "items, and an intentionally empty `## Implementation Learnings` " &
    "placeholder). Do not search for " &
    "harness/verifier internals and do not modify project source files yet. " &
    "Tasks must verify concrete project work, never the harness-managed " &
    "`cyber-state.json` sidecar or other harness-internal state that " &
    "changes during the run."
  cyberPromptMsg(content)

proc cyberTaskKickoffPrompt*(doc: CyberPlanDoc; taskIdx: int;
                             planPath: string): JsonNode =
  let total = doc.tasks.len
  let taskText =
    if taskIdx >= 0 and taskIdx < total: doc.tasks[taskIdx].text
    else: ""
  var content = CyberTaskLead & $(taskIdx + 1) & "/" & $total & ": " & taskText & "\n\n"
  content.add "## Background\n\n" & doc.background.strip & "\n\n"
  if doc.learnings.strip.len > 0:
    content.add "## Implementation Learnings\n\n" & doc.learnings.strip & "\n\n"
  content.add "## Plan Progress (" & cyberCountsLine(doc) & ")\n"
  for i, t in doc.tasks:
    let arrow = if i == taskIdx: "-> " else: "   "
    content.add arrow & statusBox(t.status) & " " & $(i + 1) & ". " & t.text & "\n"
  content.add "\nImplement ONLY task " & $(taskIdx + 1) & ": \"" & taskText &
    "\".\nVerify your work (build/tests as appropriate). Do NOT edit `" &
    planPath & "` during task implementation — the harness updates task " &
    "status and runs a dedicated learnings update after verification. " &
    "The harness-managed `cyber-state.json` sidecar beside the plan is " &
    "internal state — never edit it, and if a task's premise depends on " &
    "it, treat that premise as stale. " &
    "If blocked by missing external input, access, or a broken premise, " &
    "state clearly what blocks progress and end the turn."
  cyberPromptMsg(content)

proc cyberTaskFeedbackPrompt*(taskIdx, totalTasks: int;
                              taskText, feedback: string): JsonNode =
  let content = CyberTaskFbLead & " (task " & $(taskIdx + 1) & "/" &
    $totalTasks & ": " & taskText & ")\n\n" & feedback.strip &
    "\n\nAddress the feedback and verify your changes; the task check runs " &
    "again when this turn ends."
  cyberPromptMsg(content)

proc cyberUpdaterPrompt*(planPath: string; taskIdx, totalTasks: int;
                         taskText: string; verdict: GoalVerdictKind;
                         verdictText: string): JsonNode =
  let outcomeWord = if verdict == gvkBlocked: "BLOCKED" else: "COMPLETE"
  var content = CyberUpdateLead & " task " & $(taskIdx + 1) & "/" &
    $totalTasks & " (" & outcomeWord & "): " & taskText & "\n\n"
  if verdictText.strip.len > 0:
    content.add "Verifier note: " & verdictText.strip & "\n\n"
  content.add "Before this task's context is cleared, edit `" & planPath &
    "` to update `## Implementation Learnings` with important discoveries " &
    "from implementing this task (key interfaces, gotchas, conventions, " &
    "test commands, changed assumptions, or why it was blocked).\n" &
    "EDIT and CONSOLIDATE `## Implementation Learnings` — do not blindly " &
    "append a chronological diary; prune superseded or trivial details so " &
    "the learnings remain concise and directly useful for upcoming tasks.\n" &
    "You may also clarify or update `## Background` ONLY where actual " &
    "discoveries warrant alteration or clarification.\n" &
    "Do NOT modify `## Tasks` and do NOT modify any project source files."
  cyberPromptMsg(content)

proc cyberDisplayText*(content: string): string =
  ## Scrollback body for a `◈` cybernetic harness prompt (shared by live
  ## commit and `.3log` replay so both render identically).
  ## Planning kickoffs show `<user prompt>`; task kickoffs show
  ## `Task N/M: <task>` (without dumping the entire plan file into scrollback
  ## on every task); feedback and updater prompts show their concise message.
  let c = content.strip
  if c.startsWith(CyberPlanLead):
    let parts = c.split("\n\n")
    if parts.len >= 2:
      return parts[1].strip
    return c
  if c.startsWith(CyberTaskLead):
    let firstLine = c.splitLines[0].strip
    return "Task " & firstLine[CyberTaskLead.len ..^ 1].strip
  if c.startsWith(CyberPlanFbLead):
    let parts = c.split("\n\n")
    if parts.len >= 2: return parts[1].strip
    return c
  if c.startsWith(CyberTaskFbLead):
    let parts = c.split("\n\n")
    if parts.len >= 2: return parts[1].strip
    return c
  if c.startsWith(CyberUpdateLead):
    let firstLine = c.splitLines[0].strip
    return "Update learnings — " & firstLine[CyberUpdateLead.len ..^ 1].strip
  c

# ---------- Phase 2: Plan Verifier ----------

const PlanVerifierPreamble* = """You are verifying a cybernetic implementation plan before a lengthy autonomous coding session begins.
You receive:
- The user's original prompt
- The proposed plan file (must contain ## Background, ## Tasks with concrete `- [ ]` items, and an intentionally empty ## Implementation Learnings section reserved for implementors to fill in during execution)
- Tool evidence and any file diff from the planning turn

You have no tools and exactly one reply. Judge concisely (at most 60 words):
1. Suitability: if the prompt is too small/trivial for a multi-task autonomous session, too vague/unspecific to break into verifiable tasks without user input, or otherwise unsuitable, end with:
   VERDICT: BLOCKED: <clear reason why it is unsuitable>
2. Plan quality: check that the plan is grounded in the codebase, did not prematurely modify project source files, has a solid ## Background, has a well-ordered ~10-20 task list (or an appropriate count for the scope) of concrete, independently verifiable tasks, and includes the ## Implementation Learnings heading. Every task must verify concrete project work: if any task asserts on harness-internal or harness-mutated state (such as the live `cyber-state.json` sidecar's `phase`/`currentTaskIndex`, or the plan file's own checkboxes), that task cannot stay true across the run and must be flagged as FEEDBACK. That section is intentionally empty at planning time — it is a placeholder to be filled in by implementors as each task completes, so an empty section is expected and must NOT be flagged as missing content or grounds for FEEDBACK.
   - If improvements are needed, end with: VERDICT: FEEDBACK: <specific improvements needed>
   - If the plan is ready to execute, end with: VERDICT: SATISFIED"""

proc buildPlanVerifierPrompt*(userPrompt, planPath, planBody,
                              evidence, sessionDiff: string): string =
  result = "Original user prompt:\n\n" & userPrompt.strip &
    "\n\nProposed plan file (" & planPath & "):\n\n" & planBody.strip &
    "\n\nPlanning turn tool evidence (agent prose excluded):\n\n" &
    (if evidence.strip.len > 0: evidence.strip else: "(no tool calls)")
  if sessionDiff.strip.len > 0:
    result.add "\n\nWorkspace changes during planning (project files should " &
      "not be modified during planning):\n\n" & sessionDiff.strip
  result.add "\n\nJudge the plan and end with the verdict line."

proc runPlanVerify*(p: Profile; userPrompt, planPath, planBody,
                    evidence, sessionDiff: string): GoalCheckResult =
  let vp = verifierProfileFor(p)
  let prompt = buildPlanVerifierPrompt(userPrompt, planPath, planBody,
                                       evidence, sessionDiff)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, PlanVerifierPreamble, prompt)
    else: runVerifierSideCall(vp, PlanVerifierPreamble, prompt, usage)
  if not ok:
    return GoalCheckResult(ok: false, err: err)
  let v = parseVerdict(text, allowAbort = false)
  let prose =
    if v.kind == gvkBlocked: "Plan blocked: " & v.feedback
    else: stripVerdictLine(text)
  let empty = v.kind == gvkNone and prose.strip.len == 0
  if not empty:
    emitGoalStep(prose, v.kind)
  GoalCheckResult(ok: true, verdict: v, prose: prose, usage: usage,
                  emptyReply: empty)

# ---------- Phase 3: Task Verifier (goal-mode verifier + ABORT) ----------

const CyberAbortClause* = """If the situation is so fundamentally blocked that continuing any further tasks in the plan would be pointless (for example: broken core premise, unavailable critical environment/tool/dependency that invalidates remaining work, or repeated cascading blockers), end instead with:
VERDICT: ABORT: <why the entire cybernetic run should stop>
Use BLOCKED when only THIS task is blocked and later tasks can still proceed; use ABORT when continuing the run at all is pointless."""

const CyberTaskVerifierPreamble* =
  VerifierBase & "\n\n" & BlockedClause & "\n\n" & CyberAbortClause

proc buildCyberTaskGoalText*(doc: CyberPlanDoc; taskIdx: int;
                             priorBlockedCount: int): string =
  let total = doc.tasks.len
  let taskText =
    if taskIdx >= 0 and taskIdx < total: doc.tasks[taskIdx].text
    else: ""
  result = "Cybernetic task " & $(taskIdx + 1) & " of " & $total & ":\n" &
    taskText
  if doc.background.strip.len > 0:
    result.add "\n\nPlan background (for context):\n" &
      utf8ByteCut(doc.background.strip, 2000)
  if doc.learnings.strip.len > 0:
    result.add "\n\nImplementation learnings so far:\n" &
      utf8ByteCut(doc.learnings.strip, 2000)
  if priorBlockedCount > 0:
    result.add "\n\nNote: " & $priorBlockedCount &
      " earlier task(s) in this plan were already BLOCKED."

proc runCyberTaskVerify*(p: Profile; doc: CyberPlanDoc; taskIdx: int;
                         evidence, sessionDiff: string;
                         priorBlockedCount = 0): GoalCheckResult =
  ## Verify one cybernetic task using the same side-call verifier machinery as
  ## goal mode, adding `VERDICT: ABORT: <reason>` to terminate the whole run.
  let vp = verifierProfileFor(p)
  let goalText = buildCyberTaskGoalText(doc, taskIdx, priorBlockedCount)
  let prompt = verifierPrompt(goalText, evidence, sourceFile = "",
                              planFeed = "", sessionDiff = sessionDiff)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, CyberTaskVerifierPreamble, prompt)
    else: runVerifierSideCall(vp, CyberTaskVerifierPreamble, prompt, usage)
  if not ok:
    return GoalCheckResult(ok: false, err: err)
  let v = parseVerdict(text, allowAbort = true)
  let prose =
    case v.kind
    of gvkAbort: "Cybernetic run aborted: " & v.feedback
    of gvkBlocked: "Task blocked: " & v.feedback
    else: stripVerdictLine(text)
  let empty = v.kind == gvkNone and prose.strip.len == 0
  if not empty:
    emitGoalStep(prose, v.kind)
  GoalCheckResult(ok: true, verdict: v, prose: prose, usage: usage,
                  emptyReply: empty)

# ---------- Phase 4: Final Plan Verifier ----------

const FinalVerifierSatisfiedPreamble* = """You are the final plan verifier for a completed cybernetic run.
You observe the original prompt, the plan file, and the VERIFIER OUTPUT OF EVERY TASK (each task's last evidence presented to its task verifier and the task verifier's verdict text).
You have no tools and exactly one reply.

Determine whether the plan and original prompt were adequately addressed based strictly on the task verifier outputs:
- If meaningful gaps remain and follow-up work is needed (and additional tasks are allowed), explain the gap briefly and end with:
  VERDICT: ADD_TASKS:
  - [ ] <concrete follow-up task 1>
  (Usually add one task, or more if genuinely needed.)
- Otherwise, write a concise summary of what was accomplished and verified, and end with:
  VERDICT: SATISFIED"""

const FinalVerifierBlockedPreamble* = """You are the final plan verifier for a cybernetic run where one or more tasks ended BLOCKED.
You observe the original prompt, the plan file, and the VERIFIER OUTPUT OF EVERY TASK (each task's last evidence presented to its task verifier and the task verifier's verdict text).
You have no tools and exactly one reply.

Do NOT add follow-up tasks. Write a clear, concise final summary covering what was completed and verified, which task(s) were blocked and why, and what the user needs to address.
End with exactly one line:
VERDICT: BLOCKED: <brief one-line summary of the blocker(s)>"""

proc buildFinalVerifierPrompt*(st: CyberState; planBody: string;
                               hasBlocked, canAddTasks: bool): string =
  result = "Original user prompt:\n\n" & st.prompt.strip &
    "\n\nFinal plan file:\n\n" & utf8ByteCut(planBody.strip, 8000) &
    "\n\nTask verifier outputs (" & $st.taskOutcomes.len & " tasks):\n"
  let perTaskEvCap =
    if st.taskOutcomes.len > 0:
      max(400, FinalEvidenceBudgetBytes div st.taskOutcomes.len)
    else: FinalEvidenceBudgetBytes
  for o in st.taskOutcomes:
    let status = if o.verdict == gvkBlocked: "BLOCKED" else: "SATISFIED"
    result.add "\n### Task " & $(o.taskIndex + 1) & " [" & status & "]: " &
      o.taskText & "\n"
    if o.verdictText.strip.len > 0:
      result.add "Task verifier verdict: " & o.verdictText.strip & "\n"
    else:
      result.add "Task verifier verdict: " & status & "\n"
    let ev = o.evidence.strip
    if ev.len > 0:
      let clipped =
        if ev.len > perTaskEvCap:
          utf8ByteCut(ev, perTaskEvCap) & "\n(evidence truncated for final review)"
        else: ev
      result.add "Last evidence presented to task verifier:\n" & clipped & "\n"
  if hasBlocked:
    result.add "\nOne or more tasks were BLOCKED. Summarize the run and end with VERDICT: BLOCKED: <summary>."
  elif not canAddTasks:
    result.add "\nFollow-up task expansion limit reached (" &
      $st.expansionRounds & "/" & $MaxCyberExpansionRounds &
      "). Do not add more tasks; write the final summary and end with VERDICT: SATISFIED."
  else:
    result.add "\nExpansion round " & $st.expansionRounds & "/" &
      $MaxCyberExpansionRounds &
      ". Judge whether the plan was adequately addressed; either add follow-up " &
      "tasks via VERDICT: ADD_TASKS: or write the final summary and end with VERDICT: SATISFIED."

proc parseFinalPlanVerdict*(text: string; hasBlocked,
                            canAddTasks: bool): FinalPlanVerdict =
  ## Parse Phase 4's final plan verifier output:
  ## - When `hasBlocked`: always concludes `fpvBlocked` (if a valid verdict or
  ##   summary prose is present), never `fpvAddTasks`.
  ## - When `not hasBlocked and canAddTasks`: supports `VERDICT: ADD_TASKS:`
  ##   followed by `- [ ] ...` or `- ...` lines (or inline text), plus
  ##   `VERDICT: SATISFIED` and `VERDICT: BLOCKED: ...`.
  let lines = text.strip.splitLines
  if lines.len == 0: return
  # Check for VERDICT: ADD_TASKS: anywhere near the end (since task bullets
  # follow it on subsequent lines).
  if not hasBlocked and canAddTasks:
    for i in countdown(lines.len - 1, 0):
      let l = lines[i].strip
      let up = l.toUpperAscii
      let idx = up.find("VERDICT")
      if idx < 0: continue
      var j = idx + "VERDICT".len
      while j < up.len and up[j] in {' ', '\t'}: inc j
      if j >= up.len or up[j] != ':': continue
      inc j
      while j < up.len and up[j] in {' ', '\t'}: inc j
      const Tag = "ADD_TASKS"
      if up.len - j < Tag.len or up[j ..< j + Tag.len] != Tag: continue
      inc j, Tag.len
      while j < up.len and up[j] in {' ', '\t'}: inc j
      if j < up.len and up[j] == ':': inc j
      var added: seq[string] = @[]
      let inlineTail = l[j ..^ 1].strip
      if inlineTail.len > 0:
        let parsed = parseCyberTaskLine(inlineTail)
        if parsed.isSome: added.add parsed.get.text
        else: added.add inlineTail
      for k in i + 1 ..< lines.len:
        let raw = lines[k].strip
        if raw.len == 0: continue
        let parsed = parseCyberTaskLine(raw)
        if parsed.isSome:
          added.add parsed.get.text
        elif raw[0] in {'-', '*', '+'}:
          let t = raw[1 ..^ 1].strip
          if t.len > 0: added.add t
        else:
          added.add raw
      if added.len > 0:
        var headLines = if i > 0: lines[0 ..< i] else: @[]
        let pre = l[0 ..< idx].strip
        if pre.len > 0: headLines.add pre
        return FinalPlanVerdict(
          kind: fpvAddTasks,
          summary: headLines.join("\n").strip,
          addedTasks: added)
  let v = parseVerdict(text, allowAbort = false)
  let prose = stripVerdictLine(text).strip
  if hasBlocked:
    if v.kind != gvkNone or prose.len > 0:
      let sum =
        if prose.len > 0 and v.feedback.len > 0 and v.feedback notin prose:
          prose & "\n\nBlocked: " & v.feedback
        elif prose.len > 0: prose
        else: v.feedback
      return FinalPlanVerdict(kind: fpvBlocked, summary: sum)
    return
  case v.kind
  of gvkSatisfied:
    FinalPlanVerdict(kind: fpvSatisfied,
                     summary: if prose.len > 0: prose else: "Plan completed and verified.")
  of gvkBlocked:
    let sum =
      if prose.len > 0 and v.feedback.len > 0 and v.feedback notin prose:
        prose & "\n\nBlocked: " & v.feedback
      elif prose.len > 0: prose
      else: v.feedback
    FinalPlanVerdict(kind: fpvBlocked, summary: sum)
  of gvkFeedback:
    # A chat verifier that wrote VERDICT: FEEDBACK: <gap> when gaps remain:
    # treat as one follow-up task if expansion is allowed, else summary.
    if canAddTasks and v.feedback.len > 0:
      FinalPlanVerdict(kind: fpvAddTasks, summary: prose,
                       addedTasks: @[v.feedback])
    else:
      FinalPlanVerdict(kind: fpvSatisfied,
                       summary: if prose.len > 0: prose else: v.feedback)
  else:
    FinalPlanVerdict(kind: fpvNone, summary: prose)

proc runFinalPlanVerify*(p: Profile; st: CyberState;
                         planBody: string;
                         hasBlocked: bool): FinalPlanCheckResult =
  let vp = verifierProfileFor(p)
  let canAdd = not hasBlocked and st.expansionRounds < MaxCyberExpansionRounds
  let preamble =
    if hasBlocked: FinalVerifierBlockedPreamble
    else: FinalVerifierSatisfiedPreamble
  let prompt = buildFinalVerifierPrompt(st, planBody, hasBlocked, canAdd)
  var usage: Usage
  let (ok, text, err) =
    if goalCheckHook != nil: goalCheckHook(vp, preamble, prompt)
    else: runVerifierSideCall(vp, preamble, prompt, usage)
  if not ok:
    return FinalPlanCheckResult(ok: false, err: err)
  let fv = parseFinalPlanVerdict(text, hasBlocked, canAdd)
  let empty = fv.kind == fpvNone and fv.summary.strip.len == 0
  if not empty:
    let stepKind =
      case fv.kind
      of fpvSatisfied: gvkSatisfied
      of fpvBlocked: gvkBlocked
      of fpvAddTasks: gvkFeedback
      of fpvNone: gvkNone
    let stepText =
      case fv.kind
      of fpvAddTasks:
        var s = if fv.summary.len > 0: fv.summary & "\n" else: ""
        s.add "Adding " & $fv.addedTasks.len & " follow-up task" &
          (if fv.addedTasks.len != 1: "s" else: "") & ":"
        for t in fv.addedTasks: s.add "\n- [ ] " & t
        s
      else: fv.summary
    emitGoalStep(stepText, stepKind)
  FinalPlanCheckResult(ok: true, verdict: fv, usage: usage, emptyReply: empty)
