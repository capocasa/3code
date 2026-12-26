discard """
  disabled: "win"
"""
## Shared input interpretation, queueing and command detection; v2 input
## acknowledgements and bounded operation dedup (docs/remote-frontend.md §8).
## Covers: verbatim multiline prompts, escaped command-like text, unknown
## commands never reaching the model, empty/busy/queue acknowledgements,
## interactive queued follow-ups, duplicate submissions of accepted and
## rejected ops, bounded dedup eviction, and response loss after acceptance.
import std/[httpcore, json, net, options, os, osproc, sequtils, strformat,
            strscans, streams, strtabs, strutils, tables, times, unittest, uri]
import tty_expect
import stub_helpers
import threecode/rpcclient

type
  HeadlessProc = object
    url: string
    token: string
    child: Process

  Ack = object
    kind: string          ## accepted | duplicate | error | answered
    code: string          ## error code when kind == "error"
    kv: Table[string, string]

proc newFixture(name: string): string =
  result = getTempDir() / "3code_input_ack" /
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

proc startHeadless(root, stub, responses: string): HeadlessProc =
  let env = envTable(root)
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "proj",
                              args = @["--rpc=0"], env = env, options = {})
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
  let line = body.strip()
  let cells = line.split('\t')
  doAssert cells.len >= 1, "empty response body"
  result.kind = cells[0]
  if result.kind == "error":
    doAssert cells.len >= 2, "malformed error body: " & body
    result.code = cells[1]
    result.kv = parseKvCells(cells[2 .. ^1])
  else:
    result.kv = parseKvCells(cells[1 .. ^1])

proc postPromptExt(url, token, body, op: string): RpcResponse =
  var path = "/prompt?ext=2"
  if op.len > 0:
    path.add "&op=" & encodeUrl(op, usePlus = false)
  rpcRequest(url, token, $HttpPost, path, body = body)

proc eventsText(events: seq[RpcEvent]; kind: string): seq[string] =
  for ev in events:
    if ev.kind == kind: result.add ev.text

proc userTexts(events: seq[RpcEvent]): seq[string] =
  result = eventsText(events, "user")

proc waitHeadlessIdle(url, token: string; timeoutMs = 20000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let id = rpcGetId(url, token)
    if id.isSome and not id.get.busy: return true
    sleep 25
  false

proc pollInto(url, token: string; cursor: var int64; all: var seq[RpcEvent];
              timeoutMs = 300): bool =
  let r = rpcPollEvents(url, token, cursor, timeoutMs = timeoutMs)
  if not r.ok or r.code != 200: return false
  for ev in r.events:
    if ev.seqNum > cursor: cursor = ev.seqNum
    all.add ev
  true

proc waitEvent(headless: bool; tty: TtySession; url, token: string;
               cursor: var int64; all: var seq[RpcEvent];
               pred: proc(evs: seq[RpcEvent]): bool;
               timeoutMs = 20000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    discard pollInto(url, token, cursor, all,
                     timeoutMs = (if headless: 400 else: 80))
    if pred(all): return true
    sleep 10
  false

proc rawPromptRequest(url, token, path, body: string): Socket =
  ## Send a complete POST and keep the socket open without reading the
  ## response, modelling a lost response after the server accepted the input.
  let hostPort = url.replace("http://", "")
  let colon = hostPort.find(':')
  let host = hostPort[0 ..< colon]
  let portNum = parseInt(hostPort[colon + 1 .. ^1])
  result = newSocket()
  result.connect(host, Port(portNum))
  let req = "POST " & path & " HTTP/1.1\r\n" &
            "Host: " & host & ":" & $portNum & "\r\n" &
            "Authorization: Bearer " & token & "\r\n" &
            "Content-Type: text/plain; charset=utf-8\r\n" &
            "Content-Length: " & $body.len & "\r\n" &
            "Connection: close\r\n\r\n" & body
  result.send(req)

proc opEvents(events: seq[RpcEvent]; kind, op: string): seq[Table[string, string]] =
  for ev in events:
    if ev.kind != kind: continue
    let kv = parseKvCells(ev.text.split('\t'))
    if kv.getOrDefault("op", "") == op: result.add kv

proc rowKv(events: seq[RpcEvent]; family: string): seq[Table[string, string]] =
  for ev in events:
    if ev.kind != "row": continue
    let kv = parseKvCells(ev.text.split('\t'))
    if kv.getOrDefault("family", "") == family: result.add kv

suite "input interpretation, queueing and acknowledgements":
  let stub = ensureStubBinary()

  test "headless: verbatim multiline, escaped colon, unknown and empty input":
    let root = newFixture("headless_interpret")
    defer: removeDir(root)
    let responses = writeResponses(root, @[plainReply("first reply"),
                                           plainReply("second reply")])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    let url = hp.url
    let token = hp.token

    # capability truth for the v2 input contract
    let caps = rpcRequest(url, token, $HttpGet, "/capabilities")
    check caps.code == 200
    var capsLine, limitsLine: string
    for line in caps.body.splitLines():
      if line.startsWith("caps\t"): capsLine = line
      if line.startsWith("limits\t"): limitsLine = line
    check "prompt_ack" in capsLine.split('\t')[1].split(',')
    check "op_dedup_cap=128" in limitsLine
    check "op_dedup_window_s=300" in limitsLine

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # empty input -> structured rejection with op, no turn
    let empty = postPromptExt(url, token, "", "op-empty")
    check empty.code == 400
    let ea = parseAck(empty.body)
    check ea.kind == "error" and ea.code == "invalid_input"
    check ea.kv.getOrDefault("reason") == "empty"
    check ea.kv.getOrDefault("op") == "op-empty"

    # malformed op id
    let badOp = rpcRequest(url, token, $HttpPost,
      "/prompt?ext=2&op=" & encodeUrl("bad op!", usePlus = false), body = "hi")
    check badOp.code == 400
    let ba = parseAck(badOp.body)
    check ba.kind == "error" and ba.code == "invalid_input"
    check ba.kv.getOrDefault("reason") == "op_id"

    # unknown colon command is rejected on both v2 and legacy v1, never forwarded
    let unk = postPromptExt(url, token, ":frobnicate x", "op-unknown")
    check unk.code == 400
    let ua = parseAck(unk.body)
    check ua.kind == "error" and ua.code == "invalid_input"
    check ua.kv.getOrDefault("reason") == "unknown_command"
    check ua.kv.getOrDefault("command") == ":frobnicate"
    check ua.kv.getOrDefault("op") == "op-unknown"
    let unkV1 = rpcPostPrompt(url, token, ":frobnicate x")
    check unkV1.code == 400
    check unkV1.body.startsWith("error: unknown command: :frobnicate")

    # a recognised command on the headless path executes through the shared
    # dispatcher and publishes a command_output row, never a model prompt;
    # terminal-only and compiled-out commands stay explicit errors
    let headCmd = postPromptExt(url, token, ":help", "op-head-cmd")
    check headCmd.code == 200
    let ha = parseAck(headCmd.body)
    check ha.kind == "accepted"
    check ha.kv.getOrDefault("op") == "op-head-cmd"
    check ha.kv.getOrDefault("queue_pos") == "0"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          rowKv(evs, "command_output").len >= 1)
    let headRows = rowKv(all, "command_output")
    check headRows.len == 1
    check headRows[0].getOrDefault("command") == ":help"
    check headRows[0].getOrDefault("ok") == "1"
    check headRows[0].getOrDefault("state") == "final"
    check headRows[0].getOrDefault("text").len > 0
    check opEvents(all, "input_accepted", "op-head-cmd")[0].getOrDefault(
      "kind") == "command"
    # A ckModal provider command is now a structured interaction: accepted
    # as a command, answered/cancelled over /interactions or /cancel.
    let modal = postPromptExt(url, token, ":provider add", "op-modal")
    check modal.code == 200
    let mda = parseAck(modal.body)
    check mda.kind == "accepted"
    check mda.kv.getOrDefault("kind") == ""
    var modalOpened = false
    let mdeadline = epochTime() + 10.0
    while epochTime() < mdeadline:
      let ir = rpcRequest(url, token, $HttpGet, "/interactions?ext=2")
      if ir.ok and ir.body.len > 0:
        modalOpened = true
        break
      sleep 20
    check modalOpened
    let mcancel = rpcRequest(url, token, $HttpPost, "/cancel")
    check mcancel.ok and mcancel.code == 200 and mcancel.body.strip == "ok"
    check waitHeadlessIdle(url, token)
    let quit = postPromptExt(url, token, ":quit", "op-quit")
    check quit.code == 501
    let qa = parseAck(quit.body)
    check qa.kind == "error" and qa.code == "not_supported"
    check qa.kv.getOrDefault("reason") == "terminal_only"
    let comp = postPromptExt(url, token, ":computer", "op-computer")
    check comp.code == 501
    check parseAck(comp.body).kv.getOrDefault("reason") == "build_gated"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          opEvents(evs, "input_rejected", "op-quit").len == 1 and
          opEvents(evs, "input_rejected", "op-computer").len == 1)
    check opEvents(all, "input_accepted", "op-modal").len == 1
    check userTexts(all).len == 0

    # escaped command-like text is unescaped once and delivered as a prompt
    let esc = postPromptExt(url, token, "\\:frobnicate x", "op-escaped")
    check esc.code == 200
    let esca = parseAck(esc.body)
    check esca.kind == "accepted"
    check esca.kv.getOrDefault("op") == "op-escaped"
    check esca.kv.getOrDefault("queue_pos") == "0"
    check esca.kv.getOrDefault("turn") == "1"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          "first reply" in eventsText(evs, "delta").join("") and
          "end_turn" in eventsText(evs, "end"))

    var escapedInputs = opEvents(all, "input_accepted", "op-escaped")
    check escapedInputs.len == 1
    check escapedInputs[0].getOrDefault("kind") == "prompt"
    check escapedInputs[0].getOrDefault("queue_pos") == "0"
    check escapedInputs[0].getOrDefault("turn") == "1"
    check esca.kv.getOrDefault("seq") ==
      $(all.filterIt(it.kind == "input_accepted" and
        parseKvCells(it.text.split('\t')).getOrDefault("op") == "op-escaped")[0].seqNum)
    check ":frobnicate x" in userTexts(all)
    check ":frobnicate" notin rowKv(all, "command_output").mapIt(
      it.getOrDefault("command")).join(",")
    # unknown attempts never became user turns
    check userTexts(all).count(":frobnicate x") == 1

    # verbatim multiline body (tabs, CR, blank line, surrounding whitespace)
    let raw = "  lead line\nsecond\tline\rcr\n\ntrail  \n"
    let multi = postPromptExt(url, token, raw, "op-multi")
    check multi.code == 200
    let ma = parseAck(multi.body)
    check ma.kind == "accepted"
    check ma.kv.getOrDefault("op") == "op-multi"
    check ma.kv.getOrDefault("queue_pos") == "0"
    check ma.kv.getOrDefault("turn") == "2"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          "second reply" in eventsText(evs, "delta").join("") and
          eventsText(evs, "end").len >= 2)
    # the user event carries the body byte-for-byte (v2 no strip)
    check raw in userTexts(all)
    # the visible user row is the replay-cleaned text (ends stripped)
    let userRows = rowKv(all, "user")
    check userRows.len == 2
    check userRows[0].getOrDefault("text") == ":frobnicate x"
    check userRows[1].getOrDefault("text") == raw.strip
    check waitHeadlessIdle(url, token)

  test "headless: busy rejection, duplicate submissions and response loss":
    let root = newFixture("headless_dedup")
    defer: removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("first reply", chunks = 12, delayMs = 200),
      plainReply("second reply"),
      plainReply("third reply")])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    let url = hp.url
    let token = hp.token

    var cursor = 0'i64
    var all: seq[RpcEvent]

    let first = postPromptExt(url, token, "first prompt", "op-first")
    check first.code == 200
    let fa = parseAck(first.body)
    check fa.kind == "accepted"
    check fa.kv.getOrDefault("queue_pos") == "0"
    check fa.kv.getOrDefault("turn") == "1"
    let firstSeq = fa.kv.getOrDefault("seq")

    # headless never queues: busy rejects, recorded for duplicate replay
    let busy = postPromptExt(url, token, "busy prompt", "op-busy")
    check busy.code == 409
    let bua = parseAck(busy.body)
    check bua.kind == "error" and bua.code == "busy"
    check bua.kv.getOrDefault("reason") == "running"
    check bua.kv.getOrDefault("op") == "op-busy"
    let busyRetry = postPromptExt(url, token, "busy prompt", "op-busy")
    check busyRetry.code == 409
    check busyRetry.body == busy.body

    # duplicate of an accepted op returns the same ack and applies nothing
    let dup = postPromptExt(url, token, "first prompt", "op-first")
    check dup.code == 200
    let da = parseAck(dup.body)
    check da.kind == "duplicate"
    check da.kv.getOrDefault("op") == "op-first"
    check da.kv.getOrDefault("queue_pos") == "0"
    check da.kv.getOrDefault("turn") == "1"
    check da.kv.getOrDefault("seq") == firstSeq

    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool = "end_turn" in eventsText(evs, "end"))
    check waitHeadlessIdle(url, token)

    # the busy rejection still replays even though the session went idle
    let busyAfter = postPromptExt(url, token, "busy prompt", "op-busy")
    check busyAfter.code == 409
    check busyAfter.body == busy.body
    check userTexts(all) == @["first prompt"]
    check opEvents(all, "input_accepted", "op-first").len == 1
    check opEvents(all, "input_rejected", "op-busy").len == 1

    # response loss after acceptance: client never reads the response, the
    # retry with the same op is a duplicate and the prompt is applied once
    let lostPath = "/prompt?ext=2&op=" & encodeUrl("op-lost", usePlus = false)
    let sock = rawPromptRequest(url, token, lostPath, "lost prompt")
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool = "lost prompt" in userTexts(evs))
    sock.close()
    let lostRetry = postPromptExt(url, token, "lost prompt", "op-lost")
    check lostRetry.code == 200
    let lra = parseAck(lostRetry.body)
    check lra.kind == "duplicate"
    check lra.kv.getOrDefault("op") == "op-lost"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          eventsText(evs, "end").len >= 2)
    check waitHeadlessIdle(url, token)
    check userTexts(all) == @["first prompt", "lost prompt"]
    check opEvents(all, "input_accepted", "op-lost").len == 1
    check opEvents(all, "input_accepted", "op-first").len == 1

    # fresh op still accepted after a lost-response retry
    let fresh = postPromptExt(url, token, "fresh prompt", "op-fresh")
    check fresh.code == 200
    check parseAck(fresh.body).kind == "accepted"
    check waitEvent(true, nil, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool = eventsText(evs, "end").len >= 3)
    check waitHeadlessIdle(url, token)
    check userTexts(all) == @["first prompt", "lost prompt", "fresh prompt"]

  test "headless: dedup table is bounded to 128 operation ids":
    let root = newFixture("headless_dedup_bound")
    defer: removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("slow reply", chunks = 32, delayMs = 250),
      plainReply("evicted reply")])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    let url = hp.url
    let token = hp.token

    let hold = postPromptExt(url, token, "hold the turn", "op-hold")
    check hold.code == 200
    check parseAck(hold.body).kind == "accepted"

    # fill the bounded table past capacity while the turn is busy; every
    # rejection is recorded under its own op
    var lastReject = ""
    for i in 1 .. 128:
      let r = postPromptExt(url, token, "rejected " & $i, "op-r-" & $i)
      check r.code == 409
      if i == 128: lastReject = r.body
    check waitHeadlessIdle(url, token, timeoutMs = 25000)

    # the oldest record was evicted: retrying it now applies as a fresh op
    let evicted = postPromptExt(url, token, "evicted retry", "op-hold")
    check evicted.code == 200
    let ea = parseAck(evicted.body)
    check ea.kind == "accepted"
    check waitHeadlessIdle(url, token)
    # the newest rejection is still retained and replays verbatim
    let retained = postPromptExt(url, token, "rejected 128", "op-r-128")
    check retained.code == 409
    check retained.body == lastReject

    var cursor = 0'i64
    var all: seq[RpcEvent]
    check waitEvent(true, nil, url, token, cursor, all,
      proc(evs: seq[RpcEvent]): bool = eventsText(evs, "user").len >= 2)
    check userTexts(all) == @["hold the turn", "evicted retry"]

  test "interactive: queued follow-ups, escaped prompts and command detection":
    let root = newFixture("interactive_queue")
    defer: removeDir(root)
    let responses = writeResponses(root, @[
      slowReply("slow first reply", chunks = 15, delayMs = 200),
      plainReply("reply two"),
      plainReply("reply three"),
      plainReply("reply literal"),
      plainReply("reply multiline")])
    let tty = newTtySession(stub, args = @["-x", "-i"], cwd = root / "run",
                            env = ttyEnv(root, responses), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f", timeoutMs = 10_000
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # unknown command is rejected and leaves no turn or queue entry
    let unk = postPromptExt(url, token, ":frobnicate", "op-unknown")
    check unk.code == 400
    let ua = parseAck(unk.body)
    check ua.kind == "error" and ua.code == "invalid_input"
    check ua.kv.getOrDefault("reason") == "unknown_command"
    check ua.kv.getOrDefault("op") == "op-unknown"

    let q1 = postPromptExt(url, token, "first queued", "op-q1")
    check q1.code == 200
    let a1 = parseAck(q1.body)
    check a1.kind == "accepted"
    check a1.kv.getOrDefault("queue_pos") == "0"
    check a1.kv.getOrDefault("turn") == "1"

    # wait until the first turn is actually running, pumping the terminal
    var running = false
    let runDeadline = epochTime() + 15.0
    while epochTime() < runDeadline:
      tty.drain(10)
      discard pollInto(url, token, cursor, all, timeoutMs = 60)
      let id = rpcGetId(url, token)
      if id.isSome and id.get.busy and "first queued" in userTexts(all):
        running = true
        break
      sleep 10
    check running

    # legacy v1 still rejects busy while the turn runs
    let v1Busy = rpcPostPrompt(url, token, "v1 while busy")
    check v1Busy.code == 409
    check v1Busy.body.strip == "busy"

    # v2 queues follow-ups behind the running turn with 1-based positions
    let q2 = postPromptExt(url, token, "follow up two", "op-q2")
    check q2.code == 200
    let a2 = parseAck(q2.body)
    check a2.kind == "accepted"
    check a2.kv.getOrDefault("queue_pos") == "1"
    check a2.kv.getOrDefault("turn") == "2"
    let q2Seq = a2.kv.getOrDefault("seq")
    let q3 = postPromptExt(url, token, "follow up three", "op-q3")
    check q3.code == 200
    let a3 = parseAck(q3.body)
    check a3.kind == "accepted"
    check a3.kv.getOrDefault("queue_pos") == "2"
    check a3.kv.getOrDefault("turn") == "3"

    # duplicate of a queued follow-up replays its position, applies nothing
    let q2dup = postPromptExt(url, token, "follow up two", "op-q2")
    check q2dup.code == 200
    let a2d = parseAck(q2dup.body)
    check a2d.kind == "duplicate"
    check a2d.kv.getOrDefault("queue_pos") == "1"
    check a2d.kv.getOrDefault("turn") == "2"
    check a2d.kv.getOrDefault("seq") == q2Seq

    check waitEvent(false, tty, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          userTexts(evs) == @["first queued", "follow up two", "follow up three"] and
          eventsText(evs, "end").len >= 3,
        timeoutMs = 25000)
    check userTexts(all) ==
      @["first queued", "follow up two", "follow up three"]
    check all.filterIt(it.kind == "input_accepted" and
      parseKvCells(it.text.split('\t')).getOrDefault("op") == "op-q2").len == 1
    check all.filterIt(it.kind == "input_accepted" and
      parseKvCells(it.text.split('\t')).getOrDefault("op") == "op-q3").len == 1
    discard waitHeadlessIdle(url, token)

    # escaped colon text is delivered as an ordinary prompt, never dispatched
    let esc = postPromptExt(url, token, "\\:help literal", "op-escaped")
    check esc.code == 200
    let esca = parseAck(esc.body)
    check esca.kind == "accepted"
    check esca.kv.getOrDefault("queue_pos") == "0"
    check waitEvent(false, tty, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          ":help literal" in userTexts(evs) and
          "reply literal" in eventsText(evs, "delta").join("") and
          eventsText(evs, "end").len >= 4,
        timeoutMs = 20000)
    check ":help literal" in userTexts(all)
    check rowKv(all, "command_output").len == 0
    discard waitHeadlessIdle(url, token)

    # multiline body survives the interactive queue byte-for-byte
    let multiRaw = "line one\nline two\ttab\rcr"
    let multi = postPromptExt(url, token, multiRaw, "op-multi")
    check multi.code == 200
    check parseAck(multi.body).kind == "accepted"
    check waitEvent(false, tty, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          multiRaw in userTexts(evs) and
          "reply multiline" in eventsText(evs, "delta").join("") and
          eventsText(evs, "end").len >= 5,
        timeoutMs = 20000)
    check multiRaw in userTexts(all)
    discard waitHeadlessIdle(url, token)

    # a recognised command is detected server-side and queued to the REPL
    let cmd = postPromptExt(url, token, ":version", "op-cmd")
    check cmd.code == 200
    let ca = parseAck(cmd.body)
    check ca.kind == "accepted"
    check ca.kv.getOrDefault("queue_pos") == "0"
    check waitEvent(false, tty, url, token, cursor, all,
        proc(evs: seq[RpcEvent]): bool =
          rowKv(evs, "command_output").len >= 1,
        timeoutMs = 15000)
    let cmdInputs2 = opEvents(all, "input_accepted", "op-cmd")
    check cmdInputs2.len == 1
    check cmdInputs2[0].getOrDefault("kind") == "command"
    let cmdRows = rowKv(all, "command_output")
    check cmdRows.len >= 1
    check cmdRows[0].getOrDefault("command") == ":version"
    check cmdRows[0].getOrDefault("state") == "final"
    check ":version" notin userTexts(all)
    tty.drain(200)
    tty.expectAlive()
