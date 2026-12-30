import std/[os, osproc, streams, strutils, times, unittest]
import threecode/[actions, defaults, types, streamexec]

proc shellPath(path: string): string =
  when defined(windows): "'" & path.replace('\\', '/') & "'"
  else: quoteShell(path)

proc zshShell(): bool =
  when defined(windows): false
  else: shPath().lastPathPart.toLowerAscii == "zsh"

suite "streamexec: basic streaming":
  test "streams stdout lines":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo hello && echo world")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["hello", "world"]
    check rawOut == "hello\nworld\n"

  test "handles empty output":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "true")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines.len == 0
    check rawOut == ""

  test "handles single line without trailing newline":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "printf 'no newline'")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["no newline"]
    check rawOut == "no newline\n"

  test "streams partial prompt before newline":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "printf 'Prompt: waiting'; sleep 1; printf '\\nDone\\n'")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["Prompt: waiting", "Done"]
    check rawOut == "Prompt: waiting\nDone\n"

  test "preserves very long single-line output":
    # Needs python3 on PATH; skip cleanly where it's absent (e.g. some
    # Windows runners expose `python` but not `python3`). The streaming-
    # plumbing invariant is independently covered by the partial-prompt
    # and multi-line tests above.
    let py = findExe("python3")
    var pyUsable = false
    if py.len > 0:
      let (probe, probeCode) = execCmdEx(quoteShell(py) & " -c \"print(1)\"")
      pyUsable = probeCode == 0 and probe.strip == "1"
    if not pyUsable:
      skip()
    else:
      var lines: seq[string]
      let act = Action(kind: akBash,
        body: "python3 -c \"print('x' * 200000, end='')\"")
      let (rawOut, code, _) = runStreamingBash(act, nil,
        proc(line: string) = lines.add(line))
      check code == 0
      check rawOut.len == 200001
      check rawOut == repeat('x', 200000) & "\n"
      check lines.len == 1
      check lines[0] == repeat('x', 200000)

  test "preserves exit code":
    let act = Action(kind: akBash, body: "exit 42")
    let (_, code, _) = runStreamingBash(act, nil, nil)
    check code == 42

  test "exit code 1":
    let act = Action(kind: akBash, body: "false")
    let (_, code, _) = runStreamingBash(act, nil, nil)
    check code == 1

  test "tracks upstream pipeline failure while ignoring SIGPIPE 141":
    check parsePipeStatusFailed("1 0")
    check parsePipeStatusFailed("0 2 0")
    check not parsePipeStatusFailed("0 0")
    check not parsePipeStatusFailed("141 0")
    check not parsePipeStatusFailed("1")
    check not parsePipeStatusFailed("")
    var pipeFailed = false
    let r1 = runStreamingBash(Action(kind: akBash, body: "false | tail -20"),
      nil, nil, upstreamFailed = addr pipeFailed)
    check r1.code == 0
    check pipeFailed
    let r2 = runStreamingBash(Action(kind: akBash, body: "true | tail -20"),
      nil, nil, upstreamFailed = addr pipeFailed)
    check r2.code == 0
    check not pipeFailed
    let r3 = runStreamingBash(Action(kind: akBash, body: "set -u; IFS=:; sh -c 'exit 3' | tail -5"),
      nil, nil, upstreamFailed = addr pipeFailed)
    check r3.code == 0
    check pipeFailed
    when defined(posix):
      let r4 = runStreamingBash(Action(kind: akBash, body: "sh -c 'exit 141' | head -1"),
        nil, nil, upstreamFailed = addr pipeFailed)
      check r4.code == 0
      check not pipeFailed

  test "pipeline status footer stays silent when its file cannot be written":
    # The footer's write target is the tool's own bookkeeping, not the user's
    # to allow: a fence that leaves it unwritable must cost the statuses, not
    # the command's output. `> file 2>/dev/null` reports the refusal on the
    # still-open stderr, which the bash tool merges into the output (macOS
    # CI: the file sat in a read-only temp dir, so the leaked line broke
    # sandboxed parity and popped an ask card for the bookkeeping path), so
    # the silence has to come first.
    when defined(posix):
      let dir = getTempDir() / ("3code-footer-" & $getCurrentProcessId())
      createDir(dir)
      defer: removeDir(dir)
      writeFile(dir / "f.sh", "sh -c 'exit 3' | cat" & "\n" &
        pipeStatusFooter(dir / "absent" / "pipestatus", false))
      let (outp, code) = execCmdEx("bash " & quoteShell(dir / "f.sh"))
      check code == 0
      check outp == ""

  test "missing command reports the bare message, not the wrapper path":
    # `cmd.sh: line 4:` (the temp wrapper's full path) used to lead every
    # shell diagnostic and read like a project file in the transcript.
    let act = Action(kind: akBash, body: "3code_no_such_cmd_xyz --version")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 127
    if zshShell():
      check rawOut == "command not found: 3code_no_such_cmd_xyz\n"
    else:
      check rawOut == "3code_no_such_cmd_xyz: command not found\n"
    check "cmd.sh" notin rawOut

  test "other shell diagnostics lose the wrapper lead-in too":
    # Only the not-found message has a shell hook; a failed `cd` keeps
    # bash's own wording, but the `<wrapper>: line N: ` lead-in with the
    # temp path is dropped (streamed lines included).
    var lines: seq[string]
    let act = Action(kind: akBash, body: "cd /3code_no_such_dir_xyz")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code != 0
    if zshShell():
      check rawOut.startsWith("no such file or directory: /3code_no_such_dir_xyz")
    else:
      check rawOut.startsWith("cd: /3code_no_such_dir_xyz: ")
    check "3code_bash_" notin rawOut
    check lines == @[rawOut.strip()]

  test "wrapper lead-in strip keeps other text intact":
    let win = "C:/Users/a/AppData/Local/Temp/3code_bash_1_2/cmd.sh"
    check stripShellDiagPrefix(win & ": line 4: nim: command not found",
                               win) == "nim: command not found"
    check stripShellDiagPrefix(win & ": line 12: cd: /x: No such file",
                               win) == "cd: /x: No such file"
    # Only the wrapper's own lead-in goes: a path mentioned mid-line, a
    # different script, and a garbled lead-in stay untouched.
    check stripShellDiagPrefix("see " & win & ": line 4: boom",
                               win) == "see " & win & ": line 4: boom"
    check stripShellDiagPrefix("/tmp/other.sh: line 4: boom",
                               win) == "/tmp/other.sh: line 4: boom"
    check stripShellDiagPrefix(win & ": line x: boom", win) ==
      win & ": line x: boom"
    # zsh (the macOS shell) spells the same lead-in `<wrapper>:N: ` with
    # no "line" word, so a permission-denied exec surfaced with the
    # huge wrapper temp path the bash form already strips.
    let mac = "/var/folders/x1/j4j3gkyj2dvggt32nbnj2y6he/T/" &
              "3code_bash_1851_1797092868/cmd.sh"
    # The blocked fixture is built by concatenation, never spelled as
    # one literal token: an idle agent grepping this file would emit
    # output the ask gate scrapes (denial wording + an ask-covered
    # path) and stall on an approval prompt for a path it never ran.
    let blocked = "/" & "den" & "ied" & "/" & "fo" & "o"
    check stripShellDiagPrefix(mac & ":4: " & blocked & ": permission denied",
                               mac) == blocked & ": permission denied"
    check stripShellDiagPrefix(mac & ":12: cd: /x: no such file or directory", mac) ==
      "cd: /x: no such file or directory"
    # A `:N:` that belongs to the message (a port, an IPv6-ish token)
    # is not the wrapper, and a zsh lead-in without the space stays.
    check stripShellDiagPrefix("see " & mac & ":4: boom", mac) ==
      "see " & mac & ":4: boom"
    check stripShellDiagPrefix(mac & ":x: boom", mac) == mac & ":x: boom"
    # zsh builtin form `<wrapper>:<builtin>:N: ` (verified on the macOS
    # VM): the builtin name goes too, message word order untouched.
    check stripShellDiagPrefix(mac & ":cd:3: no such file or directory: /x", mac) ==
      "no such file or directory: /x"
    check stripShellDiagPrefix(mac & ":2: command not found: nosuchcmd_xyz", mac) ==
      "command not found: nosuchcmd_xyz"

  test "cancelActiveTool stops streamed bash process tree promptly":
    let started = epochTime()
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "echo ready; sh -c 'sleep 30 & wait'")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) =
        lines.add(line)
        if line == "ready":
          cancelActiveTool())
    check "ready" in lines
    check rawOut.contains("ready")
    check code != 0
    check epochTime() - started < 5.0

  test "cancelActiveTool escalates to SIGKILL when the command ignores SIGTERM":
    ## A cancelled command that traps (or defers) SIGTERM used to keep
    ## `runStreamingBash` blocked until the command finished on its own;
    ## the turn only printed "interrupted by user" after that.
    let started = epochTime()
    var lines: seq[string]
    let act = Action(kind: akBash, body: "trap '' TERM; echo ready; sleep 30")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) =
        lines.add(line)
        if line == "ready":
          cancelActiveTool())
    check "ready" in rawOut
    check code != 0
    check epochTime() - started < 5.0

suite "streamexec: stderr handling":
  test "stderr appears inline in stdout":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo out; echo err >&2")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check "out" in rawOut
    check "err" in rawOut

  test "stderr-only command":
    let act = Action(kind: akBash, body: "echo only_stderr >&2")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.contains("only_stderr")

suite "streamexec: stdin piping":
  test "pipes stdin to command":
    let act = Action(kind: akBash, body: "cat", stdin: "hello from stdin\n")
    var lines: seq[string]
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check "hello from stdin" in rawOut

  test "empty stdin does not hang":
    let act = Action(kind: akBash, body: "echo done", stdin: "")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.contains("done")

suite "streamexec: env vars":
  test "PAGER is set to cat":
    let act = Action(kind: akBash, body: "echo $PAGER")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.strip == "cat"

  test "TERM is set to dumb":
    let act = Action(kind: akBash, body: "echo $TERM")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.strip == "dumb"

  test "NO_COLOR is set":
    let act = Action(kind: akBash, body: "echo $NO_COLOR")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.strip == "1"

  test "environment variables from the 3code process reach the child":
    # Full passthrough is the design: the child inherits the parent
    # environment unchanged, the wrapper only overrides the hygiene set.
    putEnv("THREECODE_ENV_PROBE", "sentinel")
    let act = Action(kind: akBash, body: "echo $THREECODE_ENV_PROBE")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.strip == "sentinel"

  test "credential-shaped variable names pass through unfiltered":
    # Decision record: the fence covers files and network, never the
    # environment. A scrub or name filter must break this test on purpose.
    putEnv("THREECODE_ENV_PROBE_API_KEY", "not-filtered")
    let act = Action(kind: akBash, body: "echo $THREECODE_ENV_PROBE_API_KEY")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut.strip == "not-filtered"

suite "streamexec: multi-line output":
  test "streams many lines":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "seq 1 10")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines.len == 10
    check lines[0] == "1"
    check lines[9] == "10"
    check rawOut.count('\n') == 10

  test "streams output with delays between lines":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "for i in 1 2 3; do echo \"line $i\"; sleep 0.1; done")
    let (_, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["line 1", "line 2", "line 3"]

suite "streamexec: special characters":
  test "handles output with special shell chars":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo 'hello world' && echo 'a|b>c'")
    let (_, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check "hello world" in lines
    check "a|b>c" in lines

  test "handles empty lines in output":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo 'a'; echo ''; echo 'b'")
    let (_, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["a", "", "b"]

  test "handles unicode output":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo '● ○ ◔ ◑ ◕'")
    let (_, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines[0].contains("●")

suite "streamexec: terminal control bytes in tool output":
  # Tool output that is itself terminal frames (a nested TUI under a pipe)
  # carries cursor controls. The reader models one physical line, so the
  # bytes must be interpreted against that model — never passed through to
  # be painted inside the fat prompt's own rows (the report.md corruption:
  # duplicated bars/prompts stacked up the screen, rows shifting).
  test "vertical cursor moves end lines, EL clears, colors stay":
    var lines: seq[string]
    # One nested frame: a meter row, then CR + CUU + EL + the notice row.
    let act = Action(kind: akBash,
      body: "printf '  meter 1'; printf '\\r\\033[1A\\033[2K  notice 1'; printf '\\n'; " &
        "printf '  meter 2'; printf '\\r\\033[1A\\033[2K  notice 2'; printf '\\n'")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check lines == @["  meter 1", "  notice 1", "  meter 2", "  notice 2"]
    check rawOut == "  meter 1\n  notice 1\n  meter 2\n  notice 2\n"

  test "EL0 truncates at the column, CUB/CUF move within the line":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "printf 'abcdef'; printf '\\033[2D\\033[K'; printf '\\n'; " &
        "printf 'ab'; printf '\\033[2C'; printf 'Z'; printf '\\n'")
    let (rawOut, _, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["abcd", "ab  Z"]
    check rawOut == "abcd\nab  Z\n"

  test "backspace erases a column":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "printf 'abc\\b\\bx'; printf '\\n'")
    let (_, _, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["axc"]

  test "SGR color passes through on a growing line":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "printf '\\033[31mred\\033[0m\\n'")
    let (_, _, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["\x1b[31mred\x1b[0m"]

  test "OSC queries drop without touching rows":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "printf 'a\\033]11;?\\007b\\n'")
    let (rawOut, _, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["ab"]
    check rawOut == "ab\n"

suite "streamexec: binary output suppression":
  test "suppresses streaming callback after NUL byte":
    var lines: seq[string]
    # Octal NUL (\000), not hex (\x00): the script runs under /bin/sh,
    # which is dash on Debian/Ubuntu CI. dash's printf only understands
    # POSIX octal escapes (\nnn); \x00 is a bashism it emits literally,
    # which would never trip the suppress path the test exercises.
    let act = Action(kind: akBash,
      body: "printf 'before\\n\\000binary\\000garbage\\nafter\\n'")
    let (rawOut, code, _) = runStreamingBash(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    check "before" in lines
    # Once binary content starts, no further lines stream to the callback.
    check "after" notin lines
    # NUL bytes are skipped from rawOut (they are not valid text and
    # trigger false-positive binary detection on Windows where the pipe
    # layer appends a trailing NUL).

suite "streamexec: callback is optional":
  test "nil callback works":
    let act = Action(kind: akBash, body: "echo hello")
    let (rawOut, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    check rawOut == "hello\n"

  test "default callback is nil":
    let act = Action(kind: akBash, body: "echo hello")
    let (rawOut, code, _) = runStreamingBash(act, nil)
    check code == 0
    check rawOut == "hello\n"

  test "HOME stays at the real user home, never a per-run 3code_bash temp dir":
    # Regression lock for Windows bash redirecting HOME into the per-run
    # `3code_bash_*` temp dir: `~` expanded to `/tmp/3code_bash_*` (with
    # only cmd.sh/stdin) instead of the user's real home directory.
    let act = Action(kind: akBash, body: "echo \"$HOME\"")
    let (rawOut, code, _) = runStreamingBash(act, nil)
    check code == 0
    let gotHome = rawOut.strip
    check gotHome.len > 0
    check "3code_bash_" notin gotHome

suite "streamexec: file mutation snapshot":
  test "before-content snapshot for mutation commands":
    let tmpDir = getTempDir() / "3code_test_stream_" & $getCurrentProcessId()
    createDir(tmpDir)
    let filePath = tmpDir / "target.txt"
    writeFile(filePath, "original content\n")
    let act = Action(kind: akBash, body: "echo 'new content' > " & shellPath(filePath))
    let (_, code, _) = runStreamingBash(act, nil, nil)
    check code == 0
    let content = readFile(filePath)
    check content == "new content\n"
    removeDir(tmpDir)

suite "runActionStreaming: non-bash delegation":
  test "delegates akRead to runAction":
    let act = Action(kind: akRead, path: "/nonexistent/path/file.txt")
    let (output, code, _) = runActionStreaming(act, nil, nil)
    check code == 1
    check "does not exist" in output or "error" in output

  test "delegates akWrite to runAction":
    let tmpDir = getTempDir() / "3code_test_stream_" & $getCurrentProcessId()
    createDir(tmpDir)
    let filePath = tmpDir / "test_write.txt"
    let act = Action(kind: akWrite, path: filePath, body: "hello")
    let (output, code, _) = runActionStreaming(act, nil, nil)
    check code == 0
    check "wrote" in output
    removeDir(tmpDir)

  test "delegates akPlan to runAction":
    let act = Action(kind: akPlan,
      plan: @[PlanItem(text: "step 1", status: "pending")])
    let (output, code, _) = runActionStreaming(act, nil, nil)
    check code == 0
    check "step 1" in output

  test "delegates akError to runAction":
    let act = Action(kind: akError, body: "something went wrong")
    let (output, code, _) = runActionStreaming(act, nil, nil)
    check code == 1
    check "something went wrong" in output

suite "runActionStreaming: bash post-processing":
  test "clips long output":
    let bigCmd = "python3 -c \"print('x' * 10000)\" 2>/dev/null || perl -e 'print \"x\" x 10000'"
    var lines: seq[string]
    let act = Action(kind: akBash, body: bigCmd)
    let (output, code, _) = runActionStreaming(act, nil,
      proc(line: string) = lines.add(line))
    check code == 0
    # Output should be clipped (body < raw 10000 chars)
    check output.len < 10000

  test "merges stderr inline with stdout":
    let act = Action(kind: akBash, body: "echo out; echo err >&2")
    let (output, code, _) = runActionStreaming(act, nil, nil)
    check code == 0
    check "[stderr]" notin output
    check "out" in output
    check "err" in output

  test "propagates non-zero exit code":
    let act = Action(kind: akBash, body: "exit 1")
    let (_, code, _) = runActionStreaming(act, nil, nil)
    check code == 1

suite "runActionStreaming: streaming callback fires":
  test "callback receives lines in order":
    var lines: seq[string]
    let act = Action(kind: akBash, body: "echo alpha; echo beta; echo gamma")
    discard runActionStreaming(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["alpha", "beta", "gamma"]

  test "callback fires for slow commands":
    var lines: seq[string]
    let act = Action(kind: akBash,
      body: "for i in 1 2 3; do echo \"slow_$i\"; sleep 0.1; done")
    discard runActionStreaming(act, nil,
      proc(line: string) = lines.add(line))
    check lines == @["slow_1", "slow_2", "slow_3"]

suite "runActionStreaming: read cache integration":
  test "short-circuits on unchanged full read":
    let cache = newReadCache()
    let tmpDir = getTempDir() / "3code_test_cache_" & $getCurrentProcessId()
    createDir(tmpDir)
    let filePath = tmpDir / "cached.txt"
    writeFile(filePath, "cached content\n")
    # Prime the cache
    let act1 = Action(kind: akRead, path: filePath)
    discard runAction(act1, cache)
    # Now read via bash cat — should short-circuit
    let act2 = Action(kind: akBash, body: "cat " & shellPath(filePath))
    let (output, code, _) = runActionStreaming(act2, cache, nil)
    check code == 0
    check "unchanged" in output
    removeDir(tmpDir)

suite "streamexec: no external timeout dependency":
  # Regression: bash execution wrapped the command in `exec timeout
  # --foreground {cap}s sh ...`, relying on GNU `timeout`. That binary is
  # absent on stock macOS, so every bash tool call failed with
  # "exec: timeout: not found". The fix enforces the cap natively (a
  # watchdog thread signals the process group) and no longer shells out to
  # `timeout`. These tests guard both the plain-execution path and the native
  # cap on all platforms.
  test "runAction runs bash without shelling out to `timeout`":
    let act = Action(kind: akBash, body: "echo native-exec-ok")
    let (o, code, _) = runAction(act)
    check code == 0
    check "native-exec-ok" in o

  test "native timeout kills a runaway command (exit 124)":
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 2)
    let started = epochTime()
    let (o, code, _) = runAction(act)
    let elapsed = epochTime() - started
    check code == 124
    check elapsed < 6.0
    # Nobody took the note, so this path keeps it inline in the output.
    check "[Timed out after 2s]" in o

  test "native timeout via streaming path (exit 124)":
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 2)
    let started = epochTime()
    let (o, code, _) = runActionStreaming(act, nil, nil)
    let elapsed = epochTime() - started
    check code == 124
    check elapsed < 6.0
    check "[Timed out after 2s]" in o

  test "a timed-out run hands its note to the sink, not the output":
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 2)
    var note = "stale"
    let (o, code, _) = runActionStreaming(act, nil, nil,
                                          timeoutNote = addr note)
    check code == 124
    check note == "Timed out after 2s"
    check "Timed out" notin o

suite "streamexec: force_timeout":
  # The config-level resolution rules are covered in
  # tests/config/test_config_extra.nim; these prove the cap actually
  # reaches the process and the note reports the cap that ended it.
  teardown:
    forceTimeoutSetting = 0
    maxTimeoutSetting = 0

  test "force_timeout replaces the model's request entirely":
    forceTimeoutSetting = 2
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 30)
    let started = epochTime()
    let (o, code, _) = runActionStreaming(act, nil, nil)
    let elapsed = epochTime() - started
    check code == 124
    check elapsed < 6.0
    check "[Timed out after 2s]" in o

  test "force_timeout applies when the model omits timeout":
    forceTimeoutSetting = 2
    let act = Action(kind: akBash, body: "sleep 30")
    let (_, code, cap) = runStreamingBash(act, nil, nil)
    check cap == 2
    check code == 124

suite "streamexec: max_timeout raises the default":
  # The one-setting promise: a configured max_timeout governs runs the
  # model sent with no `timeout` at all. Resolution rules live in
  # tests/config/test_config_extra.nim; these prove the raised default
  # reaches the executor and the note names the cap that ended the run.
  setup:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  teardown:
    maxTimeoutSetting = 0
    forceTimeoutSetting = 0

  test "a run that outlives the configured cap dies with the plain note":
    maxTimeoutSetting = 2
    let act = Action(kind: akBash, body: "sleep 30")
    let started = epochTime()
    let (o, code, _) = runActionStreaming(act, nil, nil)
    let elapsed = epochTime() - started
    check code == 124
    check elapsed < 6.0
    check "[Timed out after 2s]" in o

  test "the same run completes under a raised cap":
    maxTimeoutSetting = 8
    let act = Action(kind: akBash, body: "sleep 4")
    let started = epochTime()
    let (o, code, _) = runActionStreaming(act, nil, nil)
    let elapsed = epochTime() - started
    check code == 0
    check elapsed < 7.0

  test "a request below the raised ceiling is killed at the requested cap":
    maxTimeoutSetting = 60
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 2)
    let started = epochTime()
    let (o, code, _) = runActionStreaming(act, nil, nil)
    let elapsed = epochTime() - started
    check code == 124
    check elapsed < 6.0
    check "[Timed out after 2s]" in o

  test "a request above the ceiling is clamped, and the note says to what":
    maxTimeoutSetting = 2
    let act = Action(kind: akBash, body: "sleep 30", timeoutSecs: 30)
    let (o, code, _) = runActionStreaming(act, nil, nil)
    check code == 124
    check "[Timed out after 2s]" in o

suite "streamexec: first-turn dispatch gate":
  test "a held gate blocks command start and allows it exactly once":
    let tmpDir = getTempDir() /
      ("3code_test_gate_" & $getCurrentProcessId())
    createDir(tmpDir)
    defer: removeDir(tmpDir)
    let marker = tmpDir / "ran.txt"
    let act = Action(kind: akBash,
      body: "printf 'once\\n' >> " & shellPath(marker))
    var gateCalls = 0
    var allow = false
    let gate: ToolStartGate = proc (): tuple[ok: bool; error: string] =
      inc gateCalls
      if allow: (true, "")
      else: (false, "snap: workspace not entered before tool dispatch")
    let prev = getToolStartGate()
    setToolStartGate(gate)
    defer: setToolStartGate(prev)
    let (rawOut, code, _) = runStreamingBash(act, nil)
    check code != 0
    check rawOut.startsWith("error:")
    check "snap: workspace not entered before tool dispatch" in rawOut
    check gateCalls == 1
    check not fileExists(marker)
    allow = true
    let (rawOutAllowed, codeAllowed, _) = runStreamingBash(act, nil)
    check codeAllowed == 0
    check rawOutAllowed == ""
    check gateCalls == 2
    check readFile(marker) == "once\n"

  test "runActionStreaming surfaces the refusal without a diff":
    let tmpDir = getTempDir() /
      ("3code_test_gate_action_" & $getCurrentProcessId())
    createDir(tmpDir)
    defer: removeDir(tmpDir)
    let target = tmpDir / "out.txt"
    let act = Action(kind: akBash,
      body: "printf 'ran\\n' > " & shellPath(target))
    let prev = getToolStartGate()
    setToolStartGate(proc (): tuple[ok: bool; error: string] =
      (false, "snap: workspace not entered before tool dispatch"))
    defer: setToolStartGate(prev)
    let (output, code, diff) = runActionStreaming(act, nil)
    check code != 0
    check output.startsWith("error:")
    check "snap: workspace not entered" in output
    check diff == ""
    check not fileExists(target)

when defined(windows):
  suite "streamexec: Windows bash resolution":
    # Issue #34: a Windows user with Git for Windows but no installer-run
    # MSYS2 tree still needs a bash. resolveBash() prefers the Git for
    # Windows install, so this suite asserts that rather than the old
    # "returns empty" contract.
    test "resolveBash finds a bash when the bundled trees are absent":
      cachedBash = ""  # defeat the threadvar cache
      let bundled = [getEnv("LOCALAPPDATA") & r"\3code\git\bin\bash.exe",
                     getEnv("LOCALAPPDATA") & r"\3code\git\usr\bin\bash.exe",
                     getEnv("LOCALAPPDATA") & r"\3code\msys64\usr\bin\bash.exe"]
      var anyBundled = false
      for b in bundled:
        if fileExists(b): anyBundled = true
      if not anyBundled:
        let b = resolveBash()
        check b.len > 0
        # The CI runner and most Windows boxes carry Git for Windows or a
        # system MSYS2, so the fallback should resolve to one of those.
        check b.toLowerAscii.contains("git") or b.toLowerAscii.contains("msys")

    test "runStreamingBash runs through the resolved bash":
      cachedBash = ""
      let act = Action(kind: akBash, body: "echo hello")
      let (output, code, _) = runStreamingBash(act, nil, nil)
      check code == 0
      check "hello" in output

when defined(posix):
  import threecode/sandbox

  suite "streamexec: posix shell resolution":
    # The bash tool runs its script through shPath(): config override,
    # then the shell 3code was started in ($SHELL) when it is a working
    # bash-compatible shell, then bash, then zsh — and never sh. These
    # tests pin $SHELL and reset the memo cache to exercise each rung;
    # the ambient SHELL is restored so the parity suite below sees the
    # real one.
    let ambientShell = getEnv("SHELL")

    template withShell(sh: string, body: untyped) =
      putEnv("SHELL", sh)
      cachedPosixShell = ""
      try:
        body
      finally:
        putEnv("SHELL", ambientShell)
        cachedPosixShell = ""

    test "$SHELL wins when it is a working POSIX shell":
      withShell(findExe("bash")):
        check shPath() == findExe("bash")

    test "a non-POSIX $SHELL falls back to bash":
      # fish/nushell/elvish/xonsh/csh parse a different language; the
      # tool's contract is bash, so they are skipped.
      withShell("/usr/bin/fish"):
        check shPath() == findExe("bash")

    test "a plain-POSIX $SHELL (sh/dash/ksh) falls back to bash":
      # Even as $SHELL, sh/dash/ash and ksh are rejected: they parse a
      # reduced language (no PIPESTATUS, no &>), which is the original
      # /bin/sh bug in login-shell form.
      for sh in ["/bin/sh", "/usr/bin/dash", "/bin/ksh"]:
        withShell(sh):
          check shPath() == findExe("bash")

    test "a dead $SHELL falls back to bash":
      # chsh without install, a removed brew formula: $SHELL names a
      # binary that is gone, so the probe rejects it.
      withShell("/nonexistent/3code-test/sh"):
        check shPath() == findExe("bash")

    test "the resolved shell actually executes the tool script":
      withShell(findExe("bash")):
        let act = Action(kind: akBash, body: "echo shell-ok")
        let (outp, code, _) = runStreamingBash(act, nil, nil)
        check code == 0
        check "shell-ok" in outp

  suite "streamexec: sandboxed bash parity":
    test "PIPESTATUS and heredoc survive the sandboxed path":
      # community.3code thread 15: on a Debian box the bash tool ran its
      # command through /bin/sh (dash) on both the fenced and unfenced
      # paths, so bash-only constructs models write (PIPESTATUS,
      # multiline heredocs) died in confusing ways while the tool
      # contract, the prompts, and the Windows path all say bash. Both
      # exec paths resolve one interpreter now, so the sandboxed run
      # must answer byte-identically to the unconfined one.
      let bin = getCurrentDir() / "3code"
      # Probe-and-skip, matching the suite's documented posture for
      # hosts where a leg cannot engage: backendWorks covers the
      # Landlock domain, but the parity contract also rides the Linux
      # bind-mask (the authority denies every fenced command carries),
      # and that leg needs unprivileged user namespaces. Where they
      # are disabled (some distros, most containers) the mask degrades
      # with a notice that lands in the fenced output and breaks the
      # byte-equality check for a reason that has nothing to do with
      # the interpreter under test. A `--deny` of a scratch file is
      # exactly the masked shape: silent where the namespaces work,
      # the degrade notice where they do not.
      var maskWorks = true
      block:
        let probeDir = getTempDir() /
          ("3code-maskprobe-" & $getCurrentProcessId())
        try:
          createDir(probeDir)
          writeFile(probeDir / "f", "")
          var p = startProcess(bin,
            args = ["sandbox", "restrict", probeDir, "--deny",
                     probeDir / "f", "--", "true"],
            options = {poStdErrToStdOut})
          let outp = readAll(p.outputStream)
          # Any sandwall notice (the unshare degrade, or the landlock
          # prctl degrade on kernels that refuse NO_NEW_PRIVS) means the
          # fence cannot engage cleanly on this host.
          maskWorks = p.waitForExit() == 0 and
            "sandwall:" notin outp
          p.close()
        except CatchableError:
          maskWorks = false
        finally:
          try: removeDir(probeDir) except CatchableError: discard
      if not fileExists(bin) or not sandbox.backendWorks(bin) or
          (when defined(linux): not maskWorks else: false):
        skip()
      else:
        let dir = getTempDir() /
          ("3code-bashparity-" & $getCurrentProcessId() & "-" &
            $epochTime().int64)
        createDir(dir)
        # Paths only, no host rules: the contract under test is the
        # interpreter, so the wall-proxy leg stays out of the run.
        writeFile(dir / ".sandbox", "deny /\n" & baselinePolicyText & "allow " & dir & "\n")
        let prevDir = getCurrentDir()
        let saved = (sandboxEnabled, sandbox.active, sandbox.procboxExe,
                     sandbox.current)
        setCurrentDir(dir)
        sandbox.current = sandbox.loadPolicy(dir)
        sandbox.active = true
        sandbox.procboxExe = bin
        defer:
          setCurrentDir(prevDir)
          (sandboxEnabled, sandbox.active, sandbox.procboxExe,
              sandbox.current) = saved
          removeDir(dir)
        # Byte parity needs a fence that engages cleanly: kernels (or
        # container sandboxes) that deny unprivileged user namespaces
        # print a degrade notice into every restricted run — noise that
        # has nothing to do with the interpreter under test. Probe over
        # the exact restricted-bash path the parity legs take and skip
        # where the fence cannot engage, the same posture as the netns
        # e2e in tests/core/test_wall_bash.
        let (probeOut, probeCode, _) =
          runStreamingBash(Action(kind: akBash, body: "true\n"), nil, nil)
        if probeCode != 0 or "sandwall:" in probeOut:
          skip()
        else:
          let body = "(exit 3) | cat\n" &
            "echo \"pipestatus=${PIPESTATUS[0]}-${PIPESTATUS[1]}\"\n" &
            "read -r got <<'EOF'\nheredoc payload\nEOF\n" &
            "echo \"heredoc=$got\"\n"
          let act = Action(kind: akBash, body: body)
          let (boxed, codeBoxed, _) = runStreamingBash(act, nil, nil)
          # Unconfined leg: the setsid path a sandbox-off run takes.
          sandbox.active = false
          let (plain, codePlain, _) = runStreamingBash(act, nil, nil)
          check codeBoxed == 0
          check codePlain == 0
          check boxed == plain
          check "pipestatus=3-0" in boxed
          check "heredoc=heredoc payload" in boxed

    test "a deny already covered by a denied root stays silent and unreachable":
      # Integration regression: the authority denies ride every fenced
      # command (argv plus the box child's own guards). Under a policy
      # that already refuses their ancestors they are implied, and
      # raising the Linux bind-mask for them printed the sandwall
      # degrade notice into the fenced output on hosts without user
      # namespaces. The denial itself never needed the mask here: the
      # covering root refuses the path in every backend, so the output
      # must stay clean while the guarded file still does not open.
      let bin = getCurrentDir() / "3code"
      if not fileExists(bin) or not sandbox.backendWorks(bin):
        skip()
      else:
        # The silence assertion assumes an engaged fence: on hosts whose
        # kernel refuses prctl(NO_NEW_PRIVS) the landlock layer degrades
        # with a notice (arm64 CI runners, observed 2026-11) and the
        # premise of this regression is gone. Skip, like the
        # backendWorks false cases.
        let probeDir = getTempDir() /
          ("3code-implied-deny-probe-" & $getCurrentProcessId())
        createDir(probeDir)
        # The probe must load a rule file like the real command: the
        # degrade notice under test ("WITHOUT read-only rule-file
        # enforcement") only fires when a policy is loaded.
        writeFile(probeDir / ".sandbox",
          "deny /\n" & baselinePolicyText & "allow " & probeDir & "\n")
        let (probeMerged, probeCode) = execCmdEx(
          bin.quoteShell & " sandbox --policy " &
          (probeDir / ".sandbox").quoteShell & " restrict " &
          probeDir.quoteShell & " -- true", options = {poStdErrToStdOut})
        removeDir(probeDir)
        if probeCode != 0 or "sandwall:" in probeMerged:
          skip()
        else:
          let dir = getTempDir() /
            ("3code-implied-deny-" & $getCurrentProcessId() & "-" &
              $epochTime().int64)
          createDir(dir)
          writeFile(dir / ".sandbox",
            "deny /\n" & baselinePolicyText & "allow " & dir & "\n")
          defer: removeDir(dir)
          let guarded = "/nonexistent/3code-implied-deny/config"
          let cmd = bin.quoteShell & " sandbox --policy " &
            (dir / ".sandbox").quoteShell & " restrict " & dir.quoteShell &
            " --deny " & guarded.quoteShell & " -- sh -c " &
            quoteShell("echo boxed-ok; cat " & guarded)
          let (merged, code) = execCmdEx(cmd, options = {poStdErrToStdOut})
          check "boxed-ok" in merged
          check "sandwall:" notin merged
          # The implied deny must not loosen anything: the covered path
          # stays unreachable, so the trailing cat fails the command.
          check code != 0

else:
  suite "streamexec: sandboxed bash parity":
    test "posix-only contract":
      # The Windows path already resolves a real bash (suite above).
      skip()
