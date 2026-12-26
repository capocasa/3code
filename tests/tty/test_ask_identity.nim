discard """
  disabled: "win"
"""
## Permission answer identity at the authoritative gate
## (docs/remote-frontend.md §10, §11). `POST /reply` matches the submitted
## ask id against the currently outstanding ask before anything reaches the
## ask gate, the gate applies at most one generation-stamped decision (the
## first one posted, terminal or remote), the resolution is published once
## with the answer and the side it came from, and a generation reused after
## a restart never resurrects an older ask id.
import std/[httpcore, json, net, os, options, osproc, sequtils, strformat,
            strscans, streams, strtabs, strutils, tables, times, unittest, uri]
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  # Snapshot `row` record: tag + 21 fixed cells (contract §7.1).
  RowCols = 22
  VaultDir = "vault"

type
  AskRow = object
    id: string
    family: string
    state: string
    text: string
    iid: string
    kind: string
    outcome: string
    answer: string
    by: string
    lastError: string
    operation: string
    target: string
    scope: string

  Snap = object
    state: string
    watermark: int64
    rows: seq[AskRow]
    interactions: seq[seq[string]]

proc newFixture(name: string): string =
  result = getTempDir() / "3code_ask_identity" /
    (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "run" / VaultDir)
  createDir(result / "run" / "vaulta")
  createDir(result / "run" / "vaultb")

proc writeConfiguredProvider(root: string; policy = "") =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")
  writeFile(root / "run" / ".sandbox",
    if policy.len > 0: policy
    else: "deny /\nallow ./\nask ./" & VaultDir &
      "\nask ./vaulta\nask ./vaultb/b.txt\ndeny ./locked\n")

proc writeResponses(root: string; targets: seq[string]): string =
  ## One assistant turn invoking the `write` tool for every target, then a
  ## final text answer. Each write under the vault trips the ask rule.
  result = root / "run" / "stub_responses.json"
  var calls = newJArray()
  for i, t in targets:
    calls.add(%*{"id": "call_w" & $(i + 1), "type": "function",
                 "function": {"name": "write",
                              "arguments": $(%*{"path": t,
                                                "body": "x\n"})}})
  var turn = %*{"role": "assistant", "content": "",
                "usage": {"promptTokens": 10, "completionTokens": 1,
                          "totalTokens": 11, "cachedTokens": 0}}
  turn["tool_calls"] = calls
  var done = %*{"role": "assistant", "content": "done",
                "usage": {"promptTokens": 12, "completionTokens": 1,
                          "totalTokens": 13, "cachedTokens": 0}}
  var arr = newJArray()
  arr.add turn
  arr.add done
  writeFile(result, $arr)

proc ttyEnv(root, responses: string): seq[EnvVar] =
  @[
    (key: "XDG_DATA_HOME", val: root / "xdg"),
    (key: "XDG_CONFIG_HOME", val: root / "xdg"),
    (key: "XDG_CACHE_HOME", val: root / "xdg" / "cache"),
    (key: "TMPDIR", val: root / "tmp"),
    (key: "HOME", val: root),
    (key: "PATH", val: getEnv("PATH")),
    (key: "test.stub_responses", val: responses),
    (key: "test.stub_sandbox", val: "1"),
    (key: "settings.ask_timeout_ms", val: "30000"),
  ]

proc startSession(stub, root, responses: string;
                  extraArgs: seq[string] = @[]): TtySession =
  let args = @["-x", "-i"] & extraArgs
  result = newTtySession(stub, args = args, cwd = root / "run",
                         env = ttyEnv(root, responses), keepHistory = false)
  result.expect "\u276f", timeoutMs = 10_000

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 200:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

proc kvPairs(payload: string): seq[(string, string)] =
  for cell in payload.split('\t'):
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq <= 0: continue
    result.add (cell[0 ..< eq], unescTsv(cell[eq + 1 .. ^1]))

proc postReplyRaw(url, token, body: string; ext2 = true): RpcResponse =
  let path = if ext2: "/reply?ext=2" else: "/reply"
  rpcRequest(url, token, $HttpPost, path, body = body)

proc replyBody(cells: seq[string]): Table[string, string] =
  for cell in cells:
    let eq = cell.find('=')
    if eq <= 0: continue
    result[cell[0 ..< eq]] = unescTsv(cell[eq + 1 .. ^1])

proc errorCells(r: RpcResponse): tuple[code: string, kv: Table[string, string]] =
  ## The v2 structured error body: `error \t code \t key=value ...`.
  let cells = r.body.strip.split('\t')
  doAssert cells.len >= 3 and cells[0] == "error", "not a v2 error body: " & r.body
  (cells[1], replyBody(cells[2 .. ^1]))

proc getSnap(url, token: string): Snap =
  let r = rpcRequest(url, token, $HttpGet, "/snapshot")
  check r.ok and r.code == 200
  for line in r.body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    case cells[0]
    of "state": result.state = cells[1]
    of "watermark": result.watermark = parseBiggestInt(cells[1])
    of "row":
      check cells.len == RowCols
      result.rows.add AskRow(
        id: unescTsv(cells[1]),
        family: unescTsv(cells[2]),
        state: unescTsv(cells[3]),
        text: unescTsv(cells[5]),
        iid: unescTsv(cells[13]),
        kind: unescTsv(cells[14]),
        outcome: unescTsv(cells[15]),
        answer: unescTsv(cells[16]),
        by: unescTsv(cells[17]),
        lastError: unescTsv(cells[18]),
        operation: unescTsv(cells[19]),
        target: unescTsv(cells[20]),
        scope: unescTsv(cells[21]))
    of "interaction":
      check cells.len >= 21
      var d: seq[string]
      for c in cells[1 .. ^1]: d.add unescTsv(c)
      result.interactions.add d
    else: discard

proc allEvents(tty: TtySession; url, token: string): seq[RpcEvent] =
  if tty != nil: tty.drain(10)
  let r = rpcPollEvents(url, token, 0, timeoutMs = 1200)
  if r.ok: r.events else: @[]

proc foldInteractions(events: seq[RpcEvent]): seq[AskRow] =
  ## Fold `row` events the way the contract tells a client to: a `row` for an
  ## unseen id opens it, a later `row` with the same id replaces it in place.
  var order: seq[string]
  var byId = initTable[string, AskRow]()
  for ev in events:
    if ev.kind != "row": continue
    var rec: AskRow
    for (k, v) in kvPairs(ev.text):
      case k
      of "row_id": rec.id = v
      of "family": rec.family = v
      of "state": rec.state = v
      of "text": rec.text = v
      of "iid": rec.iid = v
      of "kind": rec.kind = v
      of "outcome": rec.outcome = v
      of "answer": rec.answer = v
      of "by": rec.by = v
      of "operation": rec.operation = v
      of "target": rec.target = v
      of "scope": rec.scope = v
      else: discard
    if rec.family != "interaction": continue
    if rec.id notin byId: order.add rec.id
    byId[rec.id] = rec
  for id in order: result.add byId[id]

proc askResolvedRecords(events: seq[RpcEvent]; iid: string):
    seq[Table[string, string]] =
  ## The structured `ask_resolved` payload (`key=value` cells, inner-escaped
  ## once and wire-escaped again): the one resolution record per ask.
  for ev in events:
    if ev.kind != "ask_resolved": continue
    var kv = initTable[string, string]()
    for (k, v) in kvPairs(ev.text): kv[k] = v
    if kv.getOrDefault("iid", "") == iid: result.add kv

proc askResolvedFor(events: seq[RpcEvent]; iid: string): seq[RpcEvent] =
  for ev in events:
    if ev.kind != "ask_resolved": continue
    let cells = ev.text.split('\t')
    if cells.len > 0 and unescTsv(cells[0]) == iid:
      result.add ev

proc pollUntil(tty: TtySession; url, token: string;
               pred: proc(evs: seq[RpcEvent]): bool;
               timeoutMs = 40000): seq[RpcEvent] =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let evs = allEvents(tty, url, token)
    if pred(evs): return evs
    sleep(20)
  doAssert false, "condition not met within timeout"

proc typeText(s: TtySession; text: string) =
  for ch in text:
    s.send($ch)
    s.drain(10)

proc waitAskOpen(tty: TtySession; url, token: string; iid = ""): seq[RpcEvent] =
  pollUntil(tty, url, token, proc(evs: seq[RpcEvent]): bool =
    for r in foldInteractions(evs):
      if r.state == "open" and (iid.len == 0 or r.iid == iid): return true
    false)

proc waitAskResolved(tty: TtySession; url, token, iid: string): seq[RpcEvent] =
  pollUntil(tty, url, token, proc(evs: seq[RpcEvent]): bool =
    for r in foldInteractions(evs):
      if r.iid == iid and r.state == "final": return true
    false)

proc waitAskOpenOther(tty: TtySession; url, token, exclude: string): seq[RpcEvent] =
  pollUntil(tty, url, token, proc(evs: seq[RpcEvent]): bool =
    for r in foldInteractions(evs):
      if r.state == "open" and r.iid != exclude: return true
    false)

proc waitTurnEnd(tty: TtySession; url, token: string): seq[RpcEvent] =
  pollUntil(tty, url, token, proc(evs: seq[RpcEvent]): bool =
    for ev in evs:
      if ev.kind == "end": return true
    false)

proc findRow(rows: seq[AskRow]; iid: string): tuple[ok: bool, row: AskRow] =
  for r in rows:
    if r.family == "interaction" and r.iid == iid: return (true, r)
  (false, AskRow())

proc isHex16(s: string): bool =
  s.len == 16 and s.allCharsInSet({'0'..'9', 'a'..'f'})

type
  OrchestratorProc = object
    child: Process
    url: string
    token: string

proc startOrchestrator(stub, root: string): OrchestratorProc =
  ## Start an orchestrator daemon on this fixture's XDG root (so it sees the
  ## same session registry as the tty session), with its own cwd to stay out
  ## of the session directory's lock.
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  createDir(root / "proj")
  result.child = startProcess(stub, workingDir = root / "proj",
    args = @["o", "start", "--bind", "127.0.0.1:0", "--name", "askfeed"],
    env = env, options = {poStdErrToStdOut})
  var port = 0
  var line = ""
  for _ in 0 ..< 40:
    line = result.child.outputStream.readLine()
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

suite "permission answer identity at the gate":
  let stub = ensureStubBinary()

  test "a delayed answer for ask A while ask B is armed is rejected as stale":
    let root = newFixture("stale")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @["vaulta/a.txt", "vaultb/b.txt"])
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    check rpcPostPrompt(url, token, "write both").code == 200

    # --- ask A armed: the conversation descriptor carries everything a
    # client needs without parsing a rendered card
    let evsA = waitAskOpen(tty, url, token)
    let rowsA = foldInteractions(evsA)
    var askA: AskRow
    var haveA = false
    for r in rowsA:
      if r.state == "open":
        askA = r
        haveA = true
    check haveA
    check isHex16(askA.iid)
    check askA.kind == "permission"
    check askA.operation == "sandbox-allow"
    check askA.target.endsWith("vaulta/a.txt")
    let vaultaAbs = root / "run" / "vaulta"
    let vaultbAbs = root / "run" / "vaultb"
    # the ask rule is a directory, and the gate widens an allow grant to the
    # ask root, so the descriptor names that as the grant scope
    check askA.scope == vaultaAbs
    let snapA = getSnap(url, token)
    check snapA.interactions.len == 1
    let descA = snapA.interactions[0]
    check descA[0] == askA.iid                 # iid: 16 hex, not the gen
    check descA[1] == "permission"
    check descA[2].startsWith("allow ")
    check descA[3] == "deny"                   # never an allow default
    check descA[6] == "sandbox-allow"          # operation
    check descA[7] == askA.target              # target
    check descA[8] == vaultaAbs                # scope (allow grant)
    check descA[9] == vaultaAbs                # wide_scope (allow-dir grant)
    check descA[10] == "1"                     # wide_offered
    check descA[11] == "0"                     # read_only
    check descA[12].parseInt >= 1              # gen, diagnostics only
    check descA[13].parseInt > 0               # expires_ms remaining

    # `Allow` (legacy-case alias) grants exactly the asked path
    let allowedA = postReplyRaw(url, token, askA.iid & "\tAllow")
    check allowedA.ok and allowedA.code == 200
    check allowedA.body.startsWith("answered\t")
    let bodyA = replyBody(allowedA.body.strip.split('\t')[1 .. ^1])
    check bodyA["iid"] == askA.iid
    check bodyA["answer"] == "allow"
    check bodyA["outcome"] == "answered"

    # --- ask A resolved remotely, then ask B arms
    discard waitAskResolved(tty, url, token, askA.iid)
    let resolvedEvs = waitAskOpenOther(tty, url, token, askA.iid)
    let rowsB = foldInteractions(resolvedEvs)
    let (okA, finalA) = findRow(rowsB, askA.iid)
    check okA
    check finalA.state == "final"
    check finalA.outcome == "answered"
    check finalA.answer == "allow"
    check finalA.by == "remote"
    check finalA.operation == "sandbox-allow"
    check finalA.target == askA.target
    check finalA.scope == vaultaAbs           # the scope actually granted
    var askB: AskRow
    var haveB = false
    for r in rowsB:
      if r.state == "open" and r.iid != askA.iid:
        askB = r
        haveB = true
    check haveB
    check isHex16(askB.iid)
    check askB.iid != askA.iid
    check askB.target.endsWith("vaultb/b.txt")

    # --- the delayed answer for ask A while ask B is armed
    let stale = postReplyRaw(url, token, askA.iid & "\tDisallow")
    check stale.ok and stale.code == 409
    let staleErr = errorCells(stale)
    check staleErr.code == "stale_target"
    check staleErr.kv["message"] == "stale ask"
    check staleErr.kv["reason"] == "unknown"
    check staleErr.kv["ask"] == askA.iid
    check staleErr.kv["current"] == askB.iid
    # ask B is untouched: still the one outstanding ask
    let snapB = getSnap(url, token)
    check snapB.state == "waiting_ask"
    check snapB.interactions.len == 1
    check snapB.interactions[0][0] == askB.iid
    # B is asked under a file ask rule: allow would grant exactly the file,
    # allow-dir the directory the card offers
    check snapB.interactions[0][7] == askB.target
    check snapB.interactions[0][8] == askB.target
    check snapB.interactions[0][9] == vaultbAbs
    check snapB.interactions[0][10] == "1"

    # `Folder` widens to the offered directory scope, never beyond it
    let folderB = postReplyRaw(url, token, askB.iid & "\tFolder")
    check folderB.ok and folderB.code == 200
    let bodyB = replyBody(folderB.body.strip.split('\t')[1 .. ^1])
    check bodyB["iid"] == askB.iid
    check bodyB["answer"] == "allow-dir"
    let evsEnd = waitTurnEnd(tty, url, token)
    let (okB, finalB) = findRow(foldInteractions(evsEnd), askB.iid)
    check okB
    check finalB.state == "final"
    check finalB.outcome == "answered"
    check finalB.answer == "allow-dir"
    check finalB.by == "remote"
    check finalB.target.endsWith("vaultb/b.txt")
    check finalB.scope == vaultbAbs          # actual scope: the wide one
    # each ask resolved exactly once, published with the descriptor fields,
    # the answer, the side and both scopes (intent vs what was granted)
    for (iid, wantAnswer, wantActual) in
        @[(askA.iid, "allow", vaultaAbs),
          (askB.iid, "allow-dir", vaultbAbs)]:
      let recs = askResolvedRecords(evsEnd, iid)
      check recs.len == 1
      let rec = recs[0]
      check rec["outcome"] == "answered"
      check rec["answer"] == wantAnswer
      check rec["by"] == "remote"
      check rec["operation"] == "sandbox-allow"
      check rec["target"].len > 0
      check rec["scope"].len > 0
      check rec["actual_scope"] == wantActual
      check rec["wide_scope"] ==
        (if askA.iid == iid: vaultaAbs else: vaultbAbs)
      check rec["gen"].parseInt >= 1

    # --- a duplicate answer for the resolved ask changes nothing
    let dup = postReplyRaw(url, token, askB.iid & "\tdeny")
    check dup.ok and dup.code == 409
    let dupErr = errorCells(dup)
    check dupErr.code == "stale_target"
    check dupErr.kv["reason"] == "resolved"
    check dupErr.kv["ask"] == askB.iid

  test "malformed replies and unknown ask ids are rejected without touching the ask":
    let root = newFixture("malformed")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @[VaultDir & "/out.txt"])
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token

    # no ask outstanding at all
    let empty = postReplyRaw(url, token, "")
    check empty.ok and empty.code == 400
    check errorCells(empty).kv["reason"] == "empty"
    let missing1 = postReplyRaw(url, token, "allow")
    check missing1.ok and missing1.code == 400
    check errorCells(missing1).code == "invalid_input"
    check errorCells(missing1).kv["reason"] == "missing_id"
    let missing2 = postReplyRaw(url, token, "\tallow")
    check missing2.ok and missing2.code == 400
    check errorCells(missing2).kv["reason"] == "missing_id"
    let unknown = postReplyRaw(url, token, "deadbeefdeadbeef\tallow")
    check unknown.ok and unknown.code == 409
    let unknownErr = errorCells(unknown)
    check unknownErr.code == "stale_target"
    check unknownErr.kv["reason"] == "unknown"
    check unknownErr.kv["ask"] == "deadbeefdeadbeef"
    # v1 bodies stay legacy
    let legacy = postReplyRaw(url, token, "deadbeefdeadbeef\tallow", ext2 = false)
    check legacy.ok and legacy.code == 404
    check legacy.body.strip == "no_pending_ask"

    check rpcPostPrompt(url, token, "write one").code == 200
    let evs = waitAskOpen(tty, url, token)
    var openRow: AskRow
    var haveOpen = false
    for r in foldInteractions(evs):
      if r.state == "open":
        openRow = r
        haveOpen = true
    check haveOpen

    # while the ask is armed: empty answer, unknown token, wrong id
    let noAns = postReplyRaw(url, token, openRow.iid & "\t")
    check noAns.ok and noAns.code == 400
    check errorCells(noAns).kv["reason"] == "empty"
    let badToken = postReplyRaw(url, token, openRow.iid & "\tbogus")
    check badToken.ok and badToken.code == 400
    check errorCells(badToken).kv["reason"] == "invalid_answer"
    let wrongId = postReplyRaw(url, token, "deadbeefdeadbeef\tdeny")
    check wrongId.ok and wrongId.code == 409
    check errorCells(wrongId).kv["message"] == "stale ask"
    # a stale id never consumes the ask: the snapshot still shows it
    let snap = getSnap(url, token)
    check snap.state == "waiting_ask"
    check snap.interactions.len == 1
    check snap.interactions[0][0] == openRow.iid
    # a wrong incarnation is refused before anything else
    let badInc = rpcRequest(url, token, $HttpPost, "/reply?ext=2&inc=" &
      "00000000000000000000000000000000", body = openRow.iid & "\tdeny")
    check badInc.ok and badInc.code == 409
    check errorCells(badInc).kv["message"] == "incarnation mismatch"

    # the right id on the legacy wire still resolves it
    let ok = postReplyRaw(url, token, openRow.iid & "\tdeny", ext2 = false)
    check ok.ok and ok.code == 200
    check ok.body.strip == "ok"
    let evsEnd = waitTurnEnd(tty, url, token)
    let (found, finalRow) = findRow(foldInteractions(evsEnd), openRow.iid)
    check found
    check finalRow.state == "final"
    check finalRow.answer == "deny"
    check finalRow.by == "remote"
    check finalRow.scope.len == 0        # a denial grants nothing

  test "concurrent terminal and remote answers have exactly one effect":
    let root = newFixture("race")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @[VaultDir & "/out.txt"])
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let sandboxPath = root / "run" / ".sandbox"
    let policyBefore = readFile(sandboxPath)
    let outFile = root / "run" / VaultDir / "out.txt"
    check rpcPostPrompt(url, token, "write it").code == 200
    let evs = waitAskOpen(tty, url, token)
    var openRow: AskRow
    var haveOpen = false
    for r in foldInteractions(evs):
      if r.state == "open":
        openRow = r
        haveOpen = true
    check haveOpen

    # terminal `:a` and the remote `deny` answer race for the same ask
    tty.typeText ":a"
    tty.send "\n"
    let remote = postReplyRaw(url, token, openRow.iid & "\tdeny")
    # exactly one of them was accepted at the gate
    check remote.code in [200, 409]
    let evsEnd = waitTurnEnd(tty, url, token)
    tty.drain(200)
    tty.expectAlive()
    let rows = foldInteractions(evsEnd)
    var finals = 0
    var finalRow: AskRow
    for r in rows:
      if r.iid == openRow.iid and r.state == "final":
        inc finals
        finalRow = r
    check finals == 1
    check finalRow.iid == openRow.iid
    check finalRow.answer in ["allow", "deny"]
    # the reported side must match the reported answer
    if finalRow.answer == "allow":
      check finalRow.by == "terminal"
    else:
      check finalRow.by == "remote"
    # exactly one resolution event for this ask
    check askResolvedRecords(evsEnd, openRow.iid).len == 1
    # exactly one effect on the world: a grant wrote the file and the rule,
    # a denial wrote nothing
    if finalRow.answer == "allow":
      check fileExists(outFile)
      check readFile(sandboxPath).contains("allow ./" & VaultDir)
    else:
      check not fileExists(outFile)
      check readFile(sandboxPath) == policyBefore
    # no second resolution after the fact
    sleep(200)
    tty.drain(50)
    let after = allEvents(tty, url, token)
    check askResolvedRecords(after, openRow.iid).len == 1

  test "a generation reused after a restart does not resurrect a stale answer":
    let root = newFixture("restart")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @[VaultDir & "/out.txt"])
    let tty1 = startSession(stub, root, responses)
    let reg = waitReg(root, tty1.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let idOpt = rpcGetId(url, token)
    check idOpt.isSome
    let sid = idOpt.get.sessionId
    check sid.len > 0
    check rpcPostPrompt(url, token, "write it").code == 200
    let evs1 = waitAskOpen(tty1, url, token)
    var askOld: AskRow
    var haveOld = false
    for r in foldInteractions(evs1):
      if r.state == "open":
        askOld = r
        haveOld = true
    check haveOld
    let snap1 = getSnap(url, token)
    check snap1.interactions.len == 1
    check snap1.interactions[0][12] == "1"      # the first gate generation
    let denyOld = postReplyRaw(url, token, askOld.iid & "\tdeny")
    check denyOld.ok and denyOld.code == 200
    discard waitTurnEnd(tty1, url, token)
    tty1.close()

    # a fresh process resumes the same session: the ask gate restarts its
    # generation count at 1, so the gate generation is reused
    let tty2 = startSession(stub, root, responses,
                            extraArgs = @["--resume=" & sid])
    defer: tty2.close()
    let reg2 = waitReg(root, tty2.pid.int)
    check reg2.isSome
    let url2 = "http://127.0.0.1:" & $reg2.get.port
    let token2 = reg2.get.token
    check rpcPostPrompt(url2, token2, "write it again").code == 200
    let evs2 = waitAskOpen(tty2, url2, token2)
    var askNew: AskRow
    var haveNew = false
    for r in foldInteractions(evs2):
      if r.state == "open":
        askNew = r
        haveNew = true
    check haveNew
    check isHex16(askNew.iid)
    check askNew.iid != askOld.iid
    let snap2 = getSnap(url2, token2)
    check snap2.interactions.len == 1
    check snap2.interactions[0][0] == askNew.iid
    check snap2.interactions[0][12] == "1"      # same generation, new ask
    # the old ask id cannot answer the new ask, even though the generation
    # number is the one it was minted under
    let resurrect = postReplyRaw(url2, token2, askOld.iid & "\tallow")
    check resurrect.ok and resurrect.code == 409
    let resErr = errorCells(resurrect)
    check resErr.code == "stale_target"
    check resErr.kv["message"] == "stale ask"
    check resErr.kv["current"] == askNew.iid
    let snapStill = getSnap(url2, token2)
    check snapStill.interactions.len == 1
    check snapStill.interactions[0][0] == askNew.iid
    # the new ask answers normally
    let denyNew = postReplyRaw(url2, token2, askNew.iid & "\tdeny")
    check denyNew.ok and denyNew.code == 200
    let evsEnd = waitTurnEnd(tty2, url2, token2)
    let (foundNew, finalNew) = findRow(foldInteractions(evsEnd), askNew.iid)
    check foundNew
    check finalNew.state == "final"
    check finalNew.answer == "deny"
    check finalNew.by == "remote"

  test "a cancelled ask resolves as cancelled and writes no rule":
    let root = newFixture("cancel")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @[VaultDir & "/out.txt"])
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    let sandboxPath = root / "run" / ".sandbox"
    let policyBefore = readFile(sandboxPath)
    let outFile = root / "run" / VaultDir / "out.txt"
    check rpcPostPrompt(url, token, "write it").code == 200
    let evs = waitAskOpen(tty, url, token)
    var openRow: AskRow
    var haveOpen = false
    for r in foldInteractions(evs):
      if r.state == "open":
        openRow = r
        haveOpen = true
    check haveOpen
    let cancelled = postReplyRaw(url, token, openRow.iid & "\tcancel")
    check cancelled.ok and cancelled.code == 200
    let cancelBody = replyBody(cancelled.body.strip.split('\t')[1 .. ^1])
    check cancelBody["answer"] == "cancel"
    let evsEnd = waitTurnEnd(tty, url, token)
    let (found, finalRow) = findRow(foldInteractions(evsEnd), openRow.iid)
    check found
    check finalRow.state == "final"
    check finalRow.outcome == "cancelled"
    check finalRow.answer == "cancel"
    check finalRow.by == "remote"
    check finalRow.scope.len == 0
    let recs = askResolvedRecords(evsEnd, openRow.iid)
    check recs.len == 1
    check recs[0]["outcome"] == "cancelled"
    check recs[0]["answer"] == "cancel"
    check recs[0]["by"] == "remote"
    check recs[0]["operation"] == "sandbox-allow"
    check recs[0]["target"] == openRow.target
    check recs[0]["scope"] == openRow.scope
    check recs[0]["actual_scope"].len == 0
    check not fileExists(outFile)
    check readFile(sandboxPath) == policyBefore

  test "allow-dir on an ask that never offered it is rejected, nothing widens":
    # A host ask on an apex target offers no directory/domain widening
    # (wide_offered=0), so `allow-dir` must be refused and change nothing.
    var srv = startLocalHttp("hello-ask-identity")
    defer: stopLocalHttp(srv)
    let root = newFixture("nowide")
    defer: removeDir(root)
    writeConfiguredProvider(root,
      "ask /\nallow ./\nallow " & getTempDir() & "\nallow /tmp\nask %\n")
    let responses = root / "run" / "stub_responses.json"
    let url = "http://127.0.0.1:" & $srv.port & "/test"
    writeFile(responses, $(%*[
      {"content": "", "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "web_fetch",
                     "arguments": $(%*{"url": url})}}]},
      {"content": "fetched"}]))
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let baseUrl = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    check rpcPostPrompt(baseUrl, token, "fetch it").code == 200
    let evs = waitAskOpen(tty, baseUrl, token)
    var openRow: AskRow
    var haveOpen = false
    for r in foldInteractions(evs):
      if r.state == "open":
        openRow = r
        haveOpen = true
    check haveOpen
    check openRow.operation == "sandbox-allow"
    let snap = getSnap(baseUrl, token)
    check snap.interactions.len == 1
    let desc = snap.interactions[0]
    check desc[0] == openRow.iid
    check desc[7] == openRow.target            # target: 127.0.0.1
    check desc[10] == "0"                      # wide_offered=0
    check desc[9] == desc[8]                   # wide_scope == scope
    let widen = postReplyRaw(baseUrl, token, openRow.iid & "\tFolder")
    check widen.ok and widen.code == 400
    let widenErr = errorCells(widen)
    check widenErr.code == "invalid_input"
    check widenErr.kv["reason"] == "no_wide_scope"
    check widenErr.kv["iid"] == openRow.iid
    let widen2 = postReplyRaw(baseUrl, token, openRow.iid & "\tallow-dir")
    check widen2.ok and widen2.code == 400
    check errorCells(widen2).kv["reason"] == "no_wide_scope"
    # the ask is still armed after both refusals
    let snapStill = getSnap(baseUrl, token)
    check snapStill.state == "waiting_ask"
    check snapStill.interactions.len == 1
    check snapStill.interactions[0][0] == openRow.iid
    let allowed = postReplyRaw(baseUrl, token, openRow.iid & "\tAllow")
    check allowed.ok and allowed.code == 200
    let evsEnd = waitTurnEnd(tty, baseUrl, token)
    let (found, finalRow) = findRow(foldInteractions(evsEnd), openRow.iid)
    check found
    check finalRow.answer == "allow"
    check finalRow.by == "remote"
    check finalRow.scope == openRow.target

  test "the orchestrator-wide feed carries ask_resolved with descriptor and scopes":
    let root = newFixture("orchfeed")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root, @["vaultb/b.txt"])
    let tty = startSession(stub, root, responses)
    defer: tty.close()
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let sessUrl = "http://127.0.0.1:" & $reg.get.port
    let sessToken = reg.get.token
    let idOpt = rpcGetId(sessUrl, sessToken)
    check idOpt.isSome
    let sid = idOpt.get.sessionId
    check sid.len > 0
    var orch = startOrchestrator(stub, root)
    defer: stopOrchestrator(orch)
    let orchUrl = orch.url
    let orchToken = orch.token
    # the orchestrator reconciled at boot, so its feed mirror already sits at
    # this session's watermark; wait until the session is visible to it
    var seen = false
    let seenDeadline = epochTime() + 30.0
    while not seen and epochTime() < seenDeadline:
      let r = rpcRequest(orchUrl, orchToken, $HttpGet, "/sessions",
                         timeoutMs = 20000)
      if r.ok and r.code == 200:
        for line in r.body.splitLines():
          let c = line.split('\t')
          if c.len >= 2 and unescTsv(c[1]) == sid: seen = true
      if not seen: sleep(50)
    check seen
    check rpcPostPrompt(sessUrl, sessToken, "write it").code == 200
    let evs = waitAskOpen(tty, sessUrl, sessToken)
    var openRow: AskRow
    var haveOpen = false
    for r in foldInteractions(evs):
      if r.state == "open":
        openRow = r
        haveOpen = true
    check haveOpen
    # answer through the orchestrator proxy with the wide option, so the
    # resolution's `scope` (what allow would grant) and `actual_scope` differ
    let replied = rpcRequest(orchUrl, orchToken, $HttpPost,
      "/sessions/" & encodeUrl(sid, usePlus = false) & "/reply?ext=2",
      body = openRow.iid & "\tFolder", timeoutMs = 15000)
    check replied.ok and replied.code == 200
    discard waitTurnEnd(tty, sessUrl, sessToken)
    # the orchestrator-wide feed carries the resolution row
    var feedRow = initTable[string, string]()
    var haveFeed = false
    let feedDeadline = epochTime() + 30.0
    while not haveFeed and epochTime() < feedDeadline:
      let fr = rpcRequest(orchUrl, orchToken, $HttpGet,
                          "/events?ext=2&after=0", timeoutMs = 5000)
      if fr.ok and fr.code == 200:
        for line in fr.body.splitLines():
          if line.len == 0: continue
          let t1 = line.find('\t')
          if t1 <= 0: continue
          let t2 = line.find('\t', t1 + 1)
          if t2 <= t1: continue
          if line[t1 + 1 ..< t2] != "ask_resolved": continue
          var kv = initTable[string, string]()
          for (k, v) in kvPairs(unescTsv(line[t2 + 1 .. ^1])): kv[k] = v
          if kv.getOrDefault("iid", "") == openRow.iid:
            feedRow = kv
            haveFeed = true
      if not haveFeed: sleep(50)
    check haveFeed
    check feedRow["session"] == sid
    check feedRow["iid"] == openRow.iid          # the request id
    check feedRow["outcome"] == "answered"
    check feedRow["answer"] == "allow-dir"
    check feedRow["by"] == "remote"
    check feedRow["operation"] == "sandbox-allow"
    check feedRow["target"].endsWith("vaultb/b.txt")
    check feedRow["scope"] == openRow.target       # what allow would grant
    let vaultbAbs = root / "run" / "vaultb"
    check feedRow["actual_scope"] == vaultbAbs     # what this answer granted
    check feedRow["wide_scope"] == vaultbAbs
    check feedRow["gen"].parseInt >= 1
