discard """
  disabled: "win"
"""
## Orchestrator-wide attention recovery and lifecycle feed
## (docs/remote-frontend.md §6.4, §7.3). The orchestrator publishes lifecycle,
## activity, attention and turn-finished rows for every visible live session
## and answers "what needs an answer right now" from the sessions themselves:
##   - one session's pending ask appears even when another session is selected
##   - a resolution produced by another client clears it, exactly once
##   - a client that reconnects after a feed gap recovers the ask from
##     `GET /attention` (never from replayed feed history)
##   - a session stopped during a pending ask is reported as `session_removed`
##   - an upstream whose port is closed never stalls unrelated sessions
import std/[httpcore, json, net, os, options, osproc, strscans, streams,
            strtabs, strutils, tables, times, unittest, uri]
when defined(posix):
  import std/posix
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  OrcEventKeep = 200
  VaultDir = "vault"

type
  FeedRow = object
    seqNum: int64
    kind: string
    kv: Table[string, string]

  AttentionDoc = object
    watermark: int64
    sessions: seq[Table[string, string]]
    attentions: seq[Table[string, string]]
    unreachable: seq[(string, string)]

  OrchestratorProc = object
    child: Process
    url: string
    token: string
    inc: string

  TwoSession = ref object
    root: string
    responses: string
    sidA: string
    sessUrl: string
    sessToken: string
    sidB: string
    orchUrl: string
    orchToken: string
    orchInc: string
    tty: TtySession
    orch: OrchestratorProc

# ---------- fixture ----------

proc newFixture(name: string): string =
  result = getTempDir() / "3code_orch_attention" /
    (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "proj")
  createDir(result / "sessb")
  createDir(result / "run" / VaultDir)

proc writeConfiguredProvider(root: string) =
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
    "deny /\nallow ./\nask ./" & VaultDir & "\ndeny ./locked\n")

proc writeAskResponses(root: string; targets: seq[string]): string =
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
    (key: "settings.ask_timeout_ms", val: "60000"),
  ]

proc startSession(stub, root, responses: string): TtySession =
  result = newTtySession(stub, args = @["-x", "-i"], cwd = root / "run",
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

proc orchEnv(root, responses: string): StringTableRef =
  result = newStringTable()
  result["XDG_DATA_HOME"] = root / "xdg"
  result["XDG_CONFIG_HOME"] = root / "xdg"
  result["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  result["TMPDIR"] = root / "tmp"
  result["HOME"] = root
  result["PATH"] = getEnv("PATH")
  result["test.stub_responses"] = responses
  result["test.stub_sandbox"] = "1"
  result["settings.ask_timeout_ms"] = "60000"

proc startOrchestrator(stub, root, responses: string): OrchestratorProc =
  ## Its own cwd, sharing the fixture's XDG root so it discovers the same
  ## session registry the tty session registers in.
  result.child = startProcess(stub, workingDir = root / "proj",
    args = @["o", "start", "--bind", "127.0.0.1:0", "--name", "attnfeed"],
    env = orchEnv(root, responses), options = {poStdErrToStdOut})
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
  for line in rpcRequest(result.url, result.token, $HttpGet,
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
    except CatchableError:
      discard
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

proc splitKv(payload: string): Table[string, string] =
  result = initTable[string, string]()
  for cell in payload.split('\t'):
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq <= 0: continue
    result[cell[0 ..< eq]] = unescTsv(cell[eq + 1 .. ^1])

proc feedRows(url, token: string; after = 0'i64): seq[FeedRow] =
  var r = rpcRequest(url, token, $HttpGet,
                     "/events?ext=2&after=" & $after, timeoutMs = 10000)
  if r.ok and r.code == 409:
    # The requested cursor fell out of the retained window: a reconnecting
    # client jumps to the oldest row still held.
    var oldest = 0'i64
    for cell in r.body.strip.split('\t'):
      let eq = cell.find('=')
      if eq > 0 and cell[0 ..< eq] == "oldest_seq":
        oldest = parseBiggestInt(cell[eq + 1 .. ^1])
    if oldest > 0:
      r = rpcRequest(url, token, $HttpGet,
                     "/events?ext=2&after=" & $(oldest - 1), timeoutMs = 10000)
  if not r.ok or r.code != 200: return @[]
  for line in r.body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    if cells.len < 3: continue
    result.add FeedRow(seqNum: parseBiggestInt(cells[0]),
                       kind: cells[1],
                       kv: splitKv(unescTsv(cells[2])))

proc pollFeed(tty: TtySession; url, token: string;
              pred: proc(rows: seq[FeedRow]): bool;
              timeoutMs = 25000): seq[FeedRow] =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  var lastKinds = ""
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let rows = feedRows(url, token, 0)
    if pred(rows): return rows
    lastKinds = ""
    for r in rows: lastKinds.add r.kind & ","
    sleep(40)
  doAssert false, "feed condition not met within timeout; kinds: " & lastKinds

proc getAttention(url, token: string): AttentionDoc =
  let r = rpcRequest(url, token, $HttpGet, "/attention?ext=2", timeoutMs = 15000)
  doAssert r.ok and r.code == 200,
    "attention failed: " & $r.code & " " & r.err & " " & r.body
  for line in r.body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    case cells[0]
    of "watermark":
      result.watermark = parseBiggestInt(cells[1])
    of "session":
      check cells.len == 5
      var t = initTable[string, string]()
      t["sid"] = unescTsv(cells[1])
      t["inc"] = unescTsv(cells[2])
      t["state"] = unescTsv(cells[3])
      t["mode"] = unescTsv(cells[4])
      result.sessions.add t
    of "interaction":
      check cells.len == 12
      var t = initTable[string, string]()
      const keys = ["sid", "inc", "iid", "kind", "prompt", "operation",
                    "target", "scope", "wide_offered", "read_only",
                    "expires_ms"]
      for i, k in keys: t[k] = unescTsv(cells[1 + i])
      result.attentions.add t
    of "unreachable":
      check cells.len == 3
      result.unreachable.add (unescTsv(cells[1]), unescTsv(cells[2]))
    else: discard

proc pollAttention(tty: TtySession; url, token: string;
                   pred: proc(doc: AttentionDoc): bool;
                   timeoutMs = 25000): AttentionDoc =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    let doc = getAttention(url, token)
    if pred(doc): return doc
    sleep(40)
  doAssert false, "attention condition not met within timeout"

proc hasSession(doc: AttentionDoc; sid: string): bool =
  for s in doc.sessions:
    if s["sid"] == sid: return true
  false

proc hasAttention(doc: AttentionDoc; iid: string): bool =
  for a in doc.attentions:
    if a["iid"] == iid: return true
  false

proc snapshotInteraction(url, token: string): tuple[state: string, iid: string,
                                                    prompt: string] =
  let r = rpcRequest(url, token, $HttpGet, "/snapshot", timeoutMs = 10000)
  if not r.ok or r.code != 200: return ("", "", "")
  for line in r.body.splitLines():
    let cells = line.split('\t')
    if cells.len == 0: continue
    case cells[0]
    of "state": result.state = cells[1]
    of "interaction":
      if cells.len >= 5:
        result.iid = unescTsv(cells[1])
        result.prompt = unescTsv(cells[3])
    else: discard

proc waitAskIid(tty: TtySession; sessUrl, sessToken: string;
                timeoutMs = 40000): string =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    tty.drain(10)
    let sn = snapshotInteraction(sessUrl, sessToken)
    if sn.state == "waiting_ask" and sn.iid.len > 0: return sn.iid
    sleep(30)
  doAssert false, "ask did not arm within timeout"

proc answerAsk(orchUrl, orchToken, sid, iid: string; answer = "Allow"): int =
  let r = rpcRequest(orchUrl, orchToken, $HttpPost,
    "/sessions/" & encodeUrl(sid, usePlus = false) & "/reply?ext=2",
    body = iid & "\t" & answer, timeoutMs = 15000)
  doAssert r.ok, "reply failed: " & r.err
  r.code

proc reloadFleet(orchUrl, orchToken: string) =
  let r = rpcRequest(orchUrl, orchToken, $HttpPost, "/admin/reload-fleet")
  check r.ok and r.code == 200

# ---------- fixture lifecycle ----------

proc setupTwoSession(stub, name: string; armAsk = true): TwoSession =
  result = TwoSession()
  result.root = newFixture(name)
  writeConfiguredProvider(result.root)
  result.responses = writeAskResponses(result.root, @["vault/b.txt"])
  result.tty = startSession(stub, result.root, result.responses)
  let reg = waitReg(result.root, result.tty.pid.int)
  check reg.isSome
  result.sessUrl = "http://127.0.0.1:" & $reg.get.port
  result.sessToken = reg.get.token
  let idOpt = rpcGetId(result.sessUrl, result.sessToken)
  check idOpt.isSome
  result.sidA = idOpt.get.sessionId
  check result.sidA.len > 0
  result.orch = startOrchestrator(stub, result.root, result.responses)
  result.orchUrl = result.orch.url
  result.orchToken = result.orch.token
  result.orchInc = result.orch.inc
  # The second session is the one a client "selects": a plain headless
  # session created through the orchestrator's own default route.
  let created = rpcRequest(result.orchUrl, result.orchToken, $HttpPost,
    "/sessions/new?dir=" &
      encodeUrl(result.root / "sessb", usePlus = false), timeoutMs = 20000)
  check created.ok and created.code == 200
  result.sidB = created.body.strip
  check result.sidB.len > 0
  # Both sessions must be visible to the orchestrator before anything is
  # asserted about them (bounded poll, no fixed sleep).
  let self = result
  discard pollAttention(self.tty, self.orchUrl, self.orchToken,
    proc(doc: AttentionDoc): bool = hasSession(doc, self.sidA) and
                                    hasSession(doc, self.sidB))
  if armAsk:
    check rpcPostPrompt(result.sessUrl, result.sessToken, "write it").code == 200

proc teardown(f: TwoSession) =
  stopOrchestrator(f.orch)
  if f.tty != nil:
    try: f.tty.close()
    except CatchableError: discard
  killAllLocalRpc(f.root)
  try: removeDir(f.root)
  except CatchableError: discard

suite "orchestrator-wide attention and lifecycle feed":
  let stub = ensureStubBinary()

  test "a pending ask in one session appears while another session is selected":
    let f = setupTwoSession(stub, "selected")
    defer: teardown(f)
    let iid = waitAskIid(f.tty, f.sessUrl, f.sessToken)
    check iid.len == 16
    # The selected session (B) has nothing to answer ...
    let selEvents = rpcRequest(f.orchUrl, f.orchToken, $HttpGet,
      "/sessions/" & f.sidB & "/events?seq=1&ext=2", timeoutMs = 10000)
    check selEvents.ok and selEvents.code == 200
    let selSnap = rpcRequest(f.orchUrl, f.orchToken, $HttpGet,
      "/sessions/" & f.sidB & "/snapshot", timeoutMs = 10000)
    check selSnap.ok and selSnap.code == 200
    for line in selSnap.body.splitLines():
      check not line.startsWith("interaction\t")
    # ... yet the orchestrator-wide authoritative view names A's ask.
    let doc = pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    var item: Table[string, string]
    for a in doc.attentions:
      if a["iid"] == iid: item = a
    check item["sid"] == f.sidA
    check item["kind"] == "permission"
    check item["prompt"].len > 0
    check item["operation"] == "sandbox-allow"
    check item["target"].endsWith("vault/b.txt")
    check item["wide_offered"] == "1"
    check item["read_only"] == "0"
    check item["expires_ms"].parseBiggestInt > 0
    check doc.attentions.len == 1
    # The descriptor identity matches the session's own snapshot.
    let own = snapshotInteraction(f.sessUrl, f.sessToken)
    check own.iid == iid
    check own.prompt == item["prompt"]
    # The wide feed announces both sessions and the attention row.
    let rows = pollFeed(f.tty, f.orchUrl, f.orchToken,
      proc(rs: seq[FeedRow]): bool =
        var sawAttention = false
        for r in rs:
          if r.kind == "attention" and r.kv.getOrDefault("iid", "") == iid:
            sawAttention = true
        sawAttention)
    var sawA = false
    var sawB = false
    var sawWaitingState = false
    for r in rows:
      case r.kind
      of "session_created":
        if r.kv.getOrDefault("sid", "") == f.sidA: sawA = true
        if r.kv.getOrDefault("sid", "") == f.sidB: sawB = true
      of "session_state":
        if r.kv.getOrDefault("sid", "") == f.sidA and
            r.kv.getOrDefault("state", "") == "waiting_ask":
          sawWaitingState = true
      of "attention":
        check r.kv["sid"] == f.sidA
        check r.kv["iid"] == iid
        check r.kv["kind"] == "permission"
        check r.kv["inc"].len == 32
        check r.kv["prompt"].len > 0
      else: discard
    check sawA
    check sawB
    check sawWaitingState

  test "a resolution from another client clears the ask exactly once":
    let f = setupTwoSession(stub, "resolve")
    defer: teardown(f)
    let iid = waitAskIid(f.tty, f.sessUrl, f.sessToken)
    discard pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    # A different client (the orchestrator's own credential, not the feed
    # subscriber) answers through the orchestrator's session proxy.
    check answerAsk(f.orchUrl, f.orchToken, f.sidA, iid) == 200
    let rows = pollFeed(f.tty, f.orchUrl, f.orchToken,
      proc(rs: seq[FeedRow]): bool =
        var seen = 0
        var turnDone = false
        for r in rs:
          if r.kind == "attention_resolved" and
              r.kv.getOrDefault("iid", "") == iid: inc seen
          if r.kind == "turn_finished" and
              r.kv.getOrDefault("sid", "") == f.sidA: turnDone = true
        seen > 0 and turnDone)
    var resolved = 0
    var resolvedBy = ""
    var outcome = ""
    var askResolved = 0
    var turnFinished = 0
    for r in rows:
      if r.kind == "attention_resolved" and r.kv.getOrDefault("iid", "") == iid:
        inc resolved
        resolvedBy = r.kv.getOrDefault("by", "")
        outcome = r.kv.getOrDefault("outcome", "")
        check r.kv["sid"] == f.sidA
        check r.kv["inc"].len == 32
      elif r.kind == "ask_resolved" and r.kv.getOrDefault("iid", "") == iid:
        inc askResolved
        check r.kv["session"] == f.sidA
        check r.kv["answer"] == "allow"
      elif r.kind == "turn_finished" and r.kv.getOrDefault("sid", "") == f.sidA:
        inc turnFinished
        check r.kv["outcome"] == "end_turn"
        check r.kv["turn"].parseBiggestInt >= 1
        check r.kv["elapsed_ms"].parseBiggestInt >= 0
    check resolved == 1
    check outcome == "answered"
    check resolvedBy == "remote"
    check askResolved == 1
    check turnFinished >= 1
    # The authoritative view no longer lists the ask.
    let doc = pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = not hasAttention(d, iid))
    check doc.attentions.len == 0
    check hasSession(doc, f.sidA)

  test "reconnect after a feed gap recovers the ask from the session itself":
    let f = setupTwoSession(stub, "gap")
    defer: teardown(f)
    let iid = waitAskIid(f.tty, f.sessUrl, f.sessToken)
    discard pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    let wmBefore = getAttention(f.orchUrl, f.orchToken).watermark
    # Push the feed past its 200-row retention while the ask stays pending:
    # the `attention` row is evicted from the ring.
    for _ in 0 ..< OrcEventKeep + 10:
      reloadFleet(f.orchUrl, f.orchToken)
    let stale = rpcRequest(f.orchUrl, f.orchToken, $HttpGet,
                           "/events?ext=2&after=0", timeoutMs = 10000)
    check stale.ok and stale.code == 409
    check stale.body.split('\t')[1] == "expired_cursor"
    # A reconnecting client cannot replay the ask's row, but the authoritative
    # attention document still reports it, read from the session itself.
    let doc = getAttention(f.orchUrl, f.orchToken)
    check hasAttention(doc, iid)
    check doc.watermark > wmBefore
    let resume = doc.watermark
    check answerAsk(f.orchUrl, f.orchToken, f.sidA, iid) == 200
    let rows = pollFeed(f.tty, f.orchUrl, f.orchToken,
      proc(rs: seq[FeedRow]): bool =
        for r in rs:
          if r.kind == "attention_resolved" and
              r.kv.getOrDefault("iid", "") == iid: return true
        false)
    # Everything the client sees after the watermark is contiguous and starts
    # right after it: no gap, no duplicate.
    var after: seq[FeedRow]
    for r in rows:
      if r.seqNum > resume: after.add r
    check after.len > 0
    check after[0].seqNum == resume + 1
    for i in 1 ..< after.len:
      check after[i].seqNum == after[i - 1].seqNum + 1
    var foundResolved = false
    for r in after:
      if r.kind == "attention_resolved" and r.kv.getOrDefault("iid", "") == iid:
        foundResolved = true
        check r.kv["outcome"] == "answered"
    check foundResolved
    # The ask is cleared authoritatively as well.
    discard pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = not hasAttention(d, iid))

  test "a session stopped during a pending ask is reported and clears attention":
    let f = setupTwoSession(stub, "stop")
    defer: teardown(f)
    let iid = waitAskIid(f.tty, f.sessUrl, f.sessToken)
    let before = pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    var incA = ""
    for a in before.attentions:
      if a["iid"] == iid: incA = a["inc"]
    check incA.len == 32
    let stop = rpcRequest(f.orchUrl, f.orchToken, $HttpPost,
      "/sessions/" & encodeUrl(f.sidA, usePlus = false) & "/stop",
      timeoutMs = 15000)
    check stop.ok and stop.code == 200
    let rows = pollFeed(f.tty, f.orchUrl, f.orchToken,
      proc(rs: seq[FeedRow]): bool =
        var resolved = false
        var removed = false
        for r in rs:
          if r.kind == "attention_resolved" and
              r.kv.getOrDefault("iid", "") == iid and
              r.kv.getOrDefault("outcome", "") == "cancelled": resolved = true
          if r.kind == "session_removed" and
              r.kv.getOrDefault("sid", "") == f.sidA: removed = true
        resolved and removed)
    for r in rows:
      if r.kind == "attention_resolved" and r.kv.getOrDefault("iid", "") == iid:
        check r.kv["sid"] == f.sidA
        check r.kv["inc"] == incA
        check r.kv["outcome"] == "cancelled"
        check r.kv["by"] in ["terminal", "session"]
      if r.kind == "session_removed" and r.kv.getOrDefault("sid", "") == f.sidA:
        check r.kv["inc"] == incA
        check r.kv["reason"] == "terminated"
    # The removed incarnation's ask is gone from the authoritative view (the
    # session may already have been replaced by its headless continuation
    # under the same id, which has nothing pending).
    discard pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = not hasAttention(d, iid))

  test "an upstream whose port is closed never stalls unrelated sessions":
    let f = setupTwoSession(stub, "closedport")
    defer: teardown(f)
    let iid = waitAskIid(f.tty, f.sessUrl, f.sessToken)
    discard pollAttention(f.tty, f.orchUrl, f.orchToken,
      proc(d: AttentionDoc): bool = hasAttention(d, iid))
    # Find session B's pid through the orchestrator's own row and kill it:
    # its RPC port is now closed.
    let rowsBefore = rpcRequest(f.orchUrl, f.orchToken, $HttpGet, "/sessions")
    check rowsBefore.ok and rowsBefore.code == 200
    var pidB = 0
    for line in rowsBefore.body.splitLines():
      let c = line.split('\t')
      if c.len >= 3 and unescTsv(c[1]) == f.sidB:
        pidB = parseInt(c[2])
    check pidB > 0
    when defined(posix):
      check kill(Pid(pidB), SIGKILL) == 0
    # The authoritative attention document still reports the healthy
    # session's ask, promptly; the dead upstream is either gone from the
    # visible set or named as unreachable, never a hang.
    let t0 = epochTime()
    let doc = getAttention(f.orchUrl, f.orchToken)
    check (epochTime() - t0) * 1000.0 < 5000.0
    check hasAttention(doc, iid)
    check hasSession(doc, f.sidA)
    var bDead = not hasSession(doc, f.sidB)
    for (sid, reason) in doc.unreachable:
      if sid == f.sidB and reason.len > 0: bDead = true
    check bDead
    # Proxying to the closed port answers (404 or 502), never blocks.
    let t1 = epochTime()
    let dead = rpcRequest(f.orchUrl, f.orchToken, $HttpGet,
      "/sessions/" & encodeUrl(f.sidB, usePlus = false) & "/id",
      timeoutMs = 15000)
    check (epochTime() - t1) * 1000.0 < 5000.0
    check dead.code in [404, 502]
    # Control routes and the healthy session stay responsive.
    let t2 = epochTime()
    check rpcRequest(f.orchUrl, f.orchToken, $HttpGet, "/health").code == 200
    check (epochTime() - t2) * 1000.0 < 2000.0
    check rpcRequest(f.orchUrl, f.orchToken, $HttpGet,
      "/sessions/" & f.sidA & "/snapshot", timeoutMs = 10000).code == 200
    # The feed mirror keeps running for the healthy session: resolving its
    # ask still reaches the wide feed within the bounded wait.
    check answerAsk(f.orchUrl, f.orchToken, f.sidA, iid) == 200
    let rows = pollFeed(f.tty, f.orchUrl, f.orchToken,
      proc(rs: seq[FeedRow]): bool =
        for r in rs:
          if r.kind == "attention_resolved" and
              r.kv.getOrDefault("iid", "") == iid: return true
        false)
    var resolved = false
    for r in rows:
      if r.kind == "attention_resolved" and r.kv.getOrDefault("iid", "") == iid:
        resolved = true
        check r.kv["sid"] == f.sidA
        check r.kv["outcome"] == "answered"
    check resolved
