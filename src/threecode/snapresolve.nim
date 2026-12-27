## Provider-assisted resolution of conflicting text hunks for snapshot
## apply.
##
## `snaplanner.nim` stays pure; this module is the only place where a
## snapshot apply talks to a model, and it does so in one toolless side
## call — the same shape as the goal verifier in `goal.nim`/`api.nim`:
## its own fresh message list, `sideCallMode` so the prose never paints
## as a live reply, an empty tool roster and no session mutation.
##
## The call runs while the session is still inside the snap and before
## the parent directory lock is taken, so a second process can hold the
## parent meanwhile. The model never writes file content: it answers
## with one choice per hunk id, and the candidate bytes are reconstructed
## locally from the plan's own captured lines (`reconstructResolved`),
## then shown for explicit user approval. Binary, type, mode, add/add
## and edit/delete conflicts are refused before any call.

import std/[algorithm, json, strutils, tables]
import threecode/[api, snaplanner, types]

const ResolvePreamble* =
  "You resolve overlapping three-way merge conflicts line by line. " &
  "For every hunk id listed in the request, choose the side whose lines " &
  "should win for that hunk and reply with exactly one line per hunk id: " &
  "\"RESOLVE <hunk id> snap\" or \"RESOLVE <hunk id> parent\". " &
  "Never write file content, never omit a hunk id and never invent one. " &
  "Output only RESOLVE lines, one per hunk id, and nothing else."
  ## System message of the resolution side call.

type
  HunkChoice* = enum
    hcSnap   ## keep the snap side's lines for this hunk
    hcParent ## keep the parent side's lines for this hunk

  HunkDecision* = object
    ## One validated choice for one hunk id.
    hunkId*: string
    choice*: HunkChoice

  FileCandidate* = object
    ## The locally reconstructed candidate bytes for one conflicted file.
    path*: string
    content*: string
    hash*: string
    executable*: bool
    decisions*: seq[HunkDecision]

  ResolveOutcome* = enum
    roClean       ## no conflict at all: no model call was made
    roProposed    ## every text hunk resolved; candidates await approval
    roRefused     ## an unsupported conflict kind blocks the merge
    roInterrupted ## cancelled before or during inference
    roMalformed   ## the reply did not validate against the hunk ids
    roCallFailed  ## the provider side call itself failed

  ConflictResolution* = object
    ## Everything a resolver produced. `ok` is true only for `roClean`
    ## and `roProposed`; `ops` is the complete candidate batch for the
    ## parent (the plan's own operations plus one write per resolved
    ## file) and is only meaningful when `ok` is true. Nothing in here
    ## has touched either tree.
    ok*: bool
    outcome*: ResolveOutcome
    error*: string
    plan*: SnapPlan
    files*: seq[FileCandidate]
    ops*: seq[PlanOp]
    refused*: seq[PlanConflict]
    usage*: Usage

# ---------------------------------------------------------------------------
# Request
# ---------------------------------------------------------------------------

proc addLineBlock(prompt: var string; label: string;
                  lines: openArray[string]) =
  prompt.add "  " & label & ":\n"
  if lines.len == 0:
    prompt.add "    (nothing)\n"
    return
  for l in lines:
    prompt.add "    |"
    if l.endsWith("\n"):
      prompt.add l[0 ..< l.len - 1] & "\n"
    else:
      prompt.add l & "\\ no newline at end of line\n"

proc buildResolveRequest*(plan: SnapPlan):
    tuple[preamble: string, prompt: string] =
  ## The complete side-call payload: only the conflicting hunks, their
  ## ids, their two sides and the captured base context. No unrelated
  ## parent (or snap) content is included.
  result.preamble = ResolvePreamble
  var prompt = "Resolve each conflicting text hunk by choosing the snap " &
    "side or the parent side.\n"
  for c in plan.conflicts:
    if c.kind != ckTextHunks:
      continue
    prompt.add "\nFile: " & c.path & "\n"
    for h in c.hunks:
      prompt.add "\nHunk " & h.id & " (base line " & $(h.baseStart + 1) &
        ")\n"
      addLineBlock(prompt, "context before", h.contextBefore)
      addLineBlock(prompt, "base", h.baseLines)
      addLineBlock(prompt, "snap", h.snapLines)
      addLineBlock(prompt, "parent", h.parentLines)
      addLineBlock(prompt, "context after", h.contextAfter)
  result.prompt = prompt

# ---------------------------------------------------------------------------
# Reply validation
# ---------------------------------------------------------------------------

proc parseResolveReply*(text: string; expectedIds: openArray[string]):
    tuple[ok: bool; decisions: seq[HunkDecision]; error: string] =
  ## Strict validation against the plan's hunk ids: every expected id
  ## must be answered exactly once with `snap` or `parent`, and no
  ## unknown id is accepted. Ordinary prose lines around the RESOLVE
  ## lines are ignored; a malformed RESOLVE line is an error.
  var wanted: seq[string] = @[]
  for id in expectedIds:
    wanted.add id
  var chosen = initTable[string, HunkChoice]()
  for rawLine in text.splitLines():
    let line = rawLine.strip
    if line.len == 0:
      continue
    if not line.toUpperAscii.startsWith("RESOLVE"):
      continue
    let toks = line.splitWhitespace()
    if toks.len != 3:
      return (false, @[], "malformed resolution line: " & line)
    let id = toks[1]
    let choiceText = toks[2].toLowerAscii()
    var choice: HunkChoice
    case choiceText
    of "snap": choice = hcSnap
    of "parent": choice = hcParent
    else:
      return (false, @[], "invalid resolution choice for hunk " & id &
        ": " & toks[2])
    if id notin wanted:
      return (false, @[], "unknown hunk id in reply: " & id)
    if chosen.hasKey(id):
      return (false, @[], "duplicate resolution for hunk " & id)
    chosen[id] = choice
  var decisions: seq[HunkDecision] = @[]
  for id in wanted:
    if not chosen.hasKey(id):
      return (false, @[], "missing resolution for hunk " & id)
    decisions.add HunkDecision(hunkId: id, choice: chosen[id])
  (true, decisions, "")

# ---------------------------------------------------------------------------
# Side call
# ---------------------------------------------------------------------------

var resolveHook*: proc (p: Profile, preamble, prompt: string):
    tuple[ok: bool, text: string, err: string] {.closure.} = nil
  ## Test seam, same shape as `goalCheckHook`: when set, the resolution
  ## side call goes here with exactly what would go on the wire and the
  ## recording stub returns its canned reply.

proc runResolveSideCall*(p: Profile, preamble, prompt: string;
    usage: var Usage): tuple[ok: bool, text: string, err: string] =
  ## Toolless resolution side call: a fresh conversation (its own
  ## message list, the resolve preamble, an empty roster so the provider
  ## offers nothing), one model call, no session mutation.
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

# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------

proc resolveSnapPlan*(p: Profile; plan: SnapPlan;
    cancelled: proc (): bool {.gcsafe.} = nil): ConflictResolution =
  ## Resolve a plan's conflicting text hunks through the active provider
  ## and reconstruct candidate files locally. Clean plans make no call;
  ## any unsupported conflict refuses the whole plan before any call;
  ## interruption, a failed call or a reply that does not validate
  ## against the hunk ids yields `ok = false` with no candidate ops.
  ## Nothing is written to either tree and no lock is taken.
  result.plan = plan
  var unsupported: seq[PlanConflict] = @[]
  var textConflicts: seq[PlanConflict] = @[]
  for c in plan.conflicts:
    if c.kind == ckTextHunks:
      textConflicts.add c
    else:
      unsupported.add c
  if unsupported.len > 0:
    result.outcome = roRefused
    result.refused = unsupported
    var names: seq[string] = @[]
    for c in unsupported:
      names.add c.path & " (" & conflictKindLabel(c.kind) & ")"
    result.error = "unsupported conflict" &
      (if unsupported.len > 1: "s: " else: ": ") & names.join(", ")
    return
  if textConflicts.len == 0:
    result.ok = true
    result.outcome = roClean
    result.ops = plan.ops
    return
  if cancelled != nil and cancelled():
    result.outcome = roInterrupted
    result.error = "resolution cancelled"
    return
  let req = buildResolveRequest(plan)
  var usage: Usage
  let (callOk, text, err) =
    if resolveHook != nil: resolveHook(p, req.preamble, req.prompt)
    else: runResolveSideCall(p, req.preamble, req.prompt, usage)
  if not callOk:
    result.outcome = roCallFailed
    result.error = if err.len > 0: err else: "resolution side call failed"
    return
  if cancelled != nil and cancelled():
    result.outcome = roInterrupted
    result.error = "resolution cancelled"
    return
  var expected: seq[string] = @[]
  for c in textConflicts:
    for h in c.hunks:
      expected.add h.id
  let parsed = parseResolveReply(text, expected)
  if not parsed.ok:
    result.outcome = roMalformed
    result.error = parsed.error
    return
  var choiceById = initTable[string, HunkChoice]()
  for d in parsed.decisions:
    choiceById[d.hunkId] = d.choice
  var ops = plan.ops
  var files: seq[FileCandidate] = @[]
  for c in textConflicts:
    var sides = initTable[string, HunkSide]()
    for h in c.hunks:
      sides[h.id] = if choiceById[h.id] == hcSnap: hsSnap else: hsParent
    let rec = reconstructResolved(plan, c, sides)
    if not rec.ok:
      result.outcome = roMalformed
      result.error = rec.error
      result.files = @[]
      result.ops = @[]
      return
    var cand = FileCandidate(path: c.path, content: rec.content,
      hash: rec.hash, executable: rec.executable)
    for h in c.hunks:
      cand.decisions.add HunkDecision(hunkId: h.id,
        choice: choiceById[h.id])
    files.add cand
    var tgt: TargetRecord
    for t in plan.targets:
      if t.path == c.path:
        tgt = t
        break
    if not (rec.hash == tgt.parent.hash and
        rec.executable == tgt.parent.executable):
      ops.add PlanOp(path: c.path, kind: poWrite, content: rec.content,
        hash: rec.hash, executable: rec.executable)
  ops.sort(proc (x, y: PlanOp): int = cmp(x.path, y.path))
  result.ok = true
  result.outcome = roProposed
  result.files = files
  result.ops = ops
  result.usage = usage

# ---------------------------------------------------------------------------
# Proposal and approval
# ---------------------------------------------------------------------------

proc renderResolutionProposal*(res: ConflictResolution): string =
  ## The proposal shown to the user for explicit approval: every
  ## conflicting hunk with its two sides and the chosen side, then the
  ## reconstructed candidate summary per file.
  if res.outcome != roProposed or not res.ok:
    return ""
  result = "proposed resolutions:\n"
  for fc in res.files:
    result.add "  " & fc.path & "\n"
    for d in fc.decisions:
      for c in res.plan.conflicts:
        if c.kind != ckTextHunks or c.path != fc.path:
          continue
        for h in c.hunks:
          if h.id != d.hunkId:
            continue
          result.add "    hunk " & h.id & " (base line " &
            $(h.baseStart + 1) & ") -> " &
            (if d.choice == hcSnap: "snap" else: "parent") & "\n"
          addLineBlock(result, "base", h.baseLines)
          addLineBlock(result, "snap", h.snapLines)
          addLineBlock(result, "parent", h.parentLines)
    var opLine = "    candidate: " & $fc.content.len & " bytes, sha1 " &
      fc.hash
    if fc.executable:
      opLine.add " (executable)"
    result.add opLine & "\n"

proc resolutionHasChoice*(res: ConflictResolution): bool =
  ## True when the proposed resolution actually offers something to choose:
  ## at least one conflicting hunk whose two sides differ in content. When
  ## every hunk spells the same text on both sides the resolution has only
  ## one possible outcome, so it is never shown as a proposal and never
  ## gated on confirmation — the caller commits it straight away.
  if res.outcome != roProposed or not res.ok: return false
  for c in res.plan.conflicts:
    if c.kind != ckTextHunks: continue
    for h in c.hunks:
      if h.snapLines != h.parentLines: return true
  false

proc approveResolution*(res: ConflictResolution;
    ask: proc (proposal: string): bool {.closure.}): bool =
  ## The explicit approval gate. Only a `roProposed` resolution with
  ## reconstructed candidates is ever shown, and only a true answer
  ## approves applying the candidate operations; anything else approves
  ## nothing and the caller leaves both trees alone.
  if res.outcome != roProposed or not res.ok or res.files.len == 0:
    return false
  ask(renderResolutionProposal(res))
