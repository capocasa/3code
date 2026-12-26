discard """
  disabled: "win"
"""
## Interactive end-to-end tests for cybernetic mode (Phases 1-4) and
## single-session context clears across resume:
## - Planning -> plan verifier FEEDBACK -> revised plan -> plan verifier
##   SATISFIED -> in-session context clear -> Task 1 (feedback + satisfied +
##   updater + clear) -> Task 2 (satisfied + updater + clear) -> Phase 4 final
##   plan verifier adds follow-up Task 3 -> Task 3 completes -> Phase 4
##   concludes SATISFIED with summary written to cyber-confirmed & presented.
## - Plan verifier BLOCKED (unsuitable prompt) aborts cleanly.
## - Task verifier BLOCKED -> Phase 4 concludes BLOCKED (no follow-up tasks)
##   with summary in cyber-blocked.
## - Task verifier ABORT -> ends entire cybernetic run immediately.
## - Resuming a session with in-session clears replays the clear divider.
## The mode sits behind the `cyberneticBuild` switch: a default build compiles
## this suite to a passing no-op, and the switch-on build drives a stub binary
## compiled with `-d:cybernetic` (like test_computer_shot's `-d:computerUse`).

from threecode/types import cyberneticBuild

when cyberneticBuild:
  import std/[json, os, strutils, unittest]
  import tty_expect
  import stub_helpers

  proc newFixture(name: string): string =
    result = getTempDir() / "3code_tty_fixture" / (name & "_" & $getCurrentProcessId())
    if dirExists(result): removeDir(result)
    createDir(result); createDir(result / "data"); createDir(result / "run")

  proc writeConfiguredProvider(root: string) =
    createDir(root / "xdg" / "3code")
    writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

  proc stubEnv(root, responsesPath: string): seq[EnvVar] =
    createDir(root / "tmp")
    @[
      (key: "XDG_DATA_HOME", val: root / "xdg"),
      (key: "XDG_CONFIG_HOME", val: root / "xdg"),
      (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
      (key: "TMPDIR", val: root / "tmp"),
      (key: "HOME", val: root),
      (key: "test.stub_responses", val: responsesPath),
    ]

  proc reply(content: string; delayMs = 40): JsonNode =
    %*{"role": "assistant", "preStreamDelayMs": delayMs,
       "content": content, "contentChunks": [content],
       "usage": {"promptTokens": 10, "completionTokens": 4,
                  "totalTokens": 14, "cachedTokens": 0}}

  proc toolReply(name, argsJson: string; delayMs = 40): JsonNode =
    %*{"role": "assistant", "preStreamDelayMs": delayMs,
       "content": "", "contentChunks": [],
       "tool_calls": [{"id": "c_" & name & "_" & $argsJson.len,
         "type": "function",
         "function": {"name": name, "arguments": argsJson}}],
       "usage": {"promptTokens": 10, "completionTokens": 4,
                  "totalTokens": 14, "cachedTokens": 0}}

  proc writeToolJson(path, body: string): string =
    $(%*{"path": path, "body": body})

  const InitialPlanV1 = """# Feature Build

## Background

Small repo.

## Tasks

- [ ] Create alpha.txt

## Implementation Learnings
"""

  const RevisedPlanV2 = """# Feature Build

## Background

Small repo; output files live in the workspace root.

## Tasks

- [ ] Create alpha.txt
- [ ] Create beta.txt

## Implementation Learnings
"""

  const UpdatedPlanAfterT1 = """# Feature Build

## Background

Small repo; output files live in the workspace root.

## Tasks

- [x] Create alpha.txt
- [ ] Create beta.txt

## Implementation Learnings

alpha.txt was created with greeting text.
"""

  suite "cybernetic mode 4-phase loop (interactive)":
    test "full cycle: plan feedback -> clear -> tasks -> updater -> Phase 4 add task -> summary":
      let root = newFixture("cyber_full_cycle")
      writeConfiguredProvider(root)
      writeFile(root / "run" / "stub_responses.json", $(%*[
        # Phase 1: planner writes initial plan
        toolReply("write", writeToolJson(".3code/cyber", InitialPlanV1)),
        reply("Initial plan drafted."),
        # Phase 2: plan verifier asks for revision
        reply("Split into two clear steps.\nVERDICT: FEEDBACK: add beta.txt task"),
        # Phase 1 revision: planner updates plan
        toolReply("write", writeToolJson(".3code/cyber", RevisedPlanV2)),
        reply("Revised plan written."),
        # Phase 2: plan verifier accepts -> context clears -> Task 1 starts
        reply("Plan looks solid.\nVERDICT: SATISFIED"),
        # Phase 3 Task 1: creates alpha.txt
        toolReply("write", writeToolJson("alpha.txt", "hello alpha\n")),
        reply("Created alpha.txt."),
        # Task 1 verifier: FEEDBACK first, then SATISFIED
        reply("Verify alpha.txt exists.\nVERDICT: FEEDBACK: read alpha.txt to verify"),
        toolReply("read", $(%*{"path": "alpha.txt"})),
        reply("Verified alpha.txt."),
        reply("alpha.txt written and verified.\nVERDICT: SATISFIED"),
        # Updater after Task 1: edits .3code/cyber learnings
        toolReply("write", writeToolJson(".3code/cyber", UpdatedPlanAfterT1)),
        reply("Updated learnings for task 1."),
        # Context clears -> Phase 3 Task 2 starts
        toolReply("write", writeToolJson("beta.txt", "hello beta\n")),
        reply("Created beta.txt."),
        reply("beta.txt written.\nVERDICT: SATISFIED"),
        # Updater after Task 2 (no changes needed)
        reply("Learnings remain concise."),
        # Context clears -> Phase 4 Final Plan Verifier adds 1 follow-up task!
        reply("Missing gamma.txt summary file.\nVERDICT: ADD_TASKS:\n- [ ] Create gamma.txt"),
        # Phase 3 Task 3 (follow-up): creates gamma.txt
        toolReply("write", writeToolJson("gamma.txt", "hello gamma\n")),
        reply("Created gamma.txt."),
        reply("gamma.txt written.\nVERDICT: SATISFIED"),
        # Updater after Task 3
        reply("Learnings updated."),
        # Context clears -> Phase 4 Final Plan Verifier concludes SATISFIED!
        reply("All three files (alpha, beta, gamma) were created and verified.\nVERDICT: SATISFIED")
      ]))

      let stub = ensureStubBinary("-d:cybernetic")
      let tty = newTtySession(stub,
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = stubEnv(root, root / "run" / "stub_responses.json"))
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send ":cyber Build alpha, beta, and gamma files\n"
      # Cybernetic diamond icon leads harness prompts
      tty.expectInHistory "◈ Build alpha, beta, and gamma files"
      tty.expectInHistory "add beta.txt task"
      tty.expectInHistory "══════════"
      tty.expectInHistory "◈ Task 1/2: Create alpha.txt"
      tty.expectInHistory "◈ Update learnings"
      tty.expectInHistory "◈ Task 2/2: Create beta.txt"
      tty.expectInHistory "Adding 1 follow-up task"
      tty.expectInHistory "◈ Task 3/3: Create gamma.txt"
      tty.expectInHistory "All three files (alpha, beta, gamma) were created and verified."
      tty.drain(400)

      check fileExists(root / "run" / "alpha.txt")
      check fileExists(root / "run" / "beta.txt")
      check fileExists(root / "run" / "gamma.txt")
      check not fileExists(root / "run" / ".3code" / "cyber")
      check not fileExists(root / "run" / ".3code" / "cyber-state.json")
      let confirmed = root / "run" / ".3code" / "cyber-confirmed"
      check fileExists(confirmed)
      let confirmedText = readFile(confirmed)
      check "## Summary" in confirmedText
      check "All three files (alpha, beta, gamma)" in confirmedText
      check "alpha.txt was created with greeting text." in confirmedText

      # Verify the ENTIRE cybernetic run (with multiple context clears) stayed in ONE .3log!
      var logFiles: seq[string] = @[]
      for kind, p in walkDir(root / "xdg" / "3code" / "sessions"):
        if kind == pcFile and p.endsWith(".3log"): logFiles.add p
      check logFiles.len == 1
      let logText = readFile(logFiles[0])
      check "clear" in logText
      check "+cyber" in logText

      tty.send ":q\n"
      tty.expectExit(0, timeoutMs = 5000)

      # Resume that single session with `-r`: replay must show the clear divider and ◈ prompts!
      let tty2 = newTtySession(stub,
                               args = ["-x", "-i", "-r"],
                               cwd = root / "run",
                               env = stubEnv(root, root / "run" / "stub_responses.json"))
      defer: tty2.close()
      tty2.expectInHistory "══════════"
      tty2.expectInHistory "◈ Build alpha, beta, and gamma files"
      tty2.expectInHistory "◈ Task 3/3: Create gamma.txt"
      tty2.expectAlive()

    test "plan verifier BLOCKED aborts unsuitable prompt cleanly":
      let root = newFixture("cyber_plan_blocked")
      writeConfiguredProvider(root)
      writeFile(root / "run" / "stub_responses.json", $(%*[
        toolReply("write", writeToolJson(".3code/cyber", InitialPlanV1)),
        reply("Plan written."),
        reply("Prompt is too small for cybernetic mode.\nVERDICT: BLOCKED: trivial one-file edit")
      ]))
      let stub = ensureStubBinary("-d:cybernetic")
      let tty = newTtySession(stub,
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = stubEnv(root, root / "run" / "stub_responses.json"))
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send ":cyber fix one typo\n"
      tty.expectInHistory "◈ fix one typo"
      tty.expectInHistory "Plan blocked: trivial one-file edit"
      tty.drain(300)
      check not fileExists(root / "run" / ".3code" / "cyber")
      check not fileExists(root / "run" / ".3code" / "cyber-state.json")
      check fileExists(root / "run" / ".3code" / "cyber-blocked")
      tty.expectAlive()

    test "blocked task causes Phase 4 to end BLOCKED with summary and no follow-up tasks":
      let root = newFixture("cyber_task_blocked")
      writeConfiguredProvider(root)
      writeFile(root / "run" / "stub_responses.json", $(%*[
        toolReply("write", writeToolJson(".3code/cyber", RevisedPlanV2)),
        reply("Plan ready."),
        reply("Looks good.\nVERDICT: SATISFIED"),
        # Task 1 blocked
        reply("Cannot access external API without key."),
        reply("External credential missing.\nVERDICT: BLOCKED: API key required"),
        # Updater after blocked Task 1
        reply("Recorded blocker in learnings."),
        # Task 2 succeeds
        toolReply("write", writeToolJson("beta.txt", "ok\n")),
        reply("beta created."),
        reply("beta.txt verified.\nVERDICT: SATISFIED"),
        # Updater after Task 2
        reply("Updated."),
        # Phase 4 final plan verifier: blocked summary (no follow-up tasks)
        reply("Task 2 succeeded; Task 1 was blocked by missing API key.\nVERDICT: BLOCKED: Task 1 needs API key")
      ]))
      let stub = ensureStubBinary("-d:cybernetic")
      let tty = newTtySession(stub,
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = stubEnv(root, root / "run" / "stub_responses.json"))
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send ":cyber Build alpha and beta\n"
      tty.expectInHistory "Task blocked: API key required"
      tty.expectInHistory "◈ Task 2/2: Create beta.txt"
      tty.expectInHistory "Task 2 succeeded; Task 1 was blocked by missing API key."
      tty.drain(400)
      check not fileExists(root / "run" / ".3code" / "cyber")
      let blockedFile = root / "run" / ".3code" / "cyber-blocked"
      check fileExists(blockedFile)
      let text = readFile(blockedFile)
      check "- [!] Create alpha.txt" in text
      check "- [x] Create beta.txt" in text
      check "## Summary" in text
      tty.expectAlive()

    test "task verifier ABORT terminates entire cybernetic run immediately":
      let root = newFixture("cyber_task_abort")
      writeConfiguredProvider(root)
      writeFile(root / "run" / "stub_responses.json", $(%*[
        toolReply("write", writeToolJson(".3code/cyber", RevisedPlanV2)),
        reply("Plan ready."),
        reply("Looks good.\nVERDICT: SATISFIED"),
        # Task 1 triggers ABORT -> Task 2 must NEVER run!
        reply("Target repository is completely empty and missing compiler."),
        reply("Environment broken.\nVERDICT: ABORT: compiler missing, remaining tasks impossible")
      ]))
      let stub = ensureStubBinary("-d:cybernetic")
      let tty = newTtySession(stub,
                              args = ["-x", "-i"],
                              cwd = root / "run",
                              env = stubEnv(root, root / "run" / "stub_responses.json"))
      defer:
        tty.writeFrameArtifact(root / "frames.txt")
        tty.close()

      tty.expect "\u276f"
      tty.send ":cyber Build alpha and beta\n"
      tty.expectInHistory "Cybernetic run aborted: compiler missing, remaining tasks impossible"
      tty.expectNeverInHistory "Task 2/2"
      tty.drain(300)
      check not fileExists(root / "run" / ".3code" / "cyber")
      check not fileExists(root / "run" / ".3code" / "cyber-state.json")
      check fileExists(root / "run" / ".3code" / "cyber-aborted")
      tty.expectAlive()
