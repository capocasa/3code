discard """
  disabled: "win"
"""
## Snapshot + continuation (docs/remote-frontend.md §7). `GET /snapshot` is one
## consistent point: bounded visible history rows, in-flight partial text,
## state, outstanding interactions, the session incarnation and the event
## watermark, all read under the bridge lock the event ring uses. Applying the
## events strictly after the watermark on top of the snapshot must reconstruct
## the conversation exactly once — at the streaming, tool, idle and
## permission-wait boundaries — and the legacy `/scrollback` TSV shape that
## `attach.nim` parses must stay unchanged.
import std/[json, os, options, osproc, sequtils, strformat, strscans, streams,
            strtabs, strutils, tables, times, unittest]
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  Prompt = "read the note"
  NoteFile = "first line\nsecond line\n"
  StreamedAnswer = "Read the note."
  # Snapshot `row` record: tag plus 21 fixed cells (contract §7.1).
  RowCols = 22

type
  SnapRow = object
    id: string
    family: string
    state: string
    lastSeq: int64
    text: string
    turn: string
    callId: string
    name: string
    args: string
    ok: string
    code: string
    command: string
    iid: string
    kind: string
    outcome: string
    answer: string
    by: string
    lastError: string

  SnapDoc = object
    contract: string
    incarnation: string
    sessionId: string
    cwd: string
    model: string
    mode: string
    state: string
    turn: int64
    watermark: int64
    clientCount: int
    rowsTruncated: bool
    omittedBefore: string
    rows: seq[SnapRow]
    interactions: seq[seq[string]]
    endWatermark: int64

proc newFixture(name: string): string =
  result = getTempDir() / "3code_snapshot" / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)
  createDir(result / "run")
  createDir(result / "tmp")
  createDir(result / "proj")

proc writeConfiguredProvider(root: string; sandboxOff = true) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
[settings]
current = "stub.stub-model"
""" & (if sandboxOff: "sandbox = off\n" else: "") & """

[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"
""")

proc writeResponses(root: string): string =
  ## Turn 1 reads a file (tool pair); turn 2 streams the visible answer slowly
  ## enough that a snapshot can be taken while the answer is mid-flight.
  result = root / "run" / "stub_responses.json"
  writeFile(result, $(%*[
    {"role": "assistant", "content": "",
     "tool_calls": [
       {"id": "call_read_1", "type": "function",
        "function": {"name": "read",
                     "arguments": "{\"path\":\"note.txt\"}"}}],
     "usage": {"promptTokens": 10, "completionTokens": 1,
               "totalTokens": 11, "cachedTokens": 0}},
    {"role": "assistant", "content": StreamedAnswer,
     "contentChunks": ["Read ", "the ", "note."],
     "contentChunkDelayMs": 350,
     "usage": {"promptTokens": 12, "completionTokens": 3,
               "totalTokens": 15, "cachedTokens": 0}}]))

proc writeAskResponses(root: string): string =
  result = root / "run" / "stub_responses.json"
  writeFile(result, $(%*[
    {"content": "", "tool_calls": [{
      "id": "call_1", "type": "function",
      "function": {"name": "write",
                   "arguments": "{\"path\":\"vault/out.txt\",\"body\":\"no\\n\"}"}}]},
    {"content": "denied"}]))

proc writeBashResponses(root: string): string =
  ## One bash tool call held open for two seconds: a deterministic window in
  ## which the invocation is published and its result is not yet.
  result = root / "run" / "stub_responses.json"
  writeFile(result, $(%*[
    {"role": "assistant", "content": "",
     "tool_calls": [
       {"id": "call_bash_1", "type": "function",
        "function": {"name": "bash",
                     "arguments": "{\"command\":\"sleep 2\"}"}}],
     "usage": {"promptTokens": 10, "completionTokens": 1,
               "totalTokens": 11, "cachedTokens": 0}},
    {"role": "assistant", "content": "Slept.",
     "usage": {"promptTokens": 12, "completionTokens": 2,
               "totalTokens": 14, "cachedTokens": 0}}]))

proc writePlainResponse(root: string): string =
  result = root / "run" / "stub_responses.json"
  writeFile(result, $(%*[
    {"role": "assistant", "content": "ok",
     "usage": {"promptTokens": 3, "completionTokens": 1,
               "totalTokens": 4, "cachedTokens": 0}}]))

type
  HeadlessProc = object
    url: string
    token: string
    child: Process

proc startHeadless(root, stub, responses: string): HeadlessProc =
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  result.child = startProcess(stub, workingDir = root / "proj",
                              args = @["--rpc=0"], env = env, options = {})
  var port = 0
  let listenLine = result.child.outputStream.readLine()
  discard listenLine.scanf("3code rpc listening on 127.0.0.1:$i", port)
  check port > 0
  result.url = "http://127.0.0.1:" & $port
  for _ in 0 ..< 100:
    let regPath = root / "xdg" / "3code" / "rpc" / $result.child.processID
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

proc parseKV(payload: string): seq[(string, string)] =
  for cell in payload.split('\t'):
    if cell.len == 0: continue
    let eq = cell.find('=')
    if eq <= 0: continue
    result.add (cell[0 ..< eq], unescTsv(cell[eq + 1 .. ^1]))

proc rowFromKV(payload: string; seqNum: int64): SnapRow =
  result.lastSeq = seqNum
  for (k, v) in parseKV(payload):
    case k
    of "row_id": result.id = v
    of "family": result.family = v
    of "state": result.state = v
    of "text": result.text = v
    of "turn": result.turn = v
    of "call_id": result.callId = v
    of "name": result.name = v
    of "args": result.args = v
    of "ok": result.ok = v
    of "code": result.code = v
    of "command": result.command = v
    of "iid": result.iid = v
    of "kind": result.kind = v
    of "outcome": result.outcome = v
    of "answer": result.answer = v
    of "by": result.by = v
    of "last_error": result.lastError = v
    else: discard

proc latestSeq(url, token: string): int64 =
  ## `GET /events?seq=1` answers with `bridgeLatestSeq`, the event ring's own
  ## `nextSeq` read under the same bridge lock the snapshot takes.
  let r = rpcRequest(url, token, "GET", "/events?seq=1")
  check r.ok and r.code == 200
  parseBiggestInt(r.body.strip)

proc getSnapshot(url, token: string): SnapDoc =
  let r = rpcRequest(url, token, "GET", "/snapshot?ext=2")
  check r.ok
  check r.code == 200
  for line in r.body.splitLines():
    if line.len == 0: continue
    let cells = line.split('\t')
    case cells[0]
    of "snapshot": result.contract = cells[1]
    of "incarnation": result.incarnation = unescTsv(cells[1])
    of "session_id": result.sessionId = unescTsv(cells[1])
    of "cwd": result.cwd = unescTsv(cells[1])
    of "model": result.model = unescTsv(cells[1])
    of "mode": result.mode = cells[1]
    of "state": result.state = cells[1]
    of "turn": result.turn = parseBiggestInt(cells[1])
    of "watermark": result.watermark = parseBiggestInt(cells[1])
    of "client_count": result.clientCount = parseInt(cells[1])
    of "rows_truncated": result.rowsTruncated = cells[1] == "1"
    of "omitted_before": result.omittedBefore = unescTsv(cells[1])
    of "row":
      check cells.len == RowCols
      result.rows.add SnapRow(
        id: unescTsv(cells[1]),
        family: unescTsv(cells[2]),
        state: unescTsv(cells[3]),
        lastSeq: parseBiggestInt(cells[4]),
        text: unescTsv(cells[5]),
        turn: unescTsv(cells[6]),
        callId: unescTsv(cells[7]),
        name: unescTsv(cells[8]),
        args: unescTsv(cells[9]),
        ok: unescTsv(cells[10]),
        code: unescTsv(cells[11]),
        command: unescTsv(cells[12]),
        iid: unescTsv(cells[13]),
        kind: unescTsv(cells[14]),
        outcome: unescTsv(cells[15]),
        answer: unescTsv(cells[16]),
        by: unescTsv(cells[17]),
        lastError: unescTsv(cells[18]))
    of "interaction":
      check cells.len >= 21
      result.interactions.add cells[1 .. ^1]
    of "end_snapshot": result.endWatermark = parseBiggestInt(cells[1])
    else: discard

proc foldFrom(snap: SnapDoc; events: seq[RpcEvent]): seq[SnapRow] =
  ## Contract §7.2: apply the snapshot records in order, then apply only the
  ## events with `seq > watermark`: a `row` for an unseen id appends, a `row`
  ## for a known id replaces it in place, `row_delta` appends text.
  var order: seq[string]
  var byId = initTable[string, SnapRow]()
  for r in snap.rows:
    order.add r.id
    byId[r.id] = r
  for ev in events:
    if ev.seqNum <= snap.watermark: continue
    case ev.kind
    of "row":
      var rec = rowFromKV(ev.text, ev.seqNum)
      if rec.id.len == 0: continue
      if rec.id notin byId: order.add rec.id
      byId[rec.id] = rec
    of "row_delta":
      var rid, chunk: string
      for (k, v) in parseKV(ev.text):
        if k == "row_id": rid = v
        elif k == "text": chunk = v
      if rid in byId:
        byId[rid].text.add chunk
        byId[rid].lastSeq = ev.seqNum
    else: discard
  for id in order: result.add byId[id]

proc foldAll(events: seq[RpcEvent]): seq[SnapRow] =
  ## The whole event stream from seq 0 — the conversation a client that has
  ## only the event feed reconstructs.
  foldFrom(SnapDoc(watermark: 0), events)

proc describe(rows: seq[SnapRow]): string =
  for r in rows:
    result.add &"{r.id}|{r.family}|{r.state}|{r.turn}|{r.callId}|{r.name}|" &
      &"{r.args}|{r.ok}|{r.code}|{r.command}|{r.iid}|{r.kind}|{r.outcome}|" &
      &"{r.answer}|{r.by}|{r.text.escape}\n"

proc allEvents(tty: TtySession; url, token: string;
               timeoutMs = 1200): seq[RpcEvent] =
  if tty != nil: tty.drain(10)
  let r = rpcPollEvents(url, token, 0, timeoutMs = timeoutMs)
  if r.ok: r.events else: @[]

proc waitFor(tty: TtySession; url, token: string;
             pred: proc(rows: seq[SnapRow]): bool;
             timeoutMs = 40000): seq[RpcEvent] =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let evs = allEvents(tty, url, token)
    if pred(foldAll(evs)): return evs
    sleep 20
  @[]

proc checkReconstruct(snap: SnapDoc; events: seq[RpcEvent]; label: string) =
  ## The snapshot is one consistent point: every record it carries was last
  ## touched at or before the watermark, and snapshot + continuation over the
  ## events strictly after it equals the fold of the whole stream, with every
  ## row present exactly once.
  check snap.endWatermark == snap.watermark
  for r in snap.rows:
    check r.lastSeq <= snap.watermark
  # the snapshot records are exactly the conversation as of the watermark:
  # the same rows — in-flight partial text and open state included — that
  # folding the events up to it yields (the event ring retained the whole
  # session in these fixtures)
  let atWatermark = foldAll(events.filterIt(it.seqNum <= snap.watermark))
  if describe(atWatermark) != describe(snap.rows):
    echo label & " SNAPSHOT ROWS:\n" & describe(snap.rows)
    echo label & " FOLD UP TO WATERMARK:\n" & describe(atWatermark)
  check describe(atWatermark) == describe(snap.rows)
  let fromSnap = foldFrom(snap, events)
  let full = foldAll(events)
  var seen = initTable[string, bool]()
  for r in fromSnap:
    check r.id notin seen
    seen[r.id] = true
  if fromSnap.len != full.len or describe(fromSnap) != describe(full):
    echo label & " SNAPSHOT+CONTINUATION:\n" & describe(fromSnap)
    echo label & " FULL EVENT FOLD:\n" & describe(full)
  check fromSnap.len == full.len
  check describe(fromSnap) == describe(full)

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 200:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0: return r
    sleep 25
  none(RpcEntry)

suite "snapshot with watermark":
  let stub = ensureStubBinary()

  test "headless: snapshot + continuation is exact across streaming and idle":
    let root = newFixture("headless")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    writeFile(root / "proj" / "note.txt", NoteFile)
    let responses = writeResponses(root)
    let env = newStringTable()
    env["XDG_DATA_HOME"] = root / "xdg"
    env["XDG_CONFIG_HOME"] = root / "xdg"
    env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
    env["TMPDIR"] = root / "tmp"
    env["HOME"] = root
    env["PATH"] = getEnv("PATH")
    mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
    let child = startProcess(stub, workingDir = root / "proj",
                             args = @["--rpc=0"], env = env, options = {})
    defer:
      try: child.terminate()
      except CatchableError: discard
      try: discard child.waitForExit(timeout = 10000)
      except CatchableError: discard
      try: child.close()
      except CatchableError: discard
    var port = 0
    let listenLine = child.outputStream.readLine()
    discard listenLine.scanf("3code rpc listening on 127.0.0.1:$i", port)
    check port > 0
    var token = ""
    for _ in 0 ..< 100:
      let regPath = root / "xdg" / "3code" / "rpc" / $child.processID
      if fileExists(regPath):
        let parsed = parseRegistryLine(readFile(regPath), regPath)
        if parsed.isSome and parsed.get.token.len > 0:
          token = parsed.get.token
          break
      sleep 20
    check token.len > 0
    let url = "http://127.0.0.1:" & $port

    # ---- idle, before any turn ----
    let idle0 = getSnapshot(url, token)
    check idle0.contract == "2"
    check idle0.incarnation.len == 32
    check idle0.sessionId.len > 0
    check idle0.cwd == root / "proj"
    check idle0.mode == "headless"
    check idle0.state == "idle"
    check idle0.turn == 0
    check idle0.watermark == 0
    check idle0.endWatermark == 0
    check idle0.clientCount == 0
    check idle0.rowsTruncated == false
    check idle0.omittedBefore == "-"
    check idle0.rows.len == 0
    check idle0.interactions.len == 0

    # `ext` above the contract version is refused, absent/2 is accepted.
    check rpcRequest(url, token, "GET", "/snapshot?ext=3").code == 400
    check rpcRequest(url, token, "GET", "/snapshot").code == 200

    check rpcPostPrompt(url, token, Prompt).code == 200

    # ---- snapshot repeatedly while the turn runs ----
    var snaps: seq[SnapDoc]
    var sawRunning = false
    var sawPartial = false
    var events: seq[RpcEvent]
    let deadline = epochTime() + 40.0
    var ended = false
    while not ended and epochTime() < deadline:
      let wBefore = latestSeq(url, token)
      let snap = getSnapshot(url, token)
      let wAfter = latestSeq(url, token)
      # the snapshot's watermark is the event ring's own `nextSeq`: never
      # behind a `bridgeLatestSeq` read taken before it, never ahead of one
      # taken after it, even while rows are being published concurrently
      check wBefore <= snap.watermark
      check snap.watermark <= wAfter
      if snap.state == "running": sawRunning = true
      for r in snap.rows:
        if r.family == "assistant" and r.state == "open" and r.text.len > 0:
          sawPartial = true
          check StreamedAnswer.startsWith(r.text)
      if snaps.len == 0 or snaps[^1].watermark != snap.watermark:
        snaps.add snap
      events = allEvents(nil, url, token, 800)
      for ev in events:
        if ev.kind == "end": ended = true
      if not ended: sleep 15
    check ended
    check sawRunning
    check sawPartial
    check snaps.len >= 2

    let full = foldAll(events)
    check full.len >= 4
    check full[0].family == "user"
    check full[0].text == Prompt
    check full[0].turn == "1"
    let assistants = full.filterIt(it.family == "assistant")
    check assistants.len == 1
    check assistants[0].text == StreamedAnswer
    check assistants[0].state == "final"
    let calls = full.filterIt(it.family == "tool_call")
    let results = full.filterIt(it.family == "tool_result")
    check calls.len == 1 and results.len == 1
    check results[0].callId == calls[0].callId
    # the final row of the turn is the assistant answer, published last
    check full[^1].id == assistants[0].id

    # every snapshot taken while the turn ran reconstructs the conversation
    # exactly once when continued from its watermark
    for snap in snaps:
      checkReconstruct(snap, events, "mid-turn")

    # ---- idle boundary after the turn ----
    let idle1 = getSnapshot(url, token)
    check idle1.state == "idle"
    check idle1.turn == 1
    check idle1.watermark == events[^1].seqNum
    check idle1.rows.len == full.len
    check idle1.rowsTruncated == false
    check idle1.omittedBefore == "-"
    checkReconstruct(idle1, events, "idle")
    if describe(idle1.rows) != describe(full):
      echo "IDLE SNAPSHOT:\n" & describe(idle1.rows)
      echo "FULL EVENT FOLD:\n" & describe(full)
    check describe(idle1.rows) == describe(full)
    # nothing is left to continue with: the snapshot watermark is the stream's
    let latest = rpcRequest(url, token, "GET", "/events?seq=1")
    check latest.code == 200
    check parseBiggestInt(latest.body.strip) == idle1.watermark

    # ---- legacy `/scrollback` stays the frozen `role \t text` shape ----
    let rawScroll = rpcRequest(url, token, "GET", "/scrollback")
    check rawScroll.code == 200
    for line in rawScroll.body.splitLines():
      if line.len == 0: continue
      let cells = line.split('\t')
      check cells.len == 2
      check unescTsv(cells[0]) in ["user", "assistant"]
    let legacy = rpcGetScrollback(url, token)
    check legacy.ok
    check legacy.rows.len == 2
    check legacy.rows[0].role == "user"
    check legacy.rows[0].text == Prompt
    check legacy.rows[1].role == "assistant"
    check legacy.rows[1].text == StreamedAnswer
    # the snapshot route does not disturb the legacy blob
    check "row\t" notin rawScroll.body
    check rawScroll.body == rpcGetScrollback(url, token).rows.mapIt(
      it.role & "\t" & escTsv(it.text) & "\n").join("")

  test "interactive: the permission wait is one consistent snapshot point":
    let root = newFixture("ask_wait")
    defer: removeDir(root)
    writeConfiguredProvider(root, sandboxOff = false)
    createDir(root / "run" / "vault")
    writeFile(root / "run" / ".sandbox",
      "deny /\nallow ./\nask ./vault\ndeny ./locked\n")
    let responses = writeAskResponses(root)
    var env = ttyEnv(root, responses)
    env.add (key: "test.stub_sandbox", val: "1")
    env.add (key: "settings.ask_timeout_ms", val: "20000")
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = env, keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    check rpcPostPrompt(url, token, "save it").code == 200

    let evs0 = waitFor(tty, url, token, proc(rows: seq[SnapRow]): bool =
      for r in rows:
        if r.family == "interaction" and r.state == "open": return true
      false)
    let rows0 = foldAll(evs0)
    var openRec: SnapRow
    var haveOpen = false
    for r in rows0:
      if r.family == "interaction" and r.state == "open":
        openRec = r
        haveOpen = true
    check haveOpen
    check openRec.iid.len > 0

    # snapshot while the tool is blocked on the permission gate
    let snap = getSnapshot(url, token)
    check snap.mode == "interactive"
    check snap.state == "waiting_ask"
    check snap.incarnation.len == 32
    # nothing is published while the ask waits, so the snapshot's watermark
    # and `bridgeLatestSeq` agree exactly
    check snap.watermark == latestSeq(url, token)
    # the outstanding interaction is both a row and an answerable descriptor
    check snap.interactions.len == 1
    let desc = snap.interactions[0]
    check desc.len == 20
    check desc[0] == openRec.iid        # iid: opaque 16 hex (task 8)
    check desc[0].len == 16
    check desc[1] == "permission"
    check desc[2].len > 0               # prompt
    check desc[3] == "deny"             # never an allow default
    check desc[6] == "sandbox-allow"    # operation
    check desc[7].len > 0               # target
    check desc[8].len > 0               # scope (allow grant)
    check desc[9].len > 0               # wide_scope (allow-dir grant)
    check desc[10] == "1"               # wide_offered
    check desc[11] == "0"               # read_only
    check desc[12].parseInt >= 1        # gen, diagnostics only
    check desc[13].parseInt > 0         # expires_ms remaining
    var snapOpen: SnapRow
    var haveSnapOpen = false
    for r in snap.rows:
      if r.family == "interaction":
        snapOpen = r
        haveSnapOpen = true
    check haveSnapOpen
    check snapOpen.id == openRec.id
    check snapOpen.iid == openRec.iid
    check snapOpen.state == "open"
    check snapOpen.kind == "permission"
    # the tool invocation is in flight: its call is in the snapshot, its
    # result is not yet published
    var haveCall = false
    var haveResult = false
    for r in snap.rows:
      if r.family == "tool_call": haveCall = true
      if r.family == "tool_result": haveResult = true
    check haveCall
    check not haveResult
    for r in snap.rows:
      check r.lastSeq <= snap.watermark

    # answer the outstanding ask remotely, then let the turn finish
    let replied = rpcPostReply(url, token, openRec.iid, "deny")
    check replied.ok and replied.code == 200
    var events: seq[RpcEvent]
    var ended = false
    let deadline = epochTime() + 40.0
    while not ended and epochTime() < deadline:
      events = allEvents(tty, url, token)
      for ev in events:
        if ev.kind == "end": ended = true
      if not ended: sleep 20
    check ended
    tty.drain(200)
    tty.expectAlive()

    # the ask-wait snapshot + the events after its watermark reconstruct the
    # conversation exactly once, resolution included
    checkReconstruct(snap, events, "ask-wait")
    let full = foldAll(events)
    let interactions = full.filterIt(it.family == "interaction")
    check interactions.len == 1
    check interactions[0].id == openRec.id
    check interactions[0].state == "final"
    check interactions[0].outcome == "answered"
    check interactions[0].answer == "deny"
    check interactions[0].by == "remote"
    check interactions[0].text.len == 0

    # idle after resolution: no outstanding interactions, the row is final
    let after = getSnapshot(url, token)
    check after.state == "idle"
    check after.interactions.len == 0
    var finalRec: SnapRow
    var haveFinal = false
    for r in after.rows:
      if r.family == "interaction":
        finalRec = r
        haveFinal = true
    check haveFinal
    check finalRec.id == openRec.id
    check finalRec.state == "final"
    check finalRec.outcome == "answered"
    checkReconstruct(after, events, "ask-resolved-idle")

  test "headless: tool-execution boundary snapshot keeps the pair exact":
    let root = newFixture("tool_boundary")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeBashResponses(root)
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    check rpcPostPrompt(hp.url, hp.token, "run it").code == 200

    # wait until the invocation is published, then snapshot while the tool is
    # still running (`sleep 2` holds the boundary open)
    var events: seq[RpcEvent]
    var sawCall = false
    let callDeadline = epochTime() + 30.0
    while not sawCall and epochTime() < callDeadline:
      events = allEvents(nil, hp.url, hp.token, 800)
      for r in foldAll(events):
        if r.family == "tool_call": sawCall = true
      if not sawCall: sleep 5
    check sawCall

    let snap = getSnapshot(hp.url, hp.token)
    check snap.state == "running"
    var haveCall = false
    var haveResult = false
    var callRow: SnapRow
    for r in snap.rows:
      if r.family == "tool_call":
        haveCall = true
        callRow = r
      if r.family == "tool_result": haveResult = true
    check haveCall
    check not haveResult          # the tool result is after the watermark
    check callRow.callId.len > 0
    check callRow.name == "bash"
    check callRow.state == "final"
    for r in snap.rows:
      check r.lastSeq <= snap.watermark

    # finish the turn and reconstruct from the tool-execution snapshot
    var ended = false
    let endDeadline = epochTime() + 40.0
    while not ended and epochTime() < endDeadline:
      events = allEvents(nil, hp.url, hp.token, 800)
      for ev in events:
        if ev.kind == "end": ended = true
      if not ended: sleep 20
    check ended
    checkReconstruct(snap, events, "tool-execution")
    let full = foldAll(events)
    let calls = full.filterIt(it.family == "tool_call")
    let results = full.filterIt(it.family == "tool_result")
    check calls.len == 1 and results.len == 1
    check results[0].callId == calls[0].callId
    check results[0].ok == "1"
    let idle = getSnapshot(hp.url, hp.token)
    check idle.state == "idle"
    checkReconstruct(idle, events, "tool-execution-idle")

  test "legacy /scrollback TSV parses unchanged for renderScrollback":
    let root = newFixture("legacy_scrollback")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writePlainResponse(root)
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)
    # cell text that exercises the TSV escaping the legacy parser depends on
    let tricky = "C:\\tmp\\a\tb\r\nc"
    check rpcPostPrompt(hp.url, hp.token, tricky).code == 200
    var events: seq[RpcEvent]
    var ended = false
    let deadline = epochTime() + 30.0
    while not ended and epochTime() < deadline:
      events = allEvents(nil, hp.url, hp.token, 800)
      for ev in events:
        if ev.kind == "end": ended = true
      if not ended: sleep 20
    check ended

    let raw = rpcRequest(hp.url, hp.token, "GET", "/scrollback")
    check raw.code == 200
    let lines = raw.body.splitLines().filterIt(it.len > 0)
    check lines.len == 2
    for line in lines:
      let cells = line.split('\t')
      check cells.len == 2                       # frozen `role \t text`
      check cells[0] in ["user", "assistant"]    # never a v2 record tag
    check lines[0] == "user\t" & escTsv(tricky)   # escaped exactly once
    check lines[1] == "assistant\tok"
    # the parser `attach.nim` uses (rpcclient.rpcGetScrollback -> renderScrollback)
    let legacy = rpcGetScrollback(hp.url, hp.token)
    check legacy.ok
    check legacy.rows.len == 2
    check legacy.rows[0].role == "user"
    check legacy.rows[0].text == tricky
    check legacy.rows[1].role == "assistant"
    check legacy.rows[1].text == "ok"
    # the snapshot route beside it does not alter the legacy body
    discard getSnapshot(hp.url, hp.token)
    check rpcRequest(hp.url, hp.token, "GET", "/scrollback").body == raw.body
