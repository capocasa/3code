## REPL command dispatch and provider/model wizards.
##
## Handles all `:cmd` input that is not a prompt to the model. The command set
## is narrow by design: introspection (`:show`, `:log`, `:tokens`), context
## management (`:clear`, `:summarize`), provider/model switching
## (`:provider`, `:model`, `:reasoning`).
##
## Tab-completion in `tabComplete` offers model names in wizard-entered
## (config-file) order. The provider-add wizard in `runProviderAdd` validates
## the API key with a one-token probe before saving.

import std/[algorithm, atomics, json, locks, options, os, sequtils, strformat, strutils, tables, terminal, times]
import types, util, prompts, session, config, api, compact, display, minline,
  fatprompt, streamexec, sandbox, sandboxcmd, actions, tabtitle, engine as termengine,
  auth_xai, auth_anthropic, auth_openai, oauth, turns, plugins,
  images, goal, cyber, screen, dirsettings, btwthread, terminal as termui,
  transcript, workspace, cwdtrans, snapselect, snaplanner, snapresolve,
  attachments

import splice
export sandboxcmd


type WizardReadLineHook* = proc(prompt: string, hidden,
                                noHistory: bool): string {.closure.}

type WizardOauthLoginHook* = proc(entry: string): string {.closure.}

type WizardVerifyCancelHook* = proc(jobDone: proc(): bool {.closure.};
                                    cancelJob: proc() {.closure.}): bool {.closure.}
  ## Watches for Ctrl-C / ESC while the provider-verification pool runs
  ## and calls `cancelJob` when one lands. Returns true when cancelled.
  ## The fat prompt installs `installWizardVerifyCancel`; tests install
  ## their own or leave nil (no cancellation).

type VerifyResult* = object
  ## Outcome of the wizard's per-model verification pool.
  kept*: seq[string]           ## models that verified (input order)
  failed*: seq[(string, string)] ## (model, error) pairs to warn about
  cancelled*: bool

type
  CommandKind* = enum
    ckUnknown, ckSafeImmediate, ckMutating, ckModal, ckQuit
  CommandDisposition* = enum
    cdTranscriptResult, cdHarnessOnly, cdModal
  CommandResult* = object
    recognized*: bool
    ok*: bool
    name*: string
    body*: string
    plainBody*: bool
    clearFooter*: bool
    disposition*: CommandDisposition
    startGoalTurn*: bool
      ## A harness mode was armed: the controller kicks the mode's work
      ## off immediately instead of waiting for the next turn boundary.
    armMode*: ModeDesc
      ## The armed mode itself: the kickoff builder to run (a transcript
      ## mode is not armed yet at this point - the kickoff IS the arm).
    armText*: string
      ## The armed text for a transcript mode's kickoff message.
    btwQuestion*: string
      ## A `:btw` side question in flight: the controller echoes the
      ## typed command as the `?`-led question item instead of the `❯`
      ## prompt line - the command name is plumbing, the question is the
      ## item, like a goal arm's `⚑` kickoff.
    followPrompt*: string
      ## A `:clear <text>` arm: the clear already ran, `text` continues
      ## as an ordinary prompt on the fresh context.
    replayHistory*: bool
      ## A `:resume` swapped the session in place. The controller replays
      ## the loaded conversation into scrollback after the command's own
      ## echo/body commit, through the footer-preserving transcript path.
    detachRequested*: bool
      ## `:detach` / `:detach!`: hand off this interactive session to a local
      ## attached viewer (promotion) or a detached headless `--rpc` process.
    detachForce*: bool
    detachHeadless*: bool
    preNewlineRows*: int
      ## Volatile rows the modal greeting newline opened above the cursor
      ## (written before a modal dispatch). A command converted to a
      ## transcript result must walk over them or its commit erases one
      ## row low and strands the blank as scrollback.

var wizardReadLineHook*: WizardReadLineHook
var wizardVerifyCancelHook*: WizardVerifyCancelHook
var wizardPromptEngaged = false
  ## True once the command being dispatched has run a wizard field
  ## prompt. The `:provider` modal dispatch reads it to tell a wizard
  ## that painted its own UI from a bail-out that never opened one: the
  ## latter must take the ordinary echo+body commit so the typed line
  ## lands in history and the editor clears.
var wizardOauthLoginHook*: WizardOauthLoginHook

proc handleCommandResult*(cmd: string, messages: var JsonNode,
                          session: var Session, prof: var Profile,
                          editor: var minline.LineEditor): CommandResult

proc classifyCommand*(cmd: string): CommandKind =
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':':
    return ckUnknown
  # Any whitespace splits name from argument, not just spaces/tabs: a
  # pasted `:goal\n\n<text>` keeps the name `:goal` and the text as the
  # argument instead of growing the name to `:goal\n\ngoal` (unknown
  # command).
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  let arg = if sp < 0: "" else: c[sp+1 .. ^1].strip
  let parts = arg.splitWhitespace()
  if name.startsWith(":!"):
    return ckMutating
  # A trailing `!` is the vim force marker (`:goal!`); commands
  # without a force variant accept and ignore it.
  let forced = name.endsWith("!")
  if forced: name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if ambig.len > 0:
    return ckUnknown
  case canon
  of ":help", ":?", ":tokens", ":show", ":s", ":unshow", ":log", ":sessions", ":session", ":prompt", ":version":
    ckSafeImmediate
  of ":goal":
    # Bare `:goal` shows the goal; bare `:goal!` cancels (a rename), and
    # any text arms or replaces (a write). Same grammar for `:cyber`.
    if parts.len == 0 and not forced: ckSafeImmediate else: ckMutating
  of ":cyber":
    # `canonicalCommandName` hands an unmatched name to this case
    # unchanged, so a typed `:cyber` still lands here in a build without
    # the mode: classify it unknown rather than advertising a verb that
    # is not in `CommandNames`.
    when cyberneticBuild:
      if parts.len == 0 and not forced: ckSafeImmediate else: ckMutating
    else:
      ckUnknown
  of ":snap":
    # One command for the whole snapshot lifecycle: bare `:snap` reports
    # the snapshot this session is in (or what this tree has) and is
    # dispatched at once; `:snap NAME` names the workspace, `:snap!`
    # takes the next free name, and `:snap apply` / `:snap drop` merge or
    # discard the workspace, so those queue behind a running turn like
    # other work.
    if parts.len == 0 and not forced: ckSafeImmediate else: ckMutating
  of ":plugins":
    ckSafeImmediate
  of ":plugin":
    # `:plugin` and `:plugin debug` are safe; the verbs mutate runtime
    # plugin state, so they go the mutating path.
    if parts.len == 0 or (parts.len == 1 and parts[0] == "debug"): ckSafeImmediate
    else: ckMutating
  of ":cmd":
    # Plain `:cmd [N]` only prints; the `edit` verb spawns the external
    # editor, which must not fire while a turn holds the screen.
    if parts.len > 0 and parts[^1] == "edit": ckMutating
    else: ckSafeImmediate
  of ":streaming", ":retry", ":private", ":computer",
     ":verifier":
    if parts.len == 0 or (parts.len == 1 and parts[0] in ["list", "status"]): ckSafeImmediate
    else: ckMutating
  of ":setting":
    # Reads (`:setting`, `:setting KEY`) are introspection; a write
    # (`:setting KEY VALUE`) queues behind a running turn like the other
    # config-writing commands.
    if parts.len <= 1: ckSafeImmediate else: ckMutating
  of ":provider":
    if parts.len == 0:
      ckSafeImmediate
    elif parts.len == 1 and parts[0] == "list":
      ckSafeImmediate
    elif parts.len >= 1 and parts[0] in ["add", "edit", "update", "new",
                                        "pull"]:
      ckModal
    else:
      ckMutating
  of ":model":
    if parts.len == 0 or (parts.len == 1 and parts[0] == "list"): ckSafeImmediate
    else: ckMutating
  of ":reasoning":
    if parts.len == 0 or (parts.len == 1 and parts[0] == "list"): ckSafeImmediate
    else: ckMutating
  of ":tier":
    if parts.len == 0 or (parts.len == 1 and parts[0] == "list"): ckSafeImmediate
    else: ckMutating
  of ":sandbox", ":sb", ":a", ":f", ":d", ":allow", ":allow-dir", ":deny":
    # One parse decides: a bare answer writes nothing (with no card up it
    # only reports that nothing waits, so it is safe mid-turn), a policy
    # operation appends to the sandbox file and reloads, and `:sandbox
    # show` only reads. `on`/`off` write the directory settings.
    let sc = parseSandboxCmd(c)
    case sc.kind
    of sckRule: ckMutating
    of sckAnswer: ckSafeImmediate
    of sckStatus:
      if sc.verb == svShow: ckSafeImmediate else: ckMutating
    else: ckMutating
  of ":rename":
    # Bare `:rename` shows the current name; any text (or `off`) writes the
    # session file, so it queues behind a running turn like other writes.
    if parts.len == 0: ckSafeImmediate else: ckMutating
  of ":clear", ":resume", ":summarize", ":detach":
    ckMutating
  of ":btw":
    # A side question is orthogonal to a running turn: it reads the
    # conversation, touches no context, and its answer is printed, not
    # sent. Bare `:btw` is a usage hint; with text the command only posts
    # the question (the thread that owns the history fires it), so it is
    # safe mid-turn like the introspection commands.
    ckSafeImmediate
  of ":notify", ":tab-title":
    # Pure chrome settings: no conversation, session or profile state.
    # Mid-turn the in-memory switch flips at once and the config write
    # waits for the rest (`persistSettingConfig`), so the command is
    # safe to run while a turn holds the prompt.
    ckSafeImmediate
  of ":quit", ":exit":
    ckQuit
  else:
    ckUnknown

proc clearFollowText*(cmd: string): string =
  ## The follow prompt of a `:clear <text>` line ("" otherwise, including
  ## a bare `:clear`). The typed line itself is never echoed: the clear's
  ## receipt lands first and the ❯ item the text becomes is the
  ## announcement - the same echo discipline as a mode-verb arm.
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':':
    return ""
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  if not name.startsWith(":!") and name.endsWith("!"):
    name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if ambig.len > 0 or canon != ":clear":
    return ""
  if sp < 0:
    return ""
  c[sp+1 .. ^1].strip

proc modeArmWrite*(cmd: string): bool =
  ## True for a mode-verb arm write (`:goal TEXT`, `:goal new TEXT`,
  ## `:goal! TEXT`, same for `:cyber`): an arming announces itself with
  ## the `⚑` kickoff item alone, so the command's own scrollback echo is
  ## dropped - the goal text would otherwise show twice. Cancel/rename
  ## and `edit` stay ordinary echoed commands: their receipts are the
  ## announcement, and `edit` hands the terminal to an external editor
  ## while the echo is still pinned.
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':':
    return false
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  let forced = not name.startsWith(":!") and name.endsWith("!")
  if forced: name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if ambig.len > 0: return false
  case canon
  of ":goal":
    let parts = (if sp < 0: "" else: c[sp+1 .. ^1]).splitWhitespace()
    parts.len > 0 and parts[0] notin ["cancel", "abort", "edit"]
  of ":cyber":
    # Same as `classifyCommand`: the label stays so the gated build keeps
    # the arm, but without the mode there is no arm write to announce.
    when cyberneticBuild:
      let parts = (if sp < 0: "" else: c[sp+1 .. ^1]).splitWhitespace()
      parts.len > 0 and parts[0] notin ["cancel", "abort", "edit"]
    else:
      false
  else: false

proc isGoalEdit*(cmd: string): bool =
  ## `:goal edit` in any accepted spelling (`:g edit`, `:goal! edit`): the
  ## one mode-verb write whose editor opens mid-turn (`openGoalEditNow`).
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':':
    return false
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  if name.endsWith("!"): name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if canon != ":goal" or ambig.len > 0: return false
  (if sp < 0: "" else: c[sp+1 .. ^1]).splitWhitespace() == @["edit"]

proc btwQuestionWrite*(cmd: string): bool =
  ## True for a `:btw QUESTION` command (any accepted prefix): the typed
  ## line is echoed as the `?`-led question item, never as a `❯` prompt
  ## line - the command name is plumbing, the question is the item.
  ## Bare `:btw` and a refused start stay ordinary echoed commands.
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':': return false
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  let (canon, ambig) = canonicalCommandName(name)
  if canon != ":btw" or ambig.len > 0: return false
  sp >= 0 and c[sp + 1 .. ^1].strip.len > 0

proc pathCompletions*(frag: string): seq[string] =
  let base = safeCwd()
  var dir = base
  var prefix = frag
  var dirPart = ""
  let slash = frag.rfind('/')
  if slash >= 0:
    dirPart = frag[0 ..< slash]
    prefix = frag[slash + 1 ..< frag.len]
    dir = resolvePath(dirPart)
  if not dirExists(dir): return
  type Entry = tuple[name: string, isDir: bool]
  var entries: seq[Entry]
  for k, e in walkDir(dir):
    let name = extractFilename(e)
    if name.len == 0: continue
    if not name.startsWith(prefix): continue
    entries.add (name, k in {pcDir, pcLinkToDir})
  entries.sort(proc(a, b: Entry): int = cmp(a.name, b.name))
  let relPrefix = if slash >= 0: frag[0 .. slash] else: ""
  for e in entries:
    let full = if e.isDir: e.name & "/" else: e.name
    result.add relPrefix & full

proc wizardProviderCandidates(): seq[string] =
  ## Provider names offered by the wizard's first field, tab completion,
  ## and the supported list: subscription logins plus the catalog
  ## (--experimental) or the known-good set, alphabetical so a user can
  ## scan for theirs.
  for n in ["supergrok", "chatgpt", "claudecode"]: result.add n
  # Local server presets are the ungated second category: offered in
  # both modes.
  for (n, _) in LocalProviderPresets:
    if n notin result: result.add n
  if experimentalEnabled:
    for (n, _) in ProviderCatalog:
      if n notin result: result.add n
  else:
    for combo in KnownGoodCombos:
      if combo.provider notin result: result.add combo.provider
  sort(result, cmpIgnoreCase)

proc providerIndex(target: string): int =
  for i, pr in activeProviders:
    if pr.name == target: return i
  -1

func commandNamesTypedWith(prefix: char): seq[string] =
  ## CommandNames under the prefix the user typed: `/he` completes to
  ## `/help`, never `:help` — minline replaces the typed word with the
  ## match, so the match must carry the same prefix character or the
  ## completion would swap the user's prefix for the canonical one.
  if prefix == ':': return @CommandNames
  for n in CommandNames:
    result.add prefix & n[1 .. ^1]

type FileComplState = object
  ## One active filesystem-completion cycle: the resolved directory, the
  ## verbatim prefix through the last '/', the typed basename fragment,
  ## the matches discovered so far (discovery order, never sorted), and
  ## whether the directory walk ran out of entries.
  active: bool
  dir: string
  relPrefix: string
  baseName: string
  found: seq[string]
  exhausted: bool

var fileComplState: FileComplState

proc fileComplWord(word: string): tuple[ok: bool, dir, relPrefix,
                                        baseName: string] =
  ## Decompose a typed word into the directory it points into plus the
  ## basename fragment. `ok = false` when the fragment is shorter than
  ## three characters, or the directory is not completable: missing, or
  ## refused by the sandbox policy — a denied or ask-gated directory
  ## reads as nonexistent and never triggers an ask.
  let slash = word.rfind('/')
  let baseName = if slash < 0: word else: word[slash + 1 .. ^1]
  let relPrefix = if slash < 0: "" else: word[0 .. slash]
  if baseName.len < 3: return
  let dirPart = if slash < 0: "" elif slash == 0: "/" else: word[0 ..< slash]
  let dir = if dirPart.len == 0: safeCwd() else: resolvePath(dirPart)
  if dir.len == 0: return
  if not sandbox.checkRawPath(dir, needsWrite = false).allowed: return
  if not dirExists(dir): return
  (true, dir, relPrefix, baseName)

proc scanFileComplOnce(): string =
  ## Discover one new match for the active cycle: walk the directory and
  ## stop at the first entry whose name starts with the typed basename
  ## and whose completed word is not already known. The early exit keeps
  ## a TAB from listing the whole directory. Marks the cycle exhausted
  ## once the walk ends without finding anything new.
  if not fileComplState.active or fileComplState.exhausted: return
  try:
    for kind, path in walkDir(fileComplState.dir):
      let name = extractFilename(path)
      if name.len == 0 or not name.startsWith(fileComplState.baseName):
        continue
      let suffix = if kind in {pcDir, pcLinkToDir}: "/" else: ""
      let full = fileComplState.relPrefix & name & suffix
      if full in fileComplState.found: continue
      fileComplState.found.add full
      return full
  except CatchableError:
    discard
  fileComplState.exhausted = true

proc resetFileCompl(dir, relPrefix, baseName: string) =
  ## Keep the cache while the (dir, relPrefix, baseName) key is unchanged;
  ## a different key starts a fresh cycle.
  if fileComplState.dir == dir and fileComplState.relPrefix == relPrefix and
      fileComplState.baseName == baseName:
    return
  fileComplState = FileComplState(active: true, dir: dir, relPrefix: relPrefix,
                                  baseName: baseName, found: @[],
                                  exhausted: false)

proc firstFileCompl(word: string): string =
  ## Fresh lookup for a completion cycle: replay the first cached match, or
  ## scan for the first one when the key changed or nothing is cached yet.
  let parsed = fileComplWord(word)
  if not parsed.ok:
    fileComplState.active = false
    return
  resetFileCompl(parsed.dir, parsed.relPrefix, parsed.baseName)
  fileComplState.active = true
  if fileComplState.found.len > 0: return fileComplState.found[0]
  scanFileComplOnce()

proc nextFileCompl(have: seq[string]): string =
  ## Next match for the active cycle: replay the first cached match not yet
  ## offered, else scan one new match, else return empty once exhausted
  ## without walking the directory again.
  if not fileComplState.active: return
  for match in fileComplState.found:
    if match notin have: return match
  if fileComplState.exhausted: return
  scanFileComplOnce()

proc completionCandidates(line: string): seq[string] =
  ## The command-driven completions: command names, `@` paths, and every
  ## `:command` argument slot. Returns empty for a plain prompt word.
  var words = line.split(' ')
  if words.len == 0: return
  let last = words[^1]
  if last.startsWith('@'):
    let frag = last[1 ..< last.len]
    for p in pathCompletions(frag):
      result.add '@' & p
    return
  if words.len == 1:
    if last == "":
      return @CommandNames
    if last.len > 0 and isCommandPrefix(last[0]):
      return commandNamesTypedWith(last[0])
    return
  # Past the command word: subcommand slots compare against the
  # canonical colon spelling, whatever prefix the user typed.
  if words[0].len > 0 and isCommandPrefix(words[0][0]) and words[0][0] != ':':
    words[0] = ":" & words[0][1 .. ^1]
  if words[0] == ":provider":
    if words.len == 2:
      # Verbs before names: the grammar slots a user is typing into
      # ("edit nvidia") surface alongside the switch-by-name form, so
      # `:provider <tab>` teaches the subcommands instead of only the
      # names. minline's prefix filter picks between them.
      for v in ["add", "edit", "update", "new", "pull", "rm"]: result.add v
      # Switch-by-name offers only whitelisted providers; the verb
      # slots below keep the full list (management is never limited).
      for pr in selectableProviders():
        if pr.name notin result: result.add pr.name
      return
    if words.len == 3:
      if words[1] in ["edit", "update", "new", "pull", "rm", "remove"]:
        for pr in activeProviders: result.add pr.name
      elif words[1] == "add":
        result = wizardProviderCandidates()
      return
    if words.len == 4 and words[1] == "pull":
      # The provider's not-yet-stored models. Curated only: completion
      # never fetches. Under --experimental the endpoint may know more;
      # that list is what `:provider new <name>` is for.
      let idx = providerIndex(words[2])
      if idx >= 0:
        let pr = activeProviders[idx]
        for m in sortModelsForDisplay(pr.name, curatedFor(pr.name)):
          if pr.findModel(m) < 0: result.add shortModel(m)
      return
  if words[0] == ":snap" and words.len == 2:
    # Existing snapshot names under this tree's `.3code/snaps/`. Staging
    # entries start with `.` and never complete into a name.
    try:
      let snaps = snapsDirFor(safeCwd())
      if dirExists(snaps):
        for kind, path in walkDir(snaps):
          if kind == pcDir:
            let n = path.lastPathPart
            if n.len > 0 and n[0] != '.': result.add n
        sort(result)
    except CatchableError:
      discard
    return
  if words[0] == ":model" and words.len == 2:
    # `provider.model` spec: once the dot prefix names a provider,
    # complete that provider's models under the same spelling. A bare
    # prefix still lists the current provider's models only, so the
    # no-prefix experience is unchanged.
    let dot = last.find('.')
    let idx = if dot > 0: providerIndex(last[0 ..< dot]) else: -1
    if idx >= 0:
      let pr = activeProviders[idx]
      if providerAllowed(pr.name):
        let local = isLocalProvider(pr)
        for m in orderedModels(pr):
          if experimentalEnabled or local or knownGoodFamily(pr.name, m) != "":
            result.add pr.name & "." & (if local: m else: shortModel(m))
        return
    let prov = currentProvider()
    let localProv = isLocalProvider(prov)
    for m in orderedModels(prov):
      if experimentalEnabled or localProv or
          knownGoodFamily(prov.name, m) != "":
        result.add (if localProv: m else: shortModel(m))
    return
  if words[0] == ":reasoning" and words.len == 2:
    let prov = currentProvider()
    let prof = buildProfile(activeCurrent, activeProviders, "")
    for r in availableReasonings(prov, prof.family, prof.model):
      result.add r
    return
  if words[0] == ":tier" and words.len == 2:
    let prov = currentProvider()
    let prof = buildProfile(activeCurrent, activeProviders, "")
    for r in availableTiers(prov, prof.model):
      result.add r
    return
  if words[0] == ":verifier" and words.len == 2:
    result.add "on"
    result.add "off"
    result.add "list"
    for spec in availableVerifiers(activeProviders):
      result.add shortModel(spec.split('.', 1)[1])
    return
  if words[0] == ":streaming" and words.len == 2:
    result.add "on"
    result.add "off"
    return
  if words[0] == ":notify" and words.len == 2:
    result.add "on"
    result.add "off"
    return
  if words[0] == ":tab-title" and words.len == 2:
    result.add "on"
    result.add "off"
    return
  if words[0] == ":setting":
    if words.len == 2:
      for k in settableSettingKeys(): result.add k
      return
    if words.len == 3:
      result = settingValueHints(words[1])
      case canonicalSettingsKey(words[1])
      of "verifier_model":
        for spec in availableVerifiers(activeProviders): result.add spec
      of "limitproviders":
        for pr in activeProviders: result.add pr.name
      else: discard
      return
  if words[0] == ":retry" and words.len == 2:
    result.add "on"
    result.add "off"
    return
  if words[0] == ":computer" and words.len == 2:
    result.add "on"
    result.add "off"
    return
  if words[0] == ":private":
    if words.len == 2:
      for v in ["on", "off", "list", "allow", "deny"]: result.add v
      return
    if words.len == 3 and words[1] in ["allow", "deny"]:
      for pr in activeProviders: result.add pr.name
      return
    if words.len == 4 and words[1] in ["allow", "deny"]:
      for pr in activeProviders:
        if pr.name == words[2]:
          for m in orderedModels(pr): result.add shortModel(m)
      return
  if words[0] in [":sandbox", ":sb"] and words.len == 2:
    result.add "show"
    result.add "on"
    result.add "off"
    result.add "allow"
    result.add "readonly"
    result.add "read"
    result.add "deny"
    result.add "ask"
    result.add "edit"
    result.add "clear"
    return
  # `$var` rule targets: `:sandbox allow $ca<TAB>`, `:a $c<TAB>`, `:f $re<TAB>`.
  # minline filters the returned names by the typed prefix, so the whole
  # token list goes back.
  if last.startsWith("$") and
      ((words[0] in [":sandbox", ":sb"] and words.len == 3 and
          words[1] in ["allow", "readonly", "deny", "ask", "clear"]) or
       (words[0] in [":a", ":allow", ":d", ":deny", ":f", ":allow-dir"] and
          words.len == 2)):
    for v in sandbox.DynamicVars: result.add "$" & v
    return

proc completionFor*(line: string, cursor = -1): seq[string] =
  ## Completions for `line` at byte `cursor` (negative or past the end
  ## means the end of the line, which is what the older one-argument
  ## callers pass). The command completions win; only a plain word they
  ## do not serve falls back to the filesystem.
  result = completionCandidates(line)
  if result.len > 0:
    fileComplState.active = false
    return
  let upto = if cursor < 0 or cursor > line.len: line.len else: cursor
  var word = ""
  var firstWord = ""
  if upto > 0:
    let words = line[0 ..< upto].split({' ', '\n'})
    if words.len > 0:
      firstWord = words[0]
      word = words[^1]
  # `@`, `$` and command-prefixed words belong to the sources above;
  # they never fall through to the filesystem. A command line's
  # argument slots are those sources' business too, not the filesystem's.
  if word.len == 0 or word[0] in {'@', '$'} or isCommandPrefix(word[0]) or
      (firstWord.len > 0 and isCommandPrefix(firstWord[0])):
    fileComplState.active = false
    return
  let first = firstFileCompl(word)
  if first.len == 0:
    fileComplState.active = false
    return
  result = @[first]

proc completionExtendFor*(have: seq[string]): seq[string] =
  ## Lazy extension for the active file-completion cycle. Returns empty
  ## unless the cycle is a file cycle and `have` starts with its first
  ## match, so wizard fields and other completion sources are untouched.
  if not fileComplState.active or have.len == 0 or
      fileComplState.found.len == 0 or have[0] != fileComplState.found[0]:
    return
  let next = nextFileCompl(have)
  if next.len == 0: return
  result = @[next]

proc readRequired*(editor: var minline.LineEditor, prompt: string,
                  hidden = false, noHistory = true): string =
  ## ctrl+c raises `minline.InputCancelled` to the caller; ctrl+d aborts
  ## the program. Empty input keeps re-prompting.
  while true:
    wizardPromptEngaged = true
    let s =
      if wizardReadLineHook != nil:
        wizardReadLineHook(prompt, hidden, noHistory).strip
      else:
        try: wizardReadLine(editor, prompt, hidechars = hidden,
                            noHistory = noHistory).strip
        except EOFError:
          stdout.write "\n"
          die "aborted", ExitConfig
    if s != "": return s

proc readOptional*(editor: var minline.LineEditor, prompt: string,
                  hidden = false, noHistory = true): string =
  ## ctrl+c raises `minline.InputCancelled` to the caller; ctrl+d aborts
  ## the program. Empty input is returned as "".
  wizardPromptEngaged = true
  if wizardReadLineHook != nil:
    return wizardReadLineHook(prompt, hidden, noHistory).strip
  try: wizardReadLine(editor, prompt, hidechars = hidden, noHistory = noHistory).strip
  except EOFError:
    stdout.write "\n"
    die "aborted", ExitConfig

# ---------- Provider wizard ----------

proc verifyModels(name, url, key: string; models: seq[string]): VerifyResult =
  ## Verify every candidate model in parallel — one thread per model —
  ## and paint the `verifying... ok/warnings/cancelled` status. Keeps
  ## the models that pass, warns about the ones that fail. A failed
  ## model is a warning, not a blocker: only an empty kept list (all
  ## failed, or the user cancelled before any result) fails the
  ## provider. Ctrl-C / ESC cancels via `wizardVerifyCancelHook`.
  hint "  verifying... ", resetStyle
  stdout.flushFile
  let n = models.len
  var oks: seq[bool] = newSeq[bool](n)
  var errs: seq[string] = newSeq[string](n)
  if wizardVerifyCancelHook == nil:
    # No cancel watcher (unit tests, non-tty): run inline.
    for i, m in models:
      var (family, version, variant) = knownGoodTags(name, m)
      if family == "": family = guessFamily(m)
      let prof = Profile(name: name & "." & m, url: url, key: key, model: m,
                         family: family, version: version, variant: variant)
      let (ok, err) = verifyProfile(prof)
      oks[i] = ok
      errs[i] = err
  else:
    # Worker threads can't capture locals; pass pointers to the shared
    # result arrays plus the per-model payload through the arg. The main
    # thread joins every worker before reading the arrays, so no lock is
    # needed beyond the `remaining` countdown the cancel watcher polls.
    type VerifyWorkerArg = object
      i: int
      m, name, url, key: string
      oks: ptr seq[bool]
      errs: ptr seq[string]
      remaining: ptr Atomic[int]
    var cancelled: Atomic[bool]
    var remaining: Atomic[int]
    remaining.store(n, moRelease)
    # NOTE: the Thread[T] var must sit at a stable address when
    # createThread is called — a `var th` whose value is then `add`ed to
    # a growable seq crashes the worker at startup (threadimpl reads the
    # handle by pointer). Pre-sized slots work.
    var waiters = newSeq[Thread[VerifyWorkerArg]](n)
    var started = 0
    var wasCancelled = false
    try:
      for i, m in models:
        createThread(waiters[i], proc(arg: VerifyWorkerArg) {.thread, nimcall.} =
          {.cast(gcsafe).}:
            try:
              var (family, version, variant) = knownGoodTags(arg.name, arg.m)
              if family == "": family = guessFamily(arg.m)
              let prof = Profile(name: arg.name & "." & arg.m, url: arg.url,
                                 key: arg.key, model: arg.m, family: family,
                                 version: version, variant: variant)
              let (ok, err) = verifyProfile(prof)
              arg.oks[][arg.i] = ok
              arg.errs[][arg.i] = err
            except CatchableError as e:
              arg.oks[][arg.i] = false
              arg.errs[][arg.i] = e.msg
            finally:
              discard arg.remaining[].fetchSub(1, moAcquireRelease)
        , VerifyWorkerArg(i: i, m: m, name: name, url: url, key: key,
                          oks: addr oks, errs: addr errs,
                          remaining: addr remaining))
        inc started
      let jobDone = proc(): bool {.closure.} =
        remaining.load(moAcquire) == 0
      let cancelJob = proc() {.closure.} =
        cancelled.store(true, moRelease)
      wasCancelled = wizardVerifyCancelHook(jobDone, cancelJob) or
                     cancelled.load(moAcquire)
    finally:
      if remaining.load(moAcquire) > 0:
        cancelled.store(true, moRelease)
      for i in 0 ..< started:
        joinThread(waiters[i])
    if wasCancelled:
      errLn "cancelled"
      return VerifyResult(cancelled: true)
  var kept: seq[string]
  var failed: seq[(string, string)]
  for i, m in models:
    if oks[i]: kept.add m
    else: failed.add (m, errs[i])
  if kept.len == n:
    stdout.styledWriteLine fgGreen, styleBright, "ok", resetStyle
  else:
    stdout.styledWriteLine fgYellow, styleBright,
      $kept.len & "/" & $n & " ok", resetStyle
    for (m, err) in failed:
      errLn "  warning: " & shortModel(m) & " failed: " & err
  VerifyResult(kept: kept, failed: failed)

proc printSupported() =
  var seen: seq[string]
  for combo in KnownGoodCombos:
    if combo.provider notin seen: seen.add combo.provider
  seen.sort(cmpIgnoreCase)
  subtleWriteLn(stdout, "  supported: " & seen.join(", "))
  subtleWriteLn(stdout, localPresetsLine())

proc openBrowserUrl(url: string) {.gcsafe.} =
  # The browser inherits our fds; Chrome-family startup chatter
  # (puffin patcher, OpenH264 reinit warnings) then lands mid-wizard on
  # the terminal and garbles the frame. Sink stdout+stderr for every
  # launcher; the URL is printed separately for manual copy.
  when defined(macosx):
    discard execShellCmd("open " & quoteShell(url) & " >/dev/null 2>&1")
  # "" is start's window-title arg; without it a quoted URL is swallowed
  # as the title and nothing opens.
  elif defined(windows):
    discard execShellCmd("start \"\" " & quoteShell(url))
  else:
    discard execShellCmd("xdg-open " & quoteShell(url) & " >/dev/null 2>&1 &")

proc fetchKeyFor(name, key: string): string =
  ## Key used for /models and verify. Empty-key oauth providers resolve
  ## through the subscription token store.
  if key != "": return key
  if subscriptionTokenForImpl != nil:
    let t = subscriptionTokenForImpl(name)
    if t != "": return t
  key

proc modelsListUrl(name, url: string): string =
  ## Where /models is fetched from for this provider. The chatgpt
  ## subscription token is only valid against the Codex backend; it 403s
  ## on api.openai.com.
  if chatgptProvider(name): auth_openai.CodexApiUrl
  else: url

proc ensureUniqueName(name: string) =
  for pr in activeProviders:
    if pr.name == name:
      errLn &"already configured as {name}"
      raise newException(minline.InputCancelled, "duplicate name")

proc runOauthLogin(
    signInHint: string,
    login: proc(openUrl: proc(url: string) {.gcsafe.},
                showUrl: proc(url: string) {.gcsafe.},
                cancelFlag: ptr Atomic[bool]): TokenSet,
    saveTokens: proc(ts: TokenSet)): string =
  ## Browser-OAuth runner shared by the subscription logins (SuperGrok,
  ## ChatGPT). Prints the authorize URL, opens the default browser, waits
  ## on the loopback callback on a worker thread so the main thread can
  ## still poll Ctrl-C / ESC via `wizardVerifyCancelHook` (the input
  ## thread is parked between wizard prompts). Returns "oauth" on success
  ## (tokens stored via `saveTokens`). Raises InputCancelled on
  ## failure/cancel.
  hintLn signInHint, resetStyle
  hintLn "  waiting for browser callback (Ctrl-C or Esc to cancel)", resetStyle
  # `login` rides into the worker through the arg record: a thread proc
  # cannot capture the enclosing proc's params.
  type OauthWorkerArg = object
    cancel: ptr Atomic[bool]
    ts: ptr TokenSet
    err: ptr string
    done: ptr Atomic[bool]
    login: proc(openUrl: proc(url: string) {.gcsafe.},
                showUrl: proc(url: string) {.gcsafe.},
                cancelFlag: ptr Atomic[bool]): TokenSet
  var cancel: Atomic[bool]
  var done: Atomic[bool]
  var ts: TokenSet
  var err = ""
  var th: Thread[OauthWorkerArg]
  var started = false
  var wasCancelled = false
  try:
    createThread(th, proc(arg: OauthWorkerArg) {.thread, nimcall.} =
      {.cast(gcsafe).}:
        try:
          arg.ts[] = arg.login(
            openUrl = openBrowserUrl,
            showUrl = proc(url: string) {.gcsafe.} =
              # Worker prints once listen is up; one-shot line, no lock needed.
              hintLn &"  open {url}", resetStyle
              stdout.flushFile,
            cancelFlag = arg.cancel)
        except oauth.OAuthError as e:
          arg.err[] = e.msg
        except CatchableError as e:
          arg.err[] = e.msg
        finally:
          arg.done[].store(true, moRelease)
    , OauthWorkerArg(cancel: addr cancel, ts: addr ts, err: addr err,
                     done: addr done, login: login))
    started = true
    let jobDone = proc(): bool {.closure.} =
      done.load(moAcquire)
    let cancelJob = proc() {.closure.} =
      cancel.store(true, moRelease)
    if wizardVerifyCancelHook != nil:
      wasCancelled = wizardVerifyCancelHook(jobDone, cancelJob) or
                     cancel.load(moAcquire)
    else:
      while not done.load(moAcquire):
        sleep(50)
      wasCancelled = cancel.load(moAcquire)
  finally:
    if not done.load(moAcquire):
      cancel.store(true, moRelease)
    if started:
      joinThread(th)
  if wasCancelled:
    errLn "  login cancelled"
    raise newException(minline.InputCancelled, "oauth cancelled")
  if err != "":
    errLn "  login failed: ", err
    raise newException(minline.InputCancelled, "oauth failed")
  saveTokens(ts)
  hintLn "  signed in", resetStyle
  "oauth"

proc xaiOauthLogin*(): string =
  ## SuperGrok browser login against auth.x.ai.
  runOauthLogin("  sign in with your SuperGrok / X Premium+ account",
    auth_xai.loginBrowser, auth_xai.storeTokens)

proc chatgptOauthLogin*(): string =
  ## ChatGPT Plus/Pro browser login against auth.openai.com (the Codex
  ## CLI public client).
  runOauthLogin("  sign in with your ChatGPT Plus/Pro account",
    auth_openai.loginBrowser, auth_openai.storeTokens)

proc claudeOauthLogin*(): string =
  ## Claude Pro/Max browser login against claude.ai (the Claude Code
  ## public client; PKCE with the verifier echoed as state).
  runOauthLogin("  sign in with your Claude Pro / Max account",
    auth_anthropic.loginBrowser, auth_anthropic.storeTokens)

proc oauthLoginFor*(name: string): string =
  ## A subscription twin's browser login by provider name, shared by the
  ## add and edit wizards. `wizardOauthLoginHook` substitutes the browser
  ## flow in tests.
  if wizardOauthLoginHook != nil:
    return wizardOauthLoginHook(name)
  case name.toLowerAscii
  of "supergrok": xaiOauthLogin()
  of "chatgpt": chatgptOauthLogin()
  of "claudecode": claudeOauthLogin()
  else:
    errLn "no browser login for " & name
    raise newException(minline.InputCancelled, "not a login twin")

proc readFirstProviderField(editor: var minline.LineEditor): string =
  ## First wizard field: catalog name, URL, API key, or a subscription
  ## login (`supergrok`, `chatgpt`, `claudecode`). Regular
  ## mode takes a known-good provider name or an API key; URLs are
  ## experimental-only. The field echoes as typed unless the buffer reads
  ## as a key (`echoMasksAsKey`): recognized prefixes mask from the first
  ## character, unrecognized secrets once they outgrow provider names.
  let prevCb = editor.completionCallback
  editor.completionCallback = proc(ed: LineEditor): seq[string] =
    wizardProviderCandidates()
  let prevMask = editor.maskWhen
  editor.maskWhen = echoMasksAsKey
  let label =
    if experimentalEnabled: "  provider, url, or api key: "
    else: "  provider or api key: "
  result = readRequired(editor, label)
  editor.completionCallback = prevCb
  editor.maskWhen = prevMask

proc readProviderForKey(editor: var minline.LineEditor): string =
  ## Owner name for an api key whose prefix nobody recognizes (z.ai keys
  ## carry no prefix at all). Same candidate set as the first field minus
  ## the subscription logins — a key cannot belong to those.
  let prevCb = editor.completionCallback
  editor.completionCallback = proc(ed: LineEditor): seq[string] =
    if experimentalEnabled:
      for (n, _) in ProviderCatalog: result.add n
    else:
      for combo in KnownGoodCombos:
        if combo.provider notin result: result.add combo.provider
    sort(result, cmpIgnoreCase)
  defer: editor.completionCallback = prevCb
  readRequired(editor, "  provider for this key: ")

const BedrockRegions* = [
  "af-south-1", "ap-east-1", "ap-northeast-1", "ap-northeast-2",
  "ap-northeast-3", "ap-south-1", "ap-south-2", "ap-southeast-1",
  "ap-southeast-2", "ap-southeast-3", "ap-southeast-4", "ap-southeast-5",
  "ap-southeast-7", "ca-central-1", "ca-west-1", "eu-central-1",
  "eu-central-2", "eu-north-1", "eu-south-1", "eu-south-2", "eu-west-1",
  "eu-west-2", "eu-west-3", "il-central-1", "me-central-1", "me-south-1",
  "sa-east-1", "us-east-1", "us-east-2", "us-gov-east-1",
  "us-gov-west-1", "us-west-1", "us-west-2",
]
  ## Amazon regions where Bedrock's OpenAI-compatible endpoint is
  ## offered. The wizard's region field tab-completes this list and
  ## rejects anything else (the host builder assumes `.amazonaws.com`,
  ## so the cn partitions' `.amazonaws.com.cn` are out by construction).

proc promptLocalFamily(editor: var minline.LineEditor,
                       current = ""): string =
  ## Optional prompt family for a local/LAN provider. Enter keeps an
  ## existing family or selects `"other"` for a new provider; a custom
  ## name only selects the prompt override file `.3code/<family>.txt`,
  ## while a built-in name also picks that family's tools and wire knobs.
  let suggested = if current != "": current else: "other"
  hintLn "  family: optional; .3code/<family>.txt overrides the prompt",
    resetStyle
  hintLn "  " & localDefaultsLine(), resetStyle
  while true:
    let entered = readOptional(editor, &"  family [{suggested}]  : ").toLowerAscii
    if entered == "": return suggested
    if validFamilyName(entered): return entered
    errLn "family must be one filename component (letters, digits, . _ -)"

proc recordLocalContextWindowsHint(name, url, key: string;
    models: seq[string]): string =
  ## Best-effort metadata probe for a local/LAN provider. Records any
  ## detected window as a model-scoped [params] entry (an explicit
  ## [params] context-window still wins) and returns the hint line, or
  ## "" when the server advertises nothing.
  if not isLocalUrl(url) or models.len == 0: return ""
  let detected = fetchLocalContextWindows(url, key, models)
  let recorded = recordDetectedContextWindows(name, models, detected)
  if recorded.len == 0: return ""
  var parts: seq[string]
  for (m, w) in recorded:
    parts.add m & "=" & $w
  "  context window: " & parts.join(", ")

proc promptNewProvider*(editor: var minline.LineEditor,
                        prefilled = ""): ProviderRec =
  # A prefilled first field (`:provider add <entry>`) already answers the
  # provider-or-key question; printing the supported list on top is noise.
  if prefilled == "":
    printSupported()
    stdout.write "\n"
  let entry =
    if prefilled != "":
      # `:provider add <entry>` carries the first field on the command
      # line. The prompt's `onSubmit` already logged the full command
      # line to history; when the entry reads as an api key, scrub the
      # secret out of the history file.
      if inferProvider(prefilled) != "":
        editor.historyRemove(":provider add " & prefilled)
      prefilled
    else:
      readFirstProviderField(editor)
  var key = ""
  var auth = ""
  var name, url: string
  let entryLower = entry.toLowerAscii
  let isUrl = entry.startsWith("http://") or entry.startsWith("https://")
  let inferredFromKey = inferProvider(entry)

  if entryLower == "supergrok" or entryLower == "chatgpt" or
     entryLower == "claudecode":
    # Subscription login: browser OAuth against the provider's auth
    # host. Named `supergrok`/`chatgpt`/`claudecode` so an
    # API-key `xai`/`openai`/`google`/`anthropic` can sit beside it.
    ensureUniqueName(entryLower)
    auth = oauthLoginFor(entryLower)
    key = ""
    name = entryLower
    url =
      if entryLower == "claudecode": auth_anthropic.ClaudeApiUrl
      else: catalogUrl(canonicalKnownGoodProvider(name))
    if subscriptionTokenForImpl == nil:
      # Startup normally installs the combined resolver; cover bare-UI
      # entry points with the same chain.
      subscriptionTokenForImpl = proc(provider: string): string {.closure.} =
        result = auth_xai.subscriptionTokenFor(provider)
        if result == "":
          result = auth_openai.subscriptionTokenFor(provider)
        if result == "":
          result = auth_anthropic.subscriptionTokenFor(provider)
    if extraHeadersImpl == nil:
      extraHeadersImpl = chatgptExtraHeaders
    api.codexModelsHook = auth_openai.fetchCodexModels
    api.bearerHook = subscriptionBearer
    api.extraHeadersHook = extraHeadersFor
  elif localPresetUrl(entryLower) != "":
    # Local server preset (ollama, lmstudio, vllm, llamacpp): the second
    # provider category, supported and ungated, no api key (the
    # placeholder bearer stands in). The preset name is the provider name.
    name = entryLower
    url = localPresetUrl(name)
    key = LocalKeyDefault
    ensureUniqueName(name)
  elif isUrl:
    url = entry.strip(chars = {'/', ' '})
    # A local/LAN url is the second provider category: supported and
    # ungated, and it needs no api key (the placeholder bearer stands in).
    let local = isLocalUrl(url)
    if not experimentalEnabled and not local:
      hintLn "  custom urls need --experimental", resetStyle
      raise newException(minline.InputCancelled, "")
    let presetName = localPresetNameForUrl(url)
    let suggested =
      if presetName != "": presetName else: defaultNameFromUrl(url)
    let namePrompt =
      if suggested == "": "  name                 : "
      else: &"  name [{suggested}]     : "
    name = readOptional(editor, namePrompt)
    if name == "": name = suggested
    if name == "":
      errLn "name required"
      raise newException(minline.InputCancelled, "name required")
    ensureUniqueName(name)
    if local: key = LocalKeyDefault
    else:
      key = readRequired(editor, "  api key              : ", hidden = true)
  elif inferredFromKey != "":
    # API keys are not unique across providers; only the name is.
    if not experimentalEnabled and curatedFor(inferredFromKey).len == 0:
      errLn "key prefix not recognized; enter a provider name or url"
      raise newException(minline.InputCancelled, "unknown key")
    name = inferredFromKey
    url = catalogUrl(inferredFromKey)
    key = entry
    ensureUniqueName(name)
    hintLn "  detected: ", resetStyle, name, GreyFg, " -> ", url, Reset
  else:
    # Catalog / known-good provider name. Ask for the key next — unless the
    # entry is a long single token no catalog knows: an api key whose
    # prefix nobody recognizes (z.ai keys have none). Ask which provider
    # owns it instead of erroring out or naming the provider after the key.
    name = entryLower
    let knownName = curatedFor(name).len > 0 or catalogUrl(name) != ""
    if not knownName and looksLikeApiKey(entry):
      name = readProviderForKey(editor).toLowerAscii
      key = entry
      # The command line carried the secret; scrub it like the recognized
      # prefixes do at the top of this proc.
      if prefilled != "":
        editor.historyRemove(":provider add " & prefilled)
    elif not knownName and not experimentalEnabled:
      hintLn &"  unknown provider '{entry}'; enable --experimental for custom",
        resetStyle
      raise newException(minline.InputCancelled, "")
    if not experimentalEnabled and curatedFor(name).len == 0:
      hintLn &"  unknown provider '{name}'; enable --experimental for custom",
        resetStyle
      raise newException(minline.InputCancelled, "")
    # Known-good names (e.g. `kilocode` for `kilo`) are not necessarily
    # in the URL catalog; fall back to the canonical twin so the wizard
    # still wires up a default url.
    url = catalogUrl(name)
    if url == "": url = catalogUrl(canonicalKnownGoodProvider(name))
    ensureUniqueName(name)
    if name == "bedrock" and not experimentalEnabled:
      # bedrock's OpenAI-compatible endpoint is region-shaped and the
      # bearer keys are minted per region; the region picks the host.
      hintLn "  bedrock: bedrock-runtime.<region>.amazonaws.com (e.g. us-west-2)",
        resetStyle
      let prevRegionCb = editor.completionCallback
      editor.completionCallback = proc(ed: LineEditor): seq[string] =
        @BedrockRegions
      var region = ""
      while true:
        region = readRequired(editor, "  region               : ")
          .strip(chars = Whitespace + {'/', '.'}).toLowerAscii
        if region in BedrockRegions: break
        hintLn &"  '{region}' is not an Amazon Bedrock region; tab completes the list",
          resetStyle
      editor.completionCallback = prevRegionCb
      url = "https://bedrock-runtime." & region &
        ".amazonaws.com/openai/v1"
    elif name == "platte" and not experimentalEnabled:
      # platte hosts one endpoint per user; the username is the first
      # host label. Experimental users type the full url instead.
      hintLn "  platte: https://<username>.on.platte.ai/api/v1", resetStyle
      let user = readRequired(editor, "  username             : ")
        .strip(chars = Whitespace + {'/', '.'})
      url = "https://" & user.toLowerAscii & ".on.platte.ai/api/v1"
    elif experimentalEnabled and url == "":
      url = readRequired(editor, "  api base url         : ")
        .strip(chars = {'/', ' '})
    elif experimentalEnabled:
      let urlEntry = readOptional(editor, &"  url [{url}]     : ")
        .strip(chars = {'/', ' '})
      if urlEntry != "": url = urlEntry
    if name == "xai":
      hintLn "  for subscription login, enter supergrok", resetStyle
    elif name == "openai":
      hintLn "  for subscription login, enter chatgpt", resetStyle
    elif name == "anthropic":
      hintLn "  for subscription login, enter claudecode", resetStyle
    if key == "":
      key = readRequired(editor, "  api key              : ", hidden = true)

  if not experimentalEnabled and not isLocalUrl(url):
    let curated = curatedFor(name)
    let offered = sortModelsForDisplay(name, curated)
    for m in offered:
      hintLn "    ", resetStyle, shortModel(m)
    if curated.len == 0:
      # Provider not in known‑good list; give a clear hint.
      hintLn &"  provider {name} not known‑good; enable --experimental to use it", resetStyle
      raise newException(minline.InputCancelled, "")
    let lookup = shortToFull(curated)
    var prev = offered.mapIt(shortModel(it)).join(" ")
    let prevCb = editor.completionCallback
    editor.completionCallback = proc(ed: LineEditor): seq[string] =
      for m in offered: result.add shortModel(m)
    defer: editor.completionCallback = prevCb
    while true:
      let entered = readOptional(editor, &"  models [{prev}]  : ")
      let raw = if entered == "": prev else: entered
      let rawModels = splitModels(raw)
      var models: seq[string]
      var unknown: seq[string]
      for rm in rawModels:
        let resolved = lookup.getOrDefault(rm, rm)
        if resolved in curated:
          models.add resolved
        else:
          unknown.add rm
      if models.len == 0:
        errLn "need at least one model"
      elif unknown.len > 0:
        errLn "unknown known-good model: " & unknown.join(", ")
        prev = models.mapIt(shortModel(it)).join(" ")
      else:
        # Registry-trusted: no verification ping. A bad key surfaces on
        # the first turn instead.
        return ProviderRec(name: name, url: url, key: key, auth: auth,
                           models: models)
  hint "  fetching models...   ", resetStyle
  stdout.flushFile
  # Local servers own their model ids: the server decides what it serves,
  # so the offer is the raw list (no curated aliasing, no normalizing
  # twin-collapse) and every entered id is stored verbatim.
  let local = isLocalUrl(url)
  let (available, fetchErr) = fetchModels(modelsListUrl(name, url), fetchKeyFor(name, key))
  # One model under two spellings (mistral serves `glm-5-2` and
  # `zai-glm-5-2`) collapses to one offer. preferCurated first so the
  # surviving twin is the curated wire id the known-good pre-fill
  # matches against.
  var offered = available.sorted
  if not local: preferCurated(name, offered)
  let sortedAvailable =
    if local: dedupModelsExact(offered)
    else: sortModelsForDisplay(name, dedupModels(offered))
  let lookup =
    if local: initTable[string, string]()
    else: shortToFull(sortedAvailable)
  let shown = proc(m: string): string =
    if local: m else: shortModel(m)
  if fetchErr.len > 0:
    errLn "unavailable — ", fetchErr
  elif sortedAvailable.len == 0:
    hintLn "unavailable — enter manually", resetStyle
  else:
    hintLn &"{sortedAvailable.len} available", resetStyle
    for m in sortedAvailable:
      hintLn "    ", resetStyle, shown(m)
  let prevCb = editor.completionCallback
  editor.completionCallback = proc(ed: LineEditor): seq[string] =
    for m in sortedAvailable: result.add shown(m)
  defer: editor.completionCallback = prevCb
  # Pre-populate with known-good models for this provider, in the same
  # family-sorted order the offer list was printed in.
  var knownGoodInit: seq[string]
  if not local:
    for avail in sortedAvailable:
      if knownGoodFamily(name, avail) != "":
        knownGoodInit.add shortModel(avail)
  var prev = knownGoodInit.join(" ")
  while true:
    let prompt =
      if prev == "": "  models (space-sep.)  : "
      else: &"  models [{prev}]  : "
    let entered = readOptional(editor, prompt)
    let raw = if entered == "": prev else: entered
    let rawModels = if local: splitModelsExact(raw) else: splitModels(raw)
    # Resolve each entered name (short or full) to its full id using the
    # fetched list. If the user typed a short name, `lookup` resolves it;
    # if they typed a full id that was in the list, it passes through
    # unchanged; unknown names are kept as-is.
    var models: seq[string]
    for rm in rawModels:
      models.add lookup.getOrDefault(rm, rm)
    # Listed-but-unserved ids (see preferCurated).
    if not local: preferCurated(name, models)
    if models.len == 0:
      errLn "need at least one model"
      continue
    let res =
      if local:
        # Local models are the user's responsibility and a cold load can
        # take tens of seconds: accept the list without a 1-token ping.
        VerifyResult(kept: models)
      else:
        verifyModels(name, url, key, models)
    if res.cancelled:
      raise newException(minline.InputCancelled, "cancelled by user")
    if res.kept.len > 0:
      if local:
        let cwLine = recordLocalContextWindowsHint(name, url, key, res.kept)
        if cwLine != "": hintLn cwLine, resetStyle
      let family = if local: promptLocalFamily(editor) else: ""
      return ProviderRec(name: name, url: url, key: key, auth: auth,
                         models: res.kept, family: family)
    prev = models.mapIt(shortModel(it)).join(" ")
    let choice = readOptional(editor,
      "  [enter]=retry models, k=re-enter key, c=cancel : ").toLowerAscii
    if choice == "k":
      key = readRequired(editor,
        "  api key              : ", hidden = true)
    elif choice == "c":
      raise newException(minline.InputCancelled, "cancelled by user")

proc exactLookup(models: seq[string]): Table[string, string] =
  ## Identity map: a local/LAN server owns its model ids, so a typed id
  ## resolves to itself and nothing else (no short-name aliasing).
  for m in models:
    result[m] = m

proc offeredModels(name, url, key, label: string): seq[string] =
  ## Everything the wizard would offer right now: the curated known-good
  ## registry in regular mode (offline; new releases grow it), the live
  ## /models endpoint under --experimental, twin-collapsed onto curated
  ## wire ids like the wizard's offered list, or — for a local/LAN server,
  ## which is its own registry — the live list with ids verbatim.
  ## `label` prefixes the fetching hint when several providers fetch in a
  ## row (`:provider new` over all configured providers).
  let local = isLocalUrl(url)
  if not experimentalEnabled and not local:
    return curatedFor(name)
  if label != "":
    hint &"  {label}: ", resetStyle
  hint "fetching models...   ", resetStyle
  stdout.flushFile
  let (available, fetchErr) = fetchModels(modelsListUrl(name, url),
                                         fetchKeyFor(name, key))
  if fetchErr.len > 0:
    errLn "unavailable — ", fetchErr
  elif available.len == 0:
    hintLn "  unavailable — enter manually", resetStyle
  # Decision models an endpoint lists (OpenRouter serves `typesafe/jev`)
  # stay out of the turn-model catalog: they are verifiers, reachable
  # only through `:verifier`.
  var offered = available.filterIt(not isDecisionModel(it)).sorted
  if local:
    # The user is responsible for the local weights, so every id the
    # server lists is offered as spelled: no curated aliasing, no
    # normalized collapsing.
    return dedupModelsExact(offered)
  preferCurated(name, offered)
  dedupModels(offered)

proc promptModelsSelection(editor: var minline.LineEditor, name, url,
                           key: string, current: seq[string]): seq[string] =
  ## The wizard's models field, shared by `:provider edit` (after its
  ## name/url/key prompts) and `:provider update` (which asks nothing
  ## else): prints the offered list, reads a space-separated selection
  ## with `current` as the enter-to-keep default, and verifies each pick
  ## with a one-token call under --experimental. A local/LAN server is
  ## offered live with its ids verbatim and never pinged (cold loads take
  ## tens of seconds; the user owns the weights). Retries the field on
  ## empty/unknown picks or an all-fail verification.
  # Experimental mode offers the full /models endpoint output; regular
  # mode trusts the known-good registry, not /models: endpoints
  # routinely list stale ids (or omit live ones). A local/LAN server is
  # its own registry: always live, ids verbatim.
  let local = isLocalUrl(url)
  let curated = curatedFor(name)
  let sortedAvailable =
    if local:
      offeredModels(name, url, key, "")
    elif experimentalEnabled:
      sortModelsForDisplay(name, offeredModels(name, url, key, ""))
    else:
      if curated.len == 0:
        hintLn "  no known-good models for this provider; enable --experimental",
          resetStyle
      sortModelsForDisplay(name, curated)
  let prevCb = editor.completionCallback
  editor.completionCallback = proc(ed: LineEditor): seq[string] =
    if local: sortedAvailable
    else: sortedAvailable.mapIt(shortModel(it))
  defer: editor.completionCallback = prevCb
  if sortedAvailable.len > 0:
    hintLn &"  {sortedAvailable.len} available", resetStyle
    for m in sortedAvailable:
      hintLn "    ", resetStyle, (if local: m else: shortModel(m))
  # Resolve short names against the offered list; unknown names pass
  # through as-is (full id entered by the user).
  let lookup =
    if local: exactLookup(sortedAvailable)
    else: shortToFull(sortedAvailable)
  var chosen = current
  while true:
    let prefill =
      if local: chosen.join(" ")
      else: chosen.mapIt(shortModel(it)).join(" ")
    let entered = readOptional(editor, &"  models [{prefill}]  : ")
    if entered != "":
      chosen = if local: splitModelsExact(entered) else: splitModels(entered)
    var models = chosen.mapIt(lookup.getOrDefault(it, it))
    # Same listed-but-unserved guard as the add wizard.
    if not local: preferCurated(name, models)
    if not experimentalEnabled and not local:
      # Regular mode trusts the curated list only; free-text model ids
      # are experimental. Unknown names re-prompt like the add wizard.
      var unknown: seq[string]
      for m in models:
        if m notin curated: unknown.add m
      if unknown.len > 0:
        errLn "unknown known-good model: " & unknown.join(", ")
        continue
    if models.len == 0:
      errLn "need at least one model"
      continue
    if not experimentalEnabled or local:
      # Registry-trusted (or the user's own local weights): no
      # verification ping. A bad key surfaces on the first turn instead.
      if local:
        let cwLine = recordLocalContextWindowsHint(name, url, key, models)
        if cwLine != "": hintLn cwLine, resetStyle
      return models
    let res = verifyModels(name, url, key, models)
    if res.cancelled:
      raise newException(minline.InputCancelled, "cancelled by user")
    if res.kept.len > 0:
      return res.kept
    chosen = models

proc promptEditProvider*(editor: var minline.LineEditor,
                        existing: ProviderRec): ProviderRec =
  hintLn &"  editing '{existing.name}' (enter to keep; Ctrl-C or Esc clears line, empty line aborts)",
    resetStyle
  while true:
    let newName = readOptional(editor,
      &"  name [{existing.name}]  : ")
    let name = if newName == "": existing.name else: newName
    if name != existing.name:
      var clash = false
      for pr in activeProviders:
        if pr.name != existing.name and pr.name == name:
          clash = true
          break
      if clash:
        errLn &"name already used: {name}"
        continue
    let existingLocal = isLocalUrl(existing.url)
    let url =
      if not experimentalEnabled and not existingLocal:
        existing.url
      else:
        let newUrl = readOptional(editor,
          &"  url [{existing.url}]  : ").strip(chars = {'/', ' '})
        let candidate = if newUrl == "": existing.url else: newUrl
        if not experimentalEnabled and not isLocalUrl(candidate):
          hintLn "  custom urls need --experimental", resetStyle
          raise newException(minline.InputCancelled, "")
        candidate
    let local = isLocalUrl(url)
    # Subscription twins (supergrok, chatgpt, claudecode)
    # authenticate with a login token from the auth store, not an api
    # key: no key field. Renewal is the optional browser re-login here;
    # a dead grant surfaces "re-login: :provider edit <name>" on use.
    let key =
      if existing.auth == "oauth":
        let relogin = readOptional(editor,
          "  re-login [enter = keep, y = browser] : ")
        if relogin.toLowerAscii.startsWith("y"):
          discard oauthLoginFor(existing.name)
        existing.key
      elif local:
        # A local/LAN server needs no api key: no key field. Keep an
        # existing local provider's key; a cloud key from a remote
        # provider never moves to a local server (placeholder stands in).
        if existingLocal: existing.key else: LocalKeyDefault
      else:
        let keep = if existingLocal: "" else: existing.key
        let newKey = readOptional(editor,
          "  api key [keep existing] : ", hidden = true)
        if newKey == "": keep else: newKey
    if existing.auth != "oauth" and not local and key == "":
      errLn "api key required"
      continue
    let models = promptModelsSelection(editor, name, url, key,
                                       existing.models)
    let family =
      if local: promptLocalFamily(editor, existing.family)
      else: existing.family
    var updated = ProviderRec(name: name, url: url, key: key,
                              auth: existing.auth, models: models,
                              family: family,
                              reasoning: existing.reasoning,
                              reasonings: existing.reasonings,
                              tier: existing.tier,
                              tiers: existing.tiers,
                              currentModel: existing.currentModel)
    updated.ensureLocalKey()
    return updated

proc persistCurrent() =
  ## Flush the config and the per-directory sticky current, so a
  ## `:provider` / `:model` switch lands back where this directory left it
  ## on the next start. The switch lives in this directory's store only:
  ## the config write keeps the global floor `current` (see the merge in
  ## writeConfigFile), so no other directory inherits it. Skipped when
  ## current is empty (no providers left): a stale dir file simply fails
  ## to resolve and falls back to global.
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  if activeCurrent != "":
    saveDirCurrent(safeCwd(), activeCurrent)

proc bootstrapProvider*(editor: var minline.LineEditor): Profile =
  stdout.styledWriteLine fgMagenta,
    "no provider configured, let's add one. (Ctrl-C to abort; Esc clears line)",
    resetStyle
  let prov = try: promptNewProvider(editor)
             except minline.InputCancelled:
               die "aborted", ExitConfig
  activeProviders.add prov
  activeCurrent = prov.name & "." & firstModel(prov)
  setCurrentModel(prov.name, firstModel(prov))
  persistCurrent()
  hintLn &"  saved to {configPath()}", resetStyle
  # The wizard's last `wizardReadLine` left `inputModalActive` held so
  # the input thread could not race these post-writes; release it now that
  # the config write and the "saved to" line have flushed, matching the
  # `wizardFinish` the main loop calls after a `:provider` cdModal command.
  wizardFinish()
  buildProfile(activeCurrent, activeProviders, "")

# ---------- Provider / model commands ----------

proc cmdProviderList(prof: Profile): string =
  if activeProviders.len == 0:
    return hintLnS("no providers")
  let shown = selectableProviders()
  if shown.len == 0:
    return hintLnS("no providers allowed here ([settings] limitproviders)")
  let curName = if prof.name == "": "" else: prof.name.split('.')[0]
  for pr in shown:
    let current = pr.name == curName
    # Only the current provider names a model: the live one, bright.
    # What a switch to another provider would land on is a convenience,
    # not worth the visual noise on every line.
    if current and pr.models.len > 0:
      result.add pr.name & "  " & BrightWhiteFg &
        "[" & (if isLocalProvider(pr): prof.model else: shortModel(prof.model)) &
        "]" & Reset & "\r\n"
    elif not experimentalEnabled and not isLocalProvider(pr) and
        not hasKnownGoodModel(pr):
      result.add GreyFg & pr.name & Reset & "\r\n"
    else:
      result.add hintLnS(pr.name)
  # The verb vocabulary rides the listing: a user staring at a dead
  # key lands here first, and the names alone teach no way back to
  # `:provider edit <name>`.
  result.add hintLnS(GreyFg &
    "  verbs: add edit update new pull rm  " &
    "(edit <name> re-enters its key or renews a login)" & Reset)

proc cmdProviderSelect(target: string, prof: var Profile): string =
  var prov: ProviderRec
  var found = false
  for pr in activeProviders:
    if pr.name == target:
      prov = pr
      found = true
      break
  if not found:
    return errLnS(&"unknown provider: {target}")
  if not providerAllowed(target):
    return errLnS(&"provider {target} is not allowed here " &
      "([settings] limitproviders)")
  if prov.models.len == 0:
    return errLnS(&"provider {target} has no models")
  # Sticky models: land on this provider's last-used model, not its first.
  let model = rememberedModel(prov)
  let newCurrent = prov.name & "." & model
  let candidate = buildProfile(newCurrent, activeProviders, "")
  setCurrentModel(prov.name, model)
  activeCurrent = newCurrent
  prof = candidate
  persistCurrent()
  result = profileLinesS(prof)
  if not gateExperimental(candidate):
    result.add errLnS(experimentalGateText(candidate))
  if privateMode and not privateAllowed(candidate):
    result.add errLnS(privateGateText(candidate))

proc cmdProviderAdd(editor: var minline.LineEditor, prof: var Profile,
                    prefilled = ""): string =
  # Cancel propagates from `wizardReadLine` through `promptNewProvider`
  # back to `handleCommandResult`, which turns it into an empty
  # `cdModal` return. No message, no state change — the prompt is
  # repainted by the input thread's cancel handler before we get
  # here.
  let prov = promptNewProvider(editor, prefilled)
  activeProviders.add prov
  if activeCurrent == "":
    activeCurrent = prov.name & "." & firstModel(prov)
    setCurrentModel(prov.name, firstModel(prov))
  persistCurrent()
  if prof.name == "":
    prof = buildProfile(activeCurrent, activeProviders, "")
  hintLnS(&"added {prov.name}") & profileLinesS(prof)

proc applyProviderUpdate(target: string, updated: ProviderRec,
                         prof: var Profile) =
  ## Commit a rewritten provider rec: reconcile the sticky current when
  ## the edited provider is the active one (keep the live model if it
  ## survived the edit, else the provider's remembered default), then
  ## flush config and dir-sticky state.
  let curName = if activeCurrent == "": "" else: activeCurrent.split('.')[0]
  if curName == target:
    let wantedModel = prof.model
    let model =
      if updated.findModel(wantedModel) >= 0: wantedModel
      else: rememberedModel(updated)
    activeCurrent = updated.name & "." & model
    setCurrentModel(updated.name, model)
    prof = buildProfile(activeCurrent, activeProviders, "")
  persistCurrent()

proc cmdProviderEdit(target: string, editor: var minline.LineEditor,
                     prof: var Profile): string =
  let idx = providerIndex(target)
  if idx < 0:
    return errLnS(&"unknown provider: {target}")
  let updated = promptEditProvider(editor, activeProviders[idx])
  activeProviders[idx] = updated
  applyProviderUpdate(target, updated, prof)
  hintLnS(&"updated {target}")

proc cmdProviderUpdate(target: string, editor: var minline.LineEditor,
                       prof: var Profile): string =
  # The models-only corner of the edit wizard: same offered list and
  # verification, but name, url, key, and auth pass through untouched.
  let idx = providerIndex(target)
  if idx < 0:
    return errLnS(&"unknown provider: {target}")
  let existing = activeProviders[idx]
  hintLn &"  updating models for '{existing.name}' (key unchanged; enter to keep)",
    resetStyle
  let models = promptModelsSelection(editor, existing.name, existing.url,
                                     existing.key, existing.models)
  var updated = existing
  updated.models = models
  activeProviders[idx] = updated
  applyProviderUpdate(target, updated, prof)
  hintLnS(&"updated {target}")

proc cmdProviderNew(target: string): string =
  ## Models the provider serves that its stored config doesn't list
  ## yet — the curated registry's growth since the provider was
  ## configured (regular mode), the endpoint's current output minus the
  ## stored list (--experimental), or a local/LAN server's live list
  ## (ids verbatim). No target: every provider.
  var targets: seq[ProviderRec]
  if target != "":
    let idx = providerIndex(target)
    if idx < 0:
      return errLnS(&"unknown provider: {target}")
    targets = @[activeProviders[idx]]
  else:
    targets = activeProviders
  if targets.len == 0:
    return hintLnS("no providers")
  var anyNew = false
  for pr in targets:
    let local = isLocalProvider(pr)
    let offered = offeredModels(pr.name, pr.url, pr.key, pr.name)
    let newOnes =
      if local: offered.filterIt(it notin pr.models)
      else: offered.filterIt(pr.findModel(it) < 0)
    if newOnes.len == 0: continue
    anyNew = true
    result.add hintLnS(&"{pr.name}  {newOnes.len} new")
    for m in newOnes:
      result.add hintLnS("    " & (if local: m else: shortModel(m)))
  if not anyNew:
    result.add hintLnS("no new models")

proc cmdProviderPull(target: string, models: seq[string],
                     prof: var Profile): string =
  ## Append the models `:provider new` shows to the stored list. Bare:
  ## every provider takes all of its new models. With a provider name:
  ## just that one, or with explicit model names only those (short or
  ## full ids, resolved against the offered list like the wizard's
  ## models field). Nothing is removed; the wizard-entered order of the
  ## existing list is kept, new models append in offered order.
  ## Verification under --experimental follows the wizard: only models
  ## whose one-token ping passes land in the config. A local/LAN server's
  ## ids are taken verbatim and never pinged.
  var idxs: seq[int]
  if target != "":
    let idx = providerIndex(target)
    if idx < 0:
      return errLnS(&"unknown provider: {target}")
    idxs = @[idx]
  else:
    if activeProviders.len == 0:
      return hintLnS("no providers")
    for i in 0 ..< activeProviders.len: idxs.add i
  var anyAdded = false
  for idx in idxs:
    let pr = activeProviders[idx]
    let local = isLocalProvider(pr)
    let offered = offeredModels(pr.name, pr.url, pr.key, pr.name)
    var picks: seq[string]
    if models.len > 0:
      let lookup =
        if local: exactLookup(offered)
        else: shortToFull(offered)
      picks = models.mapIt(lookup.getOrDefault(it, it))
      if not local: preferCurated(pr.name, picks)
      if not experimentalEnabled and not local:
        # Regular mode trusts the curated list only; free-text model
        # ids are experimental, same guard as the wizards.
        var unknown: seq[string]
        for m in picks:
          if m notin offered: unknown.add m
        if unknown.len > 0:
          return errLnS("unknown known-good model: " & unknown.join(", "))
    else:
      picks =
        if local: offered.filterIt(it notin pr.models)
        else: offered.filterIt(pr.findModel(it) < 0)
    # Already-stored names (lenient match, same as :model) skip; a
    # named repeat collapses through dedupModels. Local ids are exact.
    var fresh: seq[string]
    for m in picks:
      if (if local: m in pr.models else: pr.findModel(m) >= 0): discard
      else: fresh.add m
    fresh = if local: dedupModelsExact(fresh) else: dedupModels(fresh)
    var kept = fresh
    if experimentalEnabled and not local and fresh.len > 0:
      let res = verifyModels(pr.name, pr.url, pr.key, fresh)
      if res.cancelled:
        raise newException(minline.InputCancelled, "cancelled by user")
      kept = res.kept
    if kept.len == 0: continue
    if local:
      let cwLine = recordLocalContextWindowsHint(pr.name, pr.url, pr.key, kept)
      if cwLine != "": result.add hintLnS(cwLine)
    var updated = pr
    updated.models.add kept
    activeProviders[idx] = updated
    applyProviderUpdate(pr.name, updated, prof)
    anyAdded = true
    result.add hintLnS(&"{pr.name}  +{kept.len}  " &
      kept.mapIt(if local: it else: shortModel(it)).join(" "))
  if not anyAdded:
    result.add hintLnS("no new models")

proc cmdProviderRm(target: string, prof: var Profile): string =
  var idx = -1
  for i, pr in activeProviders:
    if pr.name == target: idx = i; break
  if idx < 0:
    return errLnS(&"unknown provider: {target}")
  activeProviders.delete(idx)
  let curName = if activeCurrent == "": "" else: activeCurrent.split('.')[0]
  if curName == target:
    if activeProviders.len > 0:
      let np = activeProviders[0]
      let model = rememberedModel(np)
      activeCurrent = np.name & "." & model
      setCurrentModel(np.name, model)
      prof = buildProfile(activeCurrent, activeProviders, "")
    else:
      activeCurrent = ""
      prof = Profile()
  persistCurrent()
  hintLnS(&"removed {target}")

proc cmdProvider(arg: string, editor: var minline.LineEditor,
                 prof: var Profile): string =
  let parts = arg.splitWhitespace()
  if parts.len == 0 or (parts.len == 1 and parts[0] == "list"):
    return cmdProviderList(prof)
  case parts[0]
  of "add":
    if parts.len > 2:
      return errLnS("usage: :provider add [name|url|api-key]")
    cmdProviderAdd(editor, prof,
      if parts.len == 2: parts[1] else: "")
  of "edit":
    if parts.len != 2:
      return errLnS("usage: :provider edit <name>")
    cmdProviderEdit(parts[1], editor, prof)
  of "update":
    if parts.len != 2:
      return errLnS("usage: :provider update <name>")
    cmdProviderUpdate(parts[1], editor, prof)
  of "new":
    if parts.len > 2:
      return errLnS("usage: :provider new [name]")
    cmdProviderNew(if parts.len == 2: parts[1] else: "")
  of "pull":
    cmdProviderPull(if parts.len >= 2: parts[1] else: "",
                    if parts.len > 2: parts[2 .. ^1] else: @[], prof)
  of "rm", "remove":
    if parts.len != 2:
      return errLnS(&"usage: :provider {parts[0]} <name>")
    cmdProviderRm(parts[1], prof)
  else:
    if parts.len != 1:
      return errLnS("usage: :provider [<name> | add | rm <name>]")
    cmdProviderSelect(parts[0], prof)

proc cmdModelList(prof: Profile): string =
  let prov = currentProvider()
  if prov.name == "":
    return hintLnS("no provider selected")
  if prov.models.len == 0:
    return hintLnS(&"{prov.name}: no models")
  let local = isLocalProvider(prov)
  for m in orderedModels(prov):
    let short = if local: m else: shortModel(m)
    let kg = knownGoodFamily(prov.name, m)
    if m == prof.model:
      result.add BrightWhiteFg & short & "*" & Reset & "\r\n"
    elif kg == "" and not experimentalEnabled and not local:
      result.add GreyFg & short & Reset & "\r\n"
    else:
      result.add hintLnS(short)

func dottedHeadListed(p: ProviderRec; target: string): bool =
  ## Whether a dotted target's leading segment (`amazon` in
  ## `amazon.ergo-1.0`) is a vendor namespace the provider's own ids carry
  ## (`global.amazon.ergo-1.0`). findModel's normalized pass strips dotted
  ## prefixes, which is what lets bedrock's wire ids select by their dotted
  ## spelling; a head no id carries is a mistyped provider prefix
  ## (`nosuchprov.glm-5.3`), and that pass must not turn it into a silent
  ## switch to the current provider's same-named model. Undotted targets
  ## pass: nothing to mistake them for.
  let cut = target.find('.')
  if cut <= 0: return true
  "." & target[0 ..< cut] & "." in ("." & p.models.join("."))

func exactModelIndex(p: ProviderRec; target: string): int =
  ## The position of `target` spelled exactly as stored. `findModel` also
  ## matches short and normalized spellings, which collapses two look-alike
  ## ids onto the first entry: a local server can serve both
  ## `Qwen/Qwen3-8B` and `qwen3-8b`, and `:model` must reach either.
  for i, m in p.models:
    if m == target: return i
  -1

proc pickModel*(target: string): tuple[prov: ProviderRec, idx: int, rest: string] =
  ## Resolution for `:model <target>`. A bare name goes to the current
  ## provider, an exact stored id first, then its short name, normalized
  ## only as the last resort: the normalized pass strips author prefixes,
  ## so run before the split readings it would resolve a `provider.model`
  ## spec to a same-named model on the *current* provider. Between the
  ## two, `provider.model` and `provider/model` switch provider in the
  ## same step; the split point is the first separator because provider
  ## names carry neither dots nor slashes while model ids carry both
  ## (`glm-5.3`, `deepseek-ai/DeepSeek-V4.1-Flash`). Every id `--good`
  ## prints is such a spec and must resolve to the provider it names.
  ## On a miss `idx` is -1: `prov.name` then names the provider the
  ## prefix selected (its list lacks `rest`), or is empty when no
  ## reading matched.
  let cur = currentProvider()
  let curExact = exactModelIndex(cur, target)
  if curExact >= 0: return (cur, curExact, target)
  for i, m in cur.models:
    if shortModel(m) == target:
      return (cur, i, target)
  var near: ProviderRec
  var rest = target
  for sep in ['.', '/']:
    let cut = target.find(sep)
    if cut <= 0 or cut == target.len - 1: continue
    let head = target[0 ..< cut]
    for pr in activeProviders:
      if pr.name != head: continue
      let tail = target[cut + 1 .. ^1]
      let j = pr.findModel(tail)
      if j >= 0: return (pr, j, tail)
      if near.name == "":
        near = pr
        rest = tail
      break
  if near.name != "": return (near, -1, rest)
  let k = cur.findModel(target)
  if k >= 0 and dottedHeadListed(cur, target): return (cur, k, target)
  (near, -1, rest)

proc modelSuggests(target: string): seq[string] =
  ## Copy-pasteable `provider.model` specs for what the user may have
  ## meant: the same name on any provider first (typed bare, or behind a
  ## mistyped provider prefix), then near misses by edit distance.
  ## Suggestions always carry the prefix so they work verbatim as
  ## `:model` arguments, the same contract `--good` ids follow.
  var cands = @[target]
  for sep in ['.', '/']:
    let cut = target.find(sep)
    if cut > 0 and cut < target.len - 1 and
        activeProviders.allIt(it.name != target[0 ..< cut]):
      cands.add target[cut + 1 .. ^1]
      break
  var ranked: seq[tuple[d: int, spec: string]]
  for pr in activeProviders:
    for cand in cands:
      let i = pr.findModel(cand)
      if i >= 0:
        ranked.add (0, pr.name & "." & shortModel(pr.models[i]))
        break
  if ranked.len == 0:
    for pr in activeProviders:
      for m in pr.models:
        let s = shortModel(m)
        var best = high(int)
        for cand in cands:
          best = min(best, levenshtein(cand.toLowerAscii, s))
          best = min(best,
            levenshtein(cand.toLowerAscii, pr.name.toLowerAscii & "." & s))
        if best in 1..3:
          ranked.add (best, pr.name & "." & s)
  ranked.sort()
  var specs: seq[string]
  for r in ranked:
    if specs.len == 3: break
    if r.spec notin specs: specs.add r.spec
  specs

proc unknownModelS(target: string; sel: ProviderRec; rest: string): string =
  let cur = currentProvider()
  var msg: string
  if sel.name != "":
    if sel.models.len == 0:
      return errLnS(&"provider {sel.name} has no models")
    msg = &"{sel.name} has no model {rest}"
  else:
    msg = &"unknown model: {target} on {cur.name}"
  let sugs = modelSuggests(rest)
  if sugs.len == 1:
    msg.add "  did you mean " & sugs[0] & "?"
  elif sugs.len > 1:
    msg.add "  close: " & sugs.join(" ")
  elif sel.name == "":
    msg.add &"  (try provider.model to switch, or :model for {cur.name}'s list)"
  errLnS(msg)

proc cmdModelSelect(target: string, prof: var Profile): string =
  let prov = currentProvider()
  if prov.name == "":
    return errLnS("no provider selected")
  let (sel, idx, rest) = pickModel(target)
  if idx < 0:
    return unknownModelS(target, sel, rest)
  if not providerAllowed(sel.name):
    return errLnS(&"provider {sel.name} is not allowed here " &
      "([settings] limitproviders)")
  let fullModel = sel.models[idx]
  if isDecisionModel(fullModel):
    return errLnS(&"{shortModel(fullModel)} is a verification-class " &
      "model: it cannot run turns. select it with :verifier instead")
  let newCurrent = sel.name & "." & fullModel
  let candidate = buildProfile(newCurrent, activeProviders, "")
  if not gateExperimental(candidate):
    return errLnS(experimentalGateText(candidate))
  if privateMode and not privateAllowed(candidate):
    return errLnS(privateGateText(candidate))
  setCurrentModel(sel.name, fullModel)
  activeCurrent = newCurrent
  prof = candidate
  persistCurrent()
  profileLinesS(prof)

proc cmdModel(arg: string, prof: var Profile): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdModelList(prof)
  of 1:
    if parts[0] == "list":
      return cmdModelList(prof)
    return cmdModelSelect(parts[0], prof)
  else:
    return errLnS("usage: :model [<name>]")

proc cmdReasoningList(prof: Profile): string =
  let prov = providerForProfile(prof)
  if prov.name == "":
    return hintLnS("no provider selected")
  if experimentalEnabled:
    let cur = if prof.reasoning == "": "(none)" else: prof.reasoning
    result.add hintLnS("reasoning: " & cur)
    result.add hintLnS("experimental: level is free-form, type any value")
    return
  let levels = availableReasonings(prov, prof.family, prof.model)
  if levels.len == 0:
    return hintLnS(&"{prof.family}: no reasoning knob")
  for r in levels:
    let mark = if r == prof.reasoning: "*" else: " "
    result.add hintLnS(mark & " " & r)

proc cmdReasoningSelect(target: string, prof: var Profile): string =
  let prov = providerForProfile(prof)
  if prov.name == "":
    return errLnS("no provider selected")
  let value = target.toLowerAscii
  if not experimentalEnabled:
    let levels = availableReasonings(prov, prof.family, prof.model)
    if value notin levels:
      return errLnS(&"unknown reasoning level: {target} (choose from {levels.join(\" \")})")
  prof.reasoning = value
  for i, pr in activeProviders:
    if pr.name == prov.name:
      activeProviders[i].reasoning = value
      break
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  profileLinesS(prof)

proc cmdReasoning(arg: string, prof: var Profile): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdReasoningList(prof)
  of 1:
    if parts[0] == "list":
      return cmdReasoningList(prof)
    return cmdReasoningSelect(parts[0], prof)
  else:
    return errLnS("usage: :reasoning [<level>]")

proc cmdTierList(prof: Profile): string =
  let prov = providerForProfile(prof)
  if prov.name == "":
    return hintLnS("no provider selected")
  if experimentalEnabled:
    let cur = if prof.tier == "": "(none)" else: prof.tier
    result.add hintLnS("tier: " & cur)
    result.add hintLnS("experimental: tier is free-form, type any value")
    return
  let tiers = availableTiers(prov, prof.model)
  if tiers.len == 0:
    return hintLnS(&"{shortModel(prof.model)}: no tier knob")
  for t in tiers:
    let mark = if t == prof.tier: "*" else: " "
    result.add hintLnS(mark & " " & t)

proc cmdTierSelect(target: string, prof: var Profile): string =
  let prov = providerForProfile(prof)
  if prov.name == "":
    return errLnS("no provider selected")
  let value = target.toLowerAscii
  if not experimentalEnabled:
    let tiers = availableTiers(prov, prof.model)
    if value notin tiers:
      return errLnS(&"unknown tier: {target} (choose from {tiers.join(\" \")})")
  prof.tier = value
  for i, pr in activeProviders:
    if pr.name == prov.name:
      activeProviders[i].tier = value
      break
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  profileLinesS(prof)

proc cmdTier(arg: string, prof: var Profile): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdTierList(prof)
  of 1:
    if parts[0] == "list":
      return cmdTierList(prof)
    return cmdTierSelect(parts[0], prof)
  else:
    return errLnS("usage: :tier [<lane>]")

var settingConfigWritePending = false
  ## A settings command that ran mid-turn flipped its switch but left
  ## the config write for the next rest.

proc persistSettingConfig() =
  ## Write the config for a settings command that may run mid-turn.
  ## `writeConfigFile` re-parses the file and briefly swaps the settings
  ## globals a running turn reads (the bash override, the timeouts, the
  ## sandbox switch), so while a turn holds the prompt only the flag is
  ## raised; `flushSettingConfig` writes at the next rest. At a rest — or
  ## in a frontend without a turn state, like the library — write now.
  if not turnActive():
    when defined(macosx):
      debugOut "persistSettingConfig: writing now"
    writeConfigFile(configPath(), activeCurrent, activeProviders)
  else:
    debugOut "persistSettingConfig: deferred to the next rest"
    settingConfigWritePending = true

proc flushSettingConfig*() =
  ## Run the write a mid-turn settings command deferred. Controller thread,
  ## at a rest.
  if settingConfigWritePending:
    debugOut "flushSettingConfig: writing the deferred config"
    settingConfigWritePending = false
    testTrace("btw_trace", "flushSettingConfig: writing the deferred config")
    writeConfigFile(configPath(), activeCurrent, activeProviders)

proc cmdStreamingList(): string =
  let mark = if streamingEnabled: "on" else: "off"
  hintLnS("streaming: " & mark &
    "  (on = live SSE output, off = single request/response)")

proc cmdStreamingSelect(target: string): string =
  case target.toLowerAscii
  of "on":
    streamingEnabled = true
  of "off":
    streamingEnabled = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  claimSetting("streaming")
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  cmdStreamingList()

proc cmdVerifierList(prof: Profile): string =
  ## The one model list verification-class models appear in. Ordinary
  ## lists (`:model`, completion, the wizard) never show them: decision
  ## models cannot run a turn, they only judge one.
  if verifierModelSpec != "":
    result.add hintLnS("verifier: " & verifierModelSpec &
      (if verifierEnabled: " (on)" else: " (off)"))
  else:
    result.add hintLnS("verifier: off (goal checks run on the session " &
      "model's own side call)")
  let avail = availableVerifiers(activeProviders)
  if avail.len > 0:
    for spec in avail:
      let mark = if spec == verifierModelSpec and verifierEnabled: "*"
                 else: " "
      result.add hintLnS(mark & " " & spec)
  else:
    result.add hintLnS("no verification-class models available (a " &
      "provider serving one, e.g. openrouter, is not configured)")
  result.add hintLnS("any model in the current provider's list also " &
    "works as a verifier: :verifier <model>")

proc cmdVerifierPersist(prof: Profile): string =
  claimSetting("verifier_model")
  claimSetting("verifier")
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  profileLinesS(prof)

proc cmdVerifierSelect(target: string, prof: var Profile): string =
  let (spec, err) = resolveVerifierSpec(target, activeProviders)
  if err != "": return errLnS(err)
  verifierModelSpec = spec
  verifierEnabled = true
  cmdVerifierPersist(prof)

proc cmdVerifierToggle(on: bool, prof: var Profile): string =
  if on and verifierModelSpec == "":
    let avail = availableVerifiers(activeProviders)
    if avail.len == 0:
      return errLnS("no verifier model selected and none available " &
        "(add a provider that serves one, e.g. openrouter)")
    verifierModelSpec = avail[0]
  verifierEnabled = on
  cmdVerifierPersist(prof)

proc cmdVerifier(arg: string, prof: var Profile): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    cmdVerifierList(prof)
  of 1:
    case parts[0]
    of "list": cmdVerifierList(prof)
    of "on": cmdVerifierToggle(true, prof)
    of "off": cmdVerifierToggle(false, prof)
    else: cmdVerifierSelect(parts[0], prof)
  else:
    errLnS("usage: :verifier [list | on | off | <model>]")

proc cmdStreaming(arg: string): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdStreamingList()
  of 1:
    if parts[0] == "list":
      return cmdStreamingList()
    return cmdStreamingSelect(parts[0])
  else:
    return errLnS("usage: :streaming [on|off]")

proc cmdEditExternal*(n: int; command: string): string =
  ## `:cmd N edit`: open the full command text of tool call N in
  ## $VISUAL/$EDITOR (vi / notepad fallback), the same contract as
  ## `:sandbox edit`. The file is the T<N>.cmd dump the banner's linked
  ## tail already points at; edits to it go nowhere (the command already
  ## ran); the point is comfortable viewing in whatever the user wired
  ## up as editor or viewer. Returns a user-facing status line; a leading
  ## "error:" marks failure.
  try:
    createDir(toolOutDir())
    let path = toolOutDir() / (&"T{n}.cmd")
    writeFile(path, command)
  except CatchableError as e:
    return "error: could not write command dump: " & e.msg
  let editor = getEnv("VISUAL", getEnv("EDITOR",
    when defined(windows): "notepad" else: "vi"))
  let code = execShellCmd(editor & " " & quoteShell(
    toolOutDir() / (&"T{n}.cmd")))
  if code != 0:
    return "error: editor exited with status " & $code
  # The editor's first token, basename only: the status line stays stable
  # (and replayable against frame fixtures) whatever absolute path $VISUAL
  # carries.
  let editorName = editor.splitWhitespace[0].extractFilename
  &"T{n}.cmd opened in " & editorName

proc cmdNotifyList(): string =
  let mark = if notifyEnabled: "on" else: "off"
  hintLnS("notify: " & mark &
    "  (on = desktop notification when a turn ends, off = silent)")

proc cmdNotifySelect(target: string): string =
  case target.toLowerAscii
  of "on":
    notifyEnabled = true
  of "off":
    notifyEnabled = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  claimSetting("notify")
  persistSettingConfig()
  cmdNotifyList()

proc cmdNotify(arg: string): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdNotifyList()
  of 1:
    if parts[0] == "list":
      return cmdNotifyList()
    return cmdNotifySelect(parts[0])
  else:
    return errLnS("usage: :notify [on|off]")

proc cmdTabTitleList(): string =
  let mark = if tabTitleEnabled: "on" else: "off"
  hintLnS("tab title: " & mark &
    "  (on = brand + spinner glyph in the terminal tab, off = leave it alone)")

proc cmdTabTitleSelect(target: string): string =
  case target.toLowerAscii
  of "on":
    tabTitleEnabled = true
    # At a rest the idle title goes up at once, otherwise the toggle
    # looks dead until the next keystroke; mid-turn the running spinner
    # owns the tab and repaints it with the new setting on its next tick.
    if not turnActive():
      tabtitle.paintTabTitleIdle()
  of "off":
    tabTitleEnabled = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  claimSetting("tab-title")
  persistSettingConfig()
  cmdTabTitleList()

proc cmdTabTitle(arg: string): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    return cmdTabTitleList()
  of 1:
    if parts[0] == "list":
      return cmdTabTitleList()
    return cmdTabTitleSelect(parts[0])
  else:
    return errLnS("usage: :tab-title [on|off]")

proc settingDisplayValue(key: string, prof: Profile): string =
  if canonicalSettingsKey(key) == "current" and prof.name != "":
    return prof.name
  settingValue(key)

proc cmdSettingList(prof: Profile): string =
  for key in settableSettingKeys():
    let v = settingDisplayValue(key, prof)
    result.add hintLnS(key & " = " & (if v == "": "(unset)" else: v))

proc unquoteSettingValue(s: string): string =
  ## Strip one pair of surrounding double quotes (and their backslash
  ## escapes) from a `:setting` value, so a path or template with spaces
  ## can be typed the way it would appear in the config file.
  if s.len >= 2 and s[0] == '"' and s[^1] == '"':
    var res = ""
    var i = 1
    while i < s.len - 1:
      if s[i] == '\\' and i + 1 < s.len - 1 and s[i+1] in {'\\', '"'}:
        res.add s[i+1]
        i += 2
      else:
        res.add s[i]
        inc i
    return res
  s

proc cmdSetting(arg: string, prof: var Profile): string =
  let parts = arg.splitWhitespace()
  if parts.len == 0 or (parts.len == 1 and parts[0] == "list"):
    return cmdSettingList(prof)
  let sp = arg.find(Whitespace)
  let key = (if sp < 0: arg else: arg[0 ..< sp]).strip.toLowerAscii
  let raw = if sp < 0: "" else: unquoteSettingValue(arg[sp+1 .. ^1].strip)
  let canon = canonicalSettingsKey(key)
  if canon notin settableSettingKeys():
    return errLnS("unknown setting: " & key)
  if raw == "":
    let v = settingDisplayValue(canon, prof)
    return hintLnS(canon & " = " & (if v == "": "(unset)" else: v))
  if canon == "current":
    # The profile pointer has its own resolution and gates: delegate so
    # `:setting current P.M` behaves exactly like `:model P.M`.
    return cmdModelSelect(raw, prof)
  let err = setSetting(key, raw)
  if err != "": return errLnS(err)
  # Live side effects the raw global move does not perform.
  if canon == "sandbox":
    if sandboxEnabled: sandbox.arm(getCurrentDir()) else: sandbox.disarm()
  elif canon == "tone":
    util.applyPalette(util.detectColorMode(colorModePref))
  elif canon == "tab-title" and not turnActive():
    tabtitle.paintTabTitleIdle()
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  let v = settingDisplayValue(canon, prof)
  hintLnS(canon & " = " & (if v == "": "(unset)" else: v))

proc cmdRetryList(): string =
  let mark = if patientRetryEnabled: "on" else: "off"
  hintLnS("patient retry: " & mark &
    "  (on = keep retrying 429/5xx/network errors, ~36h; " &
    "off = surface the error after the initial ramp-up)")

proc cmdRetrySelect(target: string): string =
  case target.toLowerAscii
  of "on":
    patientRetryEnabled = true
  of "off":
    patientRetryEnabled = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  claimSetting("patient_retry")
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  cmdRetryList()

proc cmdRetry(arg: string): string =
  let parts = arg.splitWhitespace()
  case parts.len
  of 0:
    # The command form: an empty submit, exactly Enter on an empty
    # buffer. The queued empty line runs a turn on the conversation as
    # it stands — no hint line, nothing appended — and the controller's
    # empty-submit gates (provider, ongoing conversation, the
    # allow-empty-prompt setting) decide whether a turn actually runs.
    queueEmptySubmit()
    return ""
  of 1:
    if parts[0] == "list":
      return cmdRetryList()
    return cmdRetrySelect(parts[0])
  else:
    return errLnS("usage: :retry [on|off]")

proc cmdPrivateList(prof: Profile): string =
  let mark = if privateMode: "on" else: "off"
  result.add hintLnS("private: " & mark &
    "  (on = only allow-private providers/models run; session only)")
  if prof.name != "":
    result.add hintLnS("current     " & prof.name &
      (if privateAllowed(prof): "  allowed" else: "  not allowed"))
  var shown = 0
  for pr in activeProviders:
    let explicit = resolveParams(activeParams, pr.name, "").allowPrivate
    var curated = false
    for m in pr.models:
      if knownGoodAllowsPrivate(pr.name, m): curated = true
    if explicit.isSome or curated:
      let tag =
        if explicit.isSome:
          "allow-private " & (if explicit.get: "on" else: "off")
        else: "curated zero-training"
      result.add hintLnS("  " & pr.name & "  " & tag)
      inc shown
  if shown == 0:
    result.add hintLnS("  no allow-private providers configured yet")

proc cmdPrivateSelect(target: string, prof: Profile,
                       session: var Session): string =
  case target.toLowerAscii
  of "on":
    privateMode = true
    # Transcripts of private sessions live in their own directory; a
    # session that already exists moves there now (never back out —
    # turning private off keeps the file where it is).
    if adoptPrivateTranscriptDir(session):
      result.add hintLnS("· transcript moved to " &
        collapseHome(privateSessionDir()))
  of "off":
    privateMode = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  # Session-only like a browser's private window: nothing to persist.
  result.add cmdPrivateList(prof)
  if privateMode and prof.name != "" and not privateAllowed(prof):
    result.add errLnS(privateGateText(prof))

proc cmdPrivateAllow(parts: seq[string], allow: bool): string =
  var prov: ProviderRec
  for pr in activeProviders:
    if pr.name == parts[0]: prov = pr
  if prov.name == "":
    return errLnS(&"unknown provider: {parts[0]}")
  var model = ""
  if parts.len == 2:
    let idx = prov.findModel(parts[1])
    if idx < 0:
      return errLnS(&"unknown model: {parts[1]}")
    model = prov.models[idx]
  # Upsert the matching [params] section (provider-wide when no model)
  # so a `:private allow` never duplicates entries in the config file.
  var hit = -1
  for i, e in activeParams:
    if e.provider == prov.name and e.model == model: hit = i
  if hit >= 0:
    activeParams[hit].params.allowPrivate = some(allow)
  else:
    var e = ParamsRec(provider: prov.name, model: model)
    e.params.allowPrivate = some(allow)
    activeParams.add e
  writeConfigFile(configPath(), activeCurrent, activeProviders)
  let scope = if model == "": "" else: " " & shortModel(model)
  hintLnS((if allow: "private allow " else: "private deny ") &
    prov.name & scope)

proc cmdPrivate(arg: string, prof: var Profile, session: var Session): string =
  let parts = arg.splitWhitespace()
  if parts.len == 0 or (parts.len == 1 and parts[0] == "list"):
    return cmdPrivateList(prof)
  case parts[0]
  of "on", "off":
    if parts.len != 1:
      return errLnS("usage: :private [on|off|allow <provider> [model]]")
    result.add cmdPrivateSelect(parts[0], prof, session)
  of "allow", "deny":
    if parts.len < 2 or parts.len > 3:
      return errLnS(&"usage: :private {parts[0]} <provider> [model]")
    result.add cmdPrivateAllow(parts[1 .. ^1], parts[0] == "allow")
    # A change touching the live provider must reach `prof.params` or
    # the turn gate keeps judging the stale resolution.
    let dot = prof.name.find('.')
    if dot >= 0 and prof.name[0 ..< dot] == parts[1]:
      prof = buildProfile(activeCurrent, activeProviders, "")
  else:
    return errLnS("usage: :private [on|off|allow <provider> [model]|deny <provider> [model]]")

proc cmdComputerStatus(prof: Profile, session: Session): string =
  if not computerUseBuild:
    return hintLnS("computer use: not compiled in (session only, never " &
      "persisted)")
  let mark = if computerUseEnabled: "on" else: "off"
  result.add hintLnS("computer use: " & mark &
    "  (on = the model can screenshot this screen and drive it with the " &
    "shot script; session only, never persisted)")
  if computerUseEnabled:
    if screenBackendOk():
      result.add hintLnS("shot script  " &
        shotScriptPath(sessionIdFromPath(session.savePath)))
    else:
      result.add hintLnS("backend not probed yet — activates on the next turn")
  elif prof.name != "":
    result.add hintLnS("model         " & prof.model &
      (if prof.vision: "  (vision)"
       else: "  (cannot see images — :computer needs a vision model, " &
             "e.g. glm-5.4 on zai)"))

proc cmdComputer(arg: string, prof: Profile, session: Session): string =
  let parts = arg.splitWhitespace()
  if parts.len == 0 or (parts.len == 1 and parts[0] in ["list", "status"]):
    return cmdComputerStatus(prof, session)
  if parts.len != 1 or parts[0] notin ["on", "off"]:
    return errLnS("usage: :computer [on|off]")
  if parts[0] == "off":
    computerUseEnabled = false
    return hintLnS("computer use: off")
  if not computerUseBuild:
    return errLnS("computer use is not compiled into this build")
  if not prof.vision:
    return errLnS("computer use needs a vision model — " & prof.model &
      " cannot see images. Switch to a vision model (glm-5.4 on " &
      "zai) first.")
  let (ok, err) = screen.ensureComputerUse(sessionIdFromPath(session.savePath))
  if not ok:
    return errLnS(err)
  computerUseEnabled = true
  # The one-time activation note and tool-schema offer land on the next
  # turn (runTurns owns that), so the conversation stays the single place
  # the model learns about `shot` from.
  hintLnS("computer use: on — the screenshot tool is offered from the " &
    "next turn and a short activation note enters the chat. Ctrl-C or Esc " &
    "stays the panic button.")

proc abbrevHome(p: string): string =
  ## Show absolute paths under the home directory as `~/...`.
  let home = getHomeDir()
  if p.startsWith(home): "~" / p[home.len ..^ 1] else: p

proc activePolicyLabel(): string =
  ## The governing policy file when one exists on disk, or "" when no
  ## repo/ancestor/user file exists and the shipped in-memory default governs.
  let p = sandbox.activePolicyPath(getCurrentDir())
  if fileExists(p): abbrevHome(p) else: ""

proc sandboxOnLine(): string =
  ## Status line for an active sandbox: `▤ on` for the built-in default,
  ## or `▤ on  <path>` when a policy file on disk governs.
  let label = activePolicyLabel()
  if label.len > 0: util.SandboxChangeIcon & " on  " & label
  else: util.SandboxChangeIcon & " on"

proc cmdSandboxSettingSelect(target: string): string =
  case target.toLowerAscii
  of "on":
    sandboxEnabled = true
  of "off":
    sandboxEnabled = false
  else:
    return errLnS(&"unknown value: {target} (choose on or off)")
  # An explicit `:sandbox on|off` is the user editing THIS DIRECTORY's
  # setting: it lands in cwd's own store and cascades like the other
  # store settings (nearest wins, the user config is the floor), so it
  # never touches the global value or any other directory's.
  # Enforcement follows the setting live: `on` arms the running session
  # with the same steps launch uses, `off` lifts the fence (asks
  # included) and stops the wall proxy. A bash child already launched
  # keeps its fence until it exits; there is no un-fencing a running
  # process.
  dirsettings.dirSandboxOverridden = true
  dirsettings.saveStoreSetting(getCurrentDir(), "sandbox",
    if sandboxEnabled: "on" else: "off")
  if sandboxEnabled:
    sandbox.arm(getCurrentDir())
    return hintLnS(sandboxOnLine())
  sandbox.disarm()
  result = hintLnS(util.SandboxChangeIcon & " off")

proc sandboxStatusLine(): string =
  ## One-line enabled/disabled state that leads every `:sandbox` dump:
  ## the setting and, when a policy file on disk governs an active
  ## session, its path.
  if not sandboxEnabled:
    util.SandboxChangeIcon & " off"
  elif not sandbox.active:
    util.SandboxChangeIcon & " on  (session not armed; :sandbox on arms it)"
  else:
    sandboxOnLine()

proc nearestCommand(name: string): string =
  var bestDist = high(int)
  for c in CommandNames:
    let d = levenshtein(name.toLowerAscii, c.toLowerAscii)
    if d < bestDist:
      bestDist = d
      result = c
  if bestDist > 2: result = ""

proc commandTitle(name, arg: string; ok: bool): string =
  if not ok and name notin CommandNames:
    return "command"
  case name
  of ":?":
    "help"
  of ":provider":
    let parts = arg.splitWhitespace()
    if parts.len == 0:
      "providers"
    elif parts[0] in ["add", "edit", "update", "new", "pull", "rm",
                      "remove"]:
      "provider " & (if parts[0] == "remove": "rm" else: parts[0])
    else:
      "profile"
  of ":model":
    if arg.len == 0: "models" else: "profile"
  of ":reasoning":
    if arg.len == 0: "reasoning" else: "profile"
  of ":tier":
    if arg.len == 0: "tier" else: "profile"
  of ":streaming":
    "streaming"
  of ":verifier":
    "verifier"
  of ":notify":
    "notify"
  of ":setting":
    "setting"
  of ":retry":
    "retry"
  of ":computer":
    "computer"
  else:
    name.strip(chars = {':'})

# ---------- Session preamble + user-input prep ----------

proc loadAgentsMd(start: string): string =
  ## Walk from `start` up to the filesystem root, collecting project-notes
  ## files in precedence order. At each directory level, `3CODE.md` is read
  ## before `AGENTS.md` (both load when both exist). The deepest level (cwd)
  ## is emitted first, so more-deeply-nested files take precedence by virtue
  ## of appearing earlier in the developer message.
  var dir = resolvePath(start)
  while true:
    for name in ["3CODE.md", "AGENTS.md"]:
      let candidate = dir / name
      if not fileExists(candidate): continue
      try:
        let body = readFile(candidate)
        if isBinaryContent(body): continue
        if result.len > 0: result.add "\n\n"
        result.add "# " & candidate & "\n\n" & body
      except CatchableError: discard
    let parent = parentDir(dir)
    if parent == dir or parent == "": break
    dir = parent

when not defined(windows):
  let timeoutExe = findExe("timeout")

proc shellCapture(cmd: string, timeoutS = 3): string =
  ## Run a short shell command via `sh -c` and return its stdout (trimmed).
  ## Empty on failure — used purely to gather context, so failures are silent.
  ## `cmd` must be a literal, never user-controlled input; no shell escaping
  ## is performed.
  let tmp = tempDir() / ("3code_ctx_" & $getCurrentProcessId() & "_" & $epochTime().int64)
  createDir(tmp)
  let outPath = tmp / "out"
  when defined(windows):
    let b = resolveBash()
    if b.len == 0: return ""
    # Non-login: `bash -lc` cds to HOME, so `ls`/`git` would describe the
    # user profile instead of cwd. `--norc --noprofile` skips ~/.bashrc.
    # The redirect lives outside bash quotes so cmd.exe handles `2>nul`.
    discard execShellCmd(&"{b} --norc --noprofile -c \"timeout {timeoutS}s {cmd}\" >\"{outPath}\" 2>nul")
  else:
    # `timeout` is absent on stock macOS; every caller passes a sub-second
    # literal, so run the raw command when the wrapper is unavailable.
    if timeoutExe.len > 0:
      discard execShellCmd(&"timeout {timeoutS}s sh -c \"{cmd}\" >\"{outPath}\" 2>/dev/null")
    else:
      discard execShellCmd(&"sh -c \"{cmd}\" >\"{outPath}\" 2>/dev/null")
  result =
    if fileExists(outPath): readFile(outPath).strip
    else: ""
  try: removeDir(tmp) except CatchableError: discard

proc sessionPreamble*(cwd: string): string =
  ## Build a one-shot context block to prepend to the first user message of
  ## a fresh session: git state, AGENTS.md content.
  ##
  ## Deliberately names no directory and lists no files. Printing `cwd: <dir>`
  ## made every model family prefix its shell commands with `cd <dir> && ...`
  ## (measured: 60% of bash calls with the line, 0% without it) even though the
  ## shell already starts there, and the top-level listing invited exploration
  ## ahead of the task. `ls` is one call away when the model actually wants it.
  var lines: seq[string]
  let inGit = shellCapture("git rev-parse --is-inside-work-tree") == "true"
  if inGit:
    let branch = shellCapture("git rev-parse --abbrev-ref HEAD")
    let dirty = shellCapture("git status --porcelain | wc -l")
    var gitLine = "git: " & (if branch == "": "(detached)" else: branch)
    if dirty != "" and dirty != "0":
      gitLine.add ", " & dirty & " uncommitted"
    lines.add gitLine
    let recent = shellCapture("git log --oneline -3")
    if recent != "":
      lines.add "recent commits:"
      for l in recent.splitLines:
        let s = l.strip
        if s.len == 0: continue
        let trimmed = if s.len > 80: utf8ByteCut(s, 77) & "..." else: s
        lines.add "  " & trimmed
  let notes = loadAgentsMd(cwd)
  if lines.len > 0:
    result = "<session_context>\n" & lines.join("\n") & "\n</session_context>"
  if notes.len > 0:
    if result.len > 0: result.add "\n\n"
    result.add "<project_notes>\n" & notes & "\n</project_notes>"

const
  SpliceTokenEnds = {' ', '\t', '\r', '\n', ',', ';', ':', '.', '!', '?',
                     ')', ']', '}', '\'', '"', '`'}
    ## What may follow a `@.`-style splice token: whitespace or the
    ## sentence punctuation prose leaves stuck to it (`@.:` is the
    ## model output followed by a colon, not a file mention).
  TokenWordChars = {'a'..'z', 'A'..'Z', '0'..'9', '_'}
    ## What may NOT precede a `@` token: glued to a word it is part of
    ## something else (`mail@host`, `foo@.gitignore`), anything else -
    ## whitespace, prose punctuation, an opening paren or quote - is a
    ## boundary the token may start at, so `(@.)` and `"@>"` splice.
  MentionTrailingPunct = {'.', ',', ';', ':', '!', '?', ')', ']', '}', '>',
                          '\'', '"', '`', '*'}
    ## Sentence punctuation a `@mention` may drag along: `@notes.md,` in
    ## prose names notes.md.

func mentionCandidates(raw: string): seq[string] =
  ## The paths a `@mention` may name: the token as typed, then with the
  ## trailing sentence punctuation stripped one character at a time, and
  ## each of those with a `:12` / `:12:5` line reference removed. Order
  ## matters: a file that really ends in punctuation is found by the
  ## untrimmed candidate first.
  result.add raw
  var p = raw
  while p.len > 0 and p[^1] in MentionTrailingPunct:
    p.setLen(p.len - 1)
    if p.len > 0 and p notin result: result.add p
  let trimmed = result
  for cand in trimmed:
    var b = cand
    while true:
      var cut = b.len
      while cut > 0 and b[cut-1] in {'0'..'9'}: dec cut
      if cut == b.len or cut == 0 or b[cut-1] != ':': break
      b = b[0 ..< cut-1]
      if b.len == 0: break
      if b notin result: result.add b

proc resolveMention(raw: string): tuple[name, path: string] =
  ## The mention text a file block names and its on-disk path, or ""/""
  ## when no candidate resolves.
  for cand in mentionCandidates(raw):
    let path = resolvePath(cand)
    if fileExists(path): return (cand, path)
  ("", "")

proc inlineAtFiles*(msg: string, vision: bool, imgDir: string,
    imgs: var seq[ImageInfo]; lastLLM = "", lastPrompt = "",
    lastCmd = "", lastBashOut = "", lastBtw = ""): string =
  ## Find @path tokens (delimitation on both ends: the token starts at the
  ## input's first byte or after whitespace/punctuation, never glued to a
  ## word so `mail@host` stays text). For each that resolves to an existing
  ## regular file under cwd,
  ## append `\n\n=== {path} ===\n<content>` (capped) after the message text.
  ## Leave the @token visible so the model sees the user's intent. Trailing
  ## sentence punctuation and `:12`-style line references ride outside the
  ## name (`@notes.md,` names notes.md); a file that really ends in
  ## punctuation still wins over the trimmed form. Image files never inline
  ## as text: on a vision profile they encode into `imgDir` and land in
  ## `imgs` for the caller to attach as content blocks; otherwise they drop
  ## with a hint naming a vision model.
  ##
  ## `@.` `@>` `@!` `@$` `@?` `@^` are splice tokens: the two-character
  ## token itself is replaced in place by the referenced text (last model
  ## output, previous prompt, last command, its output, last `:btw`
  ## question and answer, the sandbox ask's path), every occurrence,
  ## token-exact only (`@.gitignore` stays a file mention) and bounded by
  ## whitespace or punctuation on either side so `@.:` splices the output
  ## and keeps the colon and `(@.)` splices it inside the parens. A token
  ## with no value splices nothing at all: the sentence keeps its own
  ## spacing instead of gaining a placeholder. One pass over `msg`, so
  ## spliced text is never re-expanded: `@^` inserts the path as plain
  ## text and never reads the file it names.
  result = ""
  var blocks: seq[string]
  var seen: seq[string]
  var i = 0
  while i < msg.len:
    let prevOk = i == 0 or (msg[i-1] notin TokenWordChars and msg[i-1] != '@')
    if prevOk and msg[i] == '@' and i + 1 < msg.len and
        msg[i+1] in {'.', '>', '!', '$', '?', '^'} and
        (i + 2 == msg.len or msg[i+2] in SpliceTokenEnds):
      result.add case msg[i+1]
        of '.': lastLLM
        of '>': lastPrompt
        of '!': lastCmd
        of '$': lastBashOut
        of '?': lastBtw
        else:
          # `@^`: the sandbox ask's path, as the card displays it - plain
          # text once, never the file's contents, and never re-parsed.
          sandbox.lastAskDisplayPath()
      inc i, 2
      continue
    if prevOk and msg[i] == '@' and i + 1 < msg.len and msg[i+1] notin {' ', '\t', '\r', '\n', '@'}:
      var j = i + 1
      while j < msg.len and msg[j] notin {' ', '\t', '\r', '\n'}:
        inc j
      let raw = msg[i+1 ..< j]
      result.add msg[i ..< j]
      let (name, path) = resolveMention(raw)
      if path.len > 0 and path notin seen:
        seen.add path
        if isImagePath(path):
          if vision:
            let (info, err) =
              encodeForVision(path, imgDir, nextImageIndex(imgDir))
            if err.len > 0:
              blocks.add "\n\n=== " & name & " ===\n[" & err & "]"
            else:
              imgs.add info
          else:
            blocks.add "\n\n[image ignored: " & name &
              " — this model cannot see images; a vision model " &
              "(glm-5.4 on zai) can inspect it]"
        else:
          const Cap = 64 * 1024
          let content =
            try:
              let s = readFile(path)
              if isBinaryContent(s): "[binary file: " & name & " — skipped]"
              elif s.len > Cap: utf8ByteCut(s, Cap) & "\n... [truncated; file is " & $s.len & " bytes]"
              else: s
            except CatchableError as e:
              "[error reading file: " & e.msg & "]"
          blocks.add "\n\n=== " & name & " ===\n" & content
      i = j
      continue
    result.add msg[i]
    inc i
  for b in blocks:
    result.add b

proc isFirstUserMessage*(messages: JsonNode): bool =
  if messages == nil or messages.kind != JArray: return true
  for m in messages:
    if m.kind == JObject and m{"role"}.getStr == "user":
      return false
  true

var lastImageAttachments*: seq[string] = @[]
  ## Source names attached by the most recent buildUserMessage; echo sites
  ## turn it into the image-mark suffix.

var lastDeliveryProblem* = ""
  ## Non-empty when the most recent buildUserMessage could not deliver a
  ## pasted attachment (non-vision model, encoder failure, or more images
  ## than one message can carry). Callers must then refuse the submission
  ## instead of sending a message with the image silently missing.

proc buildUserMessage*(messages: JsonNode, raw: string; cwd = safeCwd();
    vision = false, imgDir = ""; lastLLM = "", lastPrompt = "",
    lastCmd = "", lastBashOut = "", lastBtw = "",
    attachments: seq[SubmittedAttachment] = @[]): JsonNode =
  ## Apply @file inlining always; prepend the session preamble (cwd, git
  ## state, AGENTS.md, ls) only on the first user message of a session so
  ## resumed conversations don't re-inject stale context. `cwd` lets
  ## embedded sessions (library, ACP) build the preamble from the session's
  ## working dir instead of the process's. @image tokens on a vision
  ## profile return a content array (text block first, image blocks after)
  ## instead of a plain string. The `last*` params feed the `@.` `@>` `@!`
  ## `@$` `@?` `@^` splice tokens; a token whose value is empty splices
  ## nothing at all.
  var imgs: seq[ImageInfo]
  lastImageAttachments.setLen 0
  lastDeliveryProblem = ""
  let body = inlineAtFiles(raw, vision, imgDir, imgs, lastLLM, lastPrompt,
    lastCmd, lastBashOut, lastBtw)
  var notes: seq[string]
  if attachments.len > 0 and not vision:
    lastDeliveryProblem = "this model cannot see images: " &
      $attachments.len & " pasted " &
      (if attachments.len == 1: "image" else: "images") & " not sent"
  elif attachments.len > 0 and imgs.len + attachments.len > MaxAttachPerMessage:
    lastDeliveryProblem = "one message carries at most " &
      $MaxAttachPerMessage & " images (" & $(imgs.len + attachments.len) &
      " attached)"
  elif vision:
    for attachment in attachments:
      let (info, err) = encodeBytesForVision(attachment.data, imgDir,
        nextImageIndex(imgDir), "Image #" & $attachment.id)
      if err.len > 0:
        if lastDeliveryProblem.len == 0:
          lastDeliveryProblem = "image #" & $attachment.id &
            " could not be encoded: " & err
        notes.add "\n\n[image not attached: " & err & "]"
      else:
        imgs.add info
  else:
    for attachment in attachments:
      notes.add "\n\n[image not attached: Image #" & $attachment.id &
        " — this model cannot see images; a vision model (glm-5.4 on zai) can inspect it]"
  for im in imgs: lastImageAttachments.add im.name
  let pre = if isFirstUserMessage(messages): sessionPreamble(cwd) else: ""
  let text = if pre.len > 0: pre & "\n\n" & body else: body
  let deliveredText = text & notes.join("")
  if imgs.len == 0: %deliveredText else: imageContentBlocks(deliveredText, imgs)

proc imageAttachEcho*(): string =
  ## Suffix for the transcript echo of a submitted prompt when its @image
  ## tokens attached: `@mockup.png rebuild this 🖼`.
  if lastImageAttachments.len == 0: "" else: " " & ImageAttachMark

proc paintBtwReply(r: BtwReply; window: int) =
  ## Commit one finished aside to scrollback: its dim `!` quote block
  ## with its token receipt (like any other scrollback part), the
  ## `! interrupted by user` row when an interrupt dropped it, or the
  ## failure line when the meta-call produced no answer. Paint only — the
  ## caller decides when its tokens are ledgered.
  if r.cancelled:
    let bytes = btwCancelledBytes()
    termengine.noteNonMessageTail(bytes, inputMessages[].len)
    commitTranscriptBytes(bytes, restoreEditor = true, reserveFooter = true)
    return
  if r.answer.strip.len == 0:
    let errBytes = errLnS(
      "btw: no answer (the side-question call failed; see stderr)")
    termengine.noteNonMessageTail(errBytes, inputMessages[].len)
    commitTranscriptBytes(errBytes, restoreEditor = true)
    return
  var bytes = btwAnswerBytes(r.answer)
  bytes.attachReceipt(receiptBytes(tokenLineLabel(r.usage, window)), true)
  termengine.noteNonMessageTail(bytes, inputMessages[].len)
  commitTranscriptBytes(bytes, restoreEditor = true, reserveFooter = true)

proc expandTailBlock*()

proc deliverFinishedBtw*() =
  ## Commit finished `:btw` side answers to scrollback.
  ##
  ## The `:btw` service point, on the thread that owns the live history
  ## (the controller). Reached from every window the controller waits in:
  ## the input wait at a rest, and — through `setNetPollTickHook` and
  ## `setToolWaitTickHook` — the streaming, backoff and tool waits of a
  ## running turn. Two jobs, in order:
  ##
  ## 1. Fire the questions posted since the last call. A `:btw` typed
  ##    mid-turn only posts (the input thread must not read the history);
  ##    the request is built here, so it speaks to the conversation as it
  ##    stood when the owner got around to it — within one poll tick.
  ## 2. Deliver finished answers. Each lands the moment it arrives, turn
  ##    or no turn, as its own dim `!` quote block under the `?` question
  ##    item, an aside an interrupt dropped lands as a dim
  ##    `! interrupted by user`, and a failed one as the usual error line.
  ##    Its burned tokens are ledgered and summed onto the token bar exactly
  ##    like a verifier check's — but only at a rest: a running turn owns
  ##    the session's counters and the bar until it parks, so an answer
  ##    that lands mid-turn is painted now and ledgered (`stashBtwUsage`)
  ##    at the next rest, oldest first.
  ##
  ## A wizard modal that owns the screen waits the answer out; the next
  ## tick delivers. The poll also frees retired (cancelled, still
  ## socket-bound) workers, so it runs unconditionally.
  if inputModalActive.load(moAcquire): return
  if inputMessages == nil or inputSession == nil or inputProfile == nil:
    return
  {.cast(gcsafe).}:
    for question in takePostedBtw():
      if not startBtw(question, inputMessages[], inputProfile[]):
        let errBytes = errLnS("btw: could not start the side question")
        termengine.noteNonMessageTail(errBytes, inputMessages[].len)
        commitTranscriptBytes(errBytes, restoreEditor = true)
    var replies: seq[BtwReply]
    pollBtw(replies)
    # Trace the in-turn beats and every beat with news; the idle rest
    # spin is covered by readInput's 1s heartbeat instead.
    if not replParkedAtInput.load(moAcquire) or replies.len > 0 or
        btwStashedLive() > 0 or postedBtwLive() > 0:
      testTrace("btw_trace", "deliver parked=" &
        $replParkedAtInput.load(moAcquire) & " replies=" & $replies.len &
        " stashedBefore=" & $btwStashedLive())
    let window = contextWindowFor(inputProfile[])
    if replParkedAtInput.load(moAcquire):
      # At a rest the session is stable: ledger what the running turn
      # made us park, then this poll's own answers, in arrival order.
      for u in takeStashedBtwUsage():
        debugOut &"btw deliver: at rest, ledgering stashed {u.totalTokens}"
        accountSideCallUsage(inputSession[], inputMessages[], u,
                             contextWindowFor(inputProfile[]))
      for r in replies:
        if r.answer.strip.len == 0: continue
        accountSideCallUsage(inputSession[], inputMessages[], r.usage,
                             contextWindowFor(inputProfile[]))
    else:
      for r in replies:
        debugOut &"btw deliver: turn running, stashing {r.usage.totalTokens}"
        stashBtwUsage(r.usage)
    for r in replies:
      if not r.cancelled and r.answer.strip.len > 0:
        # The `@?` reference: the newest delivered aside, question and
        # answer together.
        inputSession[].lastBtwQ = r.question
        inputSession[].lastBtwA = r.answer
      if not r.cancelled and r.answer.strip.len > 0:
        # The aside's log record at its scrollback anchor: replayed on
        # resume through the same formatter, never a wire message.
        inputSession[].btwAsides.add BtwAsideRecord(
          after: inputMessages[].len, isQuestion: false,
          text: r.answer, usage: r.usage)
      paintBtwReply(r, window)
    if replies.len > 0:
      debugOut &"btw deliver: parked={replParkedAtInput.load(moAcquire)} " &
        &"replies={replies.len}"
    # Ctrl-O on a finished bash view: the input thread hands the repaint
    # over (it may not read the live messages), so the controller runs it
    # here at its beat - parked at the prompt or mid-turn alike.
    if consumeTailExpandRequest():
      expandTailBlock()

proc installAsideTicks*() =
  ## Hand `:btw` the controller's in-turn beats. A turn holds the prompt
  ## through three long waits — the stream, a retry backoff, a running
  ## tool — and the owner of the live history is free in none of them
  ## except at those poll windows. Terminal frontends only: the library
  ## runs its commands at a rest and fulfils the question itself.
  setNetPollTickHook(deliverFinishedBtw)
  setToolWaitTickHook(deliverFinishedBtw)

type
  RemoteInputPollHook* = proc(line: var string; emptySubmit: var bool;
                              isDetach: var bool; detachForce: var bool;
                              detachMode: var string): bool {.closure.}

var remoteInputPollHook*: RemoteInputPollHook
  ## Optional hook polled during `readInput` so an embedded interactive RPC
  ## server can deliver remote prompts or handoff/detach triggers cleanly on
  ## the main controller thread.

proc expandTailBlock*() =
  ## Ctrl-O on a finished bash view, at the idle prompt or while a turn
  ## streams: switch the newest bash view to expanded, in place. The
  ## committed rows cannot be edited one by one, so the screen above the
  ## prompt is re-rendered from the model - the rebreak window a resize
  ## already uses - with that one block's fold open. Every other block
  ## re-renders exactly as it was, so the newest bash view is the only one
  ## that changes. With no bash call to grow, the idle key keeps its old
  ## meaning, the `:show` detail block; mid-turn there is nothing stable to
  ## append, so the press is a no-op.
  if inputSession == nil: return
  let parked = replParkedAtInput.load(moAcquire)
  let log = inputSession[].toolLog
  var bashIdx = 0
  for i in countdown(log.len - 1, 0):
    if log[i].kind == akBash:
      bashIdx = i + 1
      break
  if bashIdx == 0:
    if not parked: return
    let body = showToolS("", log)
    if body.len > 0:
      let bytes = plainCommandBodyBytes(body)
      if inputMessages != nil:
        termengine.noteNonMessageTail(bytes, inputMessages[].len)
      commitTranscriptBytes(bytes, restoreEditor = true)
    return
  noteExpandedToolIdx(bashIdx)
  # This thread holds the live messages, so the rebreak provider may read
  # them here though it is not parked at the prompt.
  beginOwnedTailRebreak()
  try:
    termengine.renderFooter(currentFrameFromModel(), inputThreadRunning,
                            inputEditor, forceRebreak = true)
  finally:
    endOwnedTailRebreak()

proc readInput*(editor: var minline.LineEditor, done: var bool,
                 emptySubmit: var bool,
                 attachments: var seq[SubmittedAttachment];
                 displayText: var string): string

proc readInput*(editor: var minline.LineEditor, done: var bool,
                 emptySubmit: var bool): string =
  var attachments: seq[SubmittedAttachment]
  var displayText = ""
  readInput(editor, done, emptySubmit, attachments, displayText)

proc readInput*(editor: var minline.LineEditor, done: var bool,
                 emptySubmit: var bool,
                 attachments: var seq[SubmittedAttachment];
                 displayText: var string): string =
  ## Read a line submitted by the persistent input thread. The same
  ## ``minline.readLineWith`` path owns idle prompt input and active-turn
  ## buffered input; the controller only consumes completed lines here.
  ## ``emptySubmit`` is set only when a submitted line was blank — the
  ## controller's continue-the-session gesture. The other ``""`` returns
  ## (an idle Ctrl-C / ESC) leave it false so they stay no-ops.
  ensureInputThreadStarted()
  # Arriving at the prompt ends the "during a turn" window: a SIGINT from
  # that window already cancelled its turn and must not also quit here.
  clearSigintIdleExit()
  var loggedArrival = false
  var lastBeat = 0.0
  while true:
    if not loggedArrival:
      loggedArrival = true
      debugOut &"readInput: parked={replParkedAtInput.load(moAcquire)} " &
        &"jobs={btwJobsLive()} retired={btwRetiredLive()}"
    let nowS = epochTime()
    if nowS - lastBeat >= 1.0:
      lastBeat = nowS
      when defined(macosx):
        debugOut &"rest beat: parked={replParkedAtInput.load(moAcquire)} " &
          &"stash={btwStashedLive()} jobs={btwJobsLive()} " &
          &"retired={btwRetiredLive()} posted={postedBtwLive()} " &
          &"turnActive={turnActive()} pendingWrite={settingConfigWritePending}"
    # The wait is also the delivery window for async side questions: a
    # finished `:btw` worker lands its answer here, between keystrokes,
    # without the prompt ever having blocked for it. It is also the rest
    # where a mid-turn settings command's deferred config write runs.
    deliverFinishedBtw()
    flushSettingConfig()
    pumpBriefStatus()
    if not inputThreadRunning and inputEditor != nil:
      ensureInputThreadStarted()
    var line = ""
    attachments.setLen 0
    displayText = ""
    var echoRows = 0
    var cmdWasQuit = false
    var wasInterrupt = false
    if consumeQueuedInput(line, attachments, echoRows, cmdWasQuit, wasInterrupt,
        displayText):
      navigatedUp = false
      editor.echoRows = echoRows
      if line.strip == "" and attachments.len == 0:
        # Empty submission must leave the prompt/footer on the same visual
        # floor instead of drifting downward. The input thread's editor
        # already repainted itself after Enter, so its row model is live;
        # repainting the current footer frame walks up from it and redraws
        # everything at the same anchor.
        if liveEditorFooterAnchored():
          termengine.renderFooter(footerFrame(fatPromptState),
                                  inputThreadRunning, inputEditor)
        releaseIdleSubmittedInput()
        emptySubmit = true
        return ""
      if displayText.len == 0: displayText = line
      return line
    if wasInterrupt:
      # An idle Ctrl-C / ESC: the input thread already repainted the empty
      # prompt in place, so no walk-back. Just clear the idle-submitted flag
      # and return to the prompt loop.
      navigatedUp = false
      releaseIdleSubmittedInput()
      return ""
    if cmdWasQuit:
      done = true
      return ""
    if pendingTermSignal() != 0:
      done = true
      return ""
    if consumeSigintIdleExit():
      # SIGINT from outside while idle (kill -INT from a supervisor like
      # mpx): exit through the same path as :q, so the terminal restore
      # runs on the owning thread instead of dying with the tty raw.
      done = true
      return ""
    if remoteInputPollHook != nil:
      var rLine = ""
      var rEmpty = false
      var rDetach = false
      var rForce = false
      var rMode = ""
      if remoteInputPollHook(rLine, rEmpty, rDetach, rForce, rMode):
        navigatedUp = false
        editor.echoRows = 0
        if rDetach:
          var cmd = if rForce: ":detach!" else: ":detach"
          if rMode == "headless": cmd.add " headless"
          return cmd
        if rEmpty:
          emptySubmit = true
          return ""
        return rLine
    sleep 5

# ---------- Command dispatcher ----------

proc goalEditScratch*(): string =
  ## The scratch copy `:goal edit` round-trips the goal text through.
  getTempDir() / "3code-goal-edit.md"

# `inlineEdits`: editors the input thread already ran (see
# `openGoalEditNow`), guarded by `inlineEditsLock`.
# `goalEditSnap*`: controller-published snapshot of current goal text
# and mode conflict status so `openGoalEditNow` on the input thread
# never dereferences live `messages` (`JsonNode` ref) or `goalSteps`
# concurrently with the controller thread.
var
  inlineEditsLock: Lock
  inlineEdits: seq[tuple[path: string, code: int]]
  goalEditSnapLock: Lock
  goalEditSnapValid = false
  goalEditSnapConflict = false
  goalEditSnapText = ""
initLock(inlineEditsLock)
initLock(goalEditSnapLock)

proc publishGoalEditSnapshot*(messages: JsonNode; steps: seq[GoalStepRecord]) =
  ## Snapshot goal-edit inputs on the controller thread before handing
  ## control to a turn or idle wait.
  let conflict = not noMode(conflictingMode(goalMode, ".", messages, steps))
  let text = goalTextFromMessages(messages)
  withLock goalEditSnapLock:
    goalEditSnapConflict = conflict
    goalEditSnapText = text
    goalEditSnapValid = true

proc takeInlineEdit*(path: string): int =
  ## The exit status of an editor already run over `path`, removed from
  ## the record; -1 when none was.
  result = -1
  withLock inlineEditsLock:
    for i, e in inlineEdits:
      if e.path == path:
        result = e.code
        inlineEdits.delete(i)
        break

proc openGoalEditNow*(): bool =
  ## `:goal edit` typed mid-turn: put the editor in front of the user at
  ## once, on the input thread (which owns stdin), reading only the
  ## lock-protected controller snapshot instead of touching live
  ## `messages`/`goalSteps` across threads.
  var conflict = false
  var text = ""
  var valid = false
  withLock goalEditSnapLock:
    valid = goalEditSnapValid
    conflict = goalEditSnapConflict
    if goalEditSnapText.len > 0:
      text = newString(goalEditSnapText.len)
      copyMem(addr text[0], unsafeAddr goalEditSnapText[0], goalEditSnapText.len)
  if not valid or conflict:
    return false
  let scratch = goalEditScratch()
  try:
    writeFile(scratch, text)
  except OSError, IOError:
    return false
  let code = runExternalEditor(scratch)
  withLock inlineEditsLock:
    inlineEdits.add (scratch, code)
  true

proc openGoalEditNow*(messages: JsonNode; steps: seq[GoalStepRecord]): bool =
  ## Compatibility overload for single-threaded callers/tests: publishes
  ## the snapshot first and delegates to the lock-safe path.
  publishGoalEditSnapshot(messages, steps)
  openGoalEditNow()

proc modeVerbResult*(m: ModeDesc; parts: seq[string]; arg: string;
                    forced: bool; session: var Session;
                    messages: JsonNode): tuple[ok: bool, line: string,
                                               armed: bool,
                                               armText: string] =
  ## The whole `:<verb>` grammar, one mode descriptor in, one response
  ## line out: bare = status, bare with `!` or `cancel` = retire,
  ## `new TEXT` / bare TEXT = arm (balking at a live mode without `!`),
  ## `edit` = revise the live text in $VISUAL/$EDITOR (the mode's own
  ## file for file modes, a scratch copy of the goal text for a
  ## transcript mode). A successful arm answers with no line at all -
  ## the `⚑` kickoff item the controller commits is the arm's whole
  ## announcement, and an echoed command or receipt line would only
  ## repeat the goal text. `armed` with `armText` marks every
  ## arm/re-arm path so the controller appends the kickoff message and
  ## starts the mode's turn immediately.
  result.ok = true
  # Captured before any mutation: the retire/clear messages print after
  # the file is renamed away, when the live-file label lookup would
  # fall back to the legacy name.
  let label = modeFileLabel(m)
  let retiredName =
    if label != m.fileName: storeBaseName(m.cancelledName)
    else: m.cancelledName
  if parts.len == 0 and not forced:
    if modeArmed(m, ".", messages, session.goalSteps):
      result.line = readModeText(m, ".", messages).strip
    else:
      result.ok = false
      result.line = "no " & m.name & " active; arm one with " & m.verb &
        " <text>"
  elif parts.len == 0 or parts[0] in ["cancel", "abort"]:
    if parts.len > 1:
      result.ok = false
      result.line = m.verb & " " & parts[0] & " takes no argument (abort retires " &
        "the whole " & (if m.transcript: m.name else: label) & ")"
    elif m.transcript:
      if retireGoalCancelled(session, messages):
        # Saved right here, not at the next turn: the retirement step
        # is the goal's whole persisted state, so a kill before another
        # save must not resurrect the goal on resume.
        try:
          saveSession(session, messages)
          result.line = m.name & " cancelled"
        except SessionSaveError as e:
          result.line = e.msg
      else:
        result.ok = false
        result.line = "no " & m.name & " active"
    else:
      let (cok, cerr) = cancelMode(m)
      if not cok:
        result.ok = false
        result.line = cerr
      else:
        result.line = m.name & " cancelled (" & label &
          " renamed to " & retiredName & ")"
  elif parts[0] == "new":
    if parts.len == 1:
      result.ok = false
      result.line = "usage: " & m.verb & " new <text>"
    else:
      let text = arg[parts[0].len .. ^1].strip
      let (gok, gerr) = startMode(m, text, force = forced, ".",
                                  messages, session.goalSteps)
      if not gok:
        result.ok = false
        result.line = gerr
      else:
        # No response line of the verb's own: the controller's arm
        # receipt is the announcement.
        result.armed = true
        if m.transcript: result.armText = text
  elif parts[0] == "edit" and parts.len == 1:
    if m.transcript:
      # `:goal edit`: there is no goal file to open, so the live text
      # round-trips through a scratch copy in $VISUAL/$EDITOR. A
      # changed text re-arms (the new kickoff supersedes the old
      # goal), an emptied or removed buffer retires the live goal, an
      # unchanged one is a no-op.
      let before = goalTextFromMessages(messages)
      let scratch = goalEditScratch()
      # Typed mid-turn, the input thread already opened the editor over the
      # scratch (`openGoalEditNow`); its exit status is all that is left to
      # pick up - taken here, so a refusal below never leaves it for a
      # later edit to pick up.
      let inlineCode = takeInlineEdit(scratch)
      let other = conflictingMode(m, ".", messages, session.goalSteps)
      if not noMode(other):
        result.ok = false
        result.line = other.name & " mode is already active; harness " &
          "modes are mutually exclusive - cancel it first with " &
          other.verb & "!"
        if inlineCode >= 0: discard tryRemoveFile(scratch)
      else:
        try:
          var code = inlineCode
          if code < 0:
            writeFile(scratch, before)
            code = runExternalEditor(scratch)
          let after = try: readFile(scratch) except CatchableError: ""
          discard tryRemoveFile(scratch)
          if code != 0:
            result.ok = false
            result.line = "editor exited with status " & $code
          elif after.strip == before.strip and before.strip.len > 0:
            # Unchanged is a no-op even when the goal retired behind the
            # editor (a satisfied check landed while it held the screen):
            # re-arming the same text would resurrect a goal the check
            # just closed. An empty before-text is the never-armed edit:
            # it stays with the emptied branch below ("not armed").
            result.line = m.name & " unchanged"
          elif after.strip.len == 0:
            if retireGoalCancelled(session, messages):
              try:
                saveSession(session, messages)
                result.line = m.name & " cleared"
              except SessionSaveError as e:
                result.line = e.msg
            else:
              result.line = m.name & " not armed (nothing written)"
          else:
            let (gok, gerr) = startMode(m, after, force = true, ".",
                                        messages, session.goalSteps)
            if not gok:
              result.ok = false
              result.line = gerr
            else:
              result.armed = true
              result.armText = after
        except OSError, IOError:
          result.ok = false
          result.line = getCurrentExceptionMsg()
    else:
      # `edit` opens the file even when it has to be created: an empty
      # buffer in $VISUAL/$EDITOR beats a usage error. Creating the file is
      # still an arm-shaped write, so a live OTHER mode refuses exactly
      # like `new` would; and a file this command created that the editor
      # leaves empty (or removes) is dropped, not renamed - there is no
      # mode to retire, and a stray empty file would arm one anyway
      # (bare existence is the whole protocol).
      var created = false
      let modePath = modeFilePath(m, ".")
      if not fileExists(modePath):
        let other = conflictingMode(m)
        if other.name != "":
          result.ok = false
          result.line = modeFileLabel(other) & " (" & other.name & " mode) is " &
            "already active; harness modes are mutually exclusive - cancel " &
            "it first with " & other.verb & "!"
        else:
          try:
            createDir(modePath.parentDir)
            writeFile(modePath, "")
            created = true
          except OSError, IOError:
            result.ok = false
            result.line = getCurrentExceptionMsg()
      if result.ok:
        let before = readModeText(m)
        let code = runExternalEditor(modePath)
        proc createdLeftEmpty(): bool =
          created and (not fileExists(modePath) or
            readModeText(m).strip.len == 0)
        if code != 0:
          result.ok = false
          result.line = "editor exited with status " & $code
          if createdLeftEmpty(): discard tryRemoveFile(modePath)
        elif createdLeftEmpty():
          if fileExists(modePath): discard tryRemoveFile(modePath)
          result.line = m.name & " not armed (nothing written to " &
            label & ")"
        elif not fileExists(modePath):
          result.line = m.name & " cancelled (" & label &
            " removed in the editor)"
        elif readModeText(m).strip.len == 0:
          let (cok, cerr) = cancelMode(m)
          if not cok:
            result.ok = false
            result.line = cerr
          else:
            result.line = m.name & " cleared (" & label &
              " renamed to " & retiredName & ")"
        else:
          let after = readModeText(m)
          let verr = m.validate(after)
          if verr.len > 0:
            result.ok = false
            result.line = verr
          elif after != before:
            result.armed = true
          else:
            result.line = label & " unchanged"
  else:
    let (gok, gerr) = startMode(m, arg, force = forced, ".",
                                messages, session.goalSteps)
    if not gok:
      result.ok = false
      result.line = gerr
    else:
      result.armed = true
      if m.transcript: result.armText = arg

proc cyberVerbResult*(parts: seq[string]; arg: string; forced: bool;
                      session: var Session; messages: JsonNode):
    tuple[ok: bool, line: string, armed: bool, armText: string] =
  ## Command grammar for `:cyber`:
  ##   - `:cyber`                show the active plan (or planning prompt)
  ##   - `:cyber abort|cancel` / `:cyber!`  abort and retire active plan
  ##   - `:cyber new TEXT` / `:cyber TEXT` / `:cyber! TEXT`  start planning
  ##   - `:cyber edit`           edit `<store>/cyber` in $VISUAL/$EDITOR
  result.ok = true
  let cwd = if session.cwd.len > 0: session.cwd else: "."
  let label = cyberPlanDisplayPath(cwd)
  if parts.len == 0 and not forced:
    if cyberActive(cwd):
      let body = readCyberPlan(cwd).strip
      if body.len > 0:
        result.line = body
      else:
        let st = loadCyberState(cwd)
        result.line = "cybernetic planning active: " & st.prompt
    else:
      result.ok = false
      result.line = "no cybernetic active; arm one with :cyber <text>"
  elif parts.len == 0 or parts[0] in ["cancel", "abort"]:
    if parts.len > 1:
      result.ok = false
      result.line = ":cyber " & parts[0] & " takes no argument (abort retires the whole cybernetic plan)"
    else:
      let (cok, cerr) = abortCyberRun(cwd)
      if not cok:
        result.ok = false
        result.line = cerr
      else:
        session.goalNotified = false
        result.line = "cybernetic aborted (" & label & " retired to " &
          CyberCancelledName & ")"
  elif parts[0] == "new":
    if parts.len == 1:
      result.ok = false
      result.line = "usage: :cyber new <text>"
    else:
      let text = arg[parts[0].len .. ^1].strip
      let (gok, gerr) = startCyberRun(cwd, text, force = forced,
                                      messages, session.goalSteps)
      if not gok:
        result.ok = false
        result.line = gerr
      else:
        result.armed = true
        result.armText = text
  elif parts[0] == "edit" and parts.len == 1:
    let planPath = cyberPlanPath(cwd)
    var created = false
    if not fileExists(planPath):
      if goalActiveIn(messages, session.goalSteps):
        result.ok = false
        result.line = "goal mode is already active; harness modes are " &
          "mutually exclusive - abort it first with :goal abort"
      else:
        try:
          createDir(planPath.parentDir)
          writeFile(planPath, "")
          created = true
        except OSError, IOError:
          result.ok = false
          result.line = getCurrentExceptionMsg()
    if result.ok:
      let before = readCyberPlan(cwd)
      let code = runExternalEditor(planPath)
      proc createdLeftEmpty(): bool =
        created and (not fileExists(planPath) or readCyberPlan(cwd).strip.len == 0)
      if code != 0:
        result.ok = false
        result.line = "editor exited with status " & $code
        if createdLeftEmpty(): discard tryRemoveFile(planPath)
      elif createdLeftEmpty():
        if fileExists(planPath): discard tryRemoveFile(planPath)
        result.line = "cybernetic not armed (nothing written to " & label & ")"
      elif not fileExists(planPath):
        discard abortCyberRun(cwd)
        session.goalNotified = false
        result.line = "cybernetic aborted (" & label & " removed in the editor)"
      elif readCyberPlan(cwd).strip.len == 0:
        let (cok, cerr) = abortCyberRun(cwd)
        session.goalNotified = false
        if not cok:
          result.ok = false
          result.line = cerr
        else:
          result.line = "cybernetic cleared (" & label & " retired to " &
            CyberCancelledName & ")"
      else:
        let after = readCyberPlan(cwd)
        let verr = validateCyberPlan(after)
        if verr.len > 0:
          result.ok = false
          result.line = verr
        elif after != before:
          let doc = parseCyberPlan(after)
          var st = loadCyberState(cwd)
          st.active = true
          if st.prompt.len == 0: st.prompt = doc.title
          let nextIdx = nextPendingTaskIndex(doc)
          if st.phase in {cpInactive, cpPlanning}:
            st.phase = if nextIdx >= 0: cpTask else: cpFinalReview
            st.currentTaskIndex = nextIdx
          elif st.phase == cpUpdating:
            st.canonicalTasks = doc.tasks
          saveCyberState(cwd, st)
          result.armed = true
        else:
          result.line = label & " unchanged"
  else:
    let (gok, gerr) = startCyberRun(cwd, arg, force = forced,
                                    messages, session.goalSteps)
    if not gok:
      result.ok = false
      result.line = gerr
    else:
      result.armed = true
      result.armText = arg

proc sandboxRuleBody*(sc: SandboxCmd; messages: var JsonNode;
    ok: var bool): string =
  ## Apply one parsed policy operation from the idle prompt and build its
  ## answer: the scrollback item is the edit itself (icon plus diff), and
  ## the operation is printed to the model - without the colon - as a user
  ## message, so the next turn sees the policy it stands on. The executor
  ## is the same one the waiting ask uses; only the emission is the
  ## caller's.
  let res = sandbox.applySandboxCmd(sc, sandbox.lastAskDisplayPath())
  if not res.ok:
    ok = false
    return cmdErrorS(res.error)
  if res.message.len > 0:
    messages.add %*{"role": "user", "agentSent": true,
      "content": res.message}
  if res.diff.removed.len > 0 or res.diff.added.len > 0:
    return sandboxChangeBytes(res.diff)
  if res.receipt.len > 0:
    return cmdResponseS(res.receipt)
  cmdResponseS("sandbox unchanged")

# ---------------------------------------------------------------------------
# Snapshot apply (:snap apply)
# ---------------------------------------------------------------------------

var pendingApply: ConflictResolution
var pendingApplyActive = false
var pendingApplySnap = ""

proc clearPendingApply() =
  pendingApplyActive = false
  pendingApplySnap = ""
  pendingApply = ConflictResolution()

proc buildApplyReconfirm*(res: ConflictResolution): ApplyReconfirmProc =
  ## Reuse the user's approved decisions when a parent drift leaves the
  ## conflicts byte-for-byte the same; any changed conflict asks for a
  ## fresh `:snap apply` review instead of auto-applying.
  result = proc (newPlan: SnapPlan; previousOps: seq[PlanOp]):
      ApplyReconfirmResult {.closure.} =
    if not conflictsEqual(res.plan, newPlan):
      return ApplyReconfirmResult(ok: false, error: "parent changed after " &
        "approval; run :snap apply again to review the new conflict(s)")
    var ops = newPlan.ops
    for fc in res.files:
      var conf: PlanConflict
      var found = false
      for c in newPlan.conflicts:
        if c.kind == ckTextHunks and c.path == fc.path:
          conf = c
          found = true
          break
      if not found:
        return ApplyReconfirmResult(ok: false,
          error: "approved conflict for " & fc.path &
            " is gone; run :snap apply again")
      var sides = initTable[string, HunkSide]()
      for d in fc.decisions:
        sides[d.hunkId] = if d.choice == hcSnap: hsSnap else: hsParent
      let rec = reconstructResolved(newPlan, conf, sides)
      if not rec.ok:
        return ApplyReconfirmResult(ok: false, error: rec.error)
      var tgt: TargetRecord
      var tgtFound = false
      for t in newPlan.targets:
        if t.path == fc.path:
          tgt = t
          tgtFound = true
          break
      if not tgtFound:
        return ApplyReconfirmResult(ok: false,
          error: "target disappeared from the plan: " & fc.path)
      if not (rec.hash == tgt.parent.hash and
          rec.executable == tgt.parent.executable):
        ops.add PlanOp(path: fc.path, kind: poWrite, content: rec.content,
          hash: rec.hash, executable: rec.executable)
    ops.sort(proc (x, y: PlanOp): int = cmp(x.path, y.path))
    ApplyReconfirmResult(ok: true, ops: ops, error: "")

type
  ApplyRunResult* = object
    ok*: bool
    committed*: bool
    alreadyCommitted*: bool
    noChanges*: bool
    movedOut*: bool
    removed*: bool
    name*: string
    parent*: string
    snapPath*: string
    retained*: string
    error*: string
    appliedCount*: int
    markerFailed*: bool

proc finishApplyRetire(session: var Session; ws, name, parent: string;
    parentLockHeld: bool; committed: bool; changed: int): ApplyRunResult =
  ## Shared retirement step after a successful commit/no-op. The parent
  ## lock retained by the commit (`parentLockHeld`) stays held across the
  ## transition so the session owns the parent it returns to; if the
  ## session stays in the snapshot the retained lock is released so a
  ## later retry re-acquires it cleanly.
  result = ApplyRunResult(name: name, parent: parent, snapPath: ws,
    committed: committed, noChanges: not committed, appliedCount: changed)
  let r = retireSnapForSession(session, ws, parentLockHeld = parentLockHeld)
  result.movedOut = r.movedOut
  result.removed = r.removed
  result.retained = r.retained
  result.error = r.error
  result.ok = r.ok
  if not r.movedOut and parentLockHeld:
    releaseDirLock(parent)

proc runApplyCommit*(session: var Session; ws, name, parent: string;
    plan: SnapPlan; ops: seq[PlanOp]; reconfirm: ApplyReconfirmProc):
    tuple[commit: ApplyCommitResult; run: ApplyRunResult] =
  let c = commitSnapApply(ws, plan, ops, ApplyCommitOptions(
    sessionPath: session.savePath, parentLockHeld: false,
    holdLockOnSuccess: true, reconfirm: reconfirm))
  result.commit = c
  if not c.ok:
    result.run = ApplyRunResult(name: name, parent: parent, snapPath: ws,
      error: c.error, appliedCount: ops.len)
    return
  let committed = c.outcome == aoCommitted
  let changed = if committed: c.applied.len else: 0
  var markerOk = true
  if committed:
    markerOk = markApplyCommitted(ws, "files=" & $changed)
  var run = finishApplyRetire(session, ws, name, parent,
    parentLockHeld = c.lockHeld, committed = committed, changed = changed)
  run.markerFailed = not markerOk
  result.run = run

proc cleanupCommittedApply*(session: var Session; ws, name, parent: string):
    ApplyRunResult =
  ## Finish a committed apply whose earlier cleanup failed: retire the
  ## workspace only, never replan or replay the merge.
  result = ApplyRunResult(name: name, parent: parent, snapPath: ws,
    committed: true, alreadyCommitted: true)
  let r = retireSnapForSession(session, ws, parentLockHeld = false)
  result.movedOut = r.movedOut
  result.removed = r.removed
  result.retained = r.retained
  result.error = r.error
  result.ok = r.ok

proc formatApplyRun*(run: ApplyRunResult):
    tuple[ok: bool; text: string; isErr: bool] =
  let name = "'" & run.name & "'"
  if run.ok:
    if run.alreadyCommitted:
      return (true, "snap " & name &
        " already committed; cleanup complete; working in " & run.parent, false)
    if run.committed:
      return (true, "snap " & name & " applied (" & $run.appliedCount &
        " file" & (if run.appliedCount == 1: "" else: "s") &
        "); working in " & run.parent, false)
    return (true, "snap " & name & " had no changes; working in " &
      run.parent, false)
  if run.movedOut:
    let state =
      if run.alreadyCommitted: "already committed"
      elif run.committed: "committed"
      else: "had no changes"
    var line = "snap apply: snap " & name & " " & state &
      ", but cleanup remains at "
    line.add (if run.retained.len > 0: run.retained else: run.snapPath)
    if run.error.len > 0: line.add ": " & run.error
    line.add " (reopen with :snap " & run.name &
      " and run :snap drop to finish cleanup)"
    return (false, line, true)
  if run.alreadyCommitted:
    var line = "snap apply: snap " & name &
      " already committed; cleanup is pending: "
    if run.error.len > 0: line.add run.error & " "
    line.add "(still in snap " & name &
      "; run :snap apply again to finish cleanup)"
    return (false, line, true)
  if run.committed:
    var line = "snap apply: snap " & name & " committed, but cleanup is pending: "
    if run.error.len > 0: line.add run.error & " "
    line.add "(still in snap " & name &
      "; run :snap apply again to finish cleanup)"
    if run.markerFailed:
      line.add " [warning: the committed marker could not be written]"
    return (false, line, true)
  var line = "snap apply: "
  if run.error.len > 0: line.add run.error
  else: line.add "could not return to the parent"
  line.add " (still in snap " & name & ")"
  (false, line, true)

proc formatApplyCommitFailure*(c: ApplyCommitResult):
    tuple[text: string; keepPending: bool] =
  case c.outcome
  of aoBusy:
    result.text = "snap apply: " & c.error &
      " (nothing applied; retry :snap apply when the parent is free)"
    result.keepPending = true
  of aoLockFailed:
    result.text = "snap apply: " & c.error & " (nothing applied)"
    result.keepPending = true
  of aoDrift:
    result.text = "snap apply: " & c.error &
      " (nothing applied; run :snap apply again)"
  of aoUnapproved:
    result.text = "snap apply: " & c.error &
      " (nothing applied; run :snap apply again)"
  of aoInvalid:
    result.text = "snap apply: " & c.error & " (nothing applied)"
  of aoFailed:
    var line = "snap apply: " & c.error
    if c.backupDir.len > 0:
      line.add " (backups kept at " & c.backupDir & ")"
    if c.restored:
      line.add " (parent restored to its pre-apply state; nothing " &
        "committed; rerun :snap apply)"
    else:
      line.add " (rollback incomplete; nothing committed; inspect the " &
        "backups before retrying)"
    result.text = line
    result.keepPending = c.restored
  of aoCommitted, aoNoChanges:
    result.text = "snap apply: unexpected commit outcome"

proc handleCommand*(cmd: string, messages: var JsonNode, session: var Session,
                   prof: var Profile, editor: var minline.LineEditor): bool =
  ## returns true if the input was a recognised command
  let res = handleCommandResult(cmd, messages, session, prof, editor)
  if not res.recognized:
    return false
  if res.body.len > 0:
    stdout.write res.body
    stdout.flushFile
  true

proc handleCommandResult*(cmd: string, messages: var JsonNode,
                          session: var Session, prof: var Profile,
                          editor: var minline.LineEditor): CommandResult =
  ## Execute a REPL command and return its terminal body instead of writing
  ## directly to scrollback. Command internals still use the legacy display
  ## helpers; their stdout is captured here so the outer controller can commit
  ## one high-level transcript item.
  let c = colonForm(cmd).strip
  if c.len == 0 or c[0] != ':':
    return CommandResult(recognized: false)
  # Same whitespace split as `classifyCommand`: a newline after the verb
  # (a pasted multi-line `:goal\n\n<text>`) is the separator, not part
  # of the command name.
  let sp = c.find(Whitespace)
  var name = if sp < 0: c else: c[0 ..< sp]
  let arg = if sp < 0: "" else: c[sp+1 .. ^1].strip
  let parts = arg.splitWhitespace()
  # Same force-marker and prefix rules `classifyCommand` applies; the
  # dispatcher needs the resolved name and the bang, not just a kind.
  let forced = not name.startsWith(":!") and name.endsWith("!")
  if forced: name = name[0 ..< ^1]
  let (canon, ambig) = canonicalCommandName(name)
  if ambig.len > 0:
    return CommandResult(recognized: true, ok: false, name: "command",
      body: cmdErrorS("ambiguous command: " & name & " is " & ambig &
        "  (try :help)"), disposition: cdTranscriptResult)
  name = canon
  let kind = classifyCommand(c)
  if kind == ckModal:
    stdout.write "\r\n"
    stdout.flushFile
    # The modal wizard runs each prompt on the input thread (see
    # `wizardReadLine`), so it owns `inputModalActive` and the
    # per-field save/restore dance itself. The controller only needs
    # to call the wizard and let it return. Cancel propagates as
    # `minline.InputCancelled` from `wizardReadLine`; we let it
    # propagate up to the outer `try` in `handleCommandResult` and
    # turn it into an empty `cdModal` return so the main loop
    # restores its idle state.
    var wizardBody = ""
    wizardPromptEngaged = false
    try:
      case name
      of ":provider":
        wizardBody = cmdProvider(arg, editor, prof)
        session.profileName = prof.name
        # A body from a command that never ran a wizard field (usage
        # errors, `update`/`rm` on an unknown name, the `new` report) is
        # a plain transcript result: echo the typed line, clear the
        # editor, land it in history - like every non-modal command.
        # A wizard that ran keeps cdModal: its own UI owns the screen
        # and the typed line is consumed by the wizard's fields.
        if wizardBody.len > 0 and not wizardPromptEngaged:
          return CommandResult(recognized: true, ok: false,
                               name: commandTitle(name, arg, false),
                               body: wizardBody, plainBody: false,
                               disposition: cdTranscriptResult,
                               preNewlineRows: 1)
      else:
        discard
    except minline.InputCancelled:
      discard
    return CommandResult(recognized: true, ok: true,
                         name: commandTitle(name, arg, true),
                         body: wizardBody,
                         disposition: cdModal)
  var ok = true
  var body = ""
  var armGoal = false
  var armMode: ModeDesc
  var armText = ""
  var btwQuestion = ""
  var armClearFollow = ""
  var replayHistory = false
  var detachReq = false
  var detachHeadless = false
  template resp(b: string) = body.add cmdResponseS(b)
  template respErr(b: string) = body.add cmdErrorS(b)
  template respUnknown() =
    ## The one unknown-command answer: the generic `else` arm and the
    ## compiled-out `:cyber` arm share it, so a name this build does not
    ## carry answers exactly like any other typo.
    ok = false
    # The snapshot verbs live under `:snap` now: a stale `:apply` or
    # `:drop` is pointed at its new spelling instead of a nearest guess.
    let moved = case name
      of ":apply", ":ap": ":snap apply"
      of ":drop", ":dr": ":snap drop"
      else: ""
    if moved.len > 0:
      respErr "unknown command: " & c & "  did you mean " &
        (if arg.len > 0: moved & " " & arg else: moved) & "?"
    else:
      let suggestion = nearestCommand(name)
      if suggestion != "":
        respErr "unknown command: " & c & "  did you mean " & suggestion & "?"
      else:
        respErr "unknown command: " & c & "  (try :help)"
  block dispatch:
    case name
    of ":!":
      # Direct shell command through the model's sandboxed executor;
      # output goes to scrollback only, never to the model. `c[2..^1]`
      # keeps the text after `:!` verbatim (unlike `arg`, which is
      # stripped). Streamed through the same live viewport a model-run
      # bash call uses, so lines appear while the command runs; the
      # caller's transcript commit folds the viewport into one item.
      let cmdText = if c.len > 2: c[2..^1] else: ""
      if cmdText.strip.len == 0:
        ok = false
        respErr "usage: :! <command>"
      else:
        if session.readCache == nil:
          session.readCache = newReadCache()
        let act = Action(kind: akBash, body: cmdText)
        var output = ""
        var code = -1
        var streamedShown = false
        withBarTick(currentBarLabel):
          try:
            (output, code, _) = runBashWithViewport(
              act, session.readCache, nil, session.toolLog.len + 1,
              addr streamedShown)
          except CatchableError as e:
            output = "ERROR: " & e.msg
            code = -1
        session.toolLog.add ToolRecord(banner: bannerFor(act), command: cmdText,
          output: output, code: code, kind: act.kind, plan: act.plan)
        if followTouchedFor(session.toolLog.len):
          # Live follow folded already: the output flowed to scrollback as
          # it streamed, so pin only the banner and the dump link.
          body.add toolBannerBytes(bannerFor(act), akBash, code,
            command = cmdText, idx = session.toolLog.len)
          body.add dumpLinkRowBytes(session.toolLog.len, output)
        else:
          body.add toolBannerBytes(bannerFor(act), akBash, code,
            command = cmdText, idx = session.toolLog.len)
          body.add toolResultBytes(akBash, output, code, session.toolLog.len)
        followFinish(session.toolLog.len)
        # Idle :! has no turn-end notice to report an interrupt.
        if code == 130 and InterruptedByUserMsg in output:
          body.add errLnS(InterruptedByUserMsg)
        if code != 0:
          ok = false
    of ":goal":
      let r = modeVerbResult(goalMode, parts, arg, forced, session, messages)
      if not r.ok:
        ok = false
        respErr r.line
      elif r.armed:
        armGoal = true
        armMode = goalMode
        armText = r.armText
      elif r.line.len > 0:
        resp r.line
    of ":cyber":
      # `:cyber` is absent from `CommandNames` only in a build that opts
      # out with `-d:noCybernetic`; the name then never resolves to the
      # mode, the arming arm stays behind the same switch so it cannot
      # name a mode the registry does not carry, and a typed `:cyber`
      # answers like any unknown command.
      when cyberneticBuild:
        let r = cyberVerbResult(parts, arg, forced, session, messages)
        if not r.ok:
          ok = false
          respErr r.line
        elif r.armed:
          armGoal = true
          armMode = cyberneticMode
          armText = r.armText
        elif r.line.len > 0:
          resp r.line
      else:
        respUnknown()
    of ":snap":
      # `:snap` owns the snapshot lifecycle of this tree: bare `:snap`
      # reports the current snapshot, `:snap NAME` (or `:snap!` for the
      # next free name) enters or reopens a workspace, `:snap apply
      # [yes]` merges it back into the parent and `:snap drop` discards
      # it. The verb is the first word, so a workspace may not be named
      # `apply` or `drop`.
      let verb = if parts.len > 0: parts[0].toLowerAscii else: ""
      if verb == "apply":
        # `:snap apply` merges the snapshot's edits back into the parent
        # three-way, resolves conflicting text hunks through the provider
        # and asks for explicit approval (`:snap apply yes`), commits
        # under the parent directory lock (retained across the
        # transition) and returns the same conversation to the parent
        # through the shared retirement path. A committed apply whose
        # cleanup failed leaves a marker in the workspace so a retry can
        # only finish cleanup and never replay the merge; an unapplied
        # failure leaves no marker and can be retried normally.
        let insideSnap = discoverSnapWorkspace(safeCwd())
        let args = if parts.len > 1: parts[1 .. ^1] else: @[]
        let confirmMode = args.len == 1 and args[0].toLowerAscii() == "yes"
        if args.len > 1 or (args.len == 1 and not confirmMode):
          ok = false
          respErr "usage: :snap apply [yes]"
        elif not insideSnap.found:
          ok = false
          respErr "snap apply: not inside a snapshot"
        elif pendingSnapActive():
          ok = false
          respErr "snap apply: a pending snap is still waiting to be named"
        elif turnActive():
          ok = false
          respErr "snap apply: cannot apply during an active turn"
        elif not noMode(activeMode(".", messages, session.goalSteps)):
          ok = false
          respErr "snap apply: " &
            activeMode(".", messages, session.goalSteps).name &
            " mode is active; cancel or finish it first"
        else:
          let ws = insideSnap.root
          let name = insideSnap.name
          let parent = insideSnap.parent
          try:
            if applyCommitted(ws):
              # Already committed: never replan or replay the merge. Finish
              # cleanup when the workspace holds no newer edits; otherwise
              # leave the workspace intact and refuse.
              clearPendingApply()
              let plan = planSnap(ws)
              if plan.ops.len > 0 or plan.conflicts.len > 0:
                ok = false
                respErr "snap apply: snap '" & name & "' was already " &
                  "committed; the workspace has newer edits that were not " &
                  "merged (run :snap drop to discard them)"
              else:
                let run = cleanupCommittedApply(session, ws, name, parent)
                let f = formatApplyRun(run)
                ok = f.ok
                if f.isErr: respErr f.text else: resp f.text
            elif confirmMode:
              if not (pendingApplyActive and pendingApplySnap == ws):
                ok = false
                respErr "snap apply: no proposed resolutions to confirm; " &
                  "run :snap apply first"
              else:
                let res = pendingApply
                if not approveResolution(res,
                    proc (proposal: string): bool = true):
                  ok = false
                  clearPendingApply()
                  respErr "snap apply: resolutions were not approved"
                else:
                  let rc = runApplyCommit(session, ws, name, parent,
                    res.plan, res.ops, buildApplyReconfirm(res))
                  if not rc.commit.ok:
                    let f = formatApplyCommitFailure(rc.commit)
                    ok = false
                    if not f.keepPending: clearPendingApply()
                    respErr f.text
                  else:
                    clearPendingApply()
                    let f = formatApplyRun(rc.run)
                    ok = f.ok
                    if f.isErr: respErr f.text else: resp f.text
            else:
              clearPendingApply()
              let plan = planSnap(ws)
              let res = resolveSnapPlan(prof, plan)
              if not res.ok:
                ok = false
                case res.outcome
                of roRefused: respErr "snap apply: " & res.error
                of roInterrupted:
                  respErr "snap apply: resolution interrupted " &
                    "(nothing applied)"
                of roMalformed:
                  respErr "snap apply: " & res.error & " (nothing applied)"
                of roCallFailed:
                  respErr "snap apply: resolution call failed: " &
                    res.error & " (nothing applied)"
                else: respErr "snap apply: " & res.error
              elif res.outcome == roProposed and resolutionHasChoice(res):
                # A real choice exists: show the proposed resolutions and
                # wait for `:snap apply yes`.
                pendingApply = res
                pendingApplyActive = true
                pendingApplySnap = ws
                ok = true
                resp renderResolutionProposal(res)
                resp "apply these resolutions? run :snap apply yes to " &
                  "approve (nothing changed yet)"
              else:
                # Clean, or a proposed resolution with only one possible
                # outcome (a hunk whose two sides spell the same text):
                # there is nothing to choose, so nothing is shown and
                # nothing is confirmed — the batch commits straight away.
                let rc = runApplyCommit(session, ws, name, parent,
                  res.plan, res.ops,
                  (if res.outcome == roProposed: buildApplyReconfirm(res)
                   else: nil))
                if not rc.commit.ok:
                  ok = false
                  let f = formatApplyCommitFailure(rc.commit)
                  respErr f.text
                else:
                  let f = formatApplyRun(rc.run)
                  ok = f.ok
                  if f.isErr: respErr f.text else: resp f.text
          except CatchableError as e:
            ok = false
            respErr "snap apply: " & e.msg
      elif verb == "drop":
        # `:snap drop` discards the snapshot this session is in: verify
        # ownership and parent identity, acquire the parent lock (short
        # bounded wait; a busy parent leaves the session safely in the
        # snapshot), stop and reap session-owned children, close
        # workspace handles, chdir out, then remove only the validated
        # workspace directory. A deletion failure leaves the session in
        # the parent and reports the retained cleanup path. The same
        # conversation and chat file continue.
        let insideSnap = discoverSnapWorkspace(safeCwd())
        if parts.len > 1:
          ok = false
          respErr "usage: :snap drop"
        elif not insideSnap.found:
          ok = false
          respErr "snap drop: not inside a snapshot"
        elif pendingSnapActive():
          ok = false
          respErr "snap drop: a pending snap is still waiting to be named"
        elif turnActive():
          ok = false
          respErr "snap drop: cannot change workspaces during an active turn"
        elif not noMode(activeMode(".", messages, session.goalSteps)):
          ok = false
          respErr "snap drop: " &
            activeMode(".", messages, session.goalSteps).name &
            " mode is active; cancel or finish it first"
        else:
          try:
            let res = retireSnapForSession(session, safeCwd())
            if res.ok:
              clearPendingApply()
              ok = true
              resp "snap '" & res.name & "' discarded; working in " & res.parent
            elif res.movedOut:
              clearPendingApply()
              ok = false
              respErr "snap drop: snap '" & res.name &
                "' discarded, but cleanup remains at " & res.retained &
                (if res.error.len > 0: ": " & res.error else: "")
            elif res.stayedInSnap:
              ok = false
              respErr "snap drop: " & res.error & " (still in snap '" &
                res.name & "')"
            else:
              ok = false
              respErr "snap drop: " & res.error
          except CatchableError as e:
            ok = false
            respErr "snap drop: " & e.msg
      elif parts.len == 0 and not forced:
        # Bare `:snap` answers instead of creating: the snapshot this
        # session sits in (name, title, path, parent, age, whether an
        # apply is only waiting for cleanup), or — outside a snapshot —
        # what this tree has to reopen. A snapshot is only ever created
        # with an explicit name (`:snap NAME`) or with the force marker
        # (`:snap!`, the next free auto name).
        let insideSnap = discoverSnapWorkspace(safeCwd())
        if insideSnap.found:
          try:
            let m = validateSnapWorkspace(insideSnap.root)
            var lines = "snap '" & m.name & "' (created " &
              formatSnapAge(m.createdAt) & " ago)\n"
            if m.title.len > 0: lines.add "  title:  " & m.title & "\n"
            lines.add "  path:   " & insideSnap.root & "\n"
            lines.add "  parent: " & m.parent & "\n"
            if applyCommitted(insideSnap.root):
              lines.add "  state:  already committed; cleanup pending\n"
            lines.add "  :snap apply merges it back, :snap drop discards it"
            resp lines
          except ValueError as e:
            ok = false
            respErr "snap: " & e.msg
        else:
          let snaps = listSnapWorkspaces(safeCwd())
          if snaps.len == 0:
            resp "not in a snapshot; run :snap NAME to create one"
          else:
            var lines = "not in a snapshot; this tree has " & $snaps.len &
              " snapshot" & (if snaps.len == 1: "" else: "s") & ":\n"
            lines.add printSnapListS(snaps, "").replace("\r\n", "\n")
            lines.add "run :snap NAME to enter or create one"
            resp lines
      else:
        # `:snap NAME` creates that name or reopens it, and `:snap!` takes
        # the next free auto name. The transition moves this live session
        # (same process, same chat file) through the reversible
        # cwd-transition routine, so the same conversation continues in
        # the copy. Unsafe transitions are refused: an active turn, an
        # armed mode (its state is anchored to the tree being left), an
        # unnamed pending snap, or a session already inside a snapshot.
        let insideSnap = discoverSnapWorkspace(safeCwd())
        if parts.len > 1:
          ok = false
          respErr "usage: :snap [name]"
        elif insideSnap.found:
          ok = false
          respErr "snap: already in snap '" & insideSnap.name & "'"
        elif pendingSnapActive():
          ok = false
          respErr "snap: a pending snap is still waiting to be named"
        elif turnActive():
          ok = false
          respErr "snap: cannot switch workspaces during an active turn"
        elif not noMode(activeMode(".", messages, session.goalSteps)):
          ok = false
          respErr "snap: " &
            activeMode(".", messages, session.goalSteps).name &
            " mode is active; cancel or finish it first"
        else:
          try:
            let res = enterNamedSnap(absoluteRoot(safeCwd()),
              if parts.len == 0: "" else: parts[0])
            if not res.ok:
              ok = false
              if res.nameTaken:
                respErr "snap '" & res.name & "' already exists"
              else:
                case res.outcome
                of coCancelled: respErr "snap: creation cancelled"
                of coTooManyFiles:
                  respErr "snap: tree has too many files to snapshot"
                else: respErr "snap: could not create snap '" & res.name & "'"
            else:
              let t = switchCwd(session, res.path)
              if not t.ok:
                ok = false
                if res.created:
                  respErr "snap: " & t.error & " (created snap '" & res.name &
                    "' stays at " & res.path & ")"
                else:
                  respErr "snap: " & t.error
              elif res.created:
                clearPendingApply()
                resp "snap '" & res.name & "' created; working in " & res.path
              else:
                clearPendingApply()
                resp "continuing existing snap '" & res.name & "' (created " &
                  formatSnapAge(res.manifest.createdAt) & " ago)"
          except CatchableError as e:
            ok = false
            respErr "snap: " & e.msg
    of ":detach":
      detachReq = true
      detachHeadless = arg.strip.toLowerAscii in ["headless", "--headless", "-h"]
    of ":help", ":?":
      body.add renderHelpS()
    of ":tokens":
      if session.usage.totalTokens == 0:
        resp "no tokens used yet"
      else:
        let fresh = max(0, session.usage.promptTokens - session.usage.cachedTokens)
        let line = tokenSlot("↑", fresh) &
          "  " & tokenSlot("↻", session.usage.cachedTokens) &
          "  " & tokenSlot("↓", session.usage.completionTokens) &
          "  total " & humanTokens(session.usage.totalTokens)
        resp line
    of ":clear":
      # A `:clear <text>` arm reports its text through `followPrompt`: the
      # clear ran here, the controller sends `text` as the next ordinary
      # prompt on the fresh context. Keeps the same `.3log` file, session
      # identity, name, and cumulative usage; pre-clear history is archived
      # inside the same session so resume replays it with the clear divider.
      armClearFollow = arg
      rememberSpliceSources(session, messages)
      var hadContent = false
      if messages != nil and messages.kind == JArray:
        for msg in messages:
          if msg.kind == JObject and msg{"role"}.getStr != "system":
            hadContent = true
            break
      archiveAndClearContext(session, messages, buildSystemPrompt(prof))
      emitFatPromptEvent clearPendingHintEvent()
      emitFatPromptEvent clearBarEvent()
      # Same as akClear: the wiped conversation's resting label must not
      # outlive it into a later usage-less turn end.
      emitFatPromptEvent setRestingLabelEvent("")
      # Save the archived history only when there is something to keep; a
      # fresh session cleared before any turn must not materialize an empty
      # transcript.
      if session.savePath != "" and
          (hadContent or hasSavedSession(session.savePath)):
        try: saveSession(session, messages)
        except SessionSaveError: discard
      resp ClearDividerLine
    of ":model":
      body.add cmdModel(arg, prof)
      session.profileName = prof.name
    of ":provider":
      body.add cmdProvider(arg, editor, prof)
      session.profileName = prof.name
    of ":reasoning":
      body.add cmdReasoning(arg, prof)
    of ":tier":
      body.add cmdTier(arg, prof)
    of ":streaming":
      body.add cmdStreaming(arg)
    of ":verifier":
      body.add cmdVerifier(arg, prof)
    of ":notify":
      body.add cmdNotify(arg)
    of ":tab-title":
      body.add cmdTabTitle(arg)
    of ":setting":
      body.add cmdSetting(arg, prof)
    of ":retry":
      body.add cmdRetry(arg)
    of ":private":
      body.add cmdPrivate(arg, prof, session)
    of ":computer":
      body.add cmdComputer(arg, prof, session)
    of ":prompt":
      resp buildSystemPrompt(prof)
    of ":version":
      resp "3code v" & Version
    of ":plugins":
      resp pluginsListBody()
    of ":plugin":
      let verb = if parts.len == 0: "list" else: parts[0]
      case verb
      of "list":
        resp pluginsListBody()
      of "debug":
        if parts.len >= 2:
          case parts[1]
          of "on", "true", "1":
            setPluginTrace(true)
            resp "plugin trace on (goes to [settings] debug_log or stderr)"
          of "off", "false", "0":
            setPluginTrace(false)
            resp "plugin trace off"
          else:
            resp "usage: :plugin debug on|off"
        else:
          resp "plugin trace is " & (if pluginTraceOn: "on" else: "off")
      else:
        resp "usage: :plugin [list|debug on|off]  (also :plugins)"
    of ":sandbox", ":sb", ":a", ":f", ":d", ":allow", ":allow-dir", ":deny":
      # One grammar, one executor: the aliases (`:a` = `:sandbox allow`,
      # `:d` = `:sandbox deny`, `:f` = `:sandbox allow` for the target's
      # directory) parse into the same operation, and status (`show`,
      # `on`, `off`) stays separate from rule edits.
      let sc = parseSandboxCmd(c)
      case sc.kind
      of sckStatus:
        case sc.verb
        of svOn, svOff:
          body.add cmdSandboxSettingSelect($sc.verb)
        else:
          # `active` means this session enforces, `sandboxEnabled` is the
          # persisted setting, and a mid-session `:sandbox on` arms live.
          # Both on but the session unarmed only happens on a provider-stub
          # boot (the harness skips launch arming); name it instead of a
          # bare "not active" that reads like the setting did not take.
          var shown = sandboxStatusLine()
          if sandboxEnabled and sandbox.active:
            discard sandbox.reloadIfChanged(getCurrentDir())
            shown.add "\n\n" & sandbox.renderSandbox(sandbox.current)
          resp shown
      of sckAnswer:
        # A bare answer is a decision for a waiting ask, never a rule
        # write: with no card up there is nothing to decide, and the
        # prompt says so instead of quietly editing the policy.
        ok = false
        respErr("no sandbox ask is waiting  (bare " & sc.canon &
          " answers the ask card; give a path to write a rule)")
      of sckRule:
        body.add sandboxRuleBody(sc, messages, ok)
      of sckInvalid:
        ok = false
        respErr "unknown :sandbox verb: " & sc.verbName &
          "  (show, on, off, allow, readonly, deny, ask, clear, edit)"
      of sckNone:
        discard
    of ":show", ":s":
      block followOrDump:
        let running = runningToolViewportIdx()
        var n = 0
        if arg.strip.len > 0:
          try:
            n = parseInt(arg.strip)
          except ValueError:
            body.add showToolS(arg, session.toolLog)  # its not-a-number err
            break followOrDump
        if running > 0 and (n == 0 or n == running):
          # `:show N` on the running call (or bare `:show` mid-run): flush
          # what the capped viewport holds and follow the rest live.
          let (fidx, fok, fnote) = startFollowRunning()
          if fok:
            # Ctrl-O toggles the follow off again (the same key that
            # started it), and every terminal delivers that byte: the
            # stop hint names it, not a Ctrl+digit chord the terminal may
            # never report.
            resp &"following T{fidx} live · :unshow or Ctrl-O to stop"
          elif n > 0 and n <= session.toolLog.len:
            body.add showToolS($n, session.toolLog)  # finished meanwhile
          else:
            respErr "show: " & fnote
        else:
          body.add showToolS(arg, session.toolLog)
    of ":cmd":
      # `:cmd [N]` prints the full command text of bash tool call N
      # (default: the last); `:cmd [N] edit` opens that text in
      # $VISUAL/$EDITOR. The read-the-whole-multiline-command route the
      # banner's linked `+N lines` tail also offers as a click.
      let wantsEdit = parts.len > 0 and parts[^1] == "edit"
      let nArg =
        if wantsEdit: parts[0 ..< parts.len - 1].join(" ")
        else: arg
      if wantsEdit:
        let (sel, err) = resolveBashCmd(nArg, session.toolLog)
        if err.len > 0:
          # Pre-styled by the resolver (`hintLnS`/`errLnS`), like the
          # `:show`/`:cmd` view bodies.
          body.add err
        else:
          let msg = cmdEditExternal(sel + 1, session.toolLog[sel].command)
          if msg.startsWith("error:"):
            ok = false
            respErr msg
          else:
            resp msg
      else:
        body.add showCmdS(nArg, session.toolLog)
    of ":unshow":
      let fidx = stopFollowRunning()
      if fidx > 0:
        resp &"stopped following T{fidx}"
      else:
        respErr "unshow: not following a live tool call"
    of ":log":
      body.add listToolsS(session.toolLog)
    of ":session":
      resp sessionIdFromPath(session.savePath)
    of ":rename":
      # Session identity, not display chrome: the name rides the session
      # record's body in the `.3log` (spaces survive a body, unlike the
      # space-split header args), so `previewSession` picks it up for the
      # listings and `:resume`/`--resume` accept it. The terminal tab title
      # is display chrome and stays owned by `:tab-title` — a rename never
      # touches it.
      if parts.len == 0:
        if session.name.len > 0:
          resp "session name: " & session.name
        else:
          resp "this session has no name; name it with :rename <name>"
      elif arg.strip.toLowerAscii == "off":
        session.name = ""
        try:
          saveSession(session, messages)
          resp "session name cleared"
        except SessionSaveError as e:
          # The rename is live in memory; only the commit failed.
          respErr e.msg
      else:
        session.name = arg.strip
        try:
          saveSession(session, messages)
          resp "session named: " & session.name
        except SessionSaveError as e:
          respErr e.msg
    of ":sessions":
      # Directory-scoped by default, like `-l`; `:sessions all` widens to
      # every directory and shows each session's cwd, like `-la`.
      let askedAll = arg.strip.toLowerAscii in ["all", "-a", "--all"]
      let paths =
        if askedAll: listSessionPaths()
        else: listSessionPathsForCwd(safeCwd())
      if paths.len == 0:
        resp(if askedAll: "no saved sessions"
             else: "no saved sessions for this directory")
      else:
        body.add printSessionListS(paths, session.savePath, askedAll)
    of ":resume":
      # Swap this REPL onto another saved session without restarting:
      # the `:sessions` -> quit -> `3code -r <id>` loop collapsed into one
      # command. Bare `:resume` lists candidates (same shape as
      # `:sessions`); `:resume <id>` loads that session in place (a bare
      # number is a position in the listed order, see resolveSessionPath).
      # The startup resume's scrollback replay writes raw rows, which
      # would land on the footer chrome here. The controller replays it
      # into scrollback after this command's echo/body commit (see
      # `replayHistory`), through the footer-preserving transcript path.
      if parts.len == 0:
        let paths = listSessionPathsForCwd(safeCwd())
        if paths.len == 0:
          resp "no saved sessions for this directory"
        else:
          body.add printSessionListS(paths, session.savePath, false)
          resp "resume with :resume <id> (or :resume N: the Nth latest, 0 = newest)"
      else:
        var path = ""
        var lookupErr = ""
        try:
          path = resolveSessionPath(arg, safeCwd())
        except SessionAmbiguous as e:
          # A name or id prefix matched several sessions: list them so the
          # caller can retry with an id.
          lookupErr = e.msg
        if lookupErr.len > 0:
          ok = false
          respErr lookupErr
        elif path == "":
          ok = false
          respErr "session not found: " & arg
        elif path == session.savePath:
          resp "already on session " & sessionIdFromPath(path)
        else:
          let (loaded, loadedMsgs) = loadSessionFile(path)
          if loaded.cwd != "" and loaded.cwd != safeCwd():
            ok = false
            respErr "session " & sessionIdFromPath(path) & " belongs to " &
              loaded.cwd & "; start 3code in that directory"
          else:
            # Same lock dance as `:clear`: release the outgoing session,
            # claim the target, and keep the dir lock's session-id line
            # current. A target held by a live process fails here with
            # its lock message and leaves the current session in place.
            if session.savePath != "":
              releaseSessionLock(session.savePath)
            block swap:
              try:
                acquireSessionLock(loaded.savePath)
              except SessionLocked as e:
                if session.savePath != "":
                  try: acquireSessionLock(session.savePath)
                  except SessionLocked: discard
                ok = false
                respErr e.msg
                break swap
              session = loaded
              messages = loadedMsgs
              updateActiveDirLockSession(session.savePath)
              # Profile precedence mirrors a startup --resume: the
              # session's own profile wins over the config current, an
              # unknown one keeps what is running.
              if session.profileName != "":
                let cand = buildProfile(activeCurrent, activeProviders,
                                        session.profileName)
                if cand.name != "": prof = cand
              session.profileName = prof.name
              # Token bar carries the resumed session's last turn so the
              # next submit converts it to a receipt, the same
              # typing-ready shape a startup resume paints.
              let window = contextWindowFor(prof)
              let lastUsage = lastAssistantUsage(messages)
              emitFatPromptEvent clearPendingHintEvent()
              if lastUsage.totalTokens > 0:
                let label = tokenLineLabel(lastUsage, window)
                emitFatPromptEvent setBarEvent(label, hasGap = true)
                emitFatPromptEvent setPendingHintEvent(lastUsage, window, -1)
                emitFatPromptEvent setRestingLabelEvent(
                  contextLabel(lastUsage.promptTokens, window))
              else:
                emitFatPromptEvent clearBarEvent()
                emitFatPromptEvent setRestingLabelEvent("")
              pluginOnSessionStart(session.savePath, session.cwd,
                                   prof.name, prof.model, true, messages.len)
              resp "resumed " & sessionIdFromPath(session.savePath) &
                " (" & $messages.len & " messages)"
              replayHistory = true
    of ":summarize":
      if prof.name == "":
        ok = false
        respErr "no provider configured. use :provider add"
      else:
        let n = summarizeHistory(messages, prof)
        if n == 0:
          ok = false
          resp "failed or not worth it"
        else:
          session.goalSteps.setLen 0
          resp &"collapsed {n} message" &
            (if n == 1: "" else: "s") &
            " into a synthetic recap"
          try:
            saveSession(session, messages)
          except SessionSaveError as e:
            # The recap exists in memory; only the commit failed.
            respErr e.msg
    of ":btw":
      # Side question about the conversation: one meta-call over a
      # snapshot of the live history, answered on a worker thread so the
      # command itself returns at once — a system command never blocks
      # the prompt. The command only posts the question: it may be typed
      # mid-turn, from the input thread, which must not read the history.
      # `deliverFinishedBtw` (the owner's next tick) builds the request and
      # starts the worker, then commits the answer to scrollback under the
      # `!` icon and adds its burned tokens to the session and the bar.
      # Neither the question nor the answer enters `messages`, so the next
      # real turn starts as if it never happened.
      if arg.strip.len == 0:
        ok = false
        respErr "usage: :btw <question>"
      elif prof.name == "":
        ok = false
        respErr "no provider configured. use :provider add"
      else:
        # No body: the controller commits the question itself as the
        # `?`-led item in place of the echoed command line.
        postBtw(arg)
        btwQuestion = arg
    else:
      respUnknown()
  let title = commandTitle(name, arg, ok)
  let disposition =
    case kind
    of ckSafeImmediate: cdHarnessOnly
    of ckModal: cdModal
    else: cdTranscriptResult
  CommandResult(recognized: true, ok: ok, name: title,
                body: body,
                plainBody: ok,
                clearFooter: ok and title == "profile",
                disposition: disposition,
                startGoalTurn: armGoal,
                armMode: armMode,
                armText: armText,
                btwQuestion: btwQuestion,
                followPrompt: armClearFollow,
                replayHistory: replayHistory,
                detachRequested: detachReq,
                detachForce: forced,
                detachHeadless: detachHeadless)
