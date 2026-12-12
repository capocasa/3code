## Covers: src/threecode/streamexec.nim
## Covers: src/threecode/fatprompt/runtime.nim
## Regression: ESC and Ctrl-C must stop a running bash tool promptly.
## The interrupt has to reach the tool's process tree, not just set a
## flag the turn loop reads after the command has already finished:
## a command that ignores (or defers) SIGTERM used to keep the turn
## parked until it completed on its own, and only then did the turn
## print "interrupted by user".
import std/[json, os, strutils, times, unittest]
import tty_expect
import stub_helpers

proc newFixture(name: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    (name & "_" & $getCurrentProcessId())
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

proc stubEnv(root, responsesPath: string; sandbox = false): seq[EnvVar] =
  createDir(root / "tmp")
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_responses", val: responsesPath),
  ]
  if sandbox:
    result.add (key: "test.stub_sandbox", val: "1")

proc toolCall(id, name: string, args: JsonNode): JsonNode =
  %*{"id": id, "type": "function",
     "function": {"name": name, "arguments": $args}}

proc writeSlowBashResponses(root: string; command: string) =
  writeFile(root / "run" / "stub_responses.json", $(%*[
    {"role": "assistant", "content": "Running a slow tool.",
     "contentChunks": ["Running a slow tool."],
     "tool_calls": [toolCall("call_slow", "bash", %*{"command": command})],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
    {"role": "assistant", "content": "After interrupt ok.",
     "contentChunks": ["After interrupt ok."],
     "usage": {"promptTokens": 10, "completionTokens": 5,
               "totalTokens": 15, "cachedTokens": 0}},
  ]))

proc runInterruptCase(name, command, key: string, keyLabel: string;
                      draft = ""; sandbox = false) =
  let root = newFixture(name)
  writeConfiguredProvider(root)
  writeSlowBashResponses(root, command)
  let tty = newTtySession(ensureStubBinary(),
                          args = ["-x", "-i"],
                          cwd = root / "run",
                          env = stubEnv(root, root / "run" / "stub_responses.json",
                                        sandbox))
  defer:
    tty.writeFrameArtifact(root / "frames.txt")
    tty.close()

  tty.expect "\u276f"
  tty.send "run slow tool"
  tty.send "\n"
  tty.expectInHistory "Running a slow tool."
  tty.expectInHistory "$ " & command
  tty.drain(300)
  if draft.len > 0:
    # A correction typed during the turn must not be what pays for the
    # interrupt: both keys stop the command with a draft in the editor.
    tty.send draft
    tty.expectTypedAtPrompt draft
    tty.drain(150)

  let t0 = epochTime()
  tty.send key
  # The command gets SIGTERM, then SIGKILL after the grace window; the
  # interrupt notice is committed once the tool returns. Without the
  # escalation a TERM-ignoring command keeps this waiting until it ends.
  tty.expectInHistory "interrupted by user"
  # Exactly one copy in the raw stream: the tool output appends the
  # notice (streamexec) and the turn-end commits it again
  # (onTurnInterrupted), the user-visible double-notice bug.
  tty.expectCount("interrupted by user", 1, where = "raw")
  let elapsed = epochTime() - t0
  doAssert elapsed < 6.0,
    keyLabel & " did not stop the shell command: took " &
      formatFloat(elapsed, ffDecimal, 1) & "s (the command ran to " &
      "completion first?)"
  tty.expectAlive()
  echo "  PASS: ", keyLabel, " stopped the command in ",
    formatFloat(elapsed, ffDecimal, 2), "s"

suite "interrupt a running shell command":
  test "Ctrl-C stops a running bash tool":
    runInterruptCase("interrupt_shell_ctrlc", "sleep 30", "\x03", "Ctrl-C")

  test "ESC stops a running bash tool":
    runInterruptCase("interrupt_shell_esc", "sleep 30", "\x1b", "ESC")

  test "ESC stops a running bash tool with a draft in the editor":
    runInterruptCase("interrupt_shell_draft", "sleep 30", "\x1b",
                     "ESC (draft)", draft = "correction")

  test "Ctrl-C stops a bash tool that ignores SIGTERM":
    # A shell that traps SIGTERM must still be stopped: the run's watcher
    # escalates to SIGKILL on the process tree.
    runInterruptCase("interrupt_shell_stubborn",
                     "trap '' TERM; sleep 30", "\x03", "Ctrl-C (SIGTERM-trapping)")

  test "ESC stops a bash tool whose foreground child is its own process group":
    # `set -m` puts the job in its own process group: the shell defers
    # SIGTERM while it waits for it, and the child never sees ours.
    runInterruptCase("interrupt_shell_jobcontrol",
                     "set -m; sleep 30", "\x1b", "ESC (job control)")

  test "Ctrl-C stops a bash tool under the sandbox":
    runInterruptCase("interrupt_shell_sandbox", "sleep 30", "\x03",
                     "Ctrl-C (sandboxed)", sandbox = true)
