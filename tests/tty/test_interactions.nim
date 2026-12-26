discard """
  disabled: "win"
"""
## Identified structured command interactions (docs/remote-frontend.md §10).
## Covers descriptors, exact identity matching, defaults, validation retry,
## cancellation, snapshot recovery/reconnect mid-interaction, choice
## out-of-range, confirm, and competing terminal/remote answers where the
## first valid answer by identity wins.
import std/[httpcore, json, net, options, os, osproc, sequtils, strscans,
            streams, strtabs, strutils, tables, times, unittest, uri]
import tty_expect
import stub_helpers
import threecode/rpcclient

type
  HeadlessProc = object
    url: string
    token: string
    child: Process

  Ack = object
    kind: string
    code: string
    kv: Table[string, string]

  SnapRow = object
    rowId, family, state, iid, kind, outcome, answer, by, lastError,
      command, text: string

  SnapDoc = object
    watermark: int64
    rows: seq[SnapRow]
    interactions: seq[seq[string]]
    raw: string

  HttpServerArg = object
    sock: Socket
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

proc startFailServer(maxReqs = 12): LocalHttpServer =
  let sock = newSocket()
  sock.setSockOpt(OptReuseAddr, true)
  sock.bindAddr(Port(0), "127.0.0.1")
  sock.listen()
  let port = uint16(sock.getLocalAddr()[1])
  result = LocalHttpServer(sock: sock, port: port)
  createThread(result.thr, httpServerThread,
               HttpServerArg(sock: sock, maxReqs: maxReqs,
                             stop: addr result.stop))

proc stopLocalHttp(s: LocalHttpServer) =
  s.stop = true
  try:
    let wake = newSocket()
    wake.connect("127.0.0.1", Port(s.port), timeout = 500)
    wake.close()
  except CatchableError: discard
  try: s.sock.close() except CatchableError: discard
  try: joinThread(s.thr) except CatchableError: discard

proc newFixture(name: string; config: string): string =
  result = getTempDir() / "3code_interactions" /
    (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "proj")
  createDir(result / "xdg" / "3code")
  writeFile(result / "xdg" / "3code" / "config", config)

proc stubConfig(root: string; experimentalProvider = "stub"): string =
  result = """
[settings]
current = "PROV.stub-model"
sandbox = off

[provider]
name = "PROV"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[test]
stub_responses = "RESP"
"""
  result = result.replace("PROV", experimentalProvider)
  result = result.replace("RESP", root / "run" / "stub_responses.json")

proc oauthConfig(root: string): string =
  result = """
[settings]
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
stub_responses = "RESP"
"""
  result = result.replace("RESP", root / "run" / "stub_responses.json")

proc writeResponses(root: string; texts: seq[string]): string =
  result = root / "run" / "stub_responses.json"
  var arr = newJArray()
  for t in texts:
    arr.add %*{"role": "assistant", "content": t,
      "usage": {"promptTokens": 2, "completionTokens": 1,
                "totalTokens": 3, "cachedTokens": 0}}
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

proc startHeadless(root, stub, responses: string;
                   extraArgs: seq[string] = @[]): HeadlessProc =
  let env = envTable(root)
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "proj",
                              args = @["--rpc=0"] & extraArgs, env = env,
                              options = {})
  var port = 0
  let listenLine = result.child.outputStream.readLine()
  discard listenLine.scanf("3code rpc listening on 127.0.0.1:$i", port)
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  let regPath = root / "xdg" / "3code" / "rpc" / $result.child.processID
  for _ in 0 ..< 200:
    if fileExists(regPath):
      let parsed = parseRegistryLine(readFile(regPath), regPath)
      if parsed.isSome and parsed.get.token.len > 0:
        result.token = parsed.get.token
        break
    sleep 20
  check result.token.len > 0

proc stopHeadless(hp: var HeadlessProc) =
  try: hp.child.terminate()
  except CatchableError: discard
  try: discard hp.child.waitForExit(timeout = 10000)
  except CatchableError: discard
  try: hp.child.close()
  except CatchableError: discard

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 200:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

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

proc postPromptExt(url, token, body: string; extra = ""): RpcResponse =
  var path = "/prompt?ext=2"
  if extra.len > 0: path.add "&" & extra
  rpcRequest(url, token, $HttpPost, path, body = body)

proc getInteractions(url, token: string): seq[seq[string]] =
  let r = rpcRequest(url, token, $HttpGet, "/interactions?ext=2")
  check r.ok and r.code == 200
  for line in r.body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc waitInteraction(url, token: string;
                     pred: proc(c: seq[string]): bool = nil;
                     timeoutMs = 15000): seq[string] =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    for c in getInteractions(url, token):
      if pred == nil or pred(c): return c
    sleep 25
  @[]

proc waitNoInteraction(url, token: string; timeoutMs = 15000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if getInteractions(url, token).len == 0: return true
    sleep 25
  false

proc postInteraction(url, token, iid, answer: string;
                     query = "ext=2"): RpcResponse =
  rpcRequest(url, token, $HttpPost, "/interactions/" & iid & "?" & query,
             body = answer)

proc waitIdle(url, token: string; timeoutMs = 15000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let id = rpcGetId(url, token)
    if id.isSome and not id.get.busy: return true
    sleep 25
  false

proc getSnap(url, token: string): SnapDoc =
  let r = rpcRequest(url, token, $HttpGet, "/snapshot?ext=2")
  check r.ok and r.code == 200
  result.raw = r.body
  for line in r.body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    case cells[0]
    of "watermark": result.watermark = parseBiggestInt(cells[1])
    of "row":
      check cells.len >= 22
      result.rows.add SnapRow(
        rowId: unescTsv(cells[1]), family: unescTsv(cells[2]),
        state: unescTsv(cells[3]), text: unescTsv(cells[5]),
        command: unescTsv(cells[12]), iid: unescTsv(cells[13]),
        kind: unescTsv(cells[14]), outcome: unescTsv(cells[15]),
        answer: unescTsv(cells[16]), by: unescTsv(cells[17]),
        lastError: unescTsv(cells[18]))
    of "interaction":
      check cells.len >= 21
      result.interactions.add cells[1 .. ^1]
    else: discard

proc pollEvents(url, token: string; cursor: var int64;
                all: var seq[RpcEvent]; timeoutMs = 400) =
  let r = rpcPollEvents(url, token, cursor, timeoutMs = timeoutMs)
  if not r.ok or r.code != 200: return
  for ev in r.events:
    if ev.seqNum > cursor: cursor = ev.seqNum
    all.add ev

proc waitFinalRow(tty: TtySession; url, token: string;
                  iid: string): tuple[row: SnapRow, found: bool] =
  var cursor = 0'i64
  var all: seq[RpcEvent]
  let deadline = epochTime() + 20.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    pollEvents(url, token, cursor, all, timeoutMs = 200)
    var finalRows = 0
    for ev in all:
      if ev.kind != "row": continue
      let kv = parseKvCells(ev.text.split('\t'))
      if kv.getOrDefault("family", "") != "interaction": continue
      if kv.getOrDefault("iid", "") != iid: continue
      if kv.getOrDefault("state", "") == "final":
        inc finalRows
        result.row = SnapRow(
          rowId: kv.getOrDefault("row_id", ""),
          family: "interaction", state: "final",
          iid: kv.getOrDefault("iid", ""),
          kind: kv.getOrDefault("kind", ""),
          outcome: kv.getOrDefault("outcome", ""),
          answer: kv.getOrDefault("answer", ""),
          by: kv.getOrDefault("by", ""),
          command: kv.getOrDefault("command", ""))
        result.found = true
    if result.found and finalRows == 1:
      return
    sleep 20
  discard

proc rowsKv(events: seq[RpcEvent]; family: string): seq[Table[string, string]] =
  for ev in events:
    if ev.kind != "row": continue
    let kv = parseKvCells(ev.text.split('\t'))
    if kv.getOrDefault("family", "") == family: result.add kv

suite "structured command interactions":
  let stub = ensureStubBinary()

  test "text validation retry, default and snapshot recovery":
    let root = newFixture("text_retry", "")
    defer: removeDir(root)
    writeFile(root / "xdg" / "3code" / "config", stubConfig(root))
    let responses = writeResponses(root, @[])
    var hp = startHeadless(root, stub, responses, @["--experimental"])
    defer: stopHeadless(hp)

    let p = postPromptExt(hp.url, hp.token, ":provider update stub")
    check p.ok and p.code == 200
    check parseAck(p.body).kind == "accepted"

    let desc = waitInteraction(hp.url, hp.token)
    check desc.len >= 21
    let iid = desc[1]
    check iid.len == 16
    check desc[2] == "text"
    check desc[3].contains("models")
    check desc[4] == "stub-model"       # default
    check desc[5] == "0"                # not required (empty = default)
    check desc[6] == ":provider update stub"
    check desc[19].startsWith("regex:")

    # A reconnecting client recovers the pending descriptor from the
    # snapshot alone, without needing the opening event.
    let snap0 = getSnap(hp.url, hp.token)
    check snap0.interactions.len == 1
    var d0 = snap0.interactions[0]
    check d0[0] == iid                   # iid
    check d0[1] == "text"                # kind
    check d0[2].contains("models")       # prompt
    check d0[3] == "stub-model"          # default
    check d0[18].startsWith("regex:")    # validate
    var openRow: SnapRow
    var sawOpen = false
    for r in snap0.rows:
      if r.family == "interaction" and r.iid == iid:
        openRow = r; sawOpen = true
    check sawOpen
    check openRow.state == "open"
    check openRow.kind == "text"

    # Invalid response: 400 validation_failed, same iid stays outstanding
    # with last_error republished in both the route and the snapshot.
    let bad = postInteraction(hp.url, hp.token, iid, "bogus")
    check bad.ok and bad.code == 400
    let be = errorCells(bad)
    check be.code == "invalid_input"
    check be.kv["reason"] == "validation_failed"
    check be.kv["iid"] == iid
    let desc2 = waitInteraction(hp.url, hp.token,
      proc(c: seq[string]): bool = c.len >= 21 and c[1] == iid and
                                  c[20] == "validation_failed")
    check desc2[1] == iid
    check desc2[20] == "validation_failed"
    let snap1 = getSnap(hp.url, hp.token)
    check snap1.interactions.len == 1
    check snap1.interactions[0][0] == iid
    check snap1.interactions[0][19] == "validation_failed"

    # Valid retry on the same identity resolves it once.
    let good = postInteraction(hp.url, hp.token, iid, "stub-model")
    check good.ok and good.code == 200
    let ga = parseAck(good.body)
    check ga.kind == "answered"
    check ga.kv["iid"] == iid
    check ga.kv["answer"] == "stub-model"
    check ga.kv["outcome"] == "answered"

    check waitNoInteraction(hp.url, hp.token)
    check waitIdle(hp.url, hp.token)
    let snap2 = getSnap(hp.url, hp.token)
    check snap2.interactions.len == 0
    var finalRow: SnapRow
    var sawFinal = false
    for r in snap2.rows:
      if r.family == "interaction" and r.iid == iid and r.state == "final":
        finalRow = r; sawFinal = true
    check sawFinal
    check finalRow.outcome == "answered"
    check finalRow.answer == "stub-model"
    check finalRow.by == "remote"
    var cursor = 0'i64
    var all: seq[RpcEvent]
    pollEvents(hp.url, hp.token, cursor, all, timeoutMs = 300)
    check rowsKv(all, "command_output").len >= 1
    check all.filterIt(it.kind == "interaction").len >= 2

    # Empty answer uses the descriptor default.
    let p2 = postPromptExt(hp.url, hp.token, ":provider update stub")
    check p2.ok and p2.code == 200
    let dflt = waitInteraction(hp.url, hp.token)
    check dflt.len >= 21
    let iid2 = dflt[1]
    check iid2 != iid
    check dflt[4] == "stub-model"
    let byDefault = postInteraction(hp.url, hp.token, iid2, "")
    check byDefault.ok and byDefault.code == 200
    check parseAck(byDefault.body).kv["answer"] == "stub-model"
    check waitNoInteraction(hp.url, hp.token)
    check waitIdle(hp.url, hp.token)

  test "confirm with defaults and validation retry":
    let root = newFixture("confirm", "")
    defer: removeDir(root)
    writeFile(root / "xdg" / "3code" / "config", oauthConfig(root))
    let responses = writeResponses(root, @[])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)

    let p = postPromptExt(hp.url, hp.token, ":provider edit openai")
    check p.ok and p.code == 200
    let nameDesc = waitInteraction(hp.url, hp.token)
    check nameDesc.len >= 21
    check nameDesc[2] == "text"
    check nameDesc[3].contains("name")
    check nameDesc[4] == "openai"
    let iidName = nameDesc[1]
    let nameOk = postInteraction(hp.url, hp.token, iidName, "")
    check nameOk.ok and nameOk.code == 200
    check parseAck(nameOk.body).kv["answer"] == "openai"

    let conf = waitInteraction(hp.url, hp.token)
    check conf.len >= 21
    check conf[1] != iidName
    check conf[2] == "confirm"
    check conf[3].contains("re-login")
    check conf[4] == "no"
    check conf[17].len > 0               # yes_label
    check conf[18].len > 0               # no_label
    let iidConf = conf[1]
    let badConf = postInteraction(hp.url, hp.token, iidConf, "maybe")
    check badConf.ok and badConf.code == 400
    let bce = errorCells(badConf)
    check bce.code == "invalid_input"
    check bce.kv["reason"] == "validation_failed"
    check bce.kv["iid"] == iidConf
    let retried = postInteraction(hp.url, hp.token, iidConf, "no")
    check retried.ok and retried.code == 200
    check parseAck(retried.body).kv["answer"] == "no"

    let modelsDesc = waitInteraction(hp.url, hp.token)
    check modelsDesc.len >= 21
    check modelsDesc[2] == "text"
    check modelsDesc[3].contains("models")
    check modelsDesc[4] == "gpt-5.4"
    let modelsOk = postInteraction(hp.url, hp.token, modelsDesc[1], "")
    check modelsOk.ok and modelsOk.code == 200
    check parseAck(modelsOk.body).kv["answer"] == "gpt-5.4"
    check waitNoInteraction(hp.url, hp.token)
    check waitIdle(hp.url, hp.token)

  test "choice out-of-range and cancellation":
    let srv = startFailServer()
    defer: stopLocalHttp(srv)
    let root = newFixture("choice", "")
    defer: removeDir(root)
    writeFile(root / "xdg" / "3code" / "config", stubConfig(root))
    let responses = writeResponses(root, @[])
    var hp = startHeadless(root, stub, responses, @["--experimental"])
    defer: stopHeadless(hp)

    let p = postPromptExt(hp.url, hp.token,
      ":provider add http://127.0.0.1:" & $srv.port & "/v1")
    check p.ok and p.code == 200

    var iid = ""
    # name (default) -> api key -> models -> retry choice
    for step in 0 ..< 3:
      let d = waitInteraction(hp.url, hp.token,
        proc(c: seq[string]): bool = c.len >= 21 and c[1] != iid)
      check d.len >= 21
      iid = d[1]
      if step == 0:
        check d[2] == "text"
        check d[4].len > 0
        let r = postInteraction(hp.url, hp.token, iid, "")
        check r.ok and r.code == 200
      elif step == 1:
        check d[2] == "text"
        check d[3].contains("api key")
        # no secret default in the descriptor
        check d[4] == "-"
        let r = postInteraction(hp.url, hp.token, iid, "test-key")
        check r.ok and r.code == 200
      else:
        check d[2] == "text"
        check d[3].contains("models")
        let r = postInteraction(hp.url, hp.token, iid, "some-model")
        check r.ok and r.code == 200

    let choice = waitInteraction(hp.url, hp.token,
      proc(c: seq[string]): bool = c.len >= 27 and c[2] == "choice")
    check choice.len >= 27
    let choiceIid = choice[1]
    check choice[4] == "retry"
    check choice[21] == "retry"
    check choice[22] == "retry models"
    check choice[23] == "rekey"
    check choice[25] == "cancel"

    let oor = postInteraction(hp.url, hp.token, choiceIid, "bogus")
    check oor.ok and oor.code == 400
    let oe = errorCells(oor)
    check oe.code == "invalid_input"
    check oe.kv["reason"] == "out_of_range"
    check oe.kv["iid"] == choiceIid
    let after = waitInteraction(hp.url, hp.token,
      proc(c: seq[string]): bool = c.len >= 21 and c[1] == choiceIid and
                                  c[20] == "out_of_range")
    check after[1] == choiceIid

    # Unexpected id / stale identity do not touch the outstanding choice.
    let unknown = postInteraction(hp.url, hp.token, "deadbeefdeadbeef", "retry")
    check unknown.ok and unknown.code == 409
    check errorCells(unknown).kv["reason"] == "unknown"
    let stale = postInteraction(hp.url, hp.token, "deadbeefdeadbeef", "retry")
    check errorCells(stale).kv["message"] == "stale interaction"

    # Explicit cancellation resolves with outcome cancelled.
    let cancelled = postInteraction(hp.url, hp.token, choiceIid, "",
                                    "ext=2&cancel=1")
    check cancelled.ok and cancelled.code == 200
    let ca = parseAck(cancelled.body)
    check ca.kind == "cancelled"
    check ca.kv["iid"] == choiceIid
    check ca.kv["outcome"] == "cancelled"
    check waitNoInteraction(hp.url, hp.token)
    check waitIdle(hp.url, hp.token)
    let snap = getSnap(hp.url, hp.token)
    check snap.interactions.len == 0
    var sawCancel = false
    for r in snap.rows:
      if r.family == "interaction" and r.state == "final" and
          r.iid == choiceIid:
        if r.outcome == "cancelled" and r.answer == "cancel" and
            r.by == "remote":
          sawCancel = true
    check sawCancel

  test "invalid response, identity errors and cancellation":
    let root = newFixture("invalid_cancel", "")
    defer: removeDir(root)
    writeFile(root / "xdg" / "3code" / "config", stubConfig(root))
    let responses = writeResponses(root, @[])
    var hp = startHeadless(root, stub, responses, @["--experimental"])
    defer: stopHeadless(hp)

    let p = postPromptExt(hp.url, hp.token, ":provider add")
    check p.ok and p.code == 200
    let desc = waitInteraction(hp.url, hp.token)
    check desc.len >= 21
    let iid = desc[1]
    check desc[2] == "text"
    check desc[5] == "1"                # required
    check desc[4] == "-"                # no default
    check desc[19] == "nonempty"

    let empty = postInteraction(hp.url, hp.token, iid, "")
    check empty.ok and empty.code == 400
    let ee = errorCells(empty)
    check ee.code == "invalid_input"
    check ee.kv["reason"] == "empty"
    check ee.kv["iid"] == iid

    let badInc = postInteraction(hp.url, hp.token, iid, "value",
      "ext=2&inc=00000000000000000000000000000000")
    check badInc.ok and badInc.code == 409
    let bie = errorCells(badInc)
    check bie.code == "stale_target"
    check bie.kv["message"] == "incarnation mismatch"
    check bie.kv["reason"] == "incarnation"
    check bie.kv["iid"] == iid

    let unknown = postInteraction(hp.url, hp.token, "0123456789abcdef", "value")
    check unknown.ok and unknown.code == 409
    let ue = errorCells(unknown)
    check ue.code == "stale_target"
    check ue.kv["reason"] == "unknown"

    # Cancel through POST /cancel.
    let cancel = rpcRequest(hp.url, hp.token, $HttpPost, "/cancel")
    check cancel.ok and cancel.code == 200
    check cancel.body.strip == "ok"
    let finalRow = waitFinalRow(nil, hp.url, hp.token, iid)
    check finalRow.found
    check finalRow.row.outcome == "cancelled"
    check finalRow.row.by == "remote"
    check waitNoInteraction(hp.url, hp.token)
    check waitIdle(hp.url, hp.token)
    let after = postInteraction(hp.url, hp.token, iid, "value")
    check after.ok and after.code == 409
    check errorCells(after).kv["reason"] == "resolved"

  test "competing terminal and remote answers: first valid wins":
    let root = newFixture("race", "")
    defer: removeDir(root)
    writeFile(root / "xdg" / "3code" / "config", stubConfig(root))
    let responses = writeResponses(root, @[])
    let tty = newTtySession(stub, args = @["-i"], cwd = root / "run",
                            env = ttyEnv(root, responses), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token

    let p = postPromptExt(url, token, ":provider edit stub")
    check p.ok and p.code == 200
    # wait for the first interaction while draining the tty
    var desc: seq[string]
    let deadline = epochTime() + 20.0
    while epochTime() < deadline and desc.len == 0:
      tty.drain(10)
      for c in getInteractions(url, token):
        if c.len >= 21 and c[2] == "text" and c[3].contains("name"):
          desc = c
      sleep 20
    check desc.len >= 21
    let iid = desc[1]
    check desc[4] == "stub"

    # The terminal answers first.
    tty.send "term-stub"
    tty.send "\n"
    var finalRow: SnapRow
    var found = false
    let fdeadline = epochTime() + 20.0
    while epochTime() < fdeadline and not found:
      tty.drain(10)
      let r = waitFinalRow(tty, url, token, iid)
      if r.found:
        finalRow = r.row
        found = true
      sleep 20
    check found
    check finalRow.outcome == "answered"
    check finalRow.answer == "term-stub"
    check finalRow.by == "terminal"

    # The remote answer for the same identity loses the race.
    let late = postInteraction(url, token, iid, "remote-stub")
    check late.ok and late.code == 409
    let le = errorCells(late)
    check le.code == "stale_target"
    check le.kv["reason"] == "resolved"

    # Exactly one final row for that identity.
    var cursor = 0'i64
    var all: seq[RpcEvent]
    let edeadline = epochTime() + 10.0
    while epochTime() < edeadline:
      tty.drain(10)
      pollEvents(url, token, cursor, all, timeoutMs = 200)
      if all.filterIt(it.kind == "row").len > 0: break
    var finals = 0
    for ev in all:
      if ev.kind != "row": continue
      let kv = parseKvCells(ev.text.split("\t"))
      if kv.getOrDefault("family", "") == "interaction" and
          kv.getOrDefault("iid", "") == iid and
          kv.getOrDefault("state", "") == "final":
        inc finals
    check finals == 1

    # Cancel the follow-up interaction so the session goes idle.
    discard rpcRequest(url, token, $HttpPost, "/cancel")
    check waitNoInteraction(url, token)
    let idleDeadline = epochTime() + 15.0
    while epochTime() < idleDeadline:
      tty.drain(10)
      let id = rpcGetId(url, token)
      if id.isSome and not id.get.busy: break
      sleep 25
    let idEnd = rpcGetId(url, token)
    check idEnd.isSome and not idEnd.get.busy
    tty.expectAlive()
