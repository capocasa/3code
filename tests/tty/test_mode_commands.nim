discard """
  disabled: "win"
"""
## Goal and cybernetic mode command families, status/state reporting and the
## special interactions a headless session reaches through the same dispatcher
## as the terminal (docs/remote-frontend.md §8.2, docs/capability-matrix.md §2).
## A goal/cyber arm composes the same kickoff and runs the same kickoff turn
## the terminal controller does (`turns.composeModeKickoff`), `:clear <text>`,
## bare `:retry`, `:btw`, `:summarize` and `:resume <id>` run on the RPC worker
## thread so control routes and snapshot reads stay responsive while they
## work, and the terminal-only (external editor), build-gated and detached
## forms stay explicit `not_supported` errors instead of a false success.
import std/[httpcore, json, options, os, osproc, sequtils, strscans, streams,
            strtabs, strutils, tables, times, unittest, uri]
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

proc newFixture(name: string): string =
  result = getTempDir() / "3code_mode_commands" /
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

proc writeResponses(root: string; nodes: seq[JsonNode]): string =
  result = root / "run" / "stub_responses.json"
  var arr = newJArray()
  for n in nodes: arr.add n
  writeFile(result, $arr)

proc reply(content: string; delayMs = 0): JsonNode =
  result = %*{"role": "assistant", "content": content,
    "usage": {"promptTokens": 2, "completionTokens": 1,
              "totalTokens": 3, "cachedTokens": 0}}
  if delayMs > 0:
    result["preStreamDelayMs"] = %delayMs

proc toolReply(name, argsJson: string): JsonNode =
  %*{"role": "assistant", "content": "", "contentChunks": [],
     "tool_calls": [{"id": "c_" & name & "_" & $argsJson.len,
       "type": "function",
       "function": {"name": name, "arguments": argsJson}}],
     "usage": {"promptTokens": 2, "completionTokens": 1,
               "totalTokens": 3, "cachedTokens": 0}}

proc writeToolJson(path, body: string): string =
  $(%*{"path": path, "body": body})

const CyberPlan = """# Feature Build

## Background

Small repo.

## Tasks

- [ ] Create alpha.txt

## Implementation Learnings
"""

proc textResponses(texts: seq[string]): seq[JsonNode] =
  for t in texts: result.add reply(t)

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

proc rowsKv(events: seq[RpcEvent]; family: string): seq[Table[string, string]] =
  for ev in events:
    if ev.kind != "row": continue
    let kv = parseKvCells(ev.text.split('\t'))
    if kv.getOrDefault("family", "") == family: result.add kv

proc pollInto(url, token: string; cursor: var int64; all: var seq[RpcEvent];
              timeoutMs = 300): bool =
  let r = rpcPollEvents(url, token, cursor, timeoutMs = timeoutMs)
  if not r.ok or r.code != 200: return false
  for ev in r.events:
    if ev.seqNum > cursor: cursor = ev.seqNum
    all.add ev
  true

proc waitRows(tty: TtySession; url, token: string; cursor: var int64;
              all: var seq[RpcEvent]; want: int; timeoutMs = 20000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    if tty != nil: tty.drain(10)
    discard pollInto(url, token, cursor, all,
                     timeoutMs = (if tty == nil: 400 else: 100))
    if rowsKv(all, "command_output").len >= want: return true
    sleep 10
  false

proc waitHeadlessIdle(url, token: string; timeoutMs = 20000): bool =
  let deadline = epochTime() + timeoutMs.float / 1000.0
  while epochTime() < deadline:
    let id = rpcGetId(url, token)
    if id.isSome and not id.get.busy: return true
    sleep 25
  false

proc sendLine(tty: TtySession; line: string) =
  tty.send line
  tty.send "\n"
  tty.drain(30)

proc runHeadlessCommand(hp: HeadlessProc; cmd, op: string;
                        cursor: var int64; all: var seq[RpcEvent];
                        want: int): Table[string, string] =
  let resp = postPromptExt(hp.url, hp.token, cmd, op)
  check resp.code == 200
  let ack = parseAck(resp.body)
  check ack.kind == "accepted"
  check ack.kv.getOrDefault("queue_pos") == "0"
  check waitRows(nil, hp.url, hp.token, cursor, all, want)
  check waitHeadlessIdle(hp.url, hp.token)
  let rows = rowsKv(all, "command_output")
  check rows.len >= want
  rows[want - 1]

suite "goal and cybernetic mode commands over the RPC frontend":
  let stub = ensureStubBinary()

  test "goal family: arm runs the kickoff turn, idle status and cancel match the terminal":
    let headRoot = newFixture("headless_goal")
    defer: removeDir(headRoot)
    # The arm's kickoff turn reply, then the goal verifier's SATISFIED verdict.
    let headResp = writeResponses(headRoot, @[
      reply("Goal kickoff reply."),
      reply("Goal satisfied.\nVERDICT: SATISFIED")])
    var hp = startHeadless(headRoot, stub, headResp)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # Idle status and cancel before any arm: `:goal` reports the absence and
    # `:goal cancel` refuses — the terminal bodies are compared below.
    let idle = runHeadlessCommand(hp, ":goal", "op-goal-idle", cursor, all, 1)
    check idle.getOrDefault("ok") == "0"
    check "no goal active" in idle.getOrDefault("text")
    let cancelIdle = runHeadlessCommand(hp, ":goal cancel", "op-goal-cancel0",
                                        cursor, all, 2)
    check cancelIdle.getOrDefault("ok") == "0"
    check "no goal active" in cancelIdle.getOrDefault("text")

    # The arm: accepted, and the kickoff turn runs to its verifier.
    let arm = runHeadlessCommand(hp, ":goal ship the widget", "op-goal-arm",
                                 cursor, all, 3)
    check arm.getOrDefault("ok") == "1"
    check "Goal kickoff reply." in arm.getOrDefault("text")

    # The kickoff item reached the event stream as a `notice` row (the ⚑
    # marker the terminal paints), never as a model prompt.
    let notices = rowsKv(all, "notice").mapIt(it.getOrDefault("text"))
    check notices.anyIt("ship the widget" in it)
    # The kickoff message itself is in the conversation/scrollback.
    let scroll = rpcGetScrollback(hp.url, hp.token)
    check scroll.ok
    let joined = scroll.rows.mapIt(it.text).join("\n")
    check "Goal armed:" in joined
    check "ship the widget" in joined

    # The verifier retired the goal: status is idle again, and the model
    # prompt never carried the colon command line.
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 300)
    let after = runHeadlessCommand(hp, ":goal", "op-goal-after", cursor, all, 4)
    check after.getOrDefault("ok") == "0"
    check "no goal active" in after.getOrDefault("text")

    # Terminal parity for the status/cancel forms: same body, same ok flag.
    let ttyRoot = newFixture("tty_goal")
    defer: removeDir(ttyRoot)
    let ttyResp = writeResponses(ttyRoot, textResponses(@["unused"]))
    let tty = newTtySession(stub, args = ["-i"], cwd = ttyRoot / "run",
                            env = ttyEnv(ttyRoot, ttyResp), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(ttyRoot, tty.pid.int)
    check reg.isSome
    let ttyUrl = "http://127.0.0.1:" & $reg.get.port
    let ttyToken = reg.get.token
    var ttyCursor = 0'i64
    var ttyAll: seq[RpcEvent]
    for i, cmd in [":goal", ":goal cancel"]:
      sendLine(tty, cmd)
      check waitRows(tty, ttyUrl, ttyToken, ttyCursor, ttyAll, i + 1)
    let tRows = rowsKv(ttyAll, "command_output")
    check tRows[0].getOrDefault("text") == idle.getOrDefault("text")
    check tRows[0].getOrDefault("ok") == idle.getOrDefault("ok")
    check tRows[1].getOrDefault("text") == cancelIdle.getOrDefault("text")
    check tRows[1].getOrDefault("ok") == cancelIdle.getOrDefault("ok")
    tty.drain(100)
    tty.expectAlive()

  test "cyber family: the arm writes the plan state and runs the plan phase":
    let headRoot = newFixture("headless_cyber")
    defer: removeDir(headRoot)
    # Planning turn: the planner writes the plan file, then the plan
    # verifier's BLOCKED verdict ends the run deterministically (the stub
    # recipe the interactive cyber tests use).
    let headResp = writeResponses(headRoot, @[
      toolReply("write", writeToolJson(".3code/cyber", CyberPlan)),
      reply("Plan written."),
      reply("Prompt is too small for cybernetic mode.\nVERDICT: BLOCKED: trivial one-file edit")])
    var hp = startHeadless(headRoot, stub, headResp)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]

    let idle = runHeadlessCommand(hp, ":cyber", "op-cyber-idle", cursor, all, 1)
    check idle.getOrDefault("ok") == "0"
    check "no cybernetic active" in idle.getOrDefault("text")
    let abortIdle = runHeadlessCommand(hp, ":cyber abort", "op-cyber-abort0",
                                       cursor, all, 2)
    check abortIdle.getOrDefault("ok") == "0"

    let arm = runHeadlessCommand(hp, ":cyber fix one typo", "op-cyber-arm",
                                 cursor, all, 3)
    check arm.getOrDefault("ok") == "1"
    check "Plan written." in arm.getOrDefault("text")

    # The planning prompt reached the conversation under the ◈ marker, and
    # the run went through the phase machine to its BLOCKED retirement.
    let notices = rowsKv(all, "notice").mapIt(it.getOrDefault("text"))
    check notices.anyIt("fix one typo" in it)
    let runDir = headRoot / "proj"
    check not fileExists(runDir / ".3code" / "cyber")
    check not fileExists(runDir / ".3code" / "cyber-state.json")
    check fileExists(runDir / ".3code" / "cyber-blocked")

    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 300)
    let after = runHeadlessCommand(hp, ":cyber", "op-cyber-after", cursor, all, 4)
    check after.getOrDefault("ok") == "0"
    check "no cybernetic active" in after.getOrDefault("text")

    # Terminal parity for the idle status/abort bodies.
    let ttyRoot = newFixture("tty_cyber")
    defer: removeDir(ttyRoot)
    let ttyResp = writeResponses(ttyRoot, textResponses(@["unused"]))
    let tty = newTtySession(stub, args = ["-i"], cwd = ttyRoot / "run",
                            env = ttyEnv(ttyRoot, ttyResp), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(ttyRoot, tty.pid.int)
    check reg.isSome
    let ttyUrl = "http://127.0.0.1:" & $reg.get.port
    let ttyToken = reg.get.token
    var ttyCursor = 0'i64
    var ttyAll: seq[RpcEvent]
    for i, cmd in [":cyber", ":cyber abort"]:
      sendLine(tty, cmd)
      check waitRows(tty, ttyUrl, ttyToken, ttyCursor, ttyAll, i + 1)
    let tRows = rowsKv(ttyAll, "command_output")
    check tRows[0].getOrDefault("text") == idle.getOrDefault("text")
    check tRows[0].getOrDefault("ok") == idle.getOrDefault("ok")
    check tRows[1].getOrDefault("text") == abortIdle.getOrDefault("text")
    check tRows[1].getOrDefault("ok") == abortIdle.getOrDefault("ok")
    tty.drain(100)
    tty.expectAlive()

  test "special interactions: :clear <text>, bare :retry and :btw keep the loop responsive":
    let root = newFixture("headless_special")
    defer: removeDir(root)
    let resp = writeResponses(root, @[
      reply("first answer"),         # prompt 1
      reply("fresh start reply"),    # :clear now start over
      reply("retry answer"),         # bare :retry
      reply("aside answer", delayMs = 600)])  # :btw side call
    var hp = startHeadless(root, stub, resp)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # A first turn, so there is a conversation to clear / retry.
    let p1 = postPromptExt(hp.url, hp.token, "first prompt", "op-p1")
    check p1.code == 200
    check waitHeadlessIdle(hp.url, hp.token)
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 400)

    # `:clear <text>`: the clear runs in the dispatcher, the text runs as
    # the next prompt on the fresh context and its reply is the command's
    # answer (same as the terminal's re-queued follow prompt).
    let cleared = runHeadlessCommand(hp, ":clear now start over",
                                     "op-clear-follow", cursor, all, 1)
    check cleared.getOrDefault("ok") == "1"
    check "fresh start reply" in cleared.getOrDefault("text")
    let userRows = rowsKv(all, "user").mapIt(it.getOrDefault("text"))
    check userRows.len >= 1
    check userRows[^1] == "now start over"

    # Bare `:retry`: an empty submit — a turn on the conversation as it
    # stands, no new user message, the reply is the body.
    let retried = runHeadlessCommand(hp, ":retry", "op-retry-bare",
                                     cursor, all, 2)
    check retried.getOrDefault("ok") == "1"
    check "retry answer" in retried.getOrDefault("text")
    let userRowsAfter = rowsKv(all, "user").mapIt(it.getOrDefault("text"))
    check userRowsAfter == userRows

    # `:btw <question>`: a side call folded into the body, never a message.
    let btwResp = postPromptExt(hp.url, hp.token, ":btw what did I say?",
                                "op-btw-1")
    check btwResp.code == 200
    check parseAck(btwResp.body).kind == "accepted"
    # While the side call is in flight the HTTP loop keeps answering: the
    # worker thread runs it, not the event loop.
    var controlOk = false
    let controlDeadline = epochTime() + 10.0
    while epochTime() < controlDeadline:
      let t0 = epochTime()
      let id = rpcRequest(hp.url, hp.token, "GET", "/id")
      let snap = rpcRequest(hp.url, hp.token, "GET", "/snapshot")
      check id.code == 200 and snap.code == 200
      check epochTime() - t0 < 1.0
      discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 100)
      if rowsKv(all, "command_output").len >= 3:
        controlOk = true
        break
    check controlOk
    check waitHeadlessIdle(hp.url, hp.token)
    let btwRow = rowsKv(all, "command_output")[2]
    check btwRow.getOrDefault("ok") == "1"
    check "what did I say?" in btwRow.getOrDefault("text")
    check "aside answer" in btwRow.getOrDefault("text")
    # Neither the question nor the answer entered the conversation.
    let scroll = rpcGetScrollback(hp.url, hp.token)
    check scroll.ok
    let joined = scroll.rows.mapIt(it.text).join("\n")
    check "aside answer" notin joined
    check "what did I say?" notin joined

  test ":summarize compacts the conversation headless":
    let root = newFixture("headless_summarize")
    defer: removeDir(root)
    # Six prompts -> system + 12 messages (>= SummarizeKeepRecent + 4), then
    # the summarizer's own model call.
    var nodes: seq[JsonNode]
    for i in 0 ..< 6: nodes.add reply("turn reply " & $i)
    nodes.add reply("recap of the earlier turns")
    var hp = startHeadless(root, stub, writeResponses(root, nodes))
    defer: stopHeadless(hp)
    for i in 0 ..< 6:
      let r = postPromptExt(hp.url, hp.token, "prompt " & $i, "op-sum-" & $i)
      check r.code == 200
      check waitHeadlessIdle(hp.url, hp.token)
    let before = rpcGetScrollback(hp.url, hp.token)
    check before.ok and before.rows.len == 12
    var cursor = 0'i64
    var all: seq[RpcEvent]
    let sum = runHeadlessCommand(hp, ":summarize", "op-summarize",
                                 cursor, all, 1)
    check sum.getOrDefault("ok") == "1"
    check "collapsed" in sum.getOrDefault("text")
    let after = rpcGetScrollback(hp.url, hp.token)
    check after.ok
    check after.rows.len < before.rows.len

  test ":resume <id> swaps the transcript in place and reports the new session":
    let root = newFixture("headless_resume")
    defer: removeDir(root)
    let resp = writeResponses(root, textResponses(@[
      "first session reply"]))
    # Session one: one prompt, then stop so the dir lock is released.
    var first = startHeadless(root, stub, resp)
    let p1 = postPromptExt(first.url, first.token, "first session prompt",
                           "op-res-1")
    check p1.code == 200
    check waitHeadlessIdle(first.url, first.token)
    let firstId = rpcGetId(first.url, first.token)
    check firstId.isSome
    let oldSid = firstId.get.sessionId
    check oldSid.len > 0
    stopHeadless(first)

    # Session two starts a fresh transcript, then resumes session one.
    # Its own stub file: each process indexes responses from zero.
    let resp2 = root / "run" / "stub_responses_second.json"
    writeFile(resp2, $(%*textResponses(@["resumed session reply"])))
    var hp = startHeadless(root, stub, resp2)
    defer: stopHeadless(hp)
    let cur = rpcGetId(hp.url, hp.token)
    check cur.isSome
    check cur.get.sessionId.len > 0
    check cur.get.sessionId != oldSid

    var cursor = 0'i64
    var all: seq[RpcEvent]
    let res = runHeadlessCommand(hp, ":resume " & oldSid, "op-resume", cursor,
                                 all, 1)
    check res.getOrDefault("ok") == "1"
    check ("resumed " & oldSid) in res.getOrDefault("text")

    # The reported identity, the registry row and the transcript all follow.
    let id = rpcGetId(hp.url, hp.token)
    check id.isSome
    check id.get.sessionId == oldSid
    let reg = waitReg(root, hp.child.processID)
    check reg.isSome and reg.get.sessionId == oldSid
    let scroll = rpcGetScrollback(hp.url, hp.token)
    check scroll.ok
    let joined = scroll.rows.mapIt(it.text).join("\n")
    check "first session prompt" in joined
    check "first session reply" in joined
    # The resumed history was replayed into the semantic row stream too.
    let replayed = rowsKv(all, "user").mapIt(it.getOrDefault("text"))
    check replayed.anyIt(it == "first session prompt")
    let snap = rpcRequest(hp.url, hp.token, "GET", "/snapshot")
    check snap.code == 200
    check ("session_id\t" & oldSid) in snap.body

    # And the conversation really is the resumed one.
    let p2 = postPromptExt(hp.url, hp.token, "continue the old session",
                           "op-res-2")
    check p2.code == 200
    check waitHeadlessIdle(hp.url, hp.token)
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 400)
    let row = rowsKv(all, "assistant")
    check row.len >= 1
    check "resumed session reply" in row[^1].getOrDefault("text")

  test "terminal-only, build-gated and detached forms stay explicit errors":
    let root = newFixture("headless_limits")
    defer: removeDir(root)
    let resp = writeResponses(root, textResponses(@["unused"]))
    var hp = startHeadless(root, stub, resp)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # Editor-spawning verbs need a terminal: explicit `terminal_only`.
    for i, cmd in [":sandbox edit", ":cmd 1 edit", ":goal edit", ":cyber edit"]:
      let r = postPromptExt(hp.url, hp.token, cmd, "op-term-" & $i)
      check r.code == 501
      let a = parseAck(r.body)
      check a.kind == "error" and a.code == "not_supported"
      check a.kv.getOrDefault("reason") == "terminal_only"

    # A typed `:detach` still needs the controller (its wire equivalent is
    # POST /handoff; the lifecycle task wires that distinction).
    let det = postPromptExt(hp.url, hp.token, ":detach", "op-detach")
    check det.code == 501
    let da = parseAck(det.body)
    check da.kind == "error" and da.code == "not_supported"
    check da.kv.getOrDefault("reason") == "controller_required"

    # `:computer` is compiled out of this build.
    let comp = postPromptExt(hp.url, hp.token, ":computer", "op-computer")
    check comp.code == 501
    let ca = parseAck(comp.body)
    check ca.kind == "error" and ca.code == "not_supported"
    check ca.kv.getOrDefault("reason") == "build_gated"

    # Nothing above reached the model or the transcript.
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 300)
    check rowsKv(all, "command_output").len == 0
    check all.filterIt(it.kind == "user").len == 0
    let scroll = rpcGetScrollback(hp.url, hp.token)
    check scroll.ok and scroll.rows.len == 0
