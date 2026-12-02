discard """
  # The ask verb's in-process half (coverage decisions, denial-path
  # extraction, the ask rule root, and the grant that rewrites the
  # active policy file). The interactive half, meaning question
  # rendering, key capture and the retry, is pty-level and covered by
  # the tty suite; these tests pin the pure logic it sits on.
  #
  # checkRawPath and friends reload the policy via getCurrentDir(), so
  # each test chdirs into its fixture project and restores cwd on
  # teardown, like test_sandbox_traversal.
"""
import std/[unittest, os, strutils]
import threecode/sandbox
import threecode/dirsettings
import threecode/ui
import threecode/fatprompt/runtime

proc newFixture(name: string): tuple[base, proj: string] =
  let base = getTempDir() / ("3code_asktest_" & name & "_" & $getCurrentProcessId())
  if dirExists(base): removeDir(base)
  result = (base, base / "proj")
  createDir(result.proj / "vault")
  createDir(result.proj / "locked")
  writeFile(result.proj / "vault" / "k.txt", "x")
  writeFile(result.proj / ".sandbox",
    "deny /\nallow ./\nask ./vault\ndeny ./locked\n")

proc enterProj(proj: string) =
  setCurrentDir(proj)

template withPolicy(proj: string; body: untyped) =
  # Inlined (template) so unittest's `check` macros keep the enclosing
  # test's status context; a closure would break them.
  let prevCwd = getCurrentDir()
  let wasActive = sandbox.active
  let saved = sandbox.current
  enterProj(proj)
  sandbox.active = true
  sandbox.current = sandbox.loadPolicy(proj)
  try:
    body
  finally:
    sandbox.active = wasActive
    sandbox.current = saved
    setCurrentDir(prevCwd)

suite "ask coverage":
  test "ask-covered path, hard deny, and unmentioned path":
    let (base, proj) = newFixture("coverage")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.askCoveredPath(proj / "vault" / "k.txt")
      check sandbox.askCoveredPath("vault/k.txt")
      # a hard deny and the deny-by-default fallthrough never ask
      check not sandbox.askCoveredPath(proj / "locked" / "x")
      check not sandbox.askCoveredPath("/etc/passwd")
      # writable paths are not asks
      check not sandbox.askCoveredPath(proj / "plain.txt")

  test "ask denies reads and writes at the in-process gate":
    let (base, proj) = newFixture("gate")
    defer: removeDir(base)
    withPolicy(proj):
      let wr = sandbox.checkRawPath(proj / "vault" / "k.txt", needsWrite = true)
      check not wr.allowed
      check "denied" in wr.reason
      let rd = sandbox.checkRawPath(proj / "vault" / "k.txt", needsWrite = false)
      check not rd.allowed

suite "denied path extraction":
  test "redirect mutation target wins":
    let (base, proj) = newFixture("mut")
    defer: removeDir(base)
    withPolicy(proj):
      let p = sandbox.deniedAskPath(
        "echo hi > vault/new.txt",
        "sh: line 1: vault/new.txt: Permission denied\n")
      check p == "vault/new.txt"

  test "scraped from coreutils-style error lines":
    let (base, proj) = newFixture("scrape")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.deniedAskPath("somecmd",
        "touch: cannot touch '" & proj / "vault" / "t" &
        "': Permission denied\n") == proj / "vault" / "t"
      check sandbox.deniedAskPath("cp a b",
        "cp: cannot create regular file '" & proj / "vault" / "c" &
        "': Permission denied\n") == proj / "vault" / "c"
      # a denial whose path is NOT ask-covered (hard deny or elsewhere)
      # yields nothing: the ask flow must not fire
      check sandbox.deniedAskPath("touch x",
        "touch: cannot touch '" & proj / "locked" / "x" &
        "': Permission denied\n") == ""

  test "bash wrapper prefix does not shadow the denied path":
    # `cmd.sh: line 4: <bin>: Permission denied` names the wrapper
    # script earlier in the line; under a bare `ask /` floor the wrapper
    # path itself classifies as ask-covered and used to win the scan,
    # so the gate never fired for the binary that was really denied.
    let (base, proj) = newFixture("wrapper")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\n")
    withPolicy(proj):
      let bin = getHomeDir() / ".nimble" / "bin" / "nim"
      check sandbox.askCoveredPath(bin)
      check sandbox.deniedAskPath(bin & " c -r x.nim",
        "/tmp/3code_bash_1/cmd.sh: line 4: " & bin &
        ": Permission denied\n") == bin

  test "bare cwd token from ls scrapes":
    # `ls` in a fenced cwd prints "cannot open directory '.': Permission
    # denied"; the quoted '.' followed by a colon must survive the
    # quote/punctuation stripping and classify as the ask-covered cwd.
    let (base, proj) = newFixture("dotask")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask ./\n")
    withPolicy(proj):
      check sandbox.askCoveredPath(".")
      check sandbox.deniedAskPath("ls",
        "ls: cannot open directory '.': Permission denied\n") == "."
      # a directory the policy never mentions still yields nothing
      let other = base / "other"
      createDir(other)
      check sandbox.deniedAskPath("ls /x",
        "ls: cannot open directory '" & other &
        "': Permission denied\n") == ""

  test "windows denial shape scrapes too":
    let (base, proj) = newFixture("winshape")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.denialShaped("Access is denied.\n")
      check sandbox.denialShaped("sh: vault/out.txt: Permission denied\n")
      check sandbox.denialShaped("mv: Operation not permitted\n")
      check not sandbox.denialShaped("denied\n")
      # the cmd.exe / native-tool shape carries the Windows message; a
      # path-shaped token still scrapes, and the parsed redirect target
      # still wins (the line itself has no path)
      check sandbox.deniedAskPath("copy a b",
        "copy: cannot copy '" & proj / "vault" / "w" &
        "': Access is denied.\n") == proj / "vault" / "w"
      check sandbox.deniedAskPath("cmd /c echo x > vault/out.txt",
        "Access is denied.\n") == "vault/out.txt"

  test "no path in the output, no ask":
    let (base, proj) = newFixture("nopath")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.deniedAskPath("mystery", "EACCES\n") == ""
      check sandbox.deniedAskPath("mystery", "denied\n") == ""

suite "ask rule root":
  test "last covering ask rule is the root":
    let (base, proj) = newFixture("root")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.askRuleRoot(proj / "vault" / "k.txt") ==
        expandFilename(proj / "vault")
      # relative form resolves the same (expandFilename: macOS temp dirs
      # live behind a /var -> /private/var symlink the rule walk resolves)
      check sandbox.askRuleRoot("vault/sub/deep.txt") ==
        expandFilename(proj / "vault")

suite "grant":
  test "grant appends allow to the active file and flips the gate":
    let (base, proj) = newFixture("grant")
    defer: removeDir(base)
    withPolicy(proj):
      let root = sandbox.askRuleRoot(proj / "vault" / "k.txt")
      check sandbox.grantAskAllow(root)
      # file rewritten: ask replaced by allow for that target
      let text = readFile(proj / ".sandbox")
      check "allow ./vault" in text
      # in-memory policy reloaded: the path is writable now
      check sandbox.checkRawPath(proj / "vault" / "new.txt",
        needsWrite = true).allowed

  test "broad grant supersedes the ask mask":
    # allow ./ appended after ask ./vault must un-ask the subtree in the
    # consumed form too, or the kernel mask would outlive the grant
    let (base, proj) = newFixture("broad")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.grantAskAllow(proj)
      let r = sandbox.current.resolve()
      check (proj / "vault") notin r.denied
      check sandbox.checkRawPath(proj / "vault" / "x",
        needsWrite = true).allowed

  test "grant materializes a policy file when only the default text is active":
    # No policy file anywhere up the tree and no user file: the
    # effective rules are the built-in default text (readPolicyText),
    # whose `ask /` floor is exactly what fires the gate. The grant
    # must land in a materialized repo file, not refuse at the
    # missing-file guard and turn the offered one-key grant into
    # "policy update failed".
    let base = getTempDir() / ("3code_asktest_default_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    createDir(base / "proj")
    # Canonical spelling: macOS temp dirs live behind /var -> /private/var,
    # and getCurrentDir() after enterProj resolves it, so the dirs store the
    # grant writes (storeDirFor(getCurrentDir())) and the path this test
    # reads (repoPolicyPath(proj)) must mangle the same string or the file
    # lands under private_var_... and the read looks for var_....
    let proj = expandFilename(base / "proj")
    defer: removeDir(base)
    let prevCfg = getEnv("XDG_CONFIG_HOME")
    putEnv("XDG_CONFIG_HOME", base / "cfg")
    defer: putEnv("XDG_CONFIG_HOME", prevCfg)
    # Isolate the ancestor cascade too: the fixture lives under /tmp, and
    # a real /tmp/.3code/sandbox (any session that ever ran with cwd=/tmp)
    # would otherwise win the cascade and absorb the grant. dirconfig=user
    # routes every store slot through the isolated config root instead.
    let prevDirCfg = dirsettings.dirConfigLocation
    dirsettings.dirConfigLocation = "user"
    defer: dirsettings.dirConfigLocation = prevDirCfg
    withPolicy(proj):
      check sandbox.askCoveredPath("/etc/hosts")
      check sandbox.grantAskAllow("/etc/hosts")
      let text = readFile(sandbox.repoPolicyPath(proj))
      check "allow ./" in text
      check "allow /etc/hosts" in text
      check sandbox.checkRawPath("/etc/hosts", needsWrite = false).allowed

suite "allow-dir path shaping":
  test "dirComponent: existing dir stays, file yields parent, bare name dots":
    let (base, proj) = newFixture("dircomp")
    defer: removeDir(base)
    check sandbox.dirComponent(proj / "vault") == proj / "vault"
    check sandbox.dirComponent(proj / "vault" / "k.txt") == proj / "vault"
    check sandbox.dirComponent("k.txt") == "."
    check sandbox.dirComponent("") == "."

suite "subpath allow widening":
  test "an allow under a directory ask grants the ask root":
    # No subpath allow pierces the kernel mask an ask DIRECTORY plants
    # over the subtree, so a file-scoped grant would persist while the
    # retry is still denied. The grant widens to the root - the
    # narrowest rule that actually lifts the fence - and flips the ask
    # rule in place.
    let (base, proj) = newFixture("widen")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.grantAskAllow(proj / "vault" / "k.txt")
      let text = readFile(proj / ".sandbox")
      check "allow ./vault" in text
      check "ask ./vault" notin text
      check sandbox.checkRawPath(proj / "vault" / "k.txt",
        needsWrite = true).allowed

suite "spelled ask-answer commands":
  test "askAnswerOf accepts :allow, :allow-dir, :deny and keeps deferrals":
    # The gate answers only bare forms; any explicit path defers like
    # the ordinary mutating command it defers to.
    check askAnswerOf(":allow") == 'a'
    check askAnswerOf(":a") == 'a'
    check askAnswerOf(":allow-dir") == 'A'
    check askAnswerOf(":f") == 'A'
    check askAnswerOf(":deny") == 'd'
    check askAnswerOf(":d") == 'd'
    check askAnswerOf(":allow ./x") == '\0'
    check askAnswerOf(":allow-dir ./x") == '\0'
    check askAnswerOf(":deny ./x") == '\0'
    check askAnswerOf(":sandbox allow ./x") == '\0'

suite "ask answers never ride the draft":
  test "isAskAnswerLine recognizes every bare answer spelling":
    # The Ctrl-key answer path drops a buffer holding one of these
    # instead of stashing it: a stashed answer preloads the next
    # prompt in this session and, via the draft sidecar, a new
    # session's startup - after the decision was already sent.
    for cmd in [":a", ":allow", ":f", ":allow-dir", ":d", ":deny",
                " :a ", ":sandbox allow @d", ":sandbox deny @d"]:
      check isAskAnswerLine(cmd)
    for notAns in ["", "hello", ":a ./x", ":sandbox allow ./x",
                   ":model", "explain :a"]:
      check not isAskAnswerLine(notAns)
