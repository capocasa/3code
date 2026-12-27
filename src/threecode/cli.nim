## Non-interactive `3code provider` subcommand: the config half of the
## REPL's `:provider` wizard on the command line, for scripts and first
## setup without a TTY. Scope is provider management only — adding a
## provider, replacing its model list, removing it, listing what is
## configured. Switching the current model stays in the REPL (`:model`)
## and on `-m`; a CLI setter would grow a second sticky-current
## semantics for no benefit.
##
## Output is plain stdout (listings, confirmations) and stderr (errors),
## no ANSI styling: this runs in scripts and pipes. Exit codes follow
## the CLI convention (die: 1/2/3).
##
## `add` mirrors the wizard's resolution of the first field (catalog
## name, local preset name, url, api key, subscription login) but takes
## the key and models from flags instead of prompts. Local/LAN servers
## (presets such as `ollama`, or any local url) need no `--key` and no
## `--experimental`; without `--models` their list is discovered live
## from the running server, with model ids stored verbatim. Like the
## wizard's registry-trusted path, no verification ping runs: a bad key
## surfaces on the first turn. Subscription logins (chatgpt, claudecode,
## supergrok) open the browser OAuth flow, which is the one
## interactive step; everything else is pipeable.
##
## The same module owns the snapshot lifecycle verbs on the command line
## (`3code snap drop [NAME]`, `3code snap apply [yes] [NAME]`): the REPL's
## `:snap drop` / `:snap apply` without a session, on the snapshot the
## invocation directory is inside or the one named.

import std/[sequtils, strformat, strutils, tables]
import types, util, config, prompts, display, ui, providerops, subcmd,
  workspace, snaplanner, snapresolve, cwdtrans, session

proc providerUsage(): string =
  result.add "usage: 3code provider list\n"
  result.add "       3code provider add <name|preset|url|api-key> [--key KEY] [--models \"a b c\"]\n"
  result.add "       3code provider models <name> <model...>\n"
  result.add "       3code provider rm <name>\n"
  result.add localPresetsLine() & "\n"
  result.add "       " & localDefaultsLine() & "\n"
  result.add "       (local servers need no --key or --experimental; " &
             "their models are discovered when --models is omitted)"

proc cliErr(msg: string) =
  stderr.writeLine "3code: " & msg

proc providerList() =
  if activeProviders.len == 0:
    echo "no providers configured"
    return
  let dot = activeCurrent.find('.')
  let curName = if dot < 0: activeCurrent else: activeCurrent[0 ..< dot]
  for pr in activeProviders:
    let mark = if pr.name == curName: "*" else: " "
    let plural = if pr.models.len == 1: "" else: "s"
    echo &"{mark} {pr.name}  {pr.models.len} model{plural}"

proc providerAdd(entry, keyFlag, modelsFlag: string) =
  if entry == "":
    cliErr "provider add: missing <name|url|api-key>"
    stderr.writeLine providerUsage()
    quit ExitUsage
  let (err, prov) = addProvider(entry, keyFlag, modelsFlag, oauthLoginFor)
  if err != "":
    cliErr err
    quit ExitConfig
  echo &"added {prov.name} ({prov.models.len} models) -> {configPath()}"
  if isLocalProvider(prov):
    let fam = if prov.family != "": prov.family else: "other"
    echo "  family: " & fam & " ([provider] family = changes it; " &
         ".3code/" & fam & ".txt overrides its prompt)"
    echo "  " & localDefaultsLine()
    let cwLine = contextWindowLine(prov.name, prov.models)
    if cwLine != "": echo cwLine

proc providerModels(name: string, models: seq[string]) =
  let err = setProviderModels(name, models)
  if err != "":
    cliErr err
    quit ExitConfig
  let prov = activeProviders.filterIt(it.name == name)[0]
  echo &"{name}: {prov.models.len} models"
  if isLocalProvider(prov):
    let cwLine = contextWindowLine(prov.name, prov.models)
    if cwLine != "": echo cwLine

proc providerRm(name: string) =
  let err = removeProvider(name)
  if err != "":
    cliErr err
    quit ExitConfig
  echo &"removed {name}"

proc providerMain*(args: seq[string]): int =
  ## `3code provider ...` dispatch. Returns the exit code; callers
  ## `quit` with it. Config must already be loaded into
  ## `activeCurrent` / `activeProviders` (the CLI entry point does
  ## that before dispatching here).
  if args.len == 0:
    providerList()
    return 0
  const ProviderSubcmds = ["list", "add", "models", "rm"]
  const ProviderAliases = [("ls", "list"), ("remove", "rm")]
  let m = resolveSubcommand(args[0], ProviderSubcmds, ProviderAliases)
  if m.kind == smAmbiguous:
    cliErr formatAmbiguous("provider", args[0], m.candidates)
    stderr.writeLine providerUsage()
    return ExitUsage
  let sub = if m.kind == smMatch: m.canonical else: args[0]
  case sub
  of "list":
    providerList()
    return 0
  of "add":
    var entry = ""
    var keyFlag = ""
    var modelsFlag = ""
    var i = 1
    while i < args.len:
      case args[i]
      of "--key":
        if i + 1 >= args.len:
          cliErr "--key requires a value"
          return ExitUsage
        keyFlag = args[i + 1]; inc i
      of "--models":
        if i + 1 >= args.len:
          cliErr "--models requires a value"
          return ExitUsage
        modelsFlag = args[i + 1]; inc i
      else:
        if entry != "":
          cliErr "provider add: one entry only"
          return ExitUsage
        entry = args[i]
      inc i
    providerAdd(entry, keyFlag, modelsFlag)
  of "models":
    if args.len < 3:
      cliErr "provider models: need <name> and at least one model"
      stderr.writeLine providerUsage()
      return ExitUsage
    providerModels(args[1], args[2 .. ^1])
  of "rm", "remove":
    if args.len != 2:
      cliErr "provider rm: need exactly one name"
      stderr.writeLine providerUsage()
      return ExitUsage
    providerRm(args[1])
  else:
    cliErr "unknown subcommand: " & args[0]
    stderr.writeLine providerUsage()
    return ExitUsage
  0

# ---------------------------------------------------------------------------
# `3code snap drop|apply`: the snapshot lifecycle verbs on the command line
# ---------------------------------------------------------------------------

proc snapUsage(): string =
  result.add "usage: 3code snap drop [NAME]\n"
  result.add "       3code snap apply [yes] [NAME]\n"
  result.add "       (NAME defaults to the snapshot this directory is inside)"

type
  SnapCliTarget = object
    ## The validated workspace a CLI verb acts on.
    ok: bool
    error: string
    ws: string
    name: string
    parent: string

proc snapCliTarget(rawName: string): SnapCliTarget =
  ## Resolve which snapshot a CLI verb acts on. An explicit NAME names a
  ## snapshot of the tree the command started in (the parent tree when the
  ## invocation directory already sits inside a snapshot, so `snap drop`
  ## works from both sides); no name means the snapshot the invocation
  ## directory is inside. Nothing is created.
  let here = discoverSnapWorkspace(safeCwd())
  if rawName.len > 0:
    let root =
      try:
        if here.found: here.parent else: absoluteRoot(safeCwd())
      except CatchableError as e:
        return SnapCliTarget(error: e.msg)
    if root.len == 0:
      return SnapCliTarget(error: "cannot tell which tree to look in")
    var entry: SnapEntry
    try:
      entry = namedSnapEntry(root, rawName)
    except ValueError as e:
      return SnapCliTarget(error: e.msg)
    if entry.kind != sekReopen:
      return SnapCliTarget(error: "snap '" & entry.name &
        "' does not exist in " & root)
    return SnapCliTarget(ok: true, ws: entry.path, name: entry.name,
                         parent: root)
  if not here.found:
    return SnapCliTarget(error: "not inside a snapshot; cd .3code/snaps/" &
      "<name> or pass a snapshot name")
  var name = ""
  try:
    name = canonicalSnapName(here.name)
  except ValueError as e:
    return SnapCliTarget(error: e.msg)
  SnapCliTarget(ok: true, ws: here.root, name: name, parent: here.parent)

proc snapCliDrop(target: SnapCliTarget): int =
  var sess = Session(cwd: target.ws, savePath: "")
  let r = retireSnapForSession(sess, target.ws)
  if r.ok:
    echo "snap '" & r.name & "' discarded; working in " & r.parent
    return 0
  if r.movedOut:
    cliErr "snap drop: snap '" & r.name & "' discarded, but cleanup remains at " &
      r.retained & (if r.error.len > 0: ": " & r.error else: "")
  elif r.stayedInSnap:
    cliErr "snap drop: " & r.error & " (still in snap '" & r.name & "')"
  else:
    cliErr "snap drop: " & r.error
  1

proc snapCliApply(target: SnapCliTarget; prof: Profile): int =
  ## Merge the snapshot back into its parent and retire it. The command is
  ## the approval: a hunk resolution that has a choice is printed as the
  ## proposed resolutions it applied, and nothing else is asked.
  var sess = Session(cwd: target.ws, savePath: "")
  let ws = target.ws
  let name = target.name
  let parent = target.parent
  try:
    if applyCommitted(ws):
      # Already merged once: only finish the cleanup, never replay.
      let plan = planSnap(ws)
      if plan.ops.len > 0 or plan.conflicts.len > 0:
        cliErr "snap apply: snap '" & name & "' was already committed; the " &
          "workspace has newer edits that were not merged (run 3code snap " &
          "drop to discard them)"
        return 1
      let f = formatApplyRun(cleanupCommittedApply(sess, ws, name, parent))
      if f.ok:
        echo f.text
        return 0
      cliErr f.text
      return 1
    let plan = planSnap(ws)
    if plan.conflicts.len > 0 and prof.name.len == 0:
      cliErr "snap apply: conflicting hunks need a provider; none is " &
        "configured (use 3code provider add)"
      return 1
    let res = resolveSnapPlan(prof, plan)
    if not res.ok:
      case res.outcome
      of roRefused:
        cliErr "snap apply: " & res.error & " (nothing applied)"
      of roInterrupted:
        cliErr "snap apply: resolution interrupted (nothing applied)"
      of roMalformed:
        cliErr "snap apply: " & res.error & " (nothing applied)"
      of roCallFailed:
        cliErr "snap apply: resolution call failed: " & res.error &
          " (nothing applied)"
      else:
        cliErr "snap apply: " & res.error & " (nothing applied)"
      return 1
    # Only a resolution with an actual choice is worth showing; one whose
    # every hunk spells the same text on both sides has a single possible
    # outcome and applies silently.
    if res.outcome == roProposed and resolutionHasChoice(res):
      stdout.write renderResolutionProposal(res)
      stdout.flushFile
    let rc = runApplyCommit(sess, ws, name, parent, res.plan, res.ops,
      (if res.outcome == roProposed: buildApplyReconfirm(res)
       else: nil))
    if not rc.commit.ok:
      let f = formatApplyCommitFailure(rc.commit)
      cliErr f.text
      return 1
    let f = formatApplyRun(rc.run)
    if f.ok:
      echo f.text
      return 0
    cliErr f.text
    1
  except CatchableError as e:
    cliErr "snap apply: " & e.msg
    1

proc snapMain*(verb: string; args: seq[string]): int =
  ## `3code snap drop|apply` dispatch. Returns the exit code; the caller
  ## `quit`s with it. `apply` needs the config loaded into
  ## `activeCurrent` / `activeProviders` (the CLI entry point does that
  ## before dispatching here).
  var name = ""
  for a in args:
    if a.startsWith("-"):
      cliErr "snap " & verb & ": unknown option: " & a
      stderr.writeLine snapUsage()
      return ExitUsage
    elif a.toLowerAscii == "yes":
      if verb != "apply":
        cliErr "snap drop takes no `yes`"
        stderr.writeLine snapUsage()
        return ExitUsage
      # Accepted for symmetry with `:snap apply yes`; the CLI command is
      # already the approval.
      discard
    elif name.len == 0:
      name = a
    else:
      cliErr "snap " & verb & ": one snapshot name only"
      stderr.writeLine snapUsage()
      return ExitUsage
  let target = snapCliTarget(name)
  if not target.ok:
    cliErr "snap " & verb & ": " & target.error
    return ExitConfig
  # Another live 3code owns this workspace (it holds the snapshot's
  # directory lock): retire it from here would yank the tree out from
  # under that process.
  let held = probeDirLockHeld(target.ws)
  if held.len > 0:
    cliErr "snap " & verb & ": " & held
    return ExitConfig
  if verb == "drop":
    return snapCliDrop(target)
  snapCliApply(target, firstUsableProfile(activeCurrent, activeProviders))
