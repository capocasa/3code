discard """
  disabled: "win"
"""
## Semantic rows (`row` / `row_delta`, docs/remote-frontend.md §9) are a
## property of the session, not of the host that runs it: the same
## deterministic provider turn driven through the headless RPC and through a
## live interactive session publishes the same rows, with the same stable
## ids and the same tool pairing. Row text is authoritative visible data —
## never the hidden system/instruction context, never the injected
## `<session_context>` / `<project_notes>` preamble.
import std/[json, os, options, osproc, sequtils, strformat, strscans,
            streams, strtabs, strutils, tables, times, unittest]
import tty_expect
import stub_helpers
import threecode/rpcclient

const
  Prompt = "read both notes"
  NoteFile = "first line\nsecond line\n"
  SecondFile = "other content\n"

type
  RowRec = object
    id: string
    family: string
    state: string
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

proc newFixture(name: string): string =
  result = getTempDir() / "3code_semantic_rows" /
    (name & "_" & $getCurrentProcessId())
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
  ## Turn 1 asks for the `read` tool; turn 2 streams the visible answer.
  result = root / "run" / "stub_responses.json"
  writeFile(result, $(%*[
    {"role": "assistant", "content": "",
     "tool_calls": [
       {"id": "call_read_1", "type": "function",
        "function": {"name": "read",
                     "arguments": "{\"path\":\"note.txt\"}"}},
       {"id": "call_read_2", "type": "function",
        "function": {"name": "read",
                     "arguments": "{\"path\":\"second.txt\"}"}}],
     "usage": {"promptTokens": 11, "completionTokens": 2,
               "totalTokens": 13, "cachedTokens": 0}},
    {"role": "assistant", "content": "Read the note.",
     "reasoning_content": "checking both files",
     "reasoningChunks": ["checking ", "both files"],
     "contentChunks": ["Read ", "the note."],
     "usage": {"promptTokens": 12, "completionTokens": 3,
               "totalTokens": 15, "cachedTokens": 0}}]))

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

proc foldRows(events: seq[RpcEvent]): seq[RowRec] =
  ## Apply `row` / `row_delta` the way the contract tells a client to:
  ## a `row` for an unseen id opens it, a later `row` replaces it in place,
  ## `row_delta` appends visible text to the identified row.
  var order: seq[string]
  var byId = initTable[string, RowRec]()
  for ev in events:
    case ev.kind
    of "row":
      var rec: RowRec
      for (k, v) in parseKV(ev.text):
        case k
        of "row_id": rec.id = v
        of "family": rec.family = v
        of "state": rec.state = v
        of "text": rec.text = v
        of "turn": rec.turn = v
        of "call_id": rec.callId = v
        of "name": rec.name = v
        of "args": rec.args = v
        of "ok": rec.ok = v
        of "code": rec.code = v
        of "command": rec.command = v
        of "iid": rec.iid = v
        of "kind": rec.kind = v
        of "outcome": rec.outcome = v
        else: discard
      if rec.id.len == 0: continue
      if rec.id notin byId: order.add rec.id
      byId[rec.id] = rec
    of "row_delta":
      var rid, chunk: string
      for (k, v) in parseKV(ev.text):
        if k == "row_id": rid = v
        elif k == "text": chunk = v
      if rid in byId: byId[rid].text.add chunk
    else: discard
  for id in order: result.add byId[id]

proc waitReg(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 200:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0:
        return r
    sleep 25
  none(RpcEntry)

proc collectTurnEvents(tty: TtySession; baseUrl, token: string;
                       timeoutMs = 40000): seq[RpcEvent] =
  ## Poll until the turn's `end` event lands; `tty` (when given) is pumped so
  ## the live terminal keeps draining while the turn runs.
  var cursor = 0'i64
  var sawEnd = false
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while not sawEnd and epochTime() < deadline:
    if tty != nil:
      tty.drain(20)
    let r = rpcPollEvents(baseUrl, token, cursor, timeoutMs = 1500)
    if r.ok:
      for ev in r.events:
        cursor = max(cursor, ev.seqNum)
        result.add ev
        if ev.kind == "end": sawEnd = true
    else:
      sleep 30
  check sawEnd

proc checkStreaming(events: seq[RpcEvent]) =
  ## The assistant row is published as `open` and grown by `row_delta`
  ## before the authoritative `final` update (contract §6.3).
  var sawOpen = false
  var sawDelta = false
  var openId = ""
  for ev in events:
    if ev.kind == "row":
      var family, state, rid: string
      for (k, v) in parseKV(ev.text):
        case k
        of "family": family = v
        of "state": state = v
        of "row_id": rid = v
        else: discard
      if family == "assistant" and state == "open":
        sawOpen = true
        openId = rid
    elif ev.kind == "row_delta":
      for (k, v) in parseKV(ev.text):
        if k == "row_id" and v == openId: sawDelta = true
  check sawOpen
  check sawDelta

proc semanticRowsOf(events: seq[RpcEvent]): seq[RowRec] =
  for rec in foldRows(events):
    # Every published row must belong to a documented family.
    check rec.family in ["user", "assistant", "reasoning", "tool_call",
                         "tool_result", "notice", "error", "command_output",
                         "interaction"]
    result.add rec

proc describe(rows: seq[RowRec]): string =
  for r in rows:
    result.add &"{r.id} {r.family} {r.state} turn={r.turn} call={r.callId} " &
      &"name={r.name} ok={r.ok} code={r.code} cmd={r.command} " &
      &"text={r.text.escape}\n"

proc checkHiddenAbsent(rows: seq[RowRec]) =
  for r in rows:
    for field in [r.text, r.args, r.name, r.command]:
      check "You are the GLM edition of 3code" notin field
      check "<session_context>" notin field
      check "</session_context>" notin field
      check "<project_notes>" notin field
      check "</project_notes>" notin field

proc checkTurnRows(rows: seq[RowRec]) =
  check rows.len >= 6
  # user prompt: the actual text the client submitted
  check rows[0].family == "user"
  check rows[0].state == "final"
  check rows[0].text == Prompt
  check rows[0].turn == "1"
  # rows appear in creation order, with stable ids r1..rN
  for i, r in rows: check r.id == "r" & $(i + 1)
  # assistant: opened, streamed, finalized with the committed visible text
  let assistants = rows.filterIt(it.family == "assistant")
  check assistants.len == 1
  check assistants[0].state == "final"
  check assistants[0].text == "Read the note."
  # visible reasoning: one row, finalized with the whole trace
  let reasoning = rows.filterIt(it.family == "reasoning")
  check reasoning.len == 1
  check reasoning[0].state == "final"
  check reasoning[0].text == "checking both files"
  # tool pairs: matched by call_id, never by adjacency
  var calls, results: seq[RowRec]
  for r in rows:
    if r.family == "tool_call": calls.add r
    elif r.family == "tool_result": results.add r
  check calls.len == 2
  check results.len == 2
  check calls[0].name == "read"
  check calls[1].name == "read"
  check calls[0].callId.len > 0
  check calls[0].callId != calls[1].callId
  var byId = initTable[string, RowRec]()
  for res in results: byId[res.callId] = res
  for c in calls:
    check c.callId in byId
    let res = byId[c.callId]
    check res.ok == "1"
    # the paired result is this call's own file, not the neighbouring one
    if "second.txt" in c.args:
      check res.text == SecondFile.strip
    else:
      check res.text == NoteFile.strip
  checkHiddenAbsent(rows)

proc waitRow(tty: TtySession; url, token: string; cursor: var int64;
             pick: proc(rows: seq[RowRec]): Option[RowRec];
             timeoutMs = 30000): Option[RowRec] =
  ## Poll the event stream until the folded rows satisfy `pick`, keeping
  ## the live terminal drained while the session works.
  var events: seq[RpcEvent]
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(20)
    let r = rpcPollEvents(url, token, cursor, timeoutMs = 1500)
    if r.ok:
      for ev in r.events:
        cursor = max(cursor, ev.seqNum)
        events.add ev
      let picked = pick(foldRows(events))
      if picked.isSome: return picked
    else:
      sleep 30
  none(RowRec)

suite "semantic rows":
  let stub = ensureStubBinary()

  test "one deterministic turn publishes equivalent rows in both hosts":
    # ---- headless ----
    let hRoot = newFixture("headless")
    defer: removeDir(hRoot)
    writeConfiguredProvider(hRoot)
    writeFile(hRoot / "proj" / "note.txt", NoteFile)
    writeFile(hRoot / "proj" / "second.txt", SecondFile)
    let hResponses = writeResponses(hRoot)
    let env = newStringTable()
    env["XDG_DATA_HOME"] = hRoot / "xdg"
    env["XDG_CONFIG_HOME"] = hRoot / "xdg"
    env["XDG_CACHE_HOME"] = hRoot / "xdg" / "cache"
    env["TMPDIR"] = hRoot / "tmp"
    env["HOME"] = hRoot
    env["PATH"] = getEnv("PATH")
    mergeChildConf(childConfigFile(env), test = [("stub_responses", hResponses)])
    let child = startProcess(stub, workingDir = hRoot / "proj",
                             args = @["--rpc=0"], env = env, options = {})
    defer:
      try: child.terminate()
      except CatchableError: discard
      try: discard child.waitForExit(timeout = 10000)
      except CatchableError: discard
      try: child.close()
      except CatchableError: discard
    var hPort = 0
    let listenLine = child.outputStream.readLine()
    discard listenLine.scanf("3code rpc listening on 127.0.0.1:$i", hPort)
    check hPort > 0
    var hToken = ""
    for _ in 0 ..< 100:
      let regPath = hRoot / "xdg" / "3code" / "rpc" / $child.processID
      if fileExists(regPath):
        let parsed = parseRegistryLine(readFile(regPath), regPath)
        if parsed.isSome and parsed.get.token.len > 0:
          hToken = parsed.get.token
          break
      sleep 20
    check hToken.len > 0
    let hUrl = "http://127.0.0.1:" & $hPort
    check rpcPostPrompt(hUrl, hToken, Prompt).code == 200
    let headlessEvents = collectTurnEvents(nil, hUrl, hToken)
    let headlessRows = semanticRowsOf(headlessEvents)

    # ---- interactive ----
    let iRoot = newFixture("interactive")
    defer: removeDir(iRoot)
    writeConfiguredProvider(iRoot)
    writeFile(iRoot / "run" / "note.txt", NoteFile)
    writeFile(iRoot / "run" / "second.txt", SecondFile)
    let iResponses = writeResponses(iRoot)
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = iRoot / "run",
                            env = ttyEnv(iRoot, iResponses),
                            keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(iRoot, tty.pid.int)
    check reg.isSome
    let iUrl = "http://127.0.0.1:" & $reg.get.port
    let iToken = reg.get.token
    check rpcPostPrompt(iUrl, iToken, Prompt).code == 200
    let interactiveEvents = collectTurnEvents(tty, iUrl, iToken)
    let interactiveRows = semanticRowsOf(interactiveEvents)
    tty.drain(300)
    tty.expectAlive()

    checkTurnRows(headlessRows)
    checkTurnRows(interactiveRows)
    checkStreaming(headlessEvents)
    checkStreaming(interactiveEvents)
    if describe(headlessRows) != describe(interactiveRows):
      echo "HEADLESS:\n" & describe(headlessRows)
      echo "INTERACTIVE:\n" & describe(interactiveRows)
    check describe(headlessRows) == describe(interactiveRows)

  test "an executed colon command publishes a command_output row":
    let root = newFixture("command_output")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = writeResponses(root)
    let tty = newTtySession(stub, args = ["-x", "-i"], cwd = root / "run",
                            env = ttyEnv(root, responses),
                            keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(root, tty.pid.int)
    check reg.isSome
    let url = "http://127.0.0.1:" & $reg.get.port
    let token = reg.get.token
    tty.send ":help\r"
    var found = false
    var rec: RowRec
    let deadline = epochTime() + 30.0
    var cursor = 0'i64
    while not found and epochTime() < deadline:
      tty.drain(20)
      let r = rpcPollEvents(url, token, cursor, timeoutMs = 1500)
      if r.ok:
        for ev in r.events:
          cursor = max(cursor, ev.seqNum)
          if ev.kind != "row": continue
          var candidate: RowRec
          for (k, v) in parseKV(ev.text):
            case k
            of "family": candidate.family = v
            of "state": candidate.state = v
            of "text": candidate.text = v
            of "command": candidate.command = v
            of "ok": candidate.ok = v
            else: discard
          if candidate.family == "command_output":
            found = true
            rec = candidate
      else:
        sleep 30
    check found
    check rec.state == "final"
    check rec.command == ":help"
    check rec.ok == "1"
    check rec.text.len > 0
    check '\e' notin rec.text
    tty.expectAlive()

  test "an armed permission ask publishes an interaction row pair":
    let root = newFixture("interaction")
    defer: removeDir(root)
    writeConfiguredProvider(root, sandboxOff = false)
    createDir(root / "run" / "vault")
    writeFile(root / "run" / ".sandbox",
      "deny /\nallow ./\nask ./vault\ndeny ./locked\n")
    let responses = root / "run" / "stub_responses.json"
    writeFile(responses, $(%*[
      {"content": "", "tool_calls": [{
        "id": "call_1", "type": "function",
        "function": {"name": "write",
                     "arguments": "{\"path\":\"vault/out.txt\",\"body\":\"no\\n\"}"}}]},
      {"content": "denied"}]))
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
    var cursor = 0'i64
    let armed = waitRow(tty, url, token, cursor, proc(rows: seq[RowRec]): Option[RowRec] =
      for r in rows:
        if r.family == "interaction" and r.state == "open": return some(r)
      none(RowRec))
    check armed.isSome
    let openRec = armed.get
    check openRec.kind == "permission"
    check openRec.iid.len > 0
    tty.drain(80)
    tty.send ":d"
    tty.send "\n"
    let resolved = waitRow(tty, url, token, cursor, proc(rows: seq[RowRec]): Option[RowRec] =
      for r in rows:
        if r.family == "interaction" and r.state == "final": return some(r)
      none(RowRec))
    check resolved.isSome
    let finalRec = resolved.get
    check finalRec.id == openRec.id
    check finalRec.iid == openRec.iid
    check finalRec.outcome == "answered"
    check finalRec.text.len == 0
    # The ask interrupts the tool, so the interaction row is created
    # between the tool invocation and its result: the pair still holds by
    # call_id, never by adjacency.
    var rows: seq[RowRec]
    var haveResult = false
    let rowsDeadline = epochTime() + 30.0
    while not haveResult and epochTime() < rowsDeadline:
      tty.drain(20)
      let allEvs = rpcPollEvents(url, token, 0, timeoutMs = 2000)
      if allEvs.ok:
        rows = foldRows(allEvs.events)
        for r in rows:
          if r.family == "tool_result": haveResult = true
      else:
        sleep 30
    check haveResult
    var callIdx = -1
    var askIdx = -1
    var resIdx = -1
    for i, r in rows:
      case r.family
      of "tool_call": callIdx = i
      of "interaction": askIdx = i
      of "tool_result": resIdx = i
      else: discard
    check callIdx >= 0
    check resIdx > callIdx
    check askIdx > callIdx and askIdx < resIdx
    check rows[callIdx].callId.len > 0
    check rows[resIdx].callId == rows[callIdx].callId
    check rows[resIdx].ok == "0"
    tty.expectAlive()
