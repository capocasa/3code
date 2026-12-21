## `3code -s NAME` locks the snapshot workspace, not the invocation
## directory. Two different names can therefore share one tree.

import std/[os, osproc, strtabs, strutils, times, unittest]
when defined(posix):
  import std/posix
import threecode/[session, workspace]

const binName = when defined(windows): "3code.exe" else: "3code"

proc binPath(): string = getCurrentDir() / binName

proc spawnEnv(pairs: openArray[(string, string)]): StringTableRef =
  result = newStringTable(when defined(windows): modeCaseInsensitive
                          else: modeCaseSensitive)
  for k, v in envPairs(): result[k] = v
  for (k, v) in pairs: result[k] = v
  let t = getEnv("TMPDIR")
  if t.len > 0: result["TMPDIR"] = t

proc waitLockContent(lockPath: string): string =
  for i in 0 ..< 600:
    if fileExists(lockPath):
      let content = try: readFile(lockPath).strip except CatchableError: ""
      if content.len > 0: return content
    sleep 50
  ""

suite "snapshot lock path":
  var tmp, proj, dataDir, cfgDir: string

  setup:
    tmp = getTempDir() / ("3code-snap-lock-" & $getCurrentProcessId() & "-" &
                          $epochTime().int64)
    createDir(tmp)
    let saved = getCurrentDir()
    setCurrentDir(tmp)
    tmp = getCurrentDir()
    setCurrentDir(saved)
    proj = tmp / "proj"
    dataDir = tmp / "data"
    cfgDir = tmp / "cfg" / "3code"
    createDir(proj)
    createDir(dataDir)
    createDir(cfgDir)
    writeFile(proj / "notes.md", "hello snap\n")
    writeFile(cfgDir / "config",
      "[settings]\ncurrent = \"stub.stub-model\"\nsandbox = off\n\n" &
      "[provider]\nname = \"stub\"\nurl = \"http://127.0.0.1:9/v1\"\n" &
      "key = \"test\"\nmodels = \"stub-model\"\n")

  teardown:
    if dirExists(tmp): removeDir(tmp)

  test "different -s names do not take the main lock":
    let mainLock = dirLockPathFor(proj)
    let sideDir = snapshotLockDir(proj, "side")
    let otherDir = snapshotLockDir(proj, "other")
    let sideLock = dirLockPathFor(sideDir)
    let otherLock = dirLockPathFor(otherDir)
    # The snapshot lock path is the workspace cwd will enter, not the
    # invocation directory's main lock. Distinct names do not collide.
    check sideDir == proj / ".3code" / "snaps" / "side"
    check otherDir == proj / ".3code" / "snaps" / "other"
    check sideLock != mainLock
    check otherLock != mainLock
    check sideLock != otherLock
    for path in [mainLock, sideLock, otherLock]:
      try: removeFile(path) except OSError: discard

    let env = spawnEnv({"XDG_DATA_HOME": dataDir,
                        "XDG_CONFIG_HOME": cfgDir.parentDir})
    let side = startProcess(binPath(), args = @["-s", "side"],
                            workingDir = proj, env = env,
                            options = {poStdErrToStdOut, poUsePath})
    let other = startProcess(binPath(), args = @["-s", "other"],
                             workingDir = proj, env = env,
                             options = {poStdErrToStdOut, poUsePath})
    defer:
      for p in [side, other]:
        if p.isNil: continue
        when defined(posix):
          discard kill(p.processID().Pid, SIGTERM)
        else:
          try: p.inputStream().close() except CatchableError: discard
        discard p.waitForExit(5000)
        close(p)

    check waitLockContent(sideLock).len > 0
    check waitLockContent(otherLock).len > 0
    check dirExists(sideDir)
    check dirExists(otherDir)
    check not probeOsLockHeld(mainLock)
    check probeOsLockHeld(sideLock)
    check probeOsLockHeld(otherLock)
    check (not fileExists(mainLock)) or readFile(mainLock).strip.len == 0
    echo "PASS main lock free: " & mainLock
    echo "PASS -s side lock: " & sideLock
    echo "PASS -s other lock: " & otherLock
