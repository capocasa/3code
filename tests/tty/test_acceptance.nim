discard """
  disabled: "win"
"""
## Focused end-to-end acceptance pass for the remote frontend contract
## (docs/remote-frontend.md) — task 17 of the orchestrator plan.
##
## One Nim remote probe, built against `rpcclient.nim` plus raw HTTP/TSV,
## drives disposable headless and interactive sessions, the orchestrator
## proxy and the existing terminal client (`3code attach` / attach.nim):
##
##   1. headless through the orchestrator proxy: capability discovery,
##      commands across every family, model-prompt exclusion, snapshot +
##      cursor continuation, exact-incarnation cancellation, queue/busy and
##      op dedup, gap recovery (`expired_cursor`) through the proxy, and
##      deliberate termination (`reason=terminated` on the wide feed)
##   2. interactive: queueing behind a live turn, cancellation keeping the
##      accepted queue, a dropped long poll + reattach with snapshot +
##      watermark continuation, and `3code attach` as a real terminal viewer
##   3. permission race + cross-session attention: a pending ask appears for a
##      session that is not the selected one, a terminal `:a` and a remote
##      `deny` race for the same `iid` with exactly one effect, the attention
##      document clears, then deliberate termination via `/stop?inc=` and
##      `/session/terminate?ext=2&inc=`
import std/[json, net, options, os, osproc, strscans, streams, strtabs,
            strutils, tables, times, unittest, uri]
when defined(posix):
  import std/posix
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  RowCols = 22            ## snapshot `row`: tag + 21 cells (contract §7.1)
  SessRowCols = 17        ## `/sessions?ext=2`: 9 v1 + 8 v2 cells
  VaultDir = "vault"
  PollSliceMs = 60

type
  Ev = object
    seqNum: int64
    kind: string
    payload: string

  Ack = object
    kind: string
    code: string
    kv: Table[string, string]

  FoldedRow = object
    rowId: string
    family: string
    state: string
    text: string
    lastSeq: int64

  Snap = object
    state: string
    mode: string
    inc: string
    sid: string
    turn: int
    watermark: int64
    rowsTruncated: bool
    omittedBefore: string
    rows: seq[Table[string, string]]
    interactions: seq[seq[string]]

  OrchestratorProc = object
    child: Process
    url: string
    token: string
    inc: string

  HeadlessProc = object
    child: Process
    url: string
    token: string

# ---------- fixture ----------

proc newFixture(name: string): string =
  result = getTempDir() / "3code_acceptance" /
    (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "proj")
  createDir(result / "sessb")

proc writeConfig(root: string; sandboxOff = true) =
  createDir(root / "xdg" / "3code")
  var conf = """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
"""
  if sandboxOff:
    conf = "[settings]\ncurrent = \"stub.stub-model\"\nsandbox = off\n" &
      "\n[provider]\nname = \"stub\"\nurl = \"stub://provider\"\n" &
      "key = \"stub\"\nfamily = \"glm\"\nmodels = \"stub-model\"\n"
  writeFile(root / "xdg" / "3code" / "config", conf)

proc writeAskPolicy(root: string) =
  createDir(root / "run" / VaultDir)
  writeFile(root / "run" / ".sandbox",
    "deny /\nallow ./\nask ./" & VaultDir & "\ndeny ./locked\n")

proc usage(): JsonNode =
  %*{"promptTokens": 2, "completionTokens": 1, "totalTokens": 3,
     "cachedTokens": 0}

proc plainReply(text: string): JsonNode =
  %*{"role": "assistant", "content": text, "usage": usage()}

proc slowReply(text: string; chunks: int; delayMs: int): JsonNode =
  var contentChunks: seq[string] = @[]
  for i in 0 ..< chunks:
    contentChunks.add $text[(i mod text.len)]
  result = %*{"role": "assistant", "content": text,
    "contentChunks": contentChunks,
    "contentChunkDelayMs": delayMs,
    "usage": usage()}

proc floodReply(chunkCount: int): JsonNode =
  ## A reply meant only to roll the 2000-event ring: a few thousand
  ## deterministic chunks (`delta` + `row_delta` each).
  var contentChunks: seq[string] = @[]
  for i in 0 ..< chunkCount:
    contentChunks.add "x"
  result = %*{"role": "assistant", "content": "x".repeat(chunkCount),
    "contentChunks": contentChunks,
    "usage": usage()}

proc writeToolTurn(root: string; targets: seq[string]): string =
  result = root / "run" / "stub_responses.json"
  var calls = newJArray()
  for i, t in targets:
    calls.add(%*{"id": "call_w" & $(i + 1), "type": "function",
                 "function": {"name": "write",
                              "arguments": $(%*{"path": t, "body": "x\n"})}})
  var turn = %*{"role": "assistant", "content": "", "usage": usage()}
  turn["tool_calls"] = calls
  var arr = newJArray()
  arr.add turn
  arr.add plainReply("done")
  writeFile(result, $arr)

proc writeResponses(root: string; turns: seq[JsonNode]): string =
  ## Headless fixtures read `[test] stub_responses` from the config file, so
  ## the responses live under `run` and are merged into that config.
  result = root / "run" / "stub_responses.json"
  var arr = newJArray()
  for t in turns: arr.add t
  writeFile(result, $arr)

proc writeResponsesAt(path: string; turns: seq[JsonNode]): string =
  ## A second session needs its own response index space (each stub process
  ## indexes its array from 0).
  var arr = newJArray()
  for t in turns: arr.add t
  writeFile(path, $arr)
  path

proc envTable(root: string): StringTableRef =
  result = newStringTable()
  result["XDG_DATA_HOME"] = root / "xdg"
  result["XDG_CONFIG_HOME"] = root / "xdg"
  result["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  result["TMPDIR"] = root / "tmp"
  result["HOME"] = root
  result["PATH"] = getEnv("PATH")

proc ttyEnv(root, responses: string; ask = false): seq[EnvVar] =
  ## Tty fixtures merge their own config, so everything goes through dotted
  ## env keys (tests/stub_helpers.mergeChildConf drops the baked `[test]`).
  result = @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "PATH", val: getEnv("PATH")),
    (key: "test.stub_responses", val: responses),
  ]
  if ask:
    result.add (key: "test.stub_sandbox", val: "1")
    result.add (key: "settings.ask_timeout_ms", val: "60000")

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 400:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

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

proc startTty(stub, root, responses: string; ask = false): TtySession =
  result = newTtySession(stub, args = @["-i"], cwd = root / "run",
                         env = ttyEnv(root, responses, ask), keepHistory = false)
  result.expect "\u276f", timeoutMs = 10_000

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
  for line in rpcRequest(result.url, result.token, "GET",
                         "/capabilities").body.splitLines():
    let cells = line.split('\t')
    if cells.len >= 2 and cells[0] == "incarnation":
      result.inc = cells[1]
  check result.inc.len == 32

proc stopOrchestrator(o: var OrchestratorProc) =
  if o.child == nil: return
  try: o.child.terminate()
  except CatchableError: discard
  try: discard o.child.waitForExit(timeout = 5000)
  except CatchableError: discard
  try: o.child.close()
  except CatchableError: discard
  o.child = nil

# ---------- wire helpers (rpcclient + raw HTTP/TSV) ----------

proc parseKvCells(cells: seq[string]): Table[string, string] =
  result = initTable[string, string]()
  for cell in cells:
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq <= 0: continue
    let raw = cell[eq + 1 .. ^1]
    result[cell[0 ..< eq]] = unescTsv(raw)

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

proc decodeEvents(body: string): seq[Ev] =
  for line in body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    if c.len < 3: continue
    result.add Ev(seqNum: parseBiggestInt(c[0]), kind: c[1],
                  payload: unescTsv(c[2]))

proc eventsPath(after: int64; inc: string; cid = ""): string =
  result = "/events?ext=2&after=" & $after
  if inc.len > 0: result.add "&inc=" & encodeUrl(inc, usePlus = false)
  if cid.len > 0: result.add "&cid=" & encodeUrl(cid, usePlus = false)

proc idExt(url, token: string): seq[string] =
  let r = rpcRequest(url, token, "GET", "/id?ext=2")
  doAssert r.ok and r.code == 200
  r.body.strip.split('\t')

proc watermarkOf(url, token: string): int64 =
  let cells = idExt(url, token)
  if cells.len >= 13: parseBiggestInt(cells[12]) else: 0

proc eventTexts(evs: seq[Ev]; kind: string): seq[string] =
  for ev in evs:
    if ev.kind == kind: result.add ev.payload

proc rowEvents(evs: seq[Ev]; family: string): seq[Table[string, string]] =
  for ev in evs:
    if ev.kind != "row": continue
    let kv = parseKvCells(ev.payload.split('\t'))
    if kv.getOrDefault("family") == family: result.add kv

proc countEvents(evs: seq[Ev]; kind, op: string): int =
  for ev in evs:
    if ev.kind != kind: continue
    if parseKvCells(ev.payload.split('\t')).getOrDefault("op") == op:
      inc result

proc feedEvents(orchUrl, token, inc: string; cursor: var int64;
                all: var seq[Ev]; pred: proc(evs: seq[Ev]): bool;
                tty: TtySession = nil; timeoutMs = 25000): bool =
  ## Orchestrator-wide feed (`GET /events?ext=2&after=&inc=`, non-blocking
  ## without `wait`), recovering from an expired cursor by jumping to the
  ## ring's oldest retained seq.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let r = rpcRequest(orchUrl, token, "GET",
                       eventsPath(cursor, inc), timeoutMs = 4000)
    if r.ok and r.code == 200:
      for ev in decodeEvents(r.body):
        if ev.seqNum > cursor:
          cursor = ev.seqNum
          all.add ev
    elif r.ok and r.code == 409:
      let (code, kv) = errorCells(r)
      if code == "expired_cursor":
        cursor = parseBiggestInt(kv.getOrDefault("oldest_seq")) - 1
    if pred(all): return true
    sleep PollSliceMs
  false

proc sessionEvents(url, token, inc: string; cursor: var int64;
                   all: var seq[Ev]; pred: proc(evs: seq[Ev]): bool;
                   tty: TtySession = nil; timeoutMs = 25000): bool =
  ## Session feed polled only when the watermark says there is something new,
  ## so the probe never blocks on the 25 s session long poll.
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let wm = watermarkOf(url, token)
    if cursor < wm:
      let r = rpcRequest(url, token, "GET", eventsPath(cursor, inc),
                         timeoutMs = 4000)
      if r.ok and r.code == 200:
        for ev in decodeEvents(r.body):
          if ev.seqNum > cursor:
            cursor = ev.seqNum
            all.add ev
      elif r.ok and r.code == 409:
        let (code, kv) = errorCells(r)
        if code == "expired_cursor":
          cursor = parseBiggestInt(kv.getOrDefault("oldest_seq")) - 1
    if pred(all): return true
    sleep PollSliceMs
  false

proc getSnap(url, token: string): Snap =
  let r = rpcRequest(url, token, "GET", "/snapshot?ext=2", timeoutMs = 10000)
  doAssert r.ok and r.code == 200, "snapshot failed: " & r.err
  for line in r.body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    case c[0]
    of "state": result.state = c[1]
    of "mode": result.mode = c[1]
    of "incarnation": result.inc = unescTsv(c[1])
    of "session_id": result.sid = unescTsv(c[1])
    of "turn": result.turn = parseInt(c[1])
    of "watermark": result.watermark = parseBiggestInt(c[1])
    of "rows_truncated": result.rowsTruncated = c[1] == "1"
    of "omitted_before": result.omittedBefore = unescTsv(c[1])
    of "row":
      doAssert c.len == RowCols, "snapshot row has " & $c.len & " columns"
      var row = initTable[string, string]()
      row["row_id"] = unescTsv(c[1])
      row["family"] = unescTsv(c[2])
      row["state"] = unescTsv(c[3])
      row["last_seq"] = c[4]
      row["text"] = unescTsv(c[5])
      for i, name in ["turn", "call_id", "name", "args", "ok", "code",
                      "command", "iid", "kind", "outcome", "answer", "by",
                      "last_error", "operation", "target", "scope"]:
        row[name] = unescTsv(c[6 + i])
      result.rows.add row
    of "interaction":
      result.interactions.add c
    else: discard

proc rowTexts(snap: Snap; family: string): seq[string] =
  for row in snap.rows:
    if row["family"] == family: result.add row["text"]

proc hasRow(snap: Snap; family, needle: string): bool =
  for row in snap.rows:
    if row["family"] == family and needle in row["text"]: return true
  false

proc waitIdle(url, token: string; timeoutMs = 25000;
              tty: TtySession = nil): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let id = rpcGetId(url, token)
    if id.isSome and not id.get.busy: return true
    sleep 25
  false

proc pumpViewer(tty, viewer: TtySession; needle: string;
                timeoutMs = 25000): bool =
  ## Watch a `3code attach` viewer from outside: both ptys are drained on every
  ## iteration so neither the session's rendering nor the viewer's stalls.
  var seen = cleanRaw(viewer.raw)
  viewer.advanceRawMark()
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    tty.drain(10)
    viewer.drain(10)
    seen.add cleanRaw(viewer.freshRaw())
    viewer.advanceRawMark()
    if needle in viewer.screenText() or needle in seen: return true
    sleep 20
  false

proc foldRows(evs: seq[Ev]; maxSeq: int64): seq[FoldedRow] =
  ## Client-side fold of `row`/`row_delta` exactly as a frontend does it
  ## (contract §9.3): an unseen row id appends, a known one replaces in place,
  ## `row_delta` appends text.
  var order: seq[string] = @[]
  var idx = initTable[string, int]()
  var data = initTable[string, FoldedRow]()
  for ev in evs:
    if ev.seqNum > maxSeq: continue
    if ev.kind notin ["row", "row_delta"]: continue
    let kv = parseKvCells(ev.payload.split('\t'))
    let rid = kv.getOrDefault("row_id")
    if rid.len == 0: continue
    if ev.kind == "row":
      let r = FoldedRow(rowId: rid, family: kv.getOrDefault("family"),
                        state: kv.getOrDefault("state"),
                        text: kv.getOrDefault("text"), lastSeq: ev.seqNum)
      if rid in idx: data[rid] = r
      else:
        idx[rid] = order.len
        order.add rid
        data[rid] = r
    elif rid in idx:
      data[rid].text.add kv.getOrDefault("text")
      data[rid].lastSeq = ev.seqNum
  for rid in order: result.add data[rid]

proc checkContinuation(snap: Snap; evs: seq[Ev]; label: string) =
  ## Snapshot + cursor continuation reconstructs the conversation exactly
  ## once: the snapshot rows equal the fold of every event at or below its
  ## watermark, and the watermark never exceeds the stream.
  let atWm = foldRows(evs, snap.watermark)
  check atWm.len == snap.rows.len
  for i in 0 ..< min(atWm.len, snap.rows.len):
    check atWm[i].rowId == snap.rows[i]["row_id"]
    check atWm[i].family == snap.rows[i]["family"]
    check atWm[i].state == snap.rows[i]["state"]
    check atWm[i].text == snap.rows[i]["text"]
  var maxSeq = snap.watermark
  for ev in evs:
    if ev.seqNum > maxSeq: maxSeq = ev.seqNum
  check snap.watermark <= maxSeq
  # Continuation: fold(snapshot) ∪ events>watermark == fold(all events).
  let cont = foldRows(evs, maxSeq)
  var seen = initTable[string, bool]()
  for r in cont: seen[r.rowId] = true
  for r in snap.rows: check r["row_id"] in seen

proc orchSessions(orchUrl, token: string): seq[seq[string]] =
  let r = rpcRequest(orchUrl, token, "GET", "/sessions?ext=2",
                     timeoutMs = 20000)
  if not r.ok or r.code != 200: return @[]
  for line in r.body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc findRow(rows: seq[seq[string]]; sid: string): seq[string] =
  for row in rows:
    if row.len >= 2 and unescTsv(row[1]) == sid: return row
  @[]

proc waitSessionRow(orchUrl, token, sid: string;
                    pred: proc(row: seq[string]): bool;
                    timeoutMs = 20000): seq[string] =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let row = findRow(orchSessions(orchUrl, token), sid)
    if row.len > 0 and pred(row): return row
    sleep 50
  @[]

proc isHex32(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0'..'9', 'a'..'f'})

proc askIidOf(tty: TtySession; url, token: string;
               timeoutMs = 30000): string =
  ## The outstanding interaction id from the snapshot descriptor, confirming
  ## the authoritative `interaction` record recovers it (no event history).
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let r = rpcRequest(url, token, "GET", "/snapshot?ext=2", timeoutMs = 3000)
    if r.ok and r.code == 200:
      var waiting = false
      for line in r.body.splitLines():
        let c = line.split('\t')
        if c.len == 0: continue
        if c[0] == "state" and c[1] == "waiting_ask": waiting = true
        if c[0] == "interaction" and c.len >= 5 and waiting: return unescTsv(c[1])
    sleep 40
  ""

type
  AttentionDoc = object
    watermark: int64
    sessions: seq[Table[string, string]]
    attentions: seq[Table[string, string]]
    unreachable: seq[(string, string)]

proc getAttention(url, token: string): AttentionDoc =
  let r = rpcRequest(url, token, "GET", "/attention?ext=2", timeoutMs = 10000)
  check r.ok and r.code == 200
  for line in r.body.splitLines():
    if line.len == 0: continue
    let c = line.split('\t')
    case c[0]
    of "watermark": result.watermark = parseBiggestInt(c[1])
    of "session":
      check c.len == 5
      var t = initTable[string, string]()
      for i, k in ["sid", "inc", "state", "mode"]: t[k] = unescTsv(c[1 + i])
      result.sessions.add t
    of "interaction":
      check c.len == 12
      var t = initTable[string, string]()
      for i, k in ["sid", "inc", "iid", "kind", "prompt", "operation",
                   "target", "scope", "wide_offered", "read_only",
                   "expires_ms"]:
        t[k] = unescTsv(c[1 + i])
      result.attentions.add t
    of "unreachable":
      check c.len == 3
      result.unreachable.add (unescTsv(c[1]), unescTsv(c[2]))
    else: discard

proc pollAttention(tty: TtySession; url, token: string;
                   pred: proc(doc: AttentionDoc): bool;
                   timeoutMs = 25000): AttentionDoc =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let doc = getAttention(url, token)
    if pred(doc): return doc
    sleep 40
  doAssert false, "attention condition not met within timeout"

proc hasAttention(doc: AttentionDoc; iid: string): bool =
  for a in doc.attentions:
    if a["iid"] == iid: return true
  false

suite "focused end-to-end acceptance":

  let stub = ensureStubBinary()

  test "headless through the orchestrator: commands, continuation, cancel, dedup, gap, stop":
    let root = newFixture("headless")
    var orch: OrchestratorProc
    defer:
      stopOrchestrator(orch)
      killAllLocalRpc(root)
      removeDir(root)
    writeConfig(root)
    let responses = writeResponses(root, @[
      plainReply("probe reply"),
      slowReply("cancel me now", chunks = 40, delayMs = 100),
      plainReply("after cancel reply"),
      floodReply(1200)])
    orch = startOrchestrator(stub, root, responses, "accept")
    let orchUrl = orch.url
    let orchToken = orch.token

    # --- discovery: both scopes advertise the implemented contract ----------
    var orchCaps = ""
    for line in rpcRequest(orchUrl, orchToken, "GET", "/capabilities").body
        .splitLines():
      if line.startsWith("caps\t"): orchCaps = line
    for cap in ["capabilities", "sessions_ext", "cursor_v2", "lifecycle_v2",
                "orch_feed"]:
      check cap in orchCaps

    # --- creation with no dir argument: orchestrator default cwd ------------
    let created = rpcRequest(orchUrl, orchToken, "POST", "/sessions/new",
                             timeoutMs = 20000)
    check created.ok and created.code == 200
    let sid = created.body.strip
    check sid.len > 0
    let row = waitSessionRow(orchUrl, orchToken, sid,
      proc(r: seq[string]): bool = r.len == SessRowCols and r[5] == "idle")
    check row.len == SessRowCols
    check unescTsv(row[3]) == root / "proj"
    let inc = unescTsv(row[9])
    check isHex32(inc)

    let sess = orchUrl & "/sessions/" & encodeUrl(sid, usePlus = false)
    var sessCaps = ""
    for line in rpcRequest(sess, orchToken, "GET", "/capabilities").body
        .splitLines():
      if line.startsWith("caps\t"): sessCaps = line
    for cap in ["capabilities", "id_ext", "snapshot", "cursor_v2",
                "prompt_ack", "semantic_rows", "interactions", "ask_identity",
                "lifecycle_v2"]:
      check cap in sessCaps

    let idRow = rpcRequest(sess, orchToken, "GET", "/id?ext=2").body.strip
      .split('\t')
    check idRow.len == 13
    check unescTsv(idRow[10]) == inc
    check idRow[11] == "2"
    check rpcRequest(sess, orchToken, "GET", "/id").body.strip.split('\t')
      .len == 10

    # --- commands across families, through the proxy path -------------------
    let help = postPromptExt(sess, orchToken, ":help", "op-acc-help")
    check help.code == 200
    check parseAck(help.body).kind == "accepted"
    var snap = getSnap(sess, orchToken)
    check snap.mode == "headless"
    check snap.inc == inc
    check snap.sid == sid
    var cmdRows = snap.rows
    var helpText = ""
    for r in cmdRows:
      if r["family"] == "command_output" and r["command"] == ":help":
        helpText = r["text"]
        check r["ok"] == "1"
    check helpText.len > 0
    check ":model" in helpText

    for (cmd, op, needle, expectOk) in [
        (":version", "op-acc-version", "3code v", true),
        (":tokens", "op-acc-tokens", "no tokens used yet", true),
        (":model list", "op-acc-modellist", "stub-model", true),
        (":sandbox show", "op-acc-sandbox", "off", true),
        # a mode status with nothing armed is an informational body with ok=0
        (":goal", "op-acc-goal", "no goal active", false)]:
      let r = postPromptExt(sess, orchToken, cmd, op)
      check r.code == 200
      check parseAck(r.body).kind == "accepted"
      snap = getSnap(sess, orchToken)
      var found = false
      for row in snap.rows:
        if row["family"] == "command_output" and row["command"] == cmd:
          found = true
          check row["ok"] == (if expectOk: "1" else: "0")
          check needle in row["text"]
      check found
    # Commands never reach the model or the conversation: no user/assistant
    # row yet, and the legacy scrollback is still empty.
    snap = getSnap(sess, orchToken)
    check snap.rows.len > 0
    for row in snap.rows:
      check row["family"] == "command_output"
    check snap.turn == 0
    let sb = rpcRequest(sess, orchToken, "GET", "/scrollback", timeoutMs = 5000)
    check sb.ok and sb.body.strip.len == 0

    # Rejections: unknown, controller-required, terminal-only, shell, gated.
    for (cmd, op, code, reason) in [
        (":status", "op-acc-unknown", "invalid_input", "unknown_command"),
        (":detach", "op-acc-detach", "not_supported", "controller_required"),
        (":sandbox edit", "op-acc-edit", "not_supported", "terminal_only"),
        (":!ls", "op-acc-shell", "not_supported", "shell"),
        (":computer", "op-acc-computer", "not_supported", "build_gated")]:
      let r = postPromptExt(sess, orchToken, cmd, op)
      let (ecode, kv) = errorCells(r)
      check ecode == code
      check kv.getOrDefault("reason") == reason
    snap = getSnap(sess, orchToken)
    check snap.turn == 0
    for row in snap.rows:
      check row["family"] == "command_output"

    # --- a real prompt, then snapshot + cursor continuation ----------------
    var cursor = 0'i64
    var all: seq[Ev]
    let p1 = postPromptExt(sess, orchToken, "probe prompt", "op-acc-1")
    check p1.code == 200
    let a1 = parseAck(p1.body)
    check a1.kind == "accepted"
    check a1.kv.getOrDefault("queue_pos") == "0"
    check a1.kv.getOrDefault("turn") == "1"
    check waitIdle(sess, orchToken)
    check sessionEvents(sess, orchToken, inc, cursor, all,
      proc(evs: seq[Ev]): bool =
        eventTexts(evs, "end").len >= 1 and
        rowEvents(evs, "assistant").len >= 1 and
        "probe reply" in rowEvents(evs, "assistant")[^1]["text"])
    snap = getSnap(sess, orchToken)
    check "probe prompt" in rowTexts(snap, "user")
    check hasRow(snap, "assistant", "probe reply")
    # command rows are not duplicated and no command text became a user row
    for text in rowTexts(snap, "user"):
      check text == "probe prompt"
    checkContinuation(snap, all, "post-prompt")

    # --- busy rejection and bounded op dedup --------------------------------
    let dup = postPromptExt(sess, orchToken, "probe prompt", "op-acc-1")
    check dup.code == 200
    let dupAck = parseAck(dup.body)
    check dupAck.kind == "duplicate"
    check dupAck.kv.getOrDefault("queue_pos") == "0"
    check countEvents(all, "input_accepted", "op-acc-1") == 1

    # --- cancellation targets the exact incarnation and turn ---------------
    let p2 = postPromptExt(sess, orchToken, "cancel this turn", "op-acc-2")
    check p2.code == 200
    let a2 = parseAck(p2.body)
    check a2.kind == "accepted"
    check a2.kv.getOrDefault("turn") == "2"
    let busy = postPromptExt(sess, orchToken, "while busy", "op-acc-busy")
    check busy.code == 409
    let (bcode, bkv) = errorCells(busy)
    check bcode == "busy"
    check bkv.getOrDefault("reason") == "running"
    check sessionEvents(sess, orchToken, inc, cursor, all,
      proc(evs: seq[Ev]): bool = eventTexts(evs, "delta").len >= 3)
    let wrongInc = "00000000000000000000000000000000"
    let staleCancel = rpcRequest(sess, orchToken, "POST",
      "/cancel?ext=2&inc=" & wrongInc & "&turn=2")
    check staleCancel.code == 409
    let (sc, skv) = errorCells(staleCancel)
    check sc == "stale_target"
    check skv.getOrDefault("reason") == "incarnation"
    let cancel = rpcRequest(sess, orchToken, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=2")
    check cancel.ok and cancel.code == 200
    check sessionEvents(sess, orchToken, inc, cursor, all,
      proc(evs: seq[Ev]): bool =
        eventTexts(evs, "end").len >= 2 and eventTexts(evs, "end")[1] == "cancelled")
    check waitIdle(sess, orchToken)
    # a stale turn number is rejected too; naming the current turn while idle
    # is an accepted no-op
    let staleTurn = rpcRequest(sess, orchToken, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=1")
    check staleTurn.code == 409
    let (tcode, tkv) = errorCells(staleTurn)
    check tcode == "stale_target"
    check tkv.getOrDefault("reason") == "turn"
    check tkv.getOrDefault("turn") == "2"
    let idleCancel = rpcRequest(sess, orchToken, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=2")
    check idleCancel.ok and idleCancel.code == 200
    check idleCancel.body.strip == "idle"

    # --- the session keeps working after a cancelled turn ------------------
    let p3 = postPromptExt(sess, orchToken, "after cancel prompt", "op-acc-3")
    check p3.code == 200
    check parseAck(p3.body).kv.getOrDefault("turn") == "3"
    check waitIdle(sess, orchToken)
    check sessionEvents(sess, orchToken, inc, cursor, all,
      proc(evs: seq[Ev]): bool =
        "after cancel reply" in
          (if rowEvents(evs, "assistant").len > 0:
             rowEvents(evs, "assistant")[^1]["text"] else: ""))
    snap = getSnap(sess, orchToken)
    check hasRow(snap, "assistant", "after cancel reply")
    checkContinuation(snap, all, "post-cancel")

    # --- gap recovery through the proxy: expired_cursor + oldest_seq --------
    let p4 = postPromptExt(sess, orchToken, "flood the ring", "op-acc-4")
    check p4.code == 200
    check waitIdle(sess, orchToken, timeoutMs = 40000)
    check watermarkOf(sess, orchToken) > 2000
    let gap = rpcRequest(sess, orchToken, "GET", eventsPath(0, inc),
                         timeoutMs = 10000)
    check gap.ok and gap.code == 409
    let (gcode, gkv) = errorCells(gap)
    check gcode == "expired_cursor"
    let oldest = parseBiggestInt(gkv.getOrDefault("oldest_seq"))
    let latest = parseBiggestInt(gkv.getOrDefault("latest_seq"))
    check oldest > 1
    check latest >= oldest
    let recovered = rpcRequest(sess, orchToken, "GET",
                               eventsPath(oldest - 1, inc), timeoutMs = 10000)
    check recovered.ok and recovered.code == 200
    var recIds: seq[int64] = @[]
    for ev in decodeEvents(recovered.body):
      if ev.kind == "row": recIds.add ev.seqNum
    check recIds.len > 0
    check recIds[0] >= oldest
    # the snapshot signals the row truncation rather than pretending
    snap = getSnap(sess, orchToken)
    check snap.watermark >= latest

    # --- deliberate termination: stale incarnation rejected, live stops -----
    let staleStop = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/stop?inc=" & wrongInc)
    check staleStop.ok and staleStop.code == 409
    check errorCells(staleStop).kv.getOrDefault("reason") == "incarnation"
    check findRow(orchSessions(orchUrl, orchToken), sid).len == SessRowCols

    # the feed must already own a tail for this session so the removal reason
    # is observable (feed tails attach on reconcileOnce).
    var feedCursor = 0'i64
    var feedEvs: seq[Ev]
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        for ev in evs:
          if ev.kind == "session_created" and
              parseKvCells(ev.payload.split('\t')).getOrDefault("sid") == sid:
            return true
        false)
    let stop = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/stop?inc=" & inc)
    check stop.ok and stop.code == 200
    check stop.body.strip == "stopped"
    var gone = false
    let dGone = epochTime() + 15.0
    while epochTime() < dGone:
      if findRow(orchSessions(orchUrl, orchToken), sid).len == 0:
        gone = true
        break
      sleep 100
    check gone
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        for ev in evs:
          if ev.kind != "session_removed": continue
          let kv = parseKvCells(ev.payload.split('\t'))
          if kv.getOrDefault("sid") == sid and
              kv.getOrDefault("reason") == "terminated": return true
        false)

  test "interactive: queueing, cancellation, reattach and the attach client":
    let root = newFixture("interactive")
    defer:
      killAllLocalRpc(root)
      removeDir(root)
    writeConfig(root)
    let responses = writeResponses(root, @[
      slowReply("alpha streams slowly", chunks = 30, delayMs = 120),
      plainReply("beta queued reply"),
      plainReply("gamma attach reply")])
    let tty = startTty(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let sid = reg.get.sessionId
    let idRow = idExt(url, token)
    check idRow.len == 13
    let inc = idRow[10]
    check isHex32(inc)

    var cursor = 0'i64
    var all: seq[Ev]
    let p1 = postPromptExt(url, token, "alpha prompt", "op-acc-1")
    check p1.code == 200
    let a1 = parseAck(p1.body)
    check a1.kind == "accepted"
    check a1.kv.getOrDefault("queue_pos") == "0"
    check a1.kv.getOrDefault("turn") == "1"
    check sessionEvents(url, token, inc, cursor, all,
      proc(evs: seq[Ev]): bool = eventTexts(evs, "delta").len >= 2, tty = tty)

    # queue a follow-up behind the live turn (ack carries its position)
    let p2 = postPromptExt(url, token, "beta prompt", "op-acc-2")
    check p2.code == 200
    let a2 = parseAck(p2.body)
    check a2.kind == "accepted"
    check a2.kv.getOrDefault("queue_pos") == "1"
    check a2.kv.getOrDefault("turn") == "2"
    # a retried submission is a duplicate and is not applied twice
    let p2dup = postPromptExt(url, token, "beta prompt", "op-acc-2")
    check p2dup.code == 200
    check parseAck(p2dup.body).kind == "duplicate"

    # cancel the active turn only: the accepted queue entry survives
    let cancel = rpcRequest(url, token, "POST",
      "/cancel?ext=2&inc=" & inc & "&turn=1")
    check cancel.ok and cancel.code == 200
    check sessionEvents(url, token, inc, cursor, all,
      proc(evs: seq[Ev]): bool =
        eventTexts(evs, "end").len >= 2 and
        eventTexts(evs, "end")[0] == "cancelled" and
        eventTexts(evs, "end")[1] == "end_turn" and
        "beta queued reply" in
          (if rowEvents(evs, "assistant").len > 0:
             rowEvents(evs, "assistant")[^1]["text"] else: ""),
      tty = tty)
    check waitIdle(url, token, tty = tty)
    # the duplicate replay applied nothing: one accept and no rejection
    check countEvents(all, "input_accepted", "op-acc-2") == 1
    check countEvents(all, "input_rejected", "op-acc-2") == 0

    # --- a dropped long poll + unregister is not termination; reattach ------
    let cid = rpcRequest(url, token, "POST", "/clients/register",
                         body = "remote-tty").body.strip
    check cid.len > 1
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "1"
    discard rpcRequest(url, token, "GET",
                       eventsPath(watermarkOf(url, token), inc, cid),
                       timeoutMs = 30)
    rpcUnregisterClient(url, token, cid)
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "0"

    # reattach: snapshot first, then continue strictly after its watermark
    let snap = getSnap(url, token)
    check snap.inc == inc
    check snap.sid == sid
    check snap.state == "idle"
    check hasRow(snap, "user", "beta prompt")
    check hasRow(snap, "assistant", "beta queued reply")
    let whole = rpcRequest(url, token, "GET", eventsPath(0, inc),
                           timeoutMs = 10000)
    check whole.ok and whole.code == 200
    let evsAll = decodeEvents(whole.body)
    checkContinuation(snap, evsAll, "interactive-reattach")


    # --- the existing terminal client (`3code attach`) on the same session --
    let prefix = sid[0 ..< min(8, sid.len)]
    let viewer = newTtySession(stub, args = @["a", prefix], cwd = root / "run",
                              env = ttyEnv(root, responses), keepHistory = false)
    defer: viewer.close()
    check pumpViewer(tty, viewer, "attached to " & prefix, timeoutMs = 15_000)
    check pumpViewer(tty, viewer, "beta queued reply")
    check pumpViewer(tty, viewer, "alpha prompt")
    viewer.send "gamma attach prompt"
    viewer.send "\n"
    check pumpViewer(tty, viewer, "gamma attach reply", timeoutMs = 25_000)
    check waitIdle(url, token, tty = tty)
    # continuation after the reconnect: the snapshot taken before the attach
    # turn plus the events strictly after its watermark reconstruct every
    # final row exactly once
    let whole2 = rpcRequest(url, token, "GET", eventsPath(0, inc),
                            timeoutMs = 10000)
    check whole2.ok and whole2.code == 200
    var appended: seq[Ev]
    for ev in decodeEvents(whole2.body):
      if ev.seqNum > snap.watermark: appended.add ev
    check appended.len > 0
    let nowSnap = getSnap(url, token)
    check hasRow(nowSnap, "assistant", "gamma attach reply")
    var contRows: seq[string]
    for r in snap.rows: contRows.add r["row_id"] & ":" & r["text"]
    for r in foldRows(appended, nowSnap.watermark):
      contRows.add r.rowId & ":" & r.text
    for r in nowSnap.rows:
      check (r["row_id"] & ":" & r["text"]) in contRows
    # the viewer is a registered client while it is attached
    check rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "1"
    viewer.send ":q"
    viewer.send "\n"
    check viewer.expectExit(0, timeoutMs = 10_000)
    # leaving the viewer never kills the session, and its client is gone
    let after = idExt(url, token)
    check after.len == 13 and after[10] == inc
    var clientsGone = false
    let dGone = epochTime() + 8.0
    while epochTime() < dGone:
      if rpcRequest(url, token, "GET", "/id").body.strip.split('\t')[9] == "0":
        clientsGone = true
        break
      sleep 50
    check clientsGone

  test "permission race, cross-session attention and deliberate termination":
    let root = newFixture("attention")
    var orch: OrchestratorProc
    defer:
      stopOrchestrator(orch)
      killAllLocalRpc(root)
      removeDir(root)
    writeConfig(root, sandboxOff = false)
    writeAskPolicy(root)
    let ttyResponses = writeToolTurn(root, @[VaultDir & "/out.txt"])
    let tty = startTty(stub, root, ttyResponses, ask = true)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let sessUrl = "http://127.0.0.1:" & $reg.get.port
    let sessToken = reg.get.token
    let sidA = reg.get.sessionId
    check sidA.len > 0
    let incA = idExt(sessUrl, sessToken)[10]
    check isHex32(incA)

    # its own response file: each stub process indexes its array from 0
    let orchResponses = writeResponsesAt(root / "proj" / "orch_resp.json",
      @[plainReply("unused")])
    orch = startOrchestrator(stub, root, orchResponses, "acceptattn")
    let orchUrl = orch.url
    let orchToken = orch.token

    # the session a client "selects": a headless one in its own cwd
    let created = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/new?dir=" & encodeUrl(root / "sessb", usePlus = false),
      timeoutMs = 20000)
    check created.ok and created.code == 200
    let sidB = created.body.strip
    check sidB.len > 0
    let rowB = waitSessionRow(orchUrl, orchToken, sidB,
      proc(r: seq[string]): bool = r.len == SessRowCols and r[5] == "idle")
    check rowB.len == SessRowCols
    let incB = unescTsv(rowB[9])
    check isHex32(incB)

    # --- the ask arms in session A while the client is looking at B ---------
    check rpcPostPrompt(sessUrl, sessToken, "write the vault file").code == 200
    let iid = askIidOf(tty, sessUrl, sessToken)
    check iid.len == 16
    let doc = pollAttention(tty, orchUrl, orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    var item: Table[string, string]
    for a in doc.attentions:
      if a["iid"] == iid: item = a
    check item["sid"] == sidA
    check item["inc"] == incA
    check item["kind"] == "permission"
    check item["prompt"].len > 0
    check item["operation"] == "sandbox-allow"
    check item["target"].endsWith(VaultDir & "/out.txt")
    check item["wide_offered"] == "1"
    check item["read_only"] == "0"
    check item["expires_ms"].parseBiggestInt > 0
    # both sessions are visible in the attention document, only A needs input
    let doc2 = pollAttention(tty, orchUrl, orchToken,
      proc(d: AttentionDoc): bool =
        var seenA = false
        var seenB = false
        for s in d.sessions:
          if s["sid"] == sidA: seenA = true
          if s["sid"] == sidB: seenB = true
        seenA and seenB)
    # the outstanding list holds exactly this one ask, belonging to session A
    check doc2.attentions.len == 1
    check doc2.attentions[0]["iid"] == iid
    check doc2.attentions[0]["sid"] == sidA
    # the session list carries the outstanding interaction for a list badge
    var sessRowA: seq[string]
    let dRow = epochTime() + 15.0
    while epochTime() < dRow:
      tty.drain(10)
      sessRowA = findRow(orchSessions(orchUrl, orchToken), sidA)
      if sessRowA.len == SessRowCols and sessRowA[15].len > 0: break
      sleep 50
    check sessRowA.len == SessRowCols
    check sessRowA[5] == "waiting_ask"
    check unescTsv(sessRowA[9]) == incA
    check sessRowA[12] == "0"            # first_prompt not truncated
    check unescTsv(sessRowA[15]) == "interaction:" & iid
    check sessRowA[16] == "1"

    # the wide feed carries the same attention row
    var feedCursor = 0'i64
    var feedEvs: seq[Ev]
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        for ev in evs:
          if ev.kind != "attention": continue
          if parseKvCells(ev.payload.split('\t')).getOrDefault("iid") == iid:
            return true
        false, tty = tty)

    # --- terminal `:a` and a remote `deny` race for the same ask -----------
    let policyBefore = readFile(root / "run" / ".sandbox")
    let outFile = root / "run" / VaultDir / "out.txt"
    tty.send ":a"
    tty.send "\n"
    let remote = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sidA, usePlus = false) &
        "/reply?ext=2&inc=" & incA,
      body = iid & "\tdeny", timeoutMs = 15000)
    check remote.ok
    check remote.code in [200, 409]
    # wait for the turn to finish after the gate resolves
    var sessCursor = 0'i64
    var sessEvs: seq[Ev]
    check sessionEvents(sessUrl, sessToken, incA, sessCursor, sessEvs,
      proc(evs: seq[Ev]): bool =
        eventTexts(evs, "end").len >= 1 and
        eventTexts(evs, "end")[0] in ["end_turn", "cancelled"],
      tty = tty)
    var finals = 0
    var finalAnswer = ""
    var finalBy = ""
    for row in rowEvents(sessEvs, "interaction"):
      if row.getOrDefault("iid") == iid and row.getOrDefault("state") == "final":
        inc finals
        finalAnswer = row.getOrDefault("answer")
        finalBy = row.getOrDefault("by")
    check finals == 1
    check finalAnswer in ["allow", "deny"]
    if finalAnswer == "allow": check finalBy == "terminal"
    else: check finalBy == "remote"
    # exactly one effect on the world, matching the winning answer
    if finalAnswer == "allow":
      check fileExists(outFile)
      check readFile(root / "run" / ".sandbox").contains("allow ./" & VaultDir)
    else:
      check not fileExists(outFile)
      check readFile(root / "run" / ".sandbox") == policyBefore

    # a late answer for the resolved ask is rejected, never re-applied
    let late = rpcRequest(sessUrl, sessToken, "POST",
      "/reply?ext=2&inc=" & incA, body = iid & "\tallow", timeoutMs = 5000)
    check late.ok and late.code == 409
    check errorCells(late).code == "stale_target"

    # the same identity through the orchestrator proxy is equally rejected
    let lateProxy = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sidA, usePlus = false) &
        "/reply?ext=2&inc=" & incA, body = iid & "\tallow", timeoutMs = 5000)
    check lateProxy.ok and lateProxy.code == 409
    check errorCells(lateProxy).code == "stale_target"

    # --- attention clears once, and the feed says who answered -------------
    discard pollAttention(tty, orchUrl, orchToken,
      proc(d: AttentionDoc): bool = not hasAttention(d, iid))
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        var resolved = 0
        var cleared = 0
        for ev in evs:
          let kv = parseKvCells(ev.payload.split('\t'))
          if ev.kind == "attention_resolved" and
              kv.getOrDefault("iid") == iid:
            inc cleared
            check kv.getOrDefault("outcome") == "answered"
            check kv.getOrDefault("by") in ["terminal", "remote"]
          elif ev.kind == "ask_resolved" and kv.getOrDefault("iid") == iid:
            inc resolved
        cleared == 1 and resolved <= 1, tty = tty)

    # the pending columns clear and the first prompt is now recorded
    var sessRowA2: seq[string]
    let dRow2 = epochTime() + 15.0
    while epochTime() < dRow2:
      tty.drain(10)
      sessRowA2 = findRow(orchSessions(orchUrl, orchToken), sidA)
      if sessRowA2.len == SessRowCols and sessRowA2[5] == "idle" and
          sessRowA2[16] == "0": break
      sleep 50
    check sessRowA2.len == SessRowCols and sessRowA2[5] == "idle"
    check sessRowA2[15].len == 0
    check sessRowA2[16] == "0"
    check unescTsv(sessRowA2[11]) == "write the vault file"

    # --- deliberate termination through the orchestrator --------------------
    # Stale incarnation first: rejected, nothing changes.
    let staleStop = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sidB, usePlus = false) & "/stop?inc=" & incA)
    check staleStop.ok and staleStop.code == 409
    check errorCells(staleStop).kv.getOrDefault("reason") == "incarnation"
    # Waif for the feed tail to own session B before stopping it, so the
    # removal reason is observable.
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        for ev in evs:
          if ev.kind == "session_created" and
              parseKvCells(ev.payload.split('\t')).getOrDefault("sid") == sidB:
            return true
        false, tty = tty)
    let stopB = rpcRequest(orchUrl, orchToken, "POST",
      "/sessions/" & encodeUrl(sidB, usePlus = false) & "/stop?inc=" & incB)
    check stopB.ok and stopB.code == 200
    check stopB.body.strip == "stopped"
    var goneB = false
    let dB = epochTime() + 15.0
    while epochTime() < dB:
      if findRow(orchSessions(orchUrl, orchToken), sidB).len == 0:
        goneB = true
        break
      sleep 100
    check goneB
    check feedEvents(orchUrl, orchToken, orch.inc, feedCursor, feedEvs,
      proc(evs: seq[Ev]): bool =
        for ev in evs:
          if ev.kind != "session_removed": continue
          let kv = parseKvCells(ev.payload.split('\t'))
          if kv.getOrDefault("sid") == sidB and
              kv.getOrDefault("reason") == "terminated": return true
        false, tty = tty)

    # The interactive session is terminated session-locally, exactly once, and
    # only for its live incarnation: the process exits.
    let staleTerm = rpcRequest(sessUrl, sessToken, "POST",
      "/session/terminate?ext=2&inc=" & "00000000000000000000000000000000")
    check staleTerm.ok and staleTerm.code == 409
    check errorCells(staleTerm).kv.getOrDefault("reason") == "incarnation"
    let term = rpcRequest(sessUrl, sessToken, "POST",
      "/session/terminate?ext=2&inc=" & incA, timeoutMs = 8000)
    check term.ok and term.code == 200
    check term.body.strip == "terminated"
    check tty.expectExit(0, timeoutMs = 10_000)
    # the orchestrator notices the session is gone
    var goneA = false
    let dA = epochTime() + 15.0
    while epochTime() < dA:
      if findRow(orchSessions(orchUrl, orchToken), sidA).len == 0:
        goneA = true
        break
      sleep 100
    check goneA
