## Generates the sanitized protocol fixtures under
## `tests/testdata/fixtures/protocol/` by driving this worktree's stub binary
## (the real server code) against disposable roots: headless and interactive
## sessions plus the orchestrator, no live model calls, no fixed sleeps — every
## step waits for a condition.
##
## See docs/remote-frontend.md §21 for the fixture list, the generation
## command and the regeneration procedure.
##
## Usage, from the worktree root:
##   /tmp/gen_protocol_fixtures                 # every fixture
##   /tmp/gen_protocol_fixtures turn_rows ...   # only the named fixtures
##
## Redaction: every disposable path, token, pid, session id, incarnation, ask
## id, machine/fleet id and local fixture endpoint is replaced by an
## angle-bracket placeholder, and the generator refuses to write a fixture
## that still contains one of those literals, a long hex run, or a well-known
## path prefix. Volatile counter/timing fields (seq, watermark, gen,
## expires_ms, last_turn_elapsed_ms, elapsed, /health uptime) are NOT
## normalized — they are live values that change on regeneration.
import std/[algorithm, httpcore, json, net, options, os, osproc, sequtils, strscans,
            streams, strtabs, strutils, tables, times, uri]
when defined(posix):
  import std/posix
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  FixtureDir = "tests/testdata/fixtures/protocol"
  ClientToken = "fixture-client-token-0001"
  WrongInc = "00000000000000000000000000000000"
  UnknownIid = "deadbeefdeadbeef"

  PermissionPolicy = "deny /\nallow ./\nask ./vaulta\nask ./vaultb/b.txt\n" &
                     "deny ./locked\n"

# ---------------- sanitizer ----------------

type
  Sanitizer = ref object
    lits: seq[(string, string)]      # literal -> placeholder

  Exchange = object
    meth, path: string
    authLabel: string
    scopeLabel: string
    reqBody: string
    status: int
    body: string

  Fixture = ref object
    name, scenario: string
    notes: seq[string]
    exchanges: seq[Exchange]
    gsan: Sanitizer                  # shared literals (base, root, tokens)
    lits: Sanitizer                  # fixture-local identities
    scopes: seq[(string, string)]    # base URL -> session|orchestrator

  Ctx = ref object
    base: string
    stub: string
    gsan: Sanitizer
    fixtures: seq[Fixture]

proc addLit(s: Sanitizer; lit, ph: string) =
  if lit.len == 0: return
  for (l, _) in s.lits:
    if l == lit: return
  s.lits.add (lit, ph)

proc isDigits(s: string): bool =
  s.len > 0 and s.allCharsInSet({'0'..'9'})

proc replaceLiteral(text, lit, ph: string): string =
  ## Literal replacement. Purely numeric literals (pids) only match a whole
  ## number, so a pid cannot rewrite part of a larger field.
  let numeric = isDigits(lit)
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if i + lit.len <= text.len and text[i ..< i + lit.len] == lit and
        (not numeric or
          ((i == 0 or text[i - 1] notin {'0'..'9'}) and
           (i + lit.len == text.len or
            text[i + lit.len] notin {'0'..'9'}))):
      result.add ph
      inc i, lit.len
    else:
      result.add text[i]
      inc i

proc sweepElapsed(text: string): string =
  const Key = "elapsed="
  var i = 0
  while true:
    let p = text.find(Key, i)
    if p < 0:
      if i < text.len: result.add text[i .. ^1]
      break
    result.add text[i ..< p + Key.len]
    var j = p + Key.len
    while j < text.len and text[j] in {'0'..'9', '.'}: inc j
    if j < text.len and text[j] == 's': inc j
    result.add "<ELAPSED>"
    i = j

proc sweepTimestamps(text: string): string =
  ## Ten-digit unix timestamps (`last_activity_ts`) -> `<TS>`.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] in {'0'..'9'} and (i == 0 or text[i - 1] notin {'0'..'9'}):
      var j = i
      while j < text.len and text[j] in {'0'..'9'}: inc j
      let run = text[i ..< j]
      if run.len == 10 and run >= "1700000000":
        result.add "<TS>"
      else:
        result.add run
      i = j
    else:
      result.add text[i]
      inc i

proc sanitizeAll(fx: Fixture; text: string): string =
  result = text
  var all = fx.gsan.lits & fx.lits.lits
  # Longest literal first: an endpoint URL must win over its bare port, a
  # root path over the base directory it lives in.
  all.sort(proc(a, b: (string, string)): int = cmp(b[0].len, a[0].len))
  for (lit, ph) in all:
    result = replaceLiteral(result, lit, ph)
  result = sweepElapsed(result)
  result = sweepTimestamps(result)

proc hasLongHexRun(s: string; minRun = 16): bool =
  ## True when `s` still carries a hex run long enough to be a token (64),
  ## an incarnation (32) or an ask id (16).
  var run = 0
  for ch in s:
    if ch in {'0'..'9', 'a'..'f'}:
      inc run
      if run >= minRun: return true
    else:
      run = 0
  false

proc firstLongHex(s: string; minRun = 16): string =
  var run = 0
  var start = 0
  for i, ch in s:
    if ch in {'0'..'9', 'a'..'f'}:
      if run == 0: start = i
      inc run
    else:
      if run >= minRun:
        return s[max(0, start - 40) ..< min(s.len, start + 80)]
      run = 0
  if run >= minRun:
    return s[max(0, start - 40) ..< min(s.len, start + 80)]
  ""

proc containsHostPort(s: string): bool =
  ## ``127.0.0.1:<digit>`` left anywhere is an unsanitized Local endpoint.
  var i = 0
  while true:
    let p = s.find("127.0.0.1:", i)
    if p < 0: return false
    let d = p + "127.0.0.1:".len
    if d < s.len and s[d] in {'0'..'9'}: return true
    i = d

proc verifyFixture(ctx: Ctx; fx: Fixture; clean: string) =
  for s in [fx.gsan, fx.lits]:
    for (lit, ph) in s.lits:
      if lit.len < 5: continue
      doAssert lit notin clean,
        "leaked literal for " & ph & " in fixture " & fx.name
  doAssert not hasLongHexRun(clean),
    "unregistered long hex run in fixture " & fx.name & ": " & firstLongHex(clean)
  doAssert not containsHostPort(clean),
    "unregistered local host:port in fixture " & fx.name
  doAssert ctx.base notin clean
  for bad in ["/tmp/", "/home/", "/Users/"]:
    doAssert bad notin clean,
      "unsanitized path prefix " & bad & " in fixture " & fx.name
  let home = getEnv("HOME")
  if home.len >= 5:
    doAssert home notin clean, "user home leaked in fixture " & fx.name

# ---------------- fixture plumbing ----------------

proc newFixture(ctx: Ctx; name, scenario: string;
                notes: seq[string] = @[]): Fixture =
  new(result)
  result.name = name
  result.scenario = scenario
  result.notes = notes
  result.gsan = ctx.gsan
  result.lits = Sanitizer()

proc addLit(fx: Fixture; lit, ph: string) = fx.lits.addLit(lit, ph)

proc regIid(fx: Fixture; iid, ph: string) =
  ## Register a 16-hex interaction identity under a readable placeholder.
  if iid.len != 16: return
  fx.addLit(iid, ph)

proc noteScope(fx: Fixture; url, label: string) =
  for (u, _) in fx.scopes:
    if u == url: return
  fx.scopes.add (url, label)

proc scopeLabel(fx: Fixture; url: string): string =
  for (u, l) in fx.scopes:
    if u == url: return l
  "?"

proc credentialLabel(fx: Fixture; token: string): string =
  ## Which credential class a recorded request carried: the placeholder the
  ## token was registered under, `none` for no token, `invalid` otherwise.
  if token.len == 0: return "none"
  for s in [fx.lits, fx.gsan]:
    for (lit, ph) in s.lits:
      if lit == token: return ph
  "invalid"

proc call(fx: Fixture; url, token, meth, path: string;
          body = ""; timeoutMs = 8000): RpcResponse {.discardable.} =
  result = rpcRequest(url, token, meth, path, body = body,
                      timeoutMs = timeoutMs)
  doAssert result.ok,
    "transport failure " & meth & " " & path & ": " & result.err
  fx.exchanges.add Exchange(meth: meth, path: path,
                            authLabel: credentialLabel(fx, token),
                            scopeLabel: scopeLabel(fx, url),
                            reqBody: body,
                            status: result.code, body: result.body)

proc probe(url, token, meth, path: string;
           body = ""; timeoutMs = 8000): RpcResponse {.discardable.} =
  rpcRequest(url, token, meth, path, body = body, timeoutMs = timeoutMs)

proc waitUntil(what: string; timeoutMs = 25000;
               cond: proc(): bool {.closure.}) =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while true:
    if cond(): return
    if epochTime() > deadline:
      doAssert false, "timed out waiting for " & what
    sleep 30

proc writeFixture(ctx: Ctx; fx: Fixture) =
  var raw = "# protocol-fixture: " & fx.name & "\n"
  raw.add "# contract: docs/remote-frontend.md (contract 2, ext=2)\n"
  raw.add "# generator: tests/tools/gen_protocol_fixtures.nim\n"
  raw.add "# regenerate: docs/remote-frontend.md section 21\n"
  raw.add "# scenario: " & fx.scenario & "\n"
  for n in fx.notes:
    raw.add "# note: " & n & "\n"
  for ex in fx.exchanges:
    raw.add "### " & ex.meth & " " & ex.path & "\n"
    if ex.scopeLabel.len > 0:
      raw.add "--- scope " & ex.scopeLabel & "\n"
    if ex.authLabel.len > 0:
      raw.add "--- auth " & ex.authLabel & "\n"
    if ex.reqBody.len > 0:
      raw.add "--- request\n"
      raw.add ex.reqBody
      if not ex.reqBody.endsWith("\n"): raw.add "\n"
    raw.add "--- status " & $ex.status & "\n"
    var bodyText = ex.body
    if bodyText.endsWith("\n"): bodyText.setLen(bodyText.len - 1)
    if bodyText.len > 0:
      for line in bodyText.splitLines():
        doAssert not line.startsWith("### ") and not line.startsWith("--- "),
          "body line collides with the transcript framing: " & line
        raw.add line & "\n"
    raw.add "--- end\n"
  let clean = sanitizeAll(fx, raw)
  verifyFixture(ctx, fx, clean)
  let outDir = getCurrentDir() / FixtureDir
  createDir(outDir)
  writeFile(outDir / (fx.name & ".txt"), clean)
  echo "wrote " & FixtureDir & "/" & fx.name & ".txt (" &
       $clean.len & " bytes, " & $fx.exchanges.len & " exchanges)"
  ctx.fixtures.add fx

# ---------------- disposable roots and children ----------------

proc newRoot(ctx: Ctx; name: string): string =
  result = ctx.base / name
  if dirExists(result): removeDir(result)
  for sub in ["run", "proj", "tmp", "xdg/3code"]:
    createDir(result / sub)
  ctx.gsan.addLit(ctx.base, "<BASE>")
  ctx.gsan.addLit(result, "<ROOT>")
  # A `?dir=` query carries the path URL-encoded.
  ctx.gsan.addLit(encodeUrl(ctx.base, usePlus = false), "<BASE>")
  ctx.gsan.addLit(encodeUrl(result, usePlus = false), "<ROOT>")

proc writeConfig(root, text: string) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", text)

proc stubProviderConfig(responses: string; clientToken = "";
                        extraSettings = ""; extraTest = "";
                        models = "stub-model"): string =
  result = "[settings]\ncurrent = \"stub.stub-model\"\n" & extraSettings &
           "\n[provider]\nname = \"stub\"\nurl = \"stub://provider\"\n" &
           "key = \"stub\"\nfamily = \"glm\"\nmodels = \"" & models & "\"\n\n"
  if clientToken.len > 0:
    result.add "[orchestrator]\nclient-token = \"" & clientToken & "\"\n\n"
  result.add "[test]\nstub_responses = \"" & responses & "\"\n"
  if extraTest.len > 0: result.add extraTest

proc plainReply(text: string): JsonNode =
  %*{"role": "assistant", "content": text,
     "usage": {"promptTokens": 2, "completionTokens": 1, "totalTokens": 3,
               "cachedTokens": 0}}

proc writeResponses(root: string; nodes: seq[JsonNode]): string =
  result = root / "run" / "stub_responses.json"
  var arr = newJArray()
  for n in nodes: arr.add n
  writeFile(result, $arr)

proc envTable(root: string): StringTableRef =
  result = newStringTable()
  result["XDG_DATA_HOME"] = root / "xdg"
  result["XDG_CONFIG_HOME"] = root / "xdg"
  result["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  result["TMPDIR"] = root / "tmp"
  result["HOME"] = root
  result["PATH"] = getEnv("PATH")

proc ttyEnv(root: string): seq[EnvVar] =
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "PATH", val: getEnv("PATH")),
  ]

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 400:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

type
  Headless = object
    child: Process
    url, token, sid, inc: string
    pid: int
    root: string

  Orch = object
    child: Process
    url, token, dir: string
    pid: int
    root: string

  TtySess = object
    tty: TtySession
    url, token, sid, inc: string
    pid: int
    root: string

proc startHeadless(ctx: Ctx; fx: Fixture; root: string; cwd = "run";
                   extraArgs: seq[string] = @[]; sidPh = "<SID>";
                   incPh = "<INC>"; tokenPh = "<SESSION_TOKEN>"): Headless =
  let env = envTable(root)
  result.root = root
  result.child = startProcess(ctx.stub, workingDir = root / cwd,
                              args = @["--rpc=0"] & extraArgs, env = env,
                              options = {})
  result.pid = result.child.processID
  var port = 0
  for _ in 0 ..< 60:
    let line = result.child.outputStream.readLine()
    if line.len == 0: break
    if line.scanf("3code rpc listening on 127.0.0.1:$i", port): break
  doAssert port > 0, "headless session did not start"
  result.url = "http://127.0.0.1:" & $port
  let reg = waitReg(root, result.pid)
  doAssert reg.isSome, "session registry did not appear"
  result.token = reg.get.token
  result.sid = reg.get.sessionId
  let idr = rpcRequest(result.url, result.token, "GET", "/id?ext=2")
  doAssert idr.ok and idr.code == 200,
    "session /id?ext=2 failed: " & idr.body
  let cells = idr.body.strip.split('\t')
  doAssert cells.len >= 13 and cells[10].len == 32
  result.inc = cells[10]
  fx.noteScope(result.url, "session")
  fx.addLit(result.url, "<SESSION_URL>")
  fx.addLit(result.token, tokenPh)
  fx.addLit($result.pid, "<PID>")
  fx.addLit(result.sid, sidPh)
  fx.addLit(result.inc, incPh)

proc stopProcess(p: var Process) =
  if p == nil: return
  try: p.terminate()
  except CatchableError: discard
  try: discard p.waitForExit(timeout = 4000)
  except CatchableError: discard
  try:
    if p.running:
      p.kill()
      discard p.waitForExit(timeout = 2000)
  except CatchableError: discard
  try: p.close()
  except CatchableError: discard
  p = nil

proc stopHeadless(h: var Headless) =
  stopProcess(h.child)

proc startTty(ctx: Ctx; fx: Fixture; root: string; args: seq[string];
              dotted: seq[tuple[key, val: string]] = @[];
              sidPh = "<SID>"; incPh = "<INC>"): TtySess =
  ## `dotted` entries (`test.stub_responses`, `test.stub_sandbox`,
  ## `settings.ask_timeout_ms`) travel as dotted env keys: the tty harness
  ## merges them into the child config, and rewrites the `[test]` section
  ## while doing so -- keys baked into the file's `[test]` section would be
  ## dropped.
  result.root = root
  var env = ttyEnv(root)
  for (k, v) in dotted:
    env.add (key: k, val: v)
  result.tty = newTtySession(ctx.stub, args = args, cwd = root / "run",
                             env = env, keepHistory = false)
  doAssert result.tty.expect("\u276f", timeoutMs = 12_000),
    "interactive session did not reach its prompt"
  result.pid = result.tty.pid.int
  let reg = waitReg(root, result.pid)
  doAssert reg.isSome, "tty session registry did not appear"
  result.url = "http://127.0.0.1:" & $reg.get.port
  result.token = reg.get.token
  result.sid = reg.get.sessionId
  let idr = rpcRequest(result.url, result.token, "GET", "/id?ext=2")
  doAssert idr.ok and idr.code == 200, "tty /id?ext=2 failed: " & idr.body
  let cells = idr.body.strip.split('\t')
  doAssert cells.len >= 13 and cells[10].len == 32
  result.inc = cells[10]
  fx.noteScope(result.url, "session")
  fx.addLit(result.url, "<SESSION_URL>")
  fx.addLit(result.token, "<SESSION_TOKEN>")
  fx.addLit($result.pid, "<PID>")
  fx.addLit(result.sid, sidPh)
  fx.addLit(result.inc, incPh)

proc stopTty(t: var TtySess) =
  try: t.tty.close()
  except CatchableError: discard

proc startOrch(ctx: Ctx; fx: Fixture; root: string; name: string;
               cwd = "proj"): Orch =
  let env = envTable(root)
  result.root = root
  result.dir = root / "xdg" / "3code" / "orchestrator"
  result.child = startProcess(ctx.stub, workingDir = root / cwd,
                              args = @["o", "start", "--bind", "127.0.0.1:0",
                                       "--name", name],
                              env = env, options = {poStdErrToStdOut})
  result.pid = result.child.processID
  var port = 0
  for _ in 0 ..< 80:
    let line = result.child.outputStream.readLine()
    if line.len == 0: break
    if line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port):
      break
  doAssert port > 0, "orchestrator did not start"
  result.url = "http://127.0.0.1:" & $port
  let lf = result.dir / "local"
  for _ in 0 ..< 400:
    if fileExists(lf):
      let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
      if cells.len >= 2 and cells[1].len > 0:
        result.token = unescTsv(cells[1])
        break
    sleep 25
  doAssert result.token.len > 0, "orchestrator local token missing"
  fx.noteScope(result.url, "orchestrator")
  fx.addLit(result.url, "<ORCH_URL>")
  fx.addLit(result.token, "<ORCH_TOKEN>")
  fx.addLit($result.pid, "<ORCH_PID>")
  let capr = rpcRequest(result.url, result.token, "GET",
                        "/capabilities?ext=2", timeoutMs = 4000)
  if capr.ok and capr.code == 200:
    for line in capr.body.splitLines():
      if line.startsWith("incarnation\t"):
        fx.addLit(line["incarnation\t".len .. ^1].strip, "<ORCH_INC>")
  # Fleet identity lives in the daemon's dataDir; register it so `/health`,
  # `/peers` and feed rows carry placeholders.
  let fk = result.dir / "fleet.key"
  for _ in 0 ..< 200:
    if fileExists(fk): break
    sleep 20
  if fileExists(fk):
    for line in readFile(fk).splitLines():
      let eq = line.find('=')
      if eq <= 0: continue
      let k = line[0 ..< eq].strip
      let v = line[eq + 1 .. ^1].strip
      case k
      of "fleet_id": fx.addLit(v, "<FLEET_ID>")
      of "fleet_key": fx.addLit(v, "<FLEET_KEY>")
      of "machine_id": fx.addLit(v, "<MACHINE_ID>")
      of "endpoint": fx.addLit(v, "<ORCH_URL>")
      else: discard

proc stopOrch(o: var Orch) =
  stopProcess(o.child)

proc killLocalSessions(root: string) =
  let dir = root / "xdg" / "3code" / "rpc"
  if not dirExists(dir): return
  for f in walkFiles(dir / "*"):
    try:
      let parsed = parseRegistryLine(readFile(f), f)
      if parsed.isSome:
        let pid = parsed.get.pid
        when defined(posix):
          if posix.kill(Pid(pid), SIGTERM) == 0:
            for _ in 0 ..< 30:
              if posix.kill(Pid(pid), 0) != 0: break
              sleep 40
            if posix.kill(Pid(pid), 0) == 0:
              discard posix.kill(Pid(pid), SIGKILL)
    except CatchableError: discard
    try: removeFile(f)
    except CatchableError: discard

proc pidAlive(pid: int): bool =
  when defined(posix): posix.kill(Pid(pid), 0) == 0
  else: true

# ---------------- session probes (never recorded) ----------------

proc snapBody(url, token: string): string =
  let r = rpcRequest(url, token, "GET", "/snapshot", timeoutMs = 4000)
  if r.ok and r.code == 200: r.body else: ""

proc summaryBody(url, token: string): string =
  let r = rpcRequest(url, token, "GET", "/session/summary", timeoutMs = 4000)
  if r.ok and r.code == 200: r.body else: ""

proc hasPendingRecord(snapshotBody: string): bool =
  ## True while the snapshot still carries an outstanding `interaction`
  ## descriptor record (the row family is `row<TAB>..<TAB>interaction`).
  for line in snapshotBody.splitLines():
    if line.startsWith("interaction\t"): return true
  false

proc isIdle(url, token: string): bool =
  let r = rpcGetId(url, token)
  r.isSome and not r.get.busy and r.get.state == "idle"

proc waitIdle(url, token, what: string; timeoutMs = 25000) =
  waitUntil(what, timeoutMs, proc(): bool = isIdle(url, token))

proc sessionInteractions(url, token: string): seq[seq[string]] =
  let r = rpcRequest(url, token, "GET", "/interactions?ext=2",
                     timeoutMs = 4000)
  if not (r.ok and r.code == 200): return
  for line in r.body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc waitInteraction(url, token: string; notIid = ""): seq[string] =
  var found: seq[string]
  waitUntil("interaction descriptor", 20000, proc(): bool =
    for c in sessionInteractions(url, token):
      if c.len >= 21 and c[1] != notIid:
        found = c
        return true
    false)
  found

proc waitNoInteraction(url, token, what: string) =
  waitUntil(what, 20000, proc(): bool =
    sessionInteractions(url, token).len == 0)

proc interactionsBody(fx: Fixture; url, token: string): RpcResponse {.discardable.} =
  ## Record `GET /interactions?ext=2` (descriptor lines, one per interaction).
  fx.call(url, token, "GET", "/interactions?ext=2")

# ---------------- local failing provider (choice fixture) ----------------

type
  FailSrvArg = object
    sock: Socket
    maxReqs: int
    stop: ptr bool

  FailSrv = ref object
    sock: Socket
    port: uint16
    stop: bool
    thr: Thread[FailSrvArg]

proc failSrvThread(arg: FailSrvArg) {.thread.} =
  for _ in 0 ..< arg.maxReqs:
    if arg.stop[]: break
    var client: Socket
    try: arg.sock.accept(client)
    except CatchableError: break
    if arg.stop[]:
      try: client.close() except CatchableError: discard
      break
    try:
      while true:
        let line = client.recvLine(timeout = 2000)
        if line.len == 0 or line == "\r\L": break
      let resp = "HTTP/1.1 500 Internal Server Error\r\n" &
        "Content-Type: text/plain\r\nContent-Length: 0\r\n" &
        "Connection: close\r\n\r\n"
      client.send(resp)
    except CatchableError: discard
    finally:
      try: client.close() except CatchableError: discard

proc startFailSrv(maxReqs = 16): FailSrv =
  let sock = newSocket()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  sock.listen()
  let port = uint16(sock.getLocalAddr()[1])
  result = FailSrv(sock: sock, port: port)
  createThread(result.thr, failSrvThread,
               FailSrvArg(sock: sock, maxReqs: maxReqs, stop: addr result.stop))

proc stopFailSrv(s: FailSrv) =
  s.stop = true
  try:
    let wake = newSocket()
    wake.connect("127.0.0.1", Port(s.port), timeout = 500)
    wake.close()
  except CatchableError: discard
  try: s.sock.close()
  except CatchableError: discard
  try: joinThread(s.thr)
  except CatchableError: discard

# ================ scenarios ================

proc scenarioDiscovery(ctx: Ctx) =
  ## Discovery: an independently started headless session is found by the
  ## orchestrator through the local RPC registry; both scopes report their
  ## capabilities, identity, summary, snapshot and session rows.
  let root = ctx.newRoot("discovery")
  let responses = writeResponses(root, @[plainReply("fixture reply")])
  writeConfig(root, stubProviderConfig(responses, clientToken = ClientToken,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("discovery",
    "Orchestrator discovery of a live headless session: capability documents, " &
    "health, the extended session row, the attention document, fleet rows and " &
    "the session routes read both directly and through the orchestrator proxy.",
    @["contract 2 rows: /sessions?ext=2 has 18 columns, /id?ext=2 has 13.",
      "volatile: /health uptime, last_activity_seq/ts, " &
      "last_turn_elapsed_ms, seq/watermark and ask gen are live values."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  var orch = startOrch(ctx, fx, root, "fixture-orch")
  defer: stopOrch(orch)
  # The orchestrator discovers the session at startup (reconcileOnce).
  waitUntil("session row on the orchestrator", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    if not (r.ok and r.code == 200): return false
    for line in r.body.splitLines():
      if line.len > 0 and line.split('\t').len == 18 and
          line.split('\t')[5] == "idle":
        return true
    false)
  fx.call(orch.url, orch.token, "GET", "/capabilities?ext=2")
  fx.call(orch.url, orch.token, "GET", "/health")
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  fx.call(orch.url, orch.token, "GET", "/sessions")
  fx.call(orch.url, orch.token, "GET", "/attention?ext=2")
  fx.call(orch.url, orch.token, "GET", "/peers")
  fx.call(orch.url, orch.token, "GET", "/revoked")
  fx.call(orch.url, orch.token, "GET",
          "/sessions/" & hs.sid & "/capabilities")
  fx.call(orch.url, orch.token, "GET", "/sessions/" & hs.sid & "/id?ext=2")
  fx.call(orch.url, orch.token, "GET",
          "/sessions/" & hs.sid & "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/capabilities")
  fx.call(hs.url, hs.token, "GET", "/id?ext=2")
  fx.call(hs.url, hs.token, "GET", "/id")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  writeFixture(ctx, fx)
  stopOrch(orch)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioCreation(ctx: Ctx) =
  ## Creation: `POST /sessions/new` without a `dir` uses the orchestrator's
  ## own working directory; a second creation names a directory explicitly.
  let root = ctx.newRoot("creation")
  createDir(root / "proj2")
  let responses = writeResponses(root, @[plainReply("created session reply")])
  writeConfig(root, stubProviderConfig(responses, clientToken = ClientToken,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("creation",
    "Session creation through the orchestrator: no-dir uses the orchestrator " &
    "default working directory, an explicit dir is honoured, and the live " &
    "rows/identity of both created sessions are visible.",
    @["no-dir creation resolves to the orchestrator cwd (<ROOT>/proj)."])
  var orch = startOrch(ctx, fx, root, "fixture-orch")
  defer: stopOrch(orch)
  let created = fx.call(orch.url, orch.token, "POST", "/sessions/new")
  doAssert created.code == 200, "creation failed: " & created.body
  let sid1 = created.body.strip
  doAssert sid1.len > 0
  fx.addLit(sid1, "<SID>")
  var row1: seq[string]
  waitUntil("first session row", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    if not (r.ok and r.code == 200): return false
    for line in r.body.splitLines():
      let c = line.split('\t')
      if c.len == 18 and unescTsv(c[1]) == sid1 and c[5] == "idle":
        row1 = c
        return true
    false)
  fx.addLit($parseInt(row1[2]), "<PID>")
  fx.addLit(unescTsv(row1[9]), "<INC>")
  # One prompt so the row carries first_prompt, activity and turn state.
  let p = fx.call(orch.url, orch.token, "POST",
    "/sessions/" & sid1 & "/prompt?ext=2&op=fixture-create-1",
    body = "creation fixture prompt", timeoutMs = 15000)
  doAssert p.code == 200
  waitUntil("created session turn", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET",
                  "/sessions/" & sid1 & "/snapshot", timeoutMs = 4000)
    r.ok and r.code == 200 and "state\tidle" in r.body and
      "creation fixture prompt" in r.body and "\tassistant\tfinal\t" in r.body)
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  fx.call(orch.url, orch.token, "GET", "/sessions?all=1")
  fx.call(orch.url, orch.token, "GET", "/sessions/" & sid1 & "/id?ext=2")
  fx.call(orch.url, orch.token, "GET", "/sessions/" & sid1 & "/snapshot")
  # A second session with an explicit directory.
  let created2 = fx.call(orch.url, orch.token, "POST",
    "/sessions/new?dir=" & encodeUrl(root / "proj2", usePlus = false),
    timeoutMs = 15000)
  doAssert created2.code == 200
  let sid2 = created2.body.strip
  doAssert sid2.len > 0 and sid2 != sid1
  fx.addLit(sid2, "<SID_2>")
  waitUntil("second session row", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    if not (r.ok and r.code == 200): return false
    var found = false
    for line in r.body.splitLines():
      let c = line.split('\t')
      if c.len == 18 and unescTsv(c[1]) == sid2 and c[5] == "idle":
        fx.addLit($parseInt(c[2]), "<PID_2>")
        fx.addLit(unescTsv(c[9]), "<INC_2>")
        found = true
    found)
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  writeFixture(ctx, fx)
  stopOrch(orch)
  killLocalSessions(root)
  removeDir(root)

proc scenarioSnapshotStreaming(ctx: Ctx) =
  ## Snapshot consistency across the streaming boundary: an idle snapshot, a
  ## mid-stream snapshot holding an open partial assistant row, the final
  ## snapshot and the full event ring that reconstructs both.
  let root = ctx.newRoot("snapshot_streaming")
  let chunks = @["Stream part one. ", "part two. ", "part three. ",
                 "part four. ", "part five."]
  let fullText = chunks.join("")
  let turn = %*{"role": "assistant", "content": fullText,
    "contentChunks": chunks, "contentChunkDelayMs": 250,
    "usage": {"promptTokens": 4, "completionTokens": 12, "totalTokens": 16,
              "cachedTokens": 0}}
  let responses = writeResponses(root, @[turn])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("snapshot_streaming",
    "Snapshot at three boundaries: idle before any turn, mid-stream while an " &
    "assistant row is open with partial text, and idle after the turn; plus " &
    "the full event ring and legacy scrollback.",
    @["volatile: seq/watermark and elapsed are live values.",
      "the snapshot row record is 22 columns; streamed text is in col 6."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  let ack = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-stream-1",
                    body = "stream a reply")
  doAssert ack.code == 200
  var midBody = ""
  waitUntil("mid-stream snapshot with an open assistant row", 15000,
    proc(): bool =
      let b = snapBody(hs.url, hs.token)
      if b.contains("\tassistant\topen\t") and "state\trunning" in b:
        midBody = b
        return true
      false)
  doAssert midBody.len > 0
  fx.exchanges.add Exchange(meth: "GET", path: "/snapshot",
                            authLabel: credentialLabel(fx, hs.token),
                            scopeLabel: scopeLabel(fx, hs.url),
                            status: 200, body: midBody)
  waitUntil("streaming turn end", 25000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("state\tidle") and fullText in b)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/events?seq=1")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/scrollback")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioTurnRows(ctx: Ctx) =
  ## Every semantic event family of one turn: a multiline/tabbed prompt, a
  ## streamed reasoning trace, a paired tool call/result, streamed assistant
  ## text, usage, end, session_state, input_accepted and the dedup replay.
  let root = ctx.newRoot("turn_rows")
  let toolTurn = %*{"role": "assistant", "content": "",
    "reasoningChunks": ["Check data.txt first.", " Then answer."],
    "tool_calls": [{"id": "call_1", "type": "function",
      "function": {"name": "read",
                   "arguments": $(%*{"path": "data.txt"})}}],
    "usage": {"promptTokens": 10, "completionTokens": 3, "totalTokens": 13,
              "cachedTokens": 0}}
  let finalTurn = %*{"role": "assistant",
    "content": "The file says alpha and beta.",
    "contentChunks": ["The file says ", "alpha and beta."],
    "usage": {"promptTokens": 12, "completionTokens": 5, "totalTokens": 17,
              "cachedTokens": 0}}
  let responses = writeResponses(root, @[toolTurn, finalTurn])
  writeFile(root / "run" / "data.txt", "alpha\nbeta\n")
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("turn_rows",
    "One headless turn with every semantic event family: user prompt with a " &
    "newline and a tab, accumulated reasoning, paired tool_call/tool_result " &
    "rows, streamed assistant deltas, usage, end and session_state.",
    @["the wire escapes tabs as \\t and newlines as \\n in row/snapshot " &
      "text cells (see docs/remote-frontend.md section 14).",
      "row families here: user, reasoning, tool_call, tool_result, assistant.",
      "volatile: seq/watermark, call ids are t1, row ids r1..r5."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  let promptText = "list data.txt\nsecond\tline"
  let ack = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-turn-1", body = promptText)
  doAssert ack.code == 200
  # Same op again: the dedup replay, with no second turn.
  let dup = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-turn-1", body = promptText)
  doAssert dup.code == 200 and dup.body.startsWith("duplicate")
  waitUntil("semantic turn end", 25000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("state\tidle") and
      "The file says alpha and beta." in b and
      "\ttool_result\tfinal\t" in b)
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/events?seq=1")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/scrollback")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioTurnError(ctx: Ctx) =
  ## The error family: a provider-side crash produces an `error` event, an
  ## `error` row (code=internal), `end error`, and the session keeps working
  ## for the next turn.
  let root = ctx.newRoot("turn_error")
  let responses = writeResponses(root, @[
    %*{"crash": "unexpected fixture crash"},
    plainReply("recovered after error")])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("turn_error",
    "A failed turn: error event, error row with code=internal, end error, " &
    "session_state back to idle, then a successful turn on the same session.",
    @["row family `error` carries code=internal.",
      "the second reader uses after=<seq> on the session event ring."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  let ack = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-error-1",
                    body = "crash the turn")
  doAssert ack.code == 200
  waitUntil("failed turn published", 20000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("\terror\tfinal\t") and b.contains("state\tidle"))
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  # Recovery: the next turn runs on the same incarnation with a new cursor.
  let latest = probe(hs.url, hs.token, "GET", "/events?seq=1")
  var resumeSeq = 0'i64
  doAssert latest.ok and latest.code == 200
  resumeSeq = parseBiggestInt(latest.body.strip)
  let ack2 = fx.call(hs.url, hs.token, "POST",
                     "/prompt?ext=2&op=fixture-error-2",
                     body = "after the error")
  doAssert ack2.code == 200
  waitUntil("recovered turn end", 20000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("recovered after error") and b.contains("state\tidle"))
  fx.call(hs.url, hs.token, "GET",
          "/events?ext=2&after=" & $resumeSeq & "&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioCommandOutput(ctx: Ctx) =
  ## Every informational command family executed headless through the shared
  ## dispatcher, the dedup replay, the non-zero `ok` rows and the explicit
  ## rejection errors (unknown, terminal-only, controller, shell, build-gated).
  let root = ctx.newRoot("command_output")
  let responses = writeResponses(root, @[plainReply("unused reply")])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n",
                                       models = "stub-model stub-alt"))
  var fx = ctx.newFixture("command_output",
    "Headless colon commands through the shared dispatcher: informational, " &
    "model-list and sandbox families publish command_output rows; a duplicate " &
    "op replays; unknown/terminal-only/controller/shell/build-gated forms are " &
    "explicit errors and never reach the model.",
    @["commands never enter the model prompt: the scrollback holds only the " &
      "sandbox rule note the dispatcher itself writes.",
      "row family `command_output` carries command and ok."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)

  proc runCmd(fx: Fixture; hs: Headless; cmd, op: string): RpcResponse =
    result = fx.call(hs.url, hs.token, "POST", "/prompt?ext=2&op=" & op,
                     body = cmd)
    waitUntil("command row for " & cmd, 20000, proc(): bool =
      let b = snapBody(hs.url, hs.token)
      b.contains("command_output\tstate=final") or
        b.contains("\tcommand_output\tfinal\t"))

  discard runCmd(fx, hs, ":help", "fixture-cmd-help")
  # Replay of the same op: duplicate, no second row or event.
  let dup = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-cmd-help", body = ":help")
  doAssert dup.body.startsWith("duplicate")
  discard runCmd(fx, hs, ":tokens", "fixture-cmd-tokens")
  discard runCmd(fx, hs, ":version", "fixture-cmd-version")
  discard runCmd(fx, hs, ":model list", "fixture-cmd-modellist")
  discard runCmd(fx, hs, ":sandbox show", "fixture-cmd-sandboxshow")
  discard runCmd(fx, hs, ":sandbox allow ./vault", "fixture-cmd-sandboxallow")
  # Dispatcher bodies with ok=0 still publish a row.
  discard runCmd(fx, hs, ":a", "fixture-cmd-bare-answer")
  discard runCmd(fx, hs, ":sandbox bogus", "fixture-cmd-sandboxbogus")
  # Pre-dispatch rejections.
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-status", body = ":status").code == 400
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-quit", body = ":quit").code == 501
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-detach", body = ":detach").code == 501
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-sandboxedit",
    body = ":sandbox edit").code == 501
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-shell", body = ":!echo hi").code == 501
  doAssert fx.call(hs.url, hs.token, "POST",
    "/prompt?ext=2&op=fixture-cmd-computer", body = ":computer").code == 501
  # Legacy v1 command submission keeps its ack-only shape.
  let v1 = fx.call(hs.url, hs.token, "POST", "/prompt", body = ":tokens")
  doAssert v1.code == 200 and v1.body.strip == "started"
  waitUntil("command rows settled", 20000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains(":tokens") and b.contains("state\tidle"))
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/scrollback")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioInteractionText(ctx: Ctx) =
  ## Text interaction: a validated field, an invalid answer that republishes
  ## the descriptor with last_error, a valid retry on the same identity, and
  ## an empty answer that takes the descriptor default.
  let root = ctx.newRoot("interaction_text")
  let responses = writeResponses(root, @[])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("interaction_text",
    "A text command interaction (`:provider update stub`): descriptor with a " &
    "default and a regex validator, validation failure keeping the same iid " &
    "and republishing last_error, a valid retry, then an empty answer taking " &
    "the default.",
    @["the `interaction` event and the snapshot `interaction` record are the " &
      "same 20 cells (+ option pairs); the row family is `interaction`.",
      "no secret default appears in any descriptor."])
  var hs = startHeadless(ctx, fx, root, extraArgs = @["--experimental"])
  defer: stopHeadless(hs)
  let cmd = ":provider update stub"
  let p1 = fx.call(hs.url, hs.token, "POST",
                   "/prompt?ext=2&op=fixture-text-1", body = cmd)
  doAssert p1.code == 200
  let d1 = waitInteraction(hs.url, hs.token)
  fx.regIid(d1[1], "<IID_TEXT_1>")
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.interactionsBody(hs.url, hs.token)
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  # Invalid answer: 400 validation_failed, same identity stays outstanding.
  let bad = fx.call(hs.url, hs.token, "POST",
                    "/interactions/" & d1[1] & "?ext=2", body = "bogus")
  doAssert bad.code == 400
  waitUntil("descriptor republished with last_error", 10000, proc(): bool =
    for c in sessionInteractions(hs.url, hs.token):
      if c.len >= 21 and c[1] == d1[1] and c[20] == "validation_failed":
        return true
    false)
  fx.interactionsBody(hs.url, hs.token)
  # Valid retry resolves the interaction once.
  let good = fx.call(hs.url, hs.token, "POST",
                     "/interactions/" & d1[1] & "?ext=2",
                     body = "stub-model")
  doAssert good.code == 200
  waitNoInteraction(hs.url, hs.token, "first interaction resolved")
  waitIdle(hs.url, hs.token, "text command finished")
  # Second command: empty answer takes the descriptor default.
  let p2 = fx.call(hs.url, hs.token, "POST",
                   "/prompt?ext=2&op=fixture-text-2", body = cmd)
  doAssert p2.code == 200
  let d2 = waitInteraction(hs.url, hs.token, notIid = d1[1])
  fx.regIid(d2[1], "<IID_TEXT_2>")
  fx.interactionsBody(hs.url, hs.token)
  let byDefault = fx.call(hs.url, hs.token, "POST",
                          "/interactions/" & d2[1] & "?ext=2", body = "")
  doAssert byDefault.code == 200
  waitNoInteraction(hs.url, hs.token, "second interaction resolved")
  waitIdle(hs.url, hs.token, "second text command finished")
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/interactions?ext=2")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/scrollback")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioInteractionConfirm(ctx: Ctx) =
  ## Confirm interaction: a text field answered by default, a confirm that
  ## rejects an invalid answer and then takes `no`, and a second text field.
  let root = ctx.newRoot("interaction_confirm")
  let responses = writeResponses(root, @[])
  writeConfig(root, """[settings]
current = "openai.gpt-5.4"
sandbox = off

[provider]
name = "openai"
url = "https://api.openai.com/v1"
key = ""
auth = "oauth"
family = "gpt"
models = "gpt-5.4"

[test]
stub_responses = """ & "\"" & responses & "\"\n")
  var fx = ctx.newFixture("interaction_confirm",
    "A confirm command interaction (`:provider edit openai`): name text " &
    "field answered with its default, a confirm with yes/no labels and a " &
    "validation retry, then the models text field.",
    @["the confirm descriptor carries yes_label/no_label; the default is `no`."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  let p = fx.call(hs.url, hs.token, "POST",
                  "/prompt?ext=2&op=fixture-confirm-1",
                  body = ":provider edit openai")
  doAssert p.code == 200
  let dName = waitInteraction(hs.url, hs.token)
  fx.regIid(dName[1], "<IID_NAME>")
  fx.interactionsBody(hs.url, hs.token)
  let nameOk = fx.call(hs.url, hs.token, "POST",
                       "/interactions/" & dName[1] & "?ext=2", body = "")
  doAssert nameOk.code == 200
  let dConf = waitInteraction(hs.url, hs.token, notIid = dName[1])
  fx.regIid(dConf[1], "<IID_CONFIRM>")
  doAssert dConf[2] == "confirm"
  # Snapshot and listing mid-interaction: recovery material for a reconnect.
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.interactionsBody(hs.url, hs.token)
  let badConf = fx.call(hs.url, hs.token, "POST",
                        "/interactions/" & dConf[1] & "?ext=2",
                        body = "maybe")
  doAssert badConf.code == 400
  waitUntil("confirm republished with last_error", 10000, proc(): bool =
    for c in sessionInteractions(hs.url, hs.token):
      if c.len >= 21 and c[1] == dConf[1] and c[20] == "validation_failed":
        return true
    false)
  fx.interactionsBody(hs.url, hs.token)
  let confOk = fx.call(hs.url, hs.token, "POST",
                       "/interactions/" & dConf[1] & "?ext=2", body = "no")
  doAssert confOk.code == 200
  let dModels = waitInteraction(hs.url, hs.token, notIid = dConf[1])
  fx.regIid(dModels[1], "<IID_MODELS>")
  fx.interactionsBody(hs.url, hs.token)
  let modelsOk = fx.call(hs.url, hs.token, "POST",
                         "/interactions/" & dModels[1] & "?ext=2", body = "")
  doAssert modelsOk.code == 200
  waitNoInteraction(hs.url, hs.token, "confirm flow resolved")
  waitIdle(hs.url, hs.token, "confirm command finished")
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/interactions?ext=2")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioInteractionChoice(ctx: Ctx) =
  ## Choice interaction: a provider add against an endpoint that answers 500
  ## reaches a retry/rekey/cancel choice; out-of-range, unknown identity and
  ## explicit cancellation.
  var srv = startFailSrv()
  defer: stopFailSrv(srv)
  let root = ctx.newRoot("interaction_choice")
  let responses = writeResponses(root, @[])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("interaction_choice",
    "A choice command interaction (`:provider add <url>` against a failing " &
    "endpoint): three text fields, then the retry/rekey/cancel choice with " &
    "option pairs, an out-of-range answer, an unknown identity and explicit " &
    "cancellation.",
    @["choice descriptors carry opt_id/opt_label pairs after the 20 cells.",
      "the failing provider endpoint is <PROVIDER_URL> (a local server)."])
  let srvUrl = "http://127.0.0.1:" & $srv.port
  fx.addLit(srvUrl, "<PROVIDER_URL>")
  fx.addLit($srv.port, "<PROVIDER_PORT>")
  var hs = startHeadless(ctx, fx, root, extraArgs = @["--experimental"])
  defer: stopHeadless(hs)
  let p = fx.call(hs.url, hs.token, "POST",
                  "/prompt?ext=2&op=fixture-choice-1",
                  body = ":provider add " & srvUrl & "/v1")
  doAssert p.code == 200
  var prevIid = ""
  let placeholders = ["<IID_NAME>", "<IID_KEY>", "<IID_MODELS>"]
  for step in 0 ..< 3:
    let d = waitInteraction(hs.url, hs.token, notIid = prevIid)
    doAssert d.len >= 21 and d[2] == "text"
    prevIid = d[1]
    fx.regIid(d[1], placeholders[step])
    if step == 0:
      fx.interactionsBody(hs.url, hs.token)
      doAssert fx.call(hs.url, hs.token, "POST",
        "/interactions/" & d[1] & "?ext=2", body = "").code == 200
    elif step == 1:
      fx.interactionsBody(hs.url, hs.token)
      doAssert fx.call(hs.url, hs.token, "POST",
        "/interactions/" & d[1] & "?ext=2", body = "test-key").code == 200
    else:
      fx.interactionsBody(hs.url, hs.token)
      doAssert fx.call(hs.url, hs.token, "POST",
        "/interactions/" & d[1] & "?ext=2", body = "some-model").code == 200
  let choice = waitInteraction(hs.url, hs.token, notIid = prevIid)
  doAssert choice.len >= 27 and choice[2] == "choice"
  fx.regIid(choice[1], "<IID_CHOICE>")
  fx.addLit(UnknownIid, "<UNKNOWN_IID>")
  fx.interactionsBody(hs.url, hs.token)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  let oor = fx.call(hs.url, hs.token, "POST",
                    "/interactions/" & choice[1] & "?ext=2", body = "bogus")
  doAssert oor.code == 400
  waitUntil("choice republished with last_error", 10000, proc(): bool =
    for c in sessionInteractions(hs.url, hs.token):
      if c.len >= 21 and c[1] == choice[1] and c[20] == "out_of_range":
        return true
    false)
  fx.interactionsBody(hs.url, hs.token)
  # An unknown identity answers nothing (stale_target reason=unknown).
  let unknown = fx.call(hs.url, hs.token, "POST",
                        "/interactions/" & UnknownIid & "?ext=2",
                        body = "retry")
  doAssert unknown.code == 409
  # Explicit cancellation resolves the choice with outcome cancelled.
  let cancelled = fx.call(hs.url, hs.token, "POST",
                          "/interactions/" & choice[1] &
                          "?ext=2&cancel=1", body = "")
  doAssert cancelled.code == 200
  waitNoInteraction(hs.url, hs.token, "choice resolved")
  waitIdle(hs.url, hs.token, "add command finished")
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/interactions?ext=2")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  stopFailSrv(srv)
  killLocalSessions(root)
  removeDir(root)

proc askOpenFromSnapshot(url, token: string; notIid: string): string =
  ## The iid of the outstanding permission interaction in the snapshot, when
  ## it differs from `notIid`.
  for line in snapBody(url, token).splitLines():
    if not line.startsWith("interaction\t"): continue
    let c = line.split('\t')
    if c.len >= 3 and c[2] == "permission" and c[1] != notIid: return c[1]
  ""

proc attentionHas(url, token, iid: string): bool =
  let r = rpcRequest(url, token, "GET", "/attention?ext=2", timeoutMs = 4000)
  r.ok and r.code == 200 and iid in r.body

proc attentionCleared(url, token: string): bool =
  let r = rpcRequest(url, token, "GET", "/attention?ext=2", timeoutMs = 4000)
  if not (r.ok and r.code == 200): return false
  var interactions = 0
  for line in r.body.splitLines():
    if line.startsWith("interaction\t"): inc interactions
  interactions == 0

proc scenarioPermission(ctx: Ctx) =
  ## Permission asks on an interactive session: a successful remote answer,
  ## a stale answer for the previous ask while the next one is armed, an
  ## `allow-dir` answer that widens to the offered directory scope, and the
  ## orchestrator-wide attention document and feed around it.
  let root = ctx.newRoot("permission")
  for d in ["vaulta", "vaultb", "locked"]:
    createDir(root / "run" / d)
  writeFile(root / "run" / ".sandbox", PermissionPolicy)
  var calls = newJArray()
  for i, t in ["vaulta/a.txt", "vaultb/b.txt"]:
    calls.add(%*{"id": "call_w" & $(i + 1), "type": "function",
                 "function": {"name": "write",
                              "arguments": $(%*{"path": t, "body": "x\n"})}})
  var toolTurn = %*{"role": "assistant", "content": "", "tool_calls": calls,
    "usage": {"promptTokens": 10, "completionTokens": 1, "totalTokens": 11,
              "cachedTokens": 0}}
  let responses = writeResponses(root, @[toolTurn, plainReply("done")])
  writeConfig(root, stubProviderConfig(responses,
    clientToken = ClientToken))
  var fx = ctx.newFixture("permission",
    "Permission delivery at the authoritative gate: ask A answered remotely " &
    "with allow, ask B answered with allow-dir (widened to the offered " &
    "directory), a delayed answer for A rejected as stale, and the " &
    "orchestrator attention document and feed around both.",
    @["the permission ask exists only on an interactive (tty) session.",
      "descriptor cells: iid kind prompt default required command operation " &
      "target scope wide_scope wide_offered read_only gen expires_ms ...",
      "volatile: gen, expires_ms remaining, seq/watermark, turn timing."])
  var ts = startTty(ctx, fx, root, @["-x", "-i"], @[
    ("test.stub_responses", responses),
    ("test.stub_sandbox", "1"),
    ("settings.ask_timeout_ms", "30000")])
  defer: stopTty(ts)
  var orch = startOrch(ctx, fx, root, "fixture-ask")
  defer: stopOrch(orch)
  # The orchestrator seeds the live interactive session at startup.
  waitUntil("session listed in the attention document", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/attention?ext=2")
    r.ok and r.code == 200 and ts.sid in r.body)
  let promptR = fx.call(ts.url, ts.token, "POST",
                        "/prompt?ext=2&op=fixture-ask-1", body = "write both")
  doAssert promptR.code == 200
  var iidA = ""
  waitUntil("ask A armed", 25000, proc(): bool =
    ts.tty.drain(10)
    iidA = askOpenFromSnapshot(ts.url, ts.token, "")
    iidA.len == 16)
  fx.regIid(iidA, "<IID_ASK_A>")
  waitUntil("orchestrator attention carries ask A", 20000, proc(): bool =
    attentionHas(orch.url, orch.token, iidA))
  fx.call(ts.url, ts.token, "GET", "/snapshot")
  fx.interactionsBody(ts.url, ts.token)
  fx.call(ts.url, ts.token, "GET", "/session/summary")
  fx.call(orch.url, orch.token, "GET", "/attention?ext=2")
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=0")
  # Successful remote answer for ask A (`Allow` alias -> canonical allow).
  let ansA = fx.call(ts.url, ts.token, "POST",
                     "/reply?ext=2&inc=" & ts.inc, body = iidA & "\tAllow")
  doAssert ansA.code == 200
  var iidB = ""
  waitUntil("ask B armed", 25000, proc(): bool =
    ts.tty.drain(10)
    iidB = askOpenFromSnapshot(ts.url, ts.token, iidA)
    iidB.len == 16)
  fx.regIid(iidB, "<IID_ASK_B>")
  fx.call(ts.url, ts.token, "GET", "/snapshot")
  fx.interactionsBody(ts.url, ts.token)
  # A delayed answer for A while B is armed is rejected and changes nothing.
  let stale = fx.call(ts.url, ts.token, "POST",
                      "/reply?ext=2&inc=" & ts.inc, body = iidA & "\tallow")
  doAssert stale.code == 409
  # `Folder` widens to the offered directory scope, never beyond it.
  let folderB = fx.call(ts.url, ts.token, "POST",
                        "/reply?ext=2&inc=" & ts.inc, body = iidB & "\tFolder")
  doAssert folderB.code == 200
  let wantB = "vaultb/b.txt"
  waitUntil("turn end with both asks resolved", 30000, proc(): bool =
    ts.tty.drain(10)
    let b = snapBody(ts.url, ts.token)
    b.contains("state\tidle") and b.contains("done") and
      not hasPendingRecord(b))
  waitUntil("orchestrator attention cleared", 25000, proc(): bool =
    attentionCleared(orch.url, orch.token))
  fx.call(ts.url, ts.token, "GET", "/events?ext=2&after=0&inc=" & ts.inc)
  fx.call(ts.url, ts.token, "GET", "/snapshot")
  fx.call(ts.url, ts.token, "GET", "/interactions?ext=2")
  fx.call(ts.url, ts.token, "GET", "/session/summary")
  fx.call(orch.url, orch.token, "GET", "/attention?ext=2")
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=0")
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  doAssert wantB.len > 0
  writeFixture(ctx, fx)
  stopTty(ts)
  stopOrch(orch)
  killLocalSessions(root)
  removeDir(root)

proc scenarioCancellation(ctx: Ctx) =
  ## Cancellation: a busy prompt is rejected with `input_rejected`, stale
  ## incarnation and stale turn cancels are refused, the matching cancel ends
  ## the turn `cancelled` and the session survives.
  let root = ctx.newRoot("cancellation")
  let chunks = @["STREAM", "CANCEL", "MORE", "AND", "MORE", "STILL"]
  let turn = %*{"role": "assistant", "content": chunks.join(""),
    "contentChunks": chunks, "contentChunkDelayMs": 300,
    "usage": {"promptTokens": 2, "completionTokens": 9, "totalTokens": 11,
              "cachedTokens": 0}}
  let responses = writeResponses(root, @[turn, plainReply("after cancel")])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("cancellation",
    "Turn cancellation: a busy v2 prompt is rejected (input_rejected), a " &
    "cancel naming the wrong incarnation or the wrong turn is stale_target, " &
    "the matching cancel answers ok and the turn ends `cancelled`.",
    @["the session survives the cancel on the same incarnation.",
      "row_delta/row events show the partial assistant text at cancel time."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  fx.addLit(WrongInc, "<WRONG_INC>")
  let ack = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-cancel-1", body = "stream it")
  doAssert ack.code == 200
  waitUntil("turn streaming", 15000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("\tassistant\topen\t") and "state\trunning" in b)
  # Busy rejection while the turn runs.
  let busy = fx.call(hs.url, hs.token, "POST",
                     "/prompt?ext=2&op=fixture-cancel-busy",
                     body = "while busy")
  doAssert busy.code == 409
  let wrongInc = fx.call(hs.url, hs.token, "POST",
    "/cancel?ext=2&inc=" & WrongInc & "&turn=1")
  doAssert wrongInc.code == 409
  let wrongTurn = fx.call(hs.url, hs.token, "POST",
    "/cancel?ext=2&inc=" & hs.inc & "&turn=99")
  doAssert wrongTurn.code == 409
  let okCancel = fx.call(hs.url, hs.token, "POST",
    "/cancel?ext=2&inc=" & hs.inc & "&turn=1")
  doAssert okCancel.code == 200 and okCancel.body.strip == "ok"
  waitUntil("cancelled turn settled", 25000, proc(): bool =
    let b = snapBody(hs.url, hs.token)
    b.contains("state\tidle") and "state\trunning" notin b)
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=0&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  fx.call(hs.url, hs.token, "GET", "/scrollback")
  fx.call(hs.url, hs.token, "GET", "/id?ext=2")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioGapRecovery(ctx: Ctx) =
  ## Gap recovery: a char-streamed reply overflows the 2000-event ring, so the
  ## old cursor answers `409 expired_cursor` with oldest/latest seq; the
  ## snapshot plus its watermark is the recovery path, and a cursor ahead of
  ## the watermark is `stale_target`.
  let root = ctx.newRoot("gap_recovery")
  var flood = ""
  for _ in 0 ..< 26:
    flood.add "The quick brown fox jumps over the lazy dog. "
  let responses = writeResponses(root, @[
    %*{"role": "assistant", "content": flood,
       "usage": {"promptTokens": 2, "completionTokens": 300,
                 "totalTokens": 302, "cachedTokens": 0}}])
  writeConfig(root, stubProviderConfig(responses,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("gap_recovery",
    "Event-ring gap recovery: a plain (char-streamed) reply publishes more " &
    "than event_keep=2000 events, the old cursor answers 409 expired_cursor, " &
    "the snapshot with its watermark is the resync source, and a cursor past " &
    "the watermark is 409 stale_target.",
    @["char streaming emits two events per character (delta + row_delta), " &
      "which is the cheapest way to overflow the 2000-event ring.",
      "the visible-row ring is not truncated: only two rows exist.",
      "volatile: oldest_seq/latest_seq/watermark are live values."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  let ack = fx.call(hs.url, hs.token, "POST",
                    "/prompt?ext=2&op=fixture-flood-1", body = "flood the ring")
  doAssert ack.code == 200
  var latest = 0'i64
  waitUntil("event ring overflow", 30000, proc(): bool =
    let r = probe(hs.url, hs.token, "GET", "/events?seq=1")
    if not (r.ok and r.code == 200): return false
    latest = parseBiggestInt(r.body.strip)
    latest > 2100 and isIdle(hs.url, hs.token))
  let expired = fx.call(hs.url, hs.token, "GET",
                        "/events?ext=2&after=0&inc=" & hs.inc)
  doAssert expired.code == 409 and "expired_cursor" in expired.body
  fx.call(hs.url, hs.token, "GET", "/events?seq=1")
  fx.call(hs.url, hs.token, "GET", "/snapshot")
  fx.call(hs.url, hs.token, "GET", "/session/summary")
  let ahead = fx.call(hs.url, hs.token, "GET",
    "/events?ext=2&after=" & $(latest + 100) & "&inc=" & hs.inc)
  doAssert ahead.code == 409 and "cursor_ahead" in ahead.body
  fx.call(hs.url, hs.token, "GET",
    "/events?ext=2&after=now&inc=" & hs.inc & "&seq=1")
  writeFixture(ctx, fx)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioOrchestratorFeed(ctx: Ctx) =
  ## The orchestrator-wide feed: lifecycle, activity and turn-finished events
  ## for a live session, plus the attention document, all via the feed cursor.
  let root = ctx.newRoot("orchestrator_feed")
  let responses = writeResponses(root, @[plainReply("feed turn reply")])
  writeConfig(root, stubProviderConfig(responses, clientToken = ClientToken,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("orchestrator_feed",
    "The orchestrator-wide feed for one live session: session_created, " &
    "session_state, session_activity, turn_finished and attention document " &
    "lines, read with the cursor_v2 feed route and its long-poll query.",
    @["feed rows are 3 columns: seq, kind, wire-escaped key=value payload.",
      "orchestrator caps include orch_feed, cursor_v2 and lifecycle_v2."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  var orch = startOrch(ctx, fx, root, "fixture-feed")
  defer: stopOrch(orch)
  waitUntil("session discovered in the feed", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
    r.ok and r.code == 200 and "session_created" in r.body)
  let p = fx.call(orch.url, orch.token, "POST",
    "/sessions/" & hs.sid & "/prompt?ext=2&op=fixture-feed-1",
    body = "feed turn prompt", timeoutMs = 15000)
  doAssert p.code == 200
  waitUntil("turn_finished on the feed", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
    r.ok and r.code == 200 and "turn_finished" in r.body)
  fx.call(orch.url, orch.token, "GET", "/capabilities?ext=2")
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=0")
  fx.call(orch.url, orch.token, "GET", "/attention?ext=2")
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  fx.call(orch.url, orch.token, "GET", "/sessions/" & hs.sid & "/snapshot")
  writeFixture(ctx, fx)
  stopOrch(orch)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

proc scenarioTermination(ctx: Ctx) =
  ## Deliberate termination: the orchestrator `/stop` clears autoResume and
  ## terminates the session (`session_removed reason=terminated` on the feed),
  ## while `/session/terminate` ends a directly started session
  ## (`reason=gone`); both refuse a stale incarnation.
  let root = ctx.newRoot("termination")
  createDir(root / "proj2")
  let responses = writeResponses(root, @[plainReply("unused reply")])
  writeConfig(root, stubProviderConfig(responses, clientToken = ClientToken,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("termination",
    "Deliberate termination with incarnation checks: a stale `inc` is " &
    "`409 stale_target` for both routes; the matching orchestrator `/stop` " &
    "answers `stopped` and the feed reports session_removed " &
    "reason=terminated; `/session/terminate` answers `terminated` and emits " &
    "reason=gone.",
    @["`session_removed reason=terminated` only follows a stop recorded by " &
      "POST /sessions/<sid>/stop; a session that just vanishes is `gone`.",
      "the feed reader below resumes from the previous feed watermark."])
  var hsB = startHeadless(ctx, fx, root, sidPh = "<SID_B>", incPh = "<INC_B>")
  defer: stopHeadless(hsB)
  var orch = startOrch(ctx, fx, root, "fixture-term")
  defer: stopOrch(orch)
  waitUntil("both sessions known", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
    r.ok and r.code == 200 and hsB.sid in r.body)
  # Session A is created by the orchestrator and stopped through it.
  let created = fx.call(orch.url, orch.token, "POST",
    "/sessions/new?dir=" & encodeUrl(root / "proj2", usePlus = false),
    timeoutMs = 15000)
  doAssert created.code == 200
  let sidA = created.body.strip
  fx.addLit(sidA, "<SID_A>")
  var rowA: seq[string]
  waitUntil("session A row", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    if not (r.ok and r.code == 200): return false
    for line in r.body.splitLines():
      let c = line.split('\t')
      if c.len == 18 and unescTsv(c[1]) == sidA and c[5] == "idle":
        rowA = c
        return true
    false)
  let incA = unescTsv(rowA[9])
  fx.addLit(incA, "<INC_A>")
  fx.addLit($parseInt(rowA[2]), "<PID_A>")
  fx.addLit(WrongInc, "<WRONG_INC>")
  # Wait for the orchestrator's feed tail to attach to session A, so its
  # `session_created` and the later `session_removed reason=terminated` are
  # both published (`reconcileOnce` runs every 3 s).
  waitUntil("feed reports session A created", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
    r.ok and r.code == 200 and "session_created" in r.body and sidA in r.body)
  let staleStop = fx.call(orch.url, orch.token, "POST",
    "/sessions/" & sidA & "/stop?inc=" & WrongInc)
  doAssert staleStop.code == 409
  let stop = fx.call(orch.url, orch.token, "POST",
    "/sessions/" & sidA & "/stop?inc=" & incA)
  doAssert stop.code == 200 and stop.body.strip == "stopped"
  waitUntil("session A removed from the live rows", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    r.ok and r.code == 200 and sidA notin r.body and hsB.sid in r.body)
  waitUntil("feed reports session A terminated", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
    r.ok and r.code == 200 and "session_removed" in r.body and
      "reason=terminated" in r.body and sidA in r.body)
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=0")
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  # A cursor from the recorded feed resumes without replaying what came before.
  let feed = probe(orch.url, orch.token, "GET", "/events?ext=2&after=0")
  var feedSeq = 0'i64
  doAssert feed.ok and feed.code == 200
  for line in feed.body.splitLines():
    if line.len == 0: continue
    let t1 = line.find('\t')
    if t1 > 0:
      try: feedSeq = parseBiggestInt(line[0 ..< t1])
      except CatchableError: discard
  # Session B is terminated directly on the session route.
  let staleTerm = fx.call(hsB.url, hsB.token, "POST",
    "/session/terminate?ext=2&inc=" & WrongInc)
  doAssert staleTerm.code == 409
  let term = fx.call(hsB.url, hsB.token, "POST",
    "/session/terminate?ext=2&inc=" & hsB.inc)
  doAssert term.code == 200 and term.body.strip == "terminated"
  # The process is gone (absent or unreachable).
  waitUntil("session B process gone", 15000, proc(): bool =
    not pidAlive(hsB.pid) or not probe(hsB.url, hsB.token, "GET", "/id").ok)
  waitUntil("feed reports B gone", 25000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET",
                  "/events?ext=2&after=" & $feedSeq)
    r.ok and r.code == 200 and hsB.sid in r.body and "session_removed" in r.body)
  fx.call(orch.url, orch.token, "GET",
          "/events?ext=2&after=" & $feedSeq)
  fx.call(orch.url, orch.token, "GET", "/sessions?ext=2")
  fx.call(orch.url, orch.token, "GET", "/attention?ext=2")
  writeFixture(ctx, fx)
  stopOrch(orch)
  stopHeadless(hsB)
  killLocalSessions(root)
  removeDir(root)

proc scenarioErrors(ctx: Ctx) =
  ## The error catalogue: authentication, forbidden scope, invalid input,
  ## stale targets, unsupported ext, missing sessions and the v2 structured
  ## error body (`error \t code \t key=value ...`).
  let root = ctx.newRoot("errors")
  let responses = writeResponses(root, @[plainReply("unused reply")])
  writeConfig(root, stubProviderConfig(responses, clientToken = ClientToken,
                                       extraSettings = "sandbox = off\n"))
  var fx = ctx.newFixture("errors",
    "The error catalogue across both scopes: 401 unauthorized, 403 forbidden " &
    "(admin route with a client credential, client scope on /peers/sync), 400 " &
    "invalid_input (bad cursor, unknown command, empty reply), 409 " &
    "stale_target (incarnation, cursor ahead, unknown ask), 409 " &
    "expired/not_supported and 404 missing session/endpoint.",
    @["v1 error bodies stay legacy strings (`unauthorized`, `error: ...`); " &
      "v2 bodies are `error<TAB>code<TAB>key=value...`.",
      "the client credential can read /health and /sessions but never " &
      "admin routes."])
  var hs = startHeadless(ctx, fx, root)
  defer: stopHeadless(hs)
  var orch = startOrch(ctx, fx, root, "fixture-err")
  defer: stopOrch(orch)
  waitUntil("session known to the orchestrator", 20000, proc(): bool =
    let r = probe(orch.url, orch.token, "GET", "/sessions?ext=2")
    r.ok and r.code == 200 and hs.sid in r.body)
  fx.addLit(WrongInc, "<WRONG_INC>")
  fx.addLit(UnknownIid, "<UNKNOWN_IID>")
  # Orchestrator authentication and scope boundaries.
  fx.call(orch.url, "", "GET", "/health")
  fx.call(orch.url, "not-a-valid-token", "GET", "/health")
  fx.call(orch.url, ClientToken, "GET", "/health")
  fx.call(orch.url, ClientToken, "GET", "/sessions?ext=2")
  fx.call(orch.url, ClientToken, "POST", "/admin/stop")
  fx.call(orch.url, ClientToken, "POST", "/peers/sync")
  fx.call(orch.url, orch.token, "POST", "/peers/othermachine/peers/sync")
  fx.addLit("0123456789abcdef", "<UNKNOWN_SID>")
  fx.call(orch.url, orch.token, "GET",
          "/sessions/0123456789abcdef/id")
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=abc")
  fx.call(orch.url, orch.token, "GET", "/events?ext=2&after=999999")
  # Session authentication, cursor and input errors.
  fx.call(hs.url, "", "GET", "/id")
  fx.call(hs.url, "not-a-valid-token", "GET", "/id")
  fx.call(hs.url, hs.token, "GET", "/nosuchroute")
  fx.call(hs.url, hs.token, "GET", "/snapshot?ext=3")
  fx.call(hs.url, hs.token, "GET", "/events?ext=2&after=abc&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "GET",
          "/events?ext=2&after=now&inc=" & WrongInc)
  fx.call(hs.url, hs.token, "GET",
          "/events?ext=2&after=999999&inc=" & hs.inc)
  fx.call(hs.url, hs.token, "POST", "/reply?ext=2&inc=" & WrongInc,
          body = UnknownIid & "\tallow")
  fx.call(hs.url, hs.token, "POST", "/reply?ext=2&inc=" & hs.inc,
          body = UnknownIid & "\tallow")
  fx.call(hs.url, hs.token, "POST", "/reply?ext=2&inc=" & hs.inc, body = "")
  fx.call(hs.url, hs.token, "POST", "/prompt?ext=2&op=fixture-err-unknown",
          body = ":status")
  fx.call(hs.url, hs.token, "POST", "/prompt?ext=2&op=fixture-err-quit",
          body = ":quit")
  fx.call(hs.url, hs.token, "POST", "/prompt?ext=2&op=fixture-err-detach",
          body = ":detach")
  fx.call(hs.url, hs.token, "POST", "/cancel?ext=2&inc=" & WrongInc &
          "&turn=1")
  fx.call(hs.url, hs.token, "POST",
          "/interactions/" & UnknownIid & "?ext=2", body = "answer")
  writeFixture(ctx, fx)
  stopOrch(orch)
  stopHeadless(hs)
  killLocalSessions(root)
  removeDir(root)

# ---------------- main ----------------

type
  Scenario = object
    name: string
    run: proc(ctx: Ctx)

proc resolveStub(): string =
  ## The prebuilt stub binary of this worktree (built with the pinned flags,
  ## see docs/remote-frontend.md section 21). Override with THREECODE_STUB_BIN.
  let override = getEnv("THREECODE_STUB_BIN")
  if override.len > 0:
    doAssert fileExists(override), "THREECODE_STUB_BIN not found: " & override
    return override
  let p = binaryPath("-d:ssl -d:providerStub --threads:on ", "3code_stub")
  doAssert fileExists(p),
    "stub binary missing (build it with the pinned command from " &
    "docs/remote-frontend.md section 21): " & p
  p

proc main() =
  doAssert dirExists("src/threecode") and fileExists("tests/stub_helpers.nim"),
    "run from the worktree root"
  let ctx = Ctx(base: getTempDir() / ("3code_protocol_fixtures_" &
                                      $getCurrentProcessId()),
                stub: resolveStub(),
                gsan: Sanitizer())
  ctx.gsan.addLit(ClientToken, "<CLIENT_TOKEN>")
  if dirExists(ctx.base): removeDir(ctx.base)
  createDir(ctx.base)
  defer:
    try: removeDir(ctx.base)
    except CatchableError: discard
  let scenarios: seq[Scenario] = @[
    Scenario(name: "discovery", run: scenarioDiscovery),
    Scenario(name: "creation", run: scenarioCreation),
    Scenario(name: "snapshot_streaming", run: scenarioSnapshotStreaming),
    Scenario(name: "turn_rows", run: scenarioTurnRows),
    Scenario(name: "turn_error", run: scenarioTurnError),
    Scenario(name: "command_output", run: scenarioCommandOutput),
    Scenario(name: "interaction_text", run: scenarioInteractionText),
    Scenario(name: "interaction_confirm", run: scenarioInteractionConfirm),
    Scenario(name: "interaction_choice", run: scenarioInteractionChoice),
    Scenario(name: "permission", run: scenarioPermission),
    Scenario(name: "cancellation", run: scenarioCancellation),
    Scenario(name: "gap_recovery", run: scenarioGapRecovery),
    Scenario(name: "orchestrator_feed", run: scenarioOrchestratorFeed),
    Scenario(name: "termination", run: scenarioTermination),
    Scenario(name: "errors", run: scenarioErrors),
  ]
  let selected = commandLineParams()
  var ran = 0
  for sc in scenarios:
    if selected.len > 0 and sc.name notin selected: continue
    echo "== " & sc.name
    sc.run(ctx)
    inc ran
  if selected.len > 0:
    doAssert ran == selected.len, "unknown fixture name in: " & selected.join(" ")
  echo "done: " & $ran & " fixture(s) written to " & FixtureDir

main()
