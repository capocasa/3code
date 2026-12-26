discard """
  action: run
  disabled: "win"
"""
## Focused coverage for task 4:
##   - additive `GET /capabilities` (orchestrator + session scope)
##   - `/sessions?ext=2` appended columns 9-17 with v1 columns untouched
##   - first actual user prompt: Unicode, multiline, empty, very long,
##     injected `<session_context>` / `<project_notes>` preamble excluded
##   - two sessions in the same directory (distinct incarnations)
##   - session disappearance
##   - `POST /sessions/new` with no `dir` uses the orchestrator default cwd
##   - peer aggregation forwards the extended columns
##
## NOTE: this file was lost to an accidental `rm tests/core/test_*` during task
## 7 and reconstructed from the generated C of its last verified run (every
## `check` expression is preserved verbatim); it passes again as of the
## reconstruction.
import std/[json, options, os, osproc, streams, strscans, strtabs, strutils,
            tables, unicode, unittest, uri]
import stub_helpers
import threecode/[peers, rpcclient]

proc localOrchInfo(root: string): tuple[endpoint, token: string] =
  let lf = root / "xdg" / "3code" / "orchestrator" / "local"
  let cells = readFile(lf).strip(chars = {'\r', '\n'}).split('\t')
  (unescTsv(cells[0]), unescTsv(cells[1]))

type
  OrchProc = ref object
    p: Process
    root: string
    url: string
    token: string
    env: StringTableRef

proc makeNodeFixture(base, name, responses: string): tuple[root: string, env: StringTableRef] =
  let root = base / name
  createDir(root); createDir(root / "run")
  createDir(root / "tmp"); createDir(root / "proj")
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
  let env = newStringTable()
  env["XDG_DATA_HOME"] = root / "xdg"
  env["XDG_CONFIG_HOME"] = root / "xdg"
  env["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  env["TMPDIR"] = root / "tmp"
  env["HOME"] = root
  env["PATH"] = getEnv("PATH")
  if responses.len > 0:
    mergeChildConf(childConfigFile(env), test = [("stub_responses", responses)])
  (root, env)

proc startOrch(bin, root, name: string; env: StringTableRef): OrchProc =
  new(result)
  result.root = root
  result.env = env
  result.p = startProcess(bin, workingDir = root / "proj",
                          args = ["o", "start", "--bind", "127.0.0.1:0", "--name", name],
                          env = env, options = {})
  let line = result.p.outputStream.readLine()
  var port = 0
  check line.scanf("3code orchestrator listening on http://127.0.0.1:$i", port)
  result.url = "http://127.0.0.1:" & $port
  let info = localOrchInfo(root)
  result.token = info.token

proc runCmd(bin, cwd: string; env: StringTableRef;
            args: openArray[string]): tuple[code: int, outp: string] =
  let p = startProcess(bin, workingDir = cwd, args = args, env = env,
                       options = {poStdErrToStdOut})
  let outp = p.outputStream.readAll()
  let code = p.waitForExit(timeout = 15000)
  p.close()
  (code, outp)

proc killOrchOnly(o: OrchProc) =
  if o.p != nil:
    try: o.p.terminate()
    except CatchableError: discard
    try: discard o.p.waitForExit(timeout = 5000)
    except CatchableError: discard
    try: o.p.close()
    except CatchableError: discard
    o.p = nil

proc killAllLocalRpc(root: string) =
  let dir = root / "xdg" / "3code" / "rpc"
  if not dirExists(dir): return
  for f in walkFiles(dir / "*"):
    let parsed = parseRegistryLine(readFile(f), f)
    if parsed.isSome:
      discard rpcPostHandoff("http://127.0.0.1:" & $parsed.get.port,
                             parsed.get.token, force = true)
  sleep 250

# ---------- TSV helpers ----------

proc kvTable(body: string): Table[string, string] =
  result = initTable[string, string]()
  for line in body.splitLines():
    if line.len == 0: continue
    let tab = line.find('\t')
    if tab <= 0: continue
    result[line[0 ..< tab]] = line[tab + 1 .. ^1]

proc sessionRows(endpoint, token, query: string): seq[seq[string]] =
  let r = rpcRequest(endpoint, token, "GET", "/sessions" & query,
                     timeoutMs = 20000)
  if not r.ok or r.code != 200: return
  for line in r.body.splitLines():
    if line.len == 0: continue
    result.add line.split('\t')

proc findRow(rows: seq[seq[string]]; sid: string): seq[string] =
  for r in rows:
    if r.len >= 2 and unescTsv(r[1]) == sid: return r
  @[]

proc waitUntil(pred: proc(): bool {.closure.}; timeoutMs = 20000): bool =
  var waited = 0
  while waited < timeoutMs:
    if pred(): return true
    sleep 50
    inc waited, 50
  false

proc createSession(endpoint, token, dir: string): string =
  let path =
    if dir.len > 0: "/sessions/new?dir=" & encodeUrl(dir, usePlus = false)
    else: "/sessions/new"
  let r = rpcRequest(endpoint, token, "POST", path, timeoutMs = 15000)
  check r.ok and r.code == 200
  r.body.strip

proc promptSession(endpoint, token, sid, prompt: string) =
  let r = rpcRequest(endpoint, token, "POST",
                     "/sessions/" & encodeUrl(sid, usePlus = false) & "/prompt",
                     body = prompt)
  check r.ok and r.code == 200

proc handoffSession(endpoint, token, sid: string) =
  let r = rpcRequest(endpoint, token, "POST",
    "/sessions/" & encodeUrl(sid, usePlus = false) & "/handoff?force=1")
  check r.ok and r.code == 200

proc stopSession(endpoint, token, sid: string) =
  let r = rpcRequest(endpoint, token, "POST",
    "/sessions/" & encodeUrl(sid, usePlus = false) & "/stop")
  check r.ok and r.code == 200

proc waitRowReady(endpoint, token, sid: string): seq[string] =
  ## Poll `/sessions?ext=2` until the session's row is 17 columns, idle, and
  ## has recorded at least one event (the stub turn finished).
  var found: seq[string]
  let ok = waitUntil(proc(): bool =
    let row = findRow(sessionRows(endpoint, token, "?ext=2"), sid)
    if row.len == 18 and row[5] == "idle" and row[13] != "0":
      found = row
      return true
    false)
  check ok
  found

proc transcriptsContaining(root, needle: string): seq[string] =
  let dir = root / "xdg" / "3code" / "sessions"
  if not dirExists(dir): return
  for f in walkFiles(dir / "*"):
    try:
      let body = readFile(f)
      if needle in body: result.add body
    except CatchableError: discard

proc isHex32(s: string): bool =
  s.len == 32 and s.allCharsInSet({'0'..'9', 'a'..'f'})

suite "orchestrator capability discovery and extended session rows":
  let stub = ensureStubBinary()

  test "capabilities, extended rows, prompt shapes, no-arg creation, disappearance":
    let base = getTempDir() / ("orch_rows_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "home")
      removeDir(base)

    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "home", resp)
    var o = startOrch(stub, root, "home", env)
    defer: killOrchOnly(o)
    let endpoint = o.url
    let token = o.token

    # --- orchestrator + session capability documents
    let capsR = rpcRequest(endpoint, token, "GET", "/capabilities")
    check capsR.ok and capsR.code == 200
    let caps = kvTable(capsR.body)
    check caps["contract"] == "2"
    check caps["min_contract"] == "1"
    check caps["scope"] == "orchestrator"
    check caps["orch_version"] == "1"
    check isHex32(caps["incarnation"])
    check "capabilities" in caps["caps"].split(',')
    check "sessions_ext" in caps["caps"].split(',')
    check "proxy_events_timeout_ms=29000" in caps["limits"]
    check "orch_event_keep=200" in caps["limits"]
    check "mode" notin caps
    check "ask_remote" notin caps

    # --- `POST /sessions/new` with no `dir` uses the orchestrator's cwd
    let sidDefault = createSession(endpoint, token, "")
    check sidDefault.len > 0

    let scapsR = rpcRequest(endpoint, token, "GET",
      "/sessions/" & encodeUrl(sidDefault, usePlus = false) & "/capabilities")
    check scapsR.ok and scapsR.code == 200
    let scaps = kvTable(scapsR.body)
    check scaps["contract"] == "2"
    check scaps["scope"] == "session"
    check scaps["mode"] == "headless"
    check scaps["ask_remote"] == "0"
    check scaps["orch_version"] == "1"
    check isHex32(scaps["incarnation"])
    check "capabilities" in scaps["caps"].split(',')
    check "event_keep=2000" in scaps["limits"]

    # --- v1 row unchanged; v2 appends columns 9-17
    let rowV1 = findRow(sessionRows(endpoint, token, ""), sidDefault)
    check rowV1.len == 9
    check unescTsv(rowV1[3]) == root / "proj"
    check unescTsv(rowV1[8]) == "/sessions/" & encodeUrl(sidDefault, usePlus = false)

    let rowDefault = findRow(sessionRows(endpoint, token, "?ext=2"), sidDefault)
    check rowDefault.len == 18
    for i in 0 ..< 9:
      check rowDefault[i] == rowV1[i]
    check isHex32(rowDefault[9])
    check rowDefault[10] == "2"
    check rowDefault[11] == ""
    check rowDefault[12] == "0"
    check rowDefault[13] == "0"
    check rowDefault[14] == "0"
    check rowDefault[15] == ""
    check rowDefault[16] == "0"
    check rowDefault[17] == "1"
    check rowDefault[9] == unescTsv(scaps["incarnation"])

    # --- ext handling: >2 rejected, junk/1 stay v1, v1 peer query untouched
    let badExt = rpcRequest(endpoint, token, "GET", "/sessions?ext=3")
    check badExt.ok and badExt.code == 400
    check badExt.body.startsWith("error\tnot_supported\t")
    let junkExt = sessionRows(endpoint, token, "?ext=abc")
    check findRow(junkExt, sidDefault).len == 9
    let ext1 = sessionRows(endpoint, token, "?ext=1")
    check findRow(ext1, sidDefault).len == 9

    # --- Unicode first prompt, injected context excluded
    let uniPrompt = "héllo → 世界 🚀"
    createDir(root / "uni")
    let sidUni = createSession(endpoint, token, root / "uni")
    promptSession(endpoint, token, sidUni, uniPrompt)
    let rowUni = waitRowReady(endpoint, token, sidUni)
    check rowUni.len == 18
    check unescTsv(rowUni[11]) == uniPrompt
    check rowUni[12] == "0"
    check rowUni[13] != "0"
    check rowUni[14] != "0"
    check rowUni[15] == ""
    check rowUni[16] == "0"

    let uniTranscripts = transcriptsContaining(root, uniPrompt)
    check uniTranscripts.len >= 1
    var contextRecordSeen = false
    for body in uniTranscripts:
      if "\ncontext\n" in body: contextRecordSeen = true
    check contextRecordSeen
    check "cwd:" notin unescTsv(rowUni[11])
    check "<session_context>" notin unescTsv(rowUni[11])
    check "project_notes" notin unescTsv(rowUni[11])

    # --- multiline / tab / CR prompt round-trips through one escaped cell
    let multiPrompt = "line one\nline two\twith tab\r\nend"
    createDir(root / "multi")
    let sidMulti = createSession(endpoint, token, root / "multi")
    promptSession(endpoint, token, sidMulti, multiPrompt)
    let rowMulti = waitRowReady(endpoint, token, sidMulti)
    check rowMulti.len == 18
    check "\\n" in rowMulti[11]
    check "\\t" in rowMulti[11]
    check "\\r" in rowMulti[11]
    check unescTsv(rowMulti[11]) == multiPrompt
    check rowMulti[12] == "0"

    # --- very long prompt is cut at a codepoint boundary and flagged
    let longPrompt = "long" & "a".repeat(507) & "αβ" & "a".repeat(1000) & "TAIL"
    check longPrompt.len > 1500
    createDir(root / "long")
    let sidLong = createSession(endpoint, token, root / "long")
    promptSession(endpoint, token, sidLong, longPrompt)
    let rowLong = waitRowReady(endpoint, token, sidLong)
    check rowLong.len == 18
    check rowLong[12] == "1"
    let gotLong = unescTsv(rowLong[11])
    check gotLong.len <= 512
    check gotLong.len > 400
    check validateUtf8(gotLong) == -1
    check longPrompt.startsWith(gotLong)

    # --- two sessions in the same directory get distinct incarnations
    createDir(root / "same")
    let sidSame1 = createSession(endpoint, token, root / "same")
    promptSession(endpoint, token, sidSame1, "first session prompt")
    let rowSame1 = waitRowReady(endpoint, token, sidSame1)
    check rowSame1.len == 18
    check unescTsv(rowSame1[3]) == root / "same"
    check unescTsv(rowSame1[11]) == "first session prompt"
    check isHex32(rowSame1[9])

    stopSession(endpoint, token, sidSame1)
    var same1Gone = false
    check waitUntil(proc(): bool =
      if findRow(sessionRows(endpoint, token, ""), sidSame1).len == 0:
        same1Gone = true
      same1Gone)

    let sidSame2 = createSession(endpoint, token, root / "same")
    check sidSame2 != sidSame1
    promptSession(endpoint, token, sidSame2, "second session prompt")
    let rowSame2 = waitRowReady(endpoint, token, sidSame2)
    check rowSame2.len == 18
    check unescTsv(rowSame2[3]) == root / "same"
    check unescTsv(rowSame2[11]) == "second session prompt"
    check isHex32(rowSame2[9])
    check rowSame2[9] != rowSame1[9]
    check unescTsv(rowSame2[8]) != unescTsv(rowSame1[8])

    # --- session disappearance: a stopped session leaves the list and stays
    #     gone (its autoResume is cleared), while the rest keep their columns
    stopSession(endpoint, token, sidUni)
    var gone = false
    check waitUntil(proc(): bool =
      if findRow(sessionRows(endpoint, token, ""), sidUni).len == 0:
        gone = true
      gone)
    check findRow(sessionRows(endpoint, token, ""), sidUni).len == 0
    let after = sessionRows(endpoint, token, "?ext=2")
    let rowSame2After = findRow(after, sidSame2)
    check rowSame2After.len == 18
    check unescTsv(rowSame2After[11]) == "second session prompt"
    check rowSame2After[9] == rowSame2[9]
    check findRow(after, sidDefault).len == 18
    check findRow(after, sidLong).len == 18

  test "two sessions in one directory and peer aggregation of extended columns":
    let base = getTempDir() / ("orch_rows_peer_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "local")
      killAllLocalRpc(base / "cloud")
      removeDir(base)

    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}},
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (rootA, envA) = makeNodeFixture(base, "local", resp)
    let (rootB, envB) = makeNodeFixture(base, "cloud", resp)
    var a = startOrch(stub, rootA, "local", envA)
    defer: killOrchOnly(a)
    var b = startOrch(stub, rootB, "cloud", envB)
    defer: killOrchOnly(b)

    # Introduce the two nodes through the pairing URI.
    let pairA = runCmd(stub, rootA / "proj", envA, ["o", "pair", "--no-qr"])
    check pairA.code == 0
    let uriA = pairA.outp.strip.splitLines()[^1].strip
    check uriA.startsWith("3code://pair?")
    let joinB = runCmd(stub, rootB / "proj", envB, ["o", "join", uriA])
    check joinB.code == 0

    # One live session per machine in the *same* directory path: separate
    # TMPDIRs keep the directory lock independent.
    let sharedDir = rootA / "shared"
    createDir(sharedDir)

    let sidA = createSession(a.url, a.token, sharedDir)
    promptSession(a.url, a.token, sidA, "local same-dir prompt")
    let rowA = waitRowReady(a.url, a.token, sidA)

    # Session ids are a per-machine timestamp, so the two nodes can hand out
    # the same string in the same second: keep creating on B until the ids
    # differ, otherwise the rows are indistinguishable by id alone.
    var sidB = createSession(b.url, b.token, sharedDir)
    var tries = 0
    while sidB == sidA and tries < 5:
      stopSession(b.url, b.token, sidB)
      discard waitUntil(proc(): bool =
        findRow(sessionRows(b.url, b.token, ""), sidB).len == 0)
      sidB = createSession(b.url, b.token, sharedDir)
      inc tries
    check sidB != sidA
    promptSession(b.url, b.token, sidB, "peer same-dir prompt")
    let rowB = waitRowReady(b.url, b.token, sidB)

    # Node A reports node B's session through the peer path with columns 9-17.
    var rowBPeer: seq[string]
    let ok = waitUntil(proc(): bool =
      let rows = sessionRows(a.url, a.token, "?ext=2&all=1")
      rowBPeer = findRow(rows, sidB)
      if rowBPeer.len != 18 or
          unescTsv(rowBPeer[11]) != "peer same-dir prompt":
        return false
      let freshB = findRow(sessionRows(b.url, b.token, "?ext=2"), sidB)
      freshB.len == 18 and rowBPeer[13] == freshB[13] and
        rowBPeer[14] == freshB[14],
      timeoutMs = 30000)
    check ok
    let rowALocal = findRow(sessionRows(a.url, a.token, "?ext=2&all=1"), sidA)
    check rowALocal.len == 18
    check unescTsv(rowALocal[3]) == sharedDir
    check unescTsv(rowBPeer[3]) == sharedDir
    check rowALocal[9] == rowA[9]
    check rowBPeer[9] == rowB[9]
    check rowALocal[9] != rowBPeer[9]
    check rowBPeer[10] == "2"
    check unescTsv(rowALocal[11]) == "local same-dir prompt"
    check unescTsv(rowBPeer[11]) == "peer same-dir prompt"
    let freshB = findRow(sessionRows(b.url, b.token, "?ext=2"), sidB)
    check rowBPeer[9] == freshB[9]
    check rowBPeer[13] == freshB[13]
    check rowBPeer[14] == freshB[14]
    check unescTsv(rowBPeer[8]) ==
      "/peers/cloud/sessions/" & encodeUrl(sidB, usePlus = false)

    # `?all=1` without `ext=2` keeps the 9-column v1 shape for peers.
    var okV1 = false
    var peerRowV1: seq[string]
    check waitUntil(proc(): bool =
      peerRowV1 = findRow(sessionRows(a.url, a.token, "?all=1"), sidB)
      if peerRowV1.len == 9: okV1 = true
      okV1)
    check okV1
    check peerRowV1.len == 9
    check unescTsv(peerRowV1[3]) == sharedDir
