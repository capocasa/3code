discard """
  action: run
  disabled: "win"
"""
## `3code --rpc` speaks the hardened plain-text REST surface over loopback.
## Tests end to end against the stub provider:
##   - per-instance 0600 bearer token auth, 401 on missing/bad token,
##     403 on Origin header or non-loopback Host
##   - identity (legacy 7 cols + extended state/mode/clients), prompt turns,
##     failed session replacement recovery
##   - client registration & unregistration
##   - `--resume=<id> --continue` and `POST /handoff`
import std/[httpclient, httpcore, json, options, os, osproc, streams, strscans,
            strtabs, strutils, unittest]
import stub_helpers
import threecode/[session, rpcclient]

type
  RpcProc = ref object
    p: Process
    port: int
    token: string

proc newFixture(name: string): string =
  result = getTempDir() / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "data"); createDir(result / "run")
  createDir(result / "tmp"); createDir(result / "proj")

proc writeConfiguredProvider(root: string) =
  createDir(root / "xdg" / "3code")
  writeFile(root / "xdg" / "3code" / "config", """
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

proc readRegToken(root: string; pid: int): string =
  let regPath = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 50:
    if fileExists(regPath):
      let parsed = parseRegistryLine(readFile(regPath), regPath)
      if parsed.isSome and parsed.get.token.len > 0:
        return parsed.get.token
    sleep 20
  ""

proc spawnRpc(bin, root, workDir, responses: string;
              extraArgs: seq[string] = @[]): RpcProc =
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  new(result)
  var args = @["--rpc=0"]
  args.add extraArgs
  result.p = startProcess(bin, workingDir = workDir, args = args,
                          env = env, options = {})
  let line = result.p.outputStream.readLine()
  if not line.scanf("3code rpc listening on 127.0.0.1:$i", result.port):
    result.port = 0
  result.token = readRegToken(root, result.p.processID)

proc stopRpc(s: RpcProc) =
  if s.p != nil:
    try: s.p.terminate()
    except CatchableError: discard
    try: discard s.p.waitForExit(timeout = 10000)
    except CatchableError: discard
    try: s.p.close()
    except CatchableError: discard

proc req(port: int; token, meth, path: string;
         body = ""; extraHdrs: seq[(string, string)] = @[]): tuple[code: int, body: string] =
  let client = newHttpClient(timeout = 30000)
  try:
    var hdrs = newHttpHeaders({"Content-Type": "text/plain; charset=utf-8"})
    if token.len > 0:
      hdrs["Authorization"] = "Bearer " & token
    for (k, v) in extraHdrs:
      hdrs[k] = v
    let r = client.request("http://127.0.0.1:" & $port & path,
                           httpMethod = meth, body = body, headers = hdrs)
    result.code = r.code.int
    result.body = r.body
  finally:
    client.close()

proc idRow(s: RpcProc): seq[string] =
  let r = req(s.port, s.token, $HttpGet, "/id")
  check r.code == 200
  result = r.body.splitLines()[0].split('\t')

proc waitEvent(s: RpcProc; kind: string;
               timeoutMs = 20000): tuple[seqNum: int64, text: string] =
  result = (0, "")
  var after: int64 = 0
  var waited = 0
  while waited < timeoutMs:
    let rows = req(s.port, s.token, $HttpGet, "/events?after=" & $after).body
    for line in rows.strip.splitLines:
      if line.len == 0: continue
      let cells = line.split('\t')
      if cells.len >= 3:
        after = cells[0].parseBiggestInt
        if cells[1] == kind:
          return (after, unescTsv(cells[2]))
    sleep 50
    inc waited, 50
  check false

suite "rpc frontend":
  let stub = ensureStubBinary()

  test "security: requires bearer token and rejects Origin / bad Host":
    let root = newFixture("rpc_sec")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = root / "run" / "plain.json"
    writeFile(responses, "[]")
    let s = spawnRpc(stub, root, root / "proj", responses)
    defer: stopRpc(s)
    check s.port > 0
    check s.token.len == 64

    # Missing token -> 401
    check req(s.port, "", $HttpGet, "/id").code == 401
    # Wrong token -> 401
    check req(s.port, "0".repeat(64), $HttpGet, "/id").code == 401
    # Origin header -> 403 even with valid token
    check req(s.port, s.token, $HttpGet, "/id",
              extraHdrs = @[("Origin", "https://evil.example")]).code == 403
    # Non-loopback Host -> 403 even with valid token
    check req(s.port, s.token, $HttpGet, "/id",
              extraHdrs = @[("Host", "evil.example:1234")]).code == 403
    # Valid token -> 200
    check req(s.port, s.token, $HttpGet, "/id").code == 200

  test "open, prompt, end_turn, identity, and client registration":
    let root = newFixture("rpc_plain")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = root / "run" / "plain.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "Hello from the stub agent.",
       "contentChunks": ["Hello ", "from the stub agent."],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}]))
    let s = spawnRpc(stub, root, root / "proj", responses)
    defer: stopRpc(s)
    check s.port > 0

    let row = idRow(s)
    check row.len >= 10
    check row[3] == "0"
    check row[5].len > 0
    check row[6].len == 0
    check row[7] == "idle"
    check row[8] == "headless"
    check row[9] == "0"

    let reg = req(s.port, s.token, $HttpPost, "/clients/register", body = "local-tty")
    check reg.code == 200
    let cid = reg.body.strip
    check cid.startsWith("c")
    check idRow(s)[9] == "1"

    let del = req(s.port, s.token, $HttpDelete, "/clients/" & cid)
    check del.code == 200
    check idRow(s)[9] == "0"

    let dir = root / "proj"
    let newResp = req(s.port, s.token, $HttpPost, "/session/new?dir=" & dir)
    check newResp.code == 200
    let sid = newResp.body.strip
    check sid.len > 0
    check idRow(s)[5] == sid

    check req(s.port, s.token, $HttpPost, "/prompt", body = "say hello").body.strip ==
      "started"
    check waitEvent(s, "user").text == "say hello"
    check waitEvent(s, "delta").text.len > 0
    check waitEvent(s, "end").text == "end_turn"
    check idRow(s)[3] == "0"
    let scroll = req(s.port, s.token, $HttpGet, "/scrollback")
    check scroll.code == 200
    check "say hello" in scroll.body

  test "handoff exits cleanly and --resume --continue picks back up":
    let root = newFixture("rpc_resume")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = root / "run" / "resume.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "First reply.",
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Continued reply.",
       "usage": {"promptTokens": 12, "completionTokens": 6,
                 "totalTokens": 18, "cachedTokens": 0}}]))
    let s1 = spawnRpc(stub, root, root / "proj", responses)
    check s1.port > 0
    let sid = idRow(s1)[5]
    check req(s1.port, s1.token, $HttpPost, "/prompt", body = "step one").body.strip == "started"
    check waitEvent(s1, "end").text == "end_turn"

    # Graceful handoff releases lock and exits cleanly.
    check req(s1.port, s1.token, $HttpPost, "/handoff").code == 200
    check s1.p.waitForExit(timeout = 10000) == 0
    s1.p.close()
    s1.p = nil

    # Resume the same session with --continue.
    let s2 = spawnRpc(stub, root, root / "proj", responses,
                      extraArgs = @["--resume=" & sid, "--continue"])
    defer: stopRpc(s2)
    check s2.port > 0
    check idRow(s2)[5] == sid
    check waitEvent(s2, "end").text == "end_turn"
    let scroll = req(s2.port, s2.token, $HttpGet, "/scrollback")
    check scroll.code == 200
    check "step one" in scroll.body
    check "First reply." in scroll.body

  test "failed replacement leaves a sessionless, truthful frontend":
    let root = newFixture("rpc_switchfail")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = root / "run" / "plain.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "first reply",
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "second reply",
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}]))
    putEnv("TMPDIR", root / "tmp")
    let lockedDir = root / "switchfail"
    createDir(lockedDir)
    acquireDirLock(lockedDir)

    let s = spawnRpc(stub, root, root / "proj", responses)
    defer: stopRpc(s)
    check s.port > 0
    let oldSid = idRow(s)[5]
    check oldSid.len > 0
    let oldCwd = idRow(s)[1]
    check oldCwd == expandFilename(root / "proj")

    let failResp = req(s.port, s.token, $HttpPost, "/session/new?dir=" & lockedDir)
    check failResp.code == 500
    check failResp.body.startsWith("error:")

    let row = idRow(s)
    check row[5].len == 0
    check row[6].len > 0
    check row[3] == "0"
    check row[1] == lockedDir
    check row[7] == "error"

    var regRow = ""
    for f in walkFiles(root / "xdg" / "3code" / "rpc" / "*"):
      regRow = readFile(f)
    check regRow.len > 0
    check regRow.split('\t')[2] == lockedDir

    let promptResp = req(s.port, s.token, $HttpPost, "/prompt", body = "again")
    check promptResp.code == 500
    check promptResp.body.startsWith("error:")
    let scroll = req(s.port, s.token, $HttpGet, "/scrollback")
    check scroll.code == 200
    check scroll.body.strip.len == 0

    check probeDirLockHeld(oldCwd) == ""
    releaseDirLock(lockedDir)

    let proj2 = root / "proj2"
    createDir(proj2)
    let ok = req(s.port, s.token, $HttpPost, "/session/new?dir=" & proj2)
    check ok.code == 200
    let newSid = ok.body.strip
    check newSid.len > 0 and newSid != oldSid
    check idRow(s)[5] == newSid
    check idRow(s)[6].len == 0
    check req(s.port, s.token, $HttpPost, "/prompt", body = "go").body.strip == "started"
    check waitEvent(s, "end").text == "end_turn"
    let scroll2 = req(s.port, s.token, $HttpGet, "/scrollback")
    check scroll2.code == 200
    check "go" in scroll2.body

  test "idle POST /handoff delivers handoff event to polling viewer before exiting":
    let root = newFixture("rpc_handoff_ev")
    defer: removeDir(root)
    writeConfiguredProvider(root)
    let responses = root / "run" / "plain.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let s = spawnRpc(stub, root, root / "proj", responses)
    defer: stopRpc(s)
    check s.port > 0
    let sid = idRow(s)[5]
    check sid.len > 0

    let h = req(s.port, s.token, $HttpPost, "/handoff")
    check h.code == 200
    let ev = req(s.port, s.token, $HttpGet, "/events?after=0")
    check ev.code == 200
    check ("\thandoff\t" & sid) in ev.body
    check s.p.waitForExit(timeout = 5000) == 0
