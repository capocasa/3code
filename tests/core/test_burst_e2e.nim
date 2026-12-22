## End-to-end multi-threaded integration test for:
##   1. `spawnAgentInstance` (running arbitrary 3code instances in parallel threads)
##   2. `runBurstWave` (spawning multiple isolated `.3code/burst/` workers
##      simultaneously against a loopback OpenAI-compatible HTTP server,
##      verifying each task, and automatically merging all worker outputs back
##      into the parent tree cleanly).

import std/[atomics, json, nativesockets, net, os, strutils, unittest]
import threecode/[types, instance, engine, goal, burst, burstrunner]

proc newTempDir(tag: string): string =
  result = getTempDir() / ("3code_burste2e_test_" & tag & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)

type
  MockBurstSrv = ref object
    listener: Socket
    port: int
    stop: Atomic[bool]
    thread: Thread[MockBurstSrv]

proc readHttpRequest(client: Socket): string =
  var contentLen = 0
  while true:
    let line = try: client.recvLine(timeout = 2000) except CatchableError: return ""
    let s = line.strip()
    if s.len == 0: break
    if s.toLowerAscii.startsWith("content-length:"):
      contentLen = try: parseInt(s.split(":")[1].strip) except ValueError: 0
  if contentLen > 0:
    result = newString(contentLen)
    var got = 0
    while got < contentLen:
      let n = try: client.recv(addr result[got], contentLen - got, timeout = 2000)
              except CatchableError: 0
      if n <= 0: break
      got += n
    result.setLen(got)

proc makeToolCallJson(id, path, content: string): string =
  let argsStr = $(%*{"path": path, "body": content})
  let payload = %*{
    "id": "cmpl-" & id,
    "choices": [{
      "index": 0,
      "finish_reason": "tool_calls",
      "message": {
        "role": "assistant",
        "content": "",
        "tool_calls": [{
          "id": "call_" & id,
          "type": "function",
          "function": {"name": "write", "arguments": argsStr}
        }]
      }
    }],
    "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30}
  }
  $payload

proc makeFinalTextJson(text: string): string =
  let payload = %*{
    "id": "cmpl-done",
    "choices": [{
      "index": 0,
      "finish_reason": "stop",
      "message": {
        "role": "assistant",
        "content": text
      }
    }],
    "usage": {"prompt_tokens": 25, "completion_tokens": 8, "total_tokens": 33}
  }
  $payload

proc mockSrvLoop(s: MockBurstSrv) {.thread.} =
  {.cast(gcsafe).}:
    while not s.stop.load(moAcquire):
      var rd = @[s.listener.getFd()]
      let ready = try: selectRead(rd, 50) except CatchableError: 0
      if ready <= 0: continue
      var client: Socket
      try:
        s.listener.accept(client)
      except CatchableError:
        continue
      try:
        let body = readHttpRequest(client)
        var respBody = makeFinalTextJson("Done.")
        if body.len > 0:
          let req = try: parseJson(body) except CatchableError: newJNull()
          let msgs = req{"messages"}
          if msgs != nil and msgs.kind == JArray and msgs.len > 0:
            let lastRole = msgs[^1]{"role"}.getStr("")
            let fullStr = $msgs
            if lastRole == "tool":
              respBody = makeFinalTextJson("File written and verified.")
            elif "Implement ONLY task 1:" in fullStr:
              respBody = makeToolCallJson("alpha", "alpha.txt", "hello from alpha\n")
            elif "Implement ONLY task 2:" in fullStr:
              respBody = makeToolCallJson("beta", "beta.txt", "hello from beta\n")
            elif "ECHO_THREAD_A" in fullStr:
              respBody = makeFinalTextJson("REPLY_FROM_THREAD_A")
            elif "ECHO_THREAD_B" in fullStr:
              respBody = makeFinalTextJson("REPLY_FROM_THREAD_B")
        let httpResp = "HTTP/1.1 200 OK\r\n" &
          "Content-Type: application/json\r\n" &
          "Content-Length: " & $respBody.len & "\r\n" &
          "Connection: close\r\n\r\n" & respBody
        client.send(httpResp)
      except CatchableError:
        discard
      finally:
        try: client.close() except CatchableError: discard

proc startMockBurstSrv(): MockBurstSrv =
  result = MockBurstSrv()
  result.listener = newSocket()
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  let (_, p) = result.listener.getLocalAddr()
  result.port = int(p)
  result.stop.store(false, moRelease)
  createThread(result.thread, mockSrvLoop, result)

proc stopMockBurstSrv(s: MockBurstSrv) =
  s.stop.store(true, moRelease)
  joinThread(s.thread)
  try: s.listener.close() except CatchableError: discard

suite "end-to-end parallel threads and burst wave":
  test "spawnAgentInstance executes two 3code instances concurrently in separate threads":
    let root = newTempDir("spawn")
    let dirA = root / "a"
    let dirB = root / "b"
    createDir(dirA)
    createDir(dirB)
    let srv = startMockBurstSrv()
    let prevOut = engine.engineOutputEnabled
    let prevStream = types.streamingEnabled
    engine.engineOutputEnabled = false
    types.streamingEnabled = false
    defer:
      engine.engineOutputEnabled = prevOut
      types.streamingEnabled = prevStream
      stopMockBurstSrv(srv)
      clearFinishedWorkers()
      removeDir(root)

    let prof = Profile(
      name: "mock.test",
      url: "http://127.0.0.1:" & $srv.port & "/v1/chat/completions",
      key: "test-key",
      model: "mock-model",
      family: "other")

    var hA = spawnAgentInstance(prof, dirA, "ECHO_THREAD_A", label = "thread-a")
    var hB = spawnAgentInstance(prof, dirB, "ECHO_THREAD_B", label = "thread-b")
    check hA.id > 0
    check hB.id > hA.id

    let resA = joinAgentInstance(hA)
    let resB = joinAgentInstance(hB)
    check resA.ok
    check resB.ok
    check "REPLY_FROM_THREAD_A" in resA.reply
    check "REPLY_FROM_THREAD_B" in resB.reply

  test "runBurstWave runs parallel workers in .3code/bursts and auto-merges both into parent":
    let root = newTempDir("wave")
    writeFile(root / "base.txt", "initial\n")
    let srv = startMockBurstSrv()
    let prevOut = engine.engineOutputEnabled
    let prevStream = types.streamingEnabled
    engine.engineOutputEnabled = false
    types.streamingEnabled = false
    goalCheckHook = proc(p: Profile; pre, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      (true, "Verified file written.\nVERDICT: SATISFIED", "")
    defer:
      goalCheckHook = nil
      engine.engineOutputEnabled = prevOut
      types.streamingEnabled = prevStream
      stopMockBurstSrv(srv)
      clearFinishedWorkers()
      removeDir(root)

    let planBody = """# Two Independent Files

## Background

Write two independent files in parallel.

## Tasks

- [ ] WRITE_ALPHA_FILE: create alpha.txt
- [ ] WRITE_BETA_FILE: create beta.txt
"""
    let planPath = burstPlanPath(root)
    createDir(planPath.parentDir)
    writeFile(planPath, planBody)

    let prof = Profile(
      name: "mock.test",
      url: "http://127.0.0.1:" & $srv.port & "/v1/chat/completions",
      key: "test-key",
      model: "mock-model",
      family: "other")

    var sess = Session(cwd: root)
    var msgs = %*[{"role": "system", "content": "sys"}]
    let wRes = runBurstWave(prof, sess, msgs, root, planPath, planBody, @[0, 1])

    check not wRes.aborted
    check not wRes.interrupted
    check wRes.outcomes.len == 2
    for o in wRes.outcomes:
      check o.verdict == gvkSatisfied
      check o.mergeTier == "clean"

    # Both files merged automatically back into parent directory!
    check fileExists(root / "alpha.txt")
    check readFile(root / "alpha.txt") == "hello from alpha\n"
    check fileExists(root / "beta.txt")
    check readFile(root / "beta.txt") == "hello from beta\n"
    check readFile(root / "base.txt") == "initial\n"

    # Plan checkboxes updated to [x]
    let updatedDoc = parseBurstPlan(readFile(planPath))
    check updatedDoc.tasks[0].status == btsDone
    check updatedDoc.tasks[1].status == btsDone
