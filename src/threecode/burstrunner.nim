## Parallel burst-mode worker runner, reusable threaded 3code instance
## primitive (`spawnAgentInstance`), and single-UI agent multiplexer.
##
## Architecture:
## - `spawnAgentInstance` runs an arbitrary 3code instance in its own OS thread
##   with isolated `cwd`, thread-local `sandbox`, per-instance `interrupted`
##   flag, per-thread `apiStreamHooks`, and an ORC-free `InstanceBridge`
##   registered in `instance.InstanceRegistry`.
## - `runBurstWave` builds on the exact same threaded isolation primitive:
##   1. Captures ONE shared immutable wave baseline into
##      `.3code/bursts/<runId>/base/`.
##   2. Creates N isolated worker workspaces `.3code/bursts/<runId>/w<id>/` and
##      launches ALL pending tasks simultaneously (no concurrency cap).
##   3. Each worker runs its task + goal-verifier loop in its own thread and,
##      upon `SATISFIED`, runs the 3-tier automatic merge (`burstmerge.nim`)
##      serialized under `parentApplyLock`.
##   4. While workers run, the main thread stays responsive as the single UI
##      layer: pumping the global multiplexed sandbox ask queue (identifying
##      worker ID + `(1 of N)` + single shared 60s timer), routing live output
##      for whichever agent is attached (`:agents`, `:agent <id>`), forwarding
##      steering prompts to attached workers, and handling per-worker or
##      full-burst cancellation.

import std/[atomics, json, locks, options, os, strformat, strutils, times]
import types, util, instance, ignore, workspace,
       snap, snaplanner, sandbox, actions, prompts, compact, session, api, display,
       fatprompt, goal, cyber, burst, burstmerge, transcript, turns
import engine as termengine

# ---------------------------------------------------------------------------
# Profile JSON serialization (strict ORC isolation across threads)
# ---------------------------------------------------------------------------

proc profileToJson*(p: Profile): JsonNode =
  var mp = newJObject()
  if p.params.temperature.isSome: mp["temperature"] = %p.params.temperature.get
  if p.params.maxTokens.isSome: mp["maxTokens"] = %p.params.maxTokens.get
  if p.params.thinkBack.isSome: mp["thinkBack"] = %ord(p.params.thinkBack.get)
  if p.params.contextWindow.isSome: mp["contextWindow"] = %p.params.contextWindow.get
  if p.params.allowPrivate.isSome: mp["allowPrivate"] = %p.params.allowPrivate.get
  if p.params.vision.isSome: mp["vision"] = %p.params.vision.get
  %*{
    "name": p.name,
    "url": p.url,
    "key": p.key,
    "model": p.model,
    "family": p.family,
    "version": p.version,
    "variant": p.variant,
    "vision": p.vision,
    "reasoning": p.reasoning,
    "tier": p.tier,
    "params": mp
  }

proc profileFromJson*(j: JsonNode): Profile =
  if j == nil or j.kind != JObject: return
  result.name = j{"name"}.getStr("")
  result.url = j{"url"}.getStr("")
  result.key = j{"key"}.getStr("")
  result.model = j{"model"}.getStr("")
  result.family = j{"family"}.getStr("")
  result.version = j{"version"}.getStr("")
  result.variant = j{"variant"}.getStr("")
  result.vision = j{"vision"}.getBool(false)
  result.reasoning = j{"reasoning"}.getStr("")
  result.tier = j{"tier"}.getStr("")
  let mp = j{"params"}
  if mp != nil and mp.kind == JObject:
    if mp.hasKey("temperature"):
      result.params.temperature = some(mp["temperature"].getFloat)
    if mp.hasKey("maxTokens"):
      result.params.maxTokens = some(mp["maxTokens"].getInt)
    if mp.hasKey("thinkBack"):
      let tb = mp["thinkBack"].getInt(0)
      if tb >= ord(low(ThinkBackMode)) and tb <= ord(high(ThinkBackMode)):
        result.params.thinkBack = some(ThinkBackMode(tb))
    if mp.hasKey("contextWindow"):
      result.params.contextWindow = some(mp["contextWindow"].getInt)
    if mp.hasKey("allowPrivate"):
      result.params.allowPrivate = some(mp["allowPrivate"].getBool)
    if mp.hasKey("vision"):
      result.params.vision = some(mp["vision"].getBool)

# ---------------------------------------------------------------------------
# Worker thread API stream hook wiring (routes output to InstanceBridge)
# ---------------------------------------------------------------------------

proc installWorkerBridgeHooks*(br: ptr InstanceBridge) =
  ## Install thread-local API stream hooks that route streaming deltas,
  ## reasoning, usage, and retry notices into `br` without touching stdout.
  setWorkerApiStreamHooks(ApiStreamHooks(
    beforeCall: proc(lastPromptTokens, window: int): string = "",
    afterCall: proc() = discard,
    progress: proc(baseLabel: string; slurped: int) = discard,
    setStatusLabel: proc(label: string) =
      bridgeSetLiveBanner(br, label),
    startSpinner: proc(label: string) =
      if label.len > 0: bridgeSetLiveBanner(br, label),
    stopSpinner: proc() =
      bridgeSetLiveBanner(br, ""),
    providerActivity: proc() = discard,
    reasoningDelta: proc(reasoning, baseLabel: string; slurped: int;
                         contentStarted: bool) =
      if reasoning.len > 0:
        bridgePushEvent(br, iekReasoning, reasoning),
    contentDelta: proc(chunk, baseLabel: string; slurped: int): bool =
      if chunk.len > 0:
        bridgePushEvent(br, iekDelta, chunk)
      false,
    contentFinished: proc(fullContent, baseLabel: string; slurped: int): bool =
      false,
    trimTrailingContent: proc(fullContent, baseLabel: string; slurped: int) =
      discard,
    afterLiveContent: proc(baseLabel: string; slurped: int) =
      discard,
    finalUsage: proc(usage: Usage; window, elapsed: int;
                     assistantContent: string; streamedLive: bool) =
      bridgeUpdateUsage(br, usage, window)
      bridgePushEvent(br, iekUsage,
        &"prompt={usage.promptTokens} completion={usage.completionTokens} elapsed={elapsed}s"),
    noUsage: proc(elapsed: int) = discard,
    retryNotice: proc(msg: string) =
      if msg.len > 0:
        bridgePushEvent(br, iekNotice, msg),
    retryWait: proc(label: string; remainingS: int) =
      bridgeSetLiveBanner(br, label & " (" & $remainingS & "s)"),
    retryWaitTick: proc(remainingS: int) =
      bridgeSetLiveBanner(br, "retrying (" & $remainingS & "s)"),
    retryWaitClear: proc() =
      bridgeSetLiveBanner(br, "")
  ))

# ---------------------------------------------------------------------------
# Reusable threaded 3code instance primitive (`spawnAgentInstance`)
# ---------------------------------------------------------------------------

type
  StandaloneAgentArg = object
    bridge: ptr InstanceBridge
    cwd: SharedStr
    profileJson: SharedStr
    promptText: SharedStr
    done: Atomic[bool]
    reply: SharedStr
    errMsg: SharedStr
    usagePrompt: Atomic[int64]
    usageCompletion: Atomic[int64]
    usageCached: Atomic[int64]
    usageReasoning: Atomic[int64]
    usageTotal: Atomic[int64]

  ThreadedAgentHandle* = object
    id*: int
    bridge*: ptr InstanceBridge
    thread: ptr Thread[ptr StandaloneAgentArg]
    arg: ptr StandaloneAgentArg
    joined: bool

proc standaloneAgentWorker(arg: ptr StandaloneAgentArg) {.thread.} =
  {.cast(gcsafe).}:
    let br = arg[].bridge
    let cwd = getS(arg[].cwd)
    let prof = profileFromJson(parseJson(getS(arg[].profileJson)))
    let promptText = getS(arg[].promptText)
    bindThreadInstance(br, cwd)
    sandbox.armWorker(cwd)
    installWorkerBridgeHooks(br)
    defer:
      clearWorkerApiStreamHooks()
      sandbox.disarmWorker()
      unbindThreadInstance()
      br[].active.store(false, moRelease)
      arg[].done.store(true, moRelease)
      GC_fullCollect()
    try:
      bridgeSetState(br, isRunning)
      var sess = Session(created: $now(), cwd: cwd, profileName: prof.name,
                         readCache: newReadCache())
      var messages = %*[{"role": "system", "content": DefaultSystemPrompt}]
      refreshSystemPrompt(messages, prof, sess.promptState)
      messages.add %*{"role": "user", "content": promptText}
      bridgePushEvent(br, iekTranscript, formatItem(userPromptItem(promptText)))
      let interrupted = runTurnsInteractive(prof, messages, sess)
      # Process any prompts queued via `:agent <id>` while this thread ran.
      var extraLine = ""
      var extraCmd = false
      while not interrupted and not isInterrupted() and
          bridgePopInput(br, extraLine, extraCmd):
        if extraLine.strip.len == 0: continue
        messages.add %*{"role": "user", "content": extraLine}
        bridgePushEvent(br, iekTranscript, formatItem(userPromptItem(extraLine)))
        if runTurnsInteractive(prof, messages, sess):
          break
      var finalReply = ""
      for i in countdown(messages.len - 1, 0):
        let m = messages[i]
        if m.kind == JObject and m{"role"}.getStr == "assistant":
          finalReply = stripCheckpointMarkers(m{"content"}.getStr("")).strip
          break
      withLock br[].gate:
        setS(arg[].reply, finalReply)
      arg[].usagePrompt.store(sess.usage.promptTokens.int64, moRelease)
      arg[].usageCompletion.store(sess.usage.completionTokens.int64, moRelease)
      arg[].usageCached.store(sess.usage.cachedTokens.int64, moRelease)
      arg[].usageReasoning.store(sess.usage.reasoningTokens.int64, moRelease)
      arg[].usageTotal.store(sess.usage.totalTokens.int64, moRelease)
      if interrupted or isInterrupted():
        bridgeSetState(br, isCancelled, "cancelled")
      else:
        bridgeSetState(br, isDone, "completed")
    except CatchableError as e:
      withLock br[].gate:
        setS(arg[].errMsg, e.msg)
      bridgePushEvent(br, iekError, e.msg)
      bridgeSetState(br, isFailed, e.msg)

proc spawnAgentInstance*(p: Profile; cwd, promptText: string;
                         label = ""): ThreadedAgentHandle =
  ## Library-level primitive: execute an isolated 3code instance in its own OS
  ## thread, registered in `InstanceRegistry` so the single UI layer can list,
  ## observe, steer, or cancel it arbitrarily via `:agents` / `:agent <id>`.
  let absCwd = absoluteRoot(if cwd.len > 0: cwd else: safeCwd())
  let shownLabel = if label.len > 0: label else: utf8ByteCut(promptText.strip, 60)
  let br = registerInstance(ikAgent, shownLabel, absCwd, p.model)
  let arg = cast[ptr StandaloneAgentArg](allocShared0(sizeof(StandaloneAgentArg)))
  arg[].bridge = br
  setS(arg[].cwd, absCwd)
  setS(arg[].profileJson, $profileToJson(p))
  setS(arg[].promptText, promptText)
  arg[].done.store(false, moRelease)
  let th = create(Thread[ptr StandaloneAgentArg])
  createThread(th[], standaloneAgentWorker, arg)
  ThreadedAgentHandle(id: br[].id, bridge: br, thread: th, arg: arg, joined: false)

proc isDone*(h: ThreadedAgentHandle): bool =
  h.arg == nil or h.arg[].done.load(moAcquire)

proc joinAgentInstance*(h: var ThreadedAgentHandle):
    tuple[ok: bool, reply: string, error: string, usage: Usage] =
  if h.joined or h.arg == nil:
    return (true, "", "", Usage())
  joinThread(h.thread[])
  h.joined = true
  result.reply = getS(h.arg[].reply)
  result.error = getS(h.arg[].errMsg)
  result.ok = result.error.len == 0
  result.usage = Usage(
    promptTokens: h.arg[].usagePrompt.load(moAcquire).int,
    completionTokens: h.arg[].usageCompletion.load(moAcquire).int,
    cachedTokens: h.arg[].usageCached.load(moAcquire).int,
    reasoningTokens: h.arg[].usageReasoning.load(moAcquire).int,
    totalTokens: h.arg[].usageTotal.load(moAcquire).int)
  freeS(h.arg[].cwd)
  freeS(h.arg[].profileJson)
  freeS(h.arg[].promptText)
  freeS(h.arg[].reply)
  freeS(h.arg[].errMsg)
  deallocShared(h.arg)
  dealloc(h.thread)
  h.arg = nil
  h.thread = nil

# ---------------------------------------------------------------------------
# Agent listing & switching UX (`:agents`, `:agent <id>`)
# ---------------------------------------------------------------------------

proc formatElapsedShort(startedAt, finishedAt: int64): string =
  if startedAt <= 0: return "-"
  let endT = if finishedAt > 0: finishedAt else: toUnix(getTime())
  let secs = max(0'i64, endT - startedAt)
  if secs < 60: $secs & "s"
  elif secs < 3600: $(secs div 60) & "m" & $(secs mod 60) & "s"
  else: $(secs div 3600) & "h" & $((secs mod 3600) div 60) & "m"

proc formatAgentList*(): string =
  ## Format all registered in-process 3code instances for `:agents`.
  let items = listInstances()
  if items.len == 0:
    return "no registered agents (only main session active)\n"
  result = "agents:\n"
  for info in items:
    let mark = if info.attached: "*" else: " "
    let idTag = if info.id == 0: "#0 (main)" else: "#" & $info.id
    let st = stateLabel(info.state)
    let askTag = if info.waitingAsk: " [ASK]" else: ""
    let tokStr =
      if info.totalTokens > 0: "  " & humanTokens(info.totalTokens.int) & " tok"
      else: ""
    let el = formatElapsedShort(info.startedAt, info.finishedAt)
    let note = if info.statusNote.len > 0: "  (" & info.statusNote & ")" else: ""
    let lbl = utf8ByteCut(info.label, 52)
    result.add &"{mark} {alignLeft(idTag, 10)} {alignLeft(st, 11)}{askTag}  {alignLeft(el, 6)}{tokStr}  {lbl}{note}\n"
  result.add "use `:agent <id>` to switch view (`:agent 0` for main)"

proc switchAttachedAgent*(id: int; lastSeqOut: var int64):
    tuple[ok: bool, header: string, replay: seq[string], err: string] =
  ## Switch the single UI's attached viewer to instance `id`, returning a
  ## switch banner and the instance's committed scrollback tail to replay.
  let br = findInstance(id)
  if br == nil:
    return (false, "", @[], "no agent with id #" & $id & " (try :agents)")
  if not setAttachedInstance(id):
    return (false, "", @[], "could not attach to agent #" & $id)
  let snap = bridgeSnapshot(br)
  lastSeqOut = bridgeLatestSeq(br)
  let title =
    if id == 0: "main"
    else: "#" & $id & " [" & stateLabel(snap.state) & "]: " & utf8ByteCut(snap.label, 60)
  result.ok = true
  result.header = "── attached to " & title & " ──"
  if id > 0:
    let sb = bridgeScrollback(br)
    # Replay up to the last 20 committed items so switching stays crisp.
    let startIdx = max(0, sb.len - 20)
    for i in startIdx ..< sb.len:
      result.replay.add sb[i]

# ---------------------------------------------------------------------------
# Burst worker thread (Phase 3: isolated task + verify + 3-tier auto-merge)
# ---------------------------------------------------------------------------

type
  BurstWorkerArg = object
    bridge: ptr InstanceBridge
    taskIndex: int
    workerId: int
    profileJson: SharedStr
    planBody: SharedStr
    baseDir: SharedStr
    wsDir: SharedStr
    parentDir: SharedStr
    policyText: SharedStr
    finished: Atomic[bool]
    abortedRun: Atomic[bool]
    outcomeJson: SharedStr
    usagePrompt: Atomic[int64]
    usageCompletion: Atomic[int64]
    usageCached: Atomic[int64]
    usageReasoning: Atomic[int64]
    usageTotal: Atomic[int64]

proc mergeTierStr(t: BurstMergeTier): string =
  case t
  of bmtNoChanges: "no_changes"
  of bmtClean: "clean"
  of bmtSideCall: "auto_resolved"
  of bmtAgentFallback: "agent_merged"
  of bmtFailed: "failed"

proc buildTier3MergePrompt(parentDir, baseDir, wsDir, taskText: string;
                           conflicts: seq[PlanConflict]): string =
  result = "Burst automatic merge conflict resolution:\n\n" &
    "A parallel burst worker completed the following task in an isolated workspace, " &
    "and all non-conflicting files have already been applied to the parent directory.\n" &
    "Task implemented by worker (`snap` side):\n" & taskText.strip & "\n\n" &
    "Reconcile ONLY the remaining conflicted path(s) in the current directory (`" &
    parentDir & "`), preserving BOTH the existing parent changes from sibling tasks " &
    "AND this worker's task changes:\n"
  for c in conflicts:
    result.add "- `" & c.path & "` (" & conflictKindLabel(c.kind) & ")\n"
    let basePath = baseDir / c.path.replace('/', DirSep)
    let wsPath = wsDir / c.path.replace('/', DirSep)
    result.add "  - base copy: `" & basePath & "`" &
      (if fileExists(ioPath(basePath)): " (exists)" else: " (absent)") & "\n"
    result.add "  - worker copy: `" & wsPath & "`" &
      (if fileExists(ioPath(wsPath)): " (exists)" else: " (absent)") & "\n"
  result.add "\nInspect the base, worker, and current parent versions as needed, " &
    "apply the clean combined resolution directly to the parent files, and verify " &
    "there are no leftover conflict markers or syntax errors."

proc runTier3AgentMerge(prof: Profile; br: ptr InstanceBridge;
                        parentDir, baseDir, wsDir, taskText: string;
                        conflicts: seq[PlanConflict];
                        usage: var Usage):
    tuple[ok: bool, summary: string, err: string] =
  ## Focused tool-using merge micro-agent running in `parentDir` while the
  ## caller holds `parentApplyLock`.
  let prevCwd = currentInstanceCwd()
  setCurrentInstanceCwd(parentDir)
  sandbox.armWorker(parentDir)
  defer:
    setCurrentInstanceCwd(prevCwd)
    sandbox.armWorker(prevCwd)
  try:
    var mSess = Session(created: $now(), cwd: parentDir, profileName: prof.name,
                        readCache: newReadCache())
    var mMsgs = %*[{"role": "system", "content": DefaultSystemPrompt}]
    refreshSystemPrompt(mMsgs, prof, mSess.promptState)
    let mPrompt = buildTier3MergePrompt(parentDir, baseDir, wsDir, taskText, conflicts)
    mMsgs.add burstPromptMsg(mPrompt)
    bridgePushEvent(br, iekNotice, "Tier 3 merge agent resolving " & $conflicts.len & " conflict(s)")
    let interrupted = runTurnsInteractive(prof, mMsgs, mSess)
    usage = mSess.usage
    if interrupted or isInterrupted():
      return (false, "", "Tier 3 merge interrupted")
    var reply = ""
    for i in countdown(mMsgs.len - 1, 0):
      let m = mMsgs[i]
      if m.kind == JObject and m{"role"}.getStr == "assistant":
        reply = stripCheckpointMarkers(m{"content"}.getStr("")).strip
        break
    (true, utf8ByteCut(reply, 400), "")
  except CatchableError as e:
    (false, "", e.msg)

proc burstWorkerProc(arg: ptr BurstWorkerArg) {.thread.} =
  {.cast(gcsafe).}:
    let br = arg[].bridge
    let taskIdx = arg[].taskIndex
    let workerId = arg[].workerId
    let prof = profileFromJson(parseJson(getS(arg[].profileJson)))
    let planBody = getS(arg[].planBody)
    let doc = parseBurstPlan(planBody)
    let baseDir = getS(arg[].baseDir)
    let wsDir = getS(arg[].wsDir)
    let parentDir = getS(arg[].parentDir)
    let policyText = getS(arg[].policyText)
    let taskText =
      if taskIdx >= 0 and taskIdx < doc.tasks.len: doc.tasks[taskIdx].text
      else: ""

    bindThreadInstance(br, wsDir)
    sandbox.armWorker(wsDir)
    installWorkerBridgeHooks(br)

    var outcome = BurstTaskOutcome(
      taskIndex: taskIdx,
      workerId: workerId,
      taskText: taskText,
      verdict: gvkBlocked,
      mergeTier: "skipped")
    var totalUsage: Usage

    defer:
      workerGoalStepHook = nil
      clearWorkerApiStreamHooks()
      sandbox.disarmWorker()
      unbindThreadInstance()
      let outJ = %*{
        "taskIndex": outcome.taskIndex,
        "workerId": outcome.workerId,
        "taskText": outcome.taskText,
        "verdict": ord(outcome.verdict),
        "verdictText": outcome.verdictText,
        "evidence": outcome.evidence,
        "mergeTier": outcome.mergeTier,
        "mergeNote": outcome.mergeNote,
        "preservedWorkspace": outcome.preservedWorkspace
      }
      withLock br[].gate:
        setS(arg[].outcomeJson, $outJ)
      arg[].usagePrompt.store(totalUsage.promptTokens.int64, moRelease)
      arg[].usageCompletion.store(totalUsage.completionTokens.int64, moRelease)
      arg[].usageCached.store(totalUsage.cachedTokens.int64, moRelease)
      arg[].usageReasoning.store(totalUsage.reasoningTokens.int64, moRelease)
      arg[].usageTotal.store(totalUsage.totalTokens.int64, moRelease)
      br[].active.store(false, moRelease)
      arg[].finished.store(true, moRelease)
      GC_fullCollect()

    try:
      workerGoalStepHook = proc (step: GoalStep) =
        let stepBytes = goalStepBytes(step)
        bridgePushEvent(br, iekTranscript, stepBytes)

      var sess = Session(created: $now(), cwd: wsDir, profileName: prof.name,
                         readCache: newReadCache())
      discard armManifest(sess.readCache, wsDir)
      var messages = %*[{"role": "system", "content": DefaultSystemPrompt}]
      refreshSystemPrompt(messages, prof, sess.promptState)
      let kickoff = burstTaskKickoffPrompt(doc, taskIdx, workerId)
      messages.add kickoff
      bridgePushEvent(br, iekTranscript,
        formatItem(agentPromptItemFor(kickoff, kickoff{"content"}.getStr)))

      var doneLoop = false
      var maxRounds = 12
      var round = 0
      while not doneLoop and round < maxRounds:
        inc round
        bridgeSetState(br, isRunning)
        let interrupted = runTurnsInteractive(prof, messages, sess)
        totalUsage = sess.usage
        bridgeUpdateUsage(br, totalUsage, contextWindowFor(prof))
        if interrupted or isInterrupted():
          outcome.verdict = gvkCancelled
          outcome.verdictText = "Cancelled by user"
          outcome.mergeTier = "skipped"
          bridgeSetState(br, isCancelled, "cancelled")
          discard removeBurstWorkerWorkspace(wsDir)
          doneLoop = true
          break

        # Deliver any interactive steering prompt sent via `:agent <id>`
        var steerLine = ""
        var steerCmd = false
        if bridgePopInput(br, steerLine, steerCmd) and steerLine.strip.len > 0:
          messages.add %*{"role": "user", "content": steerLine}
          bridgePushEvent(br, iekTranscript, formatItem(userPromptItem(steerLine)))
          continue

        # Verify task inside isolated workspace
        bridgeSetState(br, isVerifying)
        var taskEvidence = buildGoalEvidence(messages)
        if messages.len > 0 and messages[^1]{"role"}.getStr == "assistant":
          let report = messages[^1]{"content"}.getStr.strip
          if report.len > 0:
            taskEvidence.add "\n\nAgent's final report (unverified, for identifying " &
              "missing prerequisites only):\n" & utf8ByteCutEnd(report, 2000)
        let taskDiff = buildSessionDiff(sess.readCache)
        let check = runBurstTaskVerify(prof, doc, taskIdx, taskEvidence, taskDiff)
        totalUsage.promptTokens += check.usage.promptTokens
        totalUsage.completionTokens += check.usage.completionTokens
        totalUsage.cachedTokens += check.usage.cachedTokens
        totalUsage.reasoningTokens += check.usage.reasoningTokens
        totalUsage.totalTokens += check.usage.totalTokens
        bridgeUpdateUsage(br, totalUsage, contextWindowFor(prof))

        if isInterrupted():
          outcome.verdict = gvkCancelled
          outcome.verdictText = "Cancelled by user"
          outcome.mergeTier = "skipped"
          bridgeSetState(br, isCancelled, "cancelled")
          discard removeBurstWorkerWorkspace(wsDir)
          doneLoop = true
          break

        if not check.ok:
          outcome.verdict = gvkBlocked
          outcome.verdictText = "Verifier error: " & check.err
          outcome.evidence = taskEvidence
          outcome.mergeTier = "skipped"
          bridgeSetState(br, isFailed, "verifier error")
          doneLoop = true
          break

        case check.verdict.kind
        of gvkFeedback:
          let fb = burstTaskFeedbackPrompt(taskIdx, doc.tasks.len, taskText,
                                           check.verdict.feedback)
          messages.add fb
          bridgePushEvent(br, iekTranscript,
            formatItem(agentPromptItemFor(fb, fb{"content"}.getStr)))
        of gvkAbort:
          outcome.verdict = gvkAbort
          outcome.verdictText = check.verdict.feedback
          outcome.evidence = taskEvidence
          outcome.mergeTier = "skipped"
          arg[].abortedRun.store(true, moRelease)
          bridgeSetState(br, isBlocked, "abort: " & check.verdict.feedback)
          discard removeBurstWorkerWorkspace(wsDir)
          doneLoop = true
        of gvkBlocked:
          outcome.verdict = gvkBlocked
          outcome.verdictText =
            if check.prose.strip.len > 0: check.prose.strip
            else: check.verdict.feedback.strip
          outcome.evidence = taskEvidence
          outcome.mergeTier = "skipped"
          bridgeSetState(br, isBlocked, outcome.verdictText)
          discard removeBurstWorkerWorkspace(wsDir)
          doneLoop = true
        of gvkSatisfied:
          outcome.verdict = gvkSatisfied
          outcome.verdictText =
            if check.prose.strip.len > 0: check.prose.strip else: "Satisfied"
          outcome.evidence = taskEvidence
          # --- 3-tier automatic merge into parent ---
          bridgeSetState(br, isApplying, "merging")
          let policy = parsePolicyText(policyText)
          let mRes = applyBurstWorkspace(
            prof, baseDir, wsDir, parentDir, policy, taskText,
            agentFallback = proc (pDir, bDir, wDir, tText: string;
                                  conflicts: seq[PlanConflict];
                                  fbUsage: var Usage):
                tuple[ok: bool, summary: string, err: string] =
              runTier3AgentMerge(prof, br, pDir, bDir, wDir, tText,
                                 conflicts, fbUsage))
          totalUsage.promptTokens += mRes.usage.promptTokens
          totalUsage.completionTokens += mRes.usage.completionTokens
          totalUsage.cachedTokens += mRes.usage.cachedTokens
          totalUsage.reasoningTokens += mRes.usage.reasoningTokens
          totalUsage.totalTokens += mRes.usage.totalTokens
          bridgeUpdateUsage(br, totalUsage, contextWindowFor(prof))
          outcome.mergeTier = mergeTierStr(mRes.tier)
          if mRes.ok:
            discard removeBurstWorkerWorkspace(wsDir)
            let note =
              case mRes.tier
              of bmtNoChanges: "no file changes"
              of bmtClean: "clean 3-way merge (" & $mRes.appliedFiles.len & " file(s))"
              of bmtSideCall:
                "auto-resolved " & $mRes.resolvedConflicts.len &
                " conflict(s) (" & $mRes.appliedFiles.len & " file(s))"
              of bmtAgentFallback:
                "agent-merged " & $mRes.resolvedConflicts.len &
                " conflict(s) (" & $mRes.appliedFiles.len & " file(s))"
              of bmtFailed: ""
            outcome.mergeNote = note
            bridgeSetState(br, isDone, note)
            bridgePushEvent(br, iekNotice, "merged: " & note)
          else:
            outcome.mergeNote = mRes.error
            outcome.preservedWorkspace = mRes.preservedWorkspace
            bridgeSetState(br, isFailed, "merge failed: " & mRes.error)
            bridgePushEvent(br, iekError, "merge failed (workspace kept at " &
                            mRes.preservedWorkspace & "): " & mRes.error)
          doneLoop = true
        else:
          outcome.verdict = gvkBlocked
          outcome.verdictText = "Verifier returned no verdict"
          outcome.evidence = taskEvidence
          outcome.mergeTier = "skipped"
          bridgeSetState(br, isBlocked, "no verdict")
          doneLoop = true

      if not doneLoop:
        outcome.verdict = gvkBlocked
        outcome.verdictText = "Exceeded max verification feedback rounds"
        outcome.mergeTier = "skipped"
        bridgeSetState(br, isBlocked, "max rounds")
        discard removeBurstWorkerWorkspace(wsDir)
    except CatchableError as e:
      outcome.verdict = gvkBlocked
      outcome.verdictText = "Worker error: " & e.msg
      outcome.mergeTier = "failed"
      outcome.mergeNote = e.msg
      outcome.preservedWorkspace = wsDir
      bridgePushEvent(br, iekError, e.msg)
      bridgeSetState(br, isFailed, e.msg)

# ---------------------------------------------------------------------------
# Phase 3 coordinator: launch wave + single-UI multiplexer loop
# ---------------------------------------------------------------------------

proc parseWorkerOutcomeJson(raw: string; fallbackIdx, fallbackId: int;
                            fallbackText: string): BurstTaskOutcome =
  result = BurstTaskOutcome(
    taskIndex: fallbackIdx,
    workerId: fallbackId,
    taskText: fallbackText,
    verdict: gvkBlocked,
    mergeTier: "failed")
  if raw.len == 0: return
  try:
    let j = parseJson(raw)
    result.taskIndex = j{"taskIndex"}.getInt(fallbackIdx)
    result.workerId = j{"workerId"}.getInt(fallbackId)
    result.taskText = j{"taskText"}.getStr(fallbackText)
    let vOrd = j{"verdict"}.getInt(ord(gvkBlocked))
    if vOrd >= ord(low(GoalVerdictKind)) and vOrd <= ord(high(GoalVerdictKind)):
      result.verdict = GoalVerdictKind(vOrd)
    result.verdictText = j{"verdictText"}.getStr("")
    result.evidence = j{"evidence"}.getStr("")
    result.mergeTier = j{"mergeTier"}.getStr("skipped")
    result.mergeNote = j{"mergeNote"}.getStr("")
    result.preservedWorkspace = j{"preservedWorkspace"}.getStr("")
  except CatchableError:
    discard

proc commitBurstNotice(text: string; messages: JsonNode) =
  let bytes = receiptBytes(text)
  termengine.noteNonMessageTail(bytes, messages.len)
  commitTranscriptBytes(bytes, true)

proc renderAttachedEvents(br: ptr InstanceBridge; lastSeq: var int64) =
  let evs = bridgeDrainEvents(br, lastSeq)
  if evs.len == 0: return
  var deltaBuf = ""
  for ev in evs:
    case ev.kind
    of iekDelta:
      deltaBuf.add ev.text
    of iekTranscript:
      if deltaBuf.len > 0:
        commitTranscriptBytes(deltaBuf & "\r\n", true)
        deltaBuf.setLen 0
      commitTranscriptBytes(ev.text, true)
    of iekNotice:
      if deltaBuf.len > 0:
        commitTranscriptBytes(deltaBuf & "\r\n", true)
        deltaBuf.setLen 0
      commitTranscriptBytes(receiptBytes(ev.text), true)
    of iekError:
      if deltaBuf.len > 0:
        commitTranscriptBytes(deltaBuf & "\r\n", true)
        deltaBuf.setLen 0
      commitTranscriptBytes(errLnS(ev.text), true)
    else:
      discard
  if deltaBuf.len > 0:
    commitTranscriptBytes(deltaBuf & "\r\n", true)

type
  BurstWaveResult* = object
    outcomes*: seq[BurstTaskOutcome]
    aborted*: bool
    abortReason*: string
    interrupted*: bool
    totalUsage*: Usage

proc runBurstWave*(p: Profile; session: var Session; messages: var JsonNode;
                   cwd, planPath, planBody: string;
                   pendingIndices: seq[int]): BurstWaveResult =
  ## Launch all `pendingIndices` simultaneously in isolated `.3code/bursts/`
  ## workspaces, multiplex the single UI (global ask queue, `:agents`,
  ## `:agent <id>`, progress receipts), join all workers, and update the plan.
  let doc = parseBurstPlan(planBody)
  discard ensureMainInstance(cwd, p.model)
  discard setAttachedInstance(0)
  clearFinishedWorkers()

  let runId = "r" & $toUnix(getTime())
  commitBurstNotice("burst: capturing shared wave baseline for " &
    $pendingIndices.len & " parallel task(s)...", messages)
  let wave = createBurstWaveBase(
    cwd, runId,
    cancelled = proc(): bool {.gcsafe.} = isInterrupted())
  if not wave.ok:
    if wave.outcome == coCancelled:
      result.interrupted = true
    else:
      commitBurstNotice("burst: " & wave.error, messages)
      result.aborted = true
      result.abortReason = wave.error
    return

  type LaunchedWorker = object
    taskIdx: int
    workerId: int
    taskText: string
    wsDir: string
    bridge: ptr InstanceBridge
    arg: ptr BurstWorkerArg
    thread: ptr Thread[ptr BurstWorkerArg]
    announced: bool

  var workers: seq[LaunchedWorker] = @[]
  let profJson = $profileToJson(p)

  for tIdx in pendingIndices:
    let tText = if tIdx >= 0 and tIdx < doc.tasks.len: doc.tasks[tIdx].text else: ""
    let br = registerInstance(ikBurstWorker, tText, cwd, p.model)
    if br == nil:
      commitBurstNotice("burst: failed to register worker slot for task " & $(tIdx + 1), messages)
      continue
    let wid = br[].id
    let wsRes = createBurstWorkerWorkspace(wave, "w" & $wid)
    if not wsRes.ok:
      bridgeSetState(br, isFailed, wsRes.error)
      br[].active.store(false, moRelease)
      commitBurstNotice("burst: [#" & $wid & "] workspace failed: " & wsRes.error, messages)
      result.outcomes.add BurstTaskOutcome(
        taskIndex: tIdx, workerId: wid, taskText: tText,
        verdict: gvkBlocked, verdictText: wsRes.error, mergeTier: "failed")
      continue
    withLock br[].gate:
      setS(br[].cwd, wsRes.path)
    let arg = cast[ptr BurstWorkerArg](allocShared0(sizeof(BurstWorkerArg)))
    arg[].bridge = br
    arg[].taskIndex = tIdx
    arg[].workerId = wid
    setS(arg[].profileJson, profJson)
    setS(arg[].planBody, planBody)
    setS(arg[].baseDir, wave.baseDir)
    setS(arg[].wsDir, wsRes.path)
    setS(arg[].parentDir, wave.parent)
    setS(arg[].policyText, wave.policyText)
    arg[].finished.store(false, moRelease)
    arg[].abortedRun.store(false, moRelease)
    let th = create(Thread[ptr BurstWorkerArg])
    createThread(th[], burstWorkerProc, arg)
    workers.add LaunchedWorker(
      taskIdx: tIdx, workerId: wid, taskText: tText,
      wsDir: wsRes.path, bridge: br, arg: arg, thread: th, announced: false)

  if workers.len == 0:
    cleanupBurstRunDir(wave)
    return

  var idList: seq[string] = @[]
  for w in workers: idList.add "#" & $w.workerId
  commitBurstNotice(
    "⚡ burst launched " & $workers.len & " parallel worker(s) [" &
    idList.join(", ") & "] — :agents to list, :agent <id> to inspect",
    messages)

  # --- Single-UI Multiplexing Pump Loop ---
  var attachedSeq = 0'i64
  var userAborted = false
  var abortSignalSent = false

  while true:
    # 1. Highest priority: global multiplexed sandbox ask queue (from ANY worker!)
    discard pumpGlobalAskQueue()

    # 2. Check for global abort signal from a worker's verifier (VERDICT: ABORT)
    if not abortSignalSent:
      for w in workers:
        if w.arg[].abortedRun.load(moAcquire):
          abortSignalSent = true
          result.aborted = true
          interruptAllWorkers()
          discard cancelAllGlobalAsks()
          commitBurstNotice("⚡ burst: worker #" & $w.workerId &
            " triggered ABORT — stopping remaining workers", messages)
          break

    # 3. Handle Ctrl-C / user interrupt on the main thread
    if isInterrupted():
      let curAtt = attachedInstanceId()
      clearInterrupted()
      if curAtt > 0:
        # Cancel ONLY the currently attached worker!
        requestInstanceInterrupt(curAtt)
        commitBurstNotice("⚡ cancelled worker #" & $curAtt &
          " (other burst workers continue)", messages)
      else:
        # Attached to main: interrupt the whole burst wave cleanly
        userAborted = true
        result.interrupted = true
        interruptAllWorkers()
        discard cancelAllGlobalAsks()
        commitBurstNotice("⚡ burst interrupted — waiting for workers to stop...",
                          messages)

    # 4. Poll interactive commands & prompts while workers run
    while true:
      let ev = pollInputEvent()
      if ev.kind == ieNone: break
      case ev.kind
      of ieInterrupt:
        let curAtt = attachedInstanceId()
        if curAtt > 0:
          requestInstanceInterrupt(curAtt)
          commitBurstNotice("⚡ cancelled worker #" & $curAtt, messages)
        else:
          userAborted = true
          result.interrupted = true
          interruptAllWorkers()
          discard cancelAllGlobalAsks()
          commitBurstNotice("⚡ burst interrupted — stopping workers...", messages)
      of ieCommand, ieLine:
        let raw = ev.text.strip
        if raw.len == 0: continue
        let norm = colonForm(raw)
        if norm.startsWith(":"):
          let parts = norm.splitWhitespace()
          let verb = parts[0].toLowerAscii
          case verb
          of ":agents", ":workers":
            commitTranscriptBytes(cmdResponseS(formatAgentList()), true)
          of ":agent", ":view", ":worker":
            if parts.len < 2:
              commitTranscriptBytes(cmdResponseS(formatAgentList()), true)
            else:
              let idStr = parts[1].strip(chars = {'#'})
              try:
                let targetId = parseInt(idStr)
                let sw = switchAttachedAgent(targetId, attachedSeq)
                if not sw.ok:
                  commitTranscriptBytes(cmdErrorS(sw.err), true)
                else:
                  commitTranscriptBytes(receiptBytes(sw.header), true)
                  for item in sw.replay:
                    commitTranscriptBytes(item, true)
              except ValueError:
                commitTranscriptBytes(cmdErrorS("usage: :agent <id>  (0 for main)"), true)
          of ":burst":
            if parts.len >= 2 and parts[1].toLowerAscii in ["abort", "cancel"]:
              userAborted = true
              result.aborted = true
              result.abortReason = "aborted by user"
              interruptAllWorkers()
              discard cancelAllGlobalAsks()
              commitBurstNotice("⚡ aborting burst run...", messages)
            else:
              commitTranscriptBytes(cmdResponseS(formatAgentList()), true)
          of ":burst!":
            userAborted = true
            result.aborted = true
            result.abortReason = "aborted by user"
            interruptAllWorkers()
            discard cancelAllGlobalAsks()
            commitBurstNotice("⚡ aborting burst run...", messages)
          else:
            commitTranscriptBytes(
              cmdErrorS("burst running: use :agents, :agent <id>, or :burst abort"), true)
        else:
          let curAtt = attachedInstanceId()
          if curAtt > 0:
            let br = findInstance(curAtt)
            if br != nil and bridgePushInput(br, raw):
              commitBurstNotice("sent to worker #" & $curAtt & ": " & utf8ByteCut(raw, 60),
                                messages)
            else:
              commitTranscriptBytes(cmdErrorS("worker #" & $curAtt & " input queue full or ended"), true)
          else:
            commitBurstNotice("burst running on main — use `:agent <id>` to steer a worker",
                              messages)
      else:
        discard

    # 5. Live output multiplexing for attached view + completion announcements
    let curAtt = attachedInstanceId()
    var runningCount = 0
    var mergedCount = 0
    var blockedCount = 0
    for i in 0 ..< workers.len:
      let isFin = workers[i].arg[].finished.load(moAcquire)
      if not isFin:
        inc runningCount
      else:
        let snap = bridgeSnapshot(workers[i].bridge)
        if snap.state == isDone: inc mergedCount
        elif snap.state in {isBlocked, isFailed, isCancelled}: inc blockedCount
        if not workers[i].announced:
          workers[i].announced = true
          if curAtt == 0:
            let stTag =
              if snap.state == isDone: "✓"
              elif snap.state == isCancelled: "⊘"
              else: "✗"
            let note = if snap.statusNote.len > 0: " (" & snap.statusNote & ")" else: ""
            commitBurstNotice(
              "⚡ [#" & $workers[i].workerId & "] " & stTag & " " &
              utf8ByteCut(workers[i].taskText, 56) & note, messages)

    if curAtt > 0:
      let br = findInstance(curAtt)
      if br != nil:
        renderAttachedEvents(br, attachedSeq)

    if runningCount == 0:
      break
    sleep(40)

  # --- Join all worker threads & collect outcomes ---
  var updatedPlan = readBurstPlan(cwd)
  if updatedPlan.len == 0: updatedPlan = planBody

  for i in 0 ..< workers.len:
    joinThread(workers[i].thread[])
    let outRaw = getS(workers[i].arg[].outcomeJson)
    let o = parseWorkerOutcomeJson(outRaw, workers[i].taskIdx,
                                   workers[i].workerId, workers[i].taskText)
    result.outcomes.add o
    if o.verdict == gvkAbort and result.abortReason.len == 0:
      result.aborted = true
      result.abortReason = "Aborted on task " & $(o.taskIndex + 1) & ": " & o.verdictText
    result.totalUsage.promptTokens += workers[i].arg[].usagePrompt.load(moAcquire).int
    result.totalUsage.completionTokens += workers[i].arg[].usageCompletion.load(moAcquire).int
    result.totalUsage.cachedTokens += workers[i].arg[].usageCached.load(moAcquire).int
    result.totalUsage.reasoningTokens += workers[i].arg[].usageReasoning.load(moAcquire).int
    result.totalUsage.totalTokens += workers[i].arg[].usageTotal.load(moAcquire).int

    # Update checkbox status in `<store>/burst`
    if o.verdict == gvkSatisfied and o.mergeTier != "failed":
      updatedPlan = setBurstTaskStatus(updatedPlan, o.taskIndex, btsDone)
    elif o.verdict != gvkCancelled:
      updatedPlan = setBurstTaskStatus(updatedPlan, o.taskIndex, btsBlocked)

    freeS(workers[i].arg[].profileJson)
    freeS(workers[i].arg[].planBody)
    freeS(workers[i].arg[].baseDir)
    freeS(workers[i].arg[].wsDir)
    freeS(workers[i].arg[].parentDir)
    freeS(workers[i].arg[].policyText)
    freeS(workers[i].arg[].outcomeJson)
    deallocShared(workers[i].arg)
    dealloc(workers[i].thread)

  try:
    writeFile(planPath, updatedPlan)
  except OSError, IOError:
    commitBurstNotice("burst: could not update plan file: " & getCurrentExceptionMsg(), messages)

  # Fold worker usage into main session totals
  if result.totalUsage.totalTokens > 0:
    accountSideCallUsage(session, messages, result.totalUsage, contextWindowFor(p))

  cleanupBurstRunDir(wave)
  if attachedInstanceId() != 0:
    discard setAttachedInstance(0)
    commitBurstNotice("── returned to main (burst wave complete) ──", messages)

  if userAborted and result.aborted:
    result.interrupted = false

# ---------------------------------------------------------------------------
# Phase 1-4 Turn-Boundary Orchestrator (`handleBurstTurnBoundary`)
# ---------------------------------------------------------------------------

const BurstMaxEmptyRetries = 12

proc sendBurstMsg(session: var Session; messages: var JsonNode; msg: JsonNode) =
  session.goalNotified = true
  messages.add msg
  saveSessionReported(session, messages)
  commitTranscriptBytes(
    formatItem(agentPromptItemFor(msg, msg{"content"}.getStr)), true)

proc clearBurstContext(p: Profile; session: var Session;
                       messages: var JsonNode; flailDet: var FlailDetector) =
  archiveAndClearContext(session, messages, DefaultSystemPrompt)
  refreshSystemPrompt(messages, p, session.promptState)
  flailDet = FlailDetector()
  emitFatPromptEvent clearPendingHintEvent()
  emitFatPromptEvent clearBarEvent()
  emitFatPromptEvent setRestingLabelEvent("")
  let divBytes = clearDividerBytes()
  termengine.noteNonMessageTail(divBytes, messages.len)
  commitTranscriptBytes(divBytes, true)
  saveSessionReported(session, messages)

proc runBurstFinalReviewPhase(p: Profile; session: var Session;
                              messages: var JsonNode;
                              cwd, planPath, planDisplay: string;
                              st: var BurstState): CyberBoundaryAction =
  st.phase = bpFinalReview
  saveBurstState(cwd, st)
  let planBody = readBurstPlan(cwd)
  let doc = parseBurstPlan(planBody)
  let anyBlocked = hasBlockedBurstTasks(doc, st.taskOutcomes)
  var fcheck = runBurstFinalVerify(p, st, planBody, anyBlocked)
  var retries = 0
  while true:
    accountSideCallUsage(session, messages, fcheck.usage, contextWindowFor(p))
    if isInterrupted():
      onTurnInterrupted()
      saveSessionReported(session, messages)
      return cbaInterrupt
    if not fcheck.emptyReply: break
    if retries >= BurstMaxEmptyRetries:
      session.goalNotified = false
      commitBurstNotice("no verdict line in the reply - giving up after " &
                        $BurstMaxEmptyRetries & " retries", messages)
      break
    inc retries
    incEmptyRetryLevel()
    if emptyReplyWait():
      saveSessionReported(session, messages)
      onTurnInterrupted()
      return cbaInterrupt
    fcheck = runBurstFinalVerify(p, st, planBody, anyBlocked)

  if not fcheck.ok:
    let why = fcheck.err.strip.splitLines[0]
    emitGoalStep(
      (if why.len > 0: "burst final check unavailable (" & why & ")"
       else: "burst final check unavailable") & ", retrying next turn")
    saveSessionReported(session, messages)
    return cbaDone

  case fcheck.verdict.kind
  of fpvAddTasks:
    if fcheck.verdict.addedTasks.len > 0:
      try:
        writeFile(planPath, appendBurstTasks(planBody, fcheck.verdict.addedTasks))
      except OSError, IOError:
        commitBurstNotice("could not append follow-up tasks: " & getCurrentExceptionMsg(),
                          messages)
        saveSessionReported(session, messages)
        return cbaDone
      inc st.expansionRounds
      st.phase = bpRunning
      saveBurstState(cwd, st)
      let updatedBody = readBurstPlan(cwd)
      let updatedDoc = parseBurstPlan(updatedBody)
      let pending = pendingBurstTaskIndices(updatedDoc)
      if pending.len > 0:
        let waveRes = runBurstWave(p, session, messages, cwd, planPath,
                                   updatedBody, pending)
        for o in waveRes.outcomes:
          recordBurstOutcome(st, o)
        saveBurstState(cwd, st)
        if waveRes.interrupted:
          saveSessionReported(session, messages)
          return cbaInterrupt
        if waveRes.aborted:
          discard retireBurstRun(cwd, BurstAbortedName, waveRes.abortReason)
          session.goalNotified = false
          saveSessionReported(session, messages)
          return cbaDone
        return runBurstFinalReviewPhase(p, session, messages, cwd, planPath,
                                        planDisplay, st)
    discard retireBurstRun(cwd, BurstConfirmedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvSatisfied:
    discard retireBurstRun(cwd, BurstConfirmedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvBlocked:
    discard retireBurstRun(cwd, BurstBlockedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvNone:
    saveSessionReported(session, messages)
    return cbaDone

proc executeBurstWaveAndReview*(p: Profile; session: var Session;
                                messages: var JsonNode;
                                cwd, planPath, planDisplay: string;
                                st: var BurstState): CyberBoundaryAction =
  let planBody = readBurstPlan(cwd)
  let doc = parseBurstPlan(planBody)
  let pending = pendingBurstTaskIndices(doc)
  if pending.len == 0:
    return runBurstFinalReviewPhase(p, session, messages, cwd, planPath,
                                    planDisplay, st)
  st.phase = bpRunning
  saveBurstState(cwd, st)
  let waveRes = runBurstWave(p, session, messages, cwd, planPath, planBody, pending)
  for o in waveRes.outcomes:
    recordBurstOutcome(st, o)
  saveBurstState(cwd, st)
  if waveRes.interrupted:
    saveSessionReported(session, messages)
    return cbaInterrupt
  if waveRes.aborted:
    discard retireBurstRun(cwd, BurstAbortedName, waveRes.abortReason)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  runBurstFinalReviewPhase(p, session, messages, cwd, planPath, planDisplay, st)

proc handleBurstTurnBoundary*(p: Profile; messages: var JsonNode;
                              session: var Session;
                              flailDet: var FlailDetector): CyberBoundaryAction =
  let stepsOut = addr session.goalSteps
  let owedOut = addr session.goalNotified
  let msgsRef = addr messages
  goalStepHook = proc (step: GoalStep) =
    stepLandsInScrollback(stepsOut[], owedOut[], step, msgsRef[].len)
    let stepBytes = goalStepBytes(step)
    termengine.noteNonMessageTail(stepBytes, journalAnchorMessagesLen)
    commitTranscriptBytes(stepBytes, true)
  defer: goalStepHook = nil

  let cwd = if session.cwd.len > 0: session.cwd else: "."
  let planPath = burstPlanPath(cwd)
  let planDisplay = burstPlanDisplayPath(cwd)
  var st = loadBurstState(cwd)
  if not st.active or st.phase == bpInactive:
    session.goalNotified = false
    return cbaDone

  case st.phase
  of bpPlanning:
    let planBody = readBurstPlan(cwd)
    if not fileExists(planPath) or planBody.strip.len == 0:
      sendBurstMsg(session, messages, burstPlanFeedbackPrompt(planDisplay,
        "The burst plan file `" & planDisplay & "` has not been created yet. " &
        "Write `" & planDisplay & "` with ## Background and parallel-safe `- [ ]` " &
        "items under ## Tasks, or ## Rejected recommending `:cyber` if sequential."))
      return cbaContinue
    let verr = validateBurstPlan(planBody, requirePending = true)
    if verr.len > 0:
      sendBurstMsg(session, messages, burstPlanFeedbackPrompt(planDisplay,
        "Plan structure invalid: " & verr & "."))
      return cbaContinue
    let parsedDoc = parseBurstPlan(planBody)
    if parsedDoc.rejected:
      let reason = parsedDoc.rejectReason
      emitGoalStep("Burst rejected — use :cyber instead: " & reason, gvkBlocked)
      discard retireBurstRun(cwd, BurstBlockedName,
                             "Rejected for burst mode (use :cyber): " & reason)
      session.goalNotified = false
      saveSessionReported(session, messages)
      return cbaDone
    let planEvidence = buildGoalEvidence(messages)
    let planDiff = buildSessionDiff(session.readCache, excludePath = planPath)
    var check = runBurstPlanVerify(p, st.prompt, planDisplay, planBody,
                                   planEvidence, planDiff)
    var retries = 0
    while true:
      accountSideCallUsage(session, messages, check.usage, contextWindowFor(p))
      if isInterrupted():
        onTurnInterrupted()
        saveSessionReported(session, messages)
        return cbaInterrupt
      if not check.emptyReply: break
      if retries >= BurstMaxEmptyRetries:
        session.goalNotified = false
        commitBurstNotice("no verdict line in the reply - giving up after " &
                          $BurstMaxEmptyRetries & " retries", messages)
        break
      inc retries
      incEmptyRetryLevel()
      if emptyReplyWait():
        saveSessionReported(session, messages)
        onTurnInterrupted()
        return cbaInterrupt
      check = runBurstPlanVerify(p, st.prompt, planDisplay, planBody,
                                 planEvidence, planDiff)
    if not check.ok:
      let why = check.err.strip.splitLines[0]
      emitGoalStep(
        (if why.len > 0: "burst plan check unavailable (" & why & ")"
         else: "burst plan check unavailable") & ", retrying next turn")
      saveSessionReported(session, messages)
      return cbaDone
    case check.verdict.kind
    of gvkSatisfied:
      clearBurstContext(p, session, messages, flailDet)
      return executeBurstWaveAndReview(p, session, messages, cwd, planPath,
                                       planDisplay, st)
    of gvkFeedback:
      sendBurstMsg(session, messages,
                   burstPlanFeedbackPrompt(planDisplay, check.verdict.feedback))
      return cbaContinue
    of gvkBlocked:
      discard retireBurstRun(cwd, BurstBlockedName,
                             "Burst plan rejected: " & check.verdict.feedback)
      session.goalNotified = false
      saveSessionReported(session, messages)
      return cbaDone
    else:
      saveSessionReported(session, messages)
      return cbaDone

  of bpRunning:
    return executeBurstWaveAndReview(p, session, messages, cwd, planPath,
                                     planDisplay, st)

  of bpFinalReview:
    return runBurstFinalReviewPhase(p, session, messages, cwd, planPath,
                                    planDisplay, st)

  of bpInactive:
    session.goalNotified = false
    return cbaDone

# Install burst boundary hook automatically whenever `burstrunner` is imported.
turns.burstBoundaryHook = handleBurstTurnBoundary
