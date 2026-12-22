## Unit tests for multi-instance thread runtime, per-thread context isolation,
## instance registry / UI switching, and the global multiplexed sandbox ask queue.

import std/[atomics, locks, os, strutils, times, unittest]
import threecode/[util, instance, api, burstrunner]

proc newTempDir(tag: string): string =
  result = getTempDir() / ("3code_inst_test_" & tag & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)

type
  IsoWorkerArg = object
    bridge: ptr InstanceBridge
    cwd: SharedStr
    expectId: int
    sawCwd: SharedStr
    sawResolved: SharedStr
    sawWorkerFlag: Atomic[bool]
    sawSideCallIsolated: Atomic[bool]
    sawInterrupted: Atomic[bool]
    done: Atomic[bool]
    waitCancel: bool

proc isoWorkerProc(arg: ptr IsoWorkerArg) {.thread.} =
  {.cast(gcsafe).}:
    let br = arg[].bridge
    let cwd = getS(arg[].cwd)
    bindThreadInstance(br, cwd)
    defer:
      unbindThreadInstance()
      br[].active.store(false, moRelease)
      arg[].done.store(true, moRelease)
    arg[].sawWorkerFlag.store(inWorkerThread() and currentInstanceId() == arg[].expectId, moRelease)
    withLock br[].gate:
      setS(arg[].sawCwd, safeCwd())
      setS(arg[].sawResolved, resolvePath("sub/file.txt"))
    # Flip thread-local sideCallMode; verify sibling threads don't interfere
    sideCallMode = (arg[].expectId mod 2 == 1)
    sleep(30)
    arg[].sawSideCallIsolated.store(sideCallMode == (arg[].expectId mod 2 == 1), moRelease)
    bridgePushEvent(br, iekTranscript, "worker #" & $arg[].expectId & " hello\r\n")
    if arg[].waitCancel:
      let deadline = epochTime() + 2.0
      while epochTime() < deadline and not isInterrupted():
        sleep(10)
    arg[].sawInterrupted.store(isInterrupted(), moRelease)

suite "instance thread isolation and registry":
  test "parallel worker threads isolate cwd, resolvePath, sideCallMode, and interrupts":
    let root = newTempDir("iso")
    defer: removeDir(root)
    let mainCwd = safeCwd()
    discard ensureMainInstance(mainCwd, "test-model")
    clearFinishedWorkers()
    resetWorkerIdCounter()

    const N = 4
    var args: array[N, ptr IsoWorkerArg]
    var threads: array[N, Thread[ptr IsoWorkerArg]]
    var dirs: array[N, string]
    var bridges: array[N, ptr InstanceBridge]

    for i in 0 ..< N:
      dirs[i] = root / ("w" & $(i + 1))
      createDir(dirs[i])
      bridges[i] = registerInstance(ikBurstWorker, "task " & $(i + 1), dirs[i], "m")
      check bridges[i][].id == i + 1
      args[i] = cast[ptr IsoWorkerArg](allocShared0(sizeof(IsoWorkerArg)))
      args[i][].bridge = bridges[i]
      setS(args[i][].cwd, dirs[i])
      args[i][].expectId = i + 1
      args[i][].waitCancel = (i == 1)  # worker #2 waits for targeted cancel
      createThread(threads[i], isoWorkerProc, args[i])

    # Cancel ONLY worker #2 — workers #1, #3, #4 and main must stay un-interrupted
    sleep(20)
    requestInstanceInterrupt(2)

    for i in 0 ..< N:
      joinThread(threads[i])
      check args[i][].sawWorkerFlag.load(moAcquire)
      check getS(args[i][].sawCwd) == dirs[i]
      check getS(args[i][].sawResolved) == dirs[i] / "sub" / "file.txt"
      check args[i][].sawSideCallIsolated.load(moAcquire)
      if i == 1:
        check args[i][].sawInterrupted.load(moAcquire)
      else:
        check not args[i][].sawInterrupted.load(moAcquire)
      freeS(args[i][].cwd)
      freeS(args[i][].sawCwd)
      freeS(args[i][].sawResolved)
      deallocShared(args[i])

    # Main thread cwd & interrupt flag untouched
    check safeCwd() == mainCwd
    check not isInterrupted()
    check not inWorkerThread()

    # Listing and switching UI between agents works cleanly
    let listing = formatAgentList()
    check "#0 (main)" in listing
    check "#1" in listing
    check "#4" in listing

    var seqOut = 0'i64
    let sw = switchAttachedAgent(3, seqOut)
    check sw.ok
    check "#3" in sw.header
    check attachedInstanceId() == 3
    check sw.replay.len == 1
    check "worker #3 hello" in sw.replay[0]

    let swBack = switchAttachedAgent(0, seqOut)
    check swBack.ok
    check attachedInstanceId() == 0

    let swMissing = switchAttachedAgent(999, seqOut)
    check not swMissing.ok
    clearFinishedWorkers()

suite "global multiplexed sandbox ask queue":
  test "formatAskHeader shows worker id and (1 of N) count accurately":
    check formatAskHeader(0, 1, 1, "S", "allow", "~/foo") == "S allow ~/foo?"
    check formatAskHeader(2, 1, 1, "S", "allow", "~/foo") == "S [#2] allow ~/foo?"
    check formatAskHeader(2, 1, 3, "S", "allow", "~/foo") == "S [#2] (1 of 3) allow ~/foo?"
    check formatAskHeader(0, 1, 3, "S", "read", "~/bar") == "S (1 of 3) read ~/bar?"

  test "shared timer resets on new ask and on answer, and expires all asks at once":
    discard cancelAllGlobalAsks()
    # Queue ask #1 with a short 250ms timeout
    let s1 = enqueueGlobalAsk(1, false, false, true, 0'u16,
      "/tmp/a", "~/a", "", "/tmp", "yes, parent", "cat a", "command", "/tmp",
      timeoutMs = 250)
    let p1 = peekGlobalAsk()
    check p1.has
    check p1.snap.workerId == 1
    check p1.snap.queuePos == 1
    check p1.snap.queueLen == 1
    check not p1.expired

    # Sleep 150ms, then queue ask #2 — shared timer must reset back to 250ms!
    sleep(150)
    let s2 = enqueueGlobalAsk(2, false, false, false, 0'u16,
      "/tmp/b", "~/b", "", "", "", "cat b", "command", "/tmp",
      timeoutMs = 250)
    sleep(150)
    # 300ms since s1 was queued, but only 150ms since s2 reset the shared timer!
    let p2 = peekGlobalAsk()
    check p2.has
    check p2.snap.askId == s1[].askId
    check p2.snap.queueLen == 2
    check not p2.expired

    # Answer s1 — belt-and-suspenders resets shared timer back to 250ms for s2!
    check resolveHeadGlobalAsk(s1[].askId, adkAllow, granted = true, timeoutMs = 250)
    check s1[].decided.load(moAcquire)
    check s1[].granted.load(moAcquire)
    freeAskSlot(s1)

    sleep(150)
    let p3 = peekGlobalAsk()
    check p3.has
    check p3.snap.askId == s2[].askId
    check p3.snap.queueLen == 1
    check not p3.expired

    # Queue ask #3 and let the single shared timer expire -> BOTH s2 and s3 denied!
    let s3 = enqueueGlobalAsk(3, false, false, false, 0'u16,
      "/tmp/c", "~/c", "", "", "", "cat c", "command", "/tmp",
      timeoutMs = 120)
    sleep(160)
    let pExp = peekGlobalAsk()
    check pExp.has
    check pExp.expired
    check expireAllGlobalAsks() == 2
    check s2[].decided.load(moAcquire)
    check not s2[].granted.load(moAcquire)
    check AskDecisionKind(s2[].decision.load(moAcquire)) == adkTimeout
    check s3[].decided.load(moAcquire)
    check not s3[].granted.load(moAcquire)
    check AskDecisionKind(s3[].decision.load(moAcquire)) == adkTimeout
    check globalAskQueueLen() == 0
    freeAskSlot(s2)
    freeAskSlot(s3)
