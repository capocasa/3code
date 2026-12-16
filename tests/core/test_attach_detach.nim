discard """
  action: run
  disabled: "win"
"""
## End-to-end tests for `3code attach` (`3code a`) without an orchestrator,
## `3code detach` (`3code d`), handoff sidecar persistence, and interactive
## embedded RPC mirroring.
import std/[httpclient, json, options, os, osproc, streams, strscans, strtabs,
            strutils, times, unittest]
when defined(posix):
  import std/posix
import stub_helpers
import threecode/[attach, rpcclient, detach]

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

  test "viewer helpers wrap at terminal width and parse picker choices":
    let wrapped = wrapForTerminal("alpha beta gamma delta", 10)
    check wrapped == "alpha beta\ngamma\ndelta"
    let indented = wrapForTerminal("  one two three four", 10)
    check indented == "  one two\n  three\n  four"
    check wrapForTerminal("short", 10) == "short"
    check parsePickerChoice("2\n", 3) == 1
    check parsePickerChoice(" 1 ", 3) == 0
    check parsePickerChoice("0", 3) == -1
    check parsePickerChoice("4", 3) == -1
    check parsePickerChoice("x", 3) == -1

  when defined(posix):
    test "Ctrl-C in the viewer cancels the remote turn without exiting":
      let root = newFixture("attach_cancel")
      defer: removeDir(root)
      let responses = root / "run" / "slow.json"
      writeFile(responses, $(%*[
        {"role": "assistant", "content": "slow reply",
         "contentChunks": ["s", "l", "o", "w", " ", "r", "e", "p", "l", "y"],
         "contentChunkDelayMs": 250,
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
      let baseUrl = "http://127.0.0.1:" & $port

      let prefix = sid[0 ..< min(8, sid.len)]
      let att = startProcess(stub, workingDir = root / "proj",
                             args = ["a", prefix], env = env,
                             options = {poStdErrToStdOut})
      att.inputStream.writeLine("slow prompt")
      att.inputStream.flush()
      sleep 500
      discard posix.kill(Pid(att.processID), SIGINT)
      # The viewer must survive Ctrl-C and keep streaming the rest of the turn.
      var cancelled = false
      for _ in 0 ..< 60:
        let idOpt = rpcGetId(baseUrl, reg.get.token)
        if idOpt.isSome and not idOpt.get.busy:
          cancelled = true
          break
        sleep 100
      check cancelled
      check running(att)
      att.inputStream.writeLine(":q")
      att.inputStream.flush()
      let attOut = att.outputStream.readAll()
      check att.waitForExit(timeout = 10000) == 0
      att.close()
      check "cancel requested" in attOut

    test "viewer picker resolves multiple sessions without a query":
      let root = newFixture("attach_picker")
      defer: removeDir(root)
      createDir(root / "projB")
      createDir(root / "viewer")
      let responses = root / "run" / "pick.json"
      writeFile(responses, $(%*[
        {"role": "assistant", "content": "one",
         "usage": {"promptTokens": 4, "completionTokens": 2,
                   "totalTokens": 6, "cachedTokens": 0}},
        {"role": "assistant", "content": "two",
         "usage": {"promptTokens": 4, "completionTokens": 2,
                   "totalTokens": 6, "cachedTokens": 0}}]))
      let env = makeEnv(root, responses)
      let pA = startProcess(stub, workingDir = root / "proj", args = ["--rpc=0"],
                            env = env, options = {})
      let pB = startProcess(stub, workingDir = root / "projB", args = ["--rpc=0"],
                            env = env, options = {})
      defer:
        for p in [pA, pB]:
          try: p.terminate()
          except CatchableError: discard
          try: discard p.waitForExit(timeout = 5000)
          except CatchableError: discard
          try: p.close()
          except CatchableError: discard
      var portA = 0
      var portB = 0
      check pA.outputStream.readLine().scanf(
        "3code rpc listening on 127.0.0.1:$i", portA)
      check pB.outputStream.readLine().scanf(
        "3code rpc listening on 127.0.0.1:$i", portB)
      check waitRegEntry(root, pA.processID).isSome
      check waitRegEntry(root, pB.processID).isSome

      let att = startProcess(stub, workingDir = root / "viewer",
                             args = ["a"], env = env,
                             options = {poStdErrToStdOut})
      att.inputStream.writeLine("2")
      att.inputStream.flush()
      sleep 700
      att.inputStream.writeLine(":q")
      att.inputStream.flush()
      let pickOut = att.outputStream.readAll()
      check att.waitForExit(timeout = 10000) == 0
      att.close()
      check "[1]" in pickOut
      check "[2]" in pickOut
      check "select [1..2]:" in pickOut
      check "attached to " in pickOut
