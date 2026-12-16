discard """
  action: run
  disabled: "win"
"""
## End-to-end tests for `3code attach` (`3code a`) without an orchestrator,
## `3code detach` (`3code d`), handoff sidecar persistence, and interactive
## embedded RPC mirroring.
import std/[httpclient, json, options, os, osproc, streams, strscans, strtabs,
            strutils, unittest]
import stub_helpers
import threecode/[rpcclient, detach]

proc newFixture(name: string): string =
  result = getTempDir() / (name & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result); createDir(result / "run")
  createDir(result / "tmp"); createDir(result / "proj")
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

proc makeEnv(root, responses: string): StringTableRef =
  result = newStringTable()
  result["XDG_DATA_HOME"] = root / "xdg"
  result["XDG_CONFIG_HOME"] = root / "xdg"
  result["XDG_CACHE_HOME"] = root / "xdg" / "cache"
  result["TMPDIR"] = root / "tmp"
  result["HOME"] = root
  result["PATH"] = getEnv("PATH")
  if responses.len > 0:
    mergeChildConf(childConfigFile(result), test = [("stub_responses", responses)])

proc waitRegEntry(root: string; pid: int): Option[RpcEntry] =
  let p = root / "xdg" / "3code" / "rpc" / $pid
  for _ in 0 ..< 80:
    if fileExists(p):
      let r = parseRegistryLine(readFile(p), p)
      if r.isSome and r.get.token.len > 0:
        return r
    sleep 25
  none(RpcEntry)

suite "attach and detach without orchestrator":
  let stub = ensureStubBinary()

  test "handoff sidecar roundtrip":
    let root = newFixture("handoff_sidecar")
    defer: removeDir(root)
    let fakePath = root / "run" / "s1.3log"
    saveHandoffSidecar(fakePath, HandoffState(
      continueTurn: true, rateLimitUntil: 123456, promotedFromPid: 42))
    let loaded = loadAndClearHandoffSidecar(fakePath)
    check loaded.isSome
    check loaded.get.continueTurn
    check loaded.get.rateLimitUntil == 123456
    check loaded.get.promotedFromPid == 42
    # Cleared after load
    check loadAndClearHandoffSidecar(fakePath).isNone

  test "3code a -l and 3code a <prefix> work directly with zero orchestrator":
    let root = newFixture("attach_no_orch")
    defer: removeDir(root)
    let responses = root / "run" / "resp.json"
    writeFile(responses, $(%*[
      {"role": "assistant", "content": "Attached reply works!",
       "contentChunks": ["Attached ", "reply works!"],
       "usage": {"promptTokens": 8, "completionTokens": 4,
                 "totalTokens": 12, "cachedTokens": 0}}]))
    let env = makeEnv(root, responses)
    let p = startProcess(stub, workingDir = root / "proj", args = ["--rpc=0"],
                         env = env, options = {})
    defer:
      try: p.terminate()
      except CatchableError: discard
      try: discard p.waitForExit(timeout = 5000)
      except CatchableError: discard
      try: p.close()
      except CatchableError: discard
    var port = 0
    let line = p.outputStream.readLine()
    check line.scanf("3code rpc listening on 127.0.0.1:$i", port)
    let reg = waitRegEntry(root, p.processID)
    check reg.isSome
    let sid = reg.get.sessionId
    check sid.len > 0

    # `3code a -l` lists the running session with zero orchestrator
    let listProc = startProcess(stub, workingDir = root / "proj",
                                args = ["a", "-l"], env = env,
                                options = {poStdErrToStdOut})
    let listOut = listProc.outputStream.readAll()
    check listProc.waitForExit(timeout = 10000) == 0
    listProc.close()
    check sid in listOut

    # `3code a <prefix>` attaches, sends a prompt, receives reply, leaves with :q
    let prefix = sid[0 ..< min(8, sid.len)]
    let att = startProcess(stub, workingDir = root / "proj",
                           args = ["a", prefix], env = env,
                           options = {poStdErrToStdOut})
    att.inputStream.writeLine("ping from attach")
    att.inputStream.flush()
    # Give the stub turn time to stream back, then quit viewer cleanly
    sleep 800
    att.inputStream.writeLine(":q")
    att.inputStream.flush()
    let attOut = att.outputStream.readAll()
    check att.waitForExit(timeout = 10000) == 0
    att.close()
    check "attached to " & sid in attOut
    check "Attached reply works!" in attOut

    # Leaving viewer did NOT kill the session; `3code d` detaches it cleanly
    let baseUrl = "http://127.0.0.1:" & $port
    check rpcGetId(baseUrl, reg.get.token).isSome
    let det = startProcess(stub, workingDir = root / "proj",
                           args = ["d", prefix], env = env,
                           options = {poStdErrToStdOut})
    let detOut = det.outputStream.readAll()
    check det.waitForExit(timeout = 10000) == 0
    det.close()
    check "detached " & sid in detOut
    check p.waitForExit(timeout = 10000) == 0
