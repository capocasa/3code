
## Turn lifecycle orchestration.
##
## This module is the high-level place where model calls, tool calls,
## transcript commits and fat-prompt transitions meet.
## `api.nim` should stay transport/protocol focused; visual consequences of
## model/tool progress should flow through this layer.

import std/[algorithm, json, os, sequtils, sets, strformat, strutils, tables,
  terminal, times]
when defined(posix):
  import std/posix except Time
when defined(windows):
  import std/winlean
import runtime
import types, util, instance, prompts, session, compact, config, actions, api, plugins,
  display, fatprompt, streamexec, toolstream, transcript, images, screen,
  splice
from shell import bashMutationPath
from web import validateWebUrl
when defined(windows):
  from shell import literalWriteTarget
from minline import keyLabel
import snap
import snapthread
import snapselect
import cwdtrans
import sandbox
import sandboxcmd
import tabtitle
import goal
import cyber
import engine as termengine

const
  FlailMaxEscalations* = 3   ## three recovery attempts, fourth flagged call aborts
  FlailWindowSize* = 8       ## how many recent call fingerprints to remember
  FlailSpacedThreshold* = 3  ## failing repeats of one call at any spacing flag on this occurrence
  FlailStreakMin* = 9        ## ring size: the last N same-tool calls decide the streak signal
  FlailStreakArm* = 12       ## same-tool run length before the streak signal is even considered
  FlailStreakJaccard* = 0.5  ## avg pairwise token overlap the ring must reach to flag
  FlailStreakNearDup* = 0.8  ## pairwise Jaccard at which two ring calls count as near-duplicates
  FlailStreakCluster* = 4    ## near-duplicates forming a tight repeat cluster flag on their own
  FlailStreakStale* = 4      ## consecutive results adding no new output line before the streak can flag
  FlailSeenLinesMax* = 4096  ## per-run output-line memory cap; past it the epoch restarts empty
  MaxEmptyRetries = 12

type
  FlailVerdict* = enum
    fvOk        ## not a loop; plain run
    fvEscalate  ## loop: run the tool anyway, note rides on the result
    fvAbort     ## still looping after all escalations: run this call,
                ## then abort the turn

  FlailDetector* = object
    ## Detects agentic doom loops cheaply, in the harness, spending zero
    ## tokens on detection. Four complementary signals over a bounded window
    ## of recent calls:
    ##
    ## 1. Repetition: a fingerprint (name + args) recurring within the last
    ##    `FlailWindowSize` calls catches A-B-A-B cycles, not just identical
    ##    back-to-back calls. Repeats of the *identical consecutive* call
    ##    escalate fastest; spaced repeats need more occurrences.
    ## 2. No progress: a call that failed before (recorded per fingerprint
    ##    via `noteResult`) and keeps recurring in the window is a stuck
    ##    cycle even when other calls interleave; an immediately retried
    ##    no-op mutation counts heaviest. Calls whose results succeed are
    ##    only judged on identical-consecutive repetition, so a
    ##    legitimately idempotent poll (re-check output that changes) is
    ##    never falsely flagged.
    ## 4. Stuck streak: the last `FlailStreakMin` calls to the same tool are
    ##    mostly the same call, and the run is at least `FlailStreakArm` long.
    ##    Mostly-same means either ring-wide overlap (average pairwise token
    ##    Jaccard >= `FlailStreakJaccard`) or a tight cluster of
    ##    `FlailStreakCluster` near-duplicates. Sharing one keyword is
    ##    deliberately not enough: recorded sessions show varied work on one
    ##    project or host shares boilerplate tokens across every call. A call
    ##    sharing no distinctive token with the ring's consensus is a subject
    ##    change, not a cosmetic variant, and empties the ring: an
    ##    uninterrupted run of near-duplicates is required to build one.
    ##
    ## Recovery uses a graduated ladder of injected messages, because field
    ## reports on GLM 5.x loops (zai-org/GLM-5#116) show a plain "be careful"
    ## warning does not break the loop: the model's thinking is already
    ## careful, it is the emission channel that is stuck. What works is
    ## forcing a change in the *shape* of the call, so the middle rung of
    ## the ladder demands exactly that before the final warning.
    ##
    ## Each escalation fires once per model batch: models that emit many
    ## tool calls in one response get one nudge per response, never a
    ## whole ladder inside a single batch. A flagged call in a later batch
    ## after the last escalation aborts the turn. A genuinely novel call
    ## resets the ladder.
    window*: seq[string]      ## recent fingerprints, oldest first, <= FlailWindowSize
    escalations*: int
    lastNoProgress*: bool     ## did the previous executed call report no change?
    progress*: Table[string, bool]  ## last result per fingerprint; false = no change
    streakName*: string       ## tool name of the current same-tool run
    streakLen*: int           ## length of the current same-tool run
    streakTokens*: seq[HashSet[string]]  ## ring of per-call distinctive tokens
    staleStreak*: int         ## consecutive executed streak calls that added no new output line
    lastResultFresh*: bool    ## the previous executed call's result added a new output line
    seenLines*: HashSet[string]  ## output lines (normalized) already delivered in this run
    flaggedInBatch*: bool     ## a loop already fired in this model batch (one rung per batch)

proc canonicalJson(node: JsonNode): string =
  ## Stable serialization with sorted object keys, so key-order variants of
  ## the same call fingerprint identically. Models re-emitting "the same
  ## call" from memory often reshuffle keys; raw-string comparison would
  ## treat those as different calls and miss the loop.
  case node.kind
  of JObject:
    var keys: seq[string]
    for k in node.fields.keys: keys.add k
    keys.sort
    result = "{"
    for i, k in keys:
      if i > 0: result.add ","
      result.add escapeJson(k)
      result.add ":"
      result.add canonicalJson(node.fields[k])
    result.add "}"
  of JArray:
    result = "["
    for i, e in node.elems:
      if i > 0: result.add ","
      result.add canonicalJson(e)
    result.add "]"
  else:
    result = $node

proc fingerprint(name, argsStr: string): string =
  var canonical = argsStr
  if argsStr.len > 0:
    try:
      let node = parseJson(argsStr)
      # `read` of an image ignores offset/limit (the budget encoder
      # delivers the same bytes whatever window was asked for), so those
      # args don't change the work: key the fingerprint on the path alone
      # and a run of reads varying only the window compares as the same
      # call, which the ordinary repeat signals flag.
      if "read" in name.toLowerAscii:
        let p = node{"path"}.getStr("")
        if p.len > 0 and isImagePath(p):
          canonical = canonicalJson(%*{"path": p})
        else:
          canonical = canonicalJson(node)
      else:
        canonical = canonicalJson(node)
    except CatchableError:
      discard
  name & "\x1f" & canonical

proc isMutating(name: string): bool =
  ## Only mutating tools participate in the no-progress signal. Name match is
  ## on the wire tool name (what the model emitted), kept loose so it works
  ## across providers' naming.
  let n = name.toLowerAscii
  n in ["write", "patch", "edit", "apply_patch", "applypatch", "write_file",
        "edit_file", "str_replace", "str_replace_editor", "create_file"]

proc tokenify(s: var string, outSet: var HashSet[string]) =
  ## Strip a leading `cd <dir> &&` or `ssh [user@]host` remote-exec prefix,
  ## split into tokens, trim punctuation, normalize digits to '#', keep
  ## tokens of length >= 6.
  ## The ssh strip matters because a remote session bakes the host and the
  ## remote working directory into every command; without it the host token
  ## is the one thing a whole run of ssh calls shares and the streak signal
  ## reads connection boilerplate as a probing theme.
  for _ in 0 ..< 4:
    var stripped = false
    s = s.strip(leading = true, trailing = false)
    if s.startsWith("cd "):
      let rest = s[3 ..^ 1]
      let sp = rest.find(" && ")
      if sp > 0:
        s = rest[sp + 4 ..^ 1]
        stripped = true
    if s.startsWith("ssh "):
      let rest = s[4 ..^ 1]
      let sp = rest.find(' ')
      s = if sp > 0: rest[sp + 1 ..^ 1] else: ""
      while s.len > 0 and s[0] in {' ', '\'', '"'}: s = s[1 ..^ 1]
      stripped = true
    if not stripped: break
  for tok in s.splitWhitespace():
    var t = tok
    while t.len > 0 and not (t[0].isAlphanumeric or t[0] == '_'):
      t = t[1 ..^ 1]
    while t.len > 0 and not (t[^1].isAlphanumeric or t[^1] == '_'):
      t = t[0 ..< t.len - 1]
    if t.len < 6: continue
    var norm = ""
    var letters = 0
    for ch in t:
      if ch.isDigit: norm.add '#'
      else:
        norm.add ch
        if ch.isAlphaAscii: inc letters
    # Addresses are not intent. A token that is mostly digits and
    # punctuation (line ranges, versions, pids: `40,140p`, `2.2.10`)
    # normalizes to `##,###p`-shaped filler, and filler made four
    # *different* sed ranges over one file read as one near-duplicate
    # cluster (20260921 stefani session). Tokens need real words.
    if letters < 3: continue
    outSet.incl norm

proc collectValues(node: JsonNode, outSet: var HashSet[string]) =
  case node.kind
  of JObject:
    for v in node.fields.values: collectValues(v, outSet)
  of JArray:
    for e in node.elems: collectValues(e, outSet)
  of JString:
    var s = node.str
    tokenify(s, outSet)
  else:
    discard

proc distinctiveTokens(argsStr: string): HashSet[string] =
  ## Tokens likely to carry the *intent* of a call, as opposed to shell
  ## grammar, cwd boilerplate, argument-key names or universal flags.
  ## Used only by the streak signal: a long run of same-tool calls all
  ## carrying one distinctive token is probing the same thing over and
  ## over. Only JSON string *values* are tokenized (the keys - command,
  ## path, search - would otherwise be the persistent "theme" of every
  ## call). A leading `cd <dir> &&` or `ssh [user@]host` prefix is stripped
  ## from each value so a persistent working directory or connection target
  ## cannot masquerade as the theme.
  ## Digits are normalized away so counters do not mask similarity, and
  ## tokens that carry almost no letters (line ranges, versions, pids)
  ## are dropped outright as addresses rather than intent; tokens shorter
  ## than 6 chars are dropped because short tokens are usually flags,
  ## paths' common words or shell keywords.
  try:
    collectValues(parseJson(argsStr), result)
  except CatchableError:
    var s = argsStr
    tokenify(s, result)

proc streakRingStuck(ring: seq[HashSet[string]]): bool =
  ## True when the ring is mostly the same call, in either of two shapes:
  ## ring-wide overlap (average pairwise token Jaccard >=
  ## `FlailStreakJaccard`, the emission-stuck loop where every call is a
  ## cosmetic variant of the last) or a tight cluster (`FlailStreakCluster`
  ## calls each >= `FlailStreakNearDup` similar to a common member, the doom
  ## loop that hammers one near-identical probe amid other variation).
  ##
  ## Sets with fewer than two distinctive tokens never count as similar:
  ## one shared token is the *subject* of a probe (the file being read)
  ## and says nothing about intent, yet two such sets compare at Jaccard
  ## 1.0. Counting them made a healthy file-inspection run (tail, sed,
  ## wc over one transcript, 20260921 stefani session) read as a tight
  ## near-duplicate cluster. Sparse pairs contribute 0 to the average
  ## and never form near-duplicates; a true repeat of a sparse call is
  ## still caught by the fingerprint signals, which don't need tokens.
  if ring.len < 2: return false
  var total = 0.0
  var pairs = 0
  var cluster = 1
  for i in 0 ..< ring.len:
    var near = 0
    for j in 0 ..< ring.len:
      if j == i: continue
      let sparse = ring[i].len < 2 or ring[j].len < 2
      let u = (ring[i] + ring[j]).len
      let jac = if sparse or u == 0: 0.0
                else: (ring[i] * ring[j]).len.float / u.float
      if jac >= FlailStreakNearDup: inc near
      if j > i:
        total += jac
        inc pairs
    if near + 1 > cluster: cluster = near + 1
  total / pairs.float >= FlailStreakJaccard or cluster >= FlailStreakCluster

proc ringConsensus(ring: seq[HashSet[string]]): HashSet[string] =
  ## Tokens carried by at least half the ring members: the subject the
  ## current streak is about. Half rather than all so one deviation inside
  ## a doom loop cannot erase the theme the ring is judged on, and
  ## narration tokens (prose `#` comments baked into commands) cannot
  ## extend the subject: a comment mentioning "version" on a `git
  ## describe` call does not make that call about the pytest ring it
  ## interrupted (20260930 astropy session).
  var counts: CountTable[string]
  for s in ring:
    for t in s: counts.inc(t)
  for t, n in counts:
    if 2 * n >= ring.len: result.incl t

proc countInWindow(det: FlailDetector, fp: string): int =
  for w in det.window:
    if w == fp: inc result

proc normalizeOutLine(line: string): string =
  ## One output line reduced for the staleness memory: whitespace collapsed,
  ## digits normalized, so counters, timings, pids and progress lines that
  ## differ only in numbers compare equal (a doom loop re-running one command
  ## reads stale even when its output carries fresh numbers).
  for ch in line.strip():
    if ch.isDigit: result.add '#'
    elif ch in Whitespace:
      if result.len == 0 or result[^1] != ' ': result.add ' '
    else:
      result.add ch

proc noteResult*(det: var FlailDetector, name, argsStr: string, madeChange: bool,
                 output = "") =
  ## Record whether the just-executed call actually changed anything. Called
  ## after execution with the tool's own verdict (exit code 0 vs failure)
  ## and its full output. Read-only tools pass madeChange=true so they never
  ## arm the no-progress signal. The per-fingerprint record powers the
  ## spaced-repeat signal: a call that failed before and keeps coming
  ## back inside the window is a stuck cycle even when other calls
  ## interleave. The output feeds the streak signal's staleness arm:
  ## consecutive results that add no new line are a run going nowhere.
  det.lastNoProgress = isMutating(name) and not madeChange
  let fp = fingerprint(name, argsStr)
  let isRepeat = fp in det.progress  # sampled before recording this sighting
  det.progress[fp] = madeChange

  # Staleness memory for the streak signal. A NOVEL call is fresh by
  # definition: it asks a question this run has not asked (a new window,
  # a new file, a new flag) and whatever comes back - matches, a repeated
  # line shape from another window, or nothing at all - is new information
  # about that question. Only a REPEATED call can re-deliver: same
  # question, same answer (20261007T100839 mistral session, second
  # incident: a fixed grep walked over successive windows armed the
  # stale streak through no-match windows (empty output) and windows
  # whose whole yield was a header shape an earlier window had already
  # shown; every call probed a new window). A repeat is fresh only when
  # its output adds a line this run has not delivered before.
  var fresh = not isRepeat
  for line in output.splitLines():
    let n = normalizeOutLine(line)
    if n.len == 0: continue
    if n notin det.seenLines:
      fresh = true
      det.seenLines.incl n
  if det.seenLines.len > FlailSeenLinesMax:
    det.seenLines.clear()
  det.lastResultFresh = fresh
  if fresh:
    det.staleStreak = 0
  else:
    inc det.staleStreak

proc observeCall*(det: var FlailDetector, name, argsStr: string): FlailVerdict =
  ## Record one tool call and decide what to do with it. Called once per
  ## tool call before execution; `argsStr` is the raw arguments JSON so
  ## key-order variants of the same call compare equal only when the model
  ## emits them identically (good enough for a loop detector).
  let fp = fingerprint(name, argsStr)
  let seen = det.countInWindow(fp)
  let consecutive = det.window.len > 0 and det.window[^1] == fp

  # Streak signal state: a ring of the last FlailStreakMin same-tool
  # calls and the distinctive tokens each carried. A switch to a different
  # tool empties the ring; so does a subject change: a call sharing no
  # distinctive token with the ring's consensus is genuinely different
  # work, not a cosmetic variant of the ring's theme, and the ring
  # restarts empty (20260930 astropy session: pytest retries cycling
  # capture tails interleaved with version-file reads read as one
  # near-duplicate cluster because the varying tails fall under the token
  # minimum). Restarting, not disarming: the ring refills from the next
  # same-theme call, so an uninterrupted doom loop still fires, only
  # delayed while genuinely different work keeps interrupting it. Calls
  # with no distinctive tokens at all are inert: they neither fill nor
  # purge, so a doom loop sprinkling `ls` between probes cannot dodge the
  # signal that way. The ring only starts filling at FlailStreakArm calls
  # into the run, so a healthy burst of same-tool iteration (compile,
  # read, tweak, test) shorter than that never arms the signal at all.
  var toks = distinctiveTokens(argsStr)
  # Screenshot calls carry no argument tokens (no path, no command), so
  # the streak signal would be blind to a capture doom loop; a fixed
  # synthetic token pair makes any long run of them read as one theme
  # even when the args vary. Two tokens, not one: a single-token set is
  # the sparse subject case the ring similarity math rightly ignores.
  if name == "screenshot":
    toks.incl "tool:screenshot"
    toks.incl "tool:capture"
  if det.streakName != name:
    det.streakName = name
    det.streakLen = 0
    det.streakTokens = @[]
    det.staleStreak = 0
    det.seenLines.clear()
  inc det.streakLen
  if det.streakLen >= FlailStreakArm:
    if toks.len > 0:
      if det.streakTokens.len > 0 and
          (ringConsensus(det.streakTokens) * toks).len == 0:
        det.streakTokens = @[]
      else:
        det.streakTokens.add toks
        if det.streakTokens.len > FlailStreakMin:
          det.streakTokens.delete 0
  # The staleness arm: token shape alone cannot tell a scan from a loop,
  # because a fixed query walked over successive windows of one subject
  # tokenizes every call identically. Results can: a scan delivers a new
  # window's lines every call, a loop re-delivers what the model has
  # already seen. Only a run whose last FlailStreakStale results added no
  # new output line may flag (20261007T100839 mistral session).
  let stuckStreak = det.streakTokens.len == FlailStreakMin and
    det.staleStreak >= FlailStreakStale and
    streakRingStuck(det.streakTokens)

  # Push onto the bounded window.
  det.window.add fp
  if det.window.len > FlailWindowSize:
    det.window.delete 0

  # Flag this call as a loop on any of four signals:
  #
  # 1. Identical consecutive repeat: the model re-emitted the exact call it
  #    just made. Strongest signal; flags on the first repeat. This is the
  #    classic GLM identical-call loop and the cheap MTP-duplication case.
  #    Progress-gated: if the first call's result delivered a new output
  #    line, the repeat is a legitimate poll and is not flagged.
  # 2. No-progress re-try: the previous mutating call made no change
  #    (`lastNoProgress`) AND the model is re-trying a call it already made
  #    in this window.
  # 3. Spaced failing repeat: this exact call failed before (per-fingerprint
  #    record from `noteResult`) and this is at least its third sighting in
  #    the window. Catches A-B-A-B cycles of *failing* calls that signal 1
  #    misses because the calls interleave. A spaced cycle of *successful*
  #    calls (re-run a test, re-check output) is legitimate polling and is
  #    never flagged; progress distinguishes a stuck loop from a poll.
  # 4. Stuck streak: the last FlailStreakMin calls were all to the same
  #    tool and are mostly the same call (ring-wide overlap or a tight
  #    near-duplicate cluster, see streakRingStuck), the same-tool run
  #    is at least FlailStreakArm long, and the last FlailStreakStale
  #    results added no new output line. Catches emission-stuck loops
  #    whose calls are cosmetic variants of each other; the arm gate
  #    keeps short healthy bursts of same-command-prefix iteration out,
  #    and the staleness arm keeps systematic scans out - one fixed query
  #    walked over successive windows of a file tokenizes every call
  #    identically but delivers fresh lines each time, which is progress,
  #    not a loop.
  # Signal 1 is progress-gated like signals 3 and 4: an identical
  # consecutive repeat whose previous result delivered a new output line is
  # a legitimate poll (20261123T121757: `sleep 570; tail -1 build.log`
  # re-run while a compile ground forward, fresh progress line each time),
  # not a stuck emission. A repeat over a stale result - or with no result
  # observed yet, the unit-test path and the first call of a run - flags
  # exactly as before.
  let consecutiveStuck = consecutive and not det.lastResultFresh
  let knownFailing = not det.progress.getOrDefault(fp, true)
  let isLoop = consecutiveStuck or (det.lastNoProgress and seen >= 1) or
    (knownFailing and seen >= FlailSpacedThreshold - 1) or stuckStreak
  if not isLoop:
    # Genuinely new or harmless: a clearly novel call resets the ladder -
    # unless a flag already fired in this batch, where the novel call was
    # emitted before the model could have seen any note and the ladder
    # must stay frozen until the next batch.
    if seen == 0 and not det.flaggedInBatch:
      det.escalations = 0
    return fvOk

  if det.flaggedInBatch:
    # A loop already fired in this model batch: the model emitted several
    # tool calls in one response (mistral emits up to a dozen) and has not
    # seen any note yet. The recovery ladder is one rung per response -
    # three ESCALATEs and an ABORT inside a single batch would sentence the
    # whole batch before the first nudge could land (20261007T100839
    # mistral session, second incident: calls #266-277 burned every rung
    # in one response). Reuse the current rung; the caller resets the flag
    # when the next batch starts.
    return fvEscalate

  # Flagged as a loop.
  det.flaggedInBatch = true
  if det.escalations < FlailMaxEscalations:
    inc det.escalations
    return fvEscalate
  fvAbort

proc flailEscalationMessage*(step: int): string =
  ## The tool-role note prepended to the repeated call's result. The call
  ## still executes, so the model gets both the warning and the real
  ## output and can judge its own response.
  ## Three graduated recovery attempts before the abort: step 1 names the
  ## loop and demands a strategy change; step 2 forces the only recovery
  ## known to work on GLM 5.x emission-stuck loops (reply in prose first,
  ## then a structurally different call, per zai-org/GLM-5#116); step 3 is
  ## the final warning. Deliberately short: this is the only token cost of
  ## the whole mechanism.
  ##
  ## No fake role prefix ("SYSTEM:") on the wire: the tool-result slot is
  ## already where every provider expects harness-authored text, and no API
  ## defines an in-content role label. The same text is what the user sees
  ## under the bold `»` marker, so it stays plain imperative prose.
  ##
  ## Steps 1-2 never invite the model to stop and ask the user: these
  ## messages persist in context for the rest of the session, and GLM
  ## generalizes "tell the user what is blocking you" into a habit of
  ## checking in instead of acting (field reports, Sep 2026). The
  ## user-handoff instruction lives only in the step-3 final warning.
  if step == 1:
    "Loop detected: these tool calls are not making progress. Change " &
    "strategy now: a different input, a different tool, or a smaller step."
  elif step == 2:
    "You repeated the same call after a warning; the next one would come " &
    "out identical. Do not repeat it. Reply first in plain prose, no tool " &
    "call: one sentence stating the hypothesis your next attempt will " &
    "test. If you continue, make a structurally different call: different " &
    "arguments, flags, or tool."
  else:
    "Final warning: one more repeated call and this turn is aborted. Stop " &
    "calling tools and tell the user what is blocking you."

proc emitTestFrameEvent() =
  when defined(posix):
    let fdText = runtime.get("frame_fd")
    if fdText.len > 0:
      try:
        let fd = cint(parseInt(fdText))
        var ch = 'f'
        discard posix.write(fd, addr ch, 1)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackFd = cint(parseInt(ackText))
          var ack: array[1, char]
          discard posix.read(ackFd, addr ack[0], 1)
      except CatchableError:
        discard
  elif defined(windows):
    # Same handshake on named pipes (the harness names them in the
    # [test] config section; openTestPipe connects by name).
    let hText = runtime.get("frame_fd")
    if hText.len > 0:
      try:
        let h = openTestPipe(hText, childWrites = true)
        var ch = 'f'
        var written: int32 = 0
        discard writeFile(h, addr ch, 1, addr written, nil)
        let ackText = runtime.get("frame_ack_fd")
        if ackText.len > 0:
          let ackH = openTestPipe(ackText, childWrites = false)
          var ack: array[1, char]
          var got: int32 = 0
          discard readFile(ackH, addr ack[0], 1, addr got, nil)
      except CatchableError:
        discard

proc onTurnInterrupted*() =
  ## Single response to a user-triggered interrupt (Ctrl-C, ESC, or any
  ## other trigger wired to `requestTurnInterrupt`). Same scrollback
  ## contract as `apiRetryNotice`: one ordinary harness line, no leading
  ## bullet, written through `writeTranscriptWithFatPrompt` so the fat
  ## prompt's editor is preserved in place across this line.
  ##
  ## This is the only place that renders an interrupt message. Whether the
  ## interrupt was noticed mid-stream, after a tool call, or propagated up
  ## as an `ApiError` once the stream had already torn itself down, the
  ## response is identical.
  ##
  ## The spinner or bar-tick thread may still be running when this fires.
  ## Stop them with `clearLiveFooter = false` so the freshly-painted
  ## editor row below is not overwritten, then commit the harness line
  ## through `writeTranscriptWithFatPrompt` (the same primitive
  ## `apiRetryNotice` and the normal turn-end path use). Callers in
  ## `runTurns` skip their deferred `endTurn` afterwards — the editor
  ## paint here owns the final prompt position. Because `endTurn` is
  ## skipped, `stopTurnInputForFinalRender` (which it normally calls) is
  ## skipped too, so reset `inputTurnActive` here: otherwise the input
  ## thread keeps believing a turn is in progress and routes every later
  ## Ctrl-D to the interrupt branch instead of the quit branch.
  stopTurnInputForFinalRender()
  stopSpinner(clearLiveFooter = false)
  discard stopBarTick()
  tabtitle.settleTabTitle(false)
  commitTurnEndNotice(errLnS(InterruptedByUserMsg))
  emitTestFrameEvent()
  clearInterrupted()

proc stubToolCallResult(stub: JsonNode; onLine: proc(line: string) = nil):
    tuple[output: string, code: int, diff: string] =
  let stream = stub{"stream"}
  var streamedLines: seq[string]
  if stream != nil and stream.kind == JArray:
    for item in stream:
      let line = item.getStr("")
      streamedLines.add line
      if onLine != nil:
        onLine(line)
      emitTestFrameEvent()
  result.output = stub{"output"}.getStr("")
  if result.output.len == 0 and streamedLines.len > 0:
    result.output = streamedLines.join("\n") & "\n"
  result.code = stub{"code"}.getInt(stub{"exitCode"}.getInt(0))
  result.diff = stub{"diff"}.getStr("")

type SandboxDiff = tuple[removed, added: seq[string]]

proc commitSandboxChangeItem(diff: SandboxDiff; rerun = false) =
  ## The scrollback record of a policy edit a decision made: icon and
  ## diff. Committed below the live viewport the card rides, so it
  ## outlives the fold; the ask's own resolution line re-pushes the
  ## viewport right after, the same order a live-follow line takes.
  commitTranscriptBytes(sandboxChangeBytes(diff, rerun), true)

var onAskNotification*: proc(shown: string) {.gcsafe.} = nil
  ## Set by the host (threecode.nim owns the desktop-notification backend)
  ## to fire a system notification when an ask card appears, so a user
  ## away from the terminal still sees the question before auto-deny.

const AskRetryNote* = "Note: Command was re-executed after user approval"
  ## What the model is told when a grant made bash run
  ## the same command a second time.

var bashRetryNote {.threadvar.}: string
  ## The note a bash run owes the model after a grant re-executed it; the
  ## turn loop moves it into the tool message (see `runBashWithViewport`).

type
  AskTarget = object
    isHost: bool
    path: string
    host: string
    port: uint16

proc askGateDecide(askTarget: AskTarget; cmd: string;
    renderLine: proc(line: string); updateLine: proc(line: string);
    retryNoun: string; clearCard: proc() = nil; readOnly = false):
    tuple[fired, granted: bool, pendingDiff: SandboxDiff] =
  ## The interactive half of the sandbox ask gate: render the key card
  ## (`Ctrl-G` allows the path/host, `Ctrl-O` its directory or entire
  ## domain, `Esc` denies it; the written `:a` / `:f` / `:d` spell the
  ## same answers), count the deadline down on the countdown row, and
  ## wait for the decision. A bare answer arrives as a submission (a key
  ## press, or the command the input hook parsed) and this - the waiting
  ## owner - is the one that applies it: allow persists a grant via
  ## `sandbox.grantAskReadAsk` (when `readOnly` is true, so a later write
  ## to the path asks again instead of hitting a readonly denial) or
  ## `sandbox.grantAskAllow` / `sandbox.grantAskAllowHost`, flipping an
  ## ask rule that names the target exactly in place; deny (explicit or
  ## the timeout) changes no rule at all, so the ask rule keeps its
  ## meaning and the command is simply not retried.
  ##
  ## A policy operation typed at the card (`:sandbox readonly P`, `:d @^`,
  ## `:sandbox edit`, ...) is applied here too, through the same executor
  ## the idle prompt uses. Any real rule change ends the question - even
  ## for an unrelated target - and a change that adds an allow (or a
  ## readonly rule when `readOnly` is true) makes this card a grant, so
  ## the caller retries the original operation once under the new policy.
  ## A failed or no-op edit leaves the question open and the countdown
  ## resumes where it stood: the card is only ever consumed by a terminal
  ## decision.
  ##
  ## No retry runs here: callers that have something to rerun use
  ## runAskGate, callers that ask pre-emptively (apply_patch, web_fetch)
  ## run their action after the ask is decided. The zero-init result
  ## (fired=false) is the not-covered verdict callers break on.
  var target = ""
  var shown = ""
  var wideTarget = ""
  var offerWide = false
  var wideLabel = ""
  if askTarget.isHost:
    if not sandbox.askCoveredHost(askTarget.host, askTarget.port): return
    target = sandbox.askHostTarget(askTarget.host, askTarget.port)
    shown = target
    sandbox.noteAskHostRequested(shown)
    wideTarget = sandbox.hostDomainComponent(target)
    offerWide = wideTarget != target
    wideLabel = "yes, entire domain"
  else:
    let rootPath = sandbox.askRuleRoot(askTarget.path)
    if rootPath.len == 0: return
    target = sandbox.askCanonical(askTarget.path)
    shown = sandbox.askPathDisplay(askTarget.path)
    # `@^` from here on: the operations typed at this card name the path
    # this ask displays, never a wider directory the grant may widen to.
    sandbox.noteAskRequested(askTarget.path)
    wideTarget = sandbox.dirComponent(target)
    let dirShown = sandbox.askPathDisplay(wideTarget)
    offerWide = dirShown != shown
    wideLabel = "yes, with parent directory"
  # Worker thread path: enqueue into the global multiplexed sandbox ask queue
  # so the single terminal UI displays it with [#workerId], (1 of N), desktop
  # notification, and the single shared 60s timer — regardless of which agent
  # is currently attached.
  if inWorkerThread():
    let slot = enqueueGlobalAsk(
      workerId = currentInstanceId(),
      isHost = askTarget.isHost,
      readOnly = readOnly,
      offerWide = offerWide,
      port = askTarget.port,
      target = target,
      shown = shown,
      host = askTarget.host,
      wideTarget = wideTarget,
      wideLabel = wideLabel,
      cmd = cmd,
      retryNoun = retryNoun,
      rootCwd = safeCwd())
    let ans = waitGlobalAskSlot(slot, proc(): bool {.gcsafe.} = isInterrupted())
    if ans.decision == adkCancelled:
      return (true, false, default(SandboxDiff))
    if ans.granted:
      discard sandbox.reloadIfChanged(safeCwd())
    var diff: SandboxDiff
    if ans.diffRemoved.len > 0:
      diff.removed = ans.diffRemoved.splitLines()
    if ans.diffAdded.len > 0:
      diff.added = ans.diffAdded.splitLines()
    if diff.removed.len > 0 or diff.added.len > 0:
      if ans.granted and retryNoun == "command":
        return (true, true, diff)
      commitSandboxChangeItem(diff)
    return (true, ans.granted, default(SandboxDiff))

  # Arm before painting: the decision is a submission now, but the arm
  # must still precede the card - a `:a` typed the moment the question
  # shows must post to THIS ask, never queue behind the turn.
  # Unavailable gate: paint as before, the wait degrades to an immediate
  # timeout, and no rule is written (a headless session never asked a
  # user anything, so it must not rewrite the policy either).
  let armed = armAskGate()
  if cmd.len > 0:
    renderLine(BrightWhiteFg & "$ " & cmd & Reset)
    renderLine("")
  let askVerb = if readOnly: "read" else: "allow"
  renderLine(display.sandboxAskRow(
    display.SandboxChangeIcon & " " & askVerb & " " & shown & "?"))
  proc askLine(remainS: int): string =
    display.sandboxAskRow("  no in " & $remainS & "s")
  # The card leads with the classic keys, each answering exactly the
  # request on screen: Ctrl-G allows the path/host, Ctrl-O its containing
  # directory or entire domain, Esc denies the request (not the turn).
  let allowKey = keyLabel("allow")
  let dirKey = keyLabel("allow-dir")
  let denyKey = keyLabel("deny")
  let keyWidth = max([6, allowKey.len, dirKey.len, denyKey.len]) + 3
  proc choice(label, cmd, answer: string) =
    let key = if label == "Esc": "ESC" else: label
    renderLine(display.sandboxAskRow(
      "  " & alignLeft(key, keyWidth) & alignLeft(cmd, 9) & answer))
  renderLine("")
  choice(allowKey, ":a", "yes")
  if offerWide:
    choice(dirKey, ":f", wideLabel)
  choice(denyKey, ":d", "no")
  renderLine("")
  let budgetMs = askTimeoutMs()
  renderLine(askLine(budgetMs div 1000))
  if armed and onAskNotification != nil:
    onAskNotification(shown)
  var granted = false
  var cardCleared = false
  # The card's own resolution line, painted after the card drops (a line
  # rendered while the card is up would leave with it).
  var resolution = ""
  var changeMade = false
  var changeDiff: tuple[removed, added: seq[string]]
  var changeReceipt = ""
  var shownS = budgetMs div 1000
  proc dropCard() =
    if clearCard != nil and not cardCleared: clearCard()
    cardCleared = true
  proc notice(line: string) =
    # A keep-open report: rendered above a fresh countdown row, so the
    # next tick keeps repainting the last row instead of eating the note.
    renderLine(display.sandboxAskRow(line))
    renderLine(askLine(shownS))
  proc applyRule(c: SandboxCmd): bool =
    # Returns whether the question stays open.
    let res = sandbox.applySandboxCmd(c, shown)
    if not res.ok:
      # An error or an invalid argument changed nothing on disk: the
      # question is still unanswered.
      notice("· " & res.error & "  (still waiting)")
      return true
    if not res.changed:
      notice("· no policy change  (still waiting)")
      return true
    # A real rule change ends the ask, whatever its target: the policy
    # the original operation was denied under is no longer the one in
    # force.
    changeMade = true
    changeDiff = res.diff
    changeReceipt = res.receipt
    granted = res.addedAllow or (readOnly and res.addedReadOnly)
    false
  let outcome =
    if armed:
      waitAsk(budgetMs,
        proc(remainS: int) =
          shownS = remainS
          updateLine(askLine(remainS)),
        proc(sub: AskSubmit): bool =
          result = case sub.kind
          of askAnswer:
            if sub.answer in {saAllow, saAllowDir}:
              let allowTarget =
                if sub.answer == saAllow: target
                else: wideTarget
              if askTarget.isHost:
                granted = sandbox.grantAskAllowHost(allowTarget,
                  askTarget.host, askTarget.port)
              elif readOnly:
                granted = sandbox.grantAskReadAsk(allowTarget)
              else:
                granted = sandbox.grantAskAllow(allowTarget,
                  widenMissing = retryNoun in ["command", "launch"])
              if not granted:
                notice("· policy update failed  (still waiting)")
                return true
              changeMade = true
              changeDiff = sandbox.lastRuleDiff
              false
            else:
              # Deny: an explicit `:d` and the timeout both decline once,
              # and a denial writes no rule. It is the absence of a grant,
              # not a policy edit: the ask rule that raised the card keeps
              # its meaning, so the next attempt asks again.
              resolution = if retryNoun == "launch": "· denied; not run"
                           else: "· denied; not retried"
              false
          of askRule:
            applyRule(sub.cmd)
          of askNone:
            true)
    else:
      # A headless session never asked a user anything: the wait is a
      # timeout, so the denial is painted the same way.
      awTimeout
  if outcome == awCancelled:
    # Ctrl-C interrupted the turn (or cancelled an idle `:!` ask) while
    # the card waited. That is not an answer: change no rule and return at
    # once so the turn loop paints its own interrupt notice instead of
    # leaving the question up until the countdown expires.
    dropCard()
    if not isInterrupted(): renderLine("· cancelled; not retried")
    return (true, false, default(SandboxDiff))
  dropCard()
  # The question is spent: one receipt for what the decision changed, one
  # resolution line for what it refused.
  if changeMade:
    if changeDiff.removed.len > 0 or changeDiff.added.len > 0:
      # Only the retry owner knows whether an interrupt prevented the rerun.
      if granted and retryNoun == "command":
        return (true, true, changeDiff)
      commitSandboxChangeItem(changeDiff)
    elif changeReceipt.len > 0:
      commitTranscriptBytes(formatItem(sandboxNoteItem(changeReceipt)), true)
  if resolution.len == 0 and not changeMade and outcome == awTimeout:
    resolution = "· denied (timeout); not retried"
  if resolution.len > 0: renderLine(BrightWhiteFg & resolution & Reset)
  (true, granted, default(SandboxDiff))

proc askGateDecide(deniedPath: string; cmd: string;
    renderLine: proc(line: string); updateLine: proc(line: string);
    retryNoun: string; clearCard: proc() = nil; readOnly = false):
    tuple[fired, granted: bool, pendingDiff: SandboxDiff] =
  askGateDecide(AskTarget(isHost: false, path: deniedPath), cmd,
                renderLine, updateLine, retryNoun, clearCard,
                readOnly = readOnly)

proc runAskGate(askTarget: AskTarget; cmd: string;
    renderLine: proc(line: string); updateLine: proc(line: string);
    retry: proc(): tuple[output: string, code: int, diff: string];
    retryNoun: string; clearCard: proc() = nil; readOnly = false):
    tuple[fired: bool, granted: bool,
    result: tuple[output: string, code: int, diff: string]] =
  let decide = askGateDecide(askTarget, cmd, renderLine, updateLine,
                             retryNoun, clearCard, readOnly = readOnly)
  if not decide.fired: return
  var retried: tuple[output: string, code: int, diff: string]
  let rerun = decide.granted and not isInterrupted()
  if decide.pendingDiff.removed.len > 0 or decide.pendingDiff.added.len > 0:
    commitSandboxChangeItem(decide.pendingDiff, rerun)
  if rerun: retried = retry()
  (decide.fired, rerun, retried)

proc runAskGate*(deniedPath: string; cmd: string;
    renderLine: proc(line: string); updateLine: proc(line: string);
    retry: proc(): tuple[output: string, code: int, diff: string];
    retryNoun: string; clearCard: proc() = nil; readOnly = false):
    tuple[fired: bool, granted: bool,
    result: tuple[output: string, code: int, diff: string]] =
  ## askGateDecide plus the one retry: shared by the bash viewport and
  ## the single-path file tools. The caller owns the entry conditions
  ## (an ask-covered denied path); on anything but a grant the original
  ## denial stands and the caller's unretried result is the verdict.
  runAskGate(AskTarget(isHost: false, path: deniedPath), cmd,
             renderLine, updateLine, retry, retryNoun, clearCard,
             readOnly = readOnly)

proc runAskHostGate*(deniedHost: string; port: uint16; cmd: string;
    renderLine: proc(line: string); updateLine: proc(line: string);
    retry: proc(): tuple[output: string, code: int, diff: string];
    retryNoun: string; clearCard: proc() = nil):
    tuple[fired: bool, granted: bool,
    result: tuple[output: string, code: int, diff: string]] =
  ## Hostname counterpart of `runAskGate`: prompts for an ask-covered
  ## `deniedHost:port` (offering `yes, entire domain` for subdomains).
  runAskGate(AskTarget(isHost: true, host: deniedHost, port: port), cmd,
             renderLine, updateLine, retry, retryNoun, clearCard)

proc pumpGlobalAskQueue*(): bool =
  ## Main-thread UI pump for the global multiplexed sandbox ask queue.
  ## Displays asks from ANY background worker in the terminal (and fires a
  ## desktop notification), identifying the worker by numeric ID and showing
  ## `(1 of N)` when multiple asks are queued. Enforces one shared 60s timer
  ## across the queue (reset on every new ask, keystroke, or answer); if it
  ## runs out, all queued asks are denied at once.
  ## Returns true if at least one ask was processed.
  var handledAny = false
  while true:
    let peek0 = peekGlobalAsk()
    if not peek0.has:
      break
    handledAny = true
    let snap = peek0.snap
    # Re-check policy: an earlier grant (e.g. allow-dir) may already satisfy
    # this queued ask, so resolve it immediately without prompting twice.
    discard sandbox.reloadIfChanged(safeCwd())
    let stillCovered =
      if snap.isHost: sandbox.askCoveredHost(snap.host, snap.port)
      else: sandbox.askCoveredPath(snap.target, forWrite = not snap.readOnly)
    if not stillCovered:
      discard resolveHeadGlobalAsk(snap.askId, adkAllow, granted = true)
      continue

    if not askGateAvailable():
      # Headless / non-tty: deny all queued asks cleanly without hanging.
      discard expireAllGlobalAsks()
      break

    if snap.isHost:
      sandbox.noteAskHostRequested(snap.shown)
    else:
      sandbox.noteAskRequested(snap.target)

    let armed = armAskGate()
    if not armed:
      discard expireAllGlobalAsks()
      break

    let myGen = askGateGeneration()
    let askVerb = if snap.readOnly: "read" else: "allow"
    let allowKey = keyLabel("allow")
    let dirKey = keyLabel("allow-dir")
    let denyKey = keyLabel("deny")
    let keyWidth = max([6, allowKey.len, dirKey.len, denyKey.len]) + 3
    let barStarted = startBarTick("")

    var curQueueLen = snap.queueLen
    var shownS = max(1, peek0.remainS)
    var extraNotices: seq[string] = @[]

    proc paintCard(qLen, remS: int; notes: seq[string]) =
      var lines: seq[string] = @[]
      if snap.cmd.len > 0:
        lines.add BrightWhiteFg & "$ " & snap.cmd & Reset
        lines.add ""
      lines.add display.sandboxAskRow(
        formatAskHeader(snap.workerId, 1, qLen,
                        display.SandboxChangeIcon, askVerb, snap.shown))
      lines.add ""
      proc choiceLine(label, cmd, answer: string): string =
        let key = if label == "Esc": "ESC" else: label
        display.sandboxAskRow(
          "  " & alignLeft(key, keyWidth) & alignLeft(cmd, 9) & answer)
      lines.add choiceLine(allowKey, ":a", "yes")
      if snap.offerWide:
        lines.add choiceLine(dirKey, ":f", snap.wideLabel)
      lines.add choiceLine(denyKey, ":d", "no")
      lines.add ""
      for n in notes:
        lines.add display.sandboxAskRow(n)
      lines.add display.sandboxAskRow("  no in " & $remS & "s")
      let banner =
        if snap.workerId > 0: "[#" & $snap.workerId & "] sandbox ask"
        else: "sandbox ask"
      pushAnimViewport(banner, lines, -1, 0, lines.len + 2,
                       icon = display.SandboxChangeIcon, alert = true)

    paintCard(curQueueLen, shownS, extraNotices)
    if onAskNotification != nil:
      let notifLabel =
        if snap.workerId > 0: "[#" & $snap.workerId & "] " & snap.shown
        else: snap.shown
      onAskNotification(notifLabel)

    var decided = false
    var timedOutAll = false
    var cancelled = false
    var granted = false
    var decKind = adkDeny
    var changeDiff: SandboxDiff
    var resolutionNote = ""

    while not decided:
      let cur = peekGlobalAsk()
      if not cur.has or cur.snap.askId != snap.askId:
        decided = true
        break
      if cur.expired:
        timedOutAll = true
        decided = true
        break
      var needRepaint = false
      if cur.snap.queueLen != curQueueLen:
        curQueueLen = cur.snap.queueLen
        needRepaint = true
      if cur.remainS != shownS:
        shownS = cur.remainS
        needRepaint = true
      if needRepaint:
        paintCard(curQueueLen, shownS, extraNotices)

      let sub = takeAskSubmit()
      if sub.kind != askNone and sub.gen == myGen:
        case sub.kind
        of askAnswer:
          if sub.answer in {saAllow, saAllowDir}:
            let allowTarget =
              if sub.answer == saAllow: snap.target
              else: snap.wideTarget
            if snap.isHost:
              granted = sandbox.grantAskAllowHost(allowTarget,
                snap.host, snap.port)
            elif snap.readOnly:
              granted = sandbox.grantAskReadAsk(allowTarget)
            else:
              granted = sandbox.grantAskAllow(allowTarget,
                widenMissing = snap.retryNoun in ["command", "launch"])
            if not granted:
              extraNotices.add "· policy update failed  (still waiting)"
              paintCard(curQueueLen, shownS, extraNotices)
            else:
              changeDiff = sandbox.lastRuleDiff
              decKind = if sub.answer == saAllow: adkAllow else: adkAllowDir
              decided = true
          else:
            granted = false
            decKind = adkDeny
            resolutionNote =
              if snap.retryNoun == "launch": "· denied; not run"
              else: "· denied; not retried"
            decided = true
        of askRule:
          let res = sandbox.applySandboxCmd(sub.cmd, snap.shown)
          if not res.ok:
            extraNotices.add "· " & res.error & "  (still waiting)"
            paintCard(curQueueLen, shownS, extraNotices)
          elif not res.changed:
            extraNotices.add "· no policy change  (still waiting)"
            paintCard(curQueueLen, shownS, extraNotices)
          else:
            changeDiff = res.diff
            granted = res.addedAllow or (snap.readOnly and res.addedReadOnly)
            decKind = adkRule
            decided = true
        of askNone:
          discard
      elif isInterrupted():
        cancelled = true
        decided = true
      else:
        sleep(20)

    clearAnimViewport()
    if barStarted:
      discard stopBarTick()

    if timedOutAll:
      let n = expireAllGlobalAsks()
      let msg =
        if n > 1: "· denied all " & $n & " queued sandbox asks (timeout)"
        else: "· denied (timeout); not retried"
      commitTranscriptBytes(BrightWhiteFg & msg & Reset & "\r\n", true)
      break
    elif cancelled:
      discard cancelGlobalAskById(snap.askId)
      commitTranscriptBytes(BrightWhiteFg & "· cancelled; not retried" & Reset & "\r\n", true)
      break
    else:
      discard resolveHeadGlobalAsk(
        snap.askId, decKind, granted,
        diffRemoved = changeDiff.removed.join("\n"),
        diffAdded = changeDiff.added.join("\n"),
        resolutionNote = resolutionNote)
      if changeDiff.removed.len > 0 or changeDiff.added.len > 0:
        commitSandboxChangeItem(changeDiff, rerun = granted)
      elif resolutionNote.len > 0:
        let prefix = if snap.workerId > 0: "[#" & $snap.workerId & "] " else: ""
        commitTranscriptBytes(BrightWhiteFg & prefix & resolutionNote & Reset & "\r\n", true)
  handledAny

proc toolAskGateApplies(act: Action): bool =
  ## Pre-emptive mirror of the bash ask gate for the file tools: the
  ## denied target is known exactly (act.path), so the question fires
  ## before the in-process checkRawPath denial instead of scraping an
  ## error line afterwards. apply_patch carries its paths per-op in the
  ## V4A body (act.path is empty), so it asks when ANY op lands under
  ## an ask rule. Only ask-covered paths ask; hard denies, unparseable
  ## patches and headless sessions fall through to the plain denial.
  if not (sandboxEnabled and sandbox.active and askGateAvailable()):
    return false
  # Reload before evaluating ask coverage so an externally created or
  # edited local/ancestor policy file matches what `checkRawPath` is about
  # to enforce (otherwise the first file-tool call could deny without asking).
  discard sandbox.reloadIfChanged(getCurrentDir())
  case act.kind
  of akRead:
    # A read needs no question under a `read` rule: that fence is a
    # read grant, so only an `ask` path asks for one.
    sandbox.askCoveredPath(act.path, forWrite = false)
  of akWrite, akPatch:
    sandbox.askCoveredPath(act.path)
  of akApplyPatch:
    # A parse error or zero ops asks nothing: the plain run surfaces
    # that error exactly as before the gate existed.
    var ops: seq[V4AOp]
    try:
      ops = parseV4APatch(act.body)
    except ValueError:
      return false
    if ops.len == 0: return false
    for op in ops:
      if op.path.len > 0 and sandbox.askCoveredPath(op.path):
        return true
    false
  of akWebFetch:
    if act.body.len == 0: return false
    try:
      let (u, port) = validateWebUrl(act.body)
      discard sandbox.reloadIfChanged(getCurrentDir())
      sandbox.askCoveredHost(u.hostname, port)
    except CatchableError:
      false
  else:
    false

const MaxBashAskRetries = 3
  ## Upper bound on the ask-retry loop: each grant lets the command/fetch run
  ## again and may surface the next ask path/host, each asked once.

proc runActionWithAskGate(act: Action; cache: ReadCache; vision: bool;
    visionDir: string; idx = 0): tuple[output: string, code: int, diff: string] =
  ## The file-tool ask flow: ask first, run once. A grant retries (here:
  ## runs) the action under the widened policy; anything else runs it
  ## under the ask rule so the denial itself reaches the model. apply_patch
  ## asks once per DISTINCT ask rule root before any op executes, so
  ## nothing partial hits the disk and a declined root fails only its own
  ## ops in the per-op denial below. The question rides the same live tool
  ## viewport bash uses (tool banner, ask lines,
  ## the countdown ticking on the last one), so the editor stays live for
  ## the `:a`/`:d` answer; the fold at the tool-item commit replaces the
  ## card, and the sandbox item the answer commits is the durable record.
  # A nonzero idx keeps the snapshot out of the live-follow banner-only
  # paint (followIdx is 0 at rest), which would drop the ask card's rows.
  var view = initStreamingView(StreamMaxLines, idx, bannerFor(act))
  view.setSymbol(toolIcon(act.kind))
  view.setAlert(true)

  proc renderView() =
    pushAnimViewport(view.banner, view.buf, view.exitCode, view.idx,
                     view.maxLines, icon = view.symbol, alert = view.alert)
    requestViewportPaint()

  proc renderLine(line: string) =
    view.addLine(line)
    renderView()
    emitTestFrameEvent()

  proc updateLine(line: string) =
    if view.buf.len > 0: view.buf[^1] = line
    renderView()

  # An answered question drops its rows at once (the banner stays), so a
  # second root's card - asked right after - is unmistakable.
  proc clearCard() =
    view.setAlert(false)
    view.buf = @[]
    view.total = 0
    renderView()

  if act.kind == akApplyPatch:
    var ops: seq[V4AOp]
    try:
      ops = parseV4APatch(act.body)
    except ValueError:
      discard
    # First-seen order; the first op path under each root is the
    # display target ("patch touching three vault files" asks once).
    var roots: seq[string]
    var displayPaths: seq[string]
    for op in ops:
      if op.path.len == 0 or not sandbox.askCoveredPath(op.path): continue
      let r = sandbox.askRuleRoot(op.path)
      if r.len == 0: continue
      if roots.find(r) < 0:
        roots.add r
        displayPaths.add op.path
    for deniedPath in displayPaths:
      view.setAlert(true)
      discard askGateDecide(deniedPath, "", renderLine, updateLine,
        "tool", clearCard)
    result = runAction(act, cache, vision, visionDir)
  elif act.kind == akWebFetch:
    var seenHosts: seq[string]
    try:
      let (u, port) = validateWebUrl(act.body)
      if sandbox.askCoveredHost(u.hostname, port):
        let key = sandbox.askHostTarget(u.hostname, port)
        seenHosts.add key
        discard askGateDecide(AskTarget(isHost: true, host: u.hostname,
                                        port: port),
                              "", renderLine, updateLine, "tool", clearCard)
    except CatchableError:
      discard
    result = runAction(act, cache, vision, visionDir)
    # A redirect hop can land on a different ask-covered host (e.g.
    # google.com -> www.google.com); prompt for each distinct host and retry.
    for _ in 0 ..< MaxBashAskRetries:
      if isInterrupted() or result.code == 0: break
      let blk = lastWebFetchBlockedHost
      if blk.host.len == 0 or not sandbox.askCoveredHost(blk.host, blk.port):
        break
      let key = sandbox.askHostTarget(blk.host, blk.port)
      if key.len == 0 or key in seenHosts: break
      seenHosts.add key
      view.setAlert(true)
      let dec = askGateDecide(AskTarget(isHost: true, host: blk.host,
                                        port: blk.port),
                              "", renderLine, updateLine, "tool", clearCard)
      if not dec.fired or not dec.granted or isInterrupted(): break
      result = runAction(act, cache, vision, visionDir)
  else:
    discard askGateDecide(act.path, "", renderLine, updateLine,
      "tool", clearCard, readOnly = act.kind == akRead)
  result = runAction(act, cache, vision, visionDir)
  if result.output.len > 0 and not result.output.endsWith("\n"):
    result.output.add "\n"

var notifiedOptionalPaths: seq[string]
  ## Display paths of optional-read notices already shown; one notice
  ## per path per session, never a prompt.

proc runBashWithViewport*(act: Action; cache: ReadCache; stub: JsonNode;
                          idx: int; streamedOutputShown: ptr bool;
                          timeoutNote: ptr string = nil):
    tuple[output: string, code: int, diff: string] =
  ## Also the engine behind `:! CMD`: the live bash viewport (banner,
  ## streamed lines, bar-tick clock) is the same one a model-run bash
  ## call paints, and the caller's transcript commit folds it into one
  ## scrollback item afterwards. `timeoutNote` receives the harness note
  ## of a run killed at its cap; a caller passing nil (the `:!` path) gets
  ## it inline in the output instead.
  var view = initStreamingView(StreamMaxLines, idx,
    if act.kind == akBash: cmdBannerBody(act.body, idx) else: bannerFor(act))
  let promptOwnsStdin = inputEditor != nil
  # This run owns the retry note: cleared here so a `:!` run or a command
  # that never asked cannot leave a stale one for the next tool result.
  bashRetryNote = ""

  proc renderView(flowedDelta = 0) =
    # Push a snapshot of the viewport's raw inputs into the shared model;
    # the GUI thread owns the viewport+footer composite during amBarTick
    # and re-wraps it at the live terminal width each tick (so a resize
    # between output lines re-wraps instead of replaying stale rows). The
    # GUI thread owns the rotating command symbol too, so don't set it
    # here - pass the symbol only when the ask card has overridden it.
    # In test mode, request one paint and wait for the ack so the
    # harness captures each streamed line as a discrete frame (the frame
    # event fires after this returns). In normal mode the 80ms cadence
    # paints the rows. `flowedDelta` advances the live-follow `committed`
    # count when the caller just committed lines to scrollback itself.
    pushAnimViewport(view.banner, view.buf, view.exitCode, view.idx,
                     view.maxLines, flowedDelta,
                     if view.alert: "$" else: "",
                     alert = view.alert)
    requestViewportPaint()

  proc takeLine(line: string) =
    # One streamed output line: committed straight to scrollback while
    # this call is followed live (`:show N`), buffered into the capped
    # viewport otherwise. The buffer keeps mirroring either way, so
    # `:unshow` restores the capped tail and the fold stays honest.
    if followActiveFor(idx):
      commitFollowLine(idx, line)
      view.addLine(line)
      renderView(flowedDelta = 1)
    else:
      view.addLine(line)
      renderView()

  setToolStdinWatcherEnabled(not promptOwnsStdin)
  try:
    setCommandStatusActive(true)
    renderView()
    emitTestFrameEvent()
    if stub != nil and stub.kind == JObject:
      let stream = stub{"stream"}
      let finalCode = stub{"code"}.getInt(stub{"exitCode"}.getInt(0))
      # Optional inter-line stall for the tty harness: a mid-stream typing
      # window (live follow, ask gate) needs the stream to outlast the
      # keystrokes.
      let streamDelayMs = stub{"streamDelayMs"}.getInt(0)
      var streamedLines: seq[string]
      if stream != nil and stream.kind == JArray:
        var lineIdx = 0
        for item in stream:
          let line = item.getStr("")
          if streamDelayMs > 0: sleep streamDelayMs
          streamedLines.add line
          if lineIdx == stream.len - 1 and finalCode > 0:
            view.setExitCode(finalCode)
          streamedOutputShown[] = true
          takeLine(line)
          emitTestFrameEvent()
          inc lineIdx
      result.output = stub{"output"}.getStr("")
      if result.output.len == 0 and streamedLines.len > 0:
        result.output = streamedLines.join("\n") & "\n"
      result.code = finalCode
      result.diff = stub{"diff"}.getStr("")
      if streamedLines.len == 0 or finalCode <= 0:
        view.setExitCode(finalCode)
        renderView()
    else:
      let onLine = proc(line: string) =
        streamedOutputShown[] = true
        takeLine(line)
      var events: seq[sandbox.DenyEvent]
      var fullOut = ""
      var allowedConns = 0
      proc cardLine(line: string) =
        view.addLine(line)
        renderView()
      proc updateCard(line: string) =
        if view.buf.len > 0: view.buf[^1] = line
        renderView()
      proc clearCard() =
        view.setAlert(false)
        view.buf = @[]
        view.total = 0
        renderView()

      var seenAskPaths: seq[string]
      proc showSetup(active: bool) =
        if active:
          cardLine(if seenAskPaths.len == 0: "Preparing sandbox..."
                   else: "Applying sandbox rule. This may take a while...")
        else:
          clearCard()
      when defined(windows):
        if sandboxEnabled and sandbox.active and askGateAvailable() and not turnActive():
          discard sandbox.reloadIfChanged(getCurrentDir())
          let target = literalWriteTarget(act.body)
          if target.len > 0 and sandbox.askCoveredPath(target):
            view.setAlert(true)
            let decision = askGateDecide(target, "", cardLine, updateCard,
                                         "launch", clearCard)
            if decision.fired:
              if not decision.granted or isInterrupted():
                return ("Command not run.", 1, "")
              seenAskPaths.add sandbox.askCanonical(target)
      result = runActionStreaming(act, cache, onLine,
                                  denyEvents = addr events,
                                  unclippedOut = addr fullOut,
                                  timeoutNote = timeoutNote, onSetup = showSetup,
                                  allowedConnects = addr allowedConns)
      # Sandbox ask gate: a command denied by the sandbox on an
      # `ask`-covered path or host (not a hard deny) can be redeemed by
      # the user, one target at a time. The verdict comes from the
      # structured deny report (the shim's log on Linux, Seatbelt's log
      # on macOS, and the wall proxy's capture for network connects on
      # all platforms) ranked against what the command and its output
      # corroborate, with the stderr wording as fallback.
      for attempt in 0 ..< MaxBashAskRetries:
        if isInterrupted() or not sandboxEnabled or not sandbox.active: break
        let semExit = semanticExitNote(act.body, result.code, fullOut).len > 0
        let verdict = sandbox.detectAskNecessity(act.body, fullOut,
                                                 result.code, events,
                                                 semanticExit = semExit,
                                                 allowedConnects = allowedConns)
        if verdict.kind == avOptionalNotice:
          # The read/connect was skipped, the command did not need it: tell
          # the human in scrollback only; the model's output stays as is,
          # so no tokens are spent on a non-problem.
          let shown =
            if verdict.isHost: sandbox.askHostTarget(verdict.host, verdict.port)
            else: sandbox.askPathDisplay(verdict.path)
          if shown.len > 0 and shown notin notifiedOptionalPaths:
            notifiedOptionalPaths.add shown
            commitTranscriptBytes(display.SandboxChangeIcon &
              " skipped " & shown & "\r\n", true)
            renderView()
          break
        if verdict.kind != avAsk or not askGateAvailable(): break
        let askTarget =
          if verdict.isHost:
            AskTarget(isHost: true, host: verdict.host, port: verdict.port)
          else:
            AskTarget(isHost: false, path: verdict.path)
        let canon =
          if verdict.isHost: "host:" & sandbox.askHostTarget(verdict.host, verdict.port)
          else: sandbox.askCanonical(verdict.path)
        if canon.len == 0 or canon in seenAskPaths: break
        seenAskPaths.add canon
        # Keep the command banner and replace the denial with the prompt.
        view.setAlert(true)
        view.buf = @[]
        view.total = 0
        renderView()
        emitTestFrameEvent()
        let gate = runAskGate(askTarget, "", cardLine, updateCard,
          proc(): tuple[output: string, code: int, diff: string] =
            events.setLen(0)
            fullOut.setLen(0)
            allowedConns = 0
            runActionStreaming(act, cache, onLine, denyEvents = addr events,
                               unclippedOut = addr fullOut,
                               timeoutNote = timeoutNote,
                               allowedConnects = addr allowedConns),
          "command", clearCard, readOnly = verdict.readOnly)
        if not gate.fired: break
        if gate.granted: result = gate.result
        else: break
        # The tool result explains the retry once, even after several grants.
        bashRetryNote = AskRetryNote
      setCommandStatusActive(false)
      view.setExitCode(result.code)
      renderView()
  finally:
    setCommandStatusActive(false)
    if promptOwnsStdin and not turnActive(): clearInterrupted()
    setToolStdinWatcherEnabled(true)
    # The normal path leaves the viewport in place so the controller's
    # `appendItem` can fold it into one synchronized scrollback commit (no
    # blank intermediate frame). Only on exception, where the append will not
    # run, clear the viewport here so a stale live viewport does not linger.
    # The GUI thread still owns the composite, so clear via the model + a
    # paint request rather than rendering directly.
    if getCurrentException() != nil:
      followFinish(idx)
      clearAnimViewport()
      requestViewportPaint()

proc pendingReceiptBytes(): string =
  if not pendingHint.active:
    return ""
  let label = tokenLineLabel(pendingHint.usage, pendingHint.window,
                             pendingHint.elapsed)
  receiptBytes(label)

proc finishTranscriptItem(bytes: var string) =
  ## Trim trailing whitespace before the write (append-only-safe). The
  ## inter-item separator is owned by `appendTranscript`, which prepends
  ## `\r\n\r\n` before every item after the first; items carry no trailing
  ## separator.
  bytes.trimTranscriptTail()

proc clearSubmittedReceiptState() =
  let restingLabel =
    if pendingHint.active:
      contextLabel(pendingHint.usage.promptTokens, pendingHint.window)
    else:
      ""
  emitFatPromptEvent clearPendingHintEvent()
  emitFatPromptEvent clearTickerEvent()
  if restingLabel.len > 0:
    emitFatPromptEvent setBarEvent(restingLabel)
    testTrace("btw_trace", "receipt cleared: bar set to resting " & restingLabel)

proc accountSideCallUsage*(session: var Session; messages: JsonNode;
                          usage: Usage; window: int) =
  ## A side call's tokens are the session's spend (the goal-mode verifier
  ## check, a `:btw` aside): account for them exactly like a main call's —
  ## the same `+=` the turn loop runs per model call, persisted with the
  ## session — then add them onto the token bar's total on top of what
  ## the rest has already spent, so the bar the session rests on is the
  ## SUM of the rest's requests instead of being replaced by the side
  ## call's own numbers (the side call paints no bar; see hookFinalUsage's
  ## sideCallMode gate). The base is the running total of the rest: the
  ## pending hint when it still holds one (an earlier side call at this
  ## rest re-arms it with main-plus-sides-so-far), else the last
  ## assistant usage on the wire — the streamed-reply turn end consumes
  ## the hint into its receipt, and the inline usage it leaves behind is
  ## the same call's numbers. Either way several side calls at one rest
  ## (a check plus a `:btw`, a retried check) accumulate instead of each
  ## repainting the bar with main-plus-itself alone, and re-arming the
  ## hint with the sum keeps the next submit's receipt and the
  ## submit-time resting gauge at the same total the bar shows. A rest
  ## whose calls painted no usage at all (provider reported none) still
  ## shows the side spend: it is the whole sum known for that rest, and
  ## a side call's prompt size is not the session's context, so the
  ## resting gauge keeps the last real one. A side call that spent
  ## nothing (failed call, test seam) changes nothing, and a side call's
  ## prompt size never reaches `lastPromptTokens`: its conversation is
  ## not the session's, so the next main call's context gauge stays
  ## honest.
  if usage.totalTokens <= 0: return
  session.usage.promptTokens += usage.promptTokens
  session.usage.completionTokens += usage.completionTokens
  session.usage.totalTokens += usage.totalTokens
  session.usage.cachedTokens += usage.cachedTokens
  saveSessionReported(session, messages)
  let base =
    if pendingHint.active: pendingHint.usage
    else: lastAssistantUsage(messages)
  let combined = Usage(
    promptTokens: base.promptTokens + usage.promptTokens,
    completionTokens: base.completionTokens + usage.completionTokens,
    totalTokens: base.totalTokens + usage.totalTokens,
    cachedTokens: base.cachedTokens + usage.cachedTokens)
  let elapsed =
    if pendingHint.active: pendingHint.elapsed else: -1
  let label = tokenLineLabel(combined, window)
  debugOut &"side call ledgered: base={base.totalTokens} side={usage.totalTokens} label={label}"
  emitFatPromptEvent setPendingHintEvent(combined, window, elapsed)
  emitFatPromptEvent setBarEvent(label)
  if base.totalTokens > 0:
    emitFatPromptEvent setRestingLabelEvent(contextLabel(
      combined.promptTokens, window))
  testTrace("btw_trace", "ledger label=" & label & " hintActive=" &
    $pendingHint.active & " anchored=" & $liveEditorFooterAnchored())
  # The turn's last paint (the verdict step's commit) still shows the
  # pre-check bar, and the boundary's end path finalizes state without
  # repainting chrome - paint the combined bar here so the resting row
  # already carries the check's tokens instead of waiting for the next
  # keystroke to redraw the footer.
  if liveEditorFooterAnchored():
    termengine.renderFooter(footerFrame(fatPromptState),
                            inputThreadRunning, inputEditor)
  else:
    termengine.syncWrite(barFooterBytes(label))

proc clearSubmittedTickerState() =
  emitFatPromptEvent clearTickerEvent()

proc cutVisibleContent(content: string): string =
  ## What of an assistant reply would actually paint: complete marker lines
  ## stripped plus a truncated trailing marker cut (a stream that ends
  ## mid-`[checkpoint` held that tail back, so every end-of-turn commit,
  ## emptiness check, notification, and reply-text extraction must treat it
  ## as bookkeeping, not prose).
  cutPartialTrailingMarker(stripCheckpointMarkers(content))

proc ephemeralStatusBytes*(label: string): string =
  ## A transient system line (same grey tier as the other system
  ## messages, same slot an error line lands in) describing work in
  ## progress. Committed to scrollback, then physically erased when the
  ## work ends — the only committed row that un-commits.
  GreyFg & label & Reset & "\r\n"

proc commitEphemeralBytes*(bytes: string; messages: JsonNode) =
  ## Commit an already-styled transient line (a retry notice in the
  ## error tier) under the ephemeral slot `eraseEphemeralStatus`
  ## un-commits.
  termengine.noteNonMessageTail(bytes, messages.len)
  commitTranscriptBytes(bytes, true)

proc commitEphemeralStatus*(label: string; messages: JsonNode) =
  commitEphemeralBytes(ephemeralStatusBytes(label), messages)

proc eraseEphemeralStatus*(messages: JsonNode) =
  ## Walk the ephemeral line (its separator blank included) back off the
  ## screen and out of every geometry model: the ring widths it added,
  ## the tail-journal records a resize would replay it from.
  commitTranscriptBytes("", restoreEditor = true, reserveFooter = false,
                        extraWalkRows = 2)
  termengine.unnoteCommittedRows(2)
  termengine.dropTailRecords(messages.len)

var briefNoticeUntil = 0.0
  ## Deadline of the brief controller-side status line (a refused submission).
  ## The idle read loop's poll is what erases it; a later notice overwrites
  ## the deadline and reuses the same ephemeral slot.
var briefNoticeMessages: JsonNode
  ## The session's messages array, kept for the erase: `eraseEphemeralStatus`
  ## anchors its walk-back and tail-journal cleanup on the current length.

const BriefNoticeS = 4.0

proc showBriefStatus*(messages: JsonNode; text: string) =
  ## Brief, non-disruptive system line for a controller-side refusal (a
  ## prompt whose images cannot be delivered). Reuses the ephemeral grey
  ## slot: committed above the prompt, erased when `pumpBriefStatus` sees
  ## the deadline pass, so it never accumulates in scrollback.
  if text.len == 0: return
  if briefNoticeUntil > 0.0: eraseEphemeralStatus(messages)
  commitEphemeralStatus("· " & text, messages)
  briefNoticeMessages = messages
  briefNoticeUntil = epochTime() + BriefNoticeS

proc pumpBriefStatus*() =
  ## Idle-loop tick: retire the brief status line once its window passes.
  if briefNoticeUntil <= 0.0 or epochTime() < briefNoticeUntil: return
  briefNoticeUntil = 0.0
  if briefNoticeMessages != nil:
    eraseEphemeralStatus(briefNoticeMessages)
    briefNoticeMessages = nil

proc armSnapshotInteractive*(cache: ReadCache; root: string;
                             messages: JsonNode): SnapshotOutcome =
  ## The goal-mode arm that owns its UI: an ephemeral "Snapshotting..."
  ## line (upgraded to "... this might take a while" once the walk shows
  ## a tree over the warn threshold) while the arm runs on its own
  ## niced thread. Interrupts stay live in the poll loop: Ctrl-C/ESC
  ## cancel the snapshot — the worker aborts and deletes its partial
  ## store — and take the turn down ahead of anything else in flight.
  ## A tree over the refuse caps leaves the line off and answers with
  ## the refusal; the caller explains it in scrollback.
  startSnapArm(cache, root)
  commitEphemeralStatus("Snapshotting...", messages)
  var warned = false
  while true:
    os.sleep(50)
    let (state, outcome, warn) = pollSnapArm()
    if state == saRunning:
      if warn and not warned:
        # Same slot, same tier, more honesty: swap the line in place by
        # erasing and recommitting one row at the same anchor.
        eraseEphemeralStatus(messages)
        commitEphemeralStatus("Snapshotting... this might take a while",
                              messages)
        warned = true
      continue
    reapSnapArm()
    eraseEphemeralStatus(messages)
    if state == saCancelled:
      result = soCancelled
    elif state == saRefused:
      result = outcome
    else:
      result = soArmed
    return

proc commitHarnessNotice(bytes: string; messages: JsonNode) =
  ## Commit a harness notice (goal-mode verifier receipts and friends)
  ## that lives in scrollback only — never in the session messages — and
  ## journal its rows so the rebreak window can keep it on screen across a
  ## width change.
  termengine.noteNonMessageTail(bytes, messages.len)
  commitTranscriptBytes(bytes, true)

type CyberBoundaryAction* = enum
  cbaDone       ## mode run ended or waiting for user input
  cbaContinue   ## harness appended next mode prompt; continue turn loop
  cbaInterrupt  ## user interrupted during verifier or snapshot; pause mode

var burstBoundaryHook*: proc (p: Profile; messages: var JsonNode;
                              session: var Session;
                              flailDet: var FlailDetector): CyberBoundaryAction = nil
  ## Installed by `burstrunner.nim` to orchestrate burst mode (Phases 1-4)
  ## without introducing an import cycle into `turns.nim`.

proc sendCyberMsg(session: var Session; messages: var JsonNode; msg: JsonNode) =
  session.goalNotified = true
  messages.add msg
  saveSessionReported(session, messages)
  commitTranscriptBytes(
    formatItem(agentPromptItemFor(msg, msg{"content"}.getStr)), true)

proc clearCyberContext(p: Profile; session: var Session;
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

proc armCyberTaskSnapshot(session: var Session; cwd: string;
                          messages: JsonNode): bool =
  session.readCache = newReadCache()
  session.changeCountStart = 0
  let armOutcome = armSnapshotInteractive(session.readCache, cwd, messages)
  case armOutcome
  of soCancelled:
    onTurnInterrupted()
    saveSessionReported(session, messages)
    return false
  of soTooManyFiles, soTooManyBytes:
    let why =
      if armOutcome == soTooManyFiles: "tree has too many files to snapshot"
      else: "tree is too large to snapshot"
    commitHarnessNotice(
      receiptBytes("cybernetic: " & why & ", tracking tool-writes only"),
      messages)
  of soArmed: discard
  true

proc startNextCyberTask(session: var Session; messages: var JsonNode;
                        cwd, planDisplay: string;
                        st: var CyberState;
                        doc: CyberPlanDoc): CyberBoundaryAction =
  let nextIdx = nextPendingTaskIndex(doc)
  if nextIdx < 0: return cbaDone
  st.phase = cpTask
  st.currentTaskIndex = nextIdx
  saveCyberState(cwd, st)
  if not armCyberTaskSnapshot(session, cwd, messages): return cbaInterrupt
  sendCyberMsg(session, messages, cyberTaskKickoffPrompt(doc, nextIdx, planDisplay))
  debugOut "runTurns: cybernetic starting task " & $(nextIdx + 1) & "/" &
    $doc.tasks.len
  cbaContinue

proc runCyberFinalReviewPhase(p: Profile; session: var Session;
                              messages: var JsonNode;
                              cwd, planPath, planDisplay: string;
                              st: var CyberState): CyberBoundaryAction =
  st.phase = cpFinalReview
  st.currentTaskIndex = -1
  saveCyberState(cwd, st)
  let planBody = readCyberPlan(cwd)
  let doc = parseCyberPlan(planBody)
  let anyBlocked = hasBlockedTasks(doc, st.taskOutcomes)
  var fcheck = runFinalPlanVerify(p, st, planBody, anyBlocked)
  var retries = 0
  while true:
    accountSideCallUsage(session, messages, fcheck.usage, contextWindowFor(p))
    if isInterrupted():
      onTurnInterrupted()
      saveSessionReported(session, messages)
      return cbaInterrupt
    if not fcheck.emptyReply: break
    if retries >= MaxEmptyRetries:
      session.goalNotified = false
      commitHarnessNotice(
        errLnS("no verdict line in the reply - giving up after " &
          $MaxEmptyRetries & " retries"), messages)
      break
    inc retries
    commitEphemeralBytes(errLnS("no verdict line in the reply, retrying..."),
                         messages)
    incEmptyRetryLevel()
    if emptyReplyWait():
      eraseEphemeralStatus(messages)
      saveSessionReported(session, messages)
      onTurnInterrupted()
      return cbaInterrupt
    eraseEphemeralStatus(messages)
    fcheck = runFinalPlanVerify(p, st, planBody, anyBlocked)
  if not fcheck.ok:
    let why = fcheck.err.strip.splitLines[0]
    emitGoalStep(
      (if why.len > 0: "cybernetic final check unavailable (" & why & ")"
       else: "cybernetic final check unavailable") & ", retrying next turn")
    saveSessionReported(session, messages)
    return cbaDone
  case fcheck.verdict.kind
  of fpvAddTasks:
    if fcheck.verdict.addedTasks.len > 0:
      try:
        writeFile(planPath, appendCyberTasks(planBody, fcheck.verdict.addedTasks))
      except OSError, IOError:
        commitHarnessNotice(
          errLnS("could not append follow-up tasks: " & getCurrentExceptionMsg()),
          messages)
        saveSessionReported(session, messages)
        return cbaDone
      inc st.expansionRounds
      saveCyberState(cwd, st)
      let updatedDoc = parseCyberPlan(readCyberPlan(cwd))
      return startNextCyberTask(session, messages, cwd, planDisplay, st, updatedDoc)
    discard retireCyberRun(cwd, CyberConfirmedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvSatisfied:
    discard retireCyberRun(cwd, CyberConfirmedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvBlocked:
    discard retireCyberRun(cwd, CyberBlockedName, fcheck.verdict.summary)
    session.goalNotified = false
    saveSessionReported(session, messages)
    return cbaDone
  of fpvNone:
    saveSessionReported(session, messages)
    return cbaDone

proc handleCyberTurnBoundary(p: Profile; messages: var JsonNode;
                             session: var Session;
                             flailDet: var FlailDetector): CyberBoundaryAction =
  ## End-of-turn orchestrator for cybernetic mode (Phases 1-4).
  ## Leaves `<store>/cyber` and `<store>/cyber-state.json` intact on user
  ## interrupt so the user can add comments and auto-resume; explicit
  ## `:cyber abort` / `:cyber!` or a verifier `ABORT` / terminal verdict
  ## retires the run.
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
  let planPath = cyberPlanPath(cwd)
  let planDisplay = cyberPlanDisplayPath(cwd)
  var st = loadCyberState(cwd)
  if not st.active or st.phase == cpInactive:
    session.goalNotified = false
    return cbaDone

  case st.phase
  of cpPlanning:
    let planBody = readCyberPlan(cwd)
    if not fileExists(planPath) or planBody.strip.len == 0:
      sendCyberMsg(session, messages, cyberPlanFeedbackPrompt(planDisplay,
        "The plan file `" & planDisplay & "` has not been created yet. " &
        "Write `" & planDisplay & "` with ## Background, ## Tasks (~10-20 " &
        "`- [ ]` items), and an empty ## Implementation Learnings section."))
      return cbaContinue
    let verr = validateCyberPlan(planBody, requirePending = true)
    if verr.len > 0:
      sendCyberMsg(session, messages, cyberPlanFeedbackPrompt(planDisplay,
        "Plan structure invalid: " & verr & "."))
      return cbaContinue
    let planEvidence = buildGoalEvidence(messages)
    let planDiff = buildSessionDiff(session.readCache, excludePath = planPath)
    var check = runPlanVerify(p, st.prompt, planDisplay, planBody,
                              planEvidence, planDiff)
    var retries = 0
    while true:
      accountSideCallUsage(session, messages, check.usage, contextWindowFor(p))
      if isInterrupted():
        onTurnInterrupted()
        saveSessionReported(session, messages)
        return cbaInterrupt
      if not check.emptyReply: break
      if retries >= MaxEmptyRetries:
        session.goalNotified = false
        commitHarnessNotice(
          errLnS("no verdict line in the reply - giving up after " &
            $MaxEmptyRetries & " retries"), messages)
        break
      inc retries
      commitEphemeralBytes(errLnS("no verdict line in the reply, retrying..."),
                           messages)
      incEmptyRetryLevel()
      if emptyReplyWait():
        eraseEphemeralStatus(messages)
        saveSessionReported(session, messages)
        onTurnInterrupted()
        return cbaInterrupt
      eraseEphemeralStatus(messages)
      check = runPlanVerify(p, st.prompt, planDisplay, planBody,
                            planEvidence, planDiff)
    if not check.ok:
      let why = check.err.strip.splitLines[0]
      emitGoalStep(
        (if why.len > 0: "cybernetic plan check unavailable (" & why & ")"
         else: "cybernetic plan check unavailable") & ", retrying next turn")
      saveSessionReported(session, messages)
      return cbaDone
    case check.verdict.kind
    of gvkSatisfied:
      clearCyberContext(p, session, messages, flailDet)
      let doc = parseCyberPlan(readCyberPlan(cwd))
      let nextAct = startNextCyberTask(session, messages, cwd, planDisplay, st, doc)
      if nextAct != cbaDone: return nextAct
      return runCyberFinalReviewPhase(p, session, messages, cwd, planPath, planDisplay, st)
    of gvkFeedback:
      sendCyberMsg(session, messages, cyberPlanFeedbackPrompt(planDisplay, check.verdict.feedback))
      return cbaContinue
    of gvkBlocked:
      discard retireCyberRun(cwd, CyberBlockedName,
                             "Plan blocked: " & check.verdict.feedback)
      session.goalNotified = false
      saveSessionReported(session, messages)
      return cbaDone
    else:
      saveSessionReported(session, messages)
      return cbaDone

  of cpTask:
    let planBody = readCyberPlan(cwd)
    let doc = parseCyberPlan(planBody)
    if not doc.valid:
      commitHarnessNotice(errLnS("cybernetic plan invalid: " & doc.err), messages)
      saveSessionReported(session, messages)
      return cbaDone
    var idx = st.currentTaskIndex
    if idx < 0 or idx >= doc.tasks.len or doc.tasks[idx].status != ctsPending:
      idx = nextPendingTaskIndex(doc)
      if idx < 0:
        return runCyberFinalReviewPhase(p, session, messages, cwd, planPath, planDisplay, st)
      st.currentTaskIndex = idx
      saveCyberState(cwd, st)
    let taskText = doc.tasks[idx].text
    var taskEvidence = buildGoalEvidence(messages)
    if messages.len > 0 and messages[^1]{"role"}.getStr == "assistant":
      let report = messages[^1]{"content"}.getStr.strip
      if report.len > 0:
        taskEvidence.add "\n\nAgent's final report (unverified, for identifying " &
          "missing prerequisites only):\n" & utf8ByteCutEnd(report, 2000)
    let taskDiff = buildSessionDiff(session.readCache)
    let priorBlocked = blockedTaskCount(doc)
    var check = runCyberTaskVerify(p, doc, idx, taskEvidence, taskDiff,
                                   priorBlocked)
    var retries = 0
    while true:
      accountSideCallUsage(session, messages, check.usage, contextWindowFor(p))
      if isInterrupted():
        onTurnInterrupted()
        saveSessionReported(session, messages)
        return cbaInterrupt
      if not check.emptyReply: break
      if retries >= MaxEmptyRetries:
        session.goalNotified = false
        commitHarnessNotice(
          errLnS("no verdict line in the reply - giving up after " &
            $MaxEmptyRetries & " retries"), messages)
        break
      inc retries
      commitEphemeralBytes(errLnS("no verdict line in the reply, retrying..."),
                           messages)
      incEmptyRetryLevel()
      if emptyReplyWait():
        eraseEphemeralStatus(messages)
        saveSessionReported(session, messages)
        onTurnInterrupted()
        return cbaInterrupt
      eraseEphemeralStatus(messages)
      check = runCyberTaskVerify(p, doc, idx, taskEvidence, taskDiff,
                                 priorBlocked)
    if not check.ok:
      let why = check.err.strip.splitLines[0]
      emitGoalStep(
        (if why.len > 0: "cybernetic task check unavailable (" & why & ")"
         else: "cybernetic task check unavailable") & ", retrying next turn")
      saveSessionReported(session, messages)
      return cbaDone
    case check.verdict.kind
    of gvkFeedback:
      sendCyberMsg(session, messages, cyberTaskFeedbackPrompt(idx, doc.tasks.len, taskText,
                                           check.verdict.feedback))
      return cbaContinue
    of gvkSatisfied, gvkBlocked:
      let newStatus = if check.verdict.kind == gvkBlocked: ctsBlocked else: ctsDone
      let updatedBody = setTaskStatus(planBody, idx, newStatus)
      try: writeFile(planPath, updatedBody)
      except OSError, IOError:
        commitHarnessNotice(
          errLnS("could not update " & planDisplay & ": " & getCurrentExceptionMsg()),
          messages)
      let vText =
        if check.prose.strip.len > 0: check.prose.strip
        elif check.verdict.feedback.strip.len > 0: check.verdict.feedback.strip
        elif check.verdict.kind == gvkBlocked: "Blocked"
        else: "Satisfied"
      recordTaskOutcome(st, CyberTaskOutcome(
        taskIndex: idx,
        taskText: taskText,
        verdict: check.verdict.kind,
        verdictText: vText,
        evidence: taskEvidence))
      st.canonicalTasks = parseCyberPlan(updatedBody).tasks
      st.phase = cpUpdating
      saveCyberState(cwd, st)
      sendCyberMsg(session, messages, cyberUpdaterPrompt(planDisplay, idx, doc.tasks.len,
                                      taskText, check.verdict.kind, vText))
      return cbaContinue
    of gvkAbort:
      let reason = "Aborted on task " & $(idx + 1) & " (" & taskText & "): " &
        check.verdict.feedback
      discard retireCyberRun(cwd, CyberAbortedName, reason)
      session.goalNotified = false
      saveSessionReported(session, messages)
      return cbaDone
    else:
      saveSessionReported(session, messages)
      return cbaDone

  of cpUpdating:
    if fileExists(planPath) and st.canonicalTasks.len > 0:
      let raw = readCyberPlan(cwd)
      let protected = restoreCanonicalTasks(raw, st.canonicalTasks)
      if protected != raw:
        try: writeFile(planPath, protected)
        except OSError, IOError: discard
    st.canonicalTasks.setLen 0
    clearCyberContext(p, session, messages, flailDet)
    let doc = parseCyberPlan(readCyberPlan(cwd))
    let nextAct = startNextCyberTask(session, messages, cwd, planDisplay, st, doc)
    if nextAct != cbaDone: return nextAct
    return runCyberFinalReviewPhase(p, session, messages, cwd, planPath, planDisplay, st)

  of cpFinalReview:
    return runCyberFinalReviewPhase(p, session, messages, cwd, planPath, planDisplay, st)

  of cpInactive:
    session.goalNotified = false
    return cbaDone

proc commitAssistantItem(content: string; restoreEditor = true;
                         attachReceipt = true) =
  # Emptiness is judged on the visible content, not the raw string: a
  # reply whose only text is checkpoint bookkeeping paints nothing, so it
  # must take the same empty-reply fallback as a bare empty reply. The
  # truncated trailing marker counts as bookkeeping too (the stream held
  # it back, so the commit must not paint it).
  let afterCommit =
    if attachReceipt: clearSubmittedReceiptState
    else: clearSubmittedTickerState
  if cutVisibleContent(content).strip.len == 0:
    let receipt = if attachReceipt: pendingReceiptBytes() else: ""
    var bytes = emptyAssistantBytes(attachReceipt, receipt)
    bytes.finishTranscriptItem()
    commitTranscriptBytes(bytes, restoreEditor, afterCommit)
    return
  var bytes = renderAssistantContentBytes(cutVisibleContent(content))
  bytes.trimTranscriptTail()
  let receipt = if attachReceipt: pendingReceiptBytes() else: ""
  if attachReceipt and receipt.len > 0:
    bytes.add "\r\n"
    bytes.add receipt
  bytes.finishTranscriptItem()
  commitTranscriptBytes(bytes, restoreEditor, afterCommit)

proc commitPendingReceiptAfterStream(restoreEditor = true;
                                    flushWithPrevious = true) =
  ## Streaming assistant content is already in scrollback. Once usage arrives,
  ## append only the receipt. With `flushWithPrevious` it joins the streamed
  ## answer it caps with no separator blank (design.md: "no blank line
  ## between the last output of the API call and its token receipt"); the
  ## all-tools-skipped fallback passes false because nothing of this call's
  ## output may be directly above it.
  var bytes = pendingReceiptBytes()
  if bytes.len == 0:
    return
  bytes.finishTranscriptItem()
  commitTranscriptBytes(bytes, restoreEditor, clearSubmittedReceiptState,
                        flushWithPrevious = flushWithPrevious)

proc commitTranscriptItem(formatBody: proc(): string; restoreEditor = true;
                          receipt = "") =
  var bytes = formatBody()
  if receipt.len > 0:
    bytes.trimTranscriptTail()
    bytes.add "\r\n"
    bytes.add receipt
  bytes.finishTranscriptItem()
  commitTranscriptBytes(bytes, restoreEditor)

proc tagCheckpoint*(msg: JsonNode, id: int) =
  ## Prefix an assistant message's content with a `[checkpoint N]` marker
  ## so a dmail-capable model can name a revert target. Only tagged for
  ## profiles whose tool schema includes `dmail`; every other family
  ## passes messages through untouched (no wire diff, no test churn).
  ## Skips nil content (tool-call-only messages) so the wire shape of the
  ## string-vs-null content field is preserved.
  if msg.kind != JObject: return
  let content = msg{"content"}
  if content == nil or content.kind != JString: return
  content.str = "[checkpoint " & $id & "]\n" & content.str

proc turnFinishedBody*(messages: JsonNode): string =
  ## The desktop-notification body for a finished turn. Same visibility
  ## rules as the transcript: checkpoint markers are harness bookkeeping,
  ## and an empty-reply marker renders as nothing, so neither belongs in
  ## a notification. "" means "send no notification".
  if messages.len == 0: return ""
  let last = messages[^1]
  if last.kind != JObject or last{"role"}.getStr != "assistant": return ""
  let body = last{"content"}.getStr
  if isEmptyReplyMsg(body.strip): return ""
  cutPartialTrailingMarker(stripCheckpointMarkers(body))

proc revertHistory*(messages: var JsonNode, checkpoint: int): bool =
  ## Truncate `messages` just before the assistant message whose content
  ## carries the `[checkpoint N]` marker. Orphaned tool results at the new
  ## tail are dropped too (the summarizer walks back from tool messages
  ## for the same reason; their assistant owner may sit before the
  ## checkpoint). Returns false when no marker matches; the caller leaves
  ## the conversation untouched.
  if messages == nil or messages.kind != JArray: return false
  let marker = "[checkpoint " & $checkpoint & "]"
  var cut = -1
  for i in countdown(messages.len - 1, 1):
    let m = messages[i]
    if m.kind != JObject or m{"role"}.getStr != "assistant": continue
    let content = m{"content"}
    if content != nil and content.kind == JString and
       content.str.startsWith(marker):
      cut = i
      break
  if cut < 0: return false
  # Everything before the tagged message survives as-is: any tool result
  # in there has its assistant owner right before it, also kept. (This is
  # different from the summarizer's walk-back, which keeps a TAIL and
  # must not start it on a tool message; here we keep a PREFIX.)
  messages.elems.setLen(cut)
  true

var pluginTurnCount = 0

var detachYieldHook*: proc(): bool {.closure, gcsafe.}
  ## Interactive RPC handoff probe: true when a graceful handoff is pending,
  ## so the turn yields at the next tool-batch step boundary (after the
  ## batch commits) instead of running to completion.

var turnYieldedToQueue* = false
  ## Set when a turn returns mid-loop because the user queued input (a
  ## prompt or a deferred system command) at a tool boundary: that batch's
  ## tool results sit unanswered in the conversation. The interactive
  ## drain reads this to send the model back in once the queue has
  ## emptied, so a system command executed during a turn runs without
  ## stranding the conversation until the next prompt.

var turnYieldedToolIds*: seq[string] = @[]
  ## Ids of the tool calls the yielded batch answered; the drain owes the
  ## model a follow-up only while those results are still in the
  ## conversation. A deferred command that merely appends to it (the
  ## `:sandbox allow ...` note is a user message) keeps the debt, a
  ## command that rewrites the history (`:clear`) drops it.

proc yieldedToolResultsPending*(messages: JsonNode): bool =
  ## True when every tool result the mid-loop yield left behind is still
  ## in the conversation: the model has not seen them, so the follow-up
  ## call is owed.
  if turnYieldedToolIds.len == 0: return false
  if messages == nil or messages.kind != JArray: return false
  for id in turnYieldedToolIds:
    var found = false
    for m in messages:
      if m.kind == JObject and m{"role"}.getStr == "tool" and
          m{"tool_call_id"}.getStr == id:
        found = true
        break
    if not found: return false
  true

func pluginToolBanner*(name, argsJson: string): string =
  ## Banner text for a plugin-registered tool: the tool name plus a
  ## squeezed one-line preview of its JSON arguments.
  var flat = argsJson.replace("{", "").replace("}", "")
    .replace("\"", "").replace("\n", " ")
  var outp: string
  var prevSpace = false
  for ch in flat:
    if ch in {' ', '\t', '\n'}:
      if not prevSpace and outp.len > 0: outp.add ' '
      prevSpace = true
    else:
      outp.add ch
      prevSpace = false
  if outp.len > 48: outp = outp[0 ..< 48] & "…"
  name & (if outp.len > 0: " " & outp else: "")

proc commitPendingSnapTurn(p: Profile; session: var Session;
                           messages: var JsonNode; content: string):
                          tuple[visible: string; error: string] =
  ## Turn 1 of bare `3code snap`: strip the control tag from the reply
  ## (display and transcript), then create the workspace the tag names —
  ## or the lowest free auto name when the tag is missing or malformed —
  ## and move the session into it, before any tool call of this turn can
  ## run. Returns the reply text without the tag plus an error message
  ## ("" when the workspace was entered).
  result.visible = content
  if not snapselect.pendingSnapActive(): return
  let sel = snapselect.applyPendingSnapReply(content)
  result.visible = sel.visible
  if isInterrupted():
    snapselect.abortPendingSnap()
    prompts.dropPendingSnapPrompt(messages, p, session.promptState)
    result.error = "snap: cancelled"
    return
  var entered: SnapEnterResult
  if sel.choice.ok:
    let cancelled = proc (): bool {.gcsafe.} = isInterrupted()
    entered = createSnapForSession(session, snapselect.pendingSnapParent(),
                                   sel.choice.name, sel.title,
                                   sel.choice.explicit,
                                   snapselect.pendingSnapHonourGitignore(),
                                   snapselect.pendingSnapAlternateIgnoreFile(),
                                   cancelled = cancelled)
  # Either the pending state is spent (the workspace was named) or it is
  # abandoned with the session staying in the parent: both drop the
  # Turn-1 instruction from the system prompt.
  if not sel.choice.ok or not entered.ok:
    let why = if not sel.choice.ok: sel.choice.rejected else: entered.error
    snapselect.abortPendingSnap()
    prompts.dropPendingSnapPrompt(messages, p, session.promptState)
    result.error = "snap: " & why
    return
  snapselect.markPendingSnapEntered(entered.name, entered.title, entered.path)
  prompts.dropPendingSnapPrompt(messages, p, session.promptState)

proc runTurns*(p: Profile, messages: var JsonNode, session: var Session;
    pendingMessage = false): bool =
  ## Returns true if the turn was interrupted by the user (Ctrl-C / ESC).
  ## Callers use this to skip end-of-turn side effects like desktop
  ## notifications: the user was at the keyboard to cancel, so alerting
  ## them that the turn finished would be noise.
  ##
  ## `pendingMessage` marks a turn that only exists to deliver a prompt the
  ## user already submitted while an earlier turn ran (the queue drain).
  ## A cancel press that lands before such a turn's request goes out was
  ## aimed at the turn that just ended - a mashed Esc, or a press still in
  ## flight during the teardown - not at the message the user queued. It
  ## must not swallow that message: see the pre-call guard in the loop.
  ## Headless (library) sessions installed their own hooks at session init;
  ## reinstalling the terminal set would clobber them (and paint on a tty
  ## that isn't there), so only the terminal path re-installs here.
  if termengine.engineOutputEnabled:
    installApiStreamHooks()
  clearInterrupted()
  turnYieldedToQueue = false
  turnYieldedToolIds.setLen 0
  # First-turn dispatch gate: a tool must never start while a bare
  # `3code snap` reply still has to create, lock and enter its workspace.
  # `commitPendingSnapTurn` resolves the pending state before the loop;
  # this hook is the last line of defense in the shell executor (including
  # any tool path that bypasses the turn loop's pre-dispatch commit).
  let snapGate: streamexec.ToolStartGate =
    proc (): tuple[ok: bool; error: string] {.closure.} =
      if snapselect.pendingSnapActive():
        (false, "snap: workspace not entered before tool dispatch")
      else:
        (true, "")
  let prevToolGate = streamexec.getToolStartGate()
  streamexec.setToolStartGate(snapGate)
  defer: streamexec.setToolStartGate(prevToolGate)
  # `beginTurn` hides the terminal cursor for the duration of the
  # turn (streaming + tool exec); the `❯ ` glyph remains on screen as
  # the visible-but-not-blinking caret. `endTurn` shows the cursor again so
  # readline lands on a typing-ready row. The token receipt for the
  # turn that just completed is *not* rendered here — it lives in
  # `pendingHint` and is painted in place of the previous bar at
  # user-submit time by `emitUserSubmit`.
  beginTurn()
  inc pluginTurnCount
  pluginOnTurnStart(pluginTurnCount, session.lastPromptTokens)
  var turnT0 = epochTime()
  defer:
    pluginOnTurnEnd(pluginTurnCount, session.lastPromptTokens,
      session.usage.completionTokens, session.usage.reasoningTokens,
      ((epochTime() - turnT0) * 1000).int, isInterrupted(),
      session.savePath)
  var turnEnded = false
  template finishTurn() =
    if not turnEnded:
      endTurn(repaintPrompt = not isInterrupted())
      turnEnded = true
  defer: finishTurn()
  # Empty-content auto-handling state (lives at turn scope so it survives
  # the `continue` that re-enters the loop for an escalation/steering retry).
  # "length" escalations reuse the same conversation and just bump max_tokens;
  # "stop"/unknown steering appends a nudge. Both are bounded so a hostile or
  # broken provider can't pin the turn in a retry loop. See the empty-handling
  # block below (after toolCalls is computed).
  var
    wire = p                      # mutable copy: length-retries demote reasoning
                                  # effort here instead of only raising the budget
    maxTokensOverride = 0          # > 0 replaces known-good max_tokens
    lengthEscalations = 0          # "length" retries so far this turn
    steerAttempts = 0              # "stop"/unknown steering retries
    loopSteers = 0                 # reasoning-loop cut re-prompts this turn
    emptyRetries = 0               # bare empty-reply resends after smart-handling
    flailDet: FlailDetector        # identical-consecutive-tool-call guard
    nextCheckpoint = 0             # id of the marker on the next assistant message
    summarizedOn400 = false       # opaque-400 recovery fired this turn (one-shot)
    rolloverDue = false           # a context collapse happened; the mode's
                                  # handoff waits for tool pairing to settle
    consecShots = 0                # screenshots since the last other action
  # A context collapse is a context clear for a mode with a rollover
  # duty: the fresh context re-anchors at the mode file. Receipted like
  # every harness act. Deferred past the tool loop when the collapsing
  # reply carries unanswered tool_calls (a user message between an
  # assistant's calls and their results orphans the pairing).
  template injectRollover() =
    let m = activeMode(session.cwd, messages, session.goalSteps)
    if not noMode(m) and m.rolloverNote != nil:
      let body = readModeText(m, session.cwd, messages)
      let note = m.rolloverNote(body)
      messages.add note
      let counts = m.taskCounts(body)
      let rolloverReceipt = receiptBytes(
        "auto: " & m.name & " rollover - plan at " &
          modeFileLabel(m) &
          (if counts.len > 0: " (" & counts & ")" else: ""))
      termengine.noteNonMessageTail(rolloverReceipt, messages.len)
      commitTranscriptBytes(rolloverReceipt, true)
      commitTranscriptBytes(
        formatItem(agentPromptItem(note{"content"}.getStr)), true)
      saveSessionReported(session, messages)
  # Computer use activates once per run, before the first request: the
  # backend probe, the `shot` script and the one-time note all happen
  # here so every entry path (REPL :command, --computer flag, config
  # line, library session) behaves identically. A probe failure or a
  # non-vision profile surfaces once and disarms the tool for the run.
  if computerUseEnabled and not session.computerActivated:
    session.computerActivated = true
    block computerGate:
      if not p.vision:
        computerUseEnabled = false
        commitTranscriptBytes(errLnS(
          "computer use unavailable: " & p.model & " cannot see images — " &
          "a vision model (glm-5.4 on zai) is required"), true)
        break computerGate
      let (ok, err) = screen.ensureComputerUse(sessionIdFromPath(session.savePath))
      if not ok:
        computerUseEnabled = false
        commitTranscriptBytes(errLnS(err), true)
        break computerGate
      let sp = screen.shotScriptPath(sessionIdFromPath(session.savePath))
      messages.add %*{"role": "user", "content": computerUseNote(sp)}
    saveSessionReported(session, messages)
  # dmail is offered only when the active profile's tool schema includes
  # it (kimi family); the marker tagging below keys off the same flag.
  var dmailEnabled = false
  if p.family == "kimi":
    let tools = setup(p).tools
    if tools != nil and tools.kind == JArray:
      for t in tools:
        if t{"function"}{"name"}.getStr == "dmail":
          dmailEnabled = true
          break
  const
    MaxConsecutiveShots = 3  # captures without an intervening action, then a note
    MaxLengthEscalations = 3
    MaxSteerAttempts = 1
    MaxLoopSteers = 2
    EmptyReplySteerMsg = "Your last reply came back empty. Answer now, " &
                        "or continue with a tool call."
    ReasoningLoopSteerMsg = "Your last reply was cut because your reasoning " &
                        "kept repeating itself. Answer now, or continue with " &
                        "a tool call."
  decayEmptyRetryLevel(epochTime())
  # Publish the conversation id for the OpenCode Zen/Go session header
  # (stable across turns → routing/token-cache affinity). Recomputed every
  # turn because :clear/akClear rotate savePath mid-conversation. A session
  # with no savePath mints a one-shot id so the whole turn (tool-call loop,
  # retries) shares one header value.
  let sid = sessionIdFromPath(session.savePath)
  conversationId = if sid != "": sid else: oneShotSessionId()
  # Discipline baselines bind at turn start: the armed mode's file bytes
  # and the change-log count as the turn begins. Arming no longer runs a
  # kickoff turn that would bind them at write time, so the first check
  # after an arm still judges this turn's own delta (the boundary
  # re-baselines after each check for the next turn).
  let startMode = activeMode(session.cwd, messages, session.goalSteps)
  if not noMode(startMode):
    session.modeSnapshot = readModeText(startMode, session.cwd, messages)
    if session.readCache == nil: session.readCache = newReadCache()
    session.changeCountStart = session.readCache.changes.len
    # The tree manifest arms with the mode and only then: outside a mode
    # there is no walk, no post-bash fold, no diffing — the change log
    # records only what the tool executors themselves observe.
    syncManifest(session.readCache, session.cwd,
                 modeFilePath(startMode, session.cwd), true)
  else:
    syncManifest(session.readCache, session.cwd, "", false)
  while true:
    var usage: Usage
    var msg: JsonNode
    # Runtime-internal journal records (context notice, turn-end lines)
    # anchor against this; it is the messages length their commits sit at.
    journalAnchorMessagesLen = messages.len
    if pendingMessage and isInterrupted():
      # The interrupt that ended the previous turn is spent: the user
      # queued this message before pressing it, and the press was aimed at
      # the request that just stopped. Aborting here would pair the queued
      # prompt with the next one in the same request (its own turn, its own
      # echo, and its own answer lost), which reads as "only the most
      # recent message was sent". Clear it and let this message go out; a
      # press arriving once the request is in flight still interrupts.
      clearInterrupted()
    try:
      msg = callModel(wire, messages, usage, session.lastPromptTokens,
        maxTokensOverride)
    except ApiError as e:
      if isInterruptedMsg(e.msg):
        saveSessionReported(session, messages)
        onTurnInterrupted()
        # onTurnInterrupted already stopped the spinner/bar-tick and
        # repainted the editor via writeTranscriptWithFatPrompt; the
        # deferred endTurn would erase that and reset the cursor to col 0.
        turnEnded = true
        return true
      # Opaque 400 recovery (issue #48): a gateway can reject a request
      # for being byte-large while the token count is still far under the
      # context window, so the proactive summarize never fires and the
      # same history would 400 again on every resend. Zen's reply is a bare
      # `inference_failed` with no overflow wording, so there is nothing
      # to classify; the only signal is 400 + a history big enough to
      # shrink. Collapse it once and retry; a 400 that survives a fresh
      # summarize is a real request defect, so the guard is one-shot per
      # turn.
      if e of HttpError and cast[ref HttpError](e).code == 400 and
          not summarizedOn400 and messages.len >= SummarizeKeepRecent + 4:
        summarizedOn400 = true
        # Prefer a real recap; if the summarizer meta-call fails too (its
        # payload is clipped to fit, but an even tighter envelope or a
        # broken route kills it anyway), drop the middle locally rather
        # than leave the session permanently dead.
        let summarized = summarizeHistory(messages, wire)
        let collapsed =
          if summarized > 0: summarized
          else: applySummary(messages, OverflowFallbackSummary)
        if collapsed > 0:
          # Compaction rewrote the history the step anchors point into;
          # the verify rows are collateral of the collapse (like the
          # prose they accompanied), not something to re-pin wrong.
          session.goalSteps.setLen 0
          saveSessionReported(session, messages)
          let collapsedNotice = hintLnS(
            "· request rejected as too large; collapsed " &
              $collapsed & " message" &
              (if collapsed == 1: "" else: "s") &
              (if summarized > 0: " into a recap" else: " without a recap") &
              ", retrying")
          termengine.noteNonMessageTail(collapsedNotice, messages.len)
          commitTranscriptBytes(collapsedNotice, true)
          # The failed call's reply was never appended, so pairing is
          # settled: the handoff rides the retry directly.
          injectRollover()
          continue
      # Transport retry budget exhausted (or another fatal callModel error).
      # `callModel` already stopped the spinner, but the deferred `endTurn`
      # below still owns the prompt repaint, and the outer catch path used
      # to `stdout.styledWriteLine` the error after that repaint — which
      # stranded the caret one row above the prompt on the stale spinner
      # row and made the next keystroke land in scrollback. Render the
      # error through the transcript primitive (same as the empty-content
      # branches above) so the prompt lands in the right place and the
      # error is part of the same scrollback block as the rest of the
      # turn. `endTurnAfterTranscriptAppend` finalizes the turn without
      # rewriting the prompt.
      saveSessionReported(session, messages)
      commitTurnEndNotice(errLnS(e.msg))
      endTurnAfterTranscriptAppend(failed = true)
      turnEnded = true
      return false
    session.usage.promptTokens += usage.promptTokens
    session.usage.completionTokens += usage.completionTokens
    session.usage.totalTokens += usage.totalTokens
    session.usage.cachedTokens += usage.cachedTokens
    session.usage.reasoningTokens += usage.reasoningTokens
    session.lastPromptTokens = usage.promptTokens
    if isInterrupted():
      saveSessionReported(session, messages)
      onTurnInterrupted()
      # onTurnInterrupted already stopped the spinner/bar-tick and
      # repainted the editor via writeTranscriptWithFatPrompt; the
      # deferred endTurn would erase that and reset the cursor to col 0.
      turnEnded = true
      return true
    var content = msg{"content"}.getStr("")
    if snapselect.pendingSnapActive():
      # Bare `3code snap`, Turn 1: the reply's `<snap ... />` control tag
      # names the workspace (no usable tag falls back to the lowest free
      # auto name). The tag never reaches the transcript, and the workspace
      # exists and is entered before any tool call of this turn runs.
      let snapTurn = commitPendingSnapTurn(p, session, messages, content)
      content = snapTurn.visible
      if msg{"content"} != nil and msg{"content"}.kind == JString:
        msg["content"] = %content
      if snapTurn.error.len > 0:
        saveSessionReported(session, messages)
        commitTurnEndNotice(errLnS(snapTurn.error))
        endTurnAfterTranscriptAppend(failed = true)
        turnEnded = true
        return false
    let streamedLive = contentStreamedLive
    contentStreamedLive = false
    # Reasoning that reached no live stream — a `streaming = off` call, or a
    # provider that reports it only on the finished message — commits here as
    # its own item ahead of any assistant content, the position the replay
    # walk gives it after the session log's `reasoning` record. When the live
    # stream did paint it, the item is already in scrollback and committing
    # again would duplicate it.
    let reasoningLive = reasoningStreamedLive
    reasoningStreamedLive = false
    if showReasoningEnabled and not reasoningLive:
      let reasoning = msg{"reasoning_content"}.getStr("")
      if reasoning.strip.len > 0:
        commitTranscriptBytes(formatItem(reasoningItem(reasoning)), true)
    let tcNode = msg{"tool_calls"}
    let toolCalls =
      if tcNode != nil and tcNode.kind == JArray: tcNode
      else: newJArray()
    let finishReason = msg{"finish_reason"}.getStr("")
    # Emptiness is judged on what would paint (markers stripped, truncated
    # marker tail cut): a kimi marker-echo loop that exhausts the output
    # budget mid-tag is an empty reply to the user (field shape: hundreds
    # of `[checkpoint N]` lines, stream cut at a bare `[`), so it must take
    # the empty-reply recovery, not commit as a one-character reply.
    let replyIsEmpty = cutVisibleContent(content).strip.len == 0
    if replyIsEmpty and toolCalls.len == 0:
      # Empty assistant turn. Try the targeted recoveries first (reasoning
      # loop steer, escalate the budget on "length", steer on
      # "stop"/unknown), then fall back to a bare resend. A hostile or
      # broken provider can't pin the turn: each path has its own ceiling,
      # and the final resend loop is bounded by MaxEmptyRetries. This is a
      # conversational concern, kept out of callModel's transport retry
      # block.
      if finishReason == ReasoningLoopFinish and loopSteers < MaxLoopSteers:
        # The stream guard cut the model out of a thinking repetition loop
        # (see api.nim). Budget escalation is the wrong medicine - the
        # model is stuck, not starved - and a bare resend would just re-cut,
        # so steer with a note that names the failure, then give up cleanly
        # once the steers are spent (below).
        inc loopSteers
        messages.add msg
        messages.add %*{"role": "user", "content": ReasoningLoopSteerMsg,
                        "agentSent": true}
        saveSessionReported(session, messages)
        commitTranscriptBytes(
          formatItem(agentPromptItem(ReasoningLoopSteerMsg)), true)
        incEmptyRetryLevel()
        if emptyReplyWait():
          saveSessionReported(session, messages)
          onTurnInterrupted()
          turnEnded = true
          return true
        debugOut &"runTurns: reasoning-loop steer-retry {loopSteers}/{MaxLoopSteers}"
        continue
      if finishReason == ReasoningLoopFinish:
        # Still looping after MaxLoopSteers re-prompts: the model cannot
        # leave the loop on its own. Commit the empty turn and end with a
        # notice instead of feeding the bare-resend loop a cut every time.
        messages.add msg
        saveSessionReported(session, messages)
        commitTurnEndNotice(
          errLnS("reasoning loop - giving up after " & $MaxLoopSteers &
            " re-prompts"))
        endTurnAfterTranscriptAppend(failed = true)
        turnEnded = true
        break
      # Only treat an empty reply as budget-starved when it actually hit
      # the output ceiling: `finish_reason == "length"`, or the provider
      # returned as many completion tokens as the request's cap allowed
      # (some endpoints report `"stop"` even when cut at `max_tokens`).
      # Comparing against `sentMaxTokens > 0` avoids falsely matching
      # uncatalogued models (`maxTokens == 0`), and we do NOT treat
      # `usage.reasoningTokens > 0` alone as length starvation: a
      # reasoning-only `"stop"` reply well below the cap falls through to
      # `steerAttempts`, preserving its `reasoning_content` in history and
      # prompt cache instead of discarding it and demoting effort.
      let sentMaxTokens =
        if maxTokensOverride > 0: maxTokensOverride
        else: knownGoodGeneration(wire).maxTokens
      let budgetStarved =
        finishReason == "length" or
        (sentMaxTokens > 0 and usage.completionTokens >= sentMaxTokens)
      if budgetStarved and lengthEscalations < MaxLengthEscalations:
        # A forced-thinking model that spent the whole budget on reasoning
        # and returned nothing will usually do it again at 2x the budget:
        # the thinking scales with effort, not with headroom. Demote the
        # effort first (one rung down the model's own ladder; verified
        # against Z.ai: effort high starves 400-token budgets that effort
        # low finishes in 1k) and only raise the budget once effort is
        # already at the floor or the family has no graded knob. The
        # ladder must be the model's own supported set, stepped down one
        # entry at a time: a hardcoded high -> low sent Mistral (none/high
        # only) a value its API rejects with 400, turning the recovery
        # into a dead turn. Budget bumps are also clamped by the model's
        # real output cap (131k on GLM-5.3, 384k on DeepSeek-V4); if
        # neither effort nor budget can move further, fall through to
        # steering instead of burning identical retries at the cap.
        var demoted = false
        var nextReasoning = wire.reasoning
        block demote:
          let ladder = defaultReasoningsFor(providerOf(wire), wire.model,
            wire.family)
          let idx = ladder.find(wire.reasoning)
          if idx <= 0: break demote
          nextReasoning = ladder[idx - 1]
          demoted = true
        var nextBudget = maxTokensOverride
        if not demoted:
          let cap = maxOutputTokensFor(wire)
          let bumped =
            if sentMaxTokens > 0: min(sentMaxTokens * 2, cap)
            else: min(max(usage.completionTokens * 2, 16_384), cap)
          if bumped > sentMaxTokens:
            nextBudget = max(maxTokensOverride, bumped)
        if demoted or nextBudget > maxTokensOverride:
          inc lengthEscalations
          if demoted: wire.reasoning = nextReasoning
          else: maxTokensOverride = nextBudget
          let backoff = emptyReplyBackoffS()
          let lengthNotice = errLnS(
            (if demoted: "finished by length, retrying with lower " &
              "reasoning effort" else: "finished by length, retrying with " &
              humanTokens(maxTokensOverride) & " token budget") & " in " &
              $backoff & "s")
          termengine.noteNonMessageTail(lengthNotice, messages.len)
          commitTranscriptBytes(lengthNotice, true)
          incEmptyRetryLevel()
          if emptyReplyWait():
            saveSessionReported(session, messages)
            onTurnInterrupted()
            turnEnded = true
            return true
          debugOut &"runTurns: empty length-retry {lengthEscalations}/{MaxLengthEscalations} max_tokens={maxTokensOverride} reasoning={wire.reasoning}"
          continue
      if steerAttempts < MaxSteerAttempts:
        inc steerAttempts
        # Append the empty assistant turn (so the exchange stays paired) plus
        # a short steering user message that names the observed problem and
        # leaves the tool path open (an empty reply is not always a finished
        # model demanding a final answer), then retry with the nudged history.
        messages.add msg
        messages.add %*{"role": "user", "content": EmptyReplySteerMsg,
                        "agentSent": true}
        saveSessionReported(session, messages)
        commitTranscriptBytes(
          formatItem(agentPromptItem(EmptyReplySteerMsg)), true)
        incEmptyRetryLevel()
        if emptyReplyWait():
          saveSessionReported(session, messages)
          onTurnInterrupted()
          turnEnded = true
          return true
        debugOut &"runTurns: empty steer-retry {steerAttempts}/{MaxSteerAttempts}"
        continue
      # Smart-handling exhausted (or never applicable). Retry the bare call,
      # surfacing whatever signal the reply carried as the reason. Bounded so
      # a permanently-empty provider gives up rather than looping forever.
      if emptyRetries < MaxEmptyRetries:
        inc emptyRetries
        let reason =
          if finishReason.len > 0: finishReason
          elif usage.reasoningTokens > 0: "reasoning only"
          else: "no content, no tool calls"
        let backoff = emptyReplyBackoffS()
        let emptyNotice = errLnS(
          "empty reply: " & reason & ". retrying " &
            $emptyRetries & "/" & $MaxEmptyRetries & " in " & $backoff & "s")
        termengine.noteNonMessageTail(emptyNotice, messages.len)
        commitTranscriptBytes(emptyNotice, true)
        incEmptyRetryLevel()
        if emptyReplyWait():
          saveSessionReported(session, messages)
          onTurnInterrupted()
          turnEnded = true
          return true
        debugOut &"runTurns: empty resend {emptyRetries}/{MaxEmptyRetries} finishReason={finishReason}"
        continue
      # All retries exhausted. Persist the empty turn and surface a final
      # notice so the user knows the model gave nothing back.
      messages.add msg
      saveSessionReported(session, messages)
      commitTurnEndNotice(
        errLnS("empty reply - giving up after " & $MaxEmptyRetries &
          " retries"))
      endTurnAfterTranscriptAppend(failed = true)
      turnEnded = true
      break
    if dmailEnabled:
      tagCheckpoint(msg, nextCheckpoint)
      inc nextCheckpoint
    messages.add msg
    saveSessionReported(session, messages)
    let window = contextWindowFor(p)
    var action = decideContextAction(usage.promptTokens, window, messages.len)
    # Zen byte-envelope guard: the token threshold above cannot predict a
    # request-size rejection (bytes and tokens are different axes), so for
    # the gateways known to enforce one, the exact body size just sent
    # drives the same collapse proactively — before any route can 400 it.
    var byteGuard = false
    if action == caNone and providerOf(p) in ["opencode", "opencodego"] and
        lastRequestBodyBytes >= SummarizeByteGuardBytes:
      action = caSummarize
      byteGuard = true
    # Tesseracted message-count guard: the gateway (hosted Kolibri-1)
    # rejects a request with more than 80 `messages` entries with an
    # opaque 400, far under the token window, so like the byte guard
    # this fires the same collapse on the axis the route actually
    # validates. Self-hosted kolibri carries no such cap and stays
    # unguarded. See MaxMessagesTesseracted for the cap and headroom.
    var msgGuard = false
    var msgGuardCount = 0
    if action == caNone and providerOf(p) == "tesseracted" and
        messages.len >= MaxMessagesTesseracted:
      action = caSummarize
      msgGuard = true
      msgGuardCount = messages.len
    case action
    of caSummarize:
      let summarized = summarizeHistory(messages, p)
      if summarized > 0:
        session.goalSteps.setLen 0
        let summarizeNotice = hintLnS(
          &"· summarized {summarized} message" &
            (if summarized == 1: "" else: "s") &
            (if byteGuard:
               &" (request body {humanBytes(lastRequestBodyBytes)}; gateway byte guard)"
             elif msgGuard:
               &" ({msgGuardCount} messages; tesseracted message-count guard)"
             else:
               &" (context at {humanTokens(usage.promptTokens)}/{humanTokens(window)} tokens)"))
        termengine.noteNonMessageTail(summarizeNotice, messages.len)
        commitTranscriptBytes(summarizeNotice, true)
        saveSessionReported(session, messages)
        # This reply's tool_calls may still be unanswered: defer the
        # handoff to the point just after their results land, or inject
        # now when there are none.
        if toolCalls.len > 0: rolloverDue = true
        else: injectRollover()
    of caNone: discard
    if toolCalls.len > 0:
      debugOut $toolCalls.len & " tool calls"
      # Each emit (blank row, assistant content, pending banner, tool
      # output, halt notice) is wrapped in `writeTranscriptWithFatPrompt` so
      # bar+prompt are repainted directly below after the write. The
      # bar+prompt remain on screen for the entire tool exec — including
      # the seconds while runAction blocks on the bash command between
      # the pending banner and the timed result. (Wrapping the whole
      # block in one transcript write is wrong: it clears at start, repaints
      # at end, so bar/prompt are invisible while the command runs.)
      # When the model emits both content and tool calls, the token receipt
      # belongs under the LAST tool of the turn, not under the prose. Attaching
      # it to the prose item here would render the receipt between the answer
      # and the tool calls it documents. Defer it instead.
      var deferredReceipt = pendingReceiptBytes()
      if content.strip.len > 0:
        # Streamed content is already in scrollback; non-streamed content is
        # committed here as a receipt-less item. Either way, the pending
        # receipt (captured above) caps the last tool below so the turn's
        # token usage lands in scrollback even when the model emits only
        # tool calls and no prose.
        if not streamedLive and
           not (toolCalls.len > 0 and
                cutVisibleContent(content).strip.len == 0):
          # The second guard keeps live in sync with replay: an empty or
          # marker-only text paired with tool calls renders nothing (the
          # grey empty-reply fallback is for the final tool-less reply),
          # so it must not commit a fallback row the replay suppresses.
          commitAssistantItem(content, attachReceipt = false)
      # The last tool that will actually reach its commit is the one the
      # deferred receipt caps. Tools that are interrupted or have malformed
      # arguments skip their transcript commit, so the cap may fall to an
      # earlier tool or be left over for a trailing commit after the loop.
      var lastCommitIdx = -1
      for i in 0 ..< toolCalls.len:
        let tc = toolCalls[i]
        let fn = tc{"function"}
        let argsStr =
          if fn != nil and fn.kind == JObject: fn{"arguments"}.getStr("") else: ""
        block malformedCheck:
          if argsStr.len > 0:
            try: discard parseJson(argsStr)
            except CatchableError: break malformedCheck
          lastCommitIdx = i
      var queuedUser = false # User submitted while tools were running.
      var cleared = false  # akClear: rebuild and continue loop
      var dmailRevert = false  # akDMail: history truncated, continue loop
      var flailAbort = false  # flail detector fired past all escalations
      var flailAbortNote = ""  # the abort note sent to the model
      # One escalation rung per model response: the model cannot have
      # reacted to a note it has not seen yet, so flags later in this same
      # batch reuse the current rung instead of advancing the ladder.
      flailDet.flaggedInBatch = false
      for i in 0 ..< toolCalls.len:
        let tc = toolCalls[i]
        let id = tc{"id"}.getStr
        if isInterrupted():
          # still emit a tool response so the assistant message's tool_calls
          # are all paired; the model sees the cancellation on the next turn.
          let stopMsg = InterruptedByUserMsg
          messages.add %*{"role": "tool", "tool_call_id": id,
                          "content": stopMsg}
          continue
        let fn = tc{"function"}
        let name = if fn != nil and fn.kind == JObject: fn{"name"}.getStr else: ""
        var argsStr =
          if fn != nil and fn.kind == JObject: fn{"arguments"}.getStr("") else: ""
        # Plugin pre-gate BEFORE the flail fingerprint: a rewrite is
        # fingerprinted in its rewritten form (no free flail evasion), a
        # veto skips execution with the pairing intact, a takeover
        # supplies the whole result, a wrap sandwiches the original run.
        let pre = pluginOnToolPre(name, argsStr, id, p.family)
        argsStr = pre.args
        if pre.kind == tpkVeto:
          session.toolLog.add ToolRecord(
            banner: "! " & name & " (vetoed)",
            output: pre.note, code: -1, kind: akError)
          messages.add %*{"role": "tool", "tool_call_id": id,
                          "content": pre.note, "agentSent": true}
          commitTranscriptBytes(
            formatItem(agentPromptItem(pre.note)), true)
          continue
        # Loop verdicts never skip execution: the result is real data for
        # the model to judge, and the scrollback shows exactly what was
        # tried. Every harness note on the call (this loop warning, a
        # killed-at-the-cap run's timeout) rides on top of the tool result
        # content, shows as its own `»` agent-prompt item, and the note
        # field on the tool message lets the resumed replay render both
        # the tool banner and the note instead of burying it in output.
        var harnessNote = ""
        case flailDet.observeCall(name, argsStr)
        of fvOk: discard
        of fvEscalate:
          harnessNote = flailEscalationMessage(flailDet.escalations)
          debugOut &"flail: repeat of {name}, escalation " &
            "{flailDet.escalations}/{FlailMaxEscalations}; executing anyway"
        of fvAbort:
          # Still looping after all recovery attempts. This call executes
          # too; once its result is paired the turn stops and control
          # returns to the user. The abort note's live rendering is the
          # turn-end notice, not a per-call `»` item.
          debugOut &"flail: repeat of {name} after " &
            "{FlailMaxEscalations} escalations; aborting turn"
          flailAbortNote =
            "Turn aborted: the same tool call was repeated after three " &
            "warnings; you did not change course."
          harnessNote = flailAbortNote
          flailAbort = true
        let (args, argsMalformed, parseErr) =
          block:
            var a: JsonNode
            var bad = false
            var err = ""
            try: a = parseJson(if argsStr == "": "{}" else: argsStr)
            except CatchableError as e:
              debugOut "tool_call " & name &
                " has malformed arguments JSON (" & e.msg & "): " & argsStr
              a = newJObject()
              bad = true
              err = e.msg
            (a, bad, err)
        let toolStub = tc{"stub"}
        let idx = session.toolLog.len + 1
        if argsMalformed:
          debugOut "tool done: " & name &
            " code=-1 (malformed args, skipping execution)"
          session.toolLog.add ToolRecord(
            banner: "! " & name & " (malformed args)",
            output: "malformed arguments: " & argsStr, code: -1, kind: akBash)
          messages.add %*{"role": "tool", "tool_call_id": id,
            "content": "ERROR: tool arguments arrived truncated or malformed: " &
              parseErr & ". Re-emit this tool call."}
          continue
        let act =
          if pluginsHaveTool(name):
            Action(kind: akPlugin, path: name, body: pluginToolBanner(name, argsStr))
          else:
            toolCallToAction(p.family, name, args)
        # Screenshot cap: captures are expensive (image tokens on the wire)
        # and a run of them with no action between is avoidance, not
        # observation. Identical consecutive calls are the flail
        # detector's; this catches the varying-args variant.
        if act.kind == akScreenshot:
          inc consecShots
          if consecShots > MaxConsecutiveShots:
            let note = "SYSTEM: " & $consecShots & " screenshots in a row " &
              "with no action between them. You already see the current " &
              "screen — act on it (the shot script) or reply; another " &
              "capture changes nothing."
            session.toolLog.add ToolRecord(
              banner: "! screenshot (cap)", output: note, code: -1,
              kind: akError)
            messages.add %*{"role": "tool", "tool_call_id": id,
                            "content": note}
            commitTranscriptBytes(
              errLnS("screenshot cap: repeated captures without an " &
                "intervening action; demanding one from the model"), true)
            continue
        else:
          consecShots = 0
        let silent = isSkillRead(act)
        let toolT0 = epochTime()
        if session.readCache == nil: session.readCache = newReadCache()
        var streamedOutputShown = false
        # withBarTick is the RAII scope: the bar-tick thread is stopped on
        # any exit (normal, exception, return) — it can't be leaked by a
        # forgotten stopBarTick, the class of bug that froze the footer
        # with an ever-climbing seconds counter and a dead prompt.
        var r: string
        var code: int
        var diff: string
        var timeoutNote = ""  # harness note from a run killed at its cap
        withBarTick(currentBarLabel):
          try:
            (r, code, diff) =
              if pre.kind == tpkTakeover:
                (pre.note, pre.code, "")
              elif act.kind == akPlugin:
                let pr = pluginToolExec(name, argsStr)
                (pr.output, pr.code, "")
              elif act.kind == akBash:
                runBashWithViewport(
                  act, session.readCache, toolStub, idx,
                  addr streamedOutputShown, addr timeoutNote)
              else:
                if toolStub != nil and toolStub.kind == JObject:
                  stubToolCallResult(toolStub)
                elif toolAskGateApplies(act):
                  runActionWithAskGate(act, session.readCache, p.vision,
                                       sessionImageDir(session.savePath), idx)
                else:
                  let plain = runAction(act, session.readCache, p.vision,
                                        sessionImageDir(session.savePath))
                  if act.kind == akWebFetch and plain.code != 0 and
                      sandboxEnabled and sandbox.active and askGateAvailable() and
                      lastWebFetchBlockedHost.host.len > 0 and
                      sandbox.askCoveredHost(lastWebFetchBlockedHost.host,
                                             lastWebFetchBlockedHost.port):
                    runActionWithAskGate(act, session.readCache, p.vision,
                                         sessionImageDir(session.savePath), idx)
                  else:
                    plain
          except CatchableError as e:
            r = "ERROR: tool execution failed: " & e.msg
            code = -1
            diff = ""
        if pre.kind == tpkWrap:
          r = pre.note & "\n" & r &
              (if pre.post.len > 0: "\n" & pre.post else: "")
        # A run killed at its cap gets the same treatment as a loop
        # warning: its own `»` item above the tool result, and the text
        # prefixed to what the model reads back. Both can land on one
        # call (a repeated call that also timed out), so the notes stack.
        if timeoutNote.len > 0:
          harnessNote = if harnessNote.len == 0: timeoutNote
                        else: harnessNote & "\n" & timeoutNote
        # A granted bash command ran a second time (the ask gate painted
        # the sandbox-icon note in scrollback while it waited). The model
        # gets the same sentence on its tool result: harness text in the
        # one slot every provider expects it, recorded on the message so a
        # resumed session replays the note item too.
        let sandboxNote =
          if act.kind == akBash: bashRetryNote else: ""
        bashRetryNote = ""
        if act.kind == akPlan and code == 0:
          session.plan = act.plan
        let toolElapsed = epochTime() - toolT0
        debugOut &"tool done: {act.kind} code={code} elapsed={toolElapsed:.2f}"
        pluginOnToolResult(name, argsStr, r, code,
                           (toolElapsed * 1000).int, diff)

        # Feed the no-progress signal: a failed call (code != 0) is
        # recorded per fingerprint, so a spaced re-try of that exact call
        # counts toward a loop; an immediately retried failed mutation
        # counts heaviest. Successful calls never arm the signal, so
        # legitimate polling is untouched. Uses the tool's own exit
        # verdict, so it costs nothing extra at runtime.
        flailDet.noteResult(name, argsStr, madeChange = code == 0, output = r)

        session.toolLog.add ToolRecord(banner: bannerFor(act), output: r,
          command: if act.kind == akBash: act.body else: "",
          code: code, kind: act.kind, plan: act.plan)
        let isReceiptCap = deferredReceipt.len > 0 and i == lastCommitIdx
        if not silent:
          appendItem(
            if followTouchedFor(idx):
              followedToolItem(act, code, idx, r, toolElapsed.int)
            else:
              toolItem(act, r, code, idx, diff, toolElapsed.int),
            receipt = if isReceiptCap: deferredReceipt else: "")
          followFinish(idx)
        else:
          followFinish(idx)
          commitTranscriptItem(proc(): string =
            skillLoadedBytes(act)
          , receipt = if isReceiptCap: deferredReceipt else: "")
        if isReceiptCap:
          deferredReceipt = ""
          emitFatPromptEvent clearPendingHintEvent()
        if harnessNote.len > 0 and not flailAbort:
          commitTranscriptBytes(formatItem(agentPromptItem(harnessNote)), true)
        var toolMsg = %*{"role": "tool", "tool_call_id": id, "content": r}
        # Harness notes ride on top of the result, in the slot the loop
        # detector's warning already uses; the sandbox note sits outermost
        # so it introduces the re-run's output rather than trailing it.
        if harnessNote.len > 0:
          toolMsg["content"] = %(harnessNote & "\n\n" & r)
          # The note field the resumed replay reads back to paint the same
          # `»` item below the tool banner.
          toolMsg["harnessNote"] = %harnessNote
        if sandboxNote.len > 0:
          toolMsg["content"] =
            %(sandboxNote & "\n\n" & toolMsg["content"].getStr(""))
          toolMsg["sandboxNote"] = %sandboxNote
        messages.add toolMsg
        if flailAbort:
          # Pair any remaining tool_calls in this batch too: the
          # assistant message carries them all and an unpaired id breaks
          # strict providers on the next request.
          for j in i + 1 ..< toolCalls.len:
            messages.add %*{"role": "tool",
              "tool_call_id": toolCalls[j]{"id"}.getStr,
              "content": flailAbortNote, "agentSent": true}
          break
        if hasQueuedAutosend():
          # Let the current assistant tool batch finish so the tool-call
          # pairing stays faithful to what the model requested, then return
          # before the model-initiated follow-up call. The interactive loop
          # drains the queued user text and starts the next user turn.
          queuedUser = true
        if not queuedUser and detachYieldHook != nil and detachYieldHook():
          # Graceful detach: the step just committed its tool results, so
          # yield here; the drain hands off with continueTurn = true.
          queuedUser = true
        if act.kind == akDMail:
          # Model-initiated context pruning: pair the tool_call, then
          # truncate the conversation to just before the assistant message
          # carrying the requested `[checkpoint N]` marker and append the
          # dmail as a user message. Everything after the marker
          # (including the assistant message that requested this dmail
          # and the tool result just paired) is discarded; the filesystem
          # is NOT reverted. An invalid checkpoint keeps the conversation
          # untouched and reports back in the tool result instead.
          let cp = try: parseInt(act.path) except CatchableError: -1
          let ok = dmailEnabled and cp >= 0 and
                   revertHistory(messages, cp)
          if ok:
            messages.add %*{"role": "user", "content":
              "[dmail from your future self] " & act.body}
            saveSessionReported(session, messages)
            dmailRevert = true
            let dmailNotice = hintLnS(
              "· dmail to checkpoint " & $cp & " (" &
                humanTokens(session.lastPromptTokens) & " prompt tokens folded)")
            termengine.noteNonMessageTail(dmailNotice, messages.len)
            commitTranscriptBytes(dmailNotice, true)
            break
          else:
            messages.add %*{"role": "tool", "tool_call_id": id,
              "content": "ERROR: checkpoint " & act.path &
                " not found. Checkpoints are the `[checkpoint N]` markers " &
                "on your assistant messages; pick one of those."}
            continue
        if act.kind == akClear:
          # Rebuild in-session: archive the pre-clear segment (keeping the
          # same `.3log` file, session identity, name, and cumulative usage),
          # start a fresh system prompt + synthetic user message, and continue
          # the loop so the model processes the prompt.
          let freshMsg = act.body
          rememberSpliceSources(session, messages)
          archiveAndClearContext(session, messages, DefaultSystemPrompt,
                                 hideDivider = true)
          messages.add %*{"role": "user", "content": freshMsg}
          refreshSystemPrompt(messages, p, session.promptState)
          flailDet = FlailDetector()  # fresh conversation, fresh ladder
          emitFatPromptEvent clearPendingHintEvent()
          emitFatPromptEvent clearBarEvent()
          # The wiped conversation's numbers are meaningless to the rebuilt
          # one: drop the resting label so a later usage-less turn end does
          # not resurrect a bar with stale context numbers.
          emitFatPromptEvent setRestingLabelEvent("")
          saveSessionReported(session, messages)
          cleared = true
          break
      # The deferred receipt was captured before the loop, but a tool can
      # skip its commit at runtime (interrupt, akClear wiping the hint). If it
      # was never spliced onto a tool item, commit it as a trailing item so
      # the turn's token usage still lands in scrollback rather than silently
      # evaporating with the bar.
      if deferredReceipt.len > 0:
        commitPendingReceiptAfterStream(flushWithPrevious = streamedLive)
        deferredReceipt = ""
      if cleared:
        emitFatPromptEvent clearPendingHintEvent()
        continue
      if dmailRevert:
        continue
      if flailAbort:
        saveSessionReported(session, messages)
        commitTurnEndNotice(formatItem(agentPromptItem(flailAbortNote)))
        endTurnAfterTranscriptAppend(failed = true)
        turnEnded = true
        return false
      # Image reads this batch ride a follow-up user message: image
      # blocks in tool results are not portable across OpenAI-compat
      # providers, user-message blocks are. Capped at MaxImagesPerTurn so
      # a model that reads a gallery cannot attach it all in one turn.
      if session.readCache != nil and session.readCache.images.len > 0:
        var imgs = session.readCache.images
        session.readCache.images.setLen 0
        var extraNote = ""
        if imgs.len > MaxImagesPerTurn:
          let rest = imgs[MaxImagesPerTurn ..^ 1].mapIt(it.name)
          extraNote = &"\n[{rest.len} image read(s) not attached: " &
            rest.join(", ") & "]"
          imgs.setLen MaxImagesPerTurn
        # Screenshots announce geometry so the model can pin coordinates
        # to the raster it just got; reads stay name-only as before.
        let parts = imgs.mapIt(
          if it.screenshot:
            &"{it.name} {it.width}x{it.height} -> " &
            &"{it.deliveredWidth}x{it.deliveredHeight}"
          else: it.name)
        let label =
          if imgs.len > 0 and imgs.allIt(it.screenshot): "screenshot"
          else: "image read"
        let joined = parts.join(", ")
        messages.add imageUserMessage(
          &"attached: {joined} ({label}){extraNote}", imgs)
      saveSessionReported(session, messages)
      if rolloverDue:
        # The deferred handoff: tool pairing has settled, the fresh
        # context re-anchors before the next model call.
        rolloverDue = false
        injectRollover()
      if isInterrupted():
        onTurnInterrupted()
        # Same contract as the callModel interrupt paths above:
        # onTurnInterrupted already stopped the spinner/bar-tick and
        # repainted the editor via the transcript commit; the deferred
        # endTurn would erase that repaint and park the caret at col 0.
        turnEnded = true
        return true
      if queuedUser:
        # The queue takes over from here; record that this was a mid-loop
        # yield (tool results unanswered) so the drain that runs the queued
        # items can send the model back in afterwards. The ids keep that
        # decision honest: a deferred command may append a user message on
        # top of the results (`:sandbox allow ...`), and only a rewrite of
        # the history may cancel the follow-up.
        turnYieldedToQueue = true
        turnYieldedToolIds.setLen 0
        for tc in toolCalls:
          turnYieldedToolIds.add tc{"id"}.getStr
        endTurn(repaintPrompt = false)
        turnEnded = true
        return
      debugOut "runTurns: loop continue"
      continue
    let queuedBeforeFinalRender = hasQueuedAutosend()
    # Streamed prose is already in scrollback; committing it again would
    # duplicate it, so the commit only tops the stream up with the receipt.
    # A reply whose visible text is empty (marker-only, kimi dmail tag)
    # painted nothing at all, so it must still go through the assistant-item
    # commit: streaming used to skip it, leaving a bare receipt floating in
    # scrollback and no empty-reply notice.
    let displayEmpty = cutVisibleContent(content).strip.len == 0
    discard stopBarTick()
    stopSpinner(clearLiveFooter = false)
    # The editor keeps whatever draft the user is typing through the final
    # commit even when the queue will drain next: the queued items live in
    # the event queue now, not in the editor, so there is nothing to tear
    # down here. The drain's own transition consumes the chrome.
    if streamedLive and not displayEmpty:
      commitPendingReceiptAfterStream(restoreEditor = true)
    else:
      if not queuedBeforeFinalRender and not streamedLive:
        stopTurnInputForFinalRender()
      commitAssistantItem(
        content,
        restoreEditor = true)
    if queuedBeforeFinalRender or hasQueuedAutosend():
      stopTurnInputForFinalRender()
      turnEnded = true
      return false
    # Harness-mode end-call boundary — the one in-turn hook. The turn's
    # final model call completed, the reply is committed, nothing is
    # queued, and the harness is about to hand the prompt back. A mode
    # file that first appears here (written mid-turn by the agent or
    # another process) is a detection: the hint fires and the kickoff
    # turn starts at once, because this turn was not goal work. A mode
    # already announced goes to the check: a fresh-context side-call
    # verifier (same model, own message list, no tools) judges the mode's
    # text against harness-built evidence from this turn plus the
    # session change log. FEEDBACK sends the agent back in
    # with the verifier's words; SATISFIED retires the mode (renaming
    # its file, or - goal mode - leaving the ✓ step as the record) and
    # idles normally. Interrupt is the user's stop lever: it ends the
    # mode itself - the same retirement a bare `:verb!` takes - so the
    # loop cannot keep executing after the user said stop.
    # Activation keys off the session's project dir (a file mode's
    # trigger file) and the session's own conversation (a transcript
    # mode), never the process cwd. Embedders (library, ACP) run
    # sessions against their own cwd while the process may sit
    # anywhere — a test harness parked in a repo that happens to carry
    # another project's mode file must not arm a mode for every session
    # it runs, and the end-of-turn verifier call it would fire is a real
    # API call.
    let mode =
      if inWorkerThread(): ModeDesc()
      else: activeMode(session.cwd, messages, session.goalSteps)
    if not noMode(mode):
      if isInterrupted():
        onTurnInterrupted()
        saveSessionReported(session, messages)
        turnEnded = true
        return true
      if mode.name == "cybernetic":
        case handleCyberTurnBoundary(p, messages, session, flailDet)
        of cbaContinue: continue
        of cbaInterrupt:
          turnEnded = true
          return true
        of cbaDone:
          if streamedLive: stopTurnInputForFinalRender()
          endTurnAfterTranscriptAppend()
          turnEnded = true
          break
      if mode.name == "burst" and burstBoundaryHook != nil:
        case burstBoundaryHook(p, messages, session, flailDet)
        of cbaContinue: continue
        of cbaInterrupt:
          turnEnded = true
          return true
        of cbaDone:
          if streamedLive: stopTurnInputForFinalRender()
          endTurnAfterTranscriptAppend()
          turnEnded = true
          break
      if not session.goalNotified:
        # The goal's work is owed: the mode appeared mid-session (a file
        # written during the turn), or the last verdict step reported
        # back and the turn it started never finished. Bind the discipline
        # baselines and send the kickoff - the same immediate start a
        # startup detection and a `:verb` arm take; the flag-led item is
        # the whole announcement, and the check first runs at the end of
        # the kickoff turn. A stanza that already reached the model in an
        # earlier run is not fed twice: the boundary goes straight to the
        # check.
        if not modeKickoffIn(messages):
          session.goalNotified = true
          # A second live mode while one mode runs is a refused arming:
          # say so once, right above the kickoff item.
          let other = conflictingMode(mode, session.cwd, messages,
                                      session.goalSteps)
          if not noMode(other):
            commitHarnessNotice(
              receiptBytes(modeConflictLabel(mode, other)), messages)
          let detectedText = readModeText(mode, session.cwd, messages)
          session.modeSnapshot = detectedText
          if session.readCache == nil: session.readCache = newReadCache()
          session.changeCountStart = session.readCache.changes.len
          # A fresh arming takes a fresh manifest baseline, so work before
          # this goal never feeds this goal's checks. The arm runs on its
          # own niced thread behind an ephemeral status line, so a big
          # tree cannot freeze the turn loop: Ctrl-C/ESC cancel the arm
          # and end the turn, ahead of anything else in flight.
          let armOutcome = armSnapshotInteractive(session.readCache,
                                                  session.cwd, messages)
          case armOutcome
          of soCancelled:
            onTurnInterrupted()
            turnEnded = true
            return true
          of soTooManyFiles, soTooManyBytes:
            # Stripped, not silent: goal mode runs on the executor-
            # observed change log alone, and the user knows why.
            let why = if armOutcome == soTooManyFiles:
                        "tree has too many files to snapshot"
                      else:
                        "tree is too large to snapshot"
            commitHarnessNotice(
              receiptBytes(mode.name & ": " & why &
                ", tracking tool-writes only"), messages)
          of soArmed: discard
          let kickoff = mode.kickoffMessage(detectedText)
          messages.add kickoff
          saveSessionReported(session, messages)
          commitTranscriptBytes(
            formatItem(agentPromptItem(
              kickoffDisplayText(kickoff{"content"}.getStr),
              agentPromptMarker(kickoff))), true)
          debugOut "runTurns: " & mode.fileName & " detected, kickoff"
          continue
        debugOut "runTurns: " & mode.fileName & " kickoff already sent"
      # Verifier steps land in scrollback as they happen: same commit
      # path as the receipts around them, an item rendered like a reply
      # that speaks its verdict in color, icon first, through and
      # through. Each step is also recorded on the session, anchored to
      # the messages it judged: the next save persists it as a
      # `goal_check` record so `3code -r` replays the verify instead of
      # dropping it with the rest of the display-only rows. The session
      # is a var parameter (not capturable), so the hook captures a
      # pointer to just the seq; `msgs` re-reads the live length at
      # fire time.
      let stepsOut = addr session.goalSteps
      let owedOut = addr session.goalNotified
      let msgs = messages
      goalStepHook = proc (step: GoalStep) =
        stepLandsInScrollback(stepsOut[], owedOut[], step, msgs.len)
        let stepBytes = goalStepBytes(step)
        termengine.noteNonMessageTail(stepBytes, journalAnchorMessagesLen)
        commitTranscriptBytes(stepBytes, true)
      defer: goalStepHook = nil
      let modeText = readModeText(mode, session.cwd, messages)
      # Duty 1, structure guard: a plan that lost its format mid-run
      # gets a mechanical restore-continuation and no side call (there
      # is no task list to judge). The mode stays latched.
      let guard = mode.structureGuard(modeText)
      if guard.len > 0:
        session.modeSnapshot = modeText
        commitHarnessNotice(
          receiptBytes(mode.name & " check: plan structure lost"), messages)
        messages.add harnessNote(guard)
        saveSessionReported(session, messages)
        commitTranscriptBytes(formatItem(agentPromptItem(guard)), true)
        debugOut "runTurns: " & mode.name & " structure lost, continuing"
        continue
      # The turn's work is done; the verifier side call runs and its
      # reply is the whole display: a verdict icon row in scrollback,
      # nothing before or after it. An empty reply - no verdict line and
      # no prose - gets the empty-assistant-reply treatment: the same
      # capped backoff and the same call again, with a transient magenta
      # notice that un-commits when the next attempt starts. Nothing from
      # a retry attempt reaches the .3log; the step that persists is the
      # verdict that ends the loop.
      var goalEvidence = buildGoalEvidence(messages)
      if mode.transcript and messages.len > 0 and messages[^1]{"role"}.getStr == "assistant":
        let report = messages[^1]{"content"}.getStr.strip
        if report.len > 0:
          goalEvidence.add "\n\nAgent's final report (unverified, for identifying " &
            "missing prerequisites only):\n" & utf8ByteCutEnd(report, 2000)
      var check = runGoalCheck(p, mode, modeText, goalEvidence,
                               session.modeSnapshot, session.readCache)
      var verifierRetries = 0
      while true:
        # The check's tokens are real spend on the session's account:
        # ledger them and add them onto the token bar's total — the bar
        # must never end up holding the check's numbers in place of the
        # turn's.
        accountSideCallUsage(session, messages, check.usage,
                             contextWindowFor(p))
        if isInterrupted():
          onTurnInterrupted()
          saveSessionReported(session, messages)
          turnEnded = true
          return true
        if not check.emptyReply: break
        if verifierRetries >= MaxEmptyRetries:
          # The verifier never answered. The goal stays armed, and the
          # turn is left owed so a reopen picks the work back up.
          session.goalNotified = false
          commitHarnessNotice(
            errLnS("no verdict line in the reply - giving up after " &
              $MaxEmptyRetries & " retries"), messages)
          break
        inc verifierRetries
        commitEphemeralBytes(errLnS(
          "no verdict line in the reply, retrying..."), messages)
        incEmptyRetryLevel()
        if emptyReplyWait():
          eraseEphemeralStatus(messages)
          saveSessionReported(session, messages)
          onTurnInterrupted()
          turnEnded = true
          return true
        eraseEphemeralStatus(messages)
        debugOut &"runTurns: " & mode.name & " empty verdict retry " &
          $verifierRetries & "/" & $MaxEmptyRetries
        check = runGoalCheck(p, mode, modeText, goalEvidence,
                             session.modeSnapshot, session.readCache)
      # Duty 2, update discipline: work happened (content-aware: the
      # session change log grew) but the mode file is byte-identical to
      # its turn-start snapshot -> the mechanical note. It rides with a
      # verifier FEEDBACK or, when the check could not produce one,
      # sends the agent back on its own.
      let note = mode.updateNote(
        turnDidWork(messages, session.readCache, session.changeCountStart),
        session.modeSnapshot, modeText)
      session.modeSnapshot = modeText
      if session.readCache != nil:
        session.changeCountStart = session.readCache.changes.len
      template sendBack(content: string; why: string) =
        # The continuation speaks only through its item; no receipt
        # announces it - the next turn starting IS the announcement.
        let cont = mode.feedbackMessage(modeText, content)
        messages.add cont
        saveSessionReported(session, messages)
        commitTranscriptBytes(
          formatItem(agentPromptItem(content, agentPromptMarker(cont))), true)
        debugOut "runTurns: " & why
      if not check.ok:
        # Verifier call failed (network, provider): the red ✗ verdict
        # row says so - one step, no receipt around it - and the retry
        # happens at the next boundary. The mode file is untouched, so
        # the mode is still on; the discipline note still sends the
        # agent back.
        debugOut mode.name & " check failed: " & check.err
        # First line only: an ApiError msg can span lines, a step is one.
        let why = check.err.strip.splitLines[0]
        emitGoalStep(
          (if why.len > 0: mode.name & " check unavailable (" & why & ")"
           else: mode.name & " check unavailable") & ", retrying next turn")
        if note.len > 0:
          sendBack(note, mode.name & " update discipline (check unavailable)")
          continue
      elif check.verdict.kind == gvkSatisfied:
        # A transcript mode retires through the very step the hook just
        # recorded (the ✓ row IS the retirement record); a file mode
        # renames its trigger file out of the way.
        if completeMode(mode, session.cwd):
          session.goalNotified = false
          session.modeSnapshot = ""
          session.changeCountStart = 0
          # The green ✓ verdict row is the whole display; the rename it
          # reports (file modes) is on disk.
        else:
          commitHarnessNotice(
            errLnS(mode.name & " satisfied but " & mode.fileName &
              " could not be renamed to " & mode.confirmedName), messages)
      elif check.verdict.kind == gvkBlocked:
        # The recorded step retires the transcript goal, including on resume.
        session.goalNotified = false
        session.modeSnapshot = ""
        session.changeCountStart = 0
      elif check.verdict.kind == gvkFeedback:
        var fb = check.verdict.feedback
        if note.len > 0: fb.add "\n\nAlso: " & note
        sendBack(fb, mode.name & " check feedback, continuing")
        continue
      else:
        # No verdict line but the verifier said something: the side call
        # painted its red ✗ step, so nothing further belongs in
        # scrollback. An empty reply was handled above (retried, then a
        # final notice when the retries ran out).
        if note.len > 0:
          sendBack(note, mode.name & " update discipline (no verdict)")
          continue
      # The fall-through verdicts (satisfied, a failed or verdict-less
      # check without a discipline note) append no message, so nothing
      # below would save; checkpoint here so the step the hook just
      # recorded - the ✓ row above all - reaches the .3log before the
      # session idles or quits. The `continue` branches save inside
      # `sendBack`.
      saveSessionReported(session, messages)
    else:
      session.goalNotified = false
      session.modeSnapshot = ""
      session.changeCountStart = 0
    if streamedLive:
      stopTurnInputForFinalRender()
    endTurnAfterTranscriptAppend()
    turnEnded = true
    break
  result = false

proc runTurnsInteractive*(p: Profile, messages: var JsonNode,
    session: var Session; pendingMessage = false): bool =
  ## Returns true if the turn was interrupted by the user. See `runTurns`.
  # The catalog gates ad-hoc picks (`-m`, `:model`, `:provider` all check
  # `gateExperimental` themselves before anything is set). A profile that
  # is still the config's `[settings] current` - or a directory-sticky
  # current - is the user's explicit word and runs ungated; refusing it
  # would make a hand-edited config unusable without a flag.
  if not gateExperimental(p) and p.name != activeCurrent:
    explainExperimentalGate(p)
    # The controller already ran `emitUserSubmit`, which parks the input
    # thread (`inputIdleLinePending`) until the turn starts. A normal turn
    # unparks via `beginTurn`; this bail-out never reaches it, so unpark
    # here or the editor wedges until kill -9. Same idiom as the
    # `no provider configured` bail-out in the REPL loop.
    releaseIdleSubmittedInput()
    return false
  if privateMode and not privateAllowed(p):
    stdout.styledWriteLine fgMagenta, privateGateText(p), resetStyle
    emitTestFrameEvent()
    releaseIdleSubmittedInput()
    return false
  try:
    result = runTurns(p, messages, session, pendingMessage)
    when defined(macosx):
      debugOut "runTurnsInteractive: runTurns returned interrupted=" & $result
    return result
  except SessionSaveError as e:
    # A checkpoint save could not commit: the previous transcript on disk
    # is intact, the turn's result lives on in memory, and the next save
    # will retry. Report it and keep the session usable instead of letting
    # the generic net below call an uncommitted turn an internal error.
    stderr.writeLine "3code: " & e.msg
    return false
  except ApiError as e:
    saveSessionReported(session, messages)
    if isInterruptedMsg(e.msg):
      # Safety net: `callModel`'s interrupt raises are normally caught inside
      # `runTurns` so `onTurnInterrupted` lands before the deferred
      # `endTurn` and its callers set `turnEnded = true` to skip that
      # `endTurn`. If an interrupt ApiError nonetheless escapes `runTurns`,
      # the deferred `endTurn` already ran with the flag still set
      # (`repaintPrompt = false`), so `onTurnInterrupted` owns the prompt
      # repaint here.
      onTurnInterrupted()
      return true
    # Safety net for ApiErrors that escape `runTurns` other than from the
    # callModel retry-exhaustion path (which is handled inside the loop
    # and never reaches here). By the time we get here, `runTurns`'s
    # deferred `endTurn` has already repainted the prompt; writing the
    # error to stdout would walk past the prompt and strand the caret on
    # the error line, so route through stderr (the existing channel for
    # transient post-prompt feedback) instead.
    stderr.writeLine e.msg
    return false
  except IOError as e:
    # stdout (or another fd we write to) became unwritable mid-turn:
    # closed pipe, ssh disconnect, terminal hang-up, broken tty. The
    # runTurns deferred `finishTurn` has already repainted the prompt
    # (or tried to — if stdout is gone, the editor is gone with it),
    # and the session was already saved at the end of the last tool
    # batch / assistant commit, so we don't re-save here (a second
    # saveDraft-style write can race with a stale .tmp left behind by
    # the previous saveSession and surface its own IOError). Surface
    # the error on stderr (the only fd we can trust at this point)
    # and return so the REPL loop decides whether to keep going.
    # Without this catch the unhandled IOError propagates all the way
    # out and the process dies silently, which is the user-visible
    # "3code just exits during a turn" bug.
    stderr.writeLine "3code: output stream broken (" & e.msg &
      "); turn ended, session saved. If you ran 3code from a pipe " &
      "or a now-closed terminal, reattach before sending more prompts."
    return false
  except OSError as e:
    # The working directory was removed out from under us (e.g. the
    # user `rm -rf`'d it in another shell). There is nothing useful
    # to keep doing, so save what we have and exit cleanly. `quit`
    # runs the registered exit procs, which restore terminal state.
    try: saveSessionReported(session, messages) except CatchableError: discard
    commitTranscriptBytes(errLnS("working directory gone: " & e.msg), true)
    quit()
  except CatchableError:
    # Last-resort safety net: anything else that escapes `runTurns`
    # (JsonError, ValueError, KeyError, IOError subtypes, library
    # defects wrapped as CatchableError, etc.). The session was saved
    # on the last tool-batch / assistant-commit boundary inside
    # runTurns, so we don't re-save here either. In debug builds we
    # re-raise so the developer sees the full stack via Nim's
    # unhandled-exception printer. In release builds we render a
    # one-line notice plus the stack trace to stderr, save the session,
    # and report the turn as failed instead of ending the program: a
    # crash raised while committing a tool result (odd bytes in child
    # output, a broken viewport paint) must not take 3code down with
    # it. The next REPL iteration repaints the prompt; the partial
    # batch's unpaired tool_call ids are repaired by the session loader
    # on the next save/resume. Debug builds still re-raise so the
    # developer sees the full stack via Nim's unhandled-exception
    # printer.
    when defined(release):
      let e = getCurrentException()
      let trace = e.getStackTrace()
      try: saveSessionReported(session, messages) except CatchableError: discard
      stderr.writeLine "3code: internal error during turn: " & e.msg
      if trace.len > 0:
        stderr.writeLine trace
      stderr.writeLine "3code: turn failed, session saved at " &
        session.savePath & ". Please open an issue with the lines above."
      return false
    else:
      raise
