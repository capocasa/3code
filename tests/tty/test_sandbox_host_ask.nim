discard """
  ## End-to-end TTY tests for interactive hostname asks (`ask %`).
  ##
  ## Drives the real `3code` binary over a PTY (POSIX) or ConPTY (Windows):
  ## - bash network connect to a subdomain (`foo.example.org`) shows the ask
  ##   card with `Ctrl-O` / `:f` ("yes, entire domain"), and `:f` writes
  ##   `allow *.example.org`;
  ## - bash network connect to an apex domain (`google.com`) omits the
  ##   entire-domain option, `:d` declines without writing a rule, and `:a`
  ##   writes `allow google.com`;
  ## - bash plain-HTTP `curl --noproxy ''` to a real local HTTP server fails
  ##   with proxy 403 on first attempt, prompts `allow 127.0.0.1?`, and after
  ##   `:a` retries and receives the real HTTP 200 body;
  ## - `web_fetch` under `ask %` prompts pre-emptively, writes `allow 127.0.0.1`,
  ##   and delivers the fetched body into the session;
  ## - a hard-denied host (`deny blocked.example.org`) never pops an ask card.
"""
import std/[json, net, os, osproc, strutils, times, unittest]
import threecode/defaults
import tty_expect
import stub_helpers

proc np(s: string): string =
  when defined(windows):
    s.replace("./", ".\\")
  else:
    s

proc nativePolText(s: string): string =
  let base = when defined(windows):
    np(s).replace("deny /\n", "deny *:\\\n").replace("ask /\n", "ask *:\\\n")
  else:
    s
  for floor in ["deny /\n", "ask /\n", "deny *:\\\n", "ask *:\\\n"]:
    if base.startsWith(floor):
      return floor & baselinePolicyText & base[floor.len .. ^1]
  base

proc newFixture(name: string; pol: string): string =
  result = getTempDir() / "3code_tty_fixture" /
    ("sandbox_host_ask_" & name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result / "data")
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "xdg" / "3code")
  writeFile(result / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")
  writeFile(result / "run" / ".sandbox", nativePolText(pol))

proc hostAskEnv(root: string; askTimeoutMs: int; responses = ""): seq[EnvVar] =
  result = @[
    (key: "TERM", val: "xterm-256color"),
    (key: "PATH", val: getEnv("PATH")),
    (key: "HOME", val: root),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_DATA_HOME", val: root / "data"),
    (key: "test.stub_sandbox", val: "1"),
    (key: "settings.ask_timeout_ms", val: $askTimeoutMs),
  ]
  if responses.len > 0:
    result.add (key: "test.stub_responses", val: responses)

proc startSession(root: string; askTimeoutMs = 20_000;
                  responses = ""): TtySession =
  newTtySession(ensureStubBinary(), args = ["-x", "-i"], cwd = root / "run",
                env = hostAskEnv(root, askTimeoutMs, responses))

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc answerAsk(s: TtySession; ans: string) =
  s.drain(80)
  s.typeText ans
  s.send "\n"
  s.drain(30)

proc runShellCmd(s: TtySession; cmd: string) =
  s.typeText ":! " & cmd
  s.send "\n"
  s.drain(200)

proc waitForFileContains(tty: TtySession; path, needle: string;
                         timeoutMs = 15_000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if fileExists(path):
      try:
        if needle in readFile(path): return true
      except CatchableError: discard
    if tty != nil: tty.drain(20)
    sleep(30)
  false

proc waitForSessionText(tty: TtySession; root, want: string;
                        timeoutMs = 15_000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    for f in walkFiles(root / "data" / "3code" / "sessions" / "*.3log"):
      try:
        if want in readFile(f): return true
      except CatchableError: discard
    if tty != nil: tty.drain(20)
    sleep(40)
  false

proc cardStaysOff(s: TtySession; timeoutMs = 2_500): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    s.drain(20)
    if "▤ allow " in s.screenText(): return false
    sleep(20)
  true

# Minimal single-threaded HTTP server on a background thread for local e2e tests.
type
  HttpServerArg = object
    sock: Socket
    body: string
    maxReqs: int
    stop: ptr bool

  LocalHttpServer = ref object
    sock: Socket
    port: uint16
    stop: bool
    thr: Thread[HttpServerArg]

proc httpServerThread(arg: HttpServerArg) {.thread.} =
  for _ in 0 ..< arg.maxReqs:
    if arg.stop[]: break
    var client: Socket
    try:
      arg.sock.accept(client)
    except CatchableError:
      break
    if arg.stop[]:
      try: client.close() except CatchableError: discard
      break
    try:
      while true:
        let line = client.recvLine(timeout = 2000)
        if line.len == 0 or line == "\r\L": break
      let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" &
        "Content-Length: " & $arg.body.len & "\r\nConnection: close\r\n\r\n" &
        arg.body
      client.send(resp)
    except CatchableError:
      discard
    finally:
      try: client.close() except CatchableError: discard

proc startLocalHttp(body: string; maxReqs = 8): LocalHttpServer =
  let sock = newSocket()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  sock.listen()
  let port = uint16(sock.getLocalAddr()[1])
  result = LocalHttpServer(sock: sock, port: port)
  createThread(result.thr, httpServerThread,
               HttpServerArg(sock: sock, body: body, maxReqs: maxReqs,
                             stop: addr result.stop))

proc stopLocalHttp(s: LocalHttpServer) =
  s.stop = true
  try:
    let wake = newSocket()
    wake.connect("127.0.0.1", Port(s.port), timeout = 500)
    wake.close()
  except CatchableError:
    discard
  try: s.sock.close() except CatchableError: discard
  try: joinThread(s.thr) except CatchableError: discard

var bashWallWorksCache = -1

proc bashWallWorks(): bool =
  ## Probe whether sandboxed bash launches can run fenced with a wall proxy
  ## on this host (requires Landlock/Seatbelt/Windows-setup + curl).
  if bashWallWorksCache >= 0: return bashWallWorksCache == 1
  if findExe("curl").len == 0:
    bashWallWorksCache = 0
    return false
  let tmp = getTempDir() / ("host_ask_probe_" & $getCurrentProcessId())
  try: removeDir(tmp) except CatchableError: discard
  createDir(tmp)
  writeFile(tmp / ".sandbox", nativePolText("ask /\nallow ./\nallow /tmp\nask %\n"))
  when defined(windows):
    let cmd = "cmd /c exit 0"
  else:
    let cmd = "sh -c true"
  let quoted = "\"" & ensureStubBinary() & "\" sandbox --policy " &
    (tmp / ".sandbox").quoteShell & " restrict -- " & cmd
  try:
    let r = execCmdEx(quoted)
    bashWallWorksCache = if r.exitCode == 0: 1 else: 0
  except CatchableError:
    bashWallWorksCache = 0
  try: removeDir(tmp) except CatchableError: discard
  bashWallWorksCache == 1

suite "sandbox interactive host ask":
  test "web_fetch under ask % prompts pre-emptively and fetches after :a":
    var srv = startLocalHttp("hello-webfetch-host")
    defer: stopLocalHttp(srv)
    let root = newFixture("webfetch", "ask /\nallow ./\nallow /tmp\nask %\n")
    defer:
      try: removeDir(root) except CatchableError: discard
    let url = "http://127.0.0.1:" & $srv.port & "/test"
    writeFile(root / "run" / "stub_responses.json", $(%*[
      {"content": "", "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "web_fetch",
                     "arguments": $(%*{"url": url})}}]},
      {"content": "fetched"}
    ]))
    let tty = startSession(root, responses = root / "run" / "stub_responses.json")
    defer: tty.close()
    tty.expect("❯", timeoutMs = 10_000)
    tty.typeText "fetch it"
    tty.send "\n"
    tty.expect("▤ allow 127.0.0.1?", timeoutMs = 10_000)
    check "yes, entire domain" notin tty.screenText()
    tty.answerAsk ":a"
    check waitForFileContains(tty, root / "run" / ".sandbox", "allow 127.0.0.1")
    check waitForSessionText(tty, root, "hello-webfetch-host")

  test "bash subdomain ask offers entire domain and :f writes *.example.org":
    if not bashWallWorks():
      skip()
    else:
      let root = newFixture("subdomain",
        "ask /\nallow ./\nallow /tmp\nallow " & getTempDir() & "\nask %\n")
      defer:
        try: removeDir(root) except CatchableError: discard
      let tty = startSession(root)
      defer: tty.close()
      tty.expect("❯", timeoutMs = 10_000)
      tty.runShellCmd "curl -sS --max-time 2 https://foo.example.org"
      tty.expect("▤ allow foo.example.org?", timeoutMs = 15_000)
      let screen = tty.screenText()
      check ":a" in screen
      check ":f" in screen
      check "yes, entire domain" in screen
      check ":d" in screen
      tty.answerAsk ":f"
      check waitForFileContains(tty, root / "run" / ".sandbox",
                                "allow *.example.org")

  test "bash apex ask omits entire-domain, :d writes no rule, :a writes allow":
    if not bashWallWorks():
      skip()
    else:
      let root = newFixture("apex",
        "ask /\nallow ./\nallow /tmp\nallow " & getTempDir() & "\nask %\n")
      defer:
        try: removeDir(root) except CatchableError: discard
      let tty = startSession(root)
      defer: tty.close()
      tty.expect("❯", timeoutMs = 10_000)
      tty.runShellCmd "curl -sS --max-time 2 https://google.com"
      tty.expect("▤ allow google.com?", timeoutMs = 15_000)
      check "yes, entire domain" notin tty.screenText()
      tty.answerAsk ":d"
      tty.expect("denied; not retried", timeoutMs = 10_000)
      let afterDeny = readFile(root / "run" / ".sandbox")
      check "allow google.com" notin afterDeny
      check "deny google.com" notin afterDeny
      # Second attempt asks again; :a grants google.com.
      tty.runShellCmd "curl -sS --max-time 2 https://google.com"
      tty.expect("▤ allow google.com?", timeoutMs = 15_000)
      tty.answerAsk ":a"
      check waitForFileContains(tty, root / "run" / ".sandbox",
                                "allow google.com")

  test "bash curl to local HTTP server retries and connects after :a":
    if not bashWallWorks():
      skip()
    else:
      var srv = startLocalHttp("hello-host-retry")
      defer: stopLocalHttp(srv)
      let root = newFixture("retry_http",
        "ask /\nallow ./\nallow /tmp\nallow " & getTempDir() & "\nask %\n")
      defer:
        try: removeDir(root) except CatchableError: discard
      let tty = startSession(root)
      defer: tty.close()
      tty.expect("❯", timeoutMs = 10_000)
      tty.runShellCmd("curl -sS --noproxy '' --max-time 3 http://127.0.0.1:" &
                      $srv.port & "/")
      tty.expect("▤ allow 127.0.0.1?", timeoutMs = 15_000)
      tty.answerAsk ":a"
      check waitForFileContains(tty, root / "run" / ".sandbox",
                                "allow 127.0.0.1")
      tty.expect("hello-host-retry", timeoutMs = 15_000)

  test "hard-denied host does not pop an ask card":
    if not bashWallWorks():
      skip()
    else:
      let root = newFixture("hard_deny",
        "ask /\nallow ./\nallow /tmp\nallow " & getTempDir() &
        "\nask %\ndeny blocked.example.org\n")
      defer:
        try: removeDir(root) except CatchableError: discard
      let tty = startSession(root)
      defer: tty.close()
      tty.expect("❯", timeoutMs = 10_000)
      tty.runShellCmd "curl -sS --max-time 2 https://blocked.example.org"
      check cardStaysOff(tty, timeoutMs = 2_500)
