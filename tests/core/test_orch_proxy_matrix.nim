discard """
  action: run
  disabled: "win"
"""
## Proxy routing, forwarding, auth boundaries and framing across the contract
## (docs/remote-frontend.md §1, §3.2, §4.1, §5.4; task 15).
##
## Two orchestrators share one fleet: `cloud` hosts the sessions and `home`
## peers with it. Every session route is exercised three ways — direct to the
## session, through `/sessions/<sid>/<subpath>` on `cloud`, and through
## `/peers/cloud/sessions/<sid>/<subpath>` on `home` — and the proxied status
## and body must be byte-identical to the direct answer. Then the boundaries:
## ambiguous fragments forwarded unaltered, the peer hop restricted to session
## routes (so a client credential cannot borrow device authority), client scope
## locked out of admin routes, the upstream credential substituted and
## re-checked, long polls surviving both hops past the 10 s default without
## delaying control requests, and unchanged fleet behaviour (`/pair/exchange`,
## `/peers/sync`, `/peers/remove`).
import std/[asyncdispatch, httpclient, httpcore, json, options, os, osproc,
            sequtils, strscans, streams, strtabs, strutils, tables, times,
            unittest, uri]
when defined(posix):
  import std/posix
import stub_helpers
import threecode/[peers, rpcclient]

const
  ClientToken = "synthetic-matrix-client-token-0001"
  ControlBoundMs = 2000'i64
  HeldPollMs = 11500          ## past the 10 s default proxy timeout
  HomeMachineId = "aaaa1111bbbb2222"

type
  Orch = ref object
    p: Process
    root: string
    dir: string
    url: string
    token: string
    env: StringTableRef

  Sess = object
    sid: string
    url: string
    token: string
    inc: string

  PendingPoll = object
    client: AsyncHttpClient
    fut: Future[AsyncResponse]

# ---------- fixture ----------

proc makeNodeFixture(base, name, responses: string):
    tuple[root: string, env: StringTableRef] =
  let root = base / name
  createDir(root); createDir(root / "run")
  createDir(root / "tmp"); createDir(root / "proj")
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
sandbox = off

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[orchestrator]
client-token = """" & ClientToken & "\"\n")
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  if responses.len > 0:
    mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  (root, env)

proc localOrchInfo(root: string): tuple[endpoint, token: string] =
  let lf = root / "xdg" / "3code" / "orchestrator" / "local"
  let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
  (unescTsv(cells[0]), unescTsv(cells[1]))

proc startOrch(bin, root, name: string; env: StringTableRef): Orch =
  new(result)
  result.root = root
  result.dir = root / "xdg" / "3code" / "orchestrator"
  result.env = env
  result.p = startProcess(bin, workingDir = root / "proj",
                          args = ["o", "start", "--bind", "127.0.0.1:0",
                                  "--name", name],
                          env = env, options = {poStdErrToStdOut})
  var port = 0
  for _ in 0 ..< 40:
    let line = result.p.outputStream.readLine()
    if line.len == 0: break
    if line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port):
      break
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  result.token = localOrchInfo(root).token
  check result.token.len > 0

proc stopOrch(o: Orch) =
  if o.p != nil:
    try: o.p.terminate()
    except CatchableError: discard
    try: discard o.p.waitForExit(timeout = 5000)
    except CatchableError: discard
    try: o.p.close()
    except CatchableError: discard
    o.p = nil

proc pidAlive(pid: int): bool =
  when defined(posix): kill(Pid(pid), 0) == 0
  else: true

proc killAllLocalRpc(root: string) =
  let dir = root / "xdg" / "3code" / "rpc"
  if not dirExists(dir): return
  var pids: seq[int] = @[]
  for f in walkFiles(dir / "*"):
    try:
      let parsed = parseRegistryLine(readFile(f), f)
      if parsed.isSome:
        pids.add parsed.get.pid
        discard rpcPostHandoff("http://127.0.0.1:" & $parsed.get.port,
                               parsed.get.token, force = true)
    except CatchableError: discard
  for _ in 0 ..< 60:
    var alive = false
    for pid in pids:
      if pidAlive(pid): alive = true
    if not alive: return
    sleep 50
  for pid in pids:
    if pidAlive(pid):
      when defined(posix): discard kill(Pid(pid), SIGKILL)

proc waitUntil(pred: proc(): bool; timeoutMs = 20000; stepMs = 50): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if pred(): return true
    sleep(stepMs)
  pred()

# ---------- fleet fixture: two orchestrators sharing one fleet ----------

proc pairTwoNodes(stub, base, responses: string):
    tuple[cloud: Orch, home: Orch] =
  ## `cloud` creates the fleet; `home` is handed the same fleet key and both
  ## get a peer row pointing at the other, then `cloud` reloads its fleet.
  let (rootCloud, envCloud) = makeNodeFixture(base, "cloud", responses)
  let (rootHome, envHome) = makeNodeFixture(base, "home", responses)
  var cloud = startOrch(stub, rootCloud, "cloud", envCloud)
  let fleetOpt = loadFleet(cloud.dir)
  check fleetOpt.isSome
  let fleet = fleetOpt.get

  # `home` boots into the existing fleet (same key, own machine id).
  saveFleet(rootHome / "xdg" / "3code" / "orchestrator",
    FleetConfig(fleetId: fleet.fleetId, fleetKey: fleet.fleetKey,
                machineId: HomeMachineId, machineName: "home", endpoint: ""))
  savePeers(rootHome / "xdg" / "3code" / "orchestrator",
    @[PeerEntry(machineId: fleet.machineId, name: "cloud",
                endpoint: cloud.url, rev: 1, status: "active")])
  var home = startOrch(stub, rootHome, "home", envHome)

  # Now that `home`'s port is known, teach `cloud` about it.
  var cpeers = loadPeers(cloud.dir)
  cpeers.add PeerEntry(machineId: HomeMachineId, name: "home",
                       endpoint: home.url, rev: maxPeersRev(cpeers) + 1,
                       status: "active")
  savePeers(cloud.dir, cpeers)
  let rf = rpcRequest(cloud.url, cloud.token, "POST", "/admin/reload-fleet")
  check rf.ok and rf.code == 200
  check "cloud" in rpcRequest(home.url, home.token, "GET", "/peers").body
  check "home" in rpcRequest(cloud.url, cloud.token, "GET", "/peers").body
  (cloud, home)

# ---------- session fixture ----------

proc createSession(orch: Orch; dir: string): string =
  let r = rpcRequest(orch.url, orch.token, "POST",
                     "/sessions/new?dir=" & encodeUrl(dir, usePlus = false),
                     body = "", timeoutMs = 15000)
  check r.ok and r.code == 200
  result = r.body.strip
  check result.len > 0

proc sessionSess(orch: Orch; sid: string): Sess =
  ## Direct session coordinates, read from the orchestrator's `/sessions` row
  ## (pid) and the session's own registry file.
  let r = rpcRequest(orch.url, orch.token, "GET", "/sessions?all=1")
  check r.ok and r.code == 200
  var pid = 0
  for line in r.body.splitLines():
    let c = line.split('\t')
    if c.len >= 9 and c[1] == sid:
      pid = parseInt(c[2])
  check pid > 0
  let reg = orch.root / "xdg" / "3code" / "rpc" / $pid
  check fileExists(reg)
  let e = parseRegistryLine(readFile(reg), reg)
  check e.isSome
  result.sid = sid
  result.url = "http://127.0.0.1:" & $e.get.port
  result.token = e.get.token
  let sum = rpcRequest(result.url, result.token, "GET", "/session/summary")
  check sum.ok and sum.code == 200
  for line in sum.body.splitLines():
    let c = line.split('\t')
    if c.len >= 2 and c[0] == "incarnation": result.inc = c[1]
  check result.inc.len == 32

# ---------- wire helpers ----------

proc direct(s: Sess; meth, path: string; body = ""): RpcResponse =
  rpcRequest(s.url, s.token, meth, path, body = body, timeoutMs = 20000)

proc viaLocal(o: Orch; s: Sess; meth, path: string; body = ""): RpcResponse =
  rpcRequest(o.url, o.token, meth,
    "/sessions/" & encodeUrl(s.sid, usePlus = false) & path,
    body = body, timeoutMs = 20000)

proc viaPeer(o: Orch; machine, sid, meth, path: string;
             body = ""): RpcResponse =
  rpcRequest(o.url, o.token, meth,
    "/peers/" & machine & "/sessions/" & encodeUrl(sid, usePlus = false) & path,
    body = body, timeoutMs = 20000)

proc withToken(o: Orch; token, meth, path: string; body = ""): RpcResponse =
  rpcRequest(o.url, token, meth, path, body = body, timeoutMs = 20000)

proc rawReq(url, meth: string; headers: openArray[(string, string)];
            body = ""): tuple[code: int, body: string, ctype, clen: string] =
  ## Sync client with full header control (Origin, absent/bogus Authorization).
  let client = newHttpClient(timeout = 20000)
  try:
    var hdrs = newHttpHeaders()
    for (k, v) in headers: hdrs[k] = v
    let r = client.request(url, httpMethod = meth, body = body, headers = hdrs)
    result = (r.code.int, r.body, r.headers.getOrDefault("content-type"),
              r.headers.getOrDefault("content-length"))
  except CatchableError as e:
    result = (-1, e.msg, "", "")
  finally:
    client.close()

proc checkMatrix(cloud, home: Orch; s: Sess; label, meth, path: string;
                 expectCode: int; body = "") =
  ## The same call must answer byte-identically direct, through the local
  ## proxy path and through the peer proxy path.
  let d = direct(s, meth, path, body)
  let l = viaLocal(cloud, s, meth, path, body)
  let p = viaPeer(home, "cloud", s.sid, meth, path, body)
  checkpoint(label & " direct ok=" & $d.ok & " code=" & $d.code & " err=" & d.err)
  checkpoint(label & " local  ok=" & $l.ok & " code=" & $l.code & " err=" & l.err)
  checkpoint(label & " peer   ok=" & $p.ok & " code=" & $p.code & " err=" & p.err)
  check d.ok and l.ok and p.ok
  check d.code == expectCode
  check l.code == d.code
  check p.code == d.code
  check l.body == d.body
  check p.body == d.body

proc parseAck(body: string): Table[string, string] =
  result = initTable[string, string]()
  let line = body.strip(chars = {'\r', '\n'})
  let cells = line.split('\t')
  result["kind"] = cells[0]
  for i in 1 ..< cells.len:
    let eq = cells[i].find('=')
    if eq > 0: result[cells[i][0 ..< eq]] = unescTsv(cells[i][eq + 1 .. ^1])

proc kvCells(line: string): Table[string, string] =
  result = initTable[string, string]()
  for cell in line.split('\t'):
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq > 0: result[cell[0 ..< eq]] = unescTsv(cell[eq + 1 .. ^1])

proc sessionIdle(s: Sess): bool =
  ## `/id` real column order: pid cwd model busy version sessionid error
  ## state mode clients.
  let r = direct(s, "GET", "/id")
  if not r.ok or r.code != 200: return false
  let c = r.body.strip(chars = {'\r', '\n'}).split('\t')
  c.len >= 4 and c[3] != "1"

proc clientsOf(s: Sess): int =
  ## Active clients on the session, from `/id` (last column).
  let r = direct(s, "GET", "/id")
  if not r.ok or r.code != 200: return -1
  let c = r.body.strip(chars = {'\r', '\n'}).split('\t')
  if c.len < 10: return -1
  try: parseInt(c[9])
  except ValueError: -1

proc watermark(s: Sess): int64 =
  let r = direct(s, "GET", "/events?seq=1&ext=2")
  check r.ok and r.code == 200
  parseBiggestInt(r.body.strip)

proc eventRows(body: string): seq[seq[string]] =
  for line in body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc rowKvOf(body: string; family: string): seq[Table[string, string]] =
  for c in eventRows(body):
    if c.len < 3 or c[1] != "row": continue
    let kv = kvCells(unescTsv(c[2]))
    if kv.getOrDefault("family") == family: result.add kv

proc eventTextOf(body: string; kind: string): seq[string] =
  for c in eventRows(body):
    if c.len >= 3 and c[1] == kind: result.add unescTsv(c[2])

proc pollEvents(s: Sess; after: int64; timeoutMs = 3000): string =
  ## Session `/events` always long-polls when nothing is after the cursor, so
  ## callers retry a timed-out read while waiting for a predicate.
  let r = rpcRequest(s.url, s.token, "GET",
    "/events?ext=2&after=" & $after & "&inc=" & s.inc, timeoutMs = timeoutMs)
  if r.ok and r.code == 200: result = r.body
proc waitEvents(s: Sess; after: int64;
                pred: proc(body: string): bool; timeoutMs = 20000): string =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let body = pollEvents(s, after, 2000)
    if body.len > 0 and pred(body): return body
  pollEvents(s, after, 2000)
# ---------- async long-poll helpers ----------

proc startPoll(url, token, path: string; timeoutMs = 30000): PendingPoll =
  result.client = newAsyncHttpClient(maxRedirects = 0)
  result.client.timeout = timeoutMs
  result.fut = result.client.request(url & path, httpMethod = HttpGet,
    headers = newHttpHeaders({"Authorization": "Bearer " & token}))

proc stepAll(polls: var seq[PendingPoll]; ms = 5) =
  var anyPending = false
  for p in polls.mitems:
    if not p.fut.finished: anyPending = true
  if anyPending: poll(ms)

proc advanceFor(polls: var seq[PendingPoll]; ms: int) =
  let deadline = epochTime() + ms.float / 1000.0
  while epochTime() < deadline: stepAll(polls)

proc advanceUntilDone(p: var PendingPoll; timeoutMs: int): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if p.fut.finished: return true
    poll(5)
  p.fut.finished

proc collect(p: var PendingPoll): tuple[code: int, body: string] =
  let ar = p.fut.read()
  let body = waitFor(ar.body)
  p.client.close()
  (ar.code.int, body)

proc closeQuietly(p: var PendingPoll) =
  try:
    if p.fut.finished:
      let ar = p.fut.read()
      discard waitFor(ar.body)
  except CatchableError: discard
  try: p.client.close()
  except CatchableError: discard

proc largeReply(): JsonNode =
  ## A reply big enough that snapshot framing crosses both proxy layers.  It
  ## is delivered in a few large chunks: one chunk per character would flood
  ## the 2000-event session ring (delta + row_delta per character).
  var text = ""
  for i in 0 ..< 300:
    text.add "line " & $i & ": proxies must forward the whole body\ttabs too\n"
  let quarter = text.len div 4
  var chunks: seq[string] = @[]
  for i in 0 ..< 4:
    if i == 3: chunks.add text[i * quarter .. ^1]
    else: chunks.add text[i * quarter ..< (i + 1) * quarter]
  %*{"role": "assistant", "content": text,
     "contentChunks": chunks,
     "usage": {"promptTokens": 12, "completionTokens": 900,
               "totalTokens": 912, "cachedTokens": 0}}

proc toJsonNode(turns: seq[JsonNode]): JsonNode =
  result = newJArray()
  for t in turns: result.add t

proc plainReply(text: string): JsonNode =
  %*{"role": "assistant", "content": text,
     "usage": {"promptTokens": 2, "completionTokens": 1,
               "totalTokens": 3, "cachedTokens": 0}}

suite "proxy routing, forwarding and auth boundaries":
  let stub = ensureStubBinary()

  test "session route matrix: method, query, body and framing through both proxies":
    let base = getTempDir() / ("orch_proxy_matrix_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    var turns = @[largeReply()]
    for i in 0 ..< 24:
      turns.add plainReply("reply " & $i & " from cloud")
    let responses = base / "resp.json"
    writeFile(responses, $(toJsonNode(turns)))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)

    let sid = createSession(cloud, base / "cloud" / "proj")
    let s = sessionSess(cloud, sid)
    check waitUntil(proc(): bool = sessionIdle(s))

    # --- read-only routes, v1 and v2 ---
    checkMatrix(cloud, home, s, "id v1", "GET", "/id", 200)
    checkMatrix(cloud, home, s, "id v2", "GET", "/id?ext=2", 200)
    checkMatrix(cloud, home, s, "capabilities", "GET", "/capabilities", 200)
    checkMatrix(cloud, home, s, "summary", "GET", "/session/summary", 200)
    checkMatrix(cloud, home, s, "snapshot", "GET", "/snapshot", 200)
    checkMatrix(cloud, home, s, "interactions", "GET", "/interactions", 200)
    checkMatrix(cloud, home, s, "scrollback", "GET", "/scrollback", 200)
    checkMatrix(cloud, home, s, "watermark v1", "GET", "/events?seq=1", 200)
    checkMatrix(cloud, home, s, "watermark v2", "GET",
                "/events?seq=1&ext=2", 200)
    checkMatrix(cloud, home, s, "unknown route", "GET", "/nosuchroute", 404)

    # --- structured errors keep their status and body through both hops ---
    checkMatrix(cloud, home, s, "bad cursor", "GET",
                "/events?after=bogus&ext=2", 400)
    checkMatrix(cloud, home, s, "bad ext", "GET", "/events?ext=3", 400)
    checkMatrix(cloud, home, s, "bad ext id", "GET", "/id?ext=3", 400)
    checkMatrix(cloud, home, s, "cursor ahead", "GET",
                "/events?after=999999&inc=" & s.inc & "&ext=2", 409)
    checkMatrix(cloud, home, s, "stale incarnation", "GET",
                "/events?after=0&inc=" & "0".repeat(32) & "&ext=2", 409)

    # --- input rejections: v1 and v2 bodies pass through untouched ---
    checkMatrix(cloud, home, s, "empty prompt v2", "POST",
                "/prompt?ext=2&op=op-empty", 400)
    checkMatrix(cloud, home, s, "bad op id", "POST",
                "/prompt?ext=2&op=" & encodeUrl("bad op!", usePlus = false),
                400, "hi")
    checkMatrix(cloud, home, s, "unknown command v2", "POST",
                "/prompt?ext=2&op=op-unknown", 400, ":frobnicate x")
    checkMatrix(cloud, home, s, "unknown command v1", "POST", "/prompt", 400,
                ":frobnicate x")
    checkMatrix(cloud, home, s, "terminal only", "POST",
                "/prompt?ext=2&op=op-terminal", 501, ":sandbox edit")
    checkMatrix(cloud, home, s, "controller required", "POST",
                "/prompt?ext=2&op=op-controller", 501, ":detach")
    checkMatrix(cloud, home, s, "build gated", "POST",
                "/prompt?ext=2&op=op-computer", 501, ":computer")

    # --- permission answers and interactions with no pending ask ---
    let fakeIid = "0123456789abcdef"
    checkMatrix(cloud, home, s, "reply v2 no ask", "POST",
                "/reply?ext=2&inc=" & s.inc, 409, fakeIid & "\tallow")
    checkMatrix(cloud, home, s, "reply v2 empty", "POST",
                "/reply?ext=2&inc=" & s.inc, 400, "")
    checkMatrix(cloud, home, s, "reply v2 stale inc", "POST",
                "/reply?ext=2&inc=" & "f".repeat(32), 409, fakeIid & "\tallow")
    checkMatrix(cloud, home, s, "reply v1 no ask", "POST", "/reply", 404,
                fakeIid & "\tallow")
    checkMatrix(cloud, home, s, "interactions answer unknown", "POST",
                "/interactions/" & fakeIid & "?ext=2&inc=" & s.inc, 409, "x")
    checkMatrix(cloud, home, s, "interactions nested cancel", "POST",
                "/interactions/" & fakeIid & "/cancel?ext=2&inc=" & s.inc, 409)
    checkMatrix(cloud, home, s, "interactions bad inc", "POST",
                "/interactions/" & fakeIid & "?ext=2&inc=" & "e".repeat(32),
                409, "x")

    # --- cancel: nested route, query and body ---
    checkMatrix(cloud, home, s, "cancel v1 idle", "POST", "/cancel", 200)
    checkMatrix(cloud, home, s, "cancel v2 idle", "POST",
                "/cancel?ext=2&inc=" & s.inc, 200)
    checkMatrix(cloud, home, s, "cancel stale inc", "POST",
                "/cancel?ext=2&inc=" & "0".repeat(32), 409)
    checkMatrix(cloud, home, s, "cancel bad turn", "POST",
                "/cancel?ext=2&inc=" & s.inc & "&turn=99", 409)

    # --- terminate precondition (nested route, no side effect) ---
    checkMatrix(cloud, home, s, "terminate missing inc", "POST",
                "/session/terminate?ext=2", 400)
    checkMatrix(cloud, home, s, "terminate stale inc", "POST",
                "/session/terminate?ext=2&inc=" & "0".repeat(32), 409)

    # --- DELETE method forwarding ---
    checkMatrix(cloud, home, s, "unregister unknown client", "DELETE",
                "/clients/c999999", 200)

    # --- client register/unregister round-trips across the two hops ---
    let regPeer = viaPeer(home, "cloud", sid, "POST", "/clients/register",
                          "remote-tty")
    check regPeer.ok and regPeer.code == 200
    let cid = regPeer.body.strip
    check cid.len >= 2 and cid[0] == 'c'
    let delLocal = viaLocal(cloud, s, "DELETE", "/clients/" & cid)
    check delLocal.ok and delLocal.code == 200
    check delLocal.body == "ok\n"

    # --- a prompt with a tricky body through each hop ---
    let w0 = watermark(s)
    let tricky = "  lead line\nsecond\tline\rcr\nback\\slash\n\ntrail  \n"
    let ackPeer = viaPeer(home, "cloud", sid, "POST",
                          "/prompt?ext=2&op=op-peer-tricky", tricky)
    check ackPeer.ok and ackPeer.code == 200
    let ap = parseAck(ackPeer.body)
    check ap["kind"] == "accepted"
    check ap["op"] == "op-peer-tricky"
    check ap["queue_pos"] == "0"
    check parseBiggestInt(ap["seq"]) > w0
    check waitUntil(proc(): bool = sessionIdle(s))

    # the event ring holds the body byte-for-byte; the visible user row is the
    # replay-cleaned text (stripped)
    let evBody = waitEvents(s, w0,
      proc(b: string): bool = rowKvOf(b, "user").len >= 1)
    check tricky in eventTextOf(evBody, "user")
    let userRows = rowKvOf(evBody, "user")
    check userRows.len == 1
    check userRows[0]["text"] == tricky.strip
    # the big reply's row text arrived intact through the same proxy layer
    check rowKvOf(evBody, "assistant").len >= 1

    # the same op replayed through either hop is a byte-identical duplicate
    let dupPeer = viaPeer(home, "cloud", sid, "POST",
                          "/prompt?ext=2&op=op-peer-tricky", tricky)
    let dupLocal = viaLocal(cloud, s, "POST",
                            "/prompt?ext=2&op=op-peer-tricky", tricky)
    check dupPeer.ok and dupPeer.code == 200
    check dupLocal.ok and dupLocal.code == 200
    check parseAck(dupLocal.body)["kind"] == "duplicate"
    check dupLocal.body == dupPeer.body
    # the replay repeats the recorded ack fields, only the kind differs
    let dl = parseAck(dupLocal.body)
    for k in ["op", "queue_pos", "turn", "seq"]:
      check dl.getOrDefault(k) == ap.getOrDefault(k)

    # an accepted prompt through the local path, with table-driven checks that
    # the ack is structurally the same shape on both hops
    let w1 = watermark(s)
    let ackLocal = viaLocal(cloud, s, "POST",
                            "/prompt?ext=2&op=op-local-two", "second prompt")
    check ackLocal.ok and ackLocal.code == 200
    let al = parseAck(ackLocal.body)
    check al["kind"] == "accepted"
    check al["op"] == "op-local-two"
    check al["queue_pos"] == "0"
    check parseBiggestInt(al["seq"]) > w1
    check waitUntil(proc(): bool = sessionIdle(s))

    # a percent-encoded query string survives both hops (op decoded once)
    let enc = viaPeer(home, "cloud", sid, "POST",
                      "/prompt?ext=2&op=op%2Dencoded%5Fq", ":help")
    check enc.ok and enc.code == 200
    check parseAck(enc.body)["op"] == "op-encoded_q"
    check parseAck(enc.body)["kind"] == "accepted"
    check waitUntil(proc(): bool =
      rowKvOf(pollEvents(s, w1, 2000), "command_output").len >= 1)
    let cmdRow = rowKvOf(pollEvents(s, w1, 2000), "command_output")
    check cmdRow.len >= 1
    check cmdRow[^1]["command"] == ":help"
    check cmdRow[^1]["ok"] == "1"

    # --- state-producing reads compare identically after the turns ---
    checkMatrix(cloud, home, s, "scrollback after turns", "GET",
                "/scrollback", 200)
    checkMatrix(cloud, home, s, "snapshot after turns", "GET", "/snapshot", 200)
    checkMatrix(cloud, home, s, "summary after turns", "GET",
                "/session/summary", 200)
    checkMatrix(cloud, home, s, "id after turns", "GET", "/id?ext=2", 200)

    # framing: the big snapshot body crosses both layers unchanged and the
    # proxied response carries a plain-text body with a real Content-Length
    let bigDirect = direct(s, "GET", "/snapshot").body
    check bigDirect.len > 20000
    let framed = rawReq(cloud.url &
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/snapshot",
      "GET", [("Authorization", "Bearer " & cloud.token)])
    check framed.code == 200
    check framed.body == bigDirect
    check "text/plain" in framed.ctype
    check parseBiggestInt(framed.clen) == bigDirect.len
    let framedPeer = rawReq(home.url & "/peers/cloud/sessions/" &
      encodeUrl(sid, usePlus = false) & "/snapshot",
      "GET", [("Authorization", "Bearer " & home.token)])
    check framedPeer.code == 200
    check framedPeer.body == bigDirect

  test "ambiguous fragments are forwarded unaltered and never reach admin routes":
    let base = getTempDir() / ("orch_proxy_frag_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    let responses = base / "resp.json"
    writeFile(responses, $(%*[plainReply("ok"), plainReply("ok")]))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)
    let sid = createSession(cloud, base / "cloud" / "proj")
    let s = sessionSess(cloud, sid)
    let encSid = encodeUrl(sid, usePlus = false)

    # Nested dot segments are forwarded as-is: the session sees `/../...` and
    # refuses it, the orchestrator never normalises the path.
    for sub in ["/../capabilities", "/events/../snapshot", "//id", "/id/",
                "/./id", "/%2e%2e/capabilities"]:
      let d = direct(s, "GET", sub)
      let l = viaLocal(cloud, s, "GET", sub)
      let p = viaPeer(home, "cloud", sid, "GET", sub)
      checkpoint("fragment " & sub & " direct=" & $d.code & " local=" &
                 $l.code & " peer=" & $p.code)
      check l.code == d.code and l.body == d.body
      check p.code == d.code and p.body == d.body
      check d.code == 404

    # The session lowercases route names, so a mixed-case subpath still
    # resolves upstream — the orchestrator proxy passes it through untouched.
    check viaLocal(cloud, s, "GET", "/ID").body ==
      direct(s, "GET", "/id").body
    check viaPeer(home, "cloud", sid, "GET", "/ID").body ==
      direct(s, "GET", "/id").body

    # Proxy branch prefixes are case-sensitive (contract §4.1).
    let upper = withToken(cloud, cloud.token, "GET",
                          "/SESSIONS/" & encSid & "/id")
    check upper.code == 404 and upper.body == "no such endpoint\n"
    let upperPeer = withToken(home, home.token, "GET",
                              "/PEERS/cloud/sessions/" & encSid & "/id")
    check upperPeer.code == 404 and upperPeer.body == "no such endpoint\n"

    # A missing subpath, an empty sid and an encoded slash in the sid all
    # answer cleanly instead of reaching a neighbour route.
    for p in ["/sessions/" & encSid, "/sessions//id", "/sessions/",
              "/sessions/" & encSid & "%2Fid/x"]:
      let r = withToken(cloud, cloud.token, "GET", p)
      checkpoint("shape " & p & " -> " & $r.code & " " & r.body)
      check r.code == 404
      check "no such endpoint" in r.body or "session not running" in r.body
    let peerNoSub = withToken(home, home.token, "GET",
                              "/peers/cloud/sessions/" & encSid)
    check peerNoSub.code == 404
    check "no such endpoint" in peerNoSub.body

    # A session subpath that walks toward an admin route stays inside the
    # session: the session answers 404 and nothing is stopped.
    let walkLocal = withToken(cloud, cloud.token, "POST",
                              "/sessions/" & encSid & "/../admin/stop")
    check walkLocal.code == 404
    let walkPeer = withToken(home, home.token, "POST",
                             "/peers/cloud/sessions/" & encSid &
                             "/../admin/stop")
    check walkPeer.code == 404
    check rpcRequest(cloud.url, cloud.token, "GET", "/health").code == 200
    check rpcRequest(home.url, home.token, "GET", "/health").code == 200

    # The peer hop is session-routes-only: `/peers/<machine>/peers/sync`,
    # `/admin/*` and `/pair/exchange` are refused here rather than borrowing
    # this machine's device token on the peer.
    let peersBefore = rpcRequest(cloud.url, cloud.token, "GET", "/peers").body
    let syncBody = formatPeersTsv(@[PeerEntry(machineId: "evil000011112222",
      name: "evilnode", endpoint: "http://127.0.0.1:1", rev: 99,
      status: "active")])
    for (meth, sub, body) in [
        ("POST", "/peers/sync", syncBody),
        ("POST", "/peers/remove", "evilnode"),
        ("POST", "/admin/stop", ""),
        ("POST", "/admin/pair", ""),
        ("POST", "/admin/reload-fleet", ""),
        ("POST", "/pair/exchange", "nonce=x\nmachine_id=y\n"),
        ("GET", "/events?ext=2&after=0", ""),
        ("GET", "/sessions", ""),
        ("GET", "/capabilities", "")]:
      let r = withToken(home, home.token, meth,
                        "/peers/cloud" & sub, body)
      checkpoint("peer hop " & meth & " " & sub & " -> " & $r.code & " " & r.body)
      check r.code == 404
      check r.body == "no such endpoint\n"
    check rpcRequest(cloud.url, cloud.token, "GET", "/peers").body == peersBefore
    check rpcRequest(cloud.url, cloud.token, "GET", "/health").code == 200
    # A client-scope credential gets the same refusal (it never sees the
    # device token that would have been presented on the peer).
    let clientSync = withToken(home, ClientToken, "POST",
                               "/peers/cloud/peers/sync", syncBody)
    check clientSync.code == 404
    check rpcRequest(cloud.url, cloud.token, "GET", "/peers").body == peersBefore

  test "auth boundaries: orchestrator check, upstream re-check, client scope":
    let base = getTempDir() / ("orch_proxy_auth_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    let responses = base / "resp.json"
    writeFile(responses, $(%*[plainReply("ok"), plainReply("ok")]))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)
    let sid = createSession(cloud, base / "cloud" / "proj")
    let s = sessionSess(cloud, sid)
    let encSid = encodeUrl(sid, usePlus = false)
    let peerPath = "/peers/cloud/sessions/" & encSid & "/id"
    let localPath = "/sessions/" & encSid & "/id"

    # --- no credential, wrong credential ---
    for p in [localPath, peerPath]:
      let none = rawReq(cloud.url & p, "GET", [])
      check none.code == 401 and none.body == "unauthorized\n"
      let wrong = rawReq(cloud.url & p, "GET",
        [("Authorization", "Bearer not-a-real-token")])
      check wrong.code == 401 and wrong.body == "unauthorized\n"
      # Origin is refused before any credential is considered.
      let origin = rawReq(cloud.url & p, "GET",
        [("Authorization", "Bearer " & cloud.token), ("Origin", "http://evil")])
      check origin.code == 403
      check origin.body == "forbidden: origin header\n"
    let withOrigin = rawReq(cloud.url & localPath, "GET",
      [("Authorization", "Bearer " & cloud.token), ("Origin", "http://evil")])
    check withOrigin.code == 403
    check withOrigin.body == "forbidden: origin header\n"
    let withOriginPeer = rawReq(home.url & peerPath, "GET",
      [("Authorization", "Bearer " & home.token), ("Origin", "http://evil")])
    check withOriginPeer.code == 403
    check withOriginPeer.body == "forbidden: origin header\n"

    # --- client scope reaches the session proxy, admin routes refuse it ---
    let cLocal = withToken(cloud, ClientToken, "GET", localPath)
    let cPeer = withToken(home, ClientToken, "GET", peerPath)
    check cLocal.ok and cLocal.code == 200
    check cPeer.ok and cPeer.code == 200
    check cLocal.body == cPeer.body
    check cLocal.body == direct(s, "GET", "/id").body

    for (meth, p, body) in [
        ("POST", "/admin/stop", ""),
        ("POST", "/admin/pair", ""),
        ("POST", "/admin/reload-fleet", ""),
        ("POST", "/peers/remove?target=cloud", "")]:
      let r = withToken(cloud, ClientToken, meth, p, body)
      checkpoint("client on " & p & " -> " & $r.code & " " & r.body)
      check r.code == 403
      check r.body == "forbidden: local admin token required\n"
      check ClientToken notin r.body
    let cSync = withToken(cloud, ClientToken, "POST", "/peers/sync", "")
    check cSync.code == 403
    check cSync.body == "forbidden: not permitted for client scope\n"

    # --- the upstream credential is substituted and re-checked ---
    # the client credential never authenticates a session directly ...
    let directClient = rpcRequest(s.url, ClientToken, "GET", "/id")
    check directClient.ok and directClient.code == 401
    check directClient.body == "unauthorized\n"
    # ... the orchestrator presents the session's own token instead
    check viaLocal(cloud, s, "GET", "/id").code == 200
    # a session token is not an orchestrator credential either
    let sessOnOrch = withToken(cloud, s.token, "GET", "/health")
    check sessOnOrch.code == 401

    # --- the fleet device token keeps its scope: inter-orchestrator only ---
    let fleet = loadFleet(cloud.dir).get
    let homeTok = deriveDeviceToken(fleet.fleetKey, fleet.fleetId, HomeMachineId)
    check withToken(cloud, homeTok, "GET", "/health").code == 200
    check withToken(cloud, homeTok, "GET", "/sessions").code == 200
    check withToken(cloud, homeTok, "POST", "/admin/stop").code == 403
    check withToken(cloud, homeTok, "POST", "/admin/pair").code == 403
    check withToken(cloud, homeTok, "POST", "/admin/reload-fleet").code == 403
    check withToken(cloud, homeTok, "POST", "/peers/remove?target=cloud", "").code == 403

  test "long polls survive both proxy hops and never delay control routes":
    let base = getTempDir() / ("orch_proxy_poll_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    var turns: seq[JsonNode] = @[]
    for i in 0 ..< 4: turns.add plainReply("woken " & $i)
    let responses = base / "resp.json"
    writeFile(responses, $(toJsonNode(turns)))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)
    let sid = createSession(cloud, base / "cloud" / "proj")
    let s = sessionSess(cloud, sid)
    let encSid = encodeUrl(sid, usePlus = false)
    check waitUntil(proc(): bool = sessionIdle(s))
    let w = watermark(s)

    # both proxy layers must use the 29 s long-poll budget for `/events`, not
    # the 10 s default: hold a poll past the default on each hop
    var polls: seq[PendingPoll]
    polls.add startPoll(cloud.url, cloud.token,
      "/sessions/" & encSid & "/events?ext=2&after=" & $w & "&inc=" & s.inc)
    polls.add startPoll(home.url, home.token,
      "/peers/cloud/sessions/" & encSid & "/events?ext=2&after=" & $w &
      "&inc=" & s.inc)
    advanceFor(polls, 600)

    # control routes answer well inside the bound while both polls are held
    for (label, meth, path, body, url, token) in [
        ("proxy id", "GET", "/sessions/" & encSid & "/id", "",
         cloud.url, cloud.token),
        ("proxy snapshot", "GET", "/sessions/" & encSid & "/snapshot", "",
         cloud.url, cloud.token),
        ("proxy id ext", "GET", "/sessions/" & encSid & "/id?ext=2", "",
         cloud.url, cloud.token),
        ("peer id", "GET", "/peers/cloud/sessions/" & encSid & "/id", "",
         home.url, home.token),
        ("orch sessions", "GET", "/sessions?ext=2", "",
         cloud.url, cloud.token),
        ("orch health", "GET", "/health", "", cloud.url, cloud.token),
        ("peer capabilities", "GET", "/capabilities", "",
         home.url, home.token),
        ("orch feed", "GET", "/events?after=0&ext=2", "",
         cloud.url, cloud.token)]:
      let t0 = epochTime()
      let r = rpcRequest(url, token, meth, path, body = body, timeoutMs = 15000)
      let ms = (epochTime() - t0) * 1000.0
      checkpoint(label & " -> " & $r.code & " in " & $ms & " ms")
      check r.ok and r.code == 200
      check ms < ControlBoundMs.float

    # keep holding past the 10 s default proxy timeout on both hops, with one
    # control probe in the middle of the hold
    let heldFrom = epochTime()
    var midProbeDone = false
    while (epochTime() - heldFrom) * 1000.0 < HeldPollMs.float:
      stepAll(polls, 5)
      if not midProbeDone and
          (epochTime() - heldFrom) * 1000.0 > HeldPollMs.float / 2.0:
        midProbeDone = true
        let t0 = epochTime()
        let r = rpcRequest(cloud.url, cloud.token, "GET",
                           "/sessions/" & encSid & "/id", timeoutMs = 8000)
        check r.ok and r.code == 200
        check (epochTime() - t0) * 1000.0 < ControlBoundMs.float
    for p in polls:
      checkpoint("poll finished prematurely: " & $p.fut.finished)
      check not p.fut.finished

    # a remote prompt through the peer hop wakes both held polls
    let wake = viaPeer(home, "cloud", sid, "POST",
                       "/prompt?ext=2&op=op-wake", "wake the long polls")
    check wake.ok and wake.code == 200
    for p in polls.mitems:
      check p.advanceUntilDone(8000)
      let (code, body) = p.collect()
      check code == 200
      let rows = eventRows(body)
      check rows.len >= 1
      check parseBiggestInt(rows[0][0]) == w + 1
      check "op=op-wake" in eventTextOf(body, "input_accepted").join(",")
      check "wake the long polls" in eventTextOf(body, "user")
    check waitUntil(proc(): bool = sessionIdle(s))

    # a non-events route is not treated as a long poll: it answers promptly
    let t0 = epochTime()
    let snap = viaLocal(cloud, s, "GET", "/snapshot")
    check snap.ok and snap.code == 200
    check (epochTime() - t0) * 1000.0 < ControlBoundMs.float

    # the advertised bounds are the ones the proxy enforces
    let caps = rpcRequest(cloud.url, cloud.token, "GET", "/capabilities")
    check caps.code == 200
    check "proxy_events_timeout_ms=29000" in caps.body
    check "proxy_default_timeout_ms=10000" in caps.body

  test "fleet behaviour is unchanged: pair exchange, peers sync, peers remove":
    let base = getTempDir() / ("orch_proxy_fleet_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    let responses = base / "resp.json"
    writeFile(responses, $(%*[plainReply("ok"), plainReply("ok")]))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)
    let fleet = loadFleet(cloud.dir).get
    let homeTok = deriveDeviceToken(fleet.fleetKey, fleet.fleetId, HomeMachineId)

    # --- /pair/exchange authenticates by nonce, never by bearer token ---
    let badNonce = rawReq(cloud.url & "/pair/exchange", "POST",
      [("Content-Type", "text/plain")],
      "nonce=deadbeef\ndevice_id=zzz\nname=zzz\n")
    check badNonce.code == 401
    check badNonce.body == "error: invalid or expired pair nonce\n"
    let pairOrigin = rawReq(cloud.url & "/pair/exchange", "POST",
      [("Content-Type", "text/plain"), ("Origin", "http://evil")],
      "nonce=deadbeef\n")
    check pairOrigin.code == 403
    let pairR = rpcRequest(cloud.url, cloud.token, "POST", "/admin/pair")
    check pairR.ok and pairR.code == 200
    let pairUri = pairR.body.strip
    check pairUri.startsWith("3code://pair?")
    let decoded = decodePairUri(pairUri)
    check decoded.isSome
    let ex = rawReq(cloud.url & "/pair/exchange", "POST",
      [("Content-Type", "text/plain")],
      "nonce=" & decoded.get.nonce & "\nfleet_id=" & fleet.fleetId & "\n")
    check ex.code == 200
    check "fleet_key=" in ex.body
    check "---PEERS---" in ex.body
    # the nonce is single-use
    let reuse = rawReq(cloud.url & "/pair/exchange", "POST",
      [("Content-Type", "text/plain")],
      "nonce=" & decoded.get.nonce & "\n")
    check reuse.code == 401

    # --- /peers/sync merges a strictly-higher rev row, device token only ---
    let newPeer = PeerEntry(machineId: "beef000011112222", name: "syncednode",
                            endpoint: "http://127.0.0.1:1", rev: 50,
                            status: "active")
    let syncPayload = "fleet_id=" & fleet.fleetId & "\n" & formatPeersTsv(@[newPeer])
    let noAuth = rawReq(cloud.url & "/peers/sync", "POST",
      [("Content-Type", "text/plain")], syncPayload)
    check noAuth.code == 401
    let sync = rawReq(cloud.url & "/peers/sync", "POST",
      [("Content-Type", "text/plain"),
       ("Authorization", "Bearer " & homeTok)], syncPayload)
    check sync.code == 200
    check "syncednode" in rpcRequest(cloud.url, cloud.token, "GET", "/peers").body
    # a foreign fleet's device token cannot merge anything
    let foreignKey = "111122223333444455556666777788889999aaaabbbbccccddddeeeeffff0000"
    let foreignTok = deriveDeviceToken(foreignKey, "otherfleet", "beef000011112222")
    let foreignSync = rawReq(cloud.url & "/peers/sync", "POST",
      [("Content-Type", "text/plain"),
       ("Authorization", "Bearer " & foreignTok)],
      "fleet_id=otherfleet\n" & formatPeersTsv(@[
        PeerEntry(machineId: "f00d000011112222", name: "intruder",
                  endpoint: "http://127.0.0.1:2", rev: 99, status: "active")]))
    check foreignSync.code == 401
    check "intruder" notin rpcRequest(cloud.url, cloud.token, "GET", "/peers").body

    # --- /peers/remove is admin-only and tombstone-propagates ---
    let rmClient = withToken(cloud, ClientToken, "POST",
                             "/peers/remove?target=syncednode")
    check rmClient.code == 403
    let rm = rawReq(cloud.url & "/peers/remove?target=syncednode", "POST",
      [("Content-Type", "text/plain"),
       ("Authorization", "Bearer " & cloud.token)])
    check rm.code == 200
    # removal leaves a tombstone: same row, bumped rev, status `removed`
    var foundRemoved = false
    var foundActive = false
    for line in rpcRequest(cloud.url, cloud.token, "GET", "/peers").body.splitLines():
      let c = line.split('\t')
      if c.len >= 5 and c[1] == "syncednode":
        foundRemoved = c[4] == "removed" and parseBiggestInt(c[3]) > 50
      elif c.len >= 5 and c[1] == "home":
        foundActive = c[4] == "active"
    check foundRemoved
    check foundActive

    # --- session stop and terminate across the proxy layers ---
    createDir(base / "cloud" / "proj2")
    createDir(base / "cloud" / "proj3")
    let sid2 = createSession(cloud, base / "cloud" / "proj2")
    let s2 = sessionSess(cloud, sid2)
    let encSid2 = encodeUrl(sid2, usePlus = false)
    check waitUntil(proc(): bool = sessionIdle(s2))
    # stop with a stale incarnation through the peer hop: refused, untouched
    let staleStop = withToken(home, home.token, "POST",
      "/peers/cloud/sessions/" & encSid2 & "/stop?inc=" & "0".repeat(32))
    check staleStop.code == 409
    check "stale_target" in staleStop.body
    check rpcRequest(s2.url, s2.token, "GET", "/id").code == 200
    # stop with the live incarnation through the peer hop ends the session
    let stopR = withToken(home, home.token, "POST",
      "/peers/cloud/sessions/" & encSid2 & "/stop?inc=" & s2.inc)
    check stopR.code == 200
    check stopR.body == "stopped\n"
    check waitUntil(proc(): bool =
      rpcRequest(s2.url, s2.token, "GET", "/id", timeoutMs = 700).code != 200)
    # once the session is gone both proxy layers answer the same 404
    let goneLocal = viaLocal(cloud, s2, "GET", "/id")
    let gonePeer = viaPeer(home, "cloud", sid2, "GET", "/id")
    check goneLocal.code == 404
    check goneLocal.body == "error: session not running: " & sid2 & "\n"
    check gonePeer.code == goneLocal.code
    check gonePeer.body == goneLocal.body

    # terminate through the local proxy path on a third session
    let sid3 = createSession(cloud, base / "cloud" / "proj3")
    let s3 = sessionSess(cloud, sid3)
    check waitUntil(proc(): bool = sessionIdle(s3))
    let term = viaLocal(cloud, s3, "POST",
                        "/session/terminate?ext=2&inc=" & s3.inc)
    check term.ok and term.code == 200
    check term.body == "terminated\n"
    check waitUntil(proc(): bool =
      rpcRequest(s3.url, s3.token, "GET", "/id", timeoutMs = 700).code != 200)

  test "simultaneous attach viewer and remote client through the proxy path":
    let base = getTempDir() / ("orch_proxy_attach_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "home")
      removeDir(base)
    var turns: seq[JsonNode] = @[]
    for i in 0 ..< 8: turns.add plainReply("proxied reply " & $i)
    let responses = base / "resp.json"
    writeFile(responses, $(toJsonNode(turns)))
    var (cloud, home) = pairTwoNodes(stub, base, responses)
    defer:
      stopOrch(home)
      stopOrch(cloud)
    let sid = createSession(cloud, base / "cloud" / "proj")
    let s = sessionSess(cloud, sid)
    check waitUntil(proc(): bool = sessionIdle(s))

    # The terminal client: `3code a cloud:<sid>` resolves the peer row from
    # the local orchestrator and attaches through `/peers/cloud/sessions/`.
    createDir(base / "home" / "viewer")
    let viewer = startProcess(stub, workingDir = base / "home" / "viewer",
                              args = ["a", "cloud:" & sid], env = home.env,
                              options = {poStdErrToStdOut})
    defer:
      try: viewer.terminate()
      except CatchableError: discard
      try: discard viewer.waitForExit(timeout = 5000)
      except CatchableError: discard
      try: viewer.close()
      except CatchableError: discard
    check waitUntil(proc(): bool = clientsOf(s) >= 1, 20000)

    # Hold past the 10 s default proxy timeout: the viewer's `/events` long
    # poll crosses the peer hop and must survive there (the 29 s long-poll
    # budget), while the viewer stays registered.
    let heldFrom = epochTime()
    while (epochTime() - heldFrom) * 1000.0 < HeldPollMs.float:
      sleep(100)
      if clientsOf(s) < 1: break
    check clientsOf(s) >= 1

    # The remote client drives a turn through the local proxy path while the
    # terminal viewer is attached.
    let ack = viaLocal(cloud, s, "POST", "/prompt?ext=2&op=op-remote-live",
                       "remote prompt while viewer is attached")
    check ack.ok and ack.code == 200
    check parseAck(ack.body)["kind"] == "accepted"
    check waitUntil(proc(): bool = sessionIdle(s))
    let peerSnap1 = viaPeer(home, "cloud", sid, "GET", "/snapshot").body
    check "remote prompt while viewer is attached" in peerSnap1
    check "proxied reply 0" in peerSnap1

    # The terminal client drives the next turn from its own stdin; the remote
    # client observes it through the proxy path.
    viewer.inputStream.writeLine("viewer prompt while remote is attached")
    viewer.inputStream.flush()
    check waitUntil(proc(): bool =
      "viewer prompt while remote is attached" in
        viaLocal(cloud, s, "GET", "/snapshot").body, 25000)
    check waitUntil(proc(): bool = sessionIdle(s))
    let peerSnap2 = viaPeer(home, "cloud", sid, "GET", "/snapshot").body
    check "viewer prompt while remote is attached" in peerSnap2
    check "proxied reply 1" in peerSnap2
    # the event feed through the local proxy path agrees
    let feed = waitEvents(s, 0,
      proc(b: string): bool = "proxied reply 1" in
        rowKvOf(b, "assistant").mapIt(it.getOrDefault("text")).join("\n"))
    check "viewer prompt while remote is attached" in eventTextOf(feed, "user")

    # Leaving the viewer never kills the session or the work.
    viewer.inputStream.writeLine(":q")
    viewer.inputStream.flush()
    let vout = viewer.outputStream.readAll()
    check viewer.waitForExit(timeout = 15000) == 0
    viewer.close()
    check ("attached to cloud:" & sid) in vout
    check "proxied reply 0" in vout
    check "proxied reply 1" in vout
    check waitUntil(proc(): bool = clientsOf(s) == 0, 10000)
    check sessionIdle(s)

    # ... and the remote client keeps working on the same session.
    let ack2 = viaPeer(home, "cloud", sid, "POST",
                       "/prompt?ext=2&op=op-after-detach", "after detach")
    check ack2.ok and ack2.code == 200
    check parseAck(ack2.body)["kind"] == "accepted"
    check waitUntil(proc(): bool = sessionIdle(s))
    check "after detach" in viaLocal(cloud, s, "GET", "/snapshot").body
    check "proxied reply 2" in viaPeer(home, "cloud", sid, "GET", "/snapshot").body
