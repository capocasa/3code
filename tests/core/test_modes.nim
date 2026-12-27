## The mode registry substrate: one mode = one verb and one state model
## (a trigger file, or the conversation itself), goal mode is entry #1,
## cybernetic mode is entry #2, and arming is mutually exclusive across modes.

import std/[json, os, osproc, strutils, tempfiles, unittest]
import threecode/types except Usage
import threecode/goal
when cyberneticBuild:
  import threecode/cyber
import threecode/actions
import threecode/[config, minline, prompts, session, snapselect, ui, workspace]
import threecode/api except callModel
import threecode/fatprompt

proc withModeDir(body: proc (dir: string)) =
  let dir = createTempDir("modes-test-", "")
  defer: removeDir(dir)
  let old = getCurrentDir()
  setCurrentDir(dir)
  defer: setCurrentDir(old)
  body(dir)

proc synthMode(): ModeDesc =
  ModeDesc(
    name: "synth",
    fileName: "synth.md",
    verb: ":synth",
    confirmedName: "synth-confirmed.md",
    cancelledName: "synth-cancelled.md",
    givenUpName: "synth-given-up.md",
    validate: proc (body: string): string = "",
    composeBody: proc (text: string): string = text.strip & "\n",
    feedbackMessage: proc (body, fb: string): JsonNode = newJNull(),
    taskCounts: proc (body: string): string = "")

proc withSynthMode(body: proc ()) =
  modeRegistry.add synthMode()
  defer: discard modeRegistry.pop()
  body()

when cyberneticBuild:
  suite "cybernetic mode entry":
    test "registered as entry #2 with file, verb, retirement names":
      check modeRegistry.len >= 2
      let m = modeRegistry[1]
      check m.name == "cybernetic"
      check not m.transcript
      check m.fileName == CyberFileName
      check m.verb == ":cyber"
      check m.confirmedName == CyberConfirmedName
      check m.cancelledName == CyberCancelledName

    test "mutual exclusivity with the real registry entries":
      withModeDir proc (dir: string) =
        var session: Session
        var msgs = newJArray()
        msgs.add goalKickoffMessage("live goal")
        let r = startCyberRun(".", "my plan", messages = msgs,
                              steps = session.goalSteps)
        check not r.ok
        check "goal mode is already active" in r.err
        check not cyberActive(".")
        check retireGoalCancelled(session, msgs)
        check startCyberRun(".", "my plan", messages = msgs,
                            steps = session.goalSteps).ok
        let r2 = startGoal("back again", messages = msgs,
                           steps = session.goalSteps)
        check not r2.ok
        check "cybernetic mode" in r2.err

suite "mode registry":
  test "goal mode is entry #1, transcript-armed; activeMode walks the registry":
    when cyberneticBuild:
      check modeRegistry.len >= 2
    else:
      # The switch is off: the registry carries no cybernetic entry.
      var names: seq[string]
      for m in modeRegistry: names.add m.name
      check "cybernetic" notin names
    check modeRegistry[0].name == "goal"
    check modeRegistry[0].transcript
    check modeRegistry[0].fileName == ""
    check modeRegistry[0].verb == ":goal"
    withModeDir proc (dir: string) =
      writeFile("goal.md", "the goal\n")
      check noMode(activeMode(".", newJArray(), @[]))
      let msgs = %*[goalKickoffMessage("the goal")]
      let m = activeMode(".", msgs, @[])
      check not noMode(m)
      check m.name == "goal"
      check readModeText(m, ".", msgs) == "the goal"

  test "a second registry entry is discovered by the walk":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        writeFile("synth.md", "the synth plan\n")
        let m = activeMode()
        check m.name == "synth"
        check readModeText(m) == "the synth plan\n"

  test "startMode composes through the descriptor":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        check startMode(synthMode(), "  padded  ").ok
        check readFile(".3code" / "synth") == "padded\n"

  test "mutual exclusivity: arming a second mode is refused":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        let msgs = %*[goalKickoffMessage("first things first")]
        let r = startMode(synthMode(), "mine now", dir = ".", messages = msgs)
        check not r.ok
        check "goal mode" in r.err
        check ":goal!" in r.err
        check not fileExists("synth.md")

  test "exclusivity is not forceable in either direction":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        let msgs = %*[goalKickoffMessage("live")]
        let r = startMode(synthMode(), "force it", force = true,
                          messages = msgs)
        check not r.ok
        check "mutually exclusive" in r.err
        writeFile("synth.md", "synth live\n")
        let r2 = startGoal("steal it back", force = true, messages = msgs)
        check not r2.ok
        check "synth.md" in r2.err
        check goalTextFromMessages(msgs) == "live"

  test "cancelMode and completeMode retire through the descriptor":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        writeFile("synth.md", "the synth plan\n")
        check cancelMode(synthMode()).ok
        check readFile("synth-cancelled.md") == "the synth plan\n"
        check noMode(activeMode())
        writeFile("synth.md", "again\n")
        check completeMode(synthMode())
        check readFile("synth-confirmed.md") == "again\n"
        let r = cancelMode(synthMode())
        check not r.ok
        check r.err == "no synth active"

  test "startMode's own-live balk and usage errors are per-verb":
    withModeDir proc (dir: string) =
      withSynthMode proc () =
        let usage = startMode(synthMode(), "   ")
        check not usage.ok
        check usage.err == "usage: :synth <text>"
        discard startMode(synthMode(), "live")
        let balk = startMode(synthMode(), "again")
        check not balk.ok
        check balk.err == ".3code/synth is already active; use :synth! to replace it"
        check startMode(synthMode(), "again", force = true).ok
        check readFile(".3code" / "synth").strip == "again"

suite "verifier and session change log":
  test "turnHadToolActions: the last user message bounds the turn":
    let withCalls = %*[
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": newJNull(),
       "tool_calls": [{"id": "c1", "type": "function",
         "function": {"name": "bash", "arguments": "{\"command\":\"ls\"}"}}]},
      {"role": "tool", "tool_call_id": "c1", "content": "x"}]
    check turnHadToolActions(withCalls)
    let proseOnly = %*[
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "just words"}]
    check not turnHadToolActions(proseOnly)
    let stale = %*[
      {"role": "user", "content": "earlier"},
      {"role": "assistant", "content": newJNull(),
       "tool_calls": [{"id": "c0", "type": "function",
         "function": {"name": "bash", "arguments": "{}"}}]},
      {"role": "user", "content": "now"}]
    check not turnHadToolActions(stale)

  test "goal mode runGoalCheck keeps the plain preamble, no feed":
    let prof = Profile(name: "stub", family: "glm", model: "stub-model")
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      check preamble == VerifierPreamble
      check "PLAN" notin preamble
      check "Plan task list" notin prompt
      (true, "VERDICT: SATISFIED", "")
    defer: goalCheckHook = nil
    withModeDir proc (dir: string) =
      let r = runGoalCheck(prof, goalMode, "ship it", "evidence", "")
      check r.ok

  test "the session diff is the only diff feed; no git is consulted":
    let prof = Profile(name: "stub", family: "glm", model: "stub-model")
    goalCheckHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      check "Changes this session (harness change log" in prompt
      check "+SESSION_LOG_LINE" in prompt
      check "git reports now" notin prompt
      check "Working-tree diff" notin prompt
      (true, "VERDICT: SATISFIED", "")
    defer: goalCheckHook = nil
    withModeDir proc (dir: string) =
      doAssert execCmdEx("git init -q .").exitCode == 0
      doAssert execCmdEx(
        "git -c user.email=t@t -c user.name=t commit -q --allow-empty -m b").exitCode == 0
      writeFile("base.txt", "base\n")
      let cache = newReadCache()
      discard runAction(Action(kind: akWrite, path: "log.txt",
        body: "SESSION_LOG_LINE\n"), cache)
      writeFile("base.txt", "changed\n")
      let r = runGoalCheck(prof, goalMode, "the goal", "evidence", "", cache)
      check r.ok

suite "snapshot command (:snap)":
  var savedCwd, savedXdg, savedCfg: string
  var root: string
  var settingsBefore: SettingsSnapshot
  var seed = 0

  setup:
    savedCwd = getCurrentDir()
    savedXdg = getEnv("XDG_DATA_HOME")
    savedCfg = getEnv("XDG_CONFIG_HOME")
    inc seed
    root = getTempDir() / ("snapcmd-" & $getCurrentProcessId() & "-" & $seed)
    createDir(root)
    root = canonicalPath(root)
    putEnv("XDG_DATA_HOME", root / "data")
    putEnv("XDG_CONFIG_HOME", root / "cfg")
    settingsBefore = snapshotSettings()
    setCurrentDir(root)

  teardown:
    abortPendingSnap()
    restoreSettings(settingsBefore)
    try: setCurrentDir(savedCwd) except CatchableError: discard
    releaseActiveDirLock()
    releaseActiveSessionLock()
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: putEnv("XDG_DATA_HOME", "")
    if savedCfg.len > 0: putEnv("XDG_CONFIG_HOME", savedCfg)
    else: putEnv("XDG_CONFIG_HOME", "")
    removeDir(root)

  proc fresh(): tuple[messages: JsonNode, session: Session,
                      prof: Profile, editor: LineEditor] =
    ( %*[{"role": "system", "content": "s"},
         {"role": "user", "content": "hello"},
         {"role": "assistant", "content": "hi"}],
      Session(savePath: newSessionPath(), cwd: root),
      Profile(), LineEditor())

  test "grammar: bare is safe, a name is mutating, :sn resolves to :snap":
    check canonicalCommandName(":snap") == (":snap", "")
    check canonicalCommandName(":sn") == (":snap", "")
    check classifyCommand(":snap") == ckSafeImmediate
    check classifyCommand(":snap!") == ckMutating
    check classifyCommand(":snap alpha") == ckMutating
    check classifyCommand(":snap apply") == ckMutating
    check classifyCommand(":snap drop") == ckMutating
    check ":snap [name]" in HelpText
    check ":snap apply [yes]" in SnapHelp
    check ":snap drop" in SnapHelp
    # The snapshot verbs are not commands of their own: `:apply` and
    # `:drop` resolve to nothing, so the lifecycle lives under :snap only.
    check canonicalCommandName(":apply") == (":apply", "")
    check canonicalCommandName(":ap") == (":ap", "")
    check canonicalCommandName(":drop") == (":drop", "")
    check canonicalCommandName(":dr") == (":dr", "")

  test "bare :snap reports instead of creating; :snap! takes the next free name":
    var (messages, session, prof, editor) = fresh()
    acquireDirLock(root, session.savePath)
    # Bare :snap is a query: nothing is created, nothing moves.
    let info = handleCommandResult(":snap", messages, session, prof, editor)
    check info.recognized and info.ok
    check "not in a snapshot" in info.body
    check not dirExists(root / ".3code")
    check session.cwd == root
    check canonicalPath(getCurrentDir()) == absoluteRoot(root)
    # The force marker is the auto-name entry.
    let r = handleCommandResult(":snap!", messages, session, prof, editor)
    check r.recognized and r.ok
    let snapPath = absoluteRoot(root) / ".3code" / "snaps" / "a"
    check "snap 'a' created" in r.body
    check session.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    # The same conversation came along untouched.
    check messages.len == 3
    check messages[1]["content"].getStr == "hello"
    let m = validateSnapWorkspace(snapPath)
    check m.name == "a"
    # The parent lock is free, the snapshot's lock is held.
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check not probeOsLockHeld(dirLockPathFor(root))
    # Inside the copy bare :snap names it and its parent instead of erroring.
    let inside = handleCommandResult(":snap", messages, session, prof, editor)
    check inside.recognized and inside.ok
    check "snap 'a' (created " in inside.body
    check "path:   " & snapPath in inside.body
    check "parent: " & absoluteRoot(root) in inside.body
    check session.cwd == snapPath
    # A second :snap! inside the copy is refused.
    let again = handleCommandResult(":snap!", messages, session, prof, editor)
    check again.recognized and not again.ok
    check "already in snap 'a'" in again.body
    check session.cwd == snapPath

  test "bare :snap outside a snapshot lists what the tree has":
    var (messages, session, prof, editor) = fresh()
    acquireDirLock(root, session.savePath)
    check handleCommandResult(":snap alpha", messages, session, prof,
                              editor).ok
    let back = handleCommandResult(":snap drop", messages, session, prof,
                                   editor)
    check back.recognized and back.ok
    let created = enterNamedSnap(absoluteRoot(root), "beta")
    check created.ok
    let listed = handleCommandResult(":snap", messages, session, prof, editor)
    check listed.recognized and listed.ok
    check "not in a snapshot" in listed.body
    check "beta" in listed.body
    check "(created " in listed.body
    check not dirExists(root / ".3code" / "snaps" / "a")

  test "named :snap reopens an existing workspace with its edits preserved":
    var (messages, session, prof, editor) = fresh()
    let created = enterNamedSnap(absoluteRoot(root), "alpha")
    check created.ok and created.created
    let snapPath = created.path
    writeFile(snapPath / "note.txt", "edit\n")
    let stamp = readFile(snapPath / ".3code" / "manifest.json")
    acquireDirLock(root, session.savePath)
    let r = handleCommandResult(":snap alpha", messages, session, prof, editor)
    check r.recognized and r.ok
    check "continuing existing snap 'alpha'" in r.body
    check session.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    check readFile(snapPath / "note.txt") == "edit\n"
    check readFile(snapPath / ".3code" / "manifest.json") == stamp

  test ":snap drop discards the snapshot and returns the same conversation":
    var (messages, session, prof, editor) = fresh()
    writeFile(root / "parent_sentinel.txt", "parent-original\n")
    acquireDirLock(root, session.savePath)
    let created = handleCommandResult(":snap alpha", messages, session,
                                      prof, editor)
    check created.recognized and created.ok
    let snapPath = absoluteRoot(root) / ".3code" / "snaps" / "alpha"
    check session.cwd == snapPath
    writeFile(snapPath / "keep.txt", "edited in the copy\n")
    let beforeMessages = $messages
    let drop = handleCommandResult(":snap drop", messages, session, prof,
                                   editor)
    check drop.recognized and drop.ok
    check "snap 'alpha' discarded; working in " & absoluteRoot(root) in drop.body
    # Back in the parent: cwd, session, and lock ownership all moved.
    check session.cwd == absoluteRoot(root)
    check canonicalPath(getCurrentDir()) == absoluteRoot(root)
    check not dirExists(snapPath)
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    check probeOsLockHeld(dirLockPathFor(root))
    # The conversation and the parent content are untouched.
    check $messages == beforeMessages
    check readFile(root / "parent_sentinel.txt") == "parent-original\n"
    check not fileExists(root / "keep.txt")
    # The cache root markers stay; only the workspace directory is gone.
    check fileExists(root / ".3code" / "snaps" / ".gitignore")
    check fileExists(root / ".3code" / "snaps" / "CACHEDIR.TAG")

  test ":snap drop guards: usage, outside a snapshot, and an armed mode":
    var (messages, session, prof, editor) = fresh()
    let outside = handleCommandResult(":snap drop", messages, session, prof,
                                      editor)
    check outside.recognized and not outside.ok
    check "not inside a snapshot" in outside.body
    check not dirExists(root / ".3code")
    acquireDirLock(root, session.savePath)
    let entered = handleCommandResult(":snap alpha", messages, session,
                                      prof, editor)
    check entered.recognized and entered.ok
    let usage = handleCommandResult(":snap drop alpha", messages, session,
                                    prof, editor)
    check usage.recognized and not usage.ok
    check "usage: :snap drop" in usage.body
    var goalMsgs = %*[{"role": "system", "content": "s"},
                      goalKickoffMessage("live goal")]
    let armed = handleCommandResult(":snap drop", goalMsgs, session, prof,
                                    editor)
    check armed.recognized and not armed.ok
    check "goal mode is active" in armed.body
    check dirExists(absoluteRoot(root) / ".3code" / "snaps" / "alpha")

  test "guards: extra words, bad names, an armed mode and a pending snap":
    var (messages, session, prof, editor) = fresh()
    let usage = handleCommandResult(":snap one two", messages, session,
                                    prof, editor)
    check usage.recognized and not usage.ok
    check "usage: :snap [name]" in usage.body
    let bad = handleCommandResult(":snap bad_name", messages, session,
                                  prof, editor)
    check bad.recognized and not bad.ok
    check "snap: " in bad.body
    check not dirExists(root / ".3code")
    # An armed goal anchors its baseline to the tree being left: entering a
    # snapshot is refused, while the bare query still answers.
    var goalMsgs = %*[{"role": "system", "content": "s"},
                      goalKickoffMessage("live goal")]
    let armed = handleCommandResult(":snap beta", goalMsgs, session, prof,
                                    editor)
    check armed.recognized and not armed.ok
    check "goal mode is active" in armed.body
    let armedInfo = handleCommandResult(":snap", goalMsgs, session, prof,
                                        editor)
    check armedInfo.recognized and armedInfo.ok
    check "not in a snapshot" in armedInfo.body
    check not dirExists(root / ".3code")
    # An unnamed pending snap owns the first turn: naming one is refused,
    # the bare query still only reports.
    beginPendingSnap(root)
    let pending = handleCommandResult(":snap beta", messages, session, prof,
                                      editor)
    check pending.recognized and not pending.ok
    check "pending snap" in pending.body
    let pendingInfo = handleCommandResult(":snap", messages, session, prof,
                                          editor)
    check pendingInfo.recognized and pendingInfo.ok
    abortPendingSnap()
    check not dirExists(root / ".3code")
    check canonicalPath(getCurrentDir()) == absoluteRoot(root)
