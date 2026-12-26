discard """
  disabled: "win"
"""
## Non-interactive colon commands routed through the shared dispatcher
## (docs/remote-frontend.md §8.2/§9.3). Headless `POST /prompt` executes
## recognised commands through `ui.handleCommandResult` exactly as
## `library.AgentSession.command` does and publishes `command_output` rows;
## the terminal (`3code -i`) executes the same dispatcher and must produce
## byte-identical bodies for informational, model and sandbox families.
## Commands never enter the model prompt: the transcript/messages of a
## headless session hold only the real prompts. Unknown commands and
## `ckModal`/`ckQuit`/build-gated/controller-required forms stay explicit
## errors before dispatch.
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
  result = getTempDir() / "3code_command_dispatch" /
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
models = "stub-model stub-alt"
""")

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
              all: var seq[RpcEvent]; want: int; timeoutMs = 15000): bool =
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

suite "non-interactive colon command dispatch":
  let stub = ensureStubBinary()

  test "headless commands execute through the dispatcher and match the terminal":
    let headRoot = newFixture("headless_families")
    defer: removeDir(headRoot)
    let headResp = writeResponses(headRoot, @["unused"])
    var hp = startHeadless(headRoot, stub, headResp)
    defer: stopHeadless(hp)

    let ttyRoot = newFixture("tty_families")
    defer: removeDir(ttyRoot)
    let ttyResp = writeResponses(ttyRoot, @["unused"])
    let tty = newTtySession(stub, args = ["-i"], cwd = ttyRoot / "run",
                            env = ttyEnv(ttyRoot, ttyResp), keepHistory = false)
    defer: tty.close()
    tty.expect "\u276f"
    let reg = waitReg(ttyRoot, tty.pid.int)
    check reg.isSome
    let ttyUrl = "http://127.0.0.1:" & $reg.get.port
    let ttyToken = reg.get.token

    # Informational, model and sandbox families. `:status` is not a built-in
    # command in this tree (see the unknown-command test below); `:sandbox
    # show` is the policy status form.
    let cmds = @[
      ":help",
      ":tokens",
      ":version",
      ":model list",
      ":model stub-model",
      ":model stub-alt",
      ":model nosuch",
      ":sandbox show",
      ":sandbox allow ./vault",
      ":sandbox deny ./secret",
      ":sandbox ask ./askdir",
      ":sandbox clear ./vault",
      ":sandbox bogus",
      ":a",
    ]

    var headCursor = 0'i64
    var headAll: seq[RpcEvent]
    var ttyCursor = 0'i64
    var ttyAll: seq[RpcEvent]

    for i, cmd in cmds:
      let resp = postPromptExt(hp.url, hp.token, cmd, "op-cmd-" & $i)
      check resp.code == 200
      let ack = parseAck(resp.body)
      check ack.kind == "accepted"
      check ack.kv.getOrDefault("op") == "op-cmd-" & $i
      check ack.kv.getOrDefault("queue_pos") == "0"
      check waitRows(nil, hp.url, hp.token, headCursor, headAll, i + 1)

      sendLine(tty, cmd)
      check waitRows(tty, ttyUrl, ttyToken, ttyCursor, ttyAll, i + 1)

      let hRows = rowsKv(headAll, "command_output")
      let tRows = rowsKv(ttyAll, "command_output")
      check hRows[i].getOrDefault("command") == cmd
      check tRows[i].getOrDefault("command") == cmd
      check hRows[i].getOrDefault("state") == "final"
      check tRows[i].getOrDefault("state") == "final"
      check hRows[i].getOrDefault("text") == tRows[i].getOrDefault("text")
      check hRows[i].getOrDefault("ok") == tRows[i].getOrDefault("ok")
      check hRows[i].getOrDefault("text").len > 0

    let hFinal = rowsKv(headAll, "command_output")
    let tFinal = rowsKv(ttyAll, "command_output")
    check hFinal.len == cmds.len
    check tFinal.len == cmds.len
    # Sanity anchors on the shared bodies, independent of host.
    for i, cmd in cmds:
      case cmd
      of ":help": check ":tokens" in hFinal[i]["text"]
      of ":tokens": check hFinal[i]["text"] == "no tokens used yet"
      of ":version": check "3code v" in hFinal[i]["text"]
      of ":model list":
        check "stub-model*" in hFinal[i]["text"]
        check "stub-alt" in hFinal[i]["text"]
      of ":model nosuch": check "unknown model" in hFinal[i]["text"]
      of ":sandbox show": check "off" in hFinal[i]["text"]
      of ":sandbox allow ./vault":
        check "allow ./vault" in hFinal[i]["text"]
        check hFinal[i]["ok"] == "1"
      of ":a":
        check "no sandbox ask is waiting" in hFinal[i]["text"]
        check hFinal[i]["ok"] == "0"
      of ":sandbox bogus":
        check "unknown :sandbox verb" in hFinal[i]["text"]
        check hFinal[i]["ok"] == "0"
      else: discard

    # The terminal host really rendered the same bodies (not just mirrored).
    tty.expectInHistory "no tokens used yet"
    tty.expectInHistory "3code v"
    tty.expectInHistory "unknown :sandbox verb"
    tty.drain(100)
    tty.expectAlive()
    # Commands never enter the terminal session's model messages either.
    let tScroll = rpcGetScrollback(ttyUrl, ttyToken)
    check tScroll.ok
    let tScrollText = tScroll.rows.mapIt(it.text).join("\n")
    for cmd in [":help", ":tokens", ":version", ":model list", ":sandbox"]:
      check cmd notin tScrollText

  test "headless commands never enter the model prompt or transcript":
    let root = newFixture("headless_no_prompt")
    defer: removeDir(root)
    let responses = writeResponses(root, @["first reply", "second reply"])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]
    for i, cmd in [":help", ":tokens", ":version", ":model list"]:
      let resp = postPromptExt(hp.url, hp.token, cmd, "op-np-" & $i)
      check resp.code == 200
      check waitRows(nil, hp.url, hp.token, cursor, all, i + 1)

    # No user message, no user row, nothing in scrollback.
    check all.filterIt(it.kind == "user").len == 0
    check all.filterIt(it.kind == "delta").len == 0
    check rowsKv(all, "user").len == 0
    let scrollBefore = rpcGetScrollback(hp.url, hp.token)
    check scrollBefore.ok and scrollBefore.rows.len == 0

    # A real prompt runs one turn; its user text is only the prompt.
    let prompt = "first real prompt"
    let pr = postPromptExt(hp.url, hp.token, prompt, "op-real-1")
    check pr.code == 200
    var ok = false
    let deadline = epochTime() + 20.0
    while epochTime() < deadline:
      discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 400)
      if "first reply" in all.filterIt(it.kind == "delta").mapIt(it.text).join("") and
          all.filterIt(it.kind == "end").len >= 1 and
          waitHeadlessIdle(hp.url, hp.token):
        ok = true
        break
      sleep 20
    check ok
    let userEvents = all.filterIt(it.kind == "user").mapIt(it.text)
    check userEvents == @[prompt]
    let userRows = rowsKv(all, "user").mapIt(it.getOrDefault("text"))
    check userRows == @[prompt]

    let scrollAfter = rpcGetScrollback(hp.url, hp.token)
    check scrollAfter.ok
    check scrollAfter.rows.len == 2
    check scrollAfter.rows[0].role == "user"
    check scrollAfter.rows[0].text == prompt
    check scrollAfter.rows[1].role == "assistant"
    check scrollAfter.rows[1].text == "first reply"
    let joined = scrollAfter.rows.mapIt(it.text).join("\n")
    for cmd in [":help", ":tokens", ":version", ":model list"]:
      check cmd notin joined

    # The transcript file holds only the real prompt and its reply.
    var logPath = ""
    for kind, path in walkDir(root / "xdg" / "3code" / "sessions"):
      if kind == pcFile and path.endsWith(".3log"): logPath = path
    check logPath.len > 0
    let logText = readFile(logPath)
    check prompt in logText
    check "first reply" in logText
    for cmd in [":help", ":tokens", ":version", ":model list"]:
      check cmd notin logText

    # A sandbox rule command: the typed colon command never enters the
    # transcript; the dispatcher's model-facing policy note (same as the
    # terminal) is the only message it adds.
    let sr = postPromptExt(hp.url, hp.token, ":sandbox allow ./vault", "op-real-2")
    check sr.code == 200
    check waitRows(nil, hp.url, hp.token, cursor, all, 5)
    let scrollRule = rpcGetScrollback(hp.url, hp.token)
    check scrollRule.ok
    let ruleText = scrollRule.rows.mapIt(it.text).join("\n")
    check ":sandbox" notin ruleText
    check "sandbox allow ./vault" in ruleText
    check ":sandbox" notin readFile(logPath)

  test "headless command acknowledgements, dedup and explicit limitations":
    let root = newFixture("headless_acks")
    defer: removeDir(root)
    let responses = writeResponses(root, @["unused"])
    var hp = startHeadless(root, stub, responses)
    defer: stopHeadless(hp)

    var cursor = 0'i64
    var all: seq[RpcEvent]

    # v2 acceptance carries the submission envelope and input_accepted kind.
    let first = postPromptExt(hp.url, hp.token, ":version", "op-ver")
    check first.code == 200
    let a1 = parseAck(first.body)
    check a1.kind == "accepted"
    check a1.kv.getOrDefault("queue_pos") == "0"
    check a1.kv.getOrDefault("seq").len > 0
    check waitRows(nil, hp.url, hp.token, cursor, all, 1)
    let accepted = all.filterIt(it.kind == "input_accepted")
    check accepted.len == 1
    let accKv = parseKvCells(accepted[0].text.split('\t'))
    check accKv.getOrDefault("op") == "op-ver"
    check accKv.getOrDefault("kind") == "command"
    check a1.kv.getOrDefault("seq") == $accepted[0].seqNum
    check rowsKv(all, "command_output").len == 1

    # A retried op is a duplicate: no second execution, no second row.
    let dup = postPromptExt(hp.url, hp.token, ":version", "op-ver")
    check dup.code == 200
    check parseAck(dup.body).kind == "duplicate"
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 300)
    check rowsKv(all, "command_output").len == 1

    # Legacy v1 stays an ack-only `started` with the output on the feed.
    let v1 = rpcPostPrompt(hp.url, hp.token, ":tokens")
    check v1.code == 200 and v1.body.strip == "started"
    check waitRows(nil, hp.url, hp.token, cursor, all, 2)
    let v1Rows = rowsKv(all, "command_output")
    check v1Rows[1].getOrDefault("command") == ":tokens"
    check v1Rows[1].getOrDefault("text") == "no tokens used yet"
    check all.filterIt(it.kind == "user").len == 0

    # `:status` is not a built-in command in this tree: rejected as unknown
    # and never forwarded to the model.
    let unk = postPromptExt(hp.url, hp.token, ":status", "op-status")
    check unk.code == 400
    let ua = parseAck(unk.body)
    check ua.kind == "error" and ua.code == "invalid_input"
    check ua.kv.getOrDefault("reason") == "unknown_command"
    check ua.kv.getOrDefault("command") == ":status"
    let unkV1 = rpcPostPrompt(hp.url, hp.token, ":status")
    check unkV1.code == 400
    check unkV1.body.startsWith("error: unknown command: :status")

    # Quit stays an explicit terminal-only error; the provider modal
    # commands are structured interactions (covered by test_interactions).
    for cmd in [":quit"]:
      let r = postPromptExt(hp.url, hp.token, cmd, "op-" & cmd[1 .. ^1].replace(" ", "-"))
      check r.code == 501
      let a = parseAck(r.body)
      check a.kind == "error" and a.code == "not_supported"
      check a.kv.getOrDefault("reason") == "terminal_only"

    # Commands whose dispatch needs an external editor stay explicit
    # terminal-only errors; the goal/cyber arms, `:clear <text>`, `:btw`,
    # `:summarize`, bare `:retry` and `:resume <id>` run on the RPC worker
    # thread now (tests/tty/test_mode_commands.nim), and a typed `:detach`
    # still needs the controller (its wire equivalent is POST /handoff).
    for cmd in [":cmd 1 edit", ":sandbox edit", ":goal edit", ":cyber edit"]:
      let r = postPromptExt(hp.url, hp.token, cmd,
        "op-ctrl-" & cmd[1 .. ^1].replace(" ", "-"))
      check r.code == 501
      let a = parseAck(r.body)
      check a.kind == "error" and a.code == "not_supported"
      check a.kv.getOrDefault("reason") == "terminal_only"
    let det = postPromptExt(hp.url, hp.token, ":detach", "op-ctrl-detach")
    check det.code == 501
    let da = parseAck(det.body)
    check da.kind == "error" and da.code == "not_supported"
    check da.kv.getOrDefault("reason") == "controller_required"

    # None of the rejected or duplicate submissions advanced the transcript.
    discard pollInto(hp.url, hp.token, cursor, all, timeoutMs = 300)
    check all.filterIt(it.kind == "user").len == 0
    check rowsKv(all, "command_output").len == 2
    let scroll = rpcGetScrollback(hp.url, hp.token)
    check scroll.ok and scroll.rows.len == 0
