discard """
  disabled: "win"
"""
## Turn cancellation, queue behaviour, client detachment and deliberate
## termination (docs/remote-frontend.md §12). The four lifecycle actions are
## distinct end-to-end:
##   - `/cancel` targets one incarnation and turn, never a newer turn
##   - accepted queued input survives a cancelled turn and runs after it
##   - a detached client (unregister / dropped poll) never kills work and a
##     fresh client reattaches and sees the completed turn
##   - deliberate termination requires the live incarnation and ends the
##     process; `/session/terminate` is session-local, `/sessions/<sid>/stop`
##     clears autoResume; reconcileOnce respawns a crash but not a stop
##   - running work survives an orchestrator stop/start
import std/[json, net, options, os, osproc, strscans, streams, strtabs,
            strutils, tables, times, unittest, uri]
when defined(posix):
  import std/posix
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  SessRowCols = 17

type
  HeadlessProc = object
    url: string
    token: string
    child: Process

  Ack = object
    kind: string
    code: string
    kv: Table[string, string]

  OrchestratorProc = object
    child: Process
    url: string
    token: string

  SnapInfo = object
    state: string
    incarnation: string
    sessionId: string
    rows: seq[Table[string, string]]

proc newFixture(name: string): string =
  result = getTempDir() / "3code_lifecycle" /
    (name & "_" & $getCurrentProcessId())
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

proc plainReply(text: string): JsonNode =
  %*{"role": "assistant", "content": text,
     "usage": {"promptTokens": 2, "completionTokens": 1,
               "totalTokens": 3, "cachedTokens": 0}}

proc slowReply(text: string; chunks: int; delayMs: int): JsonNode =
  var contentChunks: seq[string] = @[]
  for i in 0 ..< chunks:
    contentChunks.add $text[(i mod text.len)]
  result = %*{"role": "assistant", "content": text,
    "contentChunks": contentChunks,
    "contentChunkDelayMs": delayMs,
    "usage": {"promptTokens": 2, "completionTokens": 1,
              "totalTokens": 3, "cachedTokens": 0}}

proc writeResponses(root: string; turns: seq[JsonNode]): string =
  result = root / "run" / "stub_responses.json"
  var arr = newJArray()
  for t in turns: arr.add t
  writeFile(result, $arr)

proc envTable(root: string): StringTableRef =
  result = newStringTable()
  result["XDG_DATA_HOME"] = root / "xdg"
  result["XDG_CONFIG_HOME"] = root / "xdg"
  result["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  result["TMPDIR"] = root / "tmp"
  result["HOME"] = root
  result["PATH"] = getEnv("PATH")

proc ttyEnv(root, responses: string): seq[EnvVar] =
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "PATH", val: getEnv("PATH")),
    (key: "test.stub_responses", val: responses),
  ]

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 200:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

proc startTty(stub, root, responses: string): TtySession =
  result = newTtySession(stub, args = @["-i"], cwd = root / "run",
                         env = ttyEnv(root, responses), keepHistory = false)
  result.expect "\u276f", timeoutMs = 10_000

proc startHeadless(root, stub, responses: string): HeadlessProc =
  let env = envTable(root)
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "run",
                              args = @["--rpc=0"], env = env, options = {})
  var port = 0
  let line = result.child.outputStream.readLine()
  discard line.scanf("3code rpc listening on 127.0.0.1:$i", port)
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  let reg = waitReg(root, result.child.processID)
  check reg.isSome
  result.token = reg.get.token

proc stopHeadless(hp: var HeadlessProc) =
  if hp.child == nil: return
  try: hp.child.terminate()
  except CatchableError: discard
  try: discard hp.child.waitForExit(timeout = 3000)
  except CatchableError: discard
  try: hp.child.close()
  except CatchableError: discard
  hp.child = nil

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
        let base = "http://127.0.0.1:" & $parsed.get.port
        let idR = rpcRequest(base, parsed.get.token, "GET", "/id?ext=2",
                             timeoutMs = 500)
        var inc = ""
        if idR.ok and idR.code == 200:
          let cells = idR.body.strip.split('\t')
          if cells.len >= 11: inc = unescTsv(cells[10])
        if inc.len > 0:
          discard rpcRequest(base, parsed.get.token, "POST",
            "/session/terminate?ext=2&inc=" & encodeUrl(inc, usePlus = false),
            timeoutMs = 1000)
        else:
          discard rpcPostHandoff(base, parsed.get.token, force = true)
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

proc findLocal(root, sid: string): Option[tuple[url: string, token: string]] =
  let dir = root / "xdg" / "3code" / "rpc"
  if not dirExists(dir): return none(tuple[url: string, token: string])
  for f in walkFiles(dir / "*"):
    let parsed = parseRegistryLine(readFile(f), f)
    if parsed.isSome:
      let u = "http://127.0.0.1:" & $parsed.get.port
      let id = rpcGetId(u, parsed.get.token, timeoutMs = 500)
      if id.isSome and id.get.sessionId == sid:
        return some((u, parsed.get.token))
  none(tuple[url: string, token: string])

# ---------- wire helpers ----------

proc parseKvCells(cells: seq[string]): Table[string, string] =
  result = initTable[string, string]()
  for cell in cells:
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq <= 0: continue
    result[cell[0 ..< eq]] = unescTsv(cell[eq + 1 .. ^1])

proc parseAck(body: string): Ack =
  let cells = body.strip.split('\t')
  doAssert cells.len >= 1, "empty response body"
  result.kind = cells[0]
  if result.kind == "error":
    doAssert cells.len >= 2, "malformed error body: " & body
    result.code = cells[1]
    result.kv = parseKvCells(cells[2 .. ^1])
  else:
    result.kv = parseKvCells(cells[1 .. ^1])

proc errorCells(r: RpcResponse): tuple[code: string, kv: Table[string, string]] =
  let cells = r.body.strip.split('\t')
  doAssert cells.len >= 3 and cells[0] == "error", "not a v2 error: " & r.body
  (cells[1], parseKvCells(cells[2 .. ^1]))

proc postPromptExt(url, token, body, op: string): RpcResponse =
  var path = "/prompt?ext=2"
  if op.len > 0: path.add "&op=" & encodeUrl(op, usePlus = false)
  rpcRequest(url, token, "POST", path, body = body)

proc eventsText(events: seq[RpcEvent]; kind: string): seq[string] =
  for ev in events:
    if ev.kind == kind: result.add ev.text

proc userTexts(events: seq[RpcEvent]): seq[string] = eventsText(events, "user")

proc opEvents(events: seq[RpcEvent]; kind, op: string): seq[Table[string, string]] =
  for ev in events:
    if ev.kind != kind: continue
    let kv = parseKvCells(ev.text.split('\t'))
    if kv.getOrDefault("op", "") == op: result.add kv

proc pollInto(url, token: string; cursor: var int64; all: var seq[RpcEvent];
              timeoutMs = 80): bool =
  let r = rpcPollEvents(url, token, cursor, timeoutMs = timeoutMs)
  if not r.ok or r.code != 200: return false
  for ev in r.events:
    if ev.seqNum > cursor: cursor = ev.seqNum
    all.add ev
  true

proc waitEvents(tty: TtySession; url, token: string;
                cursor: var int64; all: var seq[RpcEvent];
                pred: proc(evs: seq[RpcEvent]): bool;
                timeoutMs = 25000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    discard pollInto(url, token, cursor, all, timeoutMs = 80)
    if pred(all): return true
    sleep 10
  false

proc idExt(url, token: string): seq[string] =
  let r = rpcRequest(url, token, "GET", "/id?ext=2")
  doAssert r.ok and r.code == 200
  r.body.strip.split('\t')

proc getSnapshot(url, token: string): SnapInfo =
  let r = rpcRequest(url, token, "GET", "/snapshot?ext=2")
  doAssert r.ok and r.code == 200
  for line in r.body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    case c[0]
    of "state": result.state = c[1]
    of "incarnation": result.incarnation = unescTsv(c[1])
    of "session_id": result.sessionId = unescTsv(c[1])
    of "row":
      if c.len >= 6:
        var row = initTable[string, string]()
        row["family"] = unescTsv(c[2])
        row["state"] = unescTsv(c[3])
        row["text"] = unescTsv(c[5])
        result.rows.add row
    else: discard

proc rowTexts(snap: SnapInfo; family: string): seq[string] =
  for row in snap.rows:
    if row.getOrDefault("family") == family: result.add row.getOrDefault("text")

proc hasRowText(snap: SnapInfo; family, needle: string): bool =
  for text in rowTexts(snap, family):
    if needle in text: return true
  false

proc waitIdle(url, token: string; timeoutMs = 25000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let id = rpcGetId(url, token)
    if id.isSome and not id.get.busy: return true
    sleep 25
  false

proc dropLongPoll(url, token, inc, cid: string) =
  ## Model a viewer whose long poll is dropped by the network: the HTTP call
  ## times out client-side while the server keeps the turn running.
  discard rpcRequest(url, token, "GET",
    "/events?ext=2&after=now&inc=" & encodeUrl(inc, usePlus = false) &
      "&cid=" & encodeUrl(cid, usePlus = false), timeoutMs = 30)

proc parseEventRows(body: string): seq[RpcEvent] =
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 3: continue
    result.add RpcEvent(seqNum: parseBiggestInt(c[0]), kind: c[1],
                        text: unescTsv(c[2]))

# ---------- orchestrator fixture ----------

proc startOrchestrator(stub, root, responses, name: string): OrchestratorProc =
  let env = envTable(root)
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "proj",
    args = @["o", "start", "--bind", "127.0.0.1:0", "--name", name],
    env = env, options = {poStdErrToStdOut})
  var port = 0
  for _ in 0 ..< 40:
    let line = result.child.outputStream.readLine()
    if line.len == 0: break
    if line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port):
      break
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  let lf = root / "xdg" / "3code" / "orchestrator" / "local"
  for _ in 0 ..< 200:
    if fileExists(lf):
      let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
      if cells.len >= 2:
        result.token = unescTsv(cells[1])
        break
    sleep 25
  check result.token.len > 0

proc stopOrchestrator(o: var OrchestratorProc) =
  if o.child == nil: return
  try: o.child.terminate()
  except CatchableError: discard
  try: discard o.child.waitForExit(timeout = 5000)
  except CatchableError: discard
  try: o.child.close()
  except CatchableError: discard
  o.child = nil

proc sessionRows(orchUrl, token: string): seq[seq[string]] =
  let r = rpcRequest(orchUrl, token, "GET", "/sessions?ext=2",
                     timeoutMs = 20000)
  if not r.ok or r.code != 200: return @[]
  for line in r.body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc findSessionRow(rows: seq[seq[string]]; sid: string): seq[string] =
  for row in rows:
    if row.len >= 2 and unescTsv(row[1]) == sid: return row
  @[]

proc createSession(orchUrl, token, dir: string): string =
  let path =
    if dir.len > 0: "/sessions/new?dir=" & encodeUrl(dir, usePlus = false)
    else: "/sessions/new"
  let r = rpcRequest(orchUrl, token, "POST", path, timeoutMs = 15000)
  check r.ok and r.code == 200
  r.body.strip

proc isHex32(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0'..'9', 'a'..'f'})

suite "turn cancellation, queue behaviour, client detachment, termination":
  let stub = ensureStubBinary()

  test "active streaming cancellation checks incarnation and turn":
    let root = newFixture("cancel")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("first reply", chunks = 40, delayMs = 100),
      plainReply("spare reply")])
    let tty = startTty(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token

    let caps = rpcRequest(url, token, "GET", "/capabilities")
    var capsLine = ""
    for line in caps.body.splitLines():
      if line.startsWith("caps\t"): capsLine = line
    check "id_ext" in capsLine
    check "lifecycle_v2" in capsLine

    let id1 = idExt(url, token)
    check id1.len == 13
    check id1[10].len == 32
    check id1[11] == "2"
    check parseBiggestInt(id1[12]) >= 0
    let inc = id1[10]
    # v1 `/id` stays 10 columns
    let idV1 = rpcRequest(url, token, "GET", "/id")
    check idV1.body.strip.split('\t').len == 10

    var cursor = 0'i64
    var all: seq[RpcEvent]
    let p1 = postPromptExt(url, token, "first prompt", "op-cancel-1")
    check p1.code == 200
    let a1 = parseAck(p1.body)
    check a1.kind == "accepted"
    check a1.kv.getOrDefault("turn") == "1"

    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        userTexts(evs).len >= 1 and
        eventsText(evs, "delta").join("").len >= 2)

    # stale incarnation: rejected and the streaming turn keeps running
    let wrongInc = "00000000000000000000000000000000"
    let staleInc = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & wrongInc & "&turn=1")
    check staleInc.ok and staleInc.code == 409
    let si = errorCells(staleInc)
    check si.code == "stale_target"
    check si.kv.getOrDefault("reason") == "incarnation"
    check si.kv.getOrDefault("current_inc") == inc

    # stale turn: rejected and the newer/other turn is not interrupted
    let staleTurn = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=99")
    check staleTurn.ok and staleTurn.code == 409
    let st = errorCells(staleTurn)
    check st.code == "stale_target"
    check st.kv.getOrDefault("reason") == "turn"
    check st.kv.getOrDefault("turn") == "1"
    check eventsText(all, "end").len == 0
    check rpcGetId(url, token).get.busy

    # matching cancel: the turn ends cancelled, the session survives
    let okCancel = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=1")
    check okCancel.ok and okCancel.code == 200
    check okCancel.body.strip == "ok"
    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        eventsText(evs, "end").len >= 1 and
        eventsText(evs, "end")[0] == "cancelled")
    check waitIdle(url, token)
    let idAfter = idExt(url, token)
    check idAfter[10] == inc
    check idAfter[0] == id1[0]     # same pid: no restart
    let snap = getSnapshot(url, token)
    check snap.incarnation == inc
    check snap.rows.len >= 2
    check userTexts(all) == @["first prompt"]

  test "queued input after a cancelled turn runs; stale turn cancel rejected":
    let root = newFixture("cancel_queue")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("first reply", chunks = 40, delayMs = 100),
      slowReply("second reply", chunks = 12, delayMs = 150)])
    let tty = startTty(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let inc = idExt(url, token)[10]

    var cursor = 0'i64
    var all: seq[RpcEvent]
    let p1 = postPromptExt(url, token, "first prompt", "op-q1")
    check p1.code == 200
    check parseAck(p1.body).kind == "accepted"
    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        userTexts(evs).len >= 1 and
        eventsText(evs, "delta").join("").len >= 2)

    # queue a follow-up behind the active turn
    let p2 = postPromptExt(url, token, "queued after cancel", "op-q2")
    check p2.code == 200
    let a2 = parseAck(p2.body)
    check a2.kind == "accepted"
    check a2.kv.getOrDefault("queue_pos") == "1"
    check a2.kv.getOrDefault("turn") == "2"

    # cancel the active turn only; the accepted queue entry is not dropped
    let okCancel = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=1")
    check okCancel.ok and okCancel.code == 200
    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        eventsText(evs, "end").len >= 1 and
        eventsText(evs, "end")[0] == "cancelled" and
        "queued after cancel" in userTexts(evs))

    # while turn 2 runs, a cancel naming the old turn is stale and harmless
    let stale = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=1")
    check stale.ok and stale.code == 409
    let se = errorCells(stale)
    check se.code == "stale_target"
    check se.kv.getOrDefault("reason") == "turn"
    check se.kv.getOrDefault("turn") == "2"

    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        eventsText(evs, "end").len >= 2 and
        eventsText(evs, "end")[1] == "end_turn" and
        "second reply" in eventsText(evs, "delta").join(""))
    check waitIdle(url, token)
    check userTexts(all) == @["first prompt", "queued after cancel"]
    check opEvents(all, "input_rejected", "op-q2").len == 0
    let snap = getSnapshot(url, token)
    check "queued after cancel" in rowTexts(snap, "user")
    check "second reply" in rowTexts(snap, "assistant")
    check idExt(url, token)[10] == inc

  test "client detach during a turn never kills work; reattach sees it":
    let root = newFixture("detach")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[slowReply("detach reply",
                                                     chunks = 25,
                                                     delayMs = 120)])
    let tty = startTty(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let inc = idExt(url, token)[10]

    let c1 = rpcRequest(url, token, "POST", "/clients/register",
                        body = "local-tty").body.strip
    let c2 = rpcRequest(url, token, "POST", "/clients/register",
                        body = "remote-tty").body.strip
    check c1.len > 1 and c2.len > 1
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "2"

    var cursor = 0'i64
    var all: seq[RpcEvent]
    let p = postPromptExt(url, token, "work while detached", "op-detach")
    check p.code == 200
    check waitEvents(tty, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool =
        userTexts(evs).len >= 1 and
        eventsText(evs, "delta").join("").len >= 2)

    # dropped long poll + explicit viewer unregister: neither is termination
    dropLongPoll(url, token, inc, c1)
    let del = rpcRequest(url, token, "DELETE", "/clients/" & c1)
    check del.ok and del.code == 200
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "1"

    # with no viewer polling, the turn still finishes on the same incarnation
    var finished = false
    let deadline = epochTime() + 20.0
    while epochTime() < deadline:
      tty.drain(10)
      let snap = getSnapshot(url, token)
      if snap.state == "idle" and hasRowText(snap, "assistant", "detach reply"):
        finished = true
        break
      sleep 25
    check finished
    let idMid = idExt(url, token)
    check idMid[10] == inc
    check idMid[0] == $tty.pid.int

    # a fresh client reattaches and replays the complete turn
    let c3 = rpcRequest(url, token, "POST", "/clients/register",
                        body = "local-tty").body.strip
    check c3.len > 1
    let replayR = rpcRequest(url, token, "GET",
      "/events?ext=2&after=0&inc=" & inc & "&cid=" & c3, timeoutMs = 3000)
    check replayR.ok and replayR.code == 200
    let replay = parseEventRows(replayR.body)
    check eventsText(replay, "end").len >= 1
    check eventsText(replay, "end")[0] == "end_turn"
    check userTexts(replay) == @["work while detached"]
    check "detach reply" in eventsText(replay, "delta").join("")
    let snap = getSnapshot(url, token)
    check snap.incarnation == inc
    check hasRowText(snap, "user", "work while detached")
    check hasRowText(snap, "assistant", "detach reply")
    check rpcRequest(url, token, "DELETE", "/clients/" & c2).code == 200
    check rpcRequest(url, token, "DELETE", "/clients/" & c3).code == 200
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "0"

  test "session terminate requires the live incarnation and ends the process":
    let root = newFixture("terminate_headless")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[plainReply("unused")])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    let id = idExt(hp.url, hp.token)
    let inc = id[10]

    let missing = rpcRequest(hp.url, hp.token, "POST",
                             "/session/terminate?ext=2")
    check missing.ok and missing.code == 400
    let me = errorCells(missing)
    check me.code == "invalid_input"
    check me.kv.getOrDefault("reason") == "missing_inc"

    let wrong = rpcRequest(hp.url, hp.token, "POST",
      "/session/terminate?ext=2&inc=00000000000000000000000000000000")
    check wrong.ok and wrong.code == 409
    let we = errorCells(wrong)
    check we.code == "stale_target"
    check we.kv.getOrDefault("reason") == "incarnation"
    check we.kv.getOrDefault("current_inc") == inc
    check rpcGetId(hp.url, hp.token).isSome

    let ok = rpcRequest(hp.url, hp.token, "POST",
                        "/session/terminate?ext=2&inc=" & inc)
    check ok.ok and ok.code == 200
    check ok.body.strip == "terminated"
    check hp.child.waitForExit(timeout = 6000) == 0

  test "interactive session terminate ends the process instead of detaching":
    let root = newFixture("terminate_tty")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[plainReply("unused")])
    var tty = startTty(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let inc = idExt(url, token)[10]
    let pid = tty.pid.int
    let ok = rpcRequest(url, token, "POST",
                        "/session/terminate?ext=2&inc=" & inc)
    check ok.ok and ok.code == 200
    check tty.expectExit(0, timeoutMs = 6000)
    check not pidAlive(pid)
    # No headless successor was spawned: nothing left in the registry.
    sleep 300
    check findLocal(root, reg.get.sessionId).isNone

  test "deliberate stop is not respawned while a crash is auto-resumed":
    let root = newFixture("orch_stop")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[
      plainReply("spawned reply"), plainReply("respawned reply")])
    var orch = startOrchestrator(stub, root, responses, "lifecycle")
    defer: stopOrchestrator(orch)

    let sid = createSession(orch.url, orch.token, root / "proj")
    check sid.len > 0

    var row0: seq[string]
    let d0 = epochTime() + 20.0
    while epochTime() < d0:
      row0 = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if row0.len == SessRowCols and row0[5] == "idle": break
      sleep 50
    check row0.len == SessRowCols
    let inc1 = unescTsv(row0[9])
    let pid1 = parseInt(row0[2])
    check isHex32(inc1)
    check pidAlive(pid1)

    # persist one completed turn so --resume has a transcript to load
    let seedPrompt = rpcRequest(orch.url, orch.token, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) &
        "/prompt?ext=2&op=op-seed", body = "seed turn", timeoutMs = 10000)
    check seedPrompt.ok and seedPrompt.code == 200
    var seeded: seq[string]
    let dSeed = epochTime() + 15.0
    while epochTime() < dSeed:
      seeded = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if seeded.len == SessRowCols and seeded[5] == "idle" and
          seeded[13] != "0":
        break
      sleep 50
    check seeded.len == SessRowCols and seeded[13] != "0"

    # crash: killed process is eligible for auto-resume -> new incarnation
    when defined(posix):
      discard kill(Pid(pid1), SIGKILL)
    var row1: seq[string]
    let d1 = epochTime() + 25.0
    while epochTime() < d1:
      row1 = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if row1.len == SessRowCols and row1[5] == "idle" and
          unescTsv(row1[9]) != inc1:
        break
      sleep 100
    check row1.len == SessRowCols
    let inc2 = unescTsv(row1[9])
    let pid2 = parseInt(row1[2])
    check inc2 != inc1
    check pid2 != pid1
    check pidAlive(pid2)

    # stale termination from the old incarnation: rejected, no effect
    let stale = rpcRequest(orch.url, orch.token, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/stop?inc=" & inc1)
    check stale.ok and stale.code == 409
    let se = errorCells(stale)
    check se.code == "stale_target"
    check se.kv.getOrDefault("reason") == "incarnation"
    check se.kv.getOrDefault("current_inc") == inc2
    let staleSess = rpcRequest(orch.url, orch.token, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) &
        "/session/terminate?ext=2&inc=" & inc1)
    check staleSess.ok and staleSess.code == 409
    check errorCells(staleSess).kv.getOrDefault("current_inc") == inc2
    check pidAlive(pid2)
    let liveRow = findSessionRow(sessionRows(orch.url, orch.token), sid)
    check liveRow.len == SessRowCols and unescTsv(liveRow[9]) == inc2
    # autoResume was not cleared by the rejected stop
    let desiredTsv = root / "xdg" / "3code" / "orchestrator" / "sessions.tsv"
    var desiredLine = ""
    for line in readFile(desiredTsv).splitLines():
      if line.startsWith(escTsv(sid) & "\t"): desiredLine = line
    check desiredLine.len > 0
    check desiredLine.split('\t')[3] == "1"

    # deliberate stop with the live incarnation ends the process and sticks
    let stop = rpcRequest(orch.url, orch.token, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/stop?inc=" & inc2)
    check stop.ok and stop.code == 200
    check stop.body.strip == "stopped"
    var gone = false
    let d2 = epochTime() + 12.0
    while epochTime() < d2:
      let row = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if row.len == 0:
        gone = true
        break
      sleep 100
    check gone
    for line in readFile(desiredTsv).splitLines():
      if line.startsWith(escTsv(sid) & "\t"):
        check line.split('\t')[3] == "0"
    # stays gone across more than one reconcile + respawn-cooldown window
    sleep 6500
    check findSessionRow(sessionRows(orch.url, orch.token), sid).len == 0

  test "running work survives an orchestrator stop and restart":
    let root = newFixture("orch_restart")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("survives restart", chunks = 24, delayMs = 120),
      plainReply("after restart")])
    var orch = startOrchestrator(stub, root, responses, "restartlc")
    let sid = createSession(orch.url, orch.token, root / "proj")
    check sid.len > 0
    var row0: seq[string]
    let d0 = epochTime() + 20.0
    while epochTime() < d0:
      row0 = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if row0.len == SessRowCols and row0[5] == "idle": break
      sleep 50
    check row0.len == SessRowCols
    let inc1 = unescTsv(row0[9])

    let promptR = rpcRequest(orch.url, orch.token, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) &
        "/prompt?ext=2&op=op-restart", body = "work during restart",
      timeoutMs = 10000)
    check promptR.ok and promptR.code == 200
    var started = false
    let d1 = epochTime() + 12.0
    while epochTime() < d1:
      let sn = rpcRequest(orch.url, orch.token, "GET",
        "/sessions/" & encodeUrl(sid, usePlus = false) & "/snapshot",
        timeoutMs = 3000)
      if sn.ok and sn.code == 200 and "work during restart" in sn.body and
          "state\trunning" in sn.body:
        started = true
        break
      sleep 50
    check started

    # stop the orchestrator only; the session keeps working
    let adminStop = rpcRequest(orch.url, orch.token, "POST", "/admin/stop")
    check adminStop.ok and adminStop.code == 200
    check orch.child.waitForExit(timeout = 5000) == 0
    orch.child.close()
    orch.child = nil

    let local = findLocal(root, sid)
    check local.isSome
    # wait for the in-flight turn to complete with the orchestrator absent
    var finished = false
    let d2 = epochTime() + 20.0
    while epochTime() < d2:
      let sn = rpcRequest(local.get.url, local.get.token, "GET", "/snapshot",
                          timeoutMs = 2000)
      if sn.ok and sn.code == 200 and "survives restart" in sn.body and
          "state\tidle" in sn.body:
        finished = true
        break
      sleep 100
    check finished
    check idExt(local.get.url, local.get.token)[10] == inc1

    # restart the orchestrator: it adopts the live session unchanged
    orch = startOrchestrator(stub, root, responses, "restartlc")
    defer: stopOrchestrator(orch)
    var row2: seq[string]
    let d3 = epochTime() + 12.0
    while epochTime() < d3:
      row2 = findSessionRow(sessionRows(orch.url, orch.token), sid)
      if row2.len == SessRowCols and unescTsv(row2[9]) == inc1: break
      sleep 100
    check row2.len == SessRowCols
    check unescTsv(row2[9]) == inc1
    let sn = rpcRequest(orch.url, orch.token, "GET",
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/snapshot",
      timeoutMs = 5000)
    check sn.ok and sn.code == 200
    check "survives restart" in sn.body
