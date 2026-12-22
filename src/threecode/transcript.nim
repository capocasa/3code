## High-level transcript items for append-only terminal history.
##
## Controllers construct these semantic items and append them through the
## fat-prompt runtime. Formatters in display/tool modules can still build item
## bodies, but this module owns item markers, trimming, and item separators.

import std/[json, strutils, tables]

import actions, display, fatprompt, goal, cyber, burst, session, types, util, images
import engine as termengine

export isEmptyReplyMsg

type
  TranscriptKind* = enum
    tiUserPrompt,
    tiAgentPrompt,
    tiReasoning,
    tiAssistant,
    tiTool

  TranscriptItem* = object
    kind*: TranscriptKind
    marker*: string
    body*: string
    attachSeparator*: bool

proc trimTranscriptTail*(bytes: var string) =
  while bytes.len > 0 and bytes[^1] in {'\r', '\n'}:
    bytes.setLen(bytes.len - 1)

proc normalizeLines(body: string): seq[string] =
  let text = body.strip(chars = {'\r', '\n'})
  if text.len == 0:
    return @[]
  text.replace("\r\n", "\n").replace("\r", "\n").splitLines

proc finishItem(bytes: var string; attachSeparator: bool) =
  ## Trim trailing whitespace before the write (append-only-safe). The
  ## inter-item separator is owned by `appendTranscript`; items carry no
  ## trailing separator. (`attachSeparator` is retained on the item type for
  ## construction-call compatibility but no longer appends anything.)
  bytes.trimTranscriptTail()

proc plainCommandBodyBytes*(body: string): string =
  ## Format captured command output as a flush-left transcript body: each
  ## line on its own row, no title marker, no indent, ANSI styling preserved.
  ## Command bodies already emit flush-left, so this is normalization only
  ## (collapse \r\n/\r to \r\n, trim the trailing separator owned by
  ## `appendTranscript`).
  for line in normalizeLines(body):
    result.add line & "\r\n"
  result.finishItem(true)

proc userPromptItem*(line: string): TranscriptItem =
  TranscriptItem(kind: tiUserPrompt, marker: "❯", body: line,
                 attachSeparator: false)

const
  AgentPromptMarker* = "»"   ## the default harness-autosend marker
  GoalPromptMarker* = "⚑"    ## goal-mode autosends: the flag leads
  CyberPromptMarker* = "◈"   ## cybernetic-mode autosends: the diamond leads
  BurstPromptMarker* = "⚡"   ## burst-mode autosends: lightning leads

proc agentPromptItem*(line: string; marker = AgentPromptMarker): TranscriptItem =
  TranscriptItem(kind: tiAgentPrompt, marker: marker, body: line,
                 attachSeparator: false)

proc agentPromptMarker*(m: JsonNode): string =
  ## The marker a harness-autosent message replays under: `⚡` for burst mode,
  ## `◈` for cybernetic mode, `⚑` for goal mode, `»` for other autosends.
  if m != nil and m.kind == JObject:
    if m{"burstSent"}.getBool(false): return BurstPromptMarker
    if m{"cyberSent"}.getBool(false): return CyberPromptMarker
    if m{"goalSent"}.getBool(false) or
        (m{"agentSent"}.getBool(false) and
         m{"content"}.getStr("").startsWith("Goal armed:")):
      return GoalPromptMarker
  AgentPromptMarker

proc reasoningItem*(content: string): TranscriptItem =
  ## The model's reasoning ("thinking") block: a first-class scrollback item
  ## emitted immediately before the assistant item it led to, plain text in
  ## the muted tier under `ReasoningIcon` (`renderReasoningBytes`).
  TranscriptItem(kind: tiReasoning, marker: ReasoningIcon, body: content,
                 attachSeparator: true)

proc assistantItem*(content: string): TranscriptItem =
  TranscriptItem(kind: tiAssistant, marker: "●", body: content,
                 attachSeparator: true)

proc sandboxNoteItem*(note: string): TranscriptItem =
  ## A harness note about the sandbox under the sandbox icon: the same
  ## `tiAgentPrompt` shape the loop detector's `»` note takes, so it is a
  ## normal transcript item (separators, replay and rebreak included).
  agentPromptItem(note, util.SandboxChangeIcon)

proc agentPromptItemFor*(m: JsonNode; c: string): TranscriptItem =
  ## The scrollback item for a harness-autosent message with body `c`:
  ## the marker by marking, and a kickoff's body stripped to its display form
  ## (live and replay alike).
  let body =
    if m != nil and m.kind == JObject and m{"burstSent"}.getBool(false):
      burstDisplayText(c)
    elif m != nil and m.kind == JObject and m{"cyberSent"}.getBool(false):
      cyberDisplayText(c)
    elif c.startsWith("Goal armed:"):
      kickoffDisplayText(c)
    else:
      c
  agentPromptItem(body, agentPromptMarker(m))

proc toolItem*(act: Action; res: string; code, idx: int; diff = "";
               elapsedS = -1; expanded = false): TranscriptItem =
  TranscriptItem(kind: tiTool,
                 body: toolTranscriptBytes(act, res, code, idx, diff, elapsedS,
                                           expanded = expanded),
                 attachSeparator: true)

proc followedToolItem*(act: Action; code, idx: int; output: string;
                       elapsedS = -1): TranscriptItem =
  ## Fold for a call whose output streamed live into scrollback (`:show N`
  ## follow): the body already lives there in order, so this item pins only
  ## the banner (exit/elapsed verdict) and the full-output dump link.
  TranscriptItem(kind: tiTool,
                 body: toolBannerBytes(bannerFor(act), act.kind, code,
                                       elapsedS) &
                       dumpLinkRowBytes(idx, output),
                 attachSeparator: true)

proc emptyAssistantBytes*(attachReceipt: bool; receipt = ""): string =
  ## The shared empty-reply rendering. Live (`commitAssistantItem`) and
  ## replay (`formatItem`) both render through this, and the saved-session
  ## marker text is the same constant (`EmptyReplyMsg`), so the three
  ## surfaces can't drift apart.
  result.add GreyFg & EmptyReplyMsg & Reset
  if attachReceipt and receipt.len > 0:
    result.add "\r\n"
    result.add receipt

proc formatItem*(item: TranscriptItem): string =
  case item.kind
  of tiUserPrompt:
    result = formatUserPromptItem(item.body)
  of tiAgentPrompt:
    result = formatAgentPromptItem(item.body, item.marker)
  of tiReasoning:
    result = renderReasoningBytes(item.body)
  of tiAssistant:
    if item.body.strip.len == 0:
      result = emptyAssistantBytes(false)
    else:
      result = renderAssistantContentBytes(item.body)
  of tiTool:
    result = item.body
  result.finishItem(item.attachSeparator)

proc attachReceipt*(bytes: var string; receipt: string; attachSeparator: bool) =
  ## Splice a token receipt row flush below an item body (a single `\r\n`
  ## joins them, no blank between). The inter-item separator after the whole
  ## item is owned by `appendTranscript`, so nothing trailing is appended here.
  if receipt.len == 0:
    return
  bytes.trimTranscriptTail()
  bytes.add "\r\n"
  bytes.add receipt

proc appendItem*(item: TranscriptItem; restoreEditor = true;
                 beforeRepaint: proc() = nil; reserveFooter = true;
                 receipt = "") =
  var bytes = formatItem(item)
  if receipt.len > 0:
    bytes.attachReceipt(receipt, item.attachSeparator)
  commitTranscriptBytes(
    bytes,
    restoreEditor,
    beforeRepaint,
    reserveFooter = reserveFooter)

proc btwQuestionBytes*(question: string): string =
  ## The `?` question item: the same formatter the live `:btw` echo used,
  ## so replay renders the aside's question identically.
  if question.strip.len == 0: return ""
  formatItem(agentPromptItem(question, BtwQuestionIcon))

proc clearDividerBytes*(): string =
  ## The scrollback item for an in-session context clear, matching live `:clear`.
  plainCommandBodyBytes(ClearDividerLine & "\n")

proc reasoningReplayBytes(m: JsonNode): string =
  ## The reasoning item an assistant message replays as, or "" when there is
  ## nothing to show: gated on `show_reasoning` at REPLAY time, which is what
  ## makes the setting take effect on the next session (past reasoning becomes
  ## visible on resume, never retroactively on a live screen). The body is the
  ## raw `reasoning_content` the session log round-trips, so the rows match the
  ## live reasoning stream byte-for-byte.
  if not showReasoningEnabled: return ""
  let r = m{"reasoning_content"}.getStr("")
  if r.strip.len == 0: return ""
  formatItem(reasoningItem(r))

proc replayOneSegment(messages: JsonNode, toolLog: seq[ToolRecord],
                      window: int, family: string,
                      goalSteps: seq[GoalStepRecord],
                      btwAsides: seq[BtwAsideRecord],
                      suppressLastReceipt: bool,
                      emitItem: proc (bytes: string)): Usage =
  if messages == nil or messages.kind != JArray or messages.len == 0: return
  # Start at the first non-system message: the `case` below discards the
  # system message anyway, but skipping it keeps the leading separator clean.
  var start = 0
  while start < messages.len and messages[start]{"role"}.getStr == "system":
    inc start
  if start >= messages.len and goalSteps.len == 0 and btwAsides.len == 0: return
  var lastAssistant = -1
  if suppressLastReceipt:
    for i in countdown(messages.len - 1, start):
      if messages[i]{"role"}.getStr == "assistant":
        lastAssistant = i
        break
  # Every replayed item gets the same one-blank leading separator a live
  # commit writes (`writeTranscriptItem` always prepends "\r\n"): the first
  # item included, so a resumed screen shows the same hint/blank/echo shape
  # a fresh session does instead of starting flush under the "● resumed"
  # banner.
  # Harness-noted calls executed, so they replay as their tool banner PLUS
  # the `»` note item (`harnessNote` field, keyed by tool_call_id).
  # Note-only pairings (an abort batch's unexecuted remainder,
  # `agentSent`) replay as the `»` item alone, never a tool banner. Both
  # kinds share the consecutive-duplicate collapse: an abort batch pairs
  # the same note onto every remaining call, exactly like the single live
  # commit.
  var agentNotes = initTable[string, string]()
  # The harness note item (`») a call painted (`harnessNote`), and the
  # sandbox note item (`▤`) a grant's re-execution painted (`sandboxNote`),
  # both keyed by tool_call_id: a sandbox note introduces the call's output,
  # a harness note sits under its banner.
  var noteByCall = initTable[string, string]()
  var sandboxNotes = initTable[string, string]()
  for m in messages:
    if m.kind != JObject or m{"role"}.getStr != "tool": continue
    if m{"agentSent"}.getBool(false):
      agentNotes[m{"tool_call_id"}.getStr] = m{"content"}.getStr("")
    let fn = m{"harnessNote"}.getStr(m{"flailNote"}.getStr(""))
    if fn.len > 0:
      noteByCall[m{"tool_call_id"}.getStr] = fn
    let sn = m{"sandboxNote"}.getStr("")
    if sn.len > 0:
      sandboxNotes[m{"tool_call_id"}.getStr] = sn
  # Verifier steps replay at their anchored position through the same
  # formatter the live commit used, so a resumed scrollback keeps the
  # verdict rows (the goal verify) the session painted: after the turn's
  # final reply, before the harness continuation that may follow.
  var markIdx = 0
  template goalChecksAfter(n: int) =
    while markIdx < goalSteps.len and goalSteps[markIdx].after <= n:
      var bytes = goalStepBytes(goalSteps[markIdx].step)
      inc markIdx
      if bytes.len == 0: continue
      bytes.trimTranscriptTail()
      emitItem(bytes)
  var btwIdx = 0
  template btwAfter(n: int) =
    while btwIdx < btwAsides.len and btwAsides[btwIdx].after <= n:
      let a = btwAsides[btwIdx]
      inc btwIdx
      var bytes =
        if a.isQuestion: btwQuestionBytes(a.text)
        else:
          var b = btwAnswerBytes(a.text)
          b.attachReceipt(receiptBytes(tokenLineLabel(a.usage, window)), true)
          b
      if bytes.len == 0: continue
      bytes.trimTranscriptTail()
      emitItem(bytes)
  var lastAgentNote = ""
  var toolIdx = 0
  for i in start ..< messages.len:
    btwAfter(i)
    goalChecksAfter(i)
    let m = messages[i]
    case m{"role"}.getStr
    of "user":
      let raw = m{"content"}
      # Image-bearing user messages: a user @attach echoes with the same
      # image mark the live path painted (array content has
      # no string to getStr); the harness-made follow-ups that ride image
      # reads and screenshots (`attached: ... (image read)` /
      # `(screenshot)`) rendered nothing live — their tool rows already
      # carry the `· read img` / `· shot` banners — so they stay invisible
      # here too. Replay/live parity is the contract.
      if raw != nil and raw.kind == JArray:
        let text = userTextBlocks(raw).strip
        if text.startsWith("attached: ") and
            ("(image read)" in text or "(screenshot)" in text):
          continue
        let c = stripPreamble(text).strip & " " & ImageAttachMark
        let bytes = formatItem(userPromptItem(c))
        emitItem(bytes)
        continue
      # The one-time computer-use activation note entered the conversation
      # silently live (the :computer response covered the terminal); replay
      # keeps it invisible for parity with the live path.
      if m{"content"}.getStr("").startsWith("[computer use on]"):
        continue
      let c = stripPreamble(m{"content"}.getStr("")).strip
      if c.len == 0: continue
      # A harness-autosent continuation renders as the agent-prompt
      # item the live path committed (`⚑` for goal autosends and every
      # kickoff, `»` otherwise - goal text alone for a kickoff), never
      # as a user `❯` echo.
      let item =
        if m{"agentSent"}.getBool(false):
          agentPromptItemFor(m, c)
        else: userPromptItem(c)
      # No length truncation: the live path echoes the full submitted line
      # (wrapped at terminal width by `formatUserPromptItem`), so the replay
      # must too.
      emitItem(formatItem(item))
    of "assistant":
      var c = m{"content"}.getStr("").strip
      # Sessions saved by `renderSession` persist a tool-less empty reply as
      # the marker text (`EmptyReplyMsg`); rendering that as prose would show
      # a white "empty reply" line with a `●` bullet instead of the grey
      # fallback the live path paints. Map the marker back to empty so the
      # `tiAssistant` fallback below renders it identically to live.
      if isEmptyReplyMsg(c): c = ""
      let u = usageFromJson(m{"usage"})
      # The live receipt carries the turn timer; it round-trips through
      # the .3log `tokens` record, so replay can render it identically.
      let elapsed = m{"usage"}{"elapsed"}.getInt(-1)
      let isLast = i == lastAssistant
      let hasTools =
        block:
          let tcs = m{"tool_calls"}
          tcs != nil and tcs.kind == JArray and tcs.len > 0
      # The turn's token receipt lands under the LAST tool of the turn,
      # not under the prose (the live path defers it via `deferredReceipt`
      # so it never renders between the answer and the tools it documents).
      # A turn without tools keeps the receipt under the prose.
      let receiptCap = not isLast and u.totalTokens > 0 and not hasTools
      # An empty reply paired with tool calls renders nothing live (the
      # empty-reply fallback is only for tool-less replies), so the replay
      # skips the assistant item entirely in that shape. Same for an empty
      # turn the steer autosend recovered: live commits only the `»` steer
      # item below (no grey fallback, no receipt, no reason line), and the
      # steer user message always directly follows the assistant it nudges.
      let steerFollows =
        i + 1 < messages.len and
        messages[i + 1].kind == JObject and
        messages[i + 1]{"role"}.getStr == "user" and
        messages[i + 1]{"agentSent"}.getBool(false)
      # The reasoning preceded the reply live (and the `reasoning` record
      # precedes the `assistant` record in the session log), so it replays
      # as its own item ahead of the assistant item — even when the reply
      # itself renders nothing (tool-only turn).
      let rBytes = reasoningReplayBytes(m)
      if rBytes.len > 0: emitItem(rBytes)
      if c.len > 0 or (not hasTools and not steerFollows):
        var bytes = formatItem(assistantItem(c))
        if receiptCap:
          bytes.attachReceipt(receiptBytes(tokenLineLabel(u, window, elapsed)), true)
        # A tool-less empty reply persisted with the provider's explanation
        # (`finish_reason`) gets the same explanatory line the live retry
        # loop painted (`empty reply: <reason>. ...`), so a resumed session
        # shows why the turn was empty instead of the bare fallback. The
        # reason rides on the item, not the separator, so it joins flush.
        if c.len == 0:
          let fr = m{"finish_reason"}.getStr("").strip
          if fr.len > 0:
            var reason = errLnS("empty reply: " & fr)
            reason.trimTranscriptTail()
            bytes.add "\r\n" & reason
        emitItem(bytes)
      if isLast:
        result = u
      if hasTools:
        let tcs = m{"tool_calls"}
        # Dedupe scope is one batch: an abort batch pairs its note onto
        # every remaining call, but a later turn may legitimately send the
        # same note text again.
        lastAgentNote = ""
        let deferredReceipt =
          if not isLast and u.totalTokens > 0:
            receiptBytes(tokenLineLabel(u, window, elapsed))
          else: ""
        for j in 0 ..< tcs.len:
          let tc = tcs[j]
          inc toolIdx
          let agentNote = agentNotes.getOrDefault(tc{"id"}.getStr, "")
          if agentNote.len > 0:
            if agentNote != lastAgentNote:
              lastAgentNote = agentNote
              var bytes = formatItem(agentPromptItem(agentNote))
              if deferredReceipt.len > 0 and j == tcs.len - 1:
                bytes.attachReceipt(deferredReceipt, true)
              emitItem(bytes)
            continue
          var code = 0
          var output = ""
          var kind = akBash
          var plan: seq[PlanItem] = @[]
          var act: Action
          var haveAct = false
          if toolIdx <= toolLog.len:
            let rec = toolLog[toolIdx - 1]
            code = rec.code
            output = rec.output
            kind = rec.kind
            plan = rec.plan
          # Rebuild the Action from the persisted tool_call args so the
          # shared `toolItem(act, ...)` renders exactly what live rendered:
          # the banner (`bannerFor`), the write tool's body-as-diff, and the
          # patch header all derive from the Action, and the stored banner
          # alone loses the body (a replayed `w` item rendered banner-only).
          block rebuildAction:
            let fn = tc{"function"}
            if fn == nil or fn.kind != JObject: break rebuildAction
            let name = fn{"name"}.getStr("?")
            let argsStr = fn{"arguments"}.getStr("")
            let args = try: parseJson(if argsStr == "": "{}" else: argsStr)
                       except CatchableError: newJObject()
            act = toolCallToAction(family, name, args)
            haveAct = true
            kind = act.kind
            # A plan round-trip can lose its items in the persisted args
            # (empty `items` array) while toolLog kept them; the stored
            # plan wins when the rebuilt one came back empty.
            if act.kind == akPlan and act.plan.len == 0 and plan.len > 0:
              act.plan = plan
            else:
              plan = act.plan
            if toolIdx > toolLog.len:
              code = 0
              output = ""
          var bytes: string
          if haveAct:
            # A skill read renders live as the single suppressed marker, not
            # a tool transcript (`isSkillRead` in the turn loop); the replay
            # must render the same marker so a scrolled-back skill load
            # looks identical after resume.
            if isSkillRead(act):
              bytes = skillLoadedBytes(act)
              bytes.trimTranscriptTail()
            else:
              let diff =
                if act.kind == akWrite and code == 0: act.body else: ""
              var item = toolItem(act, output, code, toolIdx, diff)
              bytes = formatItem(item)
              # The deferred receipt caps the LAST tool of the turn, flush
              # below the item, exactly where the live path attached it.
              if deferredReceipt.len > 0 and j == tcs.len - 1:
                bytes.attachReceipt(deferredReceipt, true)
          else:
            # tool_call payload unreadable (malformed/legacy session): fall
            # back to the stored banner + shared per-kind renderer.
            var banner = ""
            if toolIdx <= toolLog.len: banner = toolLog[toolIdx - 1].banner
            if banner.len == 0: banner = "?"
            bytes = toolTranscriptBytes(banner, kind, output, code, toolIdx)
            bytes.trimTranscriptTail()
          # A sandbox note introduces the call it explains: live painted it
          # while the ask was answered, before the retry streamed.
          let sandboxNote = sandboxNotes.getOrDefault(tc{"id"}.getStr, "")
          if sandboxNote.len > 0:
            let noteBytes = formatItem(sandboxNoteItem(sandboxNote))
            emitItem(noteBytes)
          emitItem(bytes)
          # The harness-noted call's `»` warning rides below its tool item,
          # the same position the live commit wrote it.
          let harnessNote = noteByCall.getOrDefault(tc{"id"}.getStr, "")
          if harnessNote.len > 0 and harnessNote != lastAgentNote:
            lastAgentNote = harnessNote
            let noteBytes = formatItem(agentPromptItem(harnessNote))
            emitItem(noteBytes)
    of "tool":
      # Result already rendered alongside the assistant's tool_call via
      # toolLog; nothing to do here.
      discard
    else: discard
  btwAfter(messages.len)
  goalChecksAfter(messages.len)

proc replaySessionTail*(messages: JsonNode, toolLog: seq[ToolRecord],
                       window: int, family: string,
                       goalSteps: seq[GoalStepRecord] = @[];
                       btwAsides: seq[BtwAsideRecord] = @[];
                       live = false;
                       clearedSegments: seq[ClearedSegment] = @[]): Usage =
  ## Replay the whole conversation into scrollback so a resumed session drops
  ## the user back into the full prior context, reachable by scrolling up.
  ## Archived pre-clear segments replay first with their clear divider intact,
  ## followed by the active segment after the last clear.
  let hasActive = messages != nil and messages.kind == JArray and messages.len > 0
  if not hasActive and clearedSegments.len == 0: return
  var liveBytes = ""
  proc emitItem(bytes: string) =
    if live:
      if liveBytes.len > 0: liveBytes.add "\r\n\r\n"
      liveBytes.add bytes
    else:
      stdout.write "\n"
      stdout.write bytes & "\n"
      termengine.noteCommittedRows(bytes)
  for seg in clearedSegments:
    discard replayOneSegment(seg.messages, seg.toolLog, window, family,
                             seg.goalSteps, seg.btwAsides,
                             suppressLastReceipt = false, emitItem)
    if not seg.hideDivider:
      var divBytes = clearDividerBytes()
      divBytes.trimTranscriptTail()
      if divBytes.len > 0:
        emitItem(divBytes)
  if hasActive:
    result = replayOneSegment(messages, toolLog, window, family,
                              goalSteps, btwAsides,
                              suppressLastReceipt = true, emitItem)
  if live:
    if liveBytes.len > 0:
      commitTranscriptBytes(liveBytes, restoreEditor = true,
                            reserveFooter = true)
  else:
    stdout.flushFile

proc renderTailRows*(messages: JsonNode; toolLog: seq[ToolRecord];
                     window: int; family: string;
                     journal: seq[termengine.TailJournalRecord];
                     width, budget: int;
                     goalSteps: seq[GoalStepRecord] = @[];
                     btwAsides: seq[BtwAsideRecord] = @[];
                     clearedSegments: seq[ClearedSegment] = @[];
                     expandedToolIdx = 0): seq[string] =
  ## The rebreak window's content: the committed transcript tail re-rendered
  ## at the CURRENT terminal width (the formatters read the live width; the
  ## `width` argument is advisory), newest content last, at most `budget`
  ## rows, the topmost unit head-truncated because its head already lives in
  ## scrollback above the window. Items render through the exact replay walk
  ## above (`replaySessionTail`): replay/live parity is the contract, so a
  ## re-broken window matches what a resume would have painted. Journal
  ## records — committed scrollback the messages cannot re-render — merge in
  ## by their messages-length anchor and keep the wraps they were committed
  ## with; only their content must survive a resize. `expandedToolIdx` is
  ## the bash call the user switched open (Ctrl-O): its block renders with
  ## every line, so a rebreak repaint keeps the view the user asked for.
  let hasActive = messages != nil and messages.kind == JArray and messages.len > 0
  if (not hasActive and clearedSegments.len == 0) or budget <= 0: return
  type TailUnit = tuple[anchor: int, rows: seq[string]]
  proc itemRows(bytes: string): seq[string] =
    var rows: seq[string] = @[]
    for row in bytes.split("\r\n"):
      rows.add row
    while rows.len > 0 and rows[^1].len == 0:
      rows.setLen(rows.len - 1)
    rows
  var units: seq[TailUnit] = @[]
  template emit(anchor: int, bytes: string) =
    let rows = itemRows(bytes)
    if rows.len > 0:
      units.add (anchor, rows)
  for seg in clearedSegments:
    discard replayOneSegment(seg.messages, seg.toolLog, window, family,
                             seg.goalSteps, seg.btwAsides,
                             suppressLastReceipt = false,
                             proc (bytes: string) = emit(0, bytes))
    if not seg.hideDivider:
      var divBytes = clearDividerBytes()
      divBytes.trimTranscriptTail()
      if divBytes.len > 0:
        emit(0, divBytes)
  var start = 0
  if hasActive:
    while start < messages.len and messages[start]{"role"}.getStr == "system":
      inc start
  if not hasActive or (start >= messages.len and goalSteps.len == 0 and
      btwAsides.len == 0 and units.len == 0):
    return
  var lastAssistant = -1
  if hasActive:
    for i in countdown(messages.len - 1, start):
      if messages[i]{"role"}.getStr == "assistant":
        lastAssistant = i
        break
  var agentNotes = initTable[string, string]()
  var noteByCall = initTable[string, string]()
  var sandboxNotes = initTable[string, string]()
  if hasActive:
    for m in messages:
      if m.kind != JObject or m{"role"}.getStr != "tool": continue
      if m{"agentSent"}.getBool(false):
        agentNotes[m{"tool_call_id"}.getStr] = m{"content"}.getStr("")
      let fn = m{"harnessNote"}.getStr(m{"flailNote"}.getStr(""))
      if fn.len > 0:
        noteByCall[m{"tool_call_id"}.getStr] = fn
      let sn = m{"sandboxNote"}.getStr("")
      if sn.len > 0:
        sandboxNotes[m{"tool_call_id"}.getStr] = sn
  var lastAgentNote = ""
  var toolIdx = 0
  # Same position rule as the replay walk: a verifier step anchors after
  # the first `after` messages, older than the message that follows it,
  # so emitting it at the top of message i's iteration keeps both the
  # sequence order and the merge's newest-first tie-break correct.
  var btwIdx = 0
  template btwAfter(n: int) =
    while btwIdx < btwAsides.len and btwAsides[btwIdx].after <= n:
      let a = btwAsides[btwIdx]
      inc btwIdx
      var bytes =
        if a.isQuestion: btwQuestionBytes(a.text)
        else:
          var b = btwAnswerBytes(a.text)
          b.attachReceipt(receiptBytes(tokenLineLabel(a.usage, window)), true)
          b
      if bytes.len == 0: continue
      bytes.trimTranscriptTail()
      emit n, bytes
  var markIdx = 0
  template goalChecksAfter(n: int) =
    while markIdx < goalSteps.len and goalSteps[markIdx].after <= n:
      var bytes = goalStepBytes(goalSteps[markIdx].step)
      inc markIdx
      if bytes.len == 0: continue
      bytes.trimTranscriptTail()
      emit n, bytes
  for i in start ..< messages.len:
    btwAfter(i)
    goalChecksAfter(i)
    let m = messages[i]
    let anchor = i + 1
    case m{"role"}.getStr
    of "user":
      let raw = m{"content"}
      if raw != nil and raw.kind == JArray:
        let text = userTextBlocks(raw).strip
        if text.startsWith("attached: ") and "(image read)" in text:
          continue
        let c = stripPreamble(text).strip & " " & ImageAttachMark
        emit anchor, formatItem(userPromptItem(c))
        continue
      let c = stripPreamble(m{"content"}.getStr("")).strip
      if c.len == 0: continue
      let item =
        if m{"agentSent"}.getBool(false):
          agentPromptItemFor(m, c)
        else: userPromptItem(c)
      emit anchor, formatItem(item)
    of "assistant":
      var c = m{"content"}.getStr("").strip
      if isEmptyReplyMsg(c): c = ""
      let u = usageFromJson(m{"usage"})
      let elapsed = m{"usage"}{"elapsed"}.getInt(-1)
      let isLast = i == lastAssistant
      let hasTools =
        block:
          let tcs = m{"tool_calls"}
          tcs != nil and tcs.kind == JArray and tcs.len > 0
      let receiptCap = not isLast and u.totalTokens > 0 and not hasTools
      let steerFollows =
        i + 1 < messages.len and
        messages[i + 1].kind == JObject and
        messages[i + 1]{"role"}.getStr == "user" and
        messages[i + 1]{"agentSent"}.getBool(false)
      # Same reasoning item `replayOneSegment` emits (this walk is its
      # duplicate, not a delegate), so a resize rebreak keeps the rows.
      let rBytes = reasoningReplayBytes(m)
      if rBytes.len > 0: emit anchor, rBytes
      if c.len > 0 or (not hasTools and not steerFollows):
        var bytes = formatItem(assistantItem(c))
        if receiptCap:
          bytes.attachReceipt(
            receiptBytes(tokenLineLabel(u, window, elapsed)), true)
        emit anchor, bytes
        if c.len == 0:
          let fr = m{"finish_reason"}.getStr("").strip
          if fr.len > 0:
            var reason = errLnS("empty reply: " & fr)
            reason.trimTranscriptTail()
            emit anchor, reason
      if hasTools:
        let tcs = m{"tool_calls"}
        lastAgentNote = ""
        let deferredReceipt =
          if not isLast and u.totalTokens > 0:
            receiptBytes(tokenLineLabel(u, window, elapsed))
          else: ""
        for j in 0 ..< tcs.len:
          let tc = tcs[j]
          inc toolIdx
          let agentNote = agentNotes.getOrDefault(tc{"id"}.getStr, "")
          if agentNote.len > 0:
            if agentNote != lastAgentNote:
              lastAgentNote = agentNote
              var bytes = formatItem(agentPromptItem(agentNote))
              if deferredReceipt.len > 0 and j == tcs.len - 1:
                bytes.attachReceipt(deferredReceipt, true)
              emit anchor, bytes
            continue
          var code = 0
          var output = ""
          var kind = akBash
          var plan: seq[PlanItem] = @[]
          var act: Action
          var haveAct = false
          if toolIdx <= toolLog.len:
            let rec = toolLog[toolIdx - 1]
            code = rec.code
            output = rec.output
            kind = rec.kind
            plan = rec.plan
          block rebuildAction:
            let fn = tc{"function"}
            if fn == nil or fn.kind != JObject: break rebuildAction
            let name = fn{"name"}.getStr("?")
            let argsStr = fn{"arguments"}.getStr("")
            let args = try: parseJson(if argsStr == "": "{}" else: argsStr)
                       except CatchableError: newJObject()
            act = toolCallToAction(family, name, args)
            haveAct = true
            kind = act.kind
            if act.kind == akPlan and act.plan.len == 0 and plan.len > 0:
              act.plan = plan
            else:
              plan = act.plan
            if toolIdx > toolLog.len:
              code = 0
              output = ""
          var bytes: string
          if haveAct:
            if isSkillRead(act):
              bytes = skillLoadedBytes(act)
              bytes.trimTranscriptTail()
            else:
              let diff =
                if act.kind == akWrite and code == 0: act.body else: ""
              var item = toolItem(act, output, code, toolIdx, diff,
                                 expanded = toolIdx == expandedToolIdx)
              bytes = formatItem(item)
              if deferredReceipt.len > 0 and j == tcs.len - 1:
                bytes.attachReceipt(deferredReceipt, true)
          else:
            var banner = ""
            if toolIdx <= toolLog.len: banner = toolLog[toolIdx - 1].banner
            if banner.len == 0: banner = "?"
            bytes = toolTranscriptBytes(banner, kind, output, code, toolIdx)
            bytes.trimTranscriptTail()
          let sandboxNote = sandboxNotes.getOrDefault(tc{"id"}.getStr, "")
          if sandboxNote.len > 0:
            emit anchor, formatItem(sandboxNoteItem(sandboxNote))
          emit anchor, bytes
          let harnessNote = noteByCall.getOrDefault(tc{"id"}.getStr, "")
          if harnessNote.len > 0 and harnessNote != lastAgentNote:
            lastAgentNote = harnessNote
            emit anchor, formatItem(agentPromptItem(harnessNote))
    of "tool":
      discard
    else: discard
  btwAfter(messages.len)
  goalChecksAfter(messages.len)
  # Merge the journal and cut to the budget. The scan walks the tail
  # backwards, so `picked` accumulates newest-first; emission below
  # reverses it, because the window paints top-to-bottom and must show
  # the oldest (head-truncated) unit at the top and the newest unit
  # directly above the volatile block, whose own top row is the gap —
  # that one costs no separator; every older unit costs the one blank
  # separator row a live commit writes between items.
  var picked: seq[seq[string]] = @[]
  var used = 0
  var iu = units.len - 1
  var jr = journal.len - 1
  while iu >= 0 or jr >= 0:
    var rows: seq[string]
    if jr >= 0 and (iu < 0 or
        journal[jr].atMessagesLen >= units[iu].anchor):
      rows = journal[jr].rows
      dec jr
    else:
      rows = units[iu].rows
      dec iu
    if rows.len == 0: continue
    let sep = if picked.len == 0: 0 else: 1
    if used + sep + rows.len <= budget:
      if sep == 1: picked.add @[""]
      picked.add rows
      used += sep + rows.len
      continue
    # The topmost unit does not fit whole: head-truncate it (its head
    # already lives in scrollback above the window) and stop.
    let keep = budget - used - sep
    if keep > 0:
      if sep == 1: picked.add @[""]
      picked.add rows[rows.len - keep .. ^1]
    break
  for i in countdown(picked.len - 1, 0):
    for row in picked[i]:
      result.add row
