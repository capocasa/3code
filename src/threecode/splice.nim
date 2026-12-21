## The `@.` `@>` `@!` `@$` `@?` splice sources: the newest thing a session
## left behind, read off the conversation state, plus the cap every
## spliced value goes through. They live outside `ui` because a `:clear`
## that runs inside the turn loop (the model's `akClear` action) has to
## remember them too, and `turns` cannot import `ui`.
import std/[json, strutils]
import types, util, display

proc capInclude*(s: string): string =
  ## Splice-text cap, the file-include rule: over 64KB the head rides with
  ## a byte-cut and a truncation note.
  const Cap = 64 * 1024
  if s.len > Cap:
    utf8ByteCut(s, Cap) & "\n... [truncated; text is " & $s.len & " bytes]"
  else:
    s

proc segmentAssistantText(messages: JsonNode): string =
  ## Newest assistant text inside one conversation.
  if messages == nil or messages.kind != JArray: return ""
  for i in countdown(messages.len - 1, 0):
    let m = messages[i]
    if m.kind != JObject or m{"role"}.getStr != "assistant": continue
    let c = m{"content"}
    if c == nil or c.kind != JString: continue
    let body = stripCheckpointMarkers(c.str)
    if isEmptyReplyMsg(body.strip): return ""
    return capInclude(body)
  ""

proc lastAssistantText*(messages: JsonNode; carried = ""): string =
  ## The `@.` splice: the newest assistant message's text, checkpoint
  ## markers stripped and the empty-reply marker read as no output — the
  ## transcript's visibility rules. `carried` is the value the session
  ## kept across a `:clear` (see `rememberSpliceSources`), the answer when
  ## the live conversation has none. "" when the model has not answered
  ## yet (the token then splices nothing).
  result = segmentAssistantText(messages)
  if result.len == 0: result = carried

proc lastBashCommand*(toolLog: seq[ToolRecord]; carried = ""): string =
  ## The `@!` splice: the newest akBash toolLog record's command line — a
  ## `:!` escape or a model-run call, either lands in the log. `carried`
  ## answers when the live log is empty (after a `:clear`), so the token
  ## keeps working across the boundary. "" when no command ran yet (the
  ## token then splices nothing).
  for i in countdown(toolLog.len - 1, 0):
    if toolLog[i].kind == akBash: return toolLog[i].command
  carried

proc segmentBashOutput(toolLog: seq[ToolRecord]): string =
  ## Newest akBash output inside one toolLog.
  for i in countdown(toolLog.len - 1, 0):
    let r = toolLog[i]
    if r.kind != akBash: continue
    return capInclude(r.output)
  ""

proc lastBashOutput*(toolLog: seq[ToolRecord]; carried = ""): string =
  ## The `@$` splice: the newest akBash toolLog record's output, capped
  ## like file includes. `:!` output never reaches the model otherwise.
  ## `carried` answers when the live log is empty (after a `:clear`). ""
  ## when no bash ran yet (the token then splices nothing).
  result = segmentBashOutput(toolLog)
  if result.len == 0: result = carried

proc rememberSpliceSources*(session: var Session; messages: JsonNode) =
  ## A `:clear` wipes the conversation and the toolLog the `@.` `@!` `@$`
  ## splices read. Call this before the wipe: the newest values ride on the
  ## session so the tokens still answer on the far side of the boundary.
  let reply = segmentAssistantText(messages)
  if reply.len > 0: session.lastReply = reply
  let cmd = lastBashCommand(session.toolLog)
  if cmd.len > 0: session.lastCmd = cmd
  let bashOut = segmentBashOutput(session.toolLog)
  if bashOut.len > 0: session.lastBashOut = bashOut

proc lastBtwInclude*(question, answer: string): string =
  ## The `@?` splice text: the question, a newline, the answer. "" until
  ## an answer has landed - and `@?` then splices nothing at all, like a
  ## variable that is not set yet.
  if question.len == 0 or answer.strip.len == 0: return ""
  question & "\n" & capInclude(answer)
