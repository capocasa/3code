discard """
  action: run
  disabled: "win"
"""
## Orchestrator feed cursor semantics (docs/remote-frontend.md §5.3, §6.4) and
## switching between a session subscription and the orchestrator-wide feed:
##   - bounded 200-row retention, `expired_cursor` with oldest/latest seq
##   - `wait=` makes `/events?ext=2` a long poll (absent/0 stays non-blocking)
##   - a blocked orchestrator poll never delays orchestrator control routes
##   - `/admin/stop` interrupts a blocked poll promptly
##   - a session cursor/incarnation is never valid on the orchestrator feed
import std/[asyncdispatch, httpclient, httpcore, json, options, os, osproc,
            streams, strscans, strtabs, strutils, tables, times, unittest, uri]
when defined(posix):
  import std/posix
import stub_helpers
import threecode/rpcclient

const
  OrcEventKeep = 200
  ControlBoundMs = 2000'i64

type
  OrchProc = ref object
    p: Process
    root: string
    url: string
    token: string
    inc: string
    env: StringTableRef

  PendingPoll = object
    client: AsyncHttpClient
    fut: Future[AsyncResponse]

proc localOrchInfo(root: string): tuple[endpoint, token: string] =
  let lf = root / "xdg" / "3code" / "orchestrator" / "local"
  let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
  (unescTsv(cells[0]), unescTsv(cells[1]))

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
""")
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

proc startOrch(bin, root, name: string; env: StringTableRef): OrchProc =
  new(result)
  result.root = root
  result.env = env
  result.p = startProcess(bin, workingDir = root / "proj",
                          args = ["o", "start", "--bind", "127.0.0.1:0",
                                  "--name", name],
                          env = env, options = {})
  let line = result.p.outputStream.readLine()
  var port = 0
  check line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port)
  result.url = "http://127.0.0.1:" & $port
  let info = localOrchInfo(root)
  result.token = info.token
  for line2 in rpcRequest(result.url, result.token, "GET", "/capabilities").body.splitLines():
    let cells = line2.split('\t')
    if cells.len >= 2 and cells[0] == "incarnation":
      result.inc = cells[1]

proc stopOrch(o: OrchProc) =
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
    let parsed = parseRegistryLine(readFile(f), f)
    if parsed.isSome:
      pids.add parsed.get.pid
      discard rpcPostHandoff("http://127.0.0.1:" & $parsed.get.port,
                             parsed.get.token, force = true)
  # Wait for the handed-off sessions to exit; a straggler would keep the test
  # harness's pipes open past this process, so force-kill what is left.
  for _ in 0 ..< 60:
    var alive = false
    for pid in pids:
      if pidAlive(pid): alive = true
    if not alive: return
    sleep 50
  for pid in pids:
    if pidAlive(pid):
      when defined(posix): discard kill(Pid(pid), SIGKILL)

# ---------- wire helpers ----------

proc get(url, token, path: string; timeoutMs = 20000): RpcResponse =
  rpcRequest(url, token, "GET", path, timeoutMs = timeoutMs)

proc errorCells(body: string): seq[string] =
  let cells = body.strip(chars = {'\r', '\n'}).split('\t')
  if cells.len < 2 or cells[0] != "error": return @[]
  cells

proc kvOf(cells: seq[string]; key: string): string =
  for c in cells:
    let eq = c.find('=')
    if eq > 0 and c[0 ..< eq] == key: return c[eq + 1 .. ^1]

proc seqsOf(body: string): seq[int64] =
  for line in body.splitLines():
    if line.len == 0: continue
    let tab = line.find('\t')
    if tab <= 0: continue
    result.add parseBiggestInt(line[0 ..< tab])

proc kindsOf(body: string): seq[string] =
  for line in body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    if cells.len >= 3: result.add cells[1]

proc seqContiguous(s: seq[int64]; firstSeq: int64): bool =
  for i, v in s:
    if v != firstSeq + i.int64: return false
  true

proc feedAfter(o: OrchProc; after: int64): seq[int64] =
  let r = get(o.url, o.token, "/events?after=" & $after & "&ext=2")
  check r.code == 200
  seqsOf(r.body)

proc reloadFleet(o: OrchProc) =
  let r = rpcRequest(o.url, o.token, "POST", "/admin/reload-fleet")
  check r.ok and r.code == 200

proc startPoll(url, token, path: string): PendingPoll =
  result.client = newAsyncHttpClient()
  result.client.timeout = 30000
  result.fut = result.client.request(url & path, httpMethod = HttpGet,
    headers = newHttpHeaders({"Authorization": "Bearer " & token}))

proc step(p: var PendingPoll; ms = 5) =
  if not p.fut.finished:
    poll(ms)

proc isDone(p: PendingPoll): bool = p.fut.finished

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

proc answerOf(p: var PendingPoll): tuple[code: int, body: string] =
  try:
    result = p.collect()
  except CatchableError:
    result = (-1, "")

suite "orchestrator feed cursor (cursor_v2)":
  let stub = ensureStubBinary()

  test "feed cursor rules, retention expiry and the wait long poll":
    let base = getTempDir() / ("orch_events_cursor_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      removeDir(base)
    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "feed", resp)
    var o = startOrch(stub, root, "feednode", env)
    defer: stopOrch(o)

    # Capability discovery advertises cursor_v2 on the orchestrator scope.
    let caps = get(o.url, o.token, "/capabilities")
    check caps.code == 200
    check "cursor_v2" in caps.body
    check o.inc.len == 32

    # v2 without `wait` is non-blocking (today's behaviour).
    let empty = get(o.url, o.token, "/events?after=0&ext=2")
    check empty.code == 200
    check empty.body.len == 0

    # Malformed cursor, bad wait, bad ext.
    let badCursor = get(o.url, o.token, "/events?after=abc&ext=2")
    check badCursor.code == 400
    check errorCells(badCursor.body)[1] == "invalid_input"
    check kvOf(errorCells(badCursor.body), "reason") == "cursor"
    let badWait = get(o.url, o.token, "/events?after=0&ext=2&wait=abc")
    check badWait.code == 400
    check kvOf(errorCells(badWait.body), "reason") == "wait"
    let badExt = get(o.url, o.token, "/events?after=0&ext=3")
    check badExt.code == 400
    check errorCells(badExt.body)[1] == "not_supported"

    # Wrong incarnation names the orchestrator's own.
    let staleInc = get(o.url, o.token,
      "/events?after=0&ext=2&inc=0123456789abcdef0123456789abcdef")
    check staleInc.code == 409
    check errorCells(staleInc.body)[1] == "stale_target"
    check kvOf(errorCells(staleInc.body), "current_inc") == o.inc

    # A cursor ahead of the watermark is rejected, not silently empty.
    let ahead = get(o.url, o.token, "/events?after=99999&ext=2")
    check ahead.code == 409
    check kvOf(errorCells(ahead.body), "reason") == "cursor_ahead"

    # v1 keeps its non-blocking, junk-tolerant wire behaviour.
    let v1 = get(o.url, o.token, "/events?after=abc")
    check v1.code == 200

    # Push more than the 200-row retention with real feed events.
    let before = feedAfter(o, 0)
    let w0 = if before.len > 0: before[^1] else: 0'i64
    for _ in 0 ..< OrcEventKeep + 5: reloadFleet(o)
    # The whole retained window is reachable from the cursor just below it.
    var all: seq[int64]
    var cursor = w0 + 5
    for _ in 0 ..< 8:
      let r = get(o.url, o.token, "/events?after=" & $cursor & "&ext=2")
      if r.code == 200:
        all = seqsOf(r.body)
        break
      let cells = errorCells(r.body)
      check cells.len >= 3 and cells[1] == "expired_cursor"
      cursor = parseBiggestInt(kvOf(cells, "oldest_seq")) - 1
    check all.len == OrcEventKeep
    check seqContiguous(all, all[0])
    let oldest = all[0]
    let watermark = all[^1]
    check oldest == watermark - OrcEventKeep + 1
    check oldest > w0 + 1

    # Reconnect before expiry: any cursor inside the window replays its suffix.
    let edge = feedAfter(o, oldest - 1)
    check edge == all
    let inside = feedAfter(o, oldest + 100)
    check seqContiguous(inside, oldest + 101)
    check inside.len == OrcEventKeep - 101

    # Reconnect after expiry: `expired_cursor` with the whole window.
    let gone = get(o.url, o.token,
      "/events?after=" & $(oldest - 2) & "&ext=2")
    check gone.code == 409
    let gcells = errorCells(gone.body)
    check gcells[1] == "expired_cursor"
    check kvOf(gcells, "oldest_seq") == $oldest
    check kvOf(gcells, "latest_seq") == $watermark

    # `after=now` starts at the watermark: nothing until the next event, which
    # arrives through the long poll.
    var p = startPoll(o.url, o.token, "/events?after=now&ext=2&wait=20000&inc=" & o.inc)
    for _ in 0 ..< 40: p.step()
    check not p.isDone
    let t0 = epochTime()
    reloadFleet(o)
    check p.advanceUntilDone(5000)
    check (epochTime() - t0) * 1000.0 < 4000.0
    let (code, body) = p.collect()
    check code == 200
    check seqsOf(body) == @[watermark + 1]
    check kindsOf(body) == @["peers_changed"]

    # wait=0 is explicitly non-blocking again.
    let nb = get(o.url, o.token,
      "/events?after=" & $(watermark + 1) & "&ext=2&wait=0")
    check nb.code == 200 and nb.body.len == 0

  test "blocked feed polls do not delay orchestrator control routes":
    let base = getTempDir() / ("orch_events_conc_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer: removeDir(base)
    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "conc", resp)
    var o = startOrch(stub, root, "concnode", env)
    defer: stopOrch(o)

    var polls: seq[PendingPoll]
    polls.add startPoll(o.url, o.token, "/events?after=now&ext=2&wait=20000")
    polls.add startPoll(o.url, o.token, "/events?after=now&ext=2&wait=20000")
    for _ in 0 ..< 40:
      for p in polls.mitems: p.step()
    for p in polls: check not p.isDone

    proc timed(meth, path, body: string; expectCode: int): int64 =
      let t0 = epochTime()
      let r = rpcRequest(o.url, o.token, meth, path, body = body,
                         timeoutMs = 10000)
      result = int64((epochTime() - t0) * 1000.0)
      check r.ok
      check r.code == expectCode

    check timed("GET", "/health", "", 200) < ControlBoundMs
    check timed("GET", "/capabilities", "", 200) < ControlBoundMs
    check timed("GET", "/sessions", "", 200) < ControlBoundMs
    check timed("GET", "/events?after=now&ext=2", "", 200) < ControlBoundMs
    check timed("POST", "/admin/pair", "", 200) < ControlBoundMs
    for p in polls: check not p.isDone

    # One event releases every blocked poll.
    reloadFleet(o)
    for p in polls.mitems:
      check p.advanceUntilDone(5000)
      let (code, body) = p.collect()
      check code == 200
      check seqsOf(body).len == 1

  test "/admin/stop interrupts a blocked feed poll":
    let base = getTempDir() / ("orch_events_stop_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer: removeDir(base)
    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "stop", resp)
    var o = startOrch(stub, root, "stopnode", env)
    defer: stopOrch(o)

    var p = startPoll(o.url, o.token, "/events?after=now&ext=2&wait=25000")
    for _ in 0 ..< 40: p.step()
    check not p.isDone
    let t0 = epochTime()
    let stop = rpcRequest(o.url, o.token, "POST", "/admin/stop")
    check stop.ok and stop.code == 200
    check p.advanceUntilDone(5000)
    check (epochTime() - t0) * 1000.0 < 4000.0
    let (code, body) = p.answerOf()
    # Either a clean empty answer (the shutdown flag was seen) or a closed
    # connection as the daemon exits; never a 25 s hang, never partial rows.
    check body.len == 0 or code != 200

  test "switching subscription: selected session <-> orchestrator-wide feed":
    let base = getTempDir() / ("orch_events_switch_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "switch")
      removeDir(base)
    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "one",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "two",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "switch", resp)
    var o = startOrch(stub, root, "switchnode", env)
    defer: stopOrch(o)

    # A live session behind the orchestrator, addressed through its proxy path.
    let created = rpcRequest(o.url, o.token, "POST",
                             "/sessions/new?dir=" & encodeUrl(root / "proj", usePlus = false),
                             timeoutMs = 20000)
    check created.ok and created.code == 200
    let sid = created.body.strip
    check sid.len > 0
    let sessionBase = o.url & "/sessions/" & sid

    # Session scope: its own incarnation and its own event cursor space.
    var sessionInc = ""
    var sessionWm0 = -1'i64
    for _ in 0 ..< 100:
      let r = get(sessionBase, o.token, "/capabilities")
      if r.code == 200:
        for line in r.body.splitLines():
          let cells = line.split('\t')
          if cells.len >= 2 and cells[0] == "incarnation":
            sessionInc = cells[1]
        let w = get(sessionBase, o.token, "/events?seq=1&ext=2")
        if w.code == 200 and w.body.strip.len > 0:
          sessionWm0 = parseBiggestInt(w.body.strip)
          break
      sleep 50
    check sessionInc.len == 32
    check sessionInc != o.inc
    check sessionWm0 >= 0

    # The session's incarnation is not valid on the orchestrator feed.
    let cross = get(o.url, o.token,
      "/events?after=0&ext=2&inc=" & sessionInc)
    check cross.code == 409
    check errorCells(cross.body)[1] == "stale_target"
    check kvOf(errorCells(cross.body), "current_inc") == o.inc
    # ... and the orchestrator's incarnation is not valid on the session feed.
    let crossBack = get(sessionBase, o.token,
      "/events?after=0&ext=2&inc=" & o.inc)
    check crossBack.code == 409
    check errorCells(crossBack.body)[1] == "stale_target"
    check kvOf(errorCells(crossBack.body), "current_inc") == sessionInc

    # Proxied cursor errors keep their status and body.
    let proxiedBad = get(sessionBase, o.token, "/events?after=abc&ext=2")
    check proxiedBad.code == 400
    check errorCells(proxiedBad.body)[1] == "invalid_input"

    # Subscribe to the session (blocked poll through the proxy), then switch
    # the subscription to the orchestrator-wide feed while events arrive.
    var sessionPoll = startPoll(sessionBase, o.token,
      "/events?after=" & $sessionWm0 & "&ext=2&inc=" & sessionInc)
    for _ in 0 ..< 20: sessionPoll.step()
    check not sessionPoll.isDone
    let orchStart = feedAfter(o, 0)
    let orchCursor = if orchStart.len > 0: orchStart[^1] else: 0'i64
    var orchPoll = startPoll(o.url, o.token,
      "/events?after=" & $orchCursor & "&ext=2&wait=20000&inc=" & o.inc)
    for _ in 0 ..< 20: orchPoll.step()
    check not orchPoll.isDone

    # Events arrive on the session while the orchestrator feed also advances.
    check rpcRequest(sessionBase, o.token, "POST", "/prompt",
                     body = "first").code == 200
    reloadFleet(o)

    check sessionPoll.advanceUntilDone(20000)
    let (scode, sbody) = sessionPoll.collect()
    check scode == 200
    let srows = seqsOf(sbody)
    check srows.len > 0
    check seqContiguous(srows, sessionWm0 + 1)
    check "user" in kindsOf(sbody)

    check orchPoll.advanceUntilDone(5000)
    let (ocode, obody) = orchPoll.collect()
    check ocode == 200
    let orows = seqsOf(obody)
    check orows.len > 0
    check seqContiguous(orows, orchCursor + 1)
    check "peers_changed" in kindsOf(obody)

    # Switch back: the orchestrator cursor never consumed session rows and the
    # session cursor never consumed feed rows. Both replay from their own
    # cursor with no gap and no duplication.
    let sessionWm1 = srows[^1]
    let sReplay = get(sessionBase, o.token,
      "/events?after=" & $sessionWm0 & "&ext=2&inc=" & sessionInc)
    check sReplay.code == 200
    check seqsOf(sReplay.body) == srows
    let oReplay = get(o.url, o.token,
      "/events?after=" & $orchCursor & "&ext=2")
    check oReplay.code == 200
    check seqsOf(oReplay.body) == orows

    # The session cursor is meaningless on the feed even when the numbers
    # happen to be in range: judged against the feed's own ring.
    let wmAsFeedCursor = get(o.url, o.token,
      "/events?after=" & $sessionWm1 & "&ext=2")
    check wmAsFeedCursor.code == 409
    check errorCells(wmAsFeedCursor.body)[1] in
      ["stale_target", "expired_cursor"]
