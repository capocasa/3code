## Resize reproducer for the duplicate-line bug, for machines where a PTY
## cannot be opened (this sandbox denies /dev/pts, so tests/tty_expect's
## `openpty` fails).
##
## It runs the REAL interactive binary, not a simulation:
##   * `fake_tty.so` fakes isatty/TIOCGWINSZ/termios on fds 0-2 and reports
##     the size written to a file, so the app takes its live-terminal paint
##     paths (`liveEditorFooterAnchored`) with no PTY;
##   * the shim writes an in-band `OSC 9999;<cols>x<rows>` marker to fd 2
##     (pointed at the same pipe as stdout) at the exact byte offset where
##     the app learns a new size, so the replay can apply the resize there;
##   * the driver types a prompt that starts a streaming bash tool call and
##     changes the width mid-stream with a real SIGWINCH — the same thing
##     TIOCSWINSZ does in the tty suite;
##   * `model.py` replays the captured bytes through a screen + scrollback
##     model whose cursor clamps to the visible screen, like a real
##     terminal (ttty's grid lets CSI A walk into history).
##
## The script fails when any content row (command banner or streamed output)
## appears more than once, which is the reported bug: a volatile block
## taller than the screen scrolls the screen on every repaint and strands a
## copy of each changed row in scrollback.
##
## Usage: `nim c -r tests/tools/faketty/faketty_resize.nim` from the repo
## root after building build/3code_stub (sh tests/tools/build_binary.sh
## build/3code_stub src/threecode.nim -d:ssl -d:providerStub --threads:on)
## and compiling the shim:
##   cc -shared -fPIC -o tests/tools/faketty/fake_tty.so \
##      tests/tools/faketty/fake_tty.c -ldl

import std/[json, os, osproc, posix, strutils, strtabs, times]

const
  TermW = 80
  TermH = 24
  Here = "tests/tools/faketty"
  SIGWINCH {.importc, header: "<signal.h>".} = cint(28)

var
  rawCapture: string
  root = "/tmp/faketty_resize"
  sizeFile = root / "size.txt"
  shimPath = ""
  binPath = ""

proc setSize(cols, rows: int) =
  writeFile(sizeFile, $rows & " " & $cols)

proc writeFixture(cmd: string; stream: seq[string]) =
  removeDir(root)
  createDir(root / "run")
  createDir(root / "xdg" / "3code")
  createDir(root / "data")
  createDir(root / "tmp")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
sandbox = off
tone = dark

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[test]
stub_responses = """ & (root / "run" / "stub_responses.json") & "\n")
  let responses = %*[
    {"role": "assistant", "content": "", "contentChunks": [],
     "tool_calls": [
       {"id": "c_poll", "type": "function",
        "function": {"name": "bash", "arguments": $ %*{"command": cmd}},
        "stub": {"stream": stream, "streamDelayMs": 300, "code": 0}}
     ],
     "usage": {"promptTokens": 30, "completionTokens": 5,
               "totalTokens": 35, "cachedTokens": 0}},
    {"role": "assistant", "content": "DONE-MARKER",
     "contentChunks": ["DONE-MARKER"],
     "usage": {"promptTokens": 40, "completionTokens": 4,
               "totalTokens": 44, "cachedTokens": 0}}
  ]
  writeFile(root / "run" / "stub_responses.json", $responses)

proc driveFixture(): string =
  ## Run the binary through the resize scenario and return the raw bytes.
  let cmd = "cd ~/p/3code/ctrl && timeout 570 bash -c 'while :; do out=$(gh " &
    "api \"repos/capocasa/3code/commits/94f80888/check-runs?per_page=100\" " &
    "--jq \"[.check_runs[] | ...]\"); echo \"$out\"; sleep 20; done'"
  # Every wrapped row of every streamed line is unique, so any row that
  # appears twice in the replay is a real duplicate, not a wrap fragment.
  var stream: seq[string]
  for i in 0 ..< 10:
    var parts: seq[string]
    for j in 0 ..< 24:
      parts.add align($i, 2) & ":" & align($j, 2) & "row-" &
        chr(ord('a') + i) & chr(ord('a') + i) & chr(ord('a') + j mod 26)
    stream.add "poll" & align($i, 2) & "|" & parts.join(",")
  writeFixture(cmd, stream)
  setSize(TermW, TermH)

  var inPipe, outPipe: array[2, cint]
  doAssert pipe(inPipe) == 0
  doAssert pipe(outPipe) == 0

  let pid = fork()
  if pid == 0:
    discard dup2(inPipe[0], 0)
    discard dup2(outPipe[1], 1)
    discard dup2(outPipe[1], 2)  # shim markers ride the same pipe
    discard close(inPipe[1])
    discard close(outPipe[0])
    discard setpgid(0, 0)
    for k, v in envPairs():
      if k in ["LD_PRELOAD", "FAKE_TTY_SIZE"]: continue
      putEnv(k, v)
    putEnv("LD_PRELOAD", shimPath)
    putEnv("FAKE_TTY_SIZE", sizeFile)
    putEnv("TERM", "xterm-256color")
    putEnv("HOME", root)
    putEnv("TMPDIR", root / "tmp")
    putEnv("XDG_CONFIG_HOME", root / "xdg")
    putEnv("XDG_DATA_HOME", root / "data")
    discard chdir(root / "run")
    let argv = allocCStringArray([binPath, "-x", "-i"])
    discard execv(binPath, argv)
    quit(127)

  discard close(inPipe[0])
  discard close(outPipe[1])
  let inFd = inPipe[1]
  let outFd = outPipe[0]
  discard fcntl(outFd, F_SETFL, fcntl(outFd, F_GETFL) or O_NONBLOCK)

  proc drain(): string =
    var buf: array[65536, char]
    while true:
      let n = read(outFd, addr buf[0], buf.len)
      if n <= 0: break
      result.add buf.toOpenArray(0, n - 1).join("")

  proc collect() =
    rawCapture.add drain()
    while true:
      let more = drain()
      if more.len == 0: break
      rawCapture.add more

  proc send(text: string) =
    discard write(inFd, unsafeAddr text[0], text.len)

  proc at(ms: int) = sleep(ms)

  var bootWait = 0
  while bootWait < 15000 and "type a prompt" notin rawCapture:
    at(100)
    rawCapture.add drain()
    inc bootWait, 100
  at(300)
  rawCapture.add drain()
  send "run the poll loop\n"
  at(800)
  rawCapture.add drain()
  # Three width changes while the tool is still streaming (10 lines at
  # 300ms), each with a real SIGWINCH.
  for w in [60, 45, 80]:
    setSize(w, TermH)
    discard posix.kill(pid, SIGWINCH)
    at(600)
    rawCapture.add drain()

  let deadline = epochTime() + 25.0
  while epochTime() < deadline and "DONE-MARKER" notin rawCapture:
    at(200)
    rawCapture.add drain()
  at(2500)
  rawCapture.add drain()
  send ":q\n"
  var status: cint
  var waited = 0
  while waited < 10000:
    if waitpid(pid, status, WNOHANG) == pid: break
    at(100)
    rawCapture.add drain()
    inc waited, 100
  if waited >= 10000:
    discard posix.kill(pid, SIGKILL)
    discard waitpid(pid, status, 0)
  discard close(inFd)
  at(200)
  rawCapture.add drain()
  result = rawCapture

proc main() =
  let cwd = getCurrentDir()
  shimPath = getEnv("FAKE_TTY_SHIM", cwd / Here / "fake_tty.so")
  binPath = getEnv("FAKE_TTY_BIN", cwd / "build" / "3code_stub")
  doAssert fileExists(shimPath),
    "missing " & shimPath & " - see this file's header for the cc line"
  doAssert fileExists(binPath), "missing " & binPath
  doAssert fileExists(cwd / Here / "model.py"), "missing model.py"

  let raw = driveFixture()
  writeFile("/tmp/faketty_resize/capture.bin", raw)
  echo "captured bytes: ", raw.len

  let model = cwd / Here / "model.py"
  let report = execProcess("python3", args = [model, "/tmp/faketty_resize/capture.bin"],
    options = {poUsePath})
  stdout.write report
  let ok = "RESULT: PASS" in report
  quit(if ok: 0 else: 1)

main()
