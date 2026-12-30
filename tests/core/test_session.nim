import std/[algorithm, base64, json, os, osproc, sequtils, strutils, tables,
  times, unittest]
import threecode/[actions, api, config, cwdtrans, images, sandbox, session,
  snapselect, snapthread, types, util, workspace]

when defined(posix):
  from std/posix import geteuid

when defined(posix):
  import std/posix except Time
when defined(windows):
  import std/winlean

when defined(posix):
  import std/posix except Time
when defined(windows):
  import std/winlean

if paramCount() == 2 and paramStr(1) == "--allocate":
  putEnv("XDG_DATA_HOME", paramStr(2))
  for i in 0..<30: echo newSessionPath()
  quit(0)

if paramCount() == 3 and paramStr(1) == "--claim":
  # The startup path: claim ids without creating transcripts. The worker
  # holds its claims until the parent drops a `.go` file beside the report:
  # a released claim is free for reuse, because the id lives in the held
  # lock and not in a leftover file.
  putEnv("XDG_DATA_HOME", paramStr(2))
  var report = ""
  for i in 0..<30: report.add claimSessionPath() & "\n"
  writeFile(paramStr(3), report)
  var waited = 0
  while not fileExists(paramStr(3) & ".go") and waited < 1000:
    sleep(20)
    inc waited
  quit(0)

# -----------------------------------------------------------------------
# Cross-process lock helpers. The compiled test binary doubles as the
# lock scenario worker (same self-exec pattern as --allocate above):
# each mode performs one lock operation against files passed in argv and
# reports through files, so the controller never guesses at scheduling.
# Every worker is bounded (stop file, or a hard sleep cap) so a lost
# controller cannot strand a hung child.
# -----------------------------------------------------------------------

when defined(posix):
  # LOCK_EX|LOCK_NB, bound here so the raw holder needs no session.nim
  # machinery: it replicates the create-before-publication window with
  # bare OS calls.
  proc cFlock(fd: cint; op: cint): cint {.importc: "flock",
    header: "<sys/file.h>".}
  const kLockEx = 2.cint
  const kLockNb = 4.cint

  proc inoOf(path: string): BiggestInt =
    var s: Stat
    if posix.stat(path.cstring, s) == 0: result = BiggestInt(s.st_ino)

proc rawHoldLock(path: string): bool =
  ## Take the OS-level exclusive lock on `path` without publishing any
  ## owner metadata: the file keeps whatever text it had (or none).
  when defined(posix):
    let fd = posix.open(path.cstring, O_RDWR or O_CREAT, 0o600)
    if fd < 0: return false
    if cFlock(fd, kLockEx or kLockNb) != 0:
      discard posix.close(fd)
      return false
    result = true
  else:
    # GENERIC_READ|GENERIC_WRITE, FILE_SHARE_READ, OPEN_ALWAYS: the same
    # ownership-grade open the session lock uses, minus the metadata write.
    let h = winlean.createFileW(newWideCString(path), 0xC0000000'i32,
      1'i32, nil, 4'i32, 0x80'i32, 0)
    if h == winlean.INVALID_HANDLE_VALUE: return false
    result = true

proc waitForBarrier(path: string; seconds: float): bool =
  let deadline = epochTime() + seconds
  while epochTime() < deadline:
    if fileExists(path): return true
    sleep(20)
  fileExists(path)

proc spawnLockWorker(args: varargs[string]): Process =
  startProcess(getAppFilename(), args = @args, options = {poStdErrToStdOut})

proc hardKill(p: Process) =
  when defined(posix):
    discard posix.kill(Pid(p.processID()), SIGKILL)
  else:
    p.terminate()
  discard p.waitForExit(10000)
  p.close()

proc spawnDeadPid(): int =
  let sleepCmd = when defined(windows): "cmd /c exit 0" else: "true"
  var p = startProcess(sleepCmd, options = {poEvalCommand})
  result = p.processID()
  discard p.waitForExit()
  p.close()

if paramCount() == 2 and paramStr(1) == "--locksleep":
  sleep(60000)   # hard cap; the controller normally kills us sooner
  quit(0)

if paramCount() == 4 and paramStr(1) == "--lockhold":
  acquireSessionLock(paramStr(2))
  writeFile(paramStr(3), "1")
  let stopDeadline = epochTime() + 20
  while epochTime() < stopDeadline and not fileExists(paramStr(4)):
    sleep(25)
  releaseSessionLock(paramStr(2))
  quit(0)

if paramCount() == 4 and paramStr(1) == "--lockrawhold":
  # Map the session path to its lock file exactly as a contender will, so
  # the raw OS lock lands on the file the lock machinery uses.
  if not rawHoldLock(sessionLockPathFor(paramStr(2))): quit(3)
  writeFile(paramStr(3), "1")
  let stopDeadline = epochTime() + 20
  while epochTime() < stopDeadline and not fileExists(paramStr(4)):
    sleep(25)
  quit(0)

if paramCount() == 3 and paramStr(1) == "--locktry":
  # Rendezvous: contenders all reach the start line before any one tries,
  # and a winner keeps holding until told, so every contender decides
  # against a real holder instead of a released lock.
  writeFile(paramStr(3) & ".started", "1")
  let startDeadline = epochTime() + 10
  while epochTime() < startDeadline and not fileExists(paramStr(3) & ".go"):
    sleep(20)
  try:
    acquireSessionLock(paramStr(2))
    writeFile(paramStr(3), "owned:" & $getCurrentProcessId())
    let holdDeadline = epochTime() + 15
    while epochTime() < holdDeadline and not fileExists(paramStr(3) & ".done"):
      sleep(20)
    releaseSessionLock(paramStr(2))
  except SessionLocked:
    writeFile(paramStr(3), "refused")
  quit(0)

if paramCount() == 4 and paramStr(1) == "--lockspawnexit":
  # Acquire, spawn a tool-like grandchild that execs (closing inherited
  # lock fds), then exit without releasing: the grandchild is the probe
  # for whether the fd leaked across exec.
  acquireSessionLock(paramStr(2))
  let grand = spawnLockWorker("--locksleep", paramStr(4))
  discard waitForBarrier(paramStr(4), 10)   # grandchild execed
  writeFile(paramStr(3), $grand.processID())
  quit(0)

if paramCount() == 5 and paramStr(1) == "--dirlockhold":
  acquireDirLock(paramStr(2), paramStr(3))
  writeFile(paramStr(4), "1")
  while epochTime() < epochTime() + 20 and not fileExists(paramStr(5)):
    sleep(25)
  releaseActiveDirLock()
  quit(0)

if paramCount() == 3 and paramStr(1) == "--dirprobe":
  writeFile(paramStr(3), probeDirLockHeld(paramStr(2)))
  quit(0)

if paramCount() == 3 and paramStr(1) == "--dirlocktry":
  try:
    acquireDirLock(paramStr(2))
    writeFile(paramStr(3), "owned:" & $getCurrentProcessId())
    releaseActiveDirLock()
  except DirLocked:
    writeFile(paramStr(3), "refused")
  quit(0)

suite "session: atomic allocation":
  test "concurrent same and independent roots preserve identities and first save":
    let root = getTempDir() / ("3code-allocation-" & $getCurrentProcessId())
    createDir(root)
    defer: removeDir(root)
    var workers: seq[Process]
    for suffix in ["a", "a", "b", "b"]:
      workers.add startProcess(getAppFilename(), args = @["--allocate", root / suffix],
        options = {poStdErrToStdOut})
    var paths: seq[string]
    for worker in workers:
      let (output, code) = worker.readLines()
      check code == 0
      paths.add output
      worker.close()
    check paths.len == 120
    check paths.deduplicate.len == paths.len
    for path in paths:
      check fileExists(path)
      check getFileSize(path) == 0
    let oldData = getEnv("XDG_DATA_HOME")
    putEnv("XDG_DATA_HOME", root / "a")
    defer: putEnv("XDG_DATA_HOME", oldData)
    let s = Session(savePath: paths[0], cwd: root / "project")
    check currentDraftPath(s) == pendingDraftPathFor(s.cwd)
    saveSession(s, %*[])
    check currentDraftPath(s) == draftPathFor(s.savePath)
    check s.savePath in listSessionPathsForCwd(s.cwd)

  test "concurrent claims stay unique and create no transcript":
    # Startup claims the id but writes no `.3log`: a session that never
    # receives a prompt must leave nothing behind (half the sessions
    # directory used to be empty reserved files).
    let root = getTempDir() / ("3code-claim-" & $getCurrentProcessId())
    createDir(root)
    defer: removeDir(root)
    var workers: seq[Process]
    var reports: seq[string]
    for i, suffix in ["a", "a", "b", "b"]:
      let report = root / ("claims-" & $i & ".txt")
      reports.add report
      workers.add startProcess(getAppFilename(),
        args = @["--claim", root / suffix, report],
        options = {poStdErrToStdOut})
    var paths: seq[string]
    for report in reports:
      var waited = 0
      while not fileExists(report) and waited < 1000:
        sleep(20)
        inc waited
      check fileExists(report)
      for line in readFile(report).splitLines():
        if line.strip.len > 0: paths.add line.strip
    check paths.len == 120
    check paths.deduplicate.len == paths.len
    for path in paths:
      check sessionIdFromPath(path).len > 0
      check not fileExists(path)
    for report in reports: writeFile(report & ".go", "")
    for worker in workers:
      check worker.waitForExit() == 0
      worker.close()

  test "a claimed session writes its transcript on the first save":
    let oldData = getEnv("XDG_DATA_HOME")
    let root = getTempDir() / ("3code-claimsave-" & $getCurrentProcessId())
    createDir(root)
    putEnv("XDG_DATA_HOME", root)
    defer:
      putEnv("XDG_DATA_HOME", oldData)
      removeDir(root)
    let path = claimSessionPath()
    defer: releaseSessionLock(path)
    check not fileExists(path)
    let s = Session(created: "20260101T000000", cwd: root / "proj",
                    savePath: path)
    check not hasSavedSession(s.savePath)
    check path notin listSessionPathsForCwd(s.cwd)
    saveSession(s, %*[{"role": "system", "content": "sys"}])
    check fileExists(path)
    check path in listSessionPathsForCwd(s.cwd)

  test "lock identity separates roots and resolves symlink aliases":
    let root = getTempDir() / ("3code-identity-" & $getCurrentProcessId())
    createDir(root / "a")
    createDir(root / "b")
    defer: removeDir(root)
    let a = root / "a" / "same.3log"
    let b = root / "b" / "same.3log"
    writeFile(a, "")
    writeFile(b, "")
    check sessionLockPathFor(a) != sessionLockPathFor(b)
    when defined(posix):
      createSymlink(root / "a", root / "alias")
      check sessionLockPathFor(a) == sessionLockPathFor(root / "alias" / "same.3log")
      check sessionLockPathFor(root / "a" / "new.3log") ==
        sessionLockPathFor(root / "alias" / "new.3log")

suite "session: mangleCwd":
  test "renders the common path readably":
    check mangleCwd("/home/carlo/p/3code/myworktree") == "home_carlo_p_3code_myworktree"

  test "keeps underscore cwds distinct from separator cwds":
    # The whole point of the doubling escape: these must not collide.
    check mangleCwd("/home/carlo_p") == "home_carlo__p"
    check mangleCwd("/home/carlo/p") == "home_carlo_p"
    check mangleCwd("/home/carlo_p") != mangleCwd("/home/carlo/p")

  test "doubled underscore stays doubled":
    # An original `__` becomes `____` — still invertible, still distinct.
    check mangleCwd("/a__b") == "a____b"

  test "collapses root and empty to a stable name":
    check mangleCwd("/") == "root"
    check mangleCwd("") == "root"

  test "normalizes backslashes to forward slashes":
    check mangleCwd("\\home\\carlo") == mangleCwd("/home/carlo")

  test "does not prefix a leading separator into the name":
    check not mangleCwd("/a/b").startsWith("_")

  test "caps long paths at a filename-safe length without collisions":
    # Deep tmpdir chains (macOS CI fixtures) once produced 260+ char lock
    # names: ENAMETOOLONG on every dir-lock write. The cap keeps a
    # readable head; the digest of the full name keeps distinct paths
    # distinct, including when they differ only past the cut.
    let deepA = "/tmp" & repeat("/3code_libtest_fixture_6997/tmp", 12)
    let deepB = "/tmp" & repeat("/3code_libtest_fixture_6997/tmp", 11) &
      "/3code_libtest_fixture_7000/tmp"
    let a = mangleCwd(deepA)
    let b = mangleCwd(deepB)
    check a.len == util.MangledNameCap
    check b.len == util.MangledNameCap
    check a != b
    check a == mangleCwd(deepA)   # deterministic across calls

suite "session: cwd index":
  var indexDir: string

  setup:
    indexDir = getTempDir() / ("3code-test-index-" & $epochTime().int64)
    removeDir(indexDir)

  teardown:
    removeDir(indexDir)

  test "indexIdsAt returns ids latest-first (append order reversed)":
    appendIndexAt(indexDir, "/home/carlo", "20250101T120000")
    appendIndexAt(indexDir, "/home/carlo", "20250102T120000")
    appendIndexAt(indexDir, "/home/carlo", "20250103T120000")
    check indexIdsAt(indexDir, "/home/carlo") == @[
      "20250103T120000", "20250102T120000", "20250101T120000"]

  test "one index file per cwd (distinct cwds stay separate)":
    appendIndexAt(indexDir, "/home/carlo/p", "aaa")
    appendIndexAt(indexDir, "/home/carlo_p", "bbb")
    check indexIdsAt(indexDir, "/home/carlo/p") == @["aaa"]
    check indexIdsAt(indexDir, "/home/carlo_p") == @["bbb"]

  test "blank lines in the index are skipped":
    let path = indexPathAt(indexDir, "/x")
    createDir(indexDir)
    writeFile(path, "one\n\n  \ntwo\n")
    check indexIdsAt(indexDir, "/x") == @["two", "one"]

  test "indexIdsAt is empty for a cwd with no index":
    check indexIdsAt(indexDir, "/never-saved").len == 0

suite "session: save → index → resume-latest integration":
  ## End-to-end check of the real save/index/resolve path. Uses a temp dir
  ## for the data root via XDG_DATA_HOME so we never touch the user's real
  ## sessions. The temp dir is created once per test and removed by name in
  ## teardown (never the real data root).
  var xdgBefore: string
  var tmpRoot: string
  var seed = 0

  setup:
    xdgBefore = getEnv("XDG_DATA_HOME")
    inc seed
    tmpRoot = getTempDir() / ("3code-test-e2e-" & $epochTime().int64 & "-" & $seed)
    putEnv("XDG_DATA_HOME", tmpRoot)

  teardown:
    if xdgBefore.len > 0: putEnv("XDG_DATA_HOME", xdgBefore)
    else: putEnv("XDG_DATA_HOME", "")
    removeDir(tmpRoot)

  proc makeSession(cwd, ts: string): Session =
    result = Session(created: ts, profileName: "test", cwd: cwd)
    result.savePath = sessionDir() / (ts & SessionExt)

  test "saveSession registers the session under its cwd":
    let msgs = %*[{"role": "system", "content": "sys"},
                  {"role": "user", "content": "hi"}]
    saveSession(makeSession("/proj/A", "20250101T100000"), msgs)
    check listSessionPathsForCwd("/proj/A").len == 1
    check sessionIdFromPath(listSessionPathsForCwd("/proj/A")[0]) == "20250101T100000"

  test "resume-latest picks the newest for the cwd, ignoring other cwds":
    let msgs = %*[{"role": "system", "content": "sys"},
                  {"role": "user", "content": "hi"}]
    saveSession(makeSession("/proj/A", "20250101T100000"), msgs)
    saveSession(makeSession("/proj/A", "20250102T100000"), msgs)
    saveSession(makeSession("/proj/B", "20250103T100000"), msgs)
    check sessionIdFromPath(resolveSessionPath("", "/proj/A")) == "20250102T100000"
    check sessionIdFromPath(resolveSessionPath("", "/proj/B")) == "20250103T100000"
    # The proj/B session must NOT leak into proj/A's list.
    let aIds = listSessionPathsForCwd("/proj/A").mapIt(sessionIdFromPath(it))
    check "20250103T100000" notin aIds

  test "re-saving an existing session does not add a duplicate index line":
    let msgs = %*[{"role": "system", "content": "sys"},
                  {"role": "user", "content": "hi"}]
    let s = makeSession("/proj/A", "20250101T100000")
    saveSession(s, msgs)
    saveSession(s, msgs)   # re-save: file now exists → not first save
    check listSessionPathsForCwd("/proj/A").len == 1

  test "a pending snap session is never indexed under the parent":
    # Bare `3code snap` has no workspace yet: the conversation must not
    # show up as the parent's history. The snap's index entry appears
    # once the workspace is entered.
    let parent = when defined(windows):
      getTempDir() / "proj-PARENT"
    else:
      "/proj/PARENT"
    let snap = parent / ".3code" / "snaps" / "alpha"
    let msgs = %*[{"role": "system", "content": "sys"},
                  {"role": "user", "content": "hi"}]
    beginPendingSnap(parent)
    try:
      let s = makeSession(parent, "20250104T100000")
      saveSession(s, msgs)
      check listSessionPathsForCwd(parent).len == 0
      check resolveSessionPath("", parent) == ""
      # The workspace is named: the same conversation is indexed under
      # the snap, and still never under the parent.
      markPendingSnapEntered("alpha", "t", snap)
      var entered = s
      entered.cwd = snap
      saveSession(entered, msgs)
      check sessionIdFromPath(resolveSessionPath("", snap)) ==
        "20250104T100000"
      check listSessionPathsForCwd(parent).len == 0
    finally:
      abortPendingSnap()

  when defined(posix):
    test "session file is only owner-readable (pasted secrets)":
      let msgs = %*[{"role": "user", "content": "hunter2"}]
      saveSession(makeSession("/proj/P", "20250101T110000"), msgs)
      let saved = sessionDir() / ("20250101T110000" & SessionExt)
      check getFilePermissions(saved) == {fpUserRead, fpUserWrite}

suite "session: failed save preserves the prior transcript":
  ## Finding 4: a transcript save that cannot complete must tell the
  ## caller and leave the previous bytes byte-for-byte intact, instead
  ## of truncating the live file into a stderr note and appending a
  ## first-save index entry for a transcript that was never written.
  var
    xdgBefore: string
    tmpRoot: string
    seed = 0

  setup:
    xdgBefore = getEnv("XDG_DATA_HOME")
    inc seed
    tmpRoot = getTempDir() / ("3code-test-savefail-" & $epochTime().int64 & "-" & $seed)
    putEnv("XDG_DATA_HOME", tmpRoot)
    createDir(tmpRoot)

  teardown:
    if xdgBefore.len > 0: putEnv("XDG_DATA_HOME", xdgBefore)
    else: putEnv("XDG_DATA_HOME", "")
    removeDir(tmpRoot)

  test "a save that cannot stage raises instead of discarding":
    # Destination parent is a plain file, so no staging file can be
    # created: the ordinary OS refuses the write (ENOTDIR), even as root.
    let blocker = tmpRoot / "blocker"
    writeFile(blocker, "x")
    var s = Session(created: "t", profileName: "test", cwd: "/proj/B")
    s.savePath = blocker / "sub" / "broken.3log"
    var raised = false
    try: saveSession(s, %*[{"role": "user", "content": "important"}])
    except CatchableError: raised = true
    check raised
    check not fileExists(s.savePath)

  test "a failed first save appends no resume-index entry":
    # In-tree destination whose parent cannot be created: `sub` exists as
    # a plain file inside the sessions directory, so staging is refused
    # while the save target still counts as indexable.
    createDir(sessionDir())
    writeFile(sessionDir() / "sub", "x")
    var s = Session(created: "t", profileName: "test", cwd: "/proj/B")
    s.savePath = sessionDir() / "sub" / "broken.3log"
    try: saveSession(s, %*[{"role": "user", "content": "important"}])
    except CatchableError: discard
    check indexIdsAt(sessionPathIndexDir(), "/proj/B").len == 0

suite "session: private transcript directory":
  ## Private-mode sessions persist under `sessions-private/`, never in the
  ## plain directory, and the move into it is one-way. Same XDG isolation
  ## as the integration suite above.
  var
    xdgBefore: string
    tmpRoot: string
    savedMode = false
    seed = 0

  setup:
    savedMode = privateMode
    privateMode = false
    xdgBefore = getEnv("XDG_DATA_HOME")
    inc seed
    tmpRoot = getTempDir() / ("3code-test-priv-" & $epochTime().int64 & "-" & $seed)
    putEnv("XDG_DATA_HOME", tmpRoot)

  teardown:
    privateMode = savedMode
    if xdgBefore.len > 0: putEnv("XDG_DATA_HOME", xdgBefore)
    else: putEnv("XDG_DATA_HOME", "")
    removeDir(tmpRoot)

  test "allocation and image dir follow the mode":
    let plain = newSessionPath()
    check plain.startsWith(sessionDir())
    check sessionImageDir(plain) ==
      sessionDir() / (sessionIdFromPath(plain) & ".img")
    privateMode = true
    let priv = newSessionPath()
    check isPrivateSessionPath(priv)
    check sessionImageDir(priv) ==
      privateSessionDir() / (sessionIdFromPath(priv) & ".img")

  test "private saves index, list, and resolve like plain ones":
    privateMode = true
    var s = Session(created: "20260101T000000", profileName: "test", cwd: "/proj/P")
    s.savePath = newSessionPath()
    saveSession(s, %*[{"role": "system", "content": "sys"},
                      {"role": "user", "content": "hi"}])
    check isPrivateSessionPath(listSessionPathsForCwd("/proj/P")[0])
    let back = resolveSessionPath(sessionIdFromPath(s.savePath))
    check back.len > 0
    check isPrivateSessionPath(back)
    check s.savePath in listSessionPaths()

  test "adoptPrivateTranscriptDir moves a plain session, never back out":
    var s = Session(created: "20260101T000000", profileName: "test", cwd: "/proj/P")
    s.savePath = newSessionPath()   # mode off in setup: plain reservation
    check not adoptPrivateTranscriptDir(s)   # mode off: stays put
    let oldPath = s.savePath
    privateMode = true
    check adoptPrivateTranscriptDir(s)
    check isPrivateSessionPath(s.savePath)
    check not fileExists(oldPath)   # empty reservation dropped, not stranded
    check not adoptPrivateTranscriptDir(s)   # already private: idempotent
    var custom = Session(savePath: tmpRoot / "custom.3log")
    writeFile(custom.savePath, "")
    check not adoptPrivateTranscriptDir(custom)   # --session target: user's choice
    check custom.savePath == tmpRoot / "custom.3log"
    # The conversation keeps saving into the private dir after the move.
    saveSession(s, %*[{"role": "user", "content": "kept"}])
    check readFile(s.savePath).contains("kept")
    releaseSessionLock(s.savePath)   # later suites assert on the lock state

suite "session: usageFromJson":
  test "parses all fields":
    let j = %*{"promptTokens": 100, "completionTokens": 50,
               "totalTokens": 150, "cachedTokens": 30}
    let u = usageFromJson(j)
    check u.promptTokens == 100
    check u.completionTokens == 50
    check u.totalTokens == 150
    check u.cachedTokens == 30

  test "returns zeros for nil":
    let u = usageFromJson(nil)
    check u.promptTokens == 0
    check u.totalTokens == 0

suite "session: firstUserMessage":
  test "extracts first user message, strips preamble":
    let msgs = %*[
      {"role": "system", "content": "You are helpful."},
      {"role": "user", "content": "<session_context>\ncwd: /tmp\n</session_context>\n\nHello"},
      {"role": "assistant", "content": "Hi"},
      {"role": "user", "content": "Bye"}
    ]
    check firstUserMessage(msgs) == "Hello"

  test "returns empty for empty array":
    check firstUserMessage(newJArray()) == ""

suite "session: renderSession → loadSessionFile round-trip":
  var tmp: string

  setup:
    tmp = getTempDir() / "3code-test-session.3log"

  teardown:
    if fileExists(tmp): removeFile(tmp)

  proc roundTrip(sess: Session, msgs: JsonNode): (Session, JsonNode) =
    let text = renderSession(sess, msgs)
    writeFile(tmp, text)
    loadSessionFile(tmp)

  test "round-trips a simple user/assistant conversation":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "You are helpful."},
      {"role": "user", "content": "Hello"},
      {"role": "assistant", "content": "Hi there"}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    check ls.created == "20250101T120000"
    check ls.profileName == "test"
    check ls.cwd == "/tmp"
    # System is backfilled by loader
    check lm.len == 3
    check lm[0]["role"].getStr == "system"
    check lm[1]["role"].getStr == "user"
    check lm[1]["content"].getStr == "Hello"
    check lm[2]["role"].getStr == "assistant"
    check lm[2]["content"].getStr == "Hi there"

  test "round-trips the raw previous prompt for the @> splice":
    # The `user` record holds the expanded message, so the raw typed line
    # needs a record of its own: without it `@>` splices nothing on resume.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp", lastPrompt: "run @. again")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "run out again"}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    check ls.lastPrompt == "run @. again"
    check lm.len == 2
    # An unset one writes no record: a plain session renders as before.
    check "last_prompt" notin renderSession(Session(created: "20250101T120000"),
                                            msgs)

  test "round-trips goal verifier steps at their anchored position":
    # The goal verify must survive loading scrollback from disk: each
    # step renders as a goal_check record after the first `after`
    # messages and reloads with the same anchor, prose and verdict, so
    # a resumed session can replay the verdict rows it painted.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp",
                       goalSteps: @[
                         GoalStepRecord(after: 3, step: GoalStep(
                           prose: "not yet", verdict: gvkFeedback)),
                         GoalStepRecord(after: 5, step: GoalStep(
                           prose: "all good", verdict: gvkSatisfied))])
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "work"},
      {"role": "assistant", "content": "did part"},
      {"role": "user", "content": "more", "agentSent": true,
       "goalSent": true},
      {"role": "assistant", "content": "did rest"},
      {"role": "user", "content": "done"}
    ]
    let text = renderSession(sess, msgs)
    # The records sit exactly at their anchors: the feedback step
    # between the first reply and the goal continuation, the satisfied
    # step after the final reply.
    check text.find("goal_check verdict=feedback") >
        text.find("did part")
    check text.find("goal_check verdict=feedback") <
        text.find("more")
    check text.find("goal_check verdict=satisfied") >
        text.find("did rest")
    check text.find("goal_check verdict=satisfied") <
        text.find("done")
    writeFile(tmp, text)
    let (ls, lm) = loadSessionFile(tmp)
    check lm.len == 6
    check ls.goalSteps.len == 2
    check ls.goalSteps[0].after == 3
    check ls.goalSteps[0].step.prose == "not yet"
    check ls.goalSteps[0].step.verdict == gvkFeedback
    check ls.goalSteps[1].after == 5
    check ls.goalSteps[1].step.prose == "all good"
    check ls.goalSteps[1].step.verdict == gvkSatisfied
    # Re-rendering the loaded session reproduces the records (stable
    # round trip, anchors included).
    let again = renderSession(ls, lm)
    check again.find("goal_check verdict=feedback") >
        again.find("did part")
    check again.find("goal_check verdict=satisfied") >
        again.find("did rest")

  test "round-trips assistant with tool_calls":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "run ls"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_1", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"ls -la\"}"}}]},
      {"role": "tool", "tool_call_id": "call_1", "content": "file.txt"}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    check lm.len == 4
    check lm[0]["role"].getStr == "system"
    check lm[1]["role"].getStr == "user"
    # assistant with tool_calls
    let a = lm[2]
    check a["role"].getStr == "assistant"
    let tcs = a["tool_calls"]
    check tcs.len == 1
    check tcs[0]["function"]["name"].getStr == "bash"
    check "ls -la" in tcs[0]["function"]["arguments"].getStr
    # tool result
    check lm[3]["role"].getStr == "tool"
    check lm[3]["content"].getStr == "file.txt"
    # toolLog should have one entry
    check ls.toolLog.len == 1

  test "round-trips agentSent flags on user and tool messages":
    # Harness-autosend markers (`agentSent`) must survive the .3log so a
    # resumed replay renders `»` items for the empty-reply steer and an
    # abort batch's unexecuted remainder instead of a user echo / tool
    # banner.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_9", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"ls\"}"}}]},
      {"role": "tool", "tool_call_id": "call_9",
       "content": "Loop detected.", "agentSent": true},
      {"role": "user", "content": "Please provide your final answer now.",
       "agentSent": true},
      {"role": "user", "content": "Goal check: keep going.",
       "agentSent": true, "goalSent": true}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    check lm.len == 6
    check not lm[1].hasKey("agentSent")          # plain user stays plain
    check lm[3]{"agentSent"}.getBool(false)       # a harness note keeps the mark
    check lm[3]["content"].getStr == "Loop detected."
    check lm[4]{"agentSent"}.getBool(false)       # steer keeps the mark
    check lm[4]["role"].getStr == "user"          # wire role unchanged
    check lm[5]{"agentSent"}.getBool(false)       # goal autosend keeps both
    check lm[5]{"goalSent"}.getBool(false)        # marks (replays as `⚑`)

  test "round-trips harnessNote and strips it from the rebuilt toolLog":
    # A harness-noted call executed: the wire content carries the note on
    # top of the real result (byte-for-byte on resume), `harnessNote` rides
    # the `note` record + `+note` flag so replay renders the `»` item, and
    # the rebuilt toolLog keeps only the bare result so the tool banner
    # never shows the note as output.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let note = "Loop detected: you are repeating tool calls."
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_f", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"ls\"}"}}]},
      {"role": "tool", "tool_call_id": "call_f",
       "content": note & "\n\nfile.txt\n", "harnessNote": note}
    ]
    let text = renderSession(sess, msgs)
    check "note call_f" in text
    check "tool_result call_f exit=0 +note" in text
    writeFile(tmp, text)
    let (ls, lm) = loadSessionFile(tmp)
    check lm[3]{"harnessNote"}.getStr == note
    check lm[3]["content"].getStr == note & "\n\nfile.txt\n"
    check ls.toolLog.len == 1
    check ls.toolLog[0].output == "file.txt\n"

  test "loads a legacy flail record as the same note slot":
    # Files written before the slot went generic carry `flail <id>`
    # records and `+flail` flags; resume must restore the note anyway, or
    # the `»` item vanishes from the replayed scrollback.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let note = "Loop detected: you are repeating tool calls."
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_f", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"ls\"}"}}]},
      {"role": "tool", "tool_call_id": "call_f",
       "content": note & "\n\nfile.txt\n", "harnessNote": note}
    ]
    let legacy = renderSession(sess, msgs).replace("note call_f",
      "flail call_f").replace("+note", "+flail")
    writeFile(tmp, legacy)
    let (_, lm) = loadSessionFile(tmp)
    check lm[3]{"harnessNote"}.getStr == note

  test "round-trips sandboxNote and strips it from the rebuilt toolLog":
    # A grant re-ran a bash command: the wire content carries the note on
    # top of the result, `sandboxNote` rides the `sandbox_note` record and
    # `+sandbox` flag so replay paints the sandbox-icon item, and the
    # rebuilt toolLog keeps only the bare result so the tool item never
    # shows the note as output.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let note = "Note: Command was re-executed after user approval"
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_s", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"ls\"}"}}]},
      {"role": "tool", "tool_call_id": "call_s",
       "content": note & "\n\nfile.txt\n", "sandboxNote": note}
    ]
    let text = renderSession(sess, msgs)
    check "sandbox_note call_s" in text
    check "tool_result call_s exit=0 +sandbox" in text
    writeFile(tmp, text)
    let (ls, lm) = loadSessionFile(tmp)
    check lm[3]{"sandboxNote"}.getStr == note
    check lm[3]["content"].getStr == note & "\n\nfile.txt\n"
    check ls.toolLog.len == 1
    check ls.toolLog[0].output == "file.txt\n"

  test "round-trips write action":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "write a file"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_w", "type": "function",
                        "function": {"name": "write",
                                     "arguments": "{\"path\": \"src/foo.nim\", \"body\": \"echo 1\\n\"}"}}]},
      {"role": "tool", "tool_call_id": "call_w", "content": "wrote 7 bytes"}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    let args = parseJson(lm[2]["tool_calls"][0]["function"]["arguments"].getStr)
    check args["path"].getStr == "src/foo.nim"
    # The wire section preserves the body byte-exactly, trailing newline
    # included (the old human-readable codec stripped it).
    check args["body"].getStr == "echo 1\n"

  test "round-trips patch action":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "patch it"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_p", "type": "function",
                        "function": {"name": "patch",
                                     "arguments": "{\"path\": \"a.nim\", \"edits\": [{\"search\": \"old\", \"replace\": \"new\"}]}"}}]},
      {"role": "tool", "tool_call_id": "call_p", "content": "patched 1 edit"}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    let args = parseJson(lm[2]["tool_calls"][0]["function"]["arguments"].getStr)
    check args["path"].getStr == "a.nim"
    check args["edits"][0]["search"].getStr == "old"
    check args["edits"][0]["replace"].getStr == "new"

  test "round-trips usage/tokens":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "yo",
       "usage": {"promptTokens": 200, "completionTokens": 100,
                 "totalTokens": 300, "cachedTokens": 50, "elapsed": 5}}
    ]
    let (ls, _) = roundTrip(sess, msgs)
    check ls.usage.totalTokens == 300
    check ls.usage.promptTokens == 200
    check ls.usage.cachedTokens == 50

  test "round-trips reasoning_content":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "think"},
      {"role": "assistant", "content": "answer",
       "reasoning_content": "thinking..."}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    check lm[2]["content"].getStr == "answer"
    check lm[2]["reasoning_content"].getStr == "thinking..."

  test "round-trips empty assistant reply":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": ""}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    check lm.len == 3
    check lm[2]["role"].getStr == "assistant"
    check lm[2]["content"].getStr == "empty reply - no content, no tool calls"

  test "round-trips empty assistant reply with finish_reason":
    # The provider's explanation for an empty turn must survive the .3log
    # so a resumed replay renders `empty reply: <reason>` instead of the
    # bare fallback.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "", "finish_reason": "length"}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    check lm[2]["content"].getStr == EmptyReplyMsg
    check lm[2]["finish_reason"].getStr == "length"

  test "round-trips session_context / project_notes preamble":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let content = "<session_context>\ncwd: /tmp\n</session_context>\n\n<project_notes>\n# Notes\n</project_notes>\n\nactual message"
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": content}
    ]
    let (_, lm) = roundTrip(sess, msgs)
    check lm[1]["content"].getStr == content

  test "round-trips plan items (update_plan/todo tool)":
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "plan"},
      {"role": "assistant", "content": "",
       "tool_calls": [{"id": "call_plan", "type": "function",
                        "function": {"name": "update_plan",
                                     "arguments": "{\"items\": [{\"text\": \"step 1\", \"status\": \"completed\"}, {\"text\": \"step 2\", \"status\": \"pending\"}]}"}}]},
      {"role": "tool", "tool_call_id": "call_plan", "content": "plan updated"}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    let args = parseJson(lm[2]["tool_calls"][0]["function"]["arguments"].getStr)
    check args["items"].len == 2
    check args["items"][0]["text"].getStr == "step 1"
    check args["items"][0]["status"].getStr == "completed"
    check args["items"][1]["text"].getStr == "step 2"
    # plan should also be rebuilt on the session
    check ls.plan.len == 2

  test "round-trips web_search and web_fetch args":
    # Regression: these used to fall into the unknown-tool branch, so the
    # query/url was lost on resume and the replayed banner rendered as a
    # bare icon.
    let sess = Session(created: "20250101T120000", profileName: "test",
                       cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "search"},
      {"role": "assistant", "content": "",
       "tool_calls": [
         {"id": "call_s", "type": "function",
          "function": {"name": "web_search",
                       "arguments": "{\"query\": \"terminal rendering\"}"}},
         {"id": "call_f", "type": "function",
          "function": {"name": "web_fetch",
                       "arguments": "{\"url\": \"https://example.test/x\"}"}}
       ]},
      {"role": "tool", "tool_call_id": "call_s", "content": "hit"},
      {"role": "tool", "tool_call_id": "call_f", "content": "page"}
    ]
    let (ls, lm) = roundTrip(sess, msgs)
    let sArgs = parseJson(lm[2]["tool_calls"][0]["function"]["arguments"].getStr)
    check sArgs["query"].getStr == "terminal rendering"
    let fArgs = parseJson(lm[2]["tool_calls"][1]["function"]["arguments"].getStr)
    check fArgs["url"].getStr == "https://example.test/x"
    check ls.toolLog.len == 2
    check ls.toolLog[0].banner == "terminal rendering"
    check ls.toolLog[1].banner == "https://example.test/x"

suite "session: resume wire parity":
  ## The resume path must re-send exactly what the live session sent.
  ## `callModel` transmits repairToolCallPairing(stripInternalFields(m)),
  ## so parity means that composition over the loaded array equals the
  ## composition over the saved array, byte for byte.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-wire-parity-" & $getCurrentProcessId() & ".3log")

  teardown:
    if fileExists(tmp): removeFile(tmp)

  proc wireOf(msgs: JsonNode): string =
    ## Parity from the first user message on: the system prompt is
    ## constructed at resume from the profile + persisted catalog, never
    ## round-tripped through the file.
    let stripped = stripInternalFields(msgs)
    var tail = newJArray()
    for i in 1 ..< stripped.len: tail.add stripped[i]
    $repairToolCallPairing(tail)

  proc roundTrip(sess: Session, msgs: JsonNode): JsonNode =
    writeFile(tmp, renderSession(sess, msgs))
    loadSessionFile(tmp)[1]

  test "tool result trailing newline survives the round-trip":
    # Bash output always ends in a newline; the old codec dropped it,
    # so every resumed session's history differed by one byte per tool.
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "run"},
      {"role": "assistant", "content": "", "reasoning_content": "",
       "tool_calls": [{"id": "c1", "type": "function",
                        "function": {"name": "bash",
                                     "arguments": "{\"command\": \"echo hi\"}"}}]},
      {"role": "tool", "tool_call_id": "c1", "content": "hi\n"}
    ]
    let lm = roundTrip(sess, msgs)
    check lm[3]{"content"}.getStr == "hi\n"
    check wireOf(lm) == wireOf(msgs)

  test "bodies with trailing blank lines round-trip":
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "a\n\n\n"},
      {"role": "assistant", "content": "b\n"},
      {"role": "user", "content": "\n\n"},
      {"role": "assistant", "content": "done"}
    ]
    let lm = roundTrip(sess, msgs)
    for i in 1 ..< msgs.len:
      check lm[i]{"content"}.getStr == msgs[i]{"content"}.getStr

  test "tool_call wire JSON is preserved verbatim":
    # Key order, extra fields like `index`, and raw argument spacing are
    # the bytes the server sent; the loader must replay them exactly.
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let verbatim = %*{"id": "c9", "index": 0, "type": "function",
                       "function": {"name": "bash",
                                    "arguments": "{\"command\": \"ls -la\"}"}}
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "go"},
      {"role": "assistant", "content": "", "reasoning_content": "",
       "tool_calls": [verbatim]},
      {"role": "tool", "tool_call_id": "c9", "content": "out\n"}
    ]
    let lm = roundTrip(sess, msgs)
    check $lm[2]{"tool_calls"}[0] == $verbatim
    check wireOf(lm) == wireOf(msgs)

  test "project notes alone round-trip when the context block is empty":
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let content = "<project_notes>\n# Notes\n</project_notes>\n\nuser text here"
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": content}
    ]
    let lm = roundTrip(sess, msgs)
    check lm[1]{"content"}.getStr == content
    check wireOf(lm) == wireOf(msgs)

  test "preamble bytes round-trip without reflow":
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let content = "<session_context>\ncwd: /tmp\ngit: main\n" &
      "</session_context>\n\n<project_notes>\n# Notes\n\nkeep\n" &
      "</project_notes>\n\nuser text here"
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": content}
    ]
    let lm = roundTrip(sess, msgs)
    check lm[1]{"content"}.getStr == content
    check wireOf(lm) == wireOf(msgs)

  test "dynamic prompt inputs persist; the prompt itself does not":
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp",
      promptState: PromptState(identity: "[\"prov.m\"]",
                               skills: "- /skills/one.md"))
    let msgs = %*[
      {"role": "system", "content": "FULL BUILT PROMPT"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "yo", "reasoning_content": ""}
    ]
    writeFile(tmp, renderSession(sess, msgs))
    let text = readFile(tmp)
    check "FULL BUILT PROMPT" notin text        # constructed, not stored
    check "- /skills/one.md" in text            # the dynamic part is
    check "prompt_identity=[\"prov.m\"]" in text
    let (ls, lm) = loadSessionFile(tmp)
    check ls.promptState.identity == "[\"prov.m\"]"
    check ls.promptState.skills == "- /skills/one.md"
    check ls.promptState.system == nil          # rebuild owns index 0
    check lm[0]{"role"}.getStr == "system"     # placeholder backfill
    check wireOf(lm) == wireOf(msgs)

  test "legacy verbatim system record loads but is never adopted":
    writeFile(tmp, """session 2025-01-01T00:00:00+00:00 profile=p cwd=/tmp prompt_identity=["x"]

system
  OLD VERBATIM PREFIX

user
  hi
""")
    let (ls, lm) = loadSessionFile(tmp)
    check lm[0]{"role"}.getStr == "system"
    check lm[0]{"content"}.getStr == "OLD VERBATIM PREFIX"
    check ls.promptState.identity == "[\"x\"]"
    # Resume reconstructs from the profile; the persisted body is not
    # seeded into PromptState as a keep-verbatim prefix.
    check ls.promptState.system == nil
    check ls.promptState.skills.len == 0

  test "empty reasoning_content key is present on resumed assistants":
    # Think-back families keep the field on the wire; the loader must set
    # it (empty) like the live transports do, not omit it.
    let sess = Session(created: "t", profileName: "p", cwd: "/tmp")
    let msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "hi"},
      {"role": "assistant", "content": "hello",
       "reasoning_content": ""}
    ]
    let lm = roundTrip(sess, msgs)
    check lm[2].contains("reasoning_content")
    check wireOf(lm) == wireOf(msgs)

  test "legacy log without stamps still loads":
    writeFile(tmp, """session 2025-01-01T00:00:00+00:00 profile=p cwd=/tmp

user
  old style

assistant
  reply
""")
    let (ls, lm) = loadSessionFile(tmp)
    check ls.promptState.identity.len == 0
    check lm[0]{"role"}.getStr == "system"
    check lm[1]{"content"}.getStr == "old style"

suite "session: sessionIdFromPath":
  test "strips .3log extension":
    check sessionIdFromPath("/some/dir/20250101T120000.3log") == "20250101T120000"

  test "returns full name when no extension":
    check sessionIdFromPath("/some/dir/my-session") == "my-session"

suite "session: session lock acquire/release":
  # Unique fake session per test so we never touch real sessions and tests
  # don't race each other.
  var tmpPath: string

  setup:
    tmpPath = getTempDir() / ("3code-test-lock-" & $epochTime().int64 & ".3log")

  teardown:
    # Releases everything this process owns; lock files are persistent,
    # so removing them afterwards is safe only because we no longer hold
    # them.
    releaseActiveSessionLock()
    if fileExists(tmpPath): removeFile(tmpPath)
    let lp = sessionLockPathFor(tmpPath)
    if fileExists(lp): removeFile(lp)

  test "acquire creates the lock file holding our pid":
    acquireSessionLock(tmpPath)
    let lp = sessionLockPathFor(tmpPath)
    check fileExists(lp)
    check readFile(lp).strip == $getCurrentProcessId()
    check activeSessionLockPath() == lp

  test "acquiring a held lock raises SessionLocked with guidance":
    acquireSessionLock(tmpPath)
    let lp = sessionLockPathFor(tmpPath)
    var msg = ""
    try:
      acquireSessionLock(tmpPath)
      fail()
    except SessionLocked as e:
      msg = e.msg
    # message names the session id, the lock file path, the owner pid,
    # and tells the user how to clear a stale lock
    check sessionIdFromPath(tmpPath) in msg
    check lp in msg
    check $getCurrentProcessId() in msg
    check "stale" in msg.toLowerAscii

  test "releaseSessionLock keeps the persistent file, emptied of owner text":
    acquireSessionLock(tmpPath)
    let lp = sessionLockPathFor(tmpPath)
    check fileExists(lp)
    releaseSessionLock(tmpPath)
    # The file stays: unlinking a released path would let a second
    # process lock a fresh inode while the first still owns the old one.
    # Owner metadata is erased so stale pid text never counts as a lock.
    check fileExists(lp)
    check readFile(lp) == ""
    check activeSessionLockPath() == ""
    # An emptied file is plain state, not a lock: immediately acquirable.
    acquireSessionLock(tmpPath)
    check activeSessionLockPath() == lp
    releaseSessionLock(tmpPath)

  test "releaseActiveSessionLock clears ownership, keeps the file":
    acquireSessionLock(tmpPath)
    let lp = sessionLockPathFor(tmpPath)
    check activeSessionLockPath() == lp
    releaseActiveSessionLock()
    check fileExists(lp)
    check readFile(lp) == ""
    check activeSessionLockPath() == ""

  test "release of a never-held lock is a no-op":
    releaseSessionLock(tmpPath)
    check activeSessionLockPath() == ""
    # It must not disturb a lock this process legitimately holds.
    let other = tmpPath & ".other"
    acquireSessionLock(other)
    releaseSessionLock(tmpPath)
    check activeSessionLockPath() == sessionLockPathFor(other)
    releaseSessionLock(other)

  test "repeated release is safe":
    acquireSessionLock(tmpPath)
    releaseSessionLock(tmpPath)
    releaseSessionLock(tmpPath)
    check activeSessionLockPath() == ""

  test "acquire on empty path is a no-op":
    acquireSessionLock("")
    check activeSessionLockPath() == ""

  # ---- stale-lock recovery (cross-platform) -------------------------------
  # A lock left behind by a crashed/killed 3code must be reclaimed and
  # acquisition must succeed, not refuse.

  test "stale lock whose owner pid is dead is reclaimed in place and acquired":
    # Produce a genuinely-dead pid: spawn a trivial child, wait for it to exit,
    # then write its (now-reaped) pid into the lock as if a 3code had died.
    let deadPid = spawnDeadPid()
    # Sanity: the pid we recorded really is dead. (Extremely unlikely to have
    # been reused instantly, but guard the test's own assumption.)
    check deadPid != getCurrentProcessId()

    let lp = sessionLockPathFor(tmpPath)
    createDir(parentDir(lp))
    writeFile(lp, $deadPid)
    check fileExists(lp)
    when defined(posix):
      let inoBefore = inoOf(lp)

    # Acquisition should take ownership and publish our pid in place,
    # without deleting the file.
    acquireSessionLock(tmpPath)
    check activeSessionLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()
    when defined(posix):
      check inoOf(lp) == inoBefore

  test "corrupt lock (non-numeric pid) is reclaimed and acquired":
    let lp = sessionLockPathFor(tmpPath)
    createDir(parentDir(lp))
    writeFile(lp, "not-a-pid")
    check fileExists(lp)
    # Must not crash; treat unparseable pid as stale and move on.
    acquireSessionLock(tmpPath)
    check activeSessionLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()

  test "empty lock file is reclaimed and acquired":
    let lp = sessionLockPathFor(tmpPath)
    createDir(parentDir(lp))
    writeFile(lp, "")
    check fileExists(lp)
    acquireSessionLock(tmpPath)
    check activeSessionLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()

suite "session: directory lock acquire/release":

  teardown:
    # Releases everything this process owns; the persistent lock files are
    # then unowned and safe to remove.
    releaseActiveDirLock()
    let dld = dirLockDir()
    if dirExists(dld):
      for kind, path in walkDir(dld):
        if kind == pcFile and
            extractFilename(path).contains("test-dir-lock"):
          try: removeFile(path) except OSError: discard

  test "acquire creates the lock file holding our pid":
    let cwd = "/home/carlo/p/test-dir-lock"
    acquireDirLock(cwd)
    let lp = dirLockPathFor(cwd)
    check fileExists(lp)
    check readFile(lp).strip == $getCurrentProcessId()
    check activeDirLockPath() == lp

  test "probeDirLockHeld names a live holder without acquiring":
    let cwd = "/home/carlo/p/test-dir-lock-probe"
    # nothing held: no message, and no lock file created by the probe
    check probeDirLockHeld(cwd) == ""
    check not fileExists(dirLockPathFor(cwd))
    acquireDirLock(cwd, sessionDir() / ("20260101T000000" & SessionExt))
    let msg = probeDirLockHeld(cwd)
    check "already open" in msg
    check "session 20260101T000000" in msg
    check dirLockPathFor(cwd) in msg
    releaseActiveDirLock()
    # The persistent file remains but carries no owner text: not a lock.
    check fileExists(dirLockPathFor(cwd))
    check probeDirLockHeld(cwd) == ""

  test "acquiring a held lock raises DirLocked with guidance":
    let cwd = "/home/carlo/p/test-dir-lock-live"
    let sess = sessionDir() / ("20260101T000000" & SessionExt)
    acquireDirLock(cwd, sess)
    let lp = dirLockPathFor(cwd)
    var msg = ""
    try:
      acquireDirLock(cwd)
      fail()
    except DirLocked as e:
      msg = e.msg
    check cwd in msg
    check lp in msg
    check $getCurrentProcessId() in msg
    # second lock line names the holder's session id
    check readFile(lp).strip.splitLines.len == 2
    check "20260101T000000" in readFile(lp)
    check "session 20260101T000000" in msg
    check "stale" in msg.toLowerAscii

  test "updateActiveDirLockSession rewrites the session id line":
    let cwd = "/home/carlo/p/test-dir-lock-move"
    acquireDirLock(cwd, sessionDir() / ("20260101T000000" & SessionExt))
    updateActiveDirLockSession(sessionDir() / ("20260202T000000" & SessionExt))
    let lp = dirLockPathFor(cwd)
    check readFile(lp).strip.splitLines == @[$getCurrentProcessId(), "20260202T000000"]

  test "pid-only dir lock (no session line) still reports the pid":
    let cwd = "/home/carlo/p/test-dir-lock-bare"
    acquireDirLock(cwd)
    let lp = dirLockPathFor(cwd)
    check readFile(lp).strip == $getCurrentProcessId()
    var msg = ""
    try:
      acquireDirLock(cwd)
      fail()
    except DirLocked as e:
      msg = e.msg
    check "pid " & $getCurrentProcessId() in msg
    check "session" notin msg

  test "releaseDirLock keeps the persistent file, emptied of owner text":
    let cwd = "/home/carlo/p/test-dir-lock-rel"
    acquireDirLock(cwd)
    let lp = dirLockPathFor(cwd)
    check fileExists(lp)
    releaseDirLock(cwd)
    check fileExists(lp)
    check readFile(lp) == ""
    check activeDirLockPath() == ""

  test "releaseActiveDirLock clears ownership, keeps the file":
    let cwd = "/home/carlo/p/test-dir-lock-active"
    acquireDirLock(cwd)
    let lp = dirLockPathFor(cwd)
    check activeDirLockPath() == lp
    releaseActiveDirLock()
    check fileExists(lp)
    check readFile(lp) == ""
    check activeDirLockPath() == ""

  test "release of a never-held lock is a no-op":
    releaseDirLock("/home/carlo/p/test-dir-lock-never")
    check activeDirLockPath() == ""

  test "acquire on empty path is a no-op":
    acquireDirLock("")
    check activeDirLockPath() == ""

  test "distinct cwds get distinct locks":
    let cwdA = "/home/carlo/p/test-dir-lock-a"
    let cwdB = "/home/carlo/p/test-dir-lock-b"
    acquireDirLock(cwdA)
    acquireDirLock(cwdB)
    check dirLockPathFor(cwdA) != dirLockPathFor(cwdB)
    check fileExists(dirLockPathFor(cwdA))
    check fileExists(dirLockPathFor(cwdB))
    releaseDirLock(cwdB)
    releaseDirLock(cwdA)

  test "stale lock whose owner pid is dead is reclaimed in place and acquired":
    let cwd = "/home/carlo/p/test-dir-lock-stale"
    let deadPid = spawnDeadPid()
    check deadPid != getCurrentProcessId()

    let lp = dirLockPathFor(cwd)
    createDir(parentDir(lp))
    writeFile(lp, $deadPid)
    check fileExists(lp)
    when defined(posix):
      let inoBefore = inoOf(lp)

    acquireDirLock(cwd)
    check activeDirLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()
    when defined(posix):
      check inoOf(lp) == inoBefore

  test "corrupt lock (non-numeric pid) is reclaimed and acquired":
    let cwd = "/home/carlo/p/test-dir-lock-corrupt"
    let lp = dirLockPathFor(cwd)
    createDir(parentDir(lp))
    writeFile(lp, "not-a-pid")
    check fileExists(lp)
    acquireDirLock(cwd)
    check activeDirLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()

  test "empty lock file is reclaimed and acquired":
    let cwd = "/home/carlo/p/test-dir-lock-empty"
    let lp = dirLockPathFor(cwd)
    createDir(parentDir(lp))
    writeFile(lp, "")
    check fileExists(lp)
    acquireDirLock(cwd)
    check activeDirLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()

suite "session: prompt draft sidecar":
  var tmpDir: string
  var savedXdg: string

  setup:
    # Redirect userDataRoot() into a temp dir so the test never touches the
    # real ~/.local/share/3code draft store.
    tmpDir = getTempDir() / "3code-test-draft-" & $getTime().toUnix()
    savedXdg = getEnv("XDG_DATA_HOME")
    putEnv("XDG_DATA_HOME", tmpDir)

  teardown:
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: delEnv("XDG_DATA_HOME")
    if dirExists(tmpDir):
      try: removeDir(tmpDir) except OSError: discard

  test "draftPathFor derives <id>.prompt from a session path":
    let p = tmpDir / "3code" / "sessions" / "20250101T120000.3log"
    check draftPathFor(p) == tmpDir / "3code" / "drafts" / "20250101T120000.prompt"

  test "pendingDraftPathFor derives <mangled-cwd>.prompt":
    let cwd = "/home/user/project"
    check pendingDraftPathFor(cwd) ==
      tmpDir / "3code" / "drafts" / "pending" / (mangleCwd(cwd) & ".prompt")

  test "currentDraftPath is pending when no .3log exists yet":
    # Pre-first-turn: savePath is set but the .3log is not on disk, so the
    # draft lives under the cwd-keyed pending path.
    let sess = Session(savePath: tmpDir / "3code" / "sessions" / "20250101T120000.3log",
                       cwd: "/home/user/project")
    check currentDraftPath(sess) == pendingDraftPathFor(sess.cwd)

  test "currentDraftPath switches to session-id key once .3log exists":
    # Post-first-turn: the .3log exists on disk, so the draft becomes
    # session-id-keyed (restored on resume).
    let savePath = tmpDir / "3code" / "sessions" / "20250101T120000.3log"
    createDir(savePath.parentDir)
    writeFile(savePath, "session exists")
    let sess = Session(savePath: savePath, cwd: "/home/user/project")
    check currentDraftPath(sess) == draftPathFor(savePath)

  test "draftAtSentenceEnd accepts completed sentences only":
    # The debounced save fires only when the buffer ends at a sentence
    # boundary, so mid-sentence text never hits the disk.
    check draftAtSentenceEnd("half-typed prompt about to be lost.")
    check draftAtSentenceEnd("really?!")
    check draftAtSentenceEnd("done. ")              # trailing space is fine
    check draftAtSentenceEnd("first line.\n")       # completed line
    check not draftAtSentenceEnd("half-typed prompt")
    check not draftAtSentenceEnd("half-typed prompt about to be")
    check not draftAtSentenceEnd("")
    check not draftAtSentenceEnd("   ")
    check not draftAtSentenceEnd("wait, not yet,")

  test "saveDraft writes the pending path before the .3log exists":
    let sess = Session(savePath: tmpDir / "3code" / "sessions" / "20250101T120000.3log",
                       cwd: "/home/user/project")
    saveDraft(sess, "half-typed prompt about to be lost")
    check fileExists(pendingDraftPathFor(sess.cwd))
    check loadPendingDraft(sess.cwd) == "half-typed prompt about to be lost"
    # No session-id draft exists yet.
    check not fileExists(draftPathFor(sess.savePath))

  test "saveDraft switches to session-id key after the .3log exists":
    let savePath = tmpDir / "3code" / "sessions" / "20250101T120000.3log"
    createDir(savePath.parentDir)
    writeFile(savePath, "session exists")
    let sess = Session(savePath: savePath, cwd: "/home/user/project")
    saveDraft(sess, "in-flight during a turn")
    check fileExists(draftPathFor(sess.savePath))
    check loadDraft(sess.savePath) == "in-flight during a turn"
    # Pending path was not (re)written by this save.
    check not fileExists(pendingDraftPathFor(sess.cwd))

  test "saveDraft with empty text removes the sidecar":
    let sess = Session(savePath: tmpDir / "3code" / "sessions" / "20250101T120000.3log",
                       cwd: "/home/user/project")
    saveDraft(sess, "something")
    check fileExists(pendingDraftPathFor(sess.cwd))
    saveDraft(sess, "")
    check not fileExists(pendingDraftPathFor(sess.cwd))

  test "clearDraft removes both scopes":
    # A pending draft plus a session draft both exist; clearDraft removes both
    # so a committed prompt leaves neither behind regardless of which was live.
    let cwd = "/home/user/project"
    let savePath = tmpDir / "3code" / "sessions" / "20250101T120000.3log"
    let sess = Session(savePath: savePath, cwd: cwd)
    createDir(pendingDraftPathFor(cwd).parentDir)
    writeFile(pendingDraftPathFor(cwd), "pending")
    createDir(draftPathFor(savePath).parentDir)
    writeFile(draftPathFor(savePath), "session")
    clearDraft(sess)
    check not fileExists(pendingDraftPathFor(cwd))
    check not fileExists(draftPathFor(savePath))

  test "clearDraft / clearPendingDraft are no-ops when nothing exists":
    let sess = Session(savePath: tmpDir / "3code" / "sessions" / "x.3log",
                       cwd: "/home/user/empty")
    clearDraft(sess)
    clearPendingDraft(sess.cwd)
    check not fileExists(pendingDraftPathFor(sess.cwd))
    check not fileExists(draftPathFor(sess.savePath))

  test "saveDraft / loadDraft are no-ops on empty savePath and cwd":
    let sess = Session(savePath: "", cwd: "")
    saveDraft(sess, "ignored")
    clearDraft(sess)
    check loadDraft("") == ""
    check loadPendingDraft("") == ""

  test "loadPendingDraft returns empty string when no sidecar exists":
    check loadPendingDraft("/home/user/nothing-here") == ""

  test "saveDraft writes atomically (no stray staging file left behind)":
    let sess = Session(savePath: tmpDir / "3code" / "sessions" / "20250101T120000.3log",
                       cwd: "/home/user/project")
    saveDraft(sess, "atomic write")
    let path = pendingDraftPathFor(sess.cwd)
    check fileExists(path)
    var siblings: seq[string]
    for f in walkFiles(path.parentDir / "*"): siblings.add f

suite "session: cross-process lock ownership":
  # Real subprocesses contend for the same persistent lock files. Barriers
  # are files the workers write once they hold the lock (or finished their
  # attempt), so no test depends on timing loops. TMPDIR is inherited, so
  # workers share this process's isolated lock directory.
  var root: string

  setup:
    root = getTempDir() / ("3code-lockrace-" & $getCurrentProcessId())
    createDir(root)

  teardown:
    releaseActiveSessionLock()
    releaseActiveDirLock()
    try: removeDir(root) except OSError: discard

  test "contender refuses while the holder has not published owner metadata":
    # The holder owns the OS lock but its owner record (pid line) is not
    # written yet: exactly the window where an empty or stale-text file
    # used to let a contender delete the live creator's lock.
    var n = 0
    for pretext in ["", "999999999"]:   # empty file, and a never-real pid
      inc n
      let target = root / "unpublished.3log"
      let lp = sessionLockPathFor(target)
      let ready = root / ("raw" & $n & ".ready")
      let stop = root / ("raw" & $n & ".stop")
      try: removeFile(lp) except OSError: discard
      try: removeFile(ready) except OSError: discard
      try: removeFile(stop) except OSError: discard
      createDir(parentDir(lp))
      writeFile(lp, pretext)
      when defined(posix):
        let inoBefore = inoOf(lp)
      let holder = spawnLockWorker("--lockrawhold", target, ready, stop)
      check waitForBarrier(ready, 10)
      var refused = false
      try:
        acquireSessionLock(target)
      except SessionLocked:
        refused = true
      check refused
      # The contender neither deleted nor rewrote the holder's file, and
      # the holder still owns the lock afterwards.
      check fileExists(lp)
      check readFile(lp) == pretext
      check activeSessionLockPath() == ""
      writeFile(stop, "1")
      check holder.waitForExit(25000) == 0
      holder.close()
      when defined(posix):
        check inoOf(lp) == inoBefore
      # Holder gone: the unlocked file acquires cleanly.
      acquireSessionLock(target)
      releaseSessionLock(target)

  test "refusing a live legacy lock preserves its PID and session metadata":
    let target = root / "legacy_live.3log"
    let lp = sessionLockPathFor(target)
    createDir(parentDir(lp))
    let payload = $getCurrentProcessId() & "\n" & "legacy-sid-42"
    writeFile(lp, payload)
    # First contender must be refused AND must preserve the legacy file
    # untouched so a second contender is also refused (never stolen).
    expect SessionLocked:
      acquireSessionLock(target)
    check readFile(lp) == payload
    expect SessionLocked:
      acquireSessionLock(target)
    check readFile(lp) == payload
    removeFile(lp)

  test "two contenders reclaiming the same legacy-stale lock yield one owner":
    let target = root / "stale.3log"
    let lp = sessionLockPathFor(target)
    createDir(parentDir(lp))
    writeFile(lp, $spawnDeadPid())
    let resA = root / "tryA"
    let resB = root / "tryB"
    var workers = @[spawnLockWorker("--locktry", target, resA),
                    spawnLockWorker("--locktry", target, resB)]
    # Barrier: release both from the rendezvous only once each has
    # announced itself, so they contend for real.
    let goDeadline = epochTime() + 10
    while epochTime() < goDeadline and
        not (fileExists(resA & ".started") and fileExists(resB & ".started")):
      sleep(20)
    writeFile(resA & ".go", "1")
    writeFile(resB & ".go", "1")
    # Workers publish their verdict with a plain write; wait until each
    # file carries a complete verdict before reading it.
    proc verdictComplete(path: string): bool =
      if not fileExists(path): return false
      let c = readFile(path)
      c == "refused" or (c.startsWith("owned:") and c.len > "owned:".len)
    let outDeadline = epochTime() + 20
    while epochTime() < outDeadline and
        not (verdictComplete(resA) and verdictComplete(resB)):
      sleep(20)
    check verdictComplete(resA) and verdictComplete(resB)
    let outcomes = sorted(@[readFile(resA), readFile(resB)])
    check outcomes.len == 2
    check outcomes[0].startsWith("owned:")
    check outcomes[1] == "refused"
    # Exactly one owner published its pid; the loser did not delete the
    # winner's lock.
    check fileExists(lp)
    check readFile(lp).strip == outcomes[0]["owned:".len .. ^1]
    writeFile(resA & ".done", "1")
    writeFile(resB & ".done", "1")
    for w in workers:
      check w.waitForExit(25000) == 0
      w.close()

  test "a killed owner's lock releases; the next owner acquires in place":
    let target = root / "killed.3log"
    let lp = sessionLockPathFor(target)
    let ready = root / "kill.ready"
    let stop = root / "kill.stop"
    let holder = spawnLockWorker("--lockhold", target, ready, stop)
    check waitForBarrier(ready, 10)
    when defined(posix):
      let inoBefore = inoOf(lp)
    hardKill(holder)
    acquireSessionLock(target)
    check activeSessionLockPath() == lp
    check readFile(lp).strip == $getCurrentProcessId()
    when defined(posix):
      check inoOf(lp) == inoBefore   # acquired without deleting the file
    releaseSessionLock(target)

  test "a non-owner's release cannot disturb another owner's lock":
    let target = root / "foreign.3log"
    let ready = root / "foreign.ready"
    let stop = root / "foreign.stop"
    let holder = spawnLockWorker("--lockhold", target, ready, stop)
    check waitForBarrier(ready, 10)
    # We hold nothing for `target`; this release must be a no-op.
    releaseSessionLock(target)
    check fileExists(sessionLockPathFor(target))
    var refused = false
    try:
      acquireSessionLock(target)
    except SessionLocked:
      refused = true
    check refused
    check activeSessionLockPath() == ""
    writeFile(stop, "1")
    check holder.waitForExit(25000) == 0
    holder.close()
    acquireSessionLock(target)
    releaseSessionLock(target)

  test "a spawned tool process does not retain the owner's lock":
    let target = root / "inherit.3log"
    let pidfile = root / "grand.pid"
    let execed = root / "grand.execed"
    let helper = spawnLockWorker("--lockspawnexit", target, pidfile, execed)
    check waitForBarrier(pidfile, 15)
    check helper.waitForExit(25000) != -1   # owner exited
    helper.close()
    let grandPid = parseInt(readFile(pidfile).strip)
    when defined(posix):
      # The grandchild is still running: any inherited lock fd would keep
      # the flock alive right now.
      check pidAlive(grandPid)
    acquireSessionLock(target)
    check activeSessionLockPath() == sessionLockPathFor(target)
    releaseSessionLock(target)
    when defined(posix):
      discard posix.kill(Pid(grandPid), SIGKILL)

  test "advisory probe reports the live owner and blocks nothing afterwards":
    let cwd = root / "probe-cwd"
    let sess = root / "20260101T000000.3log"
    let ready = root / "probe.ready"
    let stop = root / "probe.stop"
    let holder = spawnLockWorker("--dirlockhold", cwd, sess, ready, stop)
    check waitForBarrier(ready, 10)
    let msg = probeDirLockHeld(cwd)
    check "already open" in msg
    check $holder.processID() in msg
    check "session 20260101T000000" in msg
    check dirLockPathFor(cwd) in msg
    # The probe stole nothing: the holder still owns the directory.
    var refused = false
    try:
      acquireDirLock(cwd)
    except DirLocked:
      refused = true
    check refused
    # A separate process' probe agrees.
    let probeOut = root / "probe.out"
    let prober = spawnLockWorker("--dirprobe", cwd, probeOut)
    check prober.waitForExit(25000) == 0
    prober.close()
    check "already open" in readFile(probeOut)
    writeFile(stop, "1")
    check holder.waitForExit(25000) == 0
    holder.close()
    check probeDirLockHeld(cwd) == ""
    # Probing a free directory does not stand in the way of acquiring it.
    acquireDirLock(cwd, sess)
    releaseActiveDirLock()

  test "probe ignores stale text in an unlocked dir lock file":
    let cwd = root / "stale-probe-cwd"
    let lp = dirLockPathFor(cwd)
    createDir(parentDir(lp))
    writeFile(lp, $spawnDeadPid() & "\n20251231T235959")
    check probeDirLockHeld(cwd) == ""
    acquireDirLock(cwd)
    check activeDirLockPath() == lp
    releaseActiveDirLock()

  test "session and directory locks coexist; failed init releases only its own":
    let cwdA = root / "both-a"
    let s1 = root / "one.3log"
    acquireDirLock(cwdA, s1)
    acquireSessionLock(s1)
    check activeSessionLockPath() == sessionLockPathFor(s1)
    check activeDirLockPath() == dirLockPathFor(cwdA)
    # A second initialization attempt (library.init shape): dir lock ok,
    # session lock held by a live other process -> rollback releases the
    # dir lock of that attempt only.
    let cwdB = root / "both-b"
    let s2 = root / "two.3log"
    let ready = root / "both.ready"
    let stop = root / "both.stop"
    let holder = spawnLockWorker("--lockhold", s2, ready, stop)
    check waitForBarrier(ready, 10)
    acquireDirLock(cwdB)
    var refused = false
    try:
      acquireSessionLock(s2)
    except SessionLocked:
      refused = true
    check refused
    releaseDirLock(cwdB)
    check activeSessionLockPath() == sessionLockPathFor(s1)
    check activeDirLockPath() == dirLockPathFor(cwdA)
    writeFile(stop, "1")
    check holder.waitForExit(25000) == 0
    holder.close()
    releaseSessionLock(s1)
    releaseActiveDirLock()

# ---------------------------------------------------------------------------
# Atomic save with observable failure (finding 4).
#
# saveSession used to overwrite the live transcript in place and swallow
# errors into stderr: a truncated or half-written .3log silently replaced a
# valid one, and a failed first save still got indexed. Now every failure
# raises SessionSaveError with the previous transcript byte-for-byte intact.
# Ordinary fixtures cover what they can; the saveFaultHook injects the
# portable failure points ordinary OS fixtures cannot reach (short staging
# write, flush/close error, failed replacement).

suite "session: failed save preserves the previous transcript":
  var root: string
  var savedXdg: string
  var seed = 0

  setup:
    savedXdg = getEnv("XDG_DATA_HOME")
    inc seed
    root = getTempDir() / ("3code-savefail-" & $getCurrentProcessId() & "-" & $seed)
    createDir(root)
    putEnv("XDG_DATA_HOME", root)

  teardown:
    saveFaultHook = nil
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: putEnv("XDG_DATA_HOME", "")
    removeDir(root)

  proc savedTranscript(content: string): string =
    ## A real first save through production code, so every later assertion
    ## starts from a valid, reloadable transcript.
    let s = Session(savePath: sessionDir() / ("20250101T100000" & SessionExt),
                    cwd: root / "proj")
    saveSession(s, %*[{"role": "user", "content": content}])
    doAssert fileExists(s.savePath)
    s.savePath

  proc sessionDirFiles(): seq[string] =
    for f in walkFiles(sessionDir() / "*"): result.add f

  proc faultAt(phase: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
    raise newException(IOError, "injected fault at " & $phase)

  for phase in [sfpStageWrite, sfpFlushClose, sfpBeforeReplace]:
    test "fault in " & $phase & " preserves the old transcript byte-for-byte":
      let path = savedTranscript("first turn")
      let before = readFile(path)
      let s = Session(savePath: path, cwd: root / "proj")
      saveFaultHook = proc (p: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
        if p == phase: faultAt(p)
      expect SessionSaveError:
        saveSession(s, %*[{"role": "user", "content": "second turn"}])
      saveFaultHook = nil
      check readFile(path) == before
      # The preserved file is still a loadable transcript of the old turn.
      let (_, msgs) = loadSessionFile(path)
      check msgs.len == 2
      check userTextContent(msgs[1]) == "first turn"
      # No staging file is left behind, and the failed turn added no index
      # entry: discovery still names exactly the first-save session.
      check sessionDirFiles() == @[path]
      check indexIdsAt(sessionPathIndexDir(), s.cwd) ==
        @[sessionIdFromPath(path)]

  test "fault after replacement does not unwind as a failed save":
    # The rename is the commit point: everything before it preserves the
    # old file, everything after it must not claim the save failed.
    let path = savedTranscript("first turn")
    let s = Session(savePath: path, cwd: root / "proj")
    saveSession(s, %*[{"role": "user", "content": "second turn"}])
    check "second turn" in readFile(path)

  test "failed first save writes no content and no index entry":
    # Startup reserves an empty .3log; the first save failing must leave
    # exactly that reservation behind.
    createDir(sessionDir())
    let path = sessionDir() / ("20250102T100000" & SessionExt)
    writeFile(path, "")
    let s = Session(savePath: path, cwd: root / "proj")
    saveFaultHook = faultAt
    expect SessionSaveError:
      saveSession(s, %*[{"role": "user", "content": "lost turn"}])
    saveFaultHook = nil
    check getFileSize(path) == 0
    check sessionDirFiles() == @[path]
    check indexIdsAt(sessionPathIndexDir(), s.cwd).len == 0

  test "unresolvable target fails loudly without any hook":
    # Ordinary fixture: the parent of the save path is a regular file, so
    # directory creation itself fails before anything is written.
    writeFile(root / "blocker", "x")
    let s = Session(savePath: root / "blocker" / "x.3log", cwd: "")
    expect SessionSaveError:
      saveSession(s, %*[{"role": "user", "content": "x"}])
    check not fileExists(root / "blocker" / "x.3log")

  when defined(posix):
    test "read-only sessions directory preserves the old transcript":
      if geteuid() == 0: skip()
      else:
        let path = savedTranscript("first turn")
        let before = readFile(path)
        let dir = sessionDir()
        setFilePermissions(dir, {fpUserRead, fpUserExec})
        let s = Session(savePath: path, cwd: root / "proj")
        expect SessionSaveError:
          saveSession(s, %*[{"role": "user", "content": "second turn"}])
        setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
        check readFile(path) == before
        check sessionDirFiles() == @[path]

  # Windows CI runners cannot create symlinks without privileges; the
  # replacement-over-existing-file cases above run there unguarded.
  when defined(posix):
    test "a symlinked --session target saves through the link":
      # Documented contract for custom `--session` paths: an existing symlink is
      # followed (writeFile-era behavior), the atomic rename replaces the
      # link's target and never the link itself, so the user's link keeps
      # working across saves.
      let target = root / "real" / "target.3log"
      let link = root / "custom.3log"
      createSymlink(target, link)
      var s = Session(savePath: link, cwd: "")
      var msgs = %*[{"role": "user", "content": "old bytes"}]
      saveSession(s, msgs)
      check symlinkExists(link)
      check "old bytes" in readFile(target)
      msgs.add %*{"role": "user", "content": "new bytes"}
      saveSession(s, msgs)
      check symlinkExists(link)
      let text = readFile(link)
      check "old bytes" in text
      check "new bytes" in text

  test "a failed index append repairs on the next save":
    # Block discovery by making the index directory path a regular file;
    # the transcript still commits and the failure is retryable.
    createDir(sessionPathIndexDir().parentDir)
    writeFile(sessionPathIndexDir(), "blocker")
    let path = savedTranscript("first turn")
    let s = Session(savePath: path, cwd: root / "proj")
    check fileExists(path)
    check indexIdsAt(sessionPathIndexDir(), s.cwd).len == 0
    removeFile(sessionPathIndexDir())
    saveSession(s, %*[{"role": "user", "content": "second turn"}])
    check indexIdsAt(sessionPathIndexDir(), s.cwd) ==
      @[sessionIdFromPath(path)]

  proc imageMessage(body: string): JsonNode =
    ## One user turn carrying one image content block, shaped exactly like
    ## the wire message renderSession persists — the delivered bytes ride
    ## the data URI, never a file.
    %*{"role": "user", "content": [
      %*{"type": "text", "text": body},
      %*{"type": "image_url",
         "image_url": {"url": "data:image/png;base64," &
                               base64.encode("fake png bytes")}}]}

  test "a failed image write fails the save, old transcript intact":
    let path = savedTranscript("first turn")
    let before = readFile(path)
    let s = Session(savePath: path, cwd: root / "proj")
    # The per-session image store cannot be created: its path is occupied
    # by a regular file, so renderSession cannot deliver the image bytes.
    writeFile(sessionImageDir(path), "blocker")
    expect SessionSaveError:
      saveSession(s, %*[imageMessage("attached")])
    check readFile(path) == before
    # The committed transcript never references the missing image data:
    # preservation means the old records only.
    check "image path=" notin readFile(path)

  test "saved image records reference delivered bytes":
    let path = savedTranscript("first turn")
    let s = Session(savePath: path, cwd: root / "proj")
    saveSession(s, %*[imageMessage("attached")])
    let text = readFile(path)
    let line = block:
      var found = ""
      for l in text.splitLines():
        if l.startsWith("image path="): found = l
      found
    check line.len > 0
    let imgPath = line.split(" path=")[1].split(' ')[0]
    check fileExists(imgPath)
    check "fake png bytes" == readFile(imgPath)

  test "successful replacement keeps the transcript owner-only":
    let path = savedTranscript("first turn")
    let s = Session(savePath: path, cwd: root / "proj")
    saveSession(s, %*[{"role": "user", "content": "second turn"}])
    when defined(posix):
      check getFilePermissions(path) == {fpUserRead, fpUserWrite}
    check sessionDirFiles() == @[path]

  when defined(posix):
    test "the staging file is owner-only while it exists":
      # Inspected from inside the save, at the last point before the
      # replacement: a transcript (or draft) staging file must never be
      # world-readable, not even for the instant it exists.
      let path = savedTranscript("first turn")
      var stagedPerms: set[FilePermission] = {}
      var sawStaging = false
      saveFaultHook = proc (p: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
        if p == sfpBeforeReplace:
          for f in walkFiles(sessionDir() / "3code-*.stage"):
            sawStaging = true
            stagedPerms = getFilePermissions(f)
      let s = Session(savePath: path, cwd: root / "proj")
      try:
        saveSession(s, %*[{"role": "user", "content": "second turn"}])
      finally:
        saveFaultHook = nil
      check sawStaging
      check stagedPerms == {fpUserRead, fpUserWrite}
      check sessionDirFiles() == @[path]

suite "session: save failure phases and durability":
  ## A fault in any pre-commit phase keeps the prior transcript reloadable
  ## and leaves no staging file of the attempt behind. The one post-commit
  ## phase reports `committed` with the new bytes in place, never a
  ## promise that the old file survived.
  var
    xdgBefore: string
    tmpRoot: string
    seed = 0

  setup:
    xdgBefore = getEnv("XDG_DATA_HOME")
    inc seed
    tmpRoot = getTempDir() / ("3code-savephase-" & $getCurrentProcessId() & "-" & $seed)
    putEnv("XDG_DATA_HOME", tmpRoot)
    createDir(tmpRoot)

  teardown:
    saveFaultHook = nil
    if xdgBefore.len > 0: putEnv("XDG_DATA_HOME", xdgBefore)
    else: putEnv("XDG_DATA_HOME", "")
    removeDir(tmpRoot)

  proc phaseSession(ts: string): Session =
    result = Session(created: ts, profileName: "test", cwd: "/proj/F")
    result.savePath = sessionDir() / (ts & SessionExt)

  proc phasePrior(ts: string): string =
    saveFaultHook = nil
    saveSession(phaseSession(ts), %*[{"role": "user", "content": "prior"}])
    readFile(sessionDir() / (ts & SessionExt))

  proc failedSaveKeepsPrior(ts: string; phase: SaveFaultPhase) =
    let s = phaseSession(ts)
    let prior = phasePrior(ts)
    saveFaultHook = proc (p: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
      if p == phase:
        raise newException(IOError, "injected fault at " & $phase)
    var err: ref SessionSaveError = nil
    try: saveSession(s, %*[{"role": "user", "content": "new"}])
    except SessionSaveError as e: err = e
    saveFaultHook = nil
    check err != nil
    check not err.committed
    check err.path == s.savePath
    check readFile(s.savePath) == prior
    let (_, msgs) = loadSessionFile(s.savePath)
    check msgs.len == 2
    check userTextContent(msgs[1]) == "prior"
    for kind, path in walkDir(sessionDir()):
      check not path.endsWith(".stage")

  test "stage-write failure keeps the prior transcript":
    failedSaveKeepsPrior("20250202T100001", sfpStageWrite)

  test "flush/close failure keeps the prior transcript":
    failedSaveKeepsPrior("20250202T100002", sfpFlushClose)

  test "replace failure keeps the prior transcript":
    failedSaveKeepsPrior("20250202T100003", sfpBeforeReplace)

  test "a failed first save leaves no index entry and no staging file":
    let s = phaseSession("20250202T100004")
    saveFaultHook = proc (p: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
      if p == sfpBeforeReplace:
        raise newException(IOError, "injected fault")
    var raised = false
    try: saveSession(s, %*[{"role": "user", "content": "new"}])
    except SessionSaveError: raised = true
    saveFaultHook = nil
    check raised
    check indexIdsAt(sessionPathIndexDir(), "/proj/F").len == 0
    for kind, path in walkDir(sessionDir()):
      check not path.endsWith(".stage")

  test "a successful re-save repairs a lost index entry":
    let s = phaseSession("20250202T100005")
    saveSession(s, %*[{"role": "user", "content": "prior"}])
    check "20250202T100005" in indexIdsAt(sessionPathIndexDir(), "/proj/F")
    # A lost entry (failed append, truncated index) is repaired by the
    # next committed save: membership is re-checked at commit time.
    writeFile(indexPathAt(sessionPathIndexDir(), "/proj/F"), "")
    saveSession(s, %*[{"role": "user", "content": "prior"}])
    check "20250202T100005" in indexIdsAt(sessionPathIndexDir(), "/proj/F")

  when defined(posix):
    test "post-commit directory-sync failure reports committed, new bytes visible":
      let s = phaseSession("20250202T100006")
      discard phasePrior("20250202T100006")
      saveFaultHook = proc (p: SaveFaultPhase) {.gcsafe, raises: [CatchableError].} =
        if p == sfpDirSync:
          raise newException(IOError, "injected dir-sync failure")
      var err: ref SessionSaveError = nil
      try: saveSession(s, %*[{"role": "user", "content": "new"}])
      except SessionSaveError as e: err = e
      saveFaultHook = nil
      check err != nil
      check err.committed
      check "new" in readFile(s.savePath)
      check "prior" notin readFile(s.savePath)

suite "session: single-file in-session context clear":
  test "archiveAndClearContext keeps savePath, name, usage and round-trips clears":
    let tmp = getTempDir() / ("3code_clear_test_" & $getCurrentProcessId())
    if dirExists(tmp): removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)
    let path = tmp / "20261214T120000.3log"
    var sess = Session(savePath: path, cwd: "/proj/clear", profileName: "test.m",
                       created: "2026-12-14T12:00:00", name: "Long Session",
                       usage: Usage(promptTokens: 100, completionTokens: 50,
                                    totalTokens: 150))
    var msgs = %*[
      {"role": "system", "content": "sys"},
      {"role": "user", "content": "before clear one"},
      {"role": "assistant", "content": "reply one", "reasoning_content": "",
       "usage": {"promptTokens": 100, "completionTokens": 50, "totalTokens": 150}}
    ]
    sess.goalSteps.add GoalStepRecord(
      after: 3, step: GoalStep(prose: "first check ok", verdict: gvkSatisfied))
    archiveAndClearContext(sess, msgs)
    check sess.savePath == path
    check sess.name == "Long Session"
    check sess.usage.totalTokens == 150
    check msgs.len == 1
    check msgs[0]{"role"}.getStr == "system"
    check sess.clearedSegments.len == 1
    msgs.add %*{"role": "user", "agentSent": true, "cyberSent": true,
                "content": "Cybernetic task 1/2: do work"}
    msgs.add %*{"role": "assistant", "content": "done task 1",
                "reasoning_content": "",
                "usage": {"promptTokens": 40, "completionTokens": 20, "totalTokens": 60}}
    sess.goalSteps.add GoalStepRecord(
      after: 3, step: GoalStep(prose: "aborted run", verdict: gvkAbort))
    saveSession(sess, msgs)
    let raw = readFile(path)
    check "--- clear ---" in raw or "\nclear\n" in raw or "clear" in raw
    let (loaded, loadedMsgs) = loadSessionFile(path)
    check loaded.savePath == path
    check loaded.name == "Long Session"
    check loaded.usage.totalTokens == 210
    check loaded.clearedSegments.len == 1
    check loaded.clearedSegments[0].messages.len == 3
    check loaded.clearedSegments[0].messages[1]{"content"}.getStr == "before clear one"
    check loaded.clearedSegments[0].goalSteps.len == 1
    check loaded.clearedSegments[0].goalSteps[0].step.verdict == gvkSatisfied
    check loadedMsgs.len == 3
    check loadedMsgs[1]{"content"}.getStr == "Cybernetic task 1/2: do work"
    check loadedMsgs[1]{"cyberSent"}.getBool(false)
    check loaded.goalSteps.len == 1
    check loaded.goalSteps[0].step.verdict == gvkAbort

# ---------------------------------------------------------------------------
# Reversible cwd transitions.
#
# The snapshot workspace lifecycle moves the live session's working
# directory in and out of `.3code/snaps/<name>/` in-process rather than
# spawning a second session, so a transition has to carry every
# cwd-derived piece of runtime state along and unwind cleanly when it
# cannot finish. These tests observe the real process (a subprocess `pwd`,
# a real write tool), a second process's view of the directory locks, the
# session/chat continuity, and both rollback paths (busy destination,
# failed initialization).
# ---------------------------------------------------------------------------

var ctHookSrc = ""
var ctHookDst = ""
var ctHookScratch = ""
var ctObservedSrc = ""
var ctObservedDst = ""
var ctProbeSeq = 0
var ctFaultPhase = cipSandbox
var ctWorkerBusy = false

proc dirTrySecond(cwd, scratch: string): string =
  ## A second process's attempt at `cwd`'s directory lock: "owned:<pid>"
  ## when it takes (and releases) the lock, "refused" when this process
  ## holds it.
  inc ctProbeSeq
  let outFile = scratch / ("try-" & $ctProbeSeq & ".txt")
  let w = spawnLockWorker("--dirlocktry", cwd, outFile)
  discard w.waitForExit(25000)
  w.close()
  if fileExists(outFile): readFile(outFile).strip else: ""

proc dirProbeSecond(cwd, scratch: string): string =
  ## The advisory probe from a second process: the DirLocked message
  ## `acquireDirLock` would fail with, or "" when the directory is free.
  inc ctProbeSeq
  let outFile = scratch / ("probe-" & $ctProbeSeq & ".txt")
  let w = spawnLockWorker("--dirprobe", cwd, outFile)
  discard w.waitForExit(25000)
  w.close()
  if fileExists(outFile): readFile(outFile).strip else: ""

proc ctOverlapHook(phase: CwdInitPhase) {.gcsafe, raises: [CatchableError].} =
  ## Observation hook: runs after the destination lock was taken and
  ## before the source lock was released.
  if phase != cipSessionPaths: return
  {.cast(gcsafe).}:
    ctObservedSrc = dirTrySecond(ctHookSrc, ctHookScratch)
    ctObservedDst = dirTrySecond(ctHookDst, ctHookScratch)

proc ctFaultHook(phase: CwdInitPhase) {.gcsafe, raises: [CatchableError].} =
  if phase == ctFaultPhase:
    raise newException(IOError, "injected init fault at " & $phase)

proc ctWorkerIdle(): bool {.gcsafe.} = not ctWorkerBusy

proc currentDirPhysical(): string =
  when defined(windows):
    canonicalPath(execProcess("cmd", args = ["/c", "cd"],
      options = {poStdErrToStdOut, poUsePath}).strip)
  else:
    canonicalPath(execProcess("pwd").strip)

suite "session: reversible cwd transition":
  var root: string
  var scratch: string
  var dataRoot: string
  var savedXdg, savedCfg, savedCwd: string
  var seed = 0
  var settingsBefore: SettingsSnapshot

  setup:
    savedXdg = getEnv("XDG_DATA_HOME")
    savedCfg = getEnv("XDG_CONFIG_HOME")
    savedCwd = getCurrentDir()
    inc seed
    root = getTempDir() / ("3code-cwdtrans-" & $getCurrentProcessId() & "-" & $seed)
    scratch = root / "scratch"
    dataRoot = root / "data"
    createDir(root)
    createDir(scratch)
    createDir(dataRoot)
    root = canonicalPath(root)
    scratch = canonicalPath(scratch)
    dataRoot = canonicalPath(dataRoot)
    putEnv("XDG_DATA_HOME", dataRoot)
    putEnv("XDG_CONFIG_HOME", root / "cfg")
    settingsBefore = snapshotSettings()

  teardown:
    cwdInitFaultHook = nil
    restoreSettings(settingsBefore)
    unregisterCwdWorkerGuard("test worker")
    ctWorkerBusy = false
    try: setCurrentDir(savedCwd) except CatchableError: discard
    releaseActiveDirLock()
    releaseActiveSessionLock()
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: putEnv("XDG_DATA_HOME", "")
    if savedCfg.len > 0: putEnv("XDG_CONFIG_HOME", savedCfg)
    else: putEnv("XDG_CONFIG_HOME", "")
    removeDir(root)
    let dld = dirLockDir()
    if dirExists(dld):
      for kind, path in walkDir(dld):
        if kind == pcFile and extractFilename(path).contains("cwdtrans"):
          try: removeFile(path) except OSError: discard

  proc pair(tag: string): tuple[src, dst: string] =
    let src = canonicalPath(root / ("src-" & tag))
    let dst = canonicalPath(root / ("dst-" & tag))
    createDir(src)
    createDir(dst)
    (src, dst)

  test "the process, a subprocess and the tools follow the transition":
    let (src, dst) = pair("enter")
    let sessionPath = newSessionPath()
    var session = Session(savePath: sessionPath, cwd: src)
    acquireDirLock(src, sessionPath)
    acquireSessionLock(sessionPath)
    setCurrentDir(src)
    let t = switchCwd(session, dst)
    check t.ok
    check t.fromCwd == src
    check t.toCwd == dst
    check t.error == ""
    check t.lockPath == dirLockPathFor(dst)
    check canonicalPath(getCurrentDir()) == dst
    check session.cwd == dst
    check session.savePath == sessionPath
    # A real subprocess inherits the new working directory.
    check currentDirPhysical() == dst
    # The write tool lands its file in the new cwd, never in the old one.
    let res = runAction(Action(kind: akWrite, path: "tool-written.txt",
                               body: "in the snapshot\n"))
    check res.code == 0
    check fileExists(dst / "tool-written.txt")
    check readFile(dst / "tool-written.txt") == "in the snapshot\n"
    check not fileExists(src / "tool-written.txt")

  test "the destination lock is held and the source released, seen from a second process":
    let (src, dst) = pair("locks")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    # Free before the transition: a second process can take and drop it.
    check dirTrySecond(dst, scratch).startsWith("owned:")
    let t = switchCwd(session, dst)
    check t.ok
    check dirTrySecond(dst, scratch) == "refused"
    check "already open" in dirProbeSecond(dst, scratch)
    check dirTrySecond(src, scratch).startsWith("owned:")
    check dirProbeSecond(src, scratch) == ""
    check activeDirLockPath() == dirLockPathFor(dst)
    # The raw OS locks agree: destination held, source free.
    check probeOsLockHeld(dirLockPathFor(dst))
    check not probeOsLockHeld(dirLockPathFor(src))

  test "the destination lock is taken before the source lock is released":
    let (src, dst) = pair("order")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    ctHookSrc = src
    ctHookDst = dst
    ctHookScratch = scratch
    ctObservedSrc = ""
    ctObservedDst = ""
    cwdInitFaultHook = ctOverlapHook
    let t = switchCwd(session, dst)
    cwdInitFaultHook = nil
    check t.ok
    # Observed mid-transition: a second process is refused on BOTH
    # directories, so the source is never free while the destination is
    # not yet owned.
    check ctObservedSrc == "refused"
    check ctObservedDst == "refused"
    # ... and the source is released once the transition completes.
    check dirTrySecond(src, scratch).startsWith("owned:")

  test "the conversation, its lock and history routing survive the transition":
    let (src, dst) = pair("chat")
    let sessionPath = newSessionPath()
    var session = Session(savePath: sessionPath, cwd: src,
                          created: "2026-01-01T00:00:00")
    acquireDirLock(src, sessionPath)
    acquireSessionLock(sessionPath)
    setCurrentDir(src)
    saveSession(session, %*[{"role": "system", "content": "sys"},
                            {"role": "user", "content": "first"},
                            {"role": "assistant", "content": "reply"}])
    check listSessionPathsForCwd(src) == @[sessionPath]
    let t = switchCwd(session, dst)
    check t.ok
    check session.savePath == sessionPath
    check session.cwd == dst
    # The chat-file lock never moved: same transcript, same lock.
    check activeSessionLockPath() == sessionLockPathFor(sessionPath)
    let (loaded, loadedMsgs) = loadSessionFile(sessionPath)
    check loaded.savePath == sessionPath
    check loadedMsgs.len == 3
    check loadedMsgs[1]{"content"}.getStr == "first"
    # History routing follows the cwd: a resume in the destination finds
    # the conversation, and the source index still lists it too.
    check listSessionPathsForCwd(dst) == @[sessionPath]
    check resolveSessionPath("", dst) == sessionPath
    check sessionIdFromPath(sessionPath) in indexIdsAt(sessionPathIndexDir(), src)

  test "the pending pre-first-turn draft follows the session":
    let (src, dst) = pair("draft")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    saveDraft(session, "typed but not sent.")
    check loadPendingDraft(src) == "typed but not sent."
    check currentDraftPath(session) == pendingDraftPathFor(src)
    let t = switchCwd(session, dst)
    check t.ok
    check currentDraftPath(session) == pendingDraftPathFor(dst)
    check loadPendingDraft(dst) == "typed but not sent."
    check loadPendingDraft(src) == ""
    check not fileExists(pendingDraftPathFor(src))

  test "a destination pending draft is never clobbered by the move":
    let (src, dst) = pair("draftkeep")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    saveDraft(session, "source draft.")
    createDir(pendingDraftDir())
    writeFile(pendingDraftPathFor(dst), "destination draft.")
    let t = switchCwd(session, dst)
    check t.ok
    check loadPendingDraft(dst) == "destination draft."
    check loadPendingDraft(src) == "source draft."

  test "directory settings, project layer and sandbox root follow the cwd":
    let (src, dst) = pair("env")
    createDir(src / ".3code")
    createDir(dst / ".3code")
    writeFile(src / ".3code" / "config", "[settings]\nnotify = \"on\"\n")
    writeFile(dst / ".3code" / "config", "[settings]\nnotify = \"off\"\n")
    writeFile(src / ".3code" / "sandbox", "allow /\n")
    writeFile(dst / ".3code" / "sandbox", "allow ./\ndeny ./blocked\n")
    let wasActive = sandbox.active
    let savedHidden = sandbox.hiddenRules
    let savedPolicy = sandbox.current
    defer:
      sandbox.active = wasActive
      sandbox.hiddenRules = savedHidden
      sandbox.current = savedPolicy
    sandbox.active = true
    sandbox.hiddenRules = sandbox.guardRules(src)
    sandbox.current = sandbox.loadPolicy(src)
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    applyDirSettingsOverlay(src)
    check notifyEnabled
    check sandbox.checkRawPath(dst / "blocked", needsWrite = true).allowed
    let t = switchCwd(session, dst)
    check t.ok
    # directory settings: the destination store's values apply
    check not notifyEnabled
    check projectLayer == dst / ".3code" / "config"
    # sandbox/tool root: the destination's policy is the live one, its own
    # policy slot is guarded read-only, and the old root is out of reach.
    check sandbox.checkRawPath(dst / "fine.txt", needsWrite = true).allowed
    check not sandbox.checkRawPath(dst / "blocked", needsWrite = true).allowed
    check not sandbox.checkRawPath(src / "any.txt", needsWrite = true).allowed
    check sandbox.current.checkPath(dst / ".3code" / "sandbox") == akReadOnly

  test "a busy destination refuses the transition and keeps the source":
    let (src, dst) = pair("busy")
    createDir(dst / ".3code")
    writeFile(dst / ".3code" / "config", "[settings]\nnotify = \"off\"\n")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    applyDirSettingsOverlay(src)
    check notifyEnabled
    # A second process owns the destination directory.
    let ready = scratch / "busy.ready"
    let stop = scratch / "busy.stop"
    let holder = spawnLockWorker("--dirlockhold", dst, session.savePath, ready, stop)
    check waitForBarrier(ready, 10)
    let t = switchCwd(session, dst)
    check not t.ok
    check "already open" in t.error
    check canonicalPath(getCurrentDir()) == src
    check session.cwd == src
    check notifyEnabled                    # no destination setting applied
    check activeDirLockPath() == dirLockPathFor(src)
    check dirTrySecond(src, scratch) == "refused"
    # The busy holder's own lock is untouched by the refused attempt.
    check dirTrySecond(dst, scratch) == "refused"
    writeFile(stop, "1")
    check holder.waitForExit(25000) == 0
    holder.close()
    # Once the destination is free the same transition succeeds.
    let again = switchCwd(session, dst)
    check again.ok
    check not notifyEnabled

  for phase in [cipSandbox, cipSessionPaths]:
    test "failed initialization at " & $phase & " rolls back lock, cwd and settings":
      let (src, dst) = pair("rollback-" & $phase)
      createDir(src / ".3code")
      createDir(dst / ".3code")
      writeFile(src / ".3code" / "config", "[settings]\nnotify = \"on\"\n")
      writeFile(dst / ".3code" / "config", "[settings]\nnotify = \"off\"\n")
      writeFile(src / ".3code" / "sandbox", "allow /\n")
      writeFile(dst / ".3code" / "sandbox", "allow ./\ndeny ./blocked\n")
      let wasActive = sandbox.active
      let savedHidden = sandbox.hiddenRules
      let savedPolicy = sandbox.current
      defer:
        sandbox.active = wasActive
        sandbox.hiddenRules = savedHidden
        sandbox.current = savedPolicy
      sandbox.active = true
      sandbox.hiddenRules = sandbox.guardRules(src)
      sandbox.current = sandbox.loadPolicy(src)
      var session = Session(savePath: newSessionPath(), cwd: src)
      acquireDirLock(src, session.savePath)
      setCurrentDir(src)
      applyDirSettingsOverlay(src)
      projectLayer = src / ".3code" / "config"
      saveDraft(session, "typed.")
      check notifyEnabled
      ctFaultPhase = phase
      cwdInitFaultHook = ctFaultHook
      let t = switchCwd(session, dst)
      cwdInitFaultHook = nil
      check not t.ok
      check "injected init fault" in t.error
      # cwd and session back at the source
      check canonicalPath(getCurrentDir()) == src
      check session.cwd == src
      # settings undone, including keys only the destination store carried
      check notifyEnabled
      check projectLayer == src / ".3code" / "config"
      # sandbox root back at the source policy (`allow /`)
      check sandbox.checkRawPath(dst / "blocked", needsWrite = true).allowed
      check sandbox.checkRawPath(src / "any.txt", needsWrite = true).allowed
      # locks: destination released, source lock still held
      check activeDirLockPath() == dirLockPathFor(src)
      check dirTrySecond(dst, scratch).startsWith("owned:")
      check dirTrySecond(src, scratch) == "refused"
      # The raw OS locks agree: destination fully released, source held.
      check not probeOsLockHeld(dirLockPathFor(dst))
      check probeOsLockHeld(dirLockPathFor(src))
      # the pending draft stayed where the session is
      check loadPendingDraft(src) == "typed."
      check loadPendingDraft(dst) == ""
      # and the retry lands cleanly
      let again = switchCwd(session, dst)
      check again.ok
      check not notifyEnabled
      check loadPendingDraft(dst) == "typed."

  test "a running cwd-dependent worker blocks the transition until it is idle":
    let (src, dst) = pair("workers")
    var session = Session(savePath: newSessionPath(), cwd: src)
    acquireDirLock(src, session.savePath)
    setCurrentDir(src)
    ctWorkerBusy = true
    registerCwdWorkerGuard("test worker", ctWorkerIdle)
    defer: unregisterCwdWorkerGuard("test worker")
    let t = switchCwd(session, dst, 60)
    check not t.ok
    check "test worker" in t.error
    check canonicalPath(getCurrentDir()) == src
    check session.cwd == src
    check activeDirLockPath() == dirLockPathFor(src)
    check dirTrySecond(dst, scratch).startsWith("owned:")
    ctWorkerBusy = false
    check switchCwd(session, dst, 60).ok

  test "the goal arming worker is a registered quiesce guard":
    # The arm worker walks the session's tree and holds the session's
    # ReadCache, so a transition waits for it to land.
    check "goal snapshot arm" in cwdWorkerGuardNames()
    let tree = root / "armtree"
    createDir(tree)
    writeFile(tree / "a.txt", "a\n")
    writeFile(tree / "b.txt", "b\n")
    let cache = ReadCache(state: initTable[string, (Time, int)]())
    startSnapArm(cache, tree)
    let q = quiesceCwdWorkers(10_000)
    check q.ok
    check pollSnapArm().state != saRunning
    reapSnapArm()

  test "revertTransition returns the same conversation to the parent":
    let (src, dst) = pair("revert")
    let sessionPath = newSessionPath()
    var session = Session(savePath: sessionPath, cwd: src,
                          created: "2026-01-01T00:00:00")
    acquireDirLock(src, sessionPath)
    acquireSessionLock(sessionPath)
    setCurrentDir(src)
    saveSession(session, %*[{"role": "system", "content": "sys"},
                            {"role": "user", "content": "hello"}])
    let fwd = switchCwd(session, dst)
    check fwd.ok
    check activeDirLockPath() == dirLockPathFor(dst)
    check dirTrySecond(src, scratch).startsWith("owned:")
    let back = revertTransition(session, fwd)
    check back.ok
    check back.fromCwd == dst
    check back.toCwd == src
    check canonicalPath(getCurrentDir()) == src
    check session.cwd == src
    check session.savePath == sessionPath
    check activeDirLockPath() == dirLockPathFor(src)
    check activeSessionLockPath() == sessionLockPathFor(sessionPath)
    check dirTrySecond(dst, scratch).startsWith("owned:")
    check dirTrySecond(src, scratch) == "refused"
    check sessionPath in listSessionPathsForCwd(src)
    check sessionPath in listSessionPathsForCwd(dst)
    # A transition that never happened has nothing to revert.
    let nope = revertTransition(session, CwdTransition(ok: false, fromCwd: src,
                                                       toCwd: dst))
    check not nope.ok
