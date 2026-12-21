discard """
  action: run
  disabled: "win"
"""
## End-to-end orchestrator tests:
##   - `3code o start`, `status`, `new`, `ls`, `stop`
##   - Disposable orchestrator: stopping orchestrator leaves running agent alive
##   - Reboot recovery: restarting orchestrator respawns missing auto_resume agent
##   - 3-node auto-introduction (A<->B, B<->C -> C learns A & A learns C),
##     cross-fleet `3code a home:<sid>`, and removal tombstone propagation
import std/[json, options, os, osproc, streams, strscans, strtabs, strutils,
            unittest]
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

proc waitAgentsGone(root: string) =
  ## Handoff asks the local agents to exit; the exiting process unlinks
  ## its registry entry, so poll for that instead of a fixed wait. A
  ## straggler still writing into the fixture is what raised "Directory
  ## not empty" from the cleanup `removeDir`.
  let dir = root / "xdg" / "3code" / "rpc"
  for _ in 0 ..< 50:
    if not dirExists(dir): return
    var remaining = 0
    for f in walkFiles(dir / "*"):
      if parseRegistryLine(readFile(f), f).isSome: inc remaining
    if remaining == 0: return
    sleep 100

proc killAllLocalRpc(root: string) =
  let dir = root / "xdg" / "3code" / "rpc"
  if not dirExists(dir): return
  for f in walkFiles(dir / "*"):
    let parsed = parseRegistryLine(readFile(f), f)
    if parsed.isSome:
      discard rpcPostHandoff("http://127.0.0.1:" & $parsed.get.port,
                             parsed.get.token, force = true)
  waitAgentsGone(root)

proc removeFixture(base: string) =
  ## A peer sync or a straggler write can land a file mid-remove and
  ## raise "Directory not empty"; retry until the tree is gone.
  for _ in 0 ..< 40:
    if not dirExists(base): return
    try:
      removeDir(base)
      return
    except OSError:
      sleep 250
  if dirExists(base): removeDir(base)

suite "orchestrator and fleet auto-introduction":
  let stub = ensureStubBinary()

  test "disposable lifecycle and boot auto-resume reconciliation":
    let base = getTempDir() / ("orch_life_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "home")
      removeFixture(base)

    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "Survived orchestrator stop!",
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}},
      {"role": "assistant", "content": "Respawned after boot!",
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}]))
    let (root, env) = makeNodeFixture(base, "home", resp)
    var o1 = startOrch(stub, root, "home", env)
    defer: killOrchOnly(o1)

    let st = runCmd(stub, root / "proj", env, ["o", "stat"])
    check st.code == 0
    check "running" in st.outp

    # Spawn a detached auto_resume session via `3code o new`
    let created = runCmd(stub, root / "proj", env, ["o", "new", root / "proj"])
    check created.code == 0
    let sid = created.outp.strip
    check sid.len > 0

    # Stop orchestrator cleanly (`3code o sto`) — agent MUST survive!
    let stopR = runCmd(stub, root / "proj", env, ["o", "sto"])
    check stopR.code == 0
    check o1.p.waitForExit(timeout = 5000) == 0
    o1.p.close(); o1.p = nil

    # Verify session is still directly attachable via `3code a -l`!
    let lsAfter = runCmd(stub, root / "proj", env, ["a", "-l"])
    check lsAfter.code == 0
    check sid in lsAfter.outp

    # Simulate machine reboot: stop the headless session cleanly, then start orchestrator again
    killAllLocalRpc(root)
    sleep 200
    let lsDead = runCmd(stub, root / "proj", env, ["a", "-l"])
    check sid notin lsDead.outp

    var o2 = startOrch(stub, root, "home", env)
    defer: killOrchOnly(o2)
    # Wait up to 4s for startup reconciler to respawn `<sid>`
    var found = false
    for _ in 0 ..< 40:
      let lsRec = runCmd(stub, root / "proj", env, ["a", "-l"])
      if sid in lsRec.outp:
        found = true
        break
      sleep 100
    check found

  test "3-node auto-introduction, cross-fleet attach, and removal propagation":
    let base = getTempDir() / ("orch_fleet_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "home")
      killAllLocalRpc(base / "cloud")
      killAllLocalRpc(base / "laptop")
      removeFixture(base)

    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "Hello from home server!",
       "contentChunks": ["Hello from ", "home server!"],
       "usage": {"promptTokens": 10, "completionTokens": 5,
                 "totalTokens": 15, "cachedTokens": 0}}]))
    let (rootA, envA) = makeNodeFixture(base, "home", resp)
    let (rootB, envB) = makeNodeFixture(base, "cloud", resp)
    let (rootC, envC) = makeNodeFixture(base, "laptop", resp)

    let oA = startOrch(stub, rootA, "home", envA)
    let oB = startOrch(stub, rootB, "cloud", envB)
    let oC = startOrch(stub, rootC, "laptop", envC)
    defer:
      killOrchOnly(oA)
      killOrchOnly(oB)
      killOrchOnly(oC)

    # Pair B (cloud) -> A (home)
    let pairA = runCmd(stub, rootA / "proj", envA, ["o", "pair"])
    check pairA.code == 0
    check pairA.outp.strip.startsWith("3code://pair?")
    let joinB = runCmd(stub, rootB / "proj", envB, ["o", "join", pairA.outp.strip])
    check joinB.code == 0

    # Restart B so its running server loads the joined fleet key & peers
    discard runCmd(stub, rootB / "proj", envB, ["o", "stop"])
    discard oB.p.waitForExit(timeout = 5000)
    oB.p.close(); oB.p = nil
    let oB2 = startOrch(stub, rootB, "cloud", envB)
    defer: killOrchOnly(oB2)

    # Pair C (laptop) -> B (cloud) ONLY; C must auto-learn A (home) AND A must auto-learn C!
    let pairB = runCmd(stub, rootB / "proj", envB, ["o", "pair"])
    check pairB.code == 0
    let joinC = runCmd(stub, rootC / "proj", envC, ["o", "join", pairB.outp.strip])
    check joinC.code == 0

    # Restart C so its running orchestrator uses the joined fleet key
    discard runCmd(stub, rootC / "proj", envC, ["o", "stop"])
    discard oC.p.waitForExit(timeout = 5000)
    oC.p.close(); oC.p = nil
    let oC2 = startOrch(stub, rootC, "laptop", envC)
    defer: killOrchOnly(oC2)

    # Verify auto-introduction on both ends!
    let peersC = runCmd(stub, rootC / "proj", envC, ["o", "peers"])
    check peersC.code == 0
    check "home" in peersC.outp
    check "cloud" in peersC.outp

    let peersA = runCmd(stub, rootA / "proj", envA, ["o", "peers"])
    check peersA.code == 0
    check "cloud" in peersA.outp
    check "laptop" in peersA.outp

    # Spawn a session on A (home), list and attach to it from C (laptop)!
    let newHome = runCmd(stub, rootA / "proj", envA, ["o", "new", rootA / "proj"])
    check newHome.code == 0
    let homeSid = newHome.outp.strip
    check homeSid.len > 0

    let listFromC = runCmd(stub, rootC / "proj", envC, ["a", "-l"])
    check listFromC.code == 0
    check ("home:" & homeSid) in listFromC.outp

    let att = startProcess(stub, workingDir = rootC / "proj",
                           args = ["a", "home:" & homeSid[0 ..< min(8, homeSid.len)]],
                           env = envC, options = {poStdErrToStdOut})
    att.inputStream.writeLine("ping home from laptop")
    att.inputStream.flush()
    sleep 900
    att.inputStream.writeLine(":q")
    att.inputStream.flush()
    let attOut = att.outputStream.readAll()
    check att.waitForExit(timeout = 10000) == 0
    att.close()
    check "Hello from home server!" in attOut

    # Remove `cloud` on A -> verify tombstone propagates to C!
    let rmR = runCmd(stub, rootA / "proj", envA, ["o", "peers", "rm", "cloud"])
    check rmR.code == 0
    sleep 250
    let peersCAfter = runCmd(stub, rootC / "proj", envC, ["o", "peers"])
    check peersCAfter.code == 0
    check "cloud" notin peersCAfter.outp
    check "home" in peersCAfter.outp
    # Removed peer's device token must now be revoked on both home and work!
    let cloudFleet = loadFleet(rootB / "xdg" / "3code" / "orchestrator")
    check cloudFleet.isSome
    let revokedCloudTok = deriveDeviceToken(cloudFleet.get.fleetKey,
      cloudFleet.get.fleetId, cloudFleet.get.machineId)
    let (aEp, _) = localOrchInfo(rootA)
    let (cEp, _) = localOrchInfo(rootC)
    let rA = rpcRequest(aEp, revokedCloudTok, "GET", "/sessions")
    check rA.ok and rA.code == 401
    let rC = rpcRequest(cEp, revokedCloudTok, "GET", "/sessions")
    check rC.ok and rC.code == 401

  test "hot-reload join, peers_changed events, fleet guard, and pair QR":
    let base = getTempDir() / ("orch_hot_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base)
    defer:
      killAllLocalRpc(base / "hotA")
      killAllLocalRpc(base / "hotB")
      removeFixture(base)
    let resp = base / "resp.json"
    writeFile(resp, $(%*[
      {"role": "assistant", "content": "ok",
       "usage": {"promptTokens": 1, "completionTokens": 1,
                 "totalTokens": 2, "cachedTokens": 0}}]))
    let (rootA, envA) = makeNodeFixture(base, "hotA", resp)
    let (rootB, envB) = makeNodeFixture(base, "hotB", resp)
    let oA = startOrch(stub, rootA, "home", envA)
    defer: killOrchOnly(oA)
    let oB = startOrch(stub, rootB, "cloud", envB)
    defer: killOrchOnly(oB)

    let pairA = runCmd(stub, rootA / "proj", envA, ["o", "pair", "--no-qr"])
    check pairA.code == 0
    let uriA = pairA.outp.strip
    check uriA.startsWith("3code://pair?")
    check "##" notin pairA.outp
    let pairQr = runCmd(stub, rootA / "proj", envA, ["o", "pair", "--qr"])
    check pairQr.code == 0
    check pairQr.outp.strip.splitLines()[0].startsWith("3code://pair?")
    check "##" in pairQr.outp

    # Joining while B is already running hot-reloads fleet key and peers.
    let joinB = runCmd(stub, rootB / "proj", envB, ["o", "join", uriA])
    check joinB.code == 0
    let peersB = runCmd(stub, rootB / "proj", envB, ["o", "peers"])
    check peersB.code == 0
    check "home" in peersB.outp
    let (bEndpoint, bToken) = localOrchInfo(rootB)
    let evB = rpcRequest(bEndpoint, bToken, "GET", "/events?after=0")
    check evB.ok and evB.code == 200
    check "peers_changed" in evB.body

    # Fleet boundary: a foreign device token is rejected, and a payload
    # claiming another fleet_id is refused even with the local admin token.
    let (aEndpoint, aToken) = localOrchInfo(rootA)
    let foreignTok = deriveDeviceToken("foreign-key", "foreign-fleet", "dev1")
    let badAuth = rpcRequest(aEndpoint, foreignTok, "POST", "/peers/sync",
                             body = "fleet_id=foreign-fleet\n")
    check badAuth.ok and badAuth.code == 401
    let badFleet = rpcRequest(aEndpoint, aToken, "POST", "/peers/sync",
                              body = "fleet_id=foreign-fleet\n")
    check badFleet.ok and badFleet.code == 403
