## One parse of a sandbox command line, shared by every site that has to
## tell a bare ask answer from a rule write: the REPL dispatcher, the
## turn's ask gate and the input thread. Keeping the grammar in one place
## is what makes `:a` and `:sandbox allow` answer an ask identically, and
## `:a ./x` and `:sandbox allow ./x` write the same rule - the names are
## aliases of one operation, so the operation itself is parsed once.
##
## This module is dependency-safe on purpose: `fatprompt/runtime.nim` (the
## input thread) needs the same answer, and it cannot import the UI layer.

import std/strutils
import types, util

# `:computer` stays out of the list in undocumented builds so tab
# completion, prefix resolution and typo suggestions do not advertise
# it; typed in full it still dispatches.
when computerUseBuild:
  const ComputerCommandNames = @[":computer"]
else:
  const ComputerCommandNames: seq[string] = @[]
const CommandNames* = @[":help", ":tokens", ":clear", ":goal", ":cyber",
                      ":burst", ":agents", ":agent",
                      ":snap", ":model",
                      ":provider", ":reasoning", ":tier", ":streaming", ":notify", ":tab-title", ":prompt",
                      ":verifier",
                      ":show", ":s", ":unshow", ":cmd", ":log", ":sessions", ":session", ":resume", ":rename", ":summarize", ":btw",
                      ":version", ":sandbox", ":sb", ":a", ":f", ":d", ":allow", ":allow-dir",
                      ":deny", ":detach", ":retry", ":private",
                      ":quit", ":exit"] & ComputerCommandNames

proc canonicalCommandName*(name: string): tuple[canon, ambig: string] =
  ## Vim-style name resolution: an exact match wins, otherwise the input
  ## must be a prefix of exactly one known command (`:g` -> `:goal`, `:v`
  ## -> `:version`). Unmatched input is returned unchanged (`ambig` lists
  ## the candidates when more than one command matches).
  if name == ":b":
    # Preserve `:b` as the established shorthand for `:btw` alongside `:burst`.
    return (":btw", "")
  if name.startsWith(":!") or name in CommandNames:
    return (name, "")
  var hits: seq[string]
  for cand in CommandNames:
    if cand.startsWith(name): hits.add cand
  if hits.len == 1: return (hits[0], "")
  if hits.len > 1: return (name, hits.join(" "))
  (name, "")

type
  SandboxVerb* = enum
    svAllow, svDeny, svReadonly, svAsk, svReadAsk, svClear, svEdit, svShow, svOn, svOff
  SandboxAnswer* = enum
    ## A bare decision: the waiting ask consumes it, nothing else.
    saAllow, saAllowDir, saDeny
  SandboxCmdKind* = enum
    sckNone,     ## not a sandbox command (an ordinary prompt or another verb)
    sckAnswer,   ## a bare decision for the ask that is waiting
    sckRule,     ## a policy operation: write a rule, clear, or edit
    sckStatus,   ## the state line / on-off switch: no rule write
    sckInvalid   ## `:sandbox <nonsense>`: an error, no side effect
  SandboxCmd* = object
    kind*: SandboxCmdKind
    canon*: string       ## the resolved command name (`:sandbox`, `:a`, ...)
    verbName*: string    ## the verb token as written (`readonly`, `on`, `x`)
    verb*: SandboxVerb
    answer*: SandboxAnswer
    arg*: string         ## the argument tail, verbatim but stripped
    hasArg*: bool
    dir*: bool           ## `:f` / `:allow-dir`: convert the target to its dir

proc `$`*(v: SandboxVerb): string =
  case v
  of svAllow: "allow"
  of svDeny: "deny"
  of svReadonly: "readonly"
  of svReadAsk: "read"
  of svAsk: "ask"
  of svClear: "clear"
  of svEdit: "edit"
  of svShow: "show"
  of svOn: "on"
  of svOff: "off"

proc parseSandboxCmd*(text: string): SandboxCmd =
  ## Parse one command line into the sandbox operation it spells.
  ##
  ## Bare `:a` / `:f` / `:d` (and `:allow`, `:allow-dir`, `:deny`, plus
  ## their `:sandbox`-prefixed twins) are decisions, not rule writes: the
  ## waiting ask consumes them. The same names with an argument are
  ## ordinary rule operations. `:sandbox readonly|read|ask|clear|edit` are
  ## always operations, `:sandbox show|on|off` never write a rule.
  result = SandboxCmd(kind: sckNone)
  let c = colonForm(text).strip
  if c.len == 0 or c[0] != ':': return
  # Any whitespace splits name from argument: a pasted `:sandbox\n\nallow x`
  # keeps the name `:sandbox` and the text as the argument, the same split
  # `classifyCommand` and the dispatcher use.
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  let arg = if sp < 0: "" else: c[sp+1 .. ^1].strip
  # A trailing `!` is the vim force marker; commands without a force
  # variant accept it, so it never changes the parsed operation.
  if not name.startsWith(":!") and name.endsWith("!"): name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if ambig.len > 0: return
  result.canon = canon
  let parts = arg.splitWhitespace()
  result.hasArg = parts.len > 0
  case canon
  of ":a", ":allow", ":f", ":allow-dir", ":d", ":deny":
    result.dir = canon in [":f", ":allow-dir"]
    let answer =
      if canon in [":a", ":allow"]: saAllow
      elif canon in [":f", ":allow-dir"]: saAllowDir
      else: saDeny
    if parts.len == 0:
      result.kind = sckAnswer
      result.answer = answer
    else:
      # An explicit argument makes it the ordinary rule operation the
      # shorthand stands for; the tail is kept whole, since paths carry
      # spaces.
      result.kind = sckRule
      result.verb = if answer == saDeny: svDeny else: svAllow
      result.arg = arg
  of ":sandbox", ":sb":
    if parts.len == 0:
      result.kind = sckStatus
      result.verb = svShow
      result.verbName = "show"
      return
    result.verbName = parts[0]
    let rest = arg[parts[0].len .. ^1].strip
    case parts[0]
    of "show":
      result.kind = sckStatus
      result.verb = svShow
    of "on":
      result.kind = sckStatus
      result.verb = svOn
    of "off":
      result.kind = sckStatus
      result.verb = svOff
    of "allow":
      if rest.len == 0:
        result.kind = sckAnswer
        result.answer = saAllow
      else:
        result.kind = sckRule
        result.verb = svAllow
        result.arg = rest
    of "deny":
      if rest.len == 0:
        result.kind = sckAnswer
        result.answer = saDeny
      else:
        result.kind = sckRule
        result.verb = svDeny
        result.arg = rest
    of "readonly", "read", "ask", "clear":
      result.kind = sckRule
      result.verb =
        if parts[0] == "readonly": svReadonly
        elif parts[0] == "read": svReadAsk
        elif parts[0] == "ask": svAsk
        else: svClear
      result.arg = rest
    of "edit":
      result.kind = sckRule
      result.verb = svEdit
    else:
      result.kind = sckInvalid
  else:
    discard

proc isAskAnswer*(text: string): bool =
  ## Whether the line is a bare decision (`:a`, `:f`, `:d` and their long
  ## and `:sandbox`-prefixed spellings). Only these are eligible for the
  ## bare-answer handling: the input thread drops such a buffer instead of
  ## stashing it as a draft, and the command hook posts it to the waiting
  ## ask.
  parseSandboxCmd(text).kind == sckAnswer

proc isSandboxRuleCmd*(text: string): bool =
  ## Whether the line is a policy operation (rule write, clear, edit).
  ## While an ask waits, the command hook hands these to the waiting owner
  ## instead of queueing them behind the turn.
  parseSandboxCmd(text).kind == sckRule
