## The mode-verb grammar (`:goal`/`:cyber` shared dispatch, modeVerbResult)
## driven headlessly: every branch of the verb with a live and absent
## mode, including the $VISUAL/$EDITOR edit path via a real editor
## script. goal mode's state is the conversation (a kickoff message
## arms it); cybernetic's is its file. The interactive
## kickoff/marker/receipt surfaces live in the tty suites; this file
## owns the verb's decision table.

import std/[json, os, strutils, tempfiles, unittest]
import threecode/types except Usage
import threecode/goal
when cyberneticBuild:
  import threecode/cyber
import threecode/ui

proc withModeDir(body: proc (dir: string)) =
  let dir = createTempDir("modeverb-test-", "")
  defer: removeDir(dir)
  let old = getCurrentDir()
  setCurrentDir(dir)
  defer: setCurrentDir(old)
  body(dir)

var scratchSession: Session
  ## Shared sink for verb calls that do not care about the session
  ## state they mutate (the arm paths validate; only cancel/edit write).

proc verb(m: ModeDesc; arg: string; forced = false;
          messages: JsonNode = newJArray();
          session: var Session = scratchSession): auto =
  let parts = if arg.strip.len == 0: @[] else: arg.splitWhitespace()
  if m.name == "cybernetic":
    cyberVerbResult(parts, arg, forced, session, messages)
  else:
    modeVerbResult(m, parts, arg, forced, session, messages)

proc armedConvo(text: string): JsonNode =
  ## A conversation with one live goal, as the controller leaves it
  ## after a `:goal` arm (the kickoff appended).
  %*[{"role": "system", "content": "s"}, goalKickoffMessage(text)]

proc shScript(body: string): string =
  result = getCurrentDir() / "editor-" & $getCurrentProcessId() & ".sh"
  writeFile(result, "#!/bin/sh\n" & body)
  let perms: set[FilePermission] = {fpUserRead, fpUserWrite, fpUserExec}
  setFilePermissions(result, perms)

template editorMk(body: string): void =
  putEnv("VISUAL", shScript(body))
  defer: delEnv("VISUAL")

suite "mode verb (:goal grammar, both modes)":
  test "bare verb shows the live goal or teaches how to arm":
    withModeDir proc (dir: string) =
      check verb(goalMode, "") == (false,
        "no goal active; arm one with :goal <text>", false, "")
      when cyberneticBuild:
        check verb(cyberneticMode, "") == (false,
          "no cybernetic active; arm one with :cyber <text>", false, "")
      check verb(goalMode, "", messages = armedConvo("the goal text")) ==
        (true, "the goal text", false, "")
      var session: Session
      check retireGoalCancelled(session, armedConvo("the goal text"))
      check verb(goalMode, "") == (false,
        "no goal active; arm one with :goal <text>", false, "")
      when cyberneticBuild:
        discard startCyberRun(".", "the plan")
        check verb(cyberneticMode, "") == (true,
          "cybernetic planning active: the plan", false, "")

  test "cancel and abort retire; extra words are usage errors":
    withModeDir proc (dir: string) =
      check verb(goalMode, "cancel now") == (false,
        ":goal cancel takes no argument (abort retires the whole goal)",
        false, "")
      check verb(goalMode, "abort now") == (false,
        ":goal abort takes no argument (abort retires the whole goal)",
        false, "")
      var session: Session
      let live = armedConvo("doomed")
      check verb(goalMode, "abort", messages = live, session = session) ==
        (true, "goal cancelled", false, "")
      check not goalActiveIn(live, session.goalSteps)
      when cyberneticBuild:
        discard startCyberRun(".", "the plan")
        check verb(cyberneticMode, "abort").ok
        check not cyberActive(".")
      check verb(goalMode, "", forced = true) == (false,
        "no goal active", false, "")

  when cyberneticBuild:
    test "new TEXT balks at a live mode; bare TEXT is the same arm":
      withModeDir proc (dir: string) =
        check verb(cyberneticMode, "new") == (false,
          "usage: :cyber new <text>", false, "")
        check verb(cyberneticMode, "new first plan") == (true, "", true, "first plan")
        let second = verb(cyberneticMode, "new second plan")
        check not second.ok
        check "already active" in second.line
        check verb(cyberneticMode, "new third plan", forced = true) ==
          (true, "", true, "third plan")
        var session: Session
        var convo = newJArray()
        let blockedGoal = verb(goalMode, "plain text arm", messages = convo,
                               session = session)
        check not blockedGoal.ok
        check "cybernetic mode" in blockedGoal.line
        check verb(cyberneticMode, "abort").ok
        check verb(goalMode, "plain text arm", messages = convo,
                   session = session) == (true, "", true, "plain text arm")
        convo.add goalKickoffMessage("plain text arm")
        let blockedCyber = verb(cyberneticMode, "mine", messages = convo,
                                session = session)
        check not blockedCyber.ok
        check "goal mode is already active" in blockedCyber.line

  when cyberneticBuild:
    test "edit re-arms on change, reports unchanged, and validates structure":
      withModeDir proc (dir: string) =
        createDir(".3code")
        writeFile(".3code" / "cyber",
          "# Plan\n\n## Background\n\nContext.\n\n## Tasks\n\n- [ ] step 1\n\n## Implementation Learnings\n")
        editorMk("""printf '%s\n' '- [ ] step 2' >> $1""")
        # Appending after Learnings doesn't break structure; edit Background instead
        editorMk("""printf '# Plan\n\n## Background\n\nUpdated.\n\n## Tasks\n\n- [ ] step 1\n\n## Implementation Learnings\n' > $1""")
        let r = verb(cyberneticMode, "edit")
        check r == (true, "", true, "")
        check "Updated." in readFile(".3code" / "cyber")
        editorMk("true")
        check verb(cyberneticMode, "edit") == (true, ".3code/cyber unchanged", false, "")
        editorMk("""printf '%s\n' '# all structure gone' > $1""")
        let broken = verb(cyberneticMode, "edit")
        check not broken.ok
        check "Background" in broken.line
        check not broken.armed

  test "edit round-trips the goal text through a scratch file":
    editorMk("true")
    check verb(goalMode, "edit") == (true,
      "goal not armed (nothing written)", false, "")
    editorMk("""rm $1""")
    check verb(goalMode, "edit") == (true,
      "goal not armed (nothing written)", false, "")
    editorMk("""printf '%s\n' 'from scratch' > $1""")
    check verb(goalMode, "edit") == (true, "", true, "from scratch\n")
    let live = armedConvo("the live goal")
    editorMk("""printf '%s' 'the live goal' > $1""")
    check verb(goalMode, "edit", messages = live) == (true,
      "goal unchanged", false, "")
    editorMk(": > $1")
    var session: Session
    check verb(goalMode, "edit", messages = live, session = session) ==
      (true, "goal cleared", false, "")
    check not goalActiveIn(live, session.goalSteps)
    editorMk("""printf '%s\n' 'a better goal' > $1""")
    check verb(goalMode, "edit", messages = live, session = session) ==
      (true, "", true, "a better goal\n")
    when cyberneticBuild:
      withModeDir proc (dir: string) =
        discard startCyberRun(".", "the plan")
        editorMk("""printf '%s\n' 'nope' > $1""")
        check verb(goalMode, "edit") == (false,
          "cybernetic mode is already active; harness " &
            "modes are mutually exclusive - cancel it first with :cyber!",
          false, "")

  when cyberneticBuild:
    test "edit removing the file aborts; emptying it clears":
      withModeDir proc (dir: string) =
        createDir(".3code")
        writeFile(".3code" / "cyber",
          "# Plan\n\n## Background\n\nContext.\n\n## Tasks\n\n- [ ] step 1\n\n## Implementation Learnings\n")
        editorMk("""rm $1""")
        check verb(cyberneticMode, "edit") == (true,
          "cybernetic aborted (.3code/cyber removed in the editor)",
          false, "")
        check not fileExists(".3code" / "cyber")
        writeFile(".3code" / "cyber",
          "# Plan\n\n## Background\n\nContext.\n\n## Tasks\n\n- [ ] step 1\n\n## Implementation Learnings\n")
        editorMk(""": > $1""")
        check verb(cyberneticMode, "edit") == (true,
          "cybernetic cleared (.3code/cyber retired to cyber-cancelled)",
          false, "")
