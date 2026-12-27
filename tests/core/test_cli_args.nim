import std/[net, os, osproc, posix, sequtils, streams, strtabs, strutils,
               times, unittest]
import threecode/[defaults, session, workspace]

proc send(client: Socket; data: string) =
  net.send(client, data, flags = {})

const binName = when defined(windows): "3code.exe" else: "3code"

proc binPath(): string = getCurrentDir() / binName

proc spawnEnv(pairs: openArray[(string, string)]): StringTableRef =
  ## `execCmdEx`/`startProcess` handed an explicit env REPLACES the child's
  ## environment: start from the inherited environment (Windows needs
  ## SystemRoot/PATH for Winsock and the shell), apply the test overrides,
  ## and keep TMPDIR so the app's dir lock lands where the test looks.
  result = newStringTable(when defined(windows): modeCaseInsensitive
                          else: modeCaseSensitive)
  for k, v in envPairs(): result[k] = v
  for (k, v) in pairs: result[k] = v
  let t = getEnv("TMPDIR")
  if t.len > 0: result["TMPDIR"] = t

proc setSocketTimeoutMs(sock: Socket; ms: int) =
  when defined(posix):
    var tv: Timeval
    tv.tv_sec = posix.Time(ms div 1000)
    tv.tv_usec = Suseconds((ms mod 1000) * 1000)
    discard setsockopt(sock.getFd(), SOL_SOCKET, SO_RCVTIMEO,
                       addr tv, sizeof(tv).SockLen)

type
  CliModelsServer = ref object
    listener: Socket
    thread: Thread[CliModelsServer]
    port: int
    stop: bool

proc serveCliModels(s: CliModelsServer) {.thread.} =
  {.cast(gcsafe).}:
    while not s.stop:
      var client: Socket
      try:
        s.listener.accept(client)
      except CatchableError:
        continue
      defer:
        try: client.close() except CatchableError: discard
      client.setSocketTimeoutMs(1000)
      var head = ""
      while "\r\n\r\n" notin head and head.len < 8192:
        let chunk = try: client.recv(4096) except CatchableError: ""
        if chunk.len == 0: break
        head.add chunk
      let ok = "/models" in head
      let body = if ok:
          """{"data":[{"id":"llama3.2:latest"},{"id":"Qwen/Qwen3-8B"}]}"""
        else:
          """{"error":"not found"}"""
      let status = if ok: "200 OK" else: "404 Not Found"
      try:
        client.send("HTTP/1.1 " & status & "\r\n" &
          "Content-Type: application/json\r\n" &
          "Connection: close\r\n" &
          "Content-Length: " & $body.len & "\r\n\r\n" & body)
      except CatchableError:
        discard

proc newCliModelsServer(): CliModelsServer =
  result = CliModelsServer()
  result.listener = newSocket(buffered = false)
  result.listener.setSockOpt(OptReuseAddr, true)
  result.listener.bindAddr(Port(0), "127.0.0.1")
  result.listener.listen()
  result.listener.setSocketTimeoutMs(200)
  let (_, port) = result.listener.getLocalAddr()
  result.port = port.int
  createThread(result.thread, serveCliModels, result)

proc stop(s: CliModelsServer) =
  s.stop = true
  try: s.listener.close() except CatchableError: discard
  joinThread(s.thread)

when defined(posix):
  when defined(macosx):
    proc openpty(amaster, aslave: ptr cint, name: cstring, termp,
        winp: pointer): cint {.importc, header: "<util.h>".}
  else:
    proc openpty(amaster, aslave: ptr cint, name: cstring, termp,
        winp: pointer): cint {.importc, header: "<pty.h>".}

  proc ptyAvailable(): bool =
    ## The ctty contract needs a pair the recipe can hand the command; a
    ## host whose devpts refuses one (a sandbox, an exhausted pty table)
    ## skips that test instead of failing on the environment.
    var m, s: cint
    if openpty(addr m, addr s, nil, nil, nil) != 0: return false
    discard close(m)
    discard close(s)
    true

proc pollutingAncestorConfig(start: string): string =
  ## The first `.3code/config` at or above `start`, "" when clean. A test
  ## that needs the project config layer to be empty cannot show that on a
  ## machine whose temp root lives inside a tree that already has one (the
  ## walk then finds it exactly as designed): it skips naming the culprit.
  var d = start
  while true:
    let p = d / ".3code" / "config"
    if fileExists(p): return p
    let (head, tail) = splitPath(d)
    if tail.len == 0 or head == d: return ""
    d = head

proc run(args: openArray[string]): tuple[o: string, code: int] =
  # Each arg must be shell-quoted: execCmdEx re-parses the command line
  # through /bin/sh, so a bare join lets metacharacters in an argument
  # (e.g. `>>` inside an sh -c payload) escape into the OUTER shell.
  let cmd = binPath().quoteShell & " " & args.mapIt(it.quoteShell).join(" ")
  let (outp, code) = execCmdEx(cmd)
  return (outp.strip(), code)

suite "cli argument validation":
  test "unknown long option errors":
    let r = run(["--nope"])
    check r.code == 2
    check "unknown option: --nope" in r.o

  test "unknown short option errors":
    let r = run(["-Z"])
    check r.code == 2
    check "unknown option: -Z" in r.o

  test "positional arg with --resume reports session-not-found":
    # A positional arg is no longer a syntax error with --resume; it is the
    # prompt to run once the session is resumed. A bogus id still fails,
    # but as a config error (session not found), not a usage error.
    # Hermetic cwd+XDG: the running-3code dir-lock check precedes session
    # lookup, so a developer's live 3code in the repo root would win here.
    var tmp = getTempDir() / ("3code-cli-r-pos-" & $getCurrentProcessId() & "deny" &
                              $epochTime().int64)
    createDir(tmp)
    let env = spawnEnv({"XDG_DATA_HOME": tmp, "XDG_CONFIG_HOME": tmp})
    let (outp, code) = execCmdEx(
      binPath().quoteShell & " --resume=does-not-exist ignored text",
      {poStdErrToStdOut, poUsePath, poDaemon}, env, tmp)
    removeDir(tmp)
    check code == 3  # ExitConfig
    check "session not found" in outp.strip()

  test "--interactive accepts a positional prompt":
    # --interactive <prompt> runs the prompt then drops into the REPL; it is
    # no longer a usage error. With an isolated XDG (no config) and EOF on
    # stdin, it reaches the provider wizard and aborts cleanly. We assert
    # only that it is accepted, not rejected as a usage error (exit 2).
    var tmp = getTempDir() / ("3code-cli-i-" & $getCurrentProcessId() & "deny" &
                              $epochTime().int64)
    createDir(tmp)
    let env = spawnEnv({"XDG_DATA_HOME": tmp, "XDG_CONFIG_HOME": tmp})
    let (outp, code) = execCmdEx(binPath().quoteShell & " --interactive ignored-text",
                                  {poStdErrToStdOut, poUsePath, poDaemon},
                                  env, tmp)
    discard outp
    removeDir(tmp)
    check code != 2
    check "unexpected argument" notin outp

suite "cli --list cap, all-directories scope, and --find":
  # Runs the real binary with an isolated XDG_DATA_HOME and a temp cwd so
  # `-l` / `-f` are deterministic regardless of the developer's real
  # sessions. parseopt clusters short flags per-letter, so `-la` == `-l -a`.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-list-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp)
    # Resolve symlinks so the cwd key the test seeds under matches the cwd
    # the spawned binary computes via getCurrentDir(). On macOS getTempDir()
    # returns /var/folders/... but getcwd() resolves the /var -> /private/var
    # symlink, so an unresolved seed key would never match and -l would
    # report "no saved sessions".
    let savedCwd = getCurrentDir()
    setCurrentDir(tmp)
    tmp = getCurrentDir()
    setCurrentDir(savedCwd)

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc runIn(envCwd: string; flags: string): tuple[o: string, code: int] =
    when defined(windows):
      let cmd = "cmd /c set XDG_DATA_HOME=" & tmp & "&& " &
                quoteShell(binPath()) & " " & flags
      let (outp, code) = execCmdEx(cmd, workingDir = envCwd)
      result = (outp.strip(), code)
    else:
      let cmd = "XDG_DATA_HOME=" & tmp.quoteShell & " " &
                binPath().quoteShell & " " & flags
      let (outp, code) = execCmdEx(cmd, workingDir = envCwd)
      result = (outp.strip(), code)

  proc seedSession(stamp: string, body = "", cwd = "") =
    # Minimal valid .3log under the isolated sessions dir, plus a cwd-index
    # entry so the binary's O(1) `listSessionPathsForCwd` finds it without
    # scanning. saveSession does both; the test must mirror that. The index
    # is written directly under the isolated tmp root (not via the test
    # process's own XDG_DATA_HOME, which is the developer's real one).
    # `body` lands as the first user message (newlines re-indented to stay
    # valid body lines); `cwd` defaults to the test cwd so sessions from
    # "other directories" can be seeded too.
    let dir = tmp / "3code" / "sessions"
    createDir(dir)
    let path = dir / (stamp & ".3log")
    let text =
      if body == "": "session " & stamp
      else: body
    let bodyLines = text.split("\n").mapIt("  " & it).join("\n")
    writeFile(path, "session " & stamp & " profile=stub cwd=" &
                     (if cwd == "": tmp else: cwd) & "\n\n" &
                     "system\n  sys\n\n" &
                     "user\n" & bodyLines & "\n\n")
    appendIndexAt(tmp / "3code" / "session-paths",
                  (if cwd == "": tmp else: cwd), stamp)

  test "-l reports no sessions for an empty directory":
    let r = runIn(tmp, "-l")
    check r.code == 3  # ExitConfig
    check "no saved sessions for" in r.o

  test "-l caps at 20 and shows the truncation hint":
    for i in 0 ..< 25:
      seedSession("2026010" & (if i < 10: "0" & $i else: $i) & "T120000")
    let r = runIn(tmp, "-l")
    check r.code == 0
    check "202601024T120000" in r.o   # newest, shown
    check "202601005T120000" in r.o   # 20th shown
    check "202601004T120000" notin r.o  # capped out
    check "20 of 25" in r.o           # truncation hint

  test "-l --page 2 shows the next screenful, then bounds-checks":
    for i in 0 ..< 22:
      seedSession("2026010" & (if i < 10: "0" & $i else: $i) & "T120000")
    let r1 = runIn(tmp, "-l")
    check r1.code == 0
    check "202601000T120000" notin r1.o         # oldest capped out on page 1
    check "--page 2 for more" in r1.o
    let r2 = runIn(tmp, "-l --page 2")
    check r2.code == 0
    check "202601001T120000" in r2.o           # the overflow pair
    check "202601000T120000" in r2.o
    check "--page" notin r2.o                  # last page: no more hint
    let r3 = runIn(tmp, "-l --page 3")
    check r3.code == 2
    check "out of range" in r3.o

  test "-la lists every directory with its cwd, -l stays local":
    seedSession("20260201T120000", body = "local session")
    seedSession("20260202T120000", body = "far session",
                cwd = "/elsewhere/proj")
    let all = runIn(tmp, "-la")
    check all.code == 0
    check "20260201T120000" in all.o
    check "20260202T120000" in all.o
    check "/elsewhere/proj" in all.o
    let local = runIn(tmp, "-l")
    check "20260202T120000" notin local.o
    check "20260201T120000" in local.o

  test "-la stacks like -l -a":
    for i in 0 ..< 3:
      seedSession("2026030" & $i & "T120000")
    check runIn(tmp, "-la").o == runIn(tmp, "-l -a").o

  test "-a alone implies -l with all-directories scope":
    seedSession("20260401T120000")
    seedSession("20260402T120000", body = "far", cwd = "/elsewhere")
    let r = runIn(tmp, "-a")
    check r.code == 0
    check "20260401T120000" in r.o
    check "20260402T120000" in r.o
    check "/elsewhere" in r.o

  test "-f finds sessions by content with a stripped snippet":
    seedSession("20260501T120000", body = "the zebra runs at dawn")
    let r = runIn(tmp, "-f zebra")
    check r.code == 0
    check "20260501T120000" in r.o
    check "zebra runs at dawn" in r.o
    check "profile=stub" notin r.o          # 3log headers stripped

  test "-f matches phrases across line breaks and spacing":
    seedSession("20260601T120000", body = "quick brown\nfox jumps")
    let r = runIn(tmp, "-f \"brown fox\"")
    check r.code == 0
    check "20260601T120000" in r.o
    check "fox jumps" in r.o                 # snippet joins the spanned lines

  test "-f never matches 3log header text":
    seedSession("20260701T120000", body = "zebra")
    check runIn(tmp, "-f profile").code == 3
    check runIn(tmp, "-f stub").code == 3

  test "-f usage errors":
    seedSession("20260801T120000")
    check runIn(tmp, "-f").code == 2
    let r = runIn(tmp, "-f nothingshere")
    check r.code == 3
    check "no sessions matching nothingshere" in r.o

  test "-fa searches every directory":
    seedSession("20260901T120000", body = "walrus", cwd = "/elsewhere")
    check runIn(tmp, "-f walrus").code == 3
    let r = runIn(tmp, "-fa walrus")
    check r.code == 0
    check "20260901T120000" in r.o
    check "/elsewhere" in r.o

  test "-f --page bounds-checks like -l":
    seedSession("20261001T120000", body = "zebra")
    check runIn(tmp, "-f zebra --page 1").code == 0
    let r = runIn(tmp, "-f zebra --page 2")
    check r.code == 2
    check "out of range" in r.o

suite "cli resume value forms":
  # #62: `--resume <id>` parsed `<id>` as the prompt and `-r<id>` as a
  # short-flag cluster. Every value-taking option now accepts the value
  # attached (`-rID`), `=`/`:`-separated, or space-separated. Verified
  # against the dir lock's second line (the session id the process
  # holds), read while the process sits in the provider wizard with its
  # stdin held open: the observable that the NAMED session was loaded,
  # not just that the id was validated.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-resume-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp / "d" / "3code" / "sessions")
    createDir(tmp / "d" / "3code" / "session-paths")
    createDir(tmp / "c")
    let savedCwd = getCurrentDir()
    setCurrentDir(tmp)
    tmp = getCurrentDir()   # resolve symlink (macOS /var -> /private/var)
    setCurrentDir(savedCwd)
    for id in ["20260101T110000", "20260102T120000"]:
      writeFile(tmp / "d" / "3code" / "sessions" / (id & ".3log"),
        "session " & id & " profile=stub cwd=" & tmp & "\n\n" &
        "system\n  sys\n\nuser\n  hello " & id & "\n\n")
      appendIndexAt(tmp / "d" / "3code" / "session-paths", tmp, id)

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc heldSessionId(flags: string): string =
    ## Run the binary with stdin held open (it parks in the provider
    ## wizard under the isolated empty config), read the dir lock's
    ## session-id line, then close stdin and reap.
    let lockPath = dirLockPathFor(tmp)
    try: removeFile(lockPath) except OSError: discard
    # startProcess(env=...) REPLACES the environment. TMPDIR must ride
    # along: the child derives the dir-lock path from its own tempDir(),
    # and on macOS (per-user TMPDIR, always set) a stripped env moves
    # the child's lock to /tmp while this side watches $TMPDIR - the
    # lock never appears where the test looks (#62 never ran on mac
    # before the static-ssl CI run).
    let env = spawnEnv({"XDG_DATA_HOME": tmp / "d",
                        "XDG_CONFIG_HOME": tmp / "c"})
    let p = startProcess(binPath(), args = flags.splitWhitespace(),
                         workingDir = tmp, env = env,
                         options = {poStdErrToStdOut, poUsePath})
    # 30s cap: the debug test binary with static OpenSSL is ~60MB;
    # its cold start under testament load can be slow on a 3-core
    # runner. The window only stretches on failure - the loop exits
    # the moment the lock appears and has its owner record written
    # (O_CREAT makes the file visible before publishOwnerInfo writes
    # the pid/session lines, so wait for non-empty content).
    result = ""
    for i in 0 ..< 600:
      if fileExists(lockPath):
        let content = try: readFile(lockPath).strip except CatchableError: ""
        if content.len > 0:
          result = content.splitLines[^1]
          break
      sleep 50
    p.inputStream().close()
    discard p.waitForExit()
    close(p)

  proc runIn(flags: string): tuple[o: string, code: int] =
    let env = spawnEnv({"XDG_DATA_HOME": tmp / "d",
                        "XDG_CONFIG_HOME": tmp / "c"})
    let (outp, code) = execCmdEx(binPath().quoteShell & " " & flags,
                                 {poStdErrToStdOut, poUsePath, poDaemon},
                                 env, tmp)
    result = (outp.strip(), code)

  test "attached, separated, and space forms all load the named session":
    for flags in ["--resume=20260101T110000", "--resume:20260101T110000",
                  "-r=20260101T110000", "-r:20260101T110000",
                  "--resume 20260101T110000", "-r 20260101T110000",
                  "-r20260101T110000"]:
      check heldSessionId(flags) == "20260101T110000"

  test "bare -r and --resume still mean the latest session":
    check heldSessionId("-r") == "20260102T120000"
    check heldSessionId("--resume") == "20260102T120000"

  test "an option token after -r is not eaten as its value":
    check heldSessionId("-r -x") == "20260102T120000"

  test "a bogus id fails session-not-found in every form":
    for flags in ["--resume nope", "-r nope", "-rnope"]:
      let r = runIn(flags)
      check r.code == 3
      check "session not found: nope" in r.o

  test "-r reports a running 3code before session availability":
    # A live holder of the dir lock wins even when nothing is saved yet:
    # with the seeded sessions hidden, -r must name the holder, not die
    # "no saved sessions".
    let sessionsDir = tmp / "d" / "3code" / "sessions"
    moveFile(sessionsDir, sessionsDir & "-hidden")
    let lp = dirLockPathFor(tmp)
    createDir(parentDir(lp))
    writeFile(lp, $getCurrentProcessId())
    let r = runIn("-r")
    moveFile(sessionsDir & "-hidden", sessionsDir)
    try: removeFile(lp) except OSError: discard
    check r.code == 3  # ExitConfig
    check "already open" in r.o
    check "no saved sessions" notin r.o

  test "-r with a stale dir lock still reaches the session check":
    # A dead owner pid does not count as running; the probe passes and
    # session lookup runs (acquireDirLock reclaims the stale lock later).
    let sleepCmd = when defined(windows): "cmd /c exit 0" else: "true"
    var p = startProcess(sleepCmd, options = {poEvalCommand})
    let deadPid = p.processID()
    discard p.waitForExit()
    p.close()
    let lp = dirLockPathFor(tmp)
    createDir(parentDir(lp))
    writeFile(lp, $deadPid)
    let r = runIn("-r nope")
    try: removeFile(lp) except OSError: discard
    check r.code == 3
    check "session not found: nope" in r.o
    check "already open" notin r.o

  test "-c attached/space/=/: forms are equivalent":
    # The same mechanism serves every value-taking option; -c has a
    # deterministic offline observable (config file actually read).
    writeFile(tmp / "cfg", "[settings]\ncurrent = \"x\"\n")
    # Consume the one-time per-version Windows first-run notice on a
    # throwaway invocation so the exact outputs below are comparable.
    discard runIn("-c " & (tmp / "cfg").quoteShell)
    let expect = runIn("-c " & (tmp / "cfg").quoteShell).o
    for form in ["-c", "-c=", "-c:"]:
      let r = runIn(form & (tmp / "cfg").quoteShell)
      check r.code == 3
      check "no [provider] section" in r.o
      check r.o == expect

  test "-m attached form reaches the wizard like -m VALUE":
    # No provider under the isolated config: both forms abort at the
    # first-run wizard with identical output; before the fix `-mVAL`
    # died as "unknown option: -V...". Compare only the deterministic
    # head: past the first cursor-hide escape the wizard races stdin
    # EOF (prompt row vs `aborted`), a timing difference, not a parsing
    # one.
    let dirt = pollutingAncestorConfig(tmp)
    if dirt.len > 0:
      echo "skip: machine ancestor config " & dirt & " owns the walk"
      skip()
    else:
      proc head(o: string): string =
        let i = o.find("\x1b[?25l")
        if i >= 0: o[0 ..< i] else: o
      let expect = runIn("-m zai.glm-5.3").o
      let r = runIn("-mzai.glm-5.3")
      check r.code == 3
      check head(r.o) == head(expect)

suite "cli snap workspace entry":
  var tmp, proj, dataDir, cfgDir: string

  setup:
    tmp = getTempDir() / ("3code-cli-snap-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp)
    let savedCwd = getCurrentDir()
    setCurrentDir(tmp)
    tmp = getCurrentDir()
    setCurrentDir(savedCwd)
    proj = tmp / "proj"
    dataDir = tmp / "data"
    cfgDir = tmp / "cfg"
    createDir(proj)
    createDir(dataDir)
    createDir(cfgDir)
    writeFile(proj / "notes.md", "hello snap\n")

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc envTable(): StringTableRef =
    spawnEnv({"XDG_DATA_HOME": dataDir, "XDG_CONFIG_HOME": cfgDir})

  proc runIn(envCwd: string; args: openArray[string]): tuple[o: string, code: int] =
    let cmd = binPath().quoteShell & " " & args.mapIt(it.quoteShell).join(" ")
    let (outp, code) = execCmdEx(cmd, {poStdErrToStdOut, poUsePath, poDaemon},
                                 envTable(), envCwd)
    result = (outp.strip(), code)

  proc waitLockContent(lockPath: string): string =
    for i in 0 ..< 600:
      if fileExists(lockPath):
        let content = try: readFile(lockPath).strip except CatchableError: ""
        if content.len > 0: return content
      sleep 50
    ""

  proc startParked(envCwd: string; args: openArray[string]): Process =
    startProcess(binPath(), args = @args, workingDir = envCwd,
                 env = envTable(), options = {poStdErrToStdOut, poUsePath})

  proc seedSession(stamp, cwd: string) =
    let dir = dataDir / "3code" / "sessions"
    createDir(dir)
    writeFile(dir / (stamp & ".3log"),
      "session " & stamp & " profile=stub cwd=" & cwd & "\n\n" &
      "system\n  sys\n\nuser\n  hello " & stamp & "\n\n")
    appendIndexAt(dataDir / "3code" / "session-paths", cwd, stamp)

  proc heldLockSession(envCwd: string; args: openArray[string];
                       lockTarget: string): string =
    let lockPath = dirLockPathFor(lockTarget)
    try: removeFile(lockPath) except OSError: discard
    let p = startParked(envCwd, args)
    let content = waitLockContent(lockPath)
    if content.len > 0: result = content.splitLines[^1]
    p.inputStream().close()
    discard p.waitForExit()
    close(p)

  test "fresh named entry creates the workspace and locks only the snap":
    let snapPath = proj / ".3code" / "snaps" / "alpha"
    let p = startParked(proj, @["snap", "alpha"])
    let content = waitLockContent(dirLockPathFor(snapPath))
    check content.len > 0
    check dirExists(snapPath)
    let m = validateSnapWorkspace(snapPath)
    check m.name == "alpha"
    check m.parent == proj
    check readFile(snapPath / "notes.md") == "hello snap\n"
    check readFile(snapPath / ".3code" / "snapshot" / "notes.md") ==
      "hello snap\n"
    check fileExists(proj / ".3code" / "snaps" / ".gitignore")
    check fileExists(proj / ".3code" / "snaps" / "CACHEDIR.TAG")
    check not probeOsLockHeld(dirLockPathFor(proj))
    p.inputStream().close()
    discard p.waitForExit()
    close(p)
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "-s NAME reports the new workspace it created":
    # `:snap NAME` prints the created notice; the shell entry says the
    # same when it builds a new workspace, and reopening reports reuse.
    let fresh = runIn(proj, ["-s", "announced", "-l"])
    check fresh.code == 3
    check "snap 'announced' created; working in " in fresh.o
    let again = runIn(proj, ["-s", "announced", "-l"])
    check "created; working in" notin again.o
    check "Continuing existing snap 'announced' (created " in again.o

  test "-s NAME locks the snapshot, not the parent, so snapshots share the directory":
    # `3code -s foo` is named snapshot entry. The process cwd becomes
    # `.3code/snaps/foo` and the directory lock is that workspace's:
    # the invocation directory stays free, a second name can run beside
    # the first, and a held parent lock does not block entry.
    # A usable provider keeps the process parked at the prompt. Without
    # one an ancestor store that sets `current` exits after the lock, and
    # a second snapshot cannot be observed beside a live holder.
    createDir(cfgDir / "3code")
    writeFile(cfgDir / "3code" / "config",
      "[settings]\ncurrent = \"stub.stub-model\"\nsandbox = off\n\n" &
      "[provider]\nname = \"stub\"\nurl = \"http://127.0.0.1:9/v1\"\n" &
      "key = \"test\"\nmodels = \"stub-model\"\n")
    # Names distinct from the suite's other `alpha` workspace, and lock
    # files cleared first: a same-second temp path can reuse a previous
    # test's lock file, which would look held before this process creates
    # anything.
    let alpha = proj / ".3code" / "snaps" / "side"
    let beta = proj / ".3code" / "snaps" / "other"
    let gamma = proj / ".3code" / "snaps" / "third"
    for target in [alpha, beta, gamma, proj]:
      try: removeFile(dirLockPathFor(target)) except OSError: discard
    var heldParent = false
    defer:
      if heldParent: releaseDirLock(proj)
    proc stop(p: Process) =
      if p == nil: return
      try: p.inputStream().close() except CatchableError: discard
      discard p.waitForExit()
      close(p)
    let p = startParked(proj, @["-s", "side"])
    defer: stop(p)
    check waitLockContent(dirLockPathFor(alpha)).len > 0
    check dirExists(alpha)
    check validateSnapWorkspace(alpha).name == "side"
    check not probeOsLockHeld(dirLockPathFor(proj))
    let q = startParked(proj, @["--snap", "other"])
    defer: stop(q)
    check waitLockContent(dirLockPathFor(beta)).len > 0
    check probeOsLockHeld(dirLockPathFor(alpha))
    check probeOsLockHeld(dirLockPathFor(beta))
    check not probeOsLockHeld(dirLockPathFor(proj))
    acquireDirLock(proj, "")
    heldParent = true
    let g = startParked(proj, @["-sthird"])
    defer: stop(g)
    check waitLockContent(dirLockPathFor(gamma)).len > 0
    check probeOsLockHeld(dirLockPathFor(alpha))
    check probeOsLockHeld(dirLockPathFor(beta))

  test "named reuse preserves edits and timestamp and prints the age":
    let snapPath = proj / ".3code" / "snaps" / "alpha"
    let first = runIn(proj, ["snap", "alpha", "-l"])
    check first.code == 3
    check ("no saved sessions for " & snapPath) in first.o
    let before = readFile(snapPath / ".3code" / "manifest.json")
    writeFile(snapPath / "notes.md", "edited in snap\n")
    let again = runIn(proj, ["snap", "alpha", "-l"])
    check again.code == 3
    check "Continuing existing snap 'alpha' (created " in again.o
    check " ago)" in again.o
    check ("no saved sessions for " & snapPath) in again.o
    check readFile(snapPath / ".3code" / "manifest.json") == before
    check readFile(snapPath / "notes.md") == "edited in snap\n"
    check readFile(snapPath / ".3code" / "snapshot" / "notes.md") ==
      "hello snap\n"
    check readFile(proj / "notes.md") == "hello snap\n"
    let upper = runIn(proj, ["snap", "ALPHA", "-l"])
    check "Continuing existing snap 'alpha' (created " in upper.o

  test "direct and named entry share one workspace and its history":
    let snapPath = proj / ".3code" / "snaps" / "alpha"
    let betaPath = proj / ".3code" / "snaps" / "beta"
    check runIn(proj, ["snap", "alpha", "-l"]).code == 3
    check runIn(proj, ["snap", "beta", "-l"]).code == 3
    seedSession("20260101T110000", proj)
    let namedNo = runIn(proj, ["snap", "alpha", "-r"])
    check namedNo.code == 3
    check ("no saved sessions for " & snapPath) in namedNo.o
    let directNo = runIn(betaPath, ["-r"])
    check directNo.code == 3
    check ("no saved sessions for " & betaPath) in directNo.o
    seedSession("20260102T120000", snapPath)
    seedSession("20260103T130000", betaPath)
    let directList = runIn(snapPath, ["-l"])
    check directList.code == 0
    check "Continuing existing snap 'alpha' (created " in directList.o
    check "20260102T120000" in directList.o
    check "20260103T130000" notin directList.o
    check "20260101T110000" notin directList.o
    let namedList = runIn(proj, ["snap", "alpha", "-l"])
    check namedList.code == 0
    check "Continuing existing snap 'alpha' (created " in namedList.o
    check "20260102T120000" in namedList.o
    check "20260101T110000" notin namedList.o
    check heldLockSession(proj, @["snap", "alpha", "-r"], snapPath) ==
      "20260102T120000"
    check heldLockSession(snapPath, @["-r"], snapPath) == "20260102T120000"
    let fresh = heldLockSession(snapPath, @[], snapPath)
    check fresh.len > 0
    check fresh != "20260102T120000"
    check fresh != "20260101T110000"

  test "snap -l lists the snapshots of this tree, not the parent's sessions":
    seedSession("20260101T110000", proj)
    let none = runIn(proj, ["snap", "-l"])
    check none.code == 3
    check ("no snapshots for " & proj) in none.o
    check "20260101T110000" notin none.o
    discard runIn(proj, ["snap", "alpha", "-l"])
    discard runIn(proj, ["snap", "beta", "-l"])
    let listed = runIn(proj, ["snap", "-l"])
    check listed.code == 0
    check "alpha" in listed.o
    check "beta" in listed.o
    check "(created " in listed.o
    check " ago)" in listed.o
    check "20260101T110000" notin listed.o
    # Every spelling of the same request answers the same listing.
    for args in [@["-s", "-l"], @["-l", "-s"], @["-ls"],
                 @["--snap", "--list"]]:
      let r = runIn(proj, args)
      check r.code == 0
      check "alpha" in r.o
      check "beta" in r.o
    # The plain listing still shows this directory's sessions only.
    let plain = runIn(proj, ["-l"])
    check plain.code == 0
    check "20260101T110000" in plain.o
    check "alpha" notin plain.o
    # Inside a snapshot the parent's store is listed, marked at the
    # process's own workspace.
    let inside = runIn(proj / ".3code" / "snaps" / "alpha",
                       ["snap", "-l"])
    check inside.code == 0
    check "* alpha" in inside.o
    check "* beta" notin inside.o

  test "-rs NAME stacks like -r -s NAME":
    let snapPath = proj / ".3code" / "snaps" / "alpha"
    discard runIn(proj, ["snap", "alpha", "-l"])
    seedSession("20260101T110000", snapPath)
    seedSession("20260102T120000", snapPath)
    check heldLockSession(proj, @["-rs", "alpha"], snapPath) ==
      "20260102T120000"
    check heldLockSession(proj, @["-r", "-s", "alpha"], snapPath) ==
      "20260102T120000"
    # A value option still takes its value attached when the trailing
    # letters cannot be a stack, and with a separator when they can.
    check heldLockSession(proj, @["-rs", "alpha", "-r1"], snapPath) ==
      "20260101T110000"

  test "a held snap refuses a second entry in either style":
    let snapPath = proj / ".3code" / "snaps" / "alpha"
    let holder = startParked(proj, @["snap", "alpha"])
    let held = waitLockContent(dirLockPathFor(snapPath))
    check held.len > 0
    let named = runIn(proj, ["snap", "alpha"])
    check named.code == 3
    check "already open" in named.o
    let resumed = runIn(proj, ["snap", "alpha", "-r"])
    check resumed.code == 3
    check "already open" in resumed.o
    let direct = runIn(snapPath, [])
    check direct.code == 3
    check "already open" in direct.o
    check readFile(snapPath / "notes.md") == "hello snap\n"
    holder.inputStream().close()
    discard holder.waitForExit()
    close(holder)
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "ignore flags select the captured files":
    writeFile(proj / ".gitignore", "ignored.txt\n")
    writeFile(proj / "ignored.txt", "ignored\n")
    writeFile(proj / "custom.txt", "custom\n")
    writeFile(proj / "keep.md", "keep\n")
    let alt = tmp / "altignore"
    writeFile(alt, "custom.txt\n")
    let r = runIn(proj, ["snap", "flags", "--ignore-file", alt,
                         "--no-gitignore", "-l"])
    check r.code == 3
    let ws = proj / ".3code" / "snaps" / "flags"
    check fileExists(ws / "keep.md")
    check fileExists(ws / "ignored.txt")
    check not fileExists(ws / "custom.txt")
    let m = validateSnapWorkspace(ws)
    check "gitignore\t0" in m.policy
    let d = runIn(proj, ["snap", "default", "-l"])
    check d.code == 3
    let dw = proj / ".3code" / "snaps" / "default"
    check fileExists(dw / "keep.md")
    check fileExists(dw / "custom.txt")
    check not fileExists(dw / "ignored.txt")

  test "snap drop discards a snapshot from the shell":
    # The named form works from the parent tree; the bare form works from
    # inside the snapshot directory. Only that snapshot is removed: the
    # parent's files and the store's cache markers stay.
    let snap = proj / ".3code" / "snaps" / "dropper"
    check runIn(proj, ["snap", "dropper", "-l"]).code == 3
    check dirExists(snap)
    writeFile(snap / "notes.md", "edited in the snap\n")
    let dropped = runIn(proj, ["snap", "drop", "dropper"])
    check dropped.code == 0
    check ("snap 'dropper' discarded; working in " & proj) in dropped.o
    check not dirExists(snap)
    check readFile(proj / "notes.md") == "hello snap\n"
    check fileExists(proj / ".3code" / "snaps" / ".gitignore")
    check fileExists(proj / ".3code" / "snaps" / "CACHEDIR.TAG")
    let insidePath = proj / ".3code" / "snaps" / "outside"
    check runIn(proj, ["snap", "outside", "-l"]).code == 3
    let inside = runIn(insidePath, ["snap", "drop"])
    check inside.code == 0
    check ("snap 'outside' discarded; working in " & proj) in inside.o
    check not dirExists(insidePath)
    let missing = runIn(proj, ["snap", "drop", "ghost"])
    check missing.code != 0
    check "does not exist" in missing.o
    let nowhere = runIn(proj, ["snap", "drop"])
    check nowhere.code != 0
    check "not inside a snapshot" in nowhere.o
    check not dirExists(proj / ".3code" / "snaps" / "ghost")

  test "snap apply merges a snapshot back and retires it":
    let snap = proj / ".3code" / "snaps" / "merger"
    check runIn(proj, ["snap", "merger", "-l"]).code == 3
    writeFile(snap / "notes.md", "hello snap edited\n")
    writeFile(snap / "snap_only.txt", "new\n")
    writeFile(proj / "parent_only.txt", "parent\n")
    let applied = runIn(proj, ["snap", "apply", "merger"])
    check applied.code == 0
    check ("snap 'merger' applied (2 files); working in " & proj) in applied.o
    check readFile(proj / "notes.md") == "hello snap edited\n"
    check readFile(proj / "snap_only.txt") == "new\n"
    check readFile(proj / "parent_only.txt") == "parent\n"
    check not dirExists(snap)
    check fileExists(proj / ".3code" / "snaps" / ".gitignore")
    # The bare form runs from inside the snapshot directory, and `yes` is
    # accepted like the REPL's `:snap apply yes`.
    let insidePath = proj / ".3code" / "snaps" / "inner"
    check runIn(proj, ["snap", "inner", "-l"]).code == 3
    writeFile(insidePath / "inner.txt", "inner\n")
    let inside = runIn(insidePath, ["snap", "apply", "yes"])
    check inside.code == 0
    check "snap 'inner' applied (1 file)" in inside.o
    check readFile(proj / "inner.txt") == "inner\n"
    check not dirExists(insidePath)

  test "snap apply merges a spanning conflict with one possible outcome":
    # snap rewrote line 2 and line 5; the parent rewrote lines 2-3 into the
    # text the snap's line-2 rewrite already produces. Both sides spell the
    # same span, so there is nothing to choose: the shell applies it with
    # no provider configured and no confirmation.
    writeFile(proj / "span.txt", "a\nb\nc\nd\ne\n")
    let snap = proj / ".3code" / "snaps" / "spanner"
    check runIn(proj, ["snap", "spanner", "-l"]).code == 3
    writeFile(snap / "span.txt", "a\nX\nc\nd\nZ\n")
    writeFile(proj / "span.txt", "a\nX\nc\nd\ne\n")
    let applied = runIn(proj, ["snap", "apply", "spanner"])
    check applied.code == 0
    check "proposed resolutions" notin applied.o
    check readFile(proj / "span.txt") == "a\nX\nc\nd\nZ\n"
    check not dirExists(snap)

  test "snap apply refuses a real conflict with no provider configured":
    writeFile(proj / "conflict.txt", "a\nb\nc\n")
    let snap = proj / ".3code" / "snaps" / "conflicted"
    check runIn(proj, ["snap", "conflicted", "-l"]).code == 3
    writeFile(snap / "conflict.txt", "a\nsnap-b\nc\n")
    writeFile(proj / "conflict.txt", "a\nparent-b\nc\n")
    let refused = runIn(proj, ["snap", "apply", "conflicted"])
    check refused.code != 0
    check "conflicting hunks need a provider" in refused.o
    check readFile(proj / "conflict.txt") == "a\nparent-b\nc\n"
    check dirExists(snap)

  test "a bare run outside a snap creates nothing and holds no lock":
    let bare = tmp / "bare"
    createDir(bare)
    let r = runIn(bare, ["-l"])
    check r.code == 3
    check ("no saved sessions for " & bare) in r.o
    check not dirExists(bare / ".3code")
    let lockPath = dirLockPathFor(bare)
    check not probeOsLockHeld(lockPath)
    let bareRun = runIn(bare, [])
    check bareRun.code != 0
    check not dirExists(bare / ".3code")
    check not probeOsLockHeld(lockPath)
    check (not fileExists(lockPath)) or readFile(lockPath).strip.len == 0

  test "bare snap: -r never resolves the parent's history":
    # Bare `3code snap` has no workspace yet: its history is the selected
    # snap's, which is empty. The parent's saved sessions must never be
    # offered, listed or resumed.
    let bareProj = tmp / "pending"
    createDir(bareProj)
    writeFile(bareProj / "notes.md", "pending snap\n")
    seedSession("20260105T090000", bareProj)
    let res = runIn(bareProj, ["snap", "-r"])
    check res.code == 3
    check "no saved sessions for a new snap" in res.o
    check "20260105T090000" notin res.o
    check ("no saved sessions for " & bareProj) notin res.o
    let listed = runIn(bareProj, ["snap", "-l"])
    check listed.code == 3
    check ("no snapshots for " & bareProj) in listed.o
    check "20260105T090000" notin listed.o
    let found = runIn(bareProj, ["snap", "-f"])
    check found.code == 3
    check "no sessions for a new snap" in found.o
    check "20260105T090000" notin found.o
    # Nothing was created and no directory lock is held for the parent.
    check not dirExists(bareProj / ".3code")
    let lockPath = dirLockPathFor(bareProj)
    check not probeOsLockHeld(lockPath)
    check (not fileExists(lockPath)) or readFile(lockPath).strip.len == 0

suite "cli --config switch":
  # -c/--config redirects the config file. The observable used here: a
  # file that sets `current` without a [provider] section dies naming
  # configPath(), which only happens because the file was actually read
  # (the `current` came from it); without -c an isolated XDG goes to the
  # first-run wizard instead.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-cfg-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp)

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc runIn(flags: string): tuple[o: string, code: int] =
    let env = spawnEnv({"XDG_DATA_HOME": tmp, "XDG_CONFIG_HOME": tmp})
    let (outp, code) = execCmdEx(binPath().quoteShell & " " & flags,
                                 {poStdErrToStdOut, poUsePath, poDaemon},
                                 env, tmp)
    result = (outp.strip(), code)

  test "-c reads the named file":
    writeFile(tmp / "cfg", "[settings]\ncurrent = \"x\"\n")
    let r = runIn("-c " & (tmp / "cfg").quoteShell)
    check r.code == 3  # ExitConfig
    check "no [provider] section" in r.o
    check (tmp / "cfg") in r.o

  test "--config=VALUE form works too":
    writeFile(tmp / "cfg", "[settings]\ncurrent = \"x\"\n")
    let r = runIn("--config=" & (tmp / "cfg").quoteShell)
    check r.code == 3  # ExitConfig
    check "no [provider] section" in r.o

  test "-c with a missing file is benign, not a die":
    # A missing config has always been the first-run state; -c pointing
    # at nothing must keep that meaning (wizard on EOF stdin aborts with
    # a config exit), not turn into a new error.
    let dirt = pollutingAncestorConfig(tmp)
    if dirt.len > 0:
      echo "skip: machine ancestor config " & dirt & " owns the walk"
      skip()
    else:
      let r = runIn("-c " & (tmp / "nope").quoteShell)
      check r.code == 3
      check "no [provider] section" notin r.o

  test "--config without a value errors":
    let r = runIn("--config")
    check r.code == 2
    check "requires a value" in r.o

  test "-h documents the switch":
    let r = run(["-h"])
    check r.code == 2
    check "--config FILE" in r.o
    check "--config-clear" in r.o

suite "cli config layer stack":
  # Repeatable -c and the -C clear. Same observable as the --config
  # suite: a layer that sets `current` without a [provider] section
  # dies naming the file that contributed it, which only happens when
  # the file was actually read. The isolated XDG root carries a user
  # config with a current of its own, so a run that ignores it (a
  # missing -c layer, or the empty -C stack) reaches the wizard
  # instead of dying — the suppression side of each rule.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-stack-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp / "xdg" / "3code")
    writeFile(tmp / "xdg" / "3code" / "config",
      "[settings]\ncurrent = \"user.pin\"\n")

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc runIn(flags: string): tuple[o: string, code: int] =
    let env = spawnEnv({"XDG_DATA_HOME": tmp,
                         "XDG_CONFIG_HOME": tmp / "xdg"})
    let (outp, code) = execCmdEx(binPath().quoteShell & " " & flags,
                                 {poStdErrToStdOut, poUsePath, poDaemon},
                                 env, tmp)
    result = (outp.strip(), code)

  proc layer(name, current: string) =
    writeFile(tmp / name, "[settings]\ncurrent = \"" & current & "\"\n")

  test "-c twice: the later file wins":
    layer("a", "a.m")
    layer("b", "b.m")
    let r = runIn("-c " & (tmp / "a").quoteShell &
                  " -c " & (tmp / "b").quoteShell)
    check r.code == 3
    check (tmp / "b") in r.o
    check (tmp / "a") notin r.o

  test "-C resets: -c a -C b reads only b":
    layer("a", "a.m")
    layer("b", "b.m")
    let r = runIn("-c " & (tmp / "a").quoteShell &
                  " -C " & (tmp / "b").quoteShell)
    check r.code == 3
    check (tmp / "b") in r.o
    check (tmp / "a") notin r.o

  test "-C a -c b keeps both layers":
    layer("a", "a.m")
    layer("b", "b.m")
    let r = runIn("-C " & (tmp / "a").quoteShell &
                  " -c " & (tmp / "b").quoteShell)
    check r.code == 3
    check (tmp / "b") in r.o

  test "a missing later layer falls back to the earlier one":
    layer("a", "a.m")
    let r = runIn("-c " & (tmp / "a").quoteShell &
                  " -c " & (tmp / "gone").quoteShell)
    check r.code == 3
    check (tmp / "a") in r.o

  test "bare -C names the existing user config, not a first run":
    # First run means no config file anywhere. -C reads nothing, but the
    # write target exists, so this is a config problem, not a first run:
    # the run names the file instead of opening the wizard.
    let r = runIn("-C")
    check r.code == 0
    check "no usable provider in" in r.o
    check (tmp / "xdg" / "3code" / "config") in r.o

  test "-C also drops the user global":
    layer("a", "a.m")
    let r = runIn("-C " & (tmp / "a").quoteShell)
    check r.code == 3
    check (tmp / "a") in r.o
    check "user.pin" notin r.o

  test "--config-clear=FILE form works":
    layer("a", "a.m")
    let r = runIn("--config-clear=" & (tmp / "a").quoteShell)
    check r.code == 3
    check (tmp / "a") in r.o

  test "a bare -C before the prompt is not a usage error":
    let r = runIn("-C")
    check r.code != 2

suite "cli project-local config discovery":
  # `.3code/config` found by walking up from the working directory joins
  # the read stack last: a repo pin beats the user config, and `-C` opts
  # out. Every run's cwd is a tmp tree (the suite's own), so a
  # developer's real pin can never leak into these results.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-proj-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp / "xdg" / "3code")
    writeFile(tmp / "xdg" / "3code" / "config", "[settings]\n")
    createDir(tmp / "repo" / "sub")
    createDir(tmp / "repo" / ".3code")
    writeFile(tmp / "repo" / ".3code" / "config",
      "[settings]\ncurrent = \"pin.m\"\n")

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc projCfg(): string =
    # The walked project layer prints as the child's getcwd() reports it,
    # and getcwd resolves symlinks - macOS TMPDIR lives under /var, which
    # is /private/var to the kernel - so canonicalize every expectation.
    expandFilename(tmp / "repo" / ".3code" / "config")

  proc runIn(cwd, flags: string): tuple[o: string, code: int] =
    let env = spawnEnv({"XDG_DATA_HOME": tmp,
                         "XDG_CONFIG_HOME": tmp / "xdg"})
    let (outp, code) = execCmdEx(binPath().quoteShell & " " & flags,
                                 {poStdErrToStdOut, poUsePath, poDaemon},
                                 env, cwd)
    result = (outp.strip(), code)

  test "a subdir run reads the repo-root .3code/config":
    let r = runIn(tmp / "repo" / "sub", "")
    check r.code == 3
    check "no [provider] section" in r.o
    check projCfg() in r.o

  test "the project pin beats an explicit -c layer":
    writeFile(tmp / "layer", "[settings]\ncurrent = \"layer.m\"\n")
    let r = runIn(tmp / "repo" / "sub", "-c " & (tmp / "layer").quoteShell)
    check r.code == 3
    check projCfg() in r.o

  test "-C skips the walk entirely":
    # The cleared stack reads nothing, so the run cannot die on the
    # project pin: it names the (unread) user global instead, and the
    # walked project layer never appears.
    let r = runIn(tmp / "repo" / "sub", "-C")
    check r.code == 0
    check "no usable provider in" in r.o
    check (tmp / "xdg" / "3code" / "config") in r.o
    check projCfg() notin r.o

  test "a directory without a store reads the user config only":
    # No ancestor carries a .3code/config, so the run names the user
    # global (its [settings] carries no pin, so no die) and never the
    # repo pin.
    let r = runIn(tmp, "")
    check r.code == 0
    check "no usable provider in" in r.o
    check (tmp / "xdg" / "3code" / "config") in r.o
    check projCfg() notin r.o

  test "-h lists the stack with the project layer":
    let r = runIn(tmp / "repo" / "sub", "-h")
    check r.code == 2
    check "config read (later wins): " & (tmp / "xdg" / "3code" / "config") &
          ", " & projCfg() in r.o
    check "config write: " & (tmp / "xdg" / "3code" / "config") in r.o

  test "a project provider inherits key and url from the user config":
    # The API-key-less project file pattern: the user config carries the
    # secret, the repo pins models. Observable: with the inherited key
    # the profile builds, so the run passes the config stage instead of
    # dying at it (no config die in the output).
    writeFile(tmp / "xdg" / "3code" / "config", """
[settings]

[provider]
name = "pin"
url = "https://example/v1"
key = "secret"
models = "other"
""")
    writeFile(tmp / "repo" / ".3code" / "config", """
[settings]
current = "pin.m"

[provider]
name = "pin"
models = "m"
""")
    let r = runIn(tmp / "repo" / "sub", "")
    check "no [provider] section" notin r.o
    check "url not set" notin r.o
    check "key not set" notin r.o

suite "cli syntax errors do no startup work":
  # All argument parsing and syntax validation must complete and bail before
  # any side-effecting startup runs — in particular skill extraction, which
  # writes to `XDG_DATA_HOME/3code/skills/`. A usage error that creates that
  # directory is paying load-then-fail overhead. These run against an
  # isolated XDG_DATA_HOME so the skills dir is a clean signal.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-noop-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp)

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc runIn(envCwd: string; flags: string): tuple[o: string, code: int] =
    when defined(windows):
      let cmd = "cmd /c set XDG_DATA_HOME=" & tmp & "&& " &
                quoteShell(binPath()) & " " & flags
      let (outp, code) = execCmdEx(cmd, workingDir = envCwd)
      result = (outp.strip(), code)
    else:
      let cmd = "XDG_DATA_HOME=" & tmp.quoteShell & " " &
                binPath().quoteShell & " " & flags
      let (outp, code) = execCmdEx(cmd, workingDir = envCwd)
      result = (outp.strip(), code)

  proc skillsDirExists(): bool = dirExists(tmp / "3code" / "skills")

  test "bad --resume id bails before skill extraction":
    # A bogus --resume id is validated before side-effecting startup, so the
    # skills dir is never created. A positional prompt alongside --resume is
    # now legitimate (run once resumed), so only the id is rejected.
    let r = runIn(tmp, "--resume=does-not-exist extra")
    check r.code == 3  # ExitConfig
    check "session not found" in r.o
    check not skillsDirExists()

  test "unknown option bails before skill extraction":
    let r = runIn(tmp, "--nope")
    check r.code == 2
    check "unknown option: --nope" in r.o
    check not skillsDirExists()

  test "-l with no sessions bails before skill extraction":
    let r = runIn(tmp, "-l")
    check r.code == 3  # ExitConfig
    check "no saved sessions for" in r.o
    check not skillsDirExists()

  test "option missing its value bails before skill extraction":
    let r = runIn(tmp, "--model")
    check r.code == 2
    check "requires a value" in r.o
    check not skillsDirExists()

suite "sandbox subcommand (built-in sandwall)":
  # `3code sandbox` is the sandbox backend the bash tool re-execs. It must
  # dispatch before any other startup (no TLS, no config, no sandbox file)
  # and confine the command via the OS-native backend.
  var boxTmp: string
  var backendWorks: bool  # does this kernel/OS actually support confinement?

  setup:
    boxTmp = getTempDir() / ("3code-box-" & $getCurrentProcessId() & "deny" &
                              $epochTime().int64)
    createDir(boxTmp)
    # Probe once: run a trivial confined command AND verify the fence
    # actually holds (a write outside the writable root must fail). Since
    # sandwall's landlock degrade a failed layer prints a notice and lets
    # the command run unconfined, a zero exit no longer proves the backend
    # applied: on hosts where the kernel refuses (arm64 CI runners deny
    # prctl(NO_NEW_PRIVS), observed 2026-11) the exit is 0 but the fence
    # is absent, and the confinement assertions below must skip instead
    # of failing. The dispatch/arg-parsing assertions stay unconditional
    # since they don't depend on the backend.
    let leakProbe = getTempDir() / ("3code-box-probe-" & $getCurrentProcessId())
    removeFile(leakProbe)
    backendWorks =
      run(["sandbox", "restrict", boxTmp, "--", "true"]).code == 0 and
      run(["sandbox", "restrict", boxTmp, "--", "touch",
           leakProbe]).code != 0 and
      not fileExists(leakProbe)
    removeFile(leakProbe)

  teardown:
    removeDir(boxTmp)

  test "sandbox with no args prints usage":
    let r = run(["sandbox"])
    check r.code == 0
    check "3code sandbox" in r.o
    check "restrict" in r.o

  test "sandbox unknown subcommand errors":
    let r = run(["sandbox", "nope"])
    check r.code == 2
    check "unknown subcommand" in r.o

  test "sandbox restrict runs a command":
    if backendWorks:
      let r = run(["sandbox", "restrict", boxTmp, "--", "echo", "confined-ok"])
      check r.code == 0
      check "confined-ok" in r.o
    else:
      skip()

  test "sandbox restrict blocks writes outside the writable path":
    # Writable path is boxTmp; a write to its sibling must fail with
    # EACCES (Permission denied) at the syscall level, proving the
    # kernel backend is actually applied, not just parsed. We use `touch`
    # as a plain argv (no shell redirect) so the unquoted `run` join can't
    # be reinterpreted by execCmdEx's shell.
    if backendWorks:
      let outside = getTempDir() / ("3code-box-leak-" & $epochTime().int64)
      let r = run(["sandbox", "restrict", boxTmp, "--", "touch", outside])
      check r.code != 0
      # macOS Seatbelt reports the blocked syscall as EPERM ("Operation
      # not permitted") where Linux Landlock reports EACCES.
      check "Permission denied" in r.o or "Operation not permitted" in r.o
      check not fileExists(outside)
    else:
      skip()

  test "sandbox --policy confines per the policy file":
    # The bash tool launches box with --policy instead of resolved paths;
    # the box process must load the policy itself. Policy: writable cwd
    # (bare +), deny everything else. A write inside the project works,
    # a write outside fails.
    if backendWorks:
      let proj = boxTmp / "proj"
      createDir(proj)
      # `allow ./` is the project tree: a path rule covers the whole
      # tree, so the touch below lands inside it.
      writeFile(proj / ".sandbox", "deny /\n" & baselinePolicyText & "allow ./\n")
      let inside = proj / "ok.txt"
      let rIn = run(["sandbox", "--policy", proj / ".sandbox",
                     "restrict", "--", "touch", inside])
      check rIn.code == 0
      check fileExists(inside)
      let outside = getTempDir() / ("3code-box-poleak-" & $epochTime().int64)
      let rOut = run(["sandbox", "--policy", proj / ".sandbox",
                      "restrict", "--", "touch", outside])
      check rOut.code != 0
      check not fileExists(outside)
      # A fully locked policy (no writable root) is accepted: the touch
      # simply has nowhere legal to land.
      writeFile(proj / ".sandbox", "deny /\n" & baselinePolicyText)
      let rLock = run(["sandbox", "--policy", proj / ".sandbox",
                       "restrict", "--", "true"])
      check rLock.code == 0
    else:
      skip()

  test "sandbox --policy enforces dynamic directory tokens":
    # A `$var` target is resolved inside the box process too: run from a
    # subdirectory of a git fixture and check `$tmp` and `$repo` land
    # where the parent process resolves them, while anything outside
    # stays denied.
    if backendWorks and not defined(windows):
      let repo = boxTmp / "dynrepo"
      let sub = repo / "a" / "b"
      createDir(sub)
      createDir(repo / ".git")
      let pol = repo / ".3code" / "sandbox"
      createDir(pol.parentDir)
      writeFile(pol, "ask /\n" & baselinePolicyText &
        "allow $usertmp\nallow $repo\nreadonly $bin\n")
      let tmpDir = boxTmp / "tmp"
      createDir(tmpDir)
      let env = newStringTable()
      for k, v in envPairs(): env[k] = v
      env["TMPDIR"] = tmpDir
      proc runInSub(args: seq[string]): tuple[o: string, code: int] =
        let cmd = binPath().quoteShell & " " &
          args.mapIt(it.quoteShell).join(" ")
        let (outp, code) = execCmdEx(cmd, {poStdErrToStdOut, poUsePath}, env, sub)
        (outp.strip(), code)
      let inTmp = tmpDir / "ok.txt"
      let rTmp = runInSub(@["sandbox", "--policy", pol, "restrict", "--",
                           "touch", inTmp])
      check rTmp.code == 0
      check fileExists(inTmp)
      let inRepo = repo / "root.txt"
      let rRepo = runInSub(@["sandbox", "--policy", pol, "restrict", "--",
                            "touch", inRepo])
      check rRepo.code == 0
      check fileExists(inRepo)
      let outside = boxTmp / "outside.txt"
      removeFile(outside)
      let rOut = runInSub(@["sandbox", "--policy", pol, "restrict", "--",
                           "touch", outside])
      check rOut.code != 0
      check not fileExists(outside)
    else:
      skip()

  test "sandbox --policy enforces rules literally without hidden baseline":
    # Removing an OS baseline line from the policy must actually deny it
    # in the kernel sandbox rather than keeping a hidden grant in sandwall.
    when defined(posix):
      if backendWorks:
        let proj = boxTmp / "proj_literal"
        createDir(proj)
        let pol = proj / ".sandbox"
        # Minimal exec baseline WITHOUT /etc.
        when defined(macosx):
          let noEtc = "deny /\nreadonly /usr\nreadonly /bin\nreadonly /sbin\n" &
            "readonly /System\nreadonly /Library\nreadonly /private/var/db/dyld\n" &
            "allow /dev/null\nallow ./\n"
        else:
          let noEtc = "deny /\nreadonly /usr\nreadonly /bin\nreadonly /sbin\n" &
            "readonly /lib\nreadonly /lib64\nreadonly /lib32\n" &
            "allow /dev/null\nallow ./\n"
        writeFile(pol, noEtc)
        let rDenied = run(["sandbox", "--policy", pol, "restrict", "--",
                           "cat", "/etc/hosts"])
        check rDenied.code != 0
        when defined(macosx):
          writeFile(pol, noEtc & "readonly /etc\nreadonly /private/etc\n")
        else:
          writeFile(pol, noEtc & "readonly /etc\n")
        let rAllowed = run(["sandbox", "--policy", pol, "restrict", "--",
                            "cat", "/etc/hosts"])
        check rAllowed.code == 0
      else:
        skip()
    else:
      skip()

  test "sandbox exec failure omits internal wrapper arguments and explains policy denial":
    when defined(posix):
      let shExe = findExe("sh")
      if backendWorks and shExe.len > 0:
        let proj = boxTmp / "proj_exec_err"
        createDir(proj)
        let pol = proj / ".sandbox"
        # Deny everything except the project dir so exec of the shell fails
        # with EACCES/EPERM (as happens with a legacy policy missing baseline
        # system paths).
        writeFile(pol, "deny /\nallow ./\n")
        let r = run(["sandbox", "--policy", pol, "restrict", "--", shExe, "-c",
                     "exec \"/bin/bash\" \"/tmp/3code_bash_secret/cmd.sh\" <\"/tmp/3code_bash_secret/stdin\" 2>&1"])
        check r.code == 127
        check ("cannot execute " & shExe) in r.o
        check "cmd.sh" notin r.o
        check "3code_bash_secret" notin r.o
        check "policy may be missing system paths" in r.o
      else:
        skip()
    else:
      skip()

  test "sandbox --policy reloads edits between launches":
    # Two launches, policy tightened in between: the second launch must
    # enforce the new file contents without any parent-side reload.
    if backendWorks:
      let proj = boxTmp / "proj2"
      createDir(proj)
      let pol = proj / ".sandbox"
      let target = proj / "t.txt"
      writeFile(pol, "deny /\n" & baselinePolicyText & "allow ./\n")
      check run(["sandbox", "--policy", pol, "restrict", "--", "touch", target]).code == 0
      removeFile(target)
      writeFile(pol, "deny /\n" & baselinePolicyText)
      check run(["sandbox", "--policy", pol, "restrict", "--", "touch", target]).code != 0
      check not fileExists(target)
    else:
      skip()

  test "sandbox drops inherited LD_PRELOAD entries the policy denies":
    # LD_PRELOAD is inherited into the box process; an entry the domain
    # denies cannot be mapped by the confined child, where ld.so would
    # print "cannot be preloaded" on the command's own stderr on every
    # exec. Drop it instead of handing it down.
    when defined(linux) and not defined(android):
      var libPath = ""
      for line in lines("/proc/self/maps"):
        let p = line.split(' ')[^1].strip
        if p.endsWith(".so") or ".so." in p:
          let base = p.extractFilename
          if base.startsWith("libc.so") or base.startsWith("libm.so") or
             base.startsWith("libpthread") or base.startsWith("libdl.so") or
             base.startsWith("librt.so") or base.startsWith("ld-linux"):
            continue
          libPath = p
          break
      if not backendWorks or libPath.len == 0:
        skip()
      else:
        let proj = boxTmp / "projpreload"
        createDir(proj)
        let pol = proj / ".sandbox"
        writeFile(pol, "readonly /usr\nreadonly /lib\nreadonly /lib64\n" &
                       "readonly /bin\nallow ./\n")
        # A copy outside every granted root: the box process itself is still
        # unconfined and maps it fine, the confined child may not.
        let hidden = getTempDir() / ("3code-box-hidden-" &
                                     $getCurrentProcessId() & ".so")
        copyFile(libPath, hidden)
        defer: removeFile(hidden)
        let cmd = "LD_PRELOAD=" & quoteShell(hidden) & " " &
                  quoteShell(binPath()) & " sandbox --policy " &
                  quoteShell(pol) & " restrict -- sh -c " &
                  quoteShell("printf '[%s]' \"$LD_PRELOAD\"")
        let (outp, code) = execCmdEx(cmd)
        check code == 0
        # Box degradation notices (no userns on this host) ride the merged
        # stderr; they are not the child's output, so strip only the box's
        # own `3code sandbox:` lines before checking the child printed nothing.
        let childOut = outp.splitLines()
          .filterIt(not it.startsWith("3code sandbox:")).join("\n")
        check childOut.strip == "[]"
        check "cannot be preloaded" notin outp
    else:
      skip()

  test "sandbox --policy keeps the policy file read-only inside":
    # The policy file is readable (box reads it to load) but never
    # writable from inside the sandbox, even under `allow /`.
    if backendWorks:
      let proj = boxTmp / "projguard"
      createDir(proj)
      let pol = proj / ".sandbox"
      writeFile(pol, "allow /\n")
      let r = run(["sandbox", "--policy", pol, "restrict", "--",
                   "sh", "-c", "echo pwned >> " & quoteShell(pol)])
      when defined(linux):
        # Landlock unions rules within a layer: a read-only rule cannot
        # subtract write from a writable root, so on Linux the append
        # succeeds (and exits 0). Seatbelt/Windows subtract; there the
        # write fails.
        skip()
      else:
        check r.code != 0
        check readFile(pol) == "allow /\n"
    else:
      skip()

  test "sandbox --policy never warns about a writable policy file":
    # The single policy file always sits under the writable project dir;
    # the old `is under a writable rule` warning was removed because the
    # implicit guard (the parent always denies the two policy file
    # paths, and box carries that deny into the kernel backends).
    if backendWorks:
      let proj = boxTmp / "proj3"
      createDir(proj / ".3code")
      writeFile(proj / ".3code" / "sandbox",
        "deny /\n" & baselinePolicyText & "allow ./\n")
      let r = run(["sandbox", "--policy", proj / ".3code" / "sandbox",
                   "restrict", "--", "true"])
      check r.code == 0
      check "writable rule" notin r.o
    else:
      skip()

  test "sandbox hands the command a controlling terminal when /dev/tty is granted":
    # setsid() drops the launcher's controlling terminal, and /dev/tty
    # resolves to the session's ctty by definition: without one the open
    # is ENXIO no matter what the policy granted. A policy `allow
    # /dev/tty` therefore comes with a private pty as the command's ctty
    # (terminal emulators open /dev/tty at startup); without the grant
    # nothing changes. /proc/self/stat field 7 is tty_nr, 0 when the
    # session has no controlling terminal.
    when defined(linux):
      if backendWorks and ptyAvailable():
        proc ttyNr(policy: string): int =
          let r = run(["sandbox", "--policy", policy, "restrict", "--",
                       "sh", "-c", "awk '{print $7}' /proc/self/stat"])
          check r.code == 0
          parseInt(r.o)
        let withGrant = boxTmp / "tty-policy"
        writeFile(withGrant, baselinePolicyText & "allow /dev/tty\n")
        check ttyNr(withGrant) != 0
        let withoutGrant = boxTmp / "no-tty-policy"
        writeFile(withoutGrant, baselinePolicyText & "allow /dev/pts\n")
        check ttyNr(withoutGrant) == 0
      else:
        skip()
    else:
      skip()

suite "wall subcommand (built-in sandwall wall)":
  # `3code wall` exposes the network firewall: proxy, connect, and the
  # Windows setup entry points. POSIX runs test dispatch and the proxy
  # end-to-end over loopback only.

  test "wall with no args prints usage":
    let r = run(["wall"])
    check r.code == 0
    check "3code wall" in r.o
    check "proxy" in r.o

  test "wall unknown subcommand errors":
    let r = run(["wall", "nope"])
    check r.code == 2
    check "unknown subcommand" in r.o

  test "wall connect without HOST PORT errors":
    let r = run(["wall", "connect"])
    check r.code == 2

  test "setup is a no-op on posix":
    when defined(posix):
      let r = run(["setup"])
      check r.code == 2
      check "only available on Windows" in r.o
      let r2 = run(["unsetup"])
      check r2.code == 2
      check "only available on Windows" in r2.o

  when defined(posix):
    test "wall proxy enforces the allowlist end to end":
      # Loopback-only end-to-end: spawn `3code wall proxy` with a temp
      # policy, then CONNECT through it with a raw socket. Allowed
      # 127.0.0.1:<echo> tunnels; denied.example is refused.
      let dir = getTempDir() / ("3code-wall-" & $getCurrentProcessId() & "deny" &
                                $epochTime().int64)
      createDir(dir)
      defer: removeDir(dir)
      let pol = dir / "policy"
      writeFile(pol, "deny /\nallow " & dir & "\nallow 127.0.0.1\n")
      # pick a free proxy port
      let probe = newSocket(buffered = false)
      probe.bindAddr(Port(0), "127.0.0.1")
      let proxyPort = probe.getLocalAddr()[1]
      probe.close()
      # one-shot echo server on its own port
      let echoSock = newSocket(buffered = false)
      echoSock.setSockOpt(OptReuseAddr, true)
      echoSock.bindAddr(Port(0), "127.0.0.1")
      echoSock.listen()
      let echoPort = echoSock.getLocalAddr()[1]
      let proxy = startProcess(binPath(), args = ["wall", "proxy",
          "--policy", pol, "--port", $int(proxyPort), "-v"],
          options = {poStdErrToStdOut, poParentStreams})
      defer:
        proxy.terminate()
        discard proxy.waitForExit(5000)
        proxy.close()
        echoSock.close()
      # give the listener a moment, then CONNECT allowed target. All
      # tunnel I/O is raw posix with a deadline: std/net's buffered
      # sockets either hide the header remainder in an internal buffer
      # or wait on data the select-based recv never sees (both bit this
      # test), and an unbounded posix.recv hangs the suite forever when
      # the child proxy dies mid-test.
      sleep(500)
      proc posixRecvAll(fd: SocketHandle; minLen: int;
                        term = ""): string =
        ## Read until minLen bytes (or `term` appears). Raises on a 10s
        ## data deadline - `check` inside a proc does not abort it.
        var buf = newString(4096)
        var waited = 0
        while result.len < minLen or
            (term.len > 0 and term notin result):
          var fds = [TPollfd(fd: fd.cint, events: POLLIN, revents: 0)]
          doAssert posix.poll(addr fds[0], 1, 100) >= 0
          if fds[0].revents == 0:
            waited += 100
            doAssert waited < 10_000, "no data for 10s"
            continue
          let n = posix.recv(fd, addr buf[0], 4096, 0'i32)
          doAssert n > 0, "peer closed"
          result.add buf[0 ..< n]
      proc posixSend(fd: SocketHandle; data: string) =
        check posix.send(fd, data.cstring, data.len, 0'i32) == data.len
      var c = newSocket(buffered = false)
      defer: c.close()
      var connected = false
      for attempt in 0..<5:
        try:
          c.connect("127.0.0.1", proxyPort, timeout = 5000)
          connected = true
          break
        except OSError:
          # Listener may need another beat on a loaded host; a failed
          # connect leaves the socket unusable, so retry on a fresh one.
          c.close()
          sleep(300)
          c = newSocket(buffered = false)
      check connected
      posixSend(c.getFd(), "CONNECT 127.0.0.1:" & $int(echoPort) &
        " HTTP/1.1\r\n\r\n")
      check "200" in posixRecvAll(c.getFd(), 0, "\r\n\r\n")
      let efd = posix.accept(echoSock.getFd(), nil, nil)
      check efd.int >= 0
      posixSend(c.getFd(), "ping-through-wall")
      check posixRecvAll(efd, "ping-through-wall".len) == "ping-through-wall"
      posixSend(efd, "pong-back")
      check posixRecvAll(c.getFd(), "pong-back".len) == "pong-back"
      discard posix.close(efd)
      # The proxy serves connections sequentially (fork-safety, see
      # sandwall wall/proxy.nim): the idle tunnel above would block any
      # second connection, so close it before testing the deny.
      c.close()
      # denied host: proxy refuses the CONNECT
      let d = newSocket(buffered = false)
      defer: d.close()
      d.connect("127.0.0.1", proxyPort, timeout = 5000)
      posixSend(d.getFd(), "CONNECT denied.example:443 HTTP/1.1\r\n\r\n")
      check "200" notin posixRecvAll(d.getFd(), 0, "\r\n\r\n")

suite "cli provider subcommand":
  # `3code provider ...` manages the config without the TTY wizard.
  # Each test gets an isolated XDG_CONFIG_HOME so the real config is
  # never touched; the binary is the real one (binPath), matching the
  # rest of this file.
  var tmp: string

  setup:
    tmp = getTempDir() / ("3code-cli-prov-" & $getCurrentProcessId() & "deny" &
                          $epochTime().int64)
    createDir(tmp)

  teardown:
    if dirExists(tmp): removeDir(tmp)

  proc runP(args: openArray[string]): tuple[o: string, code: int] =
    let env = spawnEnv({"XDG_DATA_HOME": tmp, "XDG_CONFIG_HOME": tmp})
    let cmd = binPath().quoteShell & " " & args.mapIt(it.quoteShell).join(" ")
    let (outp, code) = execCmdEx(cmd, {poStdErrToStdOut, poUsePath, poDaemon},
                                env, tmp)
    result = (outp.strip(), code)

  proc configText(): string =
    let p = tmp / "3code" / "config"
    if fileExists(p): readFile(p) else: ""

  test "list with no providers":
    let r = runP(["provider", "list"])
    check r.code == 0
    check r.o == "no providers configured"

  test "add with a catalog name and key writes the config":
    let r = runP(["provider", "add", "mistral", "--key", "k"])
    check r.code == 0
    check "added mistral" in r.o
    let cfg = configText()
    check "name = \"mistral\"" in cfg
    check "url = \"https://api.mistral.ai/v1\"" in cfg
    check "key = \"k\"" in cfg
    check "glm-5.3" in cfg  # curated default models
    check "current = \"mistral." in cfg

  test "add with --models stores exactly those models":
    let r = runP(["provider", "add", "zai", "--key", "k",
                  "--models", "glm-5.3 glm-5.3-flash"])
    check r.code == 0
    let cfg = configText()
    check "models = \"glm-5.3 glm-5.3-flash\"" in cfg

  test "add rejects unknown known-good models":
    let r = runP(["provider", "add", "zai", "--key", "k",
                  "--models", "not-a-model"])
    check r.code == 3
    check "unknown known-good model: not-a-model" in r.o
    check configText() == ""  # nothing written

  test "add rejects a duplicate provider":
    discard runP(["provider", "add", "mistral", "--key", "k"])
    let r = runP(["provider", "add", "mistral", "--key", "k2"])
    check r.code == 3
    check "already configured: mistral" in r.o

  test "add without a key errors":
    let r = runP(["provider", "add", "mistral"])
    check r.code == 3
    check "api key required (--key)" in r.o

  test "add infers the provider from an api key entry":
    let r = runP(["provider", "add", "sk-or-v1-fake"])
    check r.code == 0
    check "added openrouter" in r.o
    check "url = \"https://openrouter.ai/api/v1\"" in configText()

  test "add with a url needs --experimental":
    let r = runP(["provider", "add", "https://x.example/v1", "--key", "k"])
    check r.code == 3
    check "custom urls need --experimental" in r.o
    let r2 = runP(["-x", "provider", "add", "https://x.example/v1",
                   "--key", "k", "--models", "m"])
    check r2.code == 0
    # defaultNameFromUrl takes the second label from the right
    check "added x" in r2.o

  test "add a local preset needs no key and no flag":
    let r = runP(["provider", "add", "ollama", "--models",
                  "llama3.2:latest Qwen/Qwen3-8B"])
    check r.code == 0
    check "added ollama (2 models)" in r.o
    # The local category surfaces its family and off-table token defaults.
    check "family: other" in r.o
    check ".3code/other.txt overrides its prompt" in r.o
    check "local defaults: 128k context" in r.o
    check "8192 max output" in r.o
    let cfg = configText()
    check "name = \"ollama\"" in cfg
    check "url = \"http://localhost:11434/v1\"" in cfg
    check "key = \"local\"" in cfg
    check "models = \"llama3.2:latest Qwen/Qwen3-8B\"" in cfg
    check "current = \"ollama.llama3.2:latest\"" in cfg

  test "add a LAN url needs no key and no flag":
    let r = runP(["provider", "add", "http://192.168.1.50:8080/v1",
                  "--models", "hf.co/a/Repo-GGUF"])
    check r.code == 0
    check "added ip-192-168-1-50" in r.o
    let cfg = configText()
    check "url = \"http://192.168.1.50:8080/v1\"" in cfg
    check "key = \"local\"" in cfg
    check "models = \"hf.co/a/Repo-GGUF\"" in cfg

  test "local models keep arbitrary ids verbatim":
    discard runP(["provider", "add", "ollama", "--models",
                  "llama3.2:latest"])
    let r = runP(["provider", "models", "ollama", "Qwen/Qwen3-8B",
                  "qwen3-8b", "mlx-community/Qwen3.6-30B-A3B:latest"])
    check r.code == 0
    check "ollama: 3 models" in r.o
    let cfg = configText()
    check "models = \"Qwen/Qwen3-8B qwen3-8b " &
          "mlx-community/Qwen3.6-30B-A3B:latest\"" in cfg

  test "models replaces the list and repairs current":
    discard runP(["provider", "add", "zai", "--key", "k",
                  "--models", "glm-5.3 glm-5.2"])
    let r = runP(["provider", "models", "zai", "glm-5.2"])
    check r.code == 0
    check "zai: 1 models" in r.o
    let cfg = configText()
    check "models = \"glm-5.2\"" in cfg
    check "current = \"zai.glm-5.2\"" in cfg

  test "models on an unknown provider errors":
    let r = runP(["provider", "models", "nope", "glm-5.3"])
    check r.code == 3
    check "unknown provider: nope" in r.o

  test "rm removes the provider and re-points current":
    discard runP(["provider", "add", "zai", "--key", "k"])
    discard runP(["provider", "add", "mistral", "--key", "k"])
    let r = runP(["provider", "rm", "zai"])
    check r.code == 0
    check "removed zai" in r.o
    let cfg = configText()
    check "name = \"zai\"" notin cfg
    check "current = \"mistral." in cfg

  test "add discovers a local server's models when --models is omitted":
    let srv = newCliModelsServer()
    defer: srv.stop()
    let r = runP(["provider", "add",
                  "http://127.0.0.1:" & $srv.port & "/v1"])
    check r.code == 0
    check "added ip-127-0-0-1 (2 models)" in r.o
    let cfg = configText()
    check "key = \"local\"" in cfg
    check "models = \"llama3.2:latest Qwen/Qwen3-8B\"" in cfg

  test "rm of the last provider clears current":
    discard runP(["provider", "add", "zai", "--key", "k"])
    let r = runP(["provider", "rm", "zai"])
    check r.code == 0
    check "current = \"\"" in configText()

  test "unknown subcommand prints usage":
    let r = runP(["provider", "bogus"])
    check r.code == 2
    check "usage: 3code provider" in r.o

  test "-c redirects the provider subcommand":
    let cfgPath = tmp / "other.cfg"
    let r = runP(["provider", "-c", cfgPath, "add", "mistral", "--key", "k"])
    check r.code == 0
    check fileExists(cfgPath)
    check "name = \"mistral\"" in readFile(cfgPath)

  test "a prompt mentioning provider is not hijacked":
    # `provider` must be the leading bare word to dispatch; a prompt
    # like `3code add a provider for x` still runs as a prompt (it fails
    # here on the isolated config's wizard abort, which is the point:
    # it did NOT run the provider subcommand).
    let r = runP(["add", "a", "provider", "for", "x"])
    check "usage: 3code provider" notin r.o
    check "unknown subcommand" notin r.o

  test "-h documents the subcommand":
    let r = runP(["-h"])
    check r.code == 2
    check "3code provider add" in r.o

suite "deleted working directory":
  # Repro of the unhandled getCurrentDir OSError at startup: a terminal
  # left in a deleted directory (rebuilt clone, tmpclean sweep). A launch
  # must refuse at the startup gate with the cwd message and ExitConfig —
  # not stack-trace mid-startup, and not silently re-root the session at
  # "/" (safeCwd's fallback). POSIX only: Windows refuses to delete a
  # process's current directory, so the scenario cannot be built there.
  proc runFromGoneCwd(extra: string): tuple[o: string, code: int] =
    var tmp = getTempDir() / ("3code-cwd-gone-" & $getCurrentProcessId())
    createDir(tmp)
    defer:
      if dirExists(tmp): removeDir(tmp)
    # cd in, delete the dir from under the shell, then exec: the child
    # starts with a cwd the filesystem no longer names. Deterministic —
    # no spawn/delete race. env REPLACES the environment, so PATH and
    # TMPDIR ride along (same reason as the dir-lock tests above).
    let env = spawnEnv({"XDG_DATA_HOME": tmp, "XDG_CONFIG_HOME": tmp})
    let (outp, code) = execCmdEx(
      "cd " & tmp.quoteShell & " && rmdir " & tmp.quoteShell &
        " && exec " & binPath().quoteShell & " " & extra,
      {poStdErrToStdOut, poUsePath, poDaemon}, env)
    result = (outp, code)

  test "interactive launch dies with a straight error":
    when defined(posix):
      let (outp, code) = runFromGoneCwd("")
      check code == 3
      check "the working directory no longer exists" in outp
      check "unhandled exception" notin outp
    else:
      skip()

  test "headless launch exits 3 with no output":
    when defined(posix):
      let (outp, code) = runFromGoneCwd("--headless gone-cwd")
      check code == 3
      check outp.strip() == ""
    else:
      skip()
