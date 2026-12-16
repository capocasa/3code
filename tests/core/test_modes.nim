## The mode registry substrate: one mode = one verb and one state model
## (a trigger file, or the conversation itself), goal mode is entry #1,
## cybernetic mode is entry #2, and arming is mutually exclusive across modes.

import std/[json, os, osproc, strutils, tempfiles, unittest]
import threecode/[goal, cyber]
import threecode/types except Usage
import threecode/actions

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
    check modeRegistry.len >= 2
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
