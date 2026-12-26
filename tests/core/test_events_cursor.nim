discard """
  disabled: "win"
"""
## Session `GET /events` cursor semantics (docs/remote-frontend.md §5.3):
## explicit cursor validation, bounded retention with `expired_cursor`, replay
## of already-delivered rows, gap detection, cursor invalidation across a
## restart (new incarnation), an interruptible long poll on shutdown, and a
## probe showing a blocked poll never delays control routes.
import std/[asyncdispatch, httpclient, httpcore, json, options, os, osproc,
            streams, strscans, strtabs, strutils, tables, times, unittest]
import stub_helpers
import threecode/rpcclient

const
  EventKeep = 2000
  FloodChunks = 1200   # two events per chunk: over one full ring
  ControlBoundMs = 2000'i64

type
  HeadlessProc = object
    url: string
    token: string
    child: Process

proc newFixture(base, name: string): string =
  result = base / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "proj")
  createDir(result / "xdg" / "3code")
  writeFile(result / "xdg" / "3code" / "config", """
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

proc writeResponses(root: string; first: JsonNode): string =
  result = root / "run" / "stub_responses.json"
  var turns = newJArray()
  turns.add first
  for _ in 0 ..< 5:
    turns.add %*{"role": "assistant", "content": "ok",
      "usage": {"promptTokens": 1, "completionTokens": 1,
                "totalTokens": 2, "cachedTokens": 0}}
  writeFile(result, $turns)

proc plainTurn(): JsonNode =
  %*{"role": "assistant", "content": "done",
     "usage": {"promptTokens": 2, "completionTokens": 1,
               "totalTokens": 3, "cachedTokens": 0}}

proc floodTurn(): JsonNode =
  ## One turn that pushes far more events than the ring retains.
  var chunks = newJArray()
  for _ in 0 ..< FloodChunks: chunks.add %"x"
  %*{"role": "assistant", "content": "x".repeat(FloodChunks),
     "contentChunks": chunks,
     "usage": {"promptTokens": 1, "completionTokens": 1,
               "totalTokens": 2, "cachedTokens": 0}}

proc startHeadless(root, stub: string; extraArgs: seq[string] = @[]):
    HeadlessProc =
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  let responses = root / "run" / "stub_responses.json"
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "proj",
                              args = @["--rpc=0"] & extraArgs, env = env,
                              options = {})
  var port = 0
  let listenLine = result.child.outputStream.readLine()
  discard listenLine.scanf("3code rpc listening on 127.0.0.1:$i", port)
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  for _ in 0 ..< 200:
    let regDir = root / "xdg" / "3code" / "rpc"
    if dirExists(regDir):
      for f in walkFiles(regDir / "*"):
        let parsed = parseRegistryLine(readFile(f), f)
        if parsed.isSome and parsed.get.port == port and
            parsed.get.token.len > 0:
          result.token = parsed.get.token
          break
    if result.token.len > 0: break
    sleep 20
  check result.token.len > 0

proc stopHeadless(hp: var HeadlessProc) =
  if hp.child == nil: return
  try: hp.child.terminate()
  except CatchableError: discard
  try: discard hp.child.waitForExit(timeout = 5000)
  except CatchableError: discard
  try: hp.child.close()
  except CatchableError: discard
  hp.child = nil

proc cleanup(base: string) =
  if dirExists(base): removeDir(base)

# ---------- wire helpers ----------

proc get(url, token, path: string; timeoutMs = 30000): RpcResponse =
  rpcRequest(url, token, "GET", path, timeoutMs = timeoutMs)

proc errorCells(body: string): seq[string] =
  ## `error \t code \t key=value ...` -> its cells, or empty when not an error.
  let cells = body.strip(chars = {'\r', '\n'}).split('\t')
  if cells.len < 2 or cells[0] != "error": return @[]
  cells

proc kvOf(cells: seq[string]; key: string): string =
  for c in cells:
    let eq = c.find('=')
    if eq > 0 and c[0 ..< eq] == key: return c[eq + 1 .. ^1]

proc capabilities(url, token: string): Table[string, string] =
  let r = get(url, token, "/capabilities")
  check r.ok and r.code == 200
  result = initTable[string, string]()
  for line in r.body.splitLines():
    if line.len == 0: continue
    let tab = line.find('\t')
    if tab > 0: result[line[0 ..< tab]] = line[tab + 1 .. ^1]

proc incarnation(url, token: string): string =
  capabilities(url, token)["incarnation"]

proc watermark(url, token, inc: string): int64 =
  let r = get(url, token, "/events?seq=1&ext=2&inc=" & inc)
  check r.ok and r.code == 200
  parseBiggestInt(r.body.strip)

proc sessionId(url, token: string): string =
  get(url, token, "/id").body.split('\t')[5]

proc stateOf(url, token: string): string =
  let cells = get(url, token, "/id").body.split('\t')
  check cells.len >= 10
  cells[7]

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
  ## `s` is exactly `firstSeq, firstSeq+1, ...`: no gap, no duplicate.
  for i, v in s:
    if v != firstSeq + i.int64: return false
  true

proc waitUntil(pred: proc(): bool {.closure.}; timeoutMs = 25000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if pred(): return true
    sleep 25
  false

proc stableWatermark(url, token, inc: string): int64 =
  ## Watermark of a settled session: two identical reads while idle.
  var prev = -1'i64
  for _ in 0 ..< 800:
    let w = watermark(url, token, inc)
    if w == prev and stateOf(url, token) == "idle": return w
    prev = w
    sleep 25
  prev

# ---------- an in-flight long poll, driven by the dispatcher ----------

type
  PendingPoll = object
    client: AsyncHttpClient
    fut: Future[AsyncResponse]
    started: float

proc startPoll(url, token, path: string; timeoutMs = 30000): PendingPoll =
  result.client = newAsyncHttpClient()
  result.client.timeout = timeoutMs
  result.started = epochTime()
  result.fut = result.client.request(url & path, httpMethod = HttpGet,
    headers = newHttpHeaders({"Authorization": "Bearer " & token}))

proc step(p: var PendingPoll; ms = 5) =
  ## Advance the event loop one slice; the pending poll progresses only here.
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
  ## Read an interrupted poll's outcome, tolerating a transport failure.
  try:
    result = p.collect()
  except CatchableError:
    result = (-1, "")

proc floodedSession(base, name, stub: string):
    tuple[hp: HeadlessProc, wm: int64, inc: string] =
  let root = newFixture(base, name)
  discard writeResponses(root, floodTurn())
  let hp = startHeadless(root, stub)
  let inc = incarnation(hp.url, hp.token)
  let pr = rpcRequest(hp.url, hp.token, "POST", "/prompt", body = "flood")
  check pr.ok and pr.code == 200
  let url = hp.url
  let token = hp.token
  discard waitUntil(proc(): bool =
    stateOf(url, token) == "idle" and
      watermark(url, token, inc) > EventKeep + 100,
    timeoutMs = 90000)
  let wm = stableWatermark(url, token, inc)
  check wm > EventKeep + 100
  result = (hp, wm, inc)

suite "session /events cursor (cursor_v2)":
  let stub = ensureStubBinary()

  test "empty stream blocks, wakes on the first event, and replays":
    let base = getTempDir() / "events_cursor_empty"
    createDir(base)
    defer: cleanup(base)
    let root = newFixture(base, "empty")
    discard writeResponses(root, plainTurn())
    var hp = startHeadless(root, stub)
    defer: stopHeadless(hp)

    let caps = capabilities(hp.url, hp.token)
    check "cursor_v2" in caps["caps"].split(',')
    let inc = caps["incarnation"]
    check inc.len == 32
    check watermark(hp.url, hp.token, inc) == 0

    # Empty stream: nothing retained, nothing new — the poll holds.
    var p = startPoll(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc)
    for _ in 0 ..< 60: p.step()
    check not p.isDone
    var pNow = startPoll(hp.url, hp.token, "/events?after=now&ext=2&inc=" & inc)
    for _ in 0 ..< 20: pNow.step()
    check not pNow.isDone

    # The first event wakes both polls.
    check rpcRequest(hp.url, hp.token, "POST", "/prompt", body = "hello").code == 200
    check p.advanceUntilDone(15000)
    let (code, body) = p.collect()
    check code == 200
    let got = seqsOf(body)
    check got.len > 0
    check seqContiguous(got, 1)
    check "user" in kindsOf(body)
    check pNow.advanceUntilDone(15000)

    # Settle, then the retained stream is a fixed, replayable set.
    discard waitUntil(proc(): bool =
      stateOf(hp.url, hp.token) == "idle" and
        "end" in kindsOf(get(hp.url, hp.token,
          "/events?after=0&ext=2&inc=" & inc).body))
    let wm = stableWatermark(hp.url, hp.token, inc)
    check wm > 1

    # Replay of already-delivered rows is idempotent: the same cursor returns
    # the same rows.
    let first = get(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc)
    let again = get(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc)
    check first.code == 200 and again.code == 200
    check first.body == again.body
    check seqContiguous(seqsOf(first.body), 1)
    check seqsOf(first.body).len.int64 == wm

    # A cursor in the middle replays exactly its suffix.
    let mid = wm div 2
    let suffix = get(hp.url, hp.token,
      "/events?after=" & $mid & "&ext=2&inc=" & inc)
    check suffix.code == 200
    check seqContiguous(seqsOf(suffix.body), mid + 1)
    check first.body.endsWith(suffix.body)

    # A cursor at the watermark holds until the next event, then returns only
    # that event onward.
    var atWm = startPoll(hp.url, hp.token,
      "/events?after=" & $wm & "&ext=2&inc=" & inc)
    for _ in 0 ..< 12: atWm.step()
    check not atWm.isDone
    check rpcRequest(hp.url, hp.token, "POST", "/prompt", body = "again").code == 200
    check atWm.advanceUntilDone(15000)
    let (c2, b2) = atWm.collect()
    check c2 == 200
    check seqContiguous(seqsOf(b2), wm + 1)

  test "v2 cursor errors: malformed, ahead, wrong incarnation, bad ext":
    let base = getTempDir() / "events_cursor_errors"
    createDir(base)
    defer: cleanup(base)
    let root = newFixture(base, "errors")
    discard writeResponses(root, plainTurn())
    var hp = startHeadless(root, stub)
    defer: stopHeadless(hp)
    let inc = incarnation(hp.url, hp.token)

    for bad in ["abc", "-1", "1.5", "0x10"]:
      let r = get(hp.url, hp.token,
        "/events?after=" & bad & "&ext=2&inc=" & inc)
      check r.code == 400
      let cells = errorCells(r.body)
      check cells.len >= 3 and cells[1] == "invalid_input"
      check kvOf(cells, "reason") == "cursor"

    # Cursor ahead of the watermark (nothing published yet).
    let r = get(hp.url, hp.token, "/events?after=500&ext=2&inc=" & inc)
    check r.code == 409
    let cells = errorCells(r.body)
    check cells.len >= 3 and cells[1] == "stale_target"
    check kvOf(cells, "reason") == "cursor_ahead"
    check kvOf(cells, "current_watermark") == "0"

    # Incarnation mismatch names the incarnation to resnapshot against.
    let stale = get(hp.url, hp.token,
      "/events?after=0&ext=2&inc=0123456789abcdef0123456789abcdef")
    check stale.code == 409
    let scells = errorCells(stale.body)
    check scells.len >= 3 and scells[1] == "stale_target"
    check kvOf(scells, "current_inc") == inc

    # ext above the contract version is rejected.
    let ext3 = get(hp.url, hp.token, "/events?after=0&ext=3")
    check ext3.code == 400
    check errorCells(ext3.body)[1] == "not_supported"

  test "reconnect before and after retention expiry; slow client recovers":
    let base = getTempDir() / "events_cursor_retention"
    createDir(base)
    defer: cleanup(base)
    var fx = floodedSession(base, "retention", stub)
    defer: stopHeadless(fx.hp)
    let url = fx.hp.url
    let token = fx.hp.token
    let inc = fx.inc
    let wm = fx.wm
    let oldest = wm - EventKeep + 1

    # Reconnect before expiry: a cursor still inside the ring replays the gap
    # without an error.
    let inside = wm - 500
    let ok = get(url, token, "/events?after=" & $inside & "&ext=2&inc=" & inc)
    check ok.code == 200
    check seqContiguous(seqsOf(ok.body), inside + 1)
    check seqsOf(ok.body).len == 500

    # The oldest retained row is exactly `oldest`; a cursor right below it is
    # still valid and starts there.
    let edge = get(url, token,
      "/events?after=" & $(oldest - 1) & "&ext=2&inc=" & inc)
    check edge.code == 200
    check seqsOf(edge.body)[0] == oldest
    check seqsOf(edge.body).len == EventKeep

    # Reconnect after expiry: rows after that cursor were evicted — a silent
    # gap in v1, `expired_cursor` with the watermark in v2.
    let gone = get(url, token,
      "/events?after=" & $(oldest - 2) & "&ext=2&inc=" & inc)
    check gone.code == 409
    let cells = errorCells(gone.body)
    check cells.len >= 3 and cells[1] == "expired_cursor"
    check kvOf(cells, "oldest_seq") == $oldest
    check kvOf(cells, "latest_seq") == $wm

    # v1 keeps its silent-gap behaviour: 200 with whatever is retained.
    let v1 = get(url, token, "/events?after=0")
    check v1.code == 200
    check seqContiguous(seqsOf(v1.body), oldest)

    # Slow client: it holds cursor 1 while a full ring passes by. Its poll is
    # rejected; it recovers from the snapshot watermark and resumes with no
    # row lost or duplicated.
    let slow = get(url, token, "/events?after=1&ext=2&inc=" & inc)
    check slow.code == 409
    check errorCells(slow.body)[1] == "expired_cursor"
    let snap = get(url, token, "/snapshot")
    check snap.code == 200
    var snapWm = -1'i64
    var endWm = -1'i64
    for line in snap.body.splitLines():
      let cells = line.split('\t')
      if cells.len < 2: continue
      if cells[0] == "watermark": snapWm = parseBiggestInt(cells[1])
      elif cells[0] == "end_snapshot": endWm = parseBiggestInt(cells[1])
    check snapWm == wm
    check endWm == snapWm
    check rpcRequest(url, token, "POST", "/prompt", body = "next").code == 200
    let resumed = get(url, token,
      "/events?after=" & $snapWm & "&ext=2&inc=" & inc, timeoutMs = 25000)
    check resumed.code == 200
    let s = seqsOf(resumed.body)
    check s.len > 0
    check seqContiguous(s, snapWm + 1)

  test "new incarnation invalidates the cursor (restart recovery)":
    let base = getTempDir() / "events_cursor_restart"
    createDir(base)
    defer: cleanup(base)
    let root = newFixture(base, "restart")
    discard writeResponses(root, plainTurn())
    var hp = startHeadless(root, stub)
    let inc1 = incarnation(hp.url, hp.token)
    let sid = sessionId(hp.url, hp.token)
    check sid.len > 0
    check rpcRequest(hp.url, hp.token, "POST", "/prompt", body = "one").code == 200
    discard waitUntil(proc(): bool =
      stateOf(hp.url, hp.token) == "idle" and
        watermark(hp.url, hp.token, inc1) > 1)
    let wm1 = stableWatermark(hp.url, hp.token, inc1)
    check wm1 > 1
    let oldRows = get(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc1)
    check oldRows.code == 200 and oldRows.body.len > 0
    stopHeadless(hp)

    # Same session id, new process: a new incarnation whose seq starts over.
    hp = startHeadless(root, stub, @["--resume=" & sid])
    defer: stopHeadless(hp)
    check sessionId(hp.url, hp.token) == sid
    let inc2 = incarnation(hp.url, hp.token)
    check inc2 != inc1
    check watermark(hp.url, hp.token, inc2) == 0

    # The previous incarnation's cursor is a stale target.
    let staleInc = get(hp.url, hp.token,
      "/events?after=" & $wm1 & "&ext=2&inc=" & inc1)
    check staleInc.code == 409
    let c1 = errorCells(staleInc.body)
    check c1[1] == "stale_target"
    check kvOf(c1, "current_inc") == inc2

    # Without `inc` the old cursor is judged against the new ring, whose seq
    # starts over: it is ahead of the watermark, never a silent resume.
    let staleCursor = get(hp.url, hp.token,
      "/events?after=" & $wm1 & "&ext=2")
    check staleCursor.code == 409
    let c2 = errorCells(staleCursor.body)
    check c2[1] == "stale_target" and kvOf(c2, "reason") == "cursor_ahead"
    check kvOf(c2, "current_watermark") == "0"

    # The old incarnation's rows are never replayed: a fresh v2 cursor in the
    # new incarnation starts at seq 1.
    var p = startPoll(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc2)
    for _ in 0 ..< 12: p.step()
    check not p.isDone
    check rpcRequest(hp.url, hp.token, "POST", "/prompt", body = "two").code == 200
    check p.advanceUntilDone(15000)
    let (code, body) = p.collect()
    check code == 200
    check seqContiguous(seqsOf(body), 1)
    check body != oldRows.body

  test "server shutdown mid-poll returns promptly":
    let base = getTempDir() / "events_cursor_shutdown"
    createDir(base)
    defer: cleanup(base)
    let root = newFixture(base, "shutdown")
    discard writeResponses(root, plainTurn())
    var hp = startHeadless(root, stub)
    var p = startPoll(hp.url, hp.token, "/events?after=now&ext=2")
    for _ in 0 ..< 40: p.step()
    check not p.isDone

    # Kill the session while the poll is blocked: the client returns well
    # inside the 25 s budget instead of hanging on a dead peer.
    let t0 = epochTime()
    stopHeadless(hp)
    check p.advanceUntilDone(5000)
    check (epochTime() - t0) * 1000.0 < 4000.0
    let (code, body) = p.answerOf()
    check body.len == 0 or code != 200

    # A forced handoff interrupts a blocked poll too: the handoff event wakes
    # it and the session exits.
    let root2 = newFixture(base, "shutdown_handoff")
    discard writeResponses(root2, plainTurn())
    var hp2 = startHeadless(root2, stub)
    defer: stopHeadless(hp2)
    var p2 = startPoll(hp2.url, hp2.token, "/events?after=now&ext=2")
    for _ in 0 ..< 40: p2.step()
    check not p2.isDone
    let h0 = epochTime()
    let h = rpcRequest(hp2.url, hp2.token, "POST", "/handoff?force=1")
    check h.ok and h.code == 200
    check p2.advanceUntilDone(5000)
    check (epochTime() - h0) * 1000.0 < 4000.0
    let (hcode, hbody) = p2.answerOf()
    check hcode == 200
    check "handoff" in kindsOf(hbody)

  test "blocked polls do not delay control routes":
    let base = getTempDir() / "events_cursor_concurrency"
    createDir(base)
    defer: cleanup(base)
    let root = newFixture(base, "concurrency")
    discard writeResponses(root, plainTurn())
    var hp = startHeadless(root, stub)
    defer: stopHeadless(hp)
    let inc = incarnation(hp.url, hp.token)

    # Three concurrent blocked long polls (one with client liveness).
    var polls: seq[PendingPoll]
    polls.add startPoll(hp.url, hp.token, "/events?after=0&ext=2&inc=" & inc)
    polls.add startPoll(hp.url, hp.token, "/events?after=now&ext=2&inc=" & inc)
    polls.add startPoll(hp.url, hp.token, "/events?after=0&ext=2&cid=c1")
    for _ in 0 ..< 40:
      for p in polls.mitems: p.step()
    for p in polls: check not p.isDone

    proc timed(meth, path, body: string; expectCode: int): int64 =
      let t0 = epochTime()
      let r = rpcRequest(hp.url, hp.token, meth, path, body = body,
                         timeoutMs = 10000)
      result = int64((epochTime() - t0) * 1000.0)
      check r.ok
      check r.code == expectCode

    check timed("GET", "/id", "", 200) < ControlBoundMs
    check timed("GET", "/capabilities", "", 200) < ControlBoundMs
    check timed("GET", "/snapshot", "", 200) < ControlBoundMs
    check timed("POST", "/reply", "1\tallow", 404) < ControlBoundMs
    check timed("POST", "/prompt", "hello", 200) < ControlBoundMs
    check timed("POST", "/cancel", "", 200) < ControlBoundMs
    # The control traffic did not resolve the blocked polls.
    for p in polls: check not p.isDone

    # The prompt's events do.
    for p in polls.mitems:
      check p.advanceUntilDone(15000)
      let (code, body) = p.collect()
      check code == 200
      check seqsOf(body).len > 0
