## Three-tier fully automatic merge ("apply") for parallel burst workers.
##
## Serialized per parent directory by a mutex so workers apply as soon as they
## pass verification without racing on the parent tree:
##
##   Tier 1 (zero tokens): deterministic three-way line merge (`snaplanner`).
##     Clean plans commit atomically to the parent and retire the workspace.
##   Tier 2 (contextless AI side-call): for overlapping text hunks and text
##     add/add conflicts, a fresh toolless side-call receives only the
##     conflicting hunks + task intent and can choose `snap`, `parent`, or
##     synthesize combined lines (`RESOLVE <id> merge` + `<<<MERGE ... MERGE>>>`).
##     Candidate files are reconstructed locally and committed automatically.
##   Tier 3 (tool-using merge micro-agent): if structural conflicts remain
##     (`edit/delete`, `delete/edit`, `binary`, `type`, `mode`) or Tier 2 fails,
##     all non-conflicting ops commit first and a focused tool-using fallback
##     reconciles only the remaining conflicted files in the parent. If even
##     that fails, the worker workspace is preserved so no work is lost.

import std/[algorithm, json, locks, os, strutils, tables]
import std/sha1
import types, ignore, workspace, snaplanner, api

type
  BurstMergeTier* = enum
    bmtNoChanges      ## worker made no changes relative to wave base
    bmtClean          ## Tier 1: deterministic three-way merge, 0 tokens
    bmtSideCall       ## Tier 2: contextless AI side-call resolved conflicts
    bmtAgentFallback  ## Tier 3: tool-using merge micro-agent resolved conflicts
    bmtFailed         ## merge failed; workspace preserved for recovery

  BurstHunkChoiceKind* = enum
    bhcSnap
    bhcParent
    bhcMerge

  BurstHunkDecision* = object
    id*: string
    kind*: BurstHunkChoiceKind
    mergedLines*: seq[string]

  BurstMergeResult* = object
    ok*: bool
    tier*: BurstMergeTier
    appliedFiles*: seq[string]
    resolvedConflicts*: seq[string]
    preservedWorkspace*: string
    usage*: Usage
    error*: string

  BurstMergeSideCallHook* = proc (p: Profile; preamble, prompt: string):
      tuple[ok: bool, text: string, err: string] {.closure.}

  BurstAgentFallbackProc* = proc (parentDir, baseDir, wsDir, taskText: string;
                                  conflicts: seq[PlanConflict];
                                  usage: var Usage):
      tuple[ok: bool, summary: string, err: string] {.closure.}

var burstMergeHook*: BurstMergeSideCallHook = nil
  ## Test seam for Tier 2 contextless side-call merges.

var parentApplyLock: Lock
initLock(parentApplyLock)

const BurstMergePreamble* = """You are resolving three-way merge conflicts for an automated parallel coding merge.
For EVERY conflict id listed in the request, decide how to merge the `snap` side (the worker's task changes) with the `parent` side (already-merged work from sibling tasks).

You have three choices per id:
1. Keep the snap side as-is:
   RESOLVE <id> snap
2. Keep the parent side as-is:
   RESOLVE <id> parent
3. Combine/synthesize BOTH sides into merged lines (prefer this whenever both tasks added independent imports, functions, cases, tests, or edits to the same region):
   RESOLVE <id> merge
   <<<MERGE <id>
   <merged lines here, exact code with original indentation>
   MERGE>>>

Rules:
- Answer EVERY listed id exactly once. Never omit an id and never invent one.
- For `RESOLVE <id> merge`, the lines between `<<<MERGE <id>` and `MERGE>>>` replace the entire conflicted hunk (or entire file for an `add-add:` id). An empty block deletes the region.
- Preserve both tasks' semantics whenever possible; do not silently drop valid sibling changes.
- Output ONLY RESOLVE directives (and their <<<MERGE ... MERGE>>> blocks), no extra prose."""

# ---------------------------------------------------------------------------
# Request builder & reply parser (pure, unit-testable)
# ---------------------------------------------------------------------------

proc addBlock(dst: var string; label: string; lines: openArray[string]) =
  dst.add "  " & label & ":\n"
  if lines.len == 0:
    dst.add "    (nothing)\n"
    return
  for l in lines:
    dst.add "    |"
    if l.endsWith("\n"):
      dst.add l[0 ..< l.len - 1] & "\n"
    else:
      dst.add l & "\\ no newline at end of line\n"

proc splitLinesKeepEndsLocal(s: string): seq[string] =
  var i = 0
  while i < s.len:
    let start = i
    while i < s.len and s[i] != '\n':
      inc i
    if i < s.len: inc i
    result.add s[start ..< i]

proc addAddConflictId*(path: string): string =
  "add-add:" & path

proc buildBurstMergePrompt*(plan: SnapPlan; taskText: string):
    tuple[preamble: string, prompt: string,
          textConflicts: seq[PlanConflict],
          addAddConflicts: seq[PlanConflict],
          unsupported: seq[PlanConflict],
          expectedIds: seq[string]] =
  result.preamble = BurstMergePreamble
  for c in plan.conflicts:
    case c.kind
    of ckTextHunks:
      result.textConflicts.add c
      for h in c.hunks:
        result.expectedIds.add h.id
    of ckAddAdd:
      result.addAddConflicts.add c
      result.expectedIds.add addAddConflictId(c.path)
    else:
      result.unsupported.add c

  var prompt = "Worker task intent (the `snap` side):\n" & taskText.strip & "\n\n"
  prompt.add "Resolve every listed conflict id:\n"
  for c in result.textConflicts:
    prompt.add "\nFile: " & c.path & " (overlapping text edits)\n"
    for h in c.hunks:
      prompt.add "\nId: " & h.id & " (base line " & $(h.baseStart + 1) & ")\n"
      addBlock(prompt, "context before", h.contextBefore)
      addBlock(prompt, "base", h.baseLines)
      addBlock(prompt, "snap", h.snapLines)
      addBlock(prompt, "parent", h.parentLines)
      addBlock(prompt, "context after", h.contextAfter)
  for c in result.addAddConflicts:
    let id = addAddConflictId(c.path)
    prompt.add "\nFile: " & c.path & " (both sides added this new file)\n"
    prompt.add "Id: " & id & "\n"
    let snapText =
      try: readFile(ioPath(plan.workspace / c.path.replace('/', DirSep)))
      except CatchableError: ""
    let parentText =
      try: readFile(ioPath(plan.parent / c.path.replace('/', DirSep)))
      except CatchableError: ""
    addBlock(prompt, "snap (new file)", splitLinesKeepEndsLocal(snapText))
    addBlock(prompt, "parent (new file)", splitLinesKeepEndsLocal(parentText))
  result.prompt = prompt

proc parseBurstMergeReply*(text: string; expectedIds: openArray[string]):
    tuple[ok: bool, decisions: Table[string, BurstHunkDecision], error: string] =
  ## Strictly parse `RESOLVE <id> snap|parent|merge` directives and their
  ## `<<<MERGE <id>` ... `MERGE>>>` synthesized line blocks.
  result.decisions = initTable[string, BurstHunkDecision]()
  var wanted: seq[string] = @[]
  for id in expectedIds:
    wanted.add id

  let rawLines = text.splitLines()
  var i = 0
  while i < rawLines.len:
    let line = rawLines[i].strip
    inc i
    if line.len == 0:
      continue
    if not line.toUpperAscii.startsWith("RESOLVE"):
      continue
    let toks = line.splitWhitespace()
    if toks.len != 3:
      return (false, initTable[string, BurstHunkDecision](),
              "malformed RESOLVE line: " & line)
    let id = toks[1]
    let mode = toks[2].toLowerAscii()
    if id notin wanted:
      return (false, initTable[string, BurstHunkDecision](),
              "unknown conflict id: " & id)
    if result.decisions.hasKey(id):
      return (false, initTable[string, BurstHunkDecision](),
              "duplicate resolution for id: " & id)
    case mode
    of "snap":
      result.decisions[id] = BurstHunkDecision(id: id, kind: bhcSnap)
    of "parent":
      result.decisions[id] = BurstHunkDecision(id: id, kind: bhcParent)
    of "merge":
      # Skip optional blank lines before <<<MERGE <id>
      while i < rawLines.len and rawLines[i].strip.len == 0:
        inc i
      if i >= rawLines.len:
        return (false, initTable[string, BurstHunkDecision](),
                "missing <<<MERGE block for " & id)
      let openLine = rawLines[i].strip
      if not openLine.startsWith("<<<MERGE"):
        return (false, initTable[string, BurstHunkDecision](),
                "expected <<<MERGE " & id & ", got: " & openLine)
      let openRest = openLine["<<<MERGE".len .. ^1].strip
      if openRest.len > 0 and openRest != id:
        return (false, initTable[string, BurstHunkDecision](),
                "<<<MERGE id mismatch: expected " & id & ", got " & openRest)
      inc i
      var merged: seq[string] = @[]
      var closed = false
      while i < rawLines.len:
        if rawLines[i].strip == "MERGE>>>":
          closed = true
          inc i
          break
        merged.add rawLines[i] & "\n"
        inc i
      if not closed:
        return (false, initTable[string, BurstHunkDecision](),
                "unterminated <<<MERGE block for " & id)
      result.decisions[id] = BurstHunkDecision(
        id: id, kind: bhcMerge, mergedLines: merged)
    else:
      return (false, initTable[string, BurstHunkDecision](),
              "invalid choice for " & id & ": " & toks[2])

  for id in wanted:
    if not result.decisions.hasKey(id):
      return (false, initTable[string, BurstHunkDecision](),
              "missing resolution for id: " & id)
  result.ok = true

# ---------------------------------------------------------------------------
# Tier 2 side-call driver
# ---------------------------------------------------------------------------

proc runBurstMergeSideCall(p: Profile; preamble, prompt: string;
                           usage: var Usage):
    tuple[ok: bool, text: string, err: string] =
  sideCallMode = true
  defer: sideCallMode = false
  var convo = newJArray()
  convo.add %*{"role": "system", "content": preamble}
  convo.add %*{"role": "user", "content": prompt}
  var msg: JsonNode
  try:
    msg = callModel(p, convo, usage, 0, toolsOverride = newJArray())
  except ApiError as e:
    return (false, "", e.msg)
  (true, msg{"content"}.getStr(""), "")

proc buildTier2Ops(plan: SnapPlan;
                   textConflicts, addAddConflicts: seq[PlanConflict];
                   decisions: Table[string, BurstHunkDecision]):
    tuple[ok: bool, ops: seq[PlanOp], resolved: seq[string], err: string] =
  var ops = plan.ops
  for c in textConflicts:
    var linesById = initTable[string, seq[string]]()
    for h in c.hunks:
      let d = decisions[h.id]
      case d.kind
      of bhcSnap: linesById[h.id] = h.snapLines
      of bhcParent: linesById[h.id] = h.parentLines
      of bhcMerge: linesById[h.id] = d.mergedLines
    let rec = reconstructResolvedLines(plan, c, linesById)
    if not rec.ok:
      return (false, @[], @[], rec.error)
    result.resolved.add c.path
    var tgt: TargetRecord
    for t in plan.targets:
      if t.path == c.path:
        tgt = t
        break
    if not (rec.hash == tgt.parent.hash and rec.executable == tgt.parent.executable):
      ops.add PlanOp(path: c.path, kind: poWrite, content: rec.content,
                     hash: rec.hash, executable: rec.executable)
  for c in addAddConflicts:
    let id = addAddConflictId(c.path)
    let d = decisions[id]
    var tgt: TargetRecord
    for t in plan.targets:
      if t.path == c.path:
        tgt = t
        break
    var content = ""
    var execBit = tgt.parent.executable or tgt.snap.executable
    case d.kind
    of bhcSnap:
      try:
        content = readFile(ioPath(plan.workspace / c.path.replace('/', DirSep)))
      except CatchableError as e:
        return (false, @[], @[], e.msg)
      execBit = tgt.snap.executable
    of bhcParent:
      try:
        content = readFile(ioPath(plan.parent / c.path.replace('/', DirSep)))
      except CatchableError as e:
        return (false, @[], @[], e.msg)
      execBit = tgt.parent.executable
    of bhcMerge:
      for l in d.mergedLines:
        content.add l
    let h = ($secureHash(content)).toLowerAscii
    result.resolved.add c.path
    if not (h == tgt.parent.hash and execBit == tgt.parent.executable):
      ops.add PlanOp(path: c.path, kind: poWrite, content: content,
                     hash: h, executable: execBit)
  ops.sort(proc (x, y: PlanOp): int = cmp(x.path, y.path))
  result.ok = true
  result.ops = ops

# ---------------------------------------------------------------------------
# Public 3-tier automatic apply entry point
# ---------------------------------------------------------------------------

proc applyBurstWorkspace*(p: Profile; baseDir, wsDir, parentDir: string;
                          policy: SnapshotPolicy; taskText: string;
                          agentFallback: BurstAgentFallbackProc = nil):
    BurstMergeResult =
  ## Fully automatic 3-tier merge of one finished burst worker workspace back
  ## into `parentDir`. Serialized across threads via `parentApplyLock`.
  ##
  ## Callers must NOT hold `parentApplyLock`. On `ok == true`, the caller may
  ## remove `wsDir`; on `ok == false`, `preservedWorkspace` names `wsDir` so
  ## nothing is lost.
  withLock parentApplyLock:
    var plan: SnapPlan
    try:
      plan = planThreeWay(baseDir, wsDir, parentDir, policy)
    except CatchableError as e:
      return BurstMergeResult(ok: false, tier: bmtFailed,
                              preservedWorkspace: wsDir,
                              error: "merge planning failed: " & e.msg)

    if plan.ops.len == 0 and plan.conflicts.len == 0:
      return BurstMergeResult(ok: true, tier: bmtNoChanges)

    let commitOpts = ApplyCommitOptions(parentLockHeld: true, maxAttempts: 2)

    # --- Tier 1: Deterministic 3-way merge (0 tokens) ---
    if plan.conflicts.len == 0:
      let cr = commitSnapApply(wsDir, plan, plan.ops, commitOpts)
      if cr.ok:
        var files: seq[string] = @[]
        for op in cr.applied: files.add op.path
        return BurstMergeResult(ok: true, tier: bmtClean, appliedFiles: files)
      return BurstMergeResult(ok: false, tier: bmtFailed,
                              preservedWorkspace: wsDir,
                              error: "clean apply commit failed: " & cr.error)

    # --- Tier 2: Contextless AI merge side-call (snap / parent / synthesized merge) ---
    let req = buildBurstMergePrompt(plan, taskText)
    var tier2Err = ""
    if req.unsupported.len == 0 and req.expectedIds.len > 0:
      const MaxSideCallAttempts = 2
      var curPrompt = req.prompt
      for attempt in 1 .. MaxSideCallAttempts:
        var callUsage: Usage
        let (callOk, replyText, callErr) =
          if burstMergeHook != nil: burstMergeHook(p, req.preamble, curPrompt)
          else: runBurstMergeSideCall(p, req.preamble, curPrompt, callUsage)
        result.usage.promptTokens += callUsage.promptTokens
        result.usage.completionTokens += callUsage.completionTokens
        result.usage.cachedTokens += callUsage.cachedTokens
        result.usage.reasoningTokens += callUsage.reasoningTokens
        result.usage.totalTokens += callUsage.totalTokens
        if not callOk:
          tier2Err = if callErr.len > 0: callErr else: "merge side call failed"
          break
        let parsed = parseBurstMergeReply(replyText, req.expectedIds)
        if not parsed.ok:
          tier2Err = parsed.error
          curPrompt = req.prompt & "\n\nPrevious reply failed validation (" &
            parsed.error & "). Follow the exact RESOLVE / <<<MERGE format."
          continue
        let built = buildTier2Ops(plan, req.textConflicts, req.addAddConflicts,
                                  parsed.decisions)
        if not built.ok:
          tier2Err = built.err
          break
        let cr = commitSnapApply(wsDir, plan, built.ops, commitOpts)
        if cr.ok:
          var files: seq[string] = @[]
          for op in cr.applied: files.add op.path
          result.ok = true
          result.tier = bmtSideCall
          result.appliedFiles = files
          result.resolvedConflicts = built.resolved
          return result
        tier2Err = "resolved apply commit failed: " & cr.error
        break
    else:
      var names: seq[string] = @[]
      for c in req.unsupported:
        names.add c.path & " (" & conflictKindLabel(c.kind) & ")"
      tier2Err = "structural conflict(s): " & names.join(", ")

    # --- Tier 3: Tool-using merge micro-agent fallback ---
    # First land all clean non-conflicting ops so Tier 3 only reconciles the
    # genuinely conflicted paths.
    var cleanFiles: seq[string] = @[]
    if plan.ops.len > 0:
      let crClean = commitSnapApply(wsDir, plan, plan.ops, commitOpts)
      if not crClean.ok:
        result.ok = false
        result.tier = bmtFailed
        result.preservedWorkspace = wsDir
        result.error = "failed committing non-conflicting ops before Tier 3 (" &
          crClean.error & "); Tier 2 reason: " & tier2Err
        return result
      for op in crClean.applied:
        cleanFiles.add op.path

    if agentFallback != nil:
      var fbUsage: Usage
      let fb = agentFallback(parentDir, baseDir, wsDir, taskText,
                             plan.conflicts, fbUsage)
      result.usage.promptTokens += fbUsage.promptTokens
      result.usage.completionTokens += fbUsage.completionTokens
      result.usage.cachedTokens += fbUsage.cachedTokens
      result.usage.reasoningTokens += fbUsage.reasoningTokens
      result.usage.totalTokens += fbUsage.totalTokens
      if fb.ok:
        var resolved: seq[string] = @[]
        for c in plan.conflicts:
          resolved.add c.path
          if c.path notin cleanFiles:
            cleanFiles.add c.path
        result.ok = true
        result.tier = bmtAgentFallback
        result.appliedFiles = cleanFiles
        result.resolvedConflicts = resolved
        return result
      result.ok = false
      result.tier = bmtFailed
      result.preservedWorkspace = wsDir
      result.error =
        (if fb.err.len > 0: "merge agent fallback failed: " & fb.err
         else: "merge agent fallback failed") &
        (if tier2Err.len > 0: " (Tier 2: " & tier2Err & ")" else: "")
      return result

    result.ok = false
    result.tier = bmtFailed
    result.preservedWorkspace = wsDir
    result.error =
      if tier2Err.len > 0: tier2Err
      else: "unresolved merge conflicts (no Tier 3 fallback configured)"
