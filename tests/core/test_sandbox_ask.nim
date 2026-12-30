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
import std/[unittest, os, strutils, json, sequtils, net]
import threecode/[sandbox, sandboxcmd, toolstream, wallproxy]
import threecode/util
import threecode/dirsettings
import threecode/[ui, minline, session, types, display, turns, engine]
import threecode/fatprompt/rendering
import ttty/grid
import threecode/fatprompt/runtime

const
  relSep = when defined(windows): "\\" else: "/"
  relCur = "." & relSep
  relVault = relCur & "vault"
  etcHostsShown = when defined(windows): "\\etc\\hosts" else: "/etc/hosts"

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

suite "read (read allowed, write asks)":
  test "reads pass the in-process gate, a write asks":
    let (base, proj) = newFixture("read")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "deny /\nallow ./\nread ./vault\n")
    withPolicy(proj):
      let k = proj / "vault" / "k.txt"
      check sandbox.checkRawPath(k, needsWrite = false).allowed
      let wr = sandbox.checkRawPath(k, needsWrite = true)
      check not wr.allowed
      # the write is ask-redeemable, never a hard denial
      check sandbox.askCoveredPath(k)
      check not sandbox.askCoveredPath(k, forWrite = false)
      check sandbox.askRuleRoot(k) == expandFilename(proj / "vault")
      check not sandbox.hardDeniedEvent(
        sandbox.DenyEvent(op: doWrite, call: "openat", path: k))
      # a plain ask still asks for a read, and a hard deny asks for nothing
      check sandbox.askCoveredPath("/etc/passwd", forWrite = false) == false
      check not sandbox.askCoveredPath(proj / "locked" / "x")
  test "resolve fences a read like a readonly rule":
    let (base, proj) = newFixture("read_resolve")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "deny /\nallow ./\nread ./vault/\n")
    withPolicy(proj):
      let r = sandbox.resolve(sandbox.current)
      check (proj / "vault").normalizedPath in r.readonly
      check (proj / "vault").normalizedPath notin r.writable
  test "`:sandbox read P` writes the rule and renders it":
    let (base, proj) = newFixture("read_cmd")
    defer: removeDir(base)
    withPolicy(proj):
      let cmd = parseSandboxCmd(":sandbox read ./vault")
      check cmd.kind == sckRule and cmd.verb == svReadAsk
      let res = sandbox.applySandboxCmd(cmd, "./vault")
      check res.ok and res.message == "sandbox read ./vault"
      check "read ./vault" in readFile(proj / ".sandbox")
      check "read   ./vault" in sandbox.renderSandbox(sandbox.current)

suite "denied path extraction":
  test "redirect mutation target wins":
    let (base, proj) = newFixture("mut")
    defer: removeDir(base)
    withPolicy(proj):
      let p = sandbox.deniedAskPath(
        "echo hi > vault/new.txt",
        "sh: line 1: vault/new.txt: Permission denied\n")
      check p == "vault/new.txt"

  test "a named denial beats another statement's mutation target":
    # `cp x /dev/null; touch <readonly app>` fails on the app, but the
    # `cp` that succeeded mutates the device node, which `ask /` covers:
    # asking to allow /dev/null names a path the command never failed on,
    # and the widened retry (`allow /dev`) lifts nothing - the reported
    # `w ~/.local/bin/chromeapp` session, whose card offered /dev/null and
    # whose /dev grant did not unblock the write.
    let (base, proj) = newFixture("named")
    defer: removeDir(base)
    createDir(proj / "bin")
    writeFile(proj / ".sandbox", "ask /\nallow ./\nreadonly ./bin\n")
    withPolicy(proj):
      let app = proj / "bin" / "chromeapp"
      let denial = "touch: cannot touch '" & app & "': Permission denied\n"
      check sandbox.deniedAskPath(
        "cp " & (proj / "x") & " /dev/null; touch " & app, denial) == ""
      # the same command without a named denial still falls back to the
      # mutation target (a static binary printing a bare strerror)
      check sandbox.deniedAskPath("cp " & (proj / "x") & " /dev/null",
        "cp: Permission denied\n") == "/dev/null"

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
      # the fixture's `ask ./vault` covers the directory and everything
      # beneath it, so a file in it and a file behind one of its
      # subdirectories both resolve to that ask root
      check sandbox.askRuleRoot(proj / "vault" / "k.txt") ==
        expandFilename(proj / "vault")
      check sandbox.askRuleRoot("vault/sub/deep.txt") ==
        expandFilename(proj / "vault")

  test "a path ask rule covers everything beneath it":
    let (base, proj) = newFixture("rootdeep")
    defer: removeDir(base)
    writeFile(proj / ".sandbox",
      "deny /\nallow ./\nask ./vault\n")
    # relative form resolves the same (expandFilename: macOS temp dirs
    # live behind a /var -> /private/var symlink the rule walk resolves)
    withPolicy(proj):
      check sandbox.askRuleRoot("vault/sub/deep.txt") ==
        expandFilename(proj / "vault")

proc pollutingLegacyAncestor(): string =
  ## Any legacy `.sandbox` at or above getTempDir(). `dirconfig=user`
  ## isolates `.3code/sandbox` store slots under the test's XDG config
  ## root, but `activePolicyPath` still checks legacy `<dir>/.sandbox`
  ## on machine ancestors, so a leftover `/tmp/.sandbox` wins over the
  ## user policy and built-in default.
  for d in dirsettings.ancestorsNearestFirst(getTempDir()):
    let p = d / ".sandbox"
    if fileExists(p): return p
  ""

suite "grant":
  test "grant appends allow to the active file and flips the gate":
    let (base, proj) = newFixture("grant")
    defer: removeDir(base)
    withPolicy(proj):
      let root = sandbox.askRuleRoot(proj / "vault" / "k.txt")
      check sandbox.grantAskAllow(root)
      # file rewritten: ask replaced by allow for that target
      let text = readFile(proj / ".sandbox")
      check ("allow " & relVault) in text
      # in-memory policy reloaded: the path is writable now
      check sandbox.checkRawPath(proj / "vault" / "new.txt",
        needsWrite = true).allowed

  test "a grant opens the folder's whole tree":
    # An ask answer writes `allow <folder>`, and a path rule covers
    # everything under it, so the subdirectories come along.
    let (base, proj) = newFixture("broad")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.grantAskAllow(proj)
      let text = readFile(proj / ".sandbox")
      check ("allow " & relCur & "\n") in text
      check sandbox.checkRawPath(proj / "plain.txt",
        needsWrite = true).allowed
      check sandbox.checkRawPath(proj / "vault" / "sub" / "x",
        needsWrite = true).allowed

  test "broad grant supersedes the ask mask":
    # A broad grant (`allow ./`) appended after `ask ./vault` must
    # un-ask the vault in the consumed form too, or the kernel mask
    # would outlive the grant.
    let (base, proj) = newFixture("broaddeep")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.appendRule(sandbox.sandboxPathInCwd(), relCur, akWritable,
                               atEnd = true)
      let r = sandbox.canonicalRules(sandbox.current).resolve()
      check (proj / "vault") notin r.denied
      check sandbox.checkRawPath(proj / "vault" / "x",
        needsWrite = true).allowed

  test "grant materializes local .3code/sandbox from ancestor policy without editing parent":
    let base = getTempDir() / ("3code_asktest_anc_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    defer: removeDir(base)
    let parentDir = base / "parent"
    let subDir = parentDir / "sub"
    createDir(parentDir / ".3code")
    createDir(subDir)
    let parentPol = parentDir / ".3code" / "sandbox"
    let parentText = "ask /\nallow ./\n"
    writeFile(parentPol, parentText)
    let sub = expandFilename(subDir)
    let prevDirCfg = dirsettings.dirConfigLocation
    dirsettings.dirConfigLocation = "project"
    defer: dirsettings.dirConfigLocation = prevDirCfg
    withPolicy(sub):
      check sandbox.activePolicyPath(sub) == expandFilename(parentPol)
      check sandbox.askCoveredPath("/etc/hosts")
      check sandbox.grantAskAllow("/etc/hosts")
      let localPol = sub / ".3code" / "sandbox"
      check fileExists(localPol)
      let text = readFile(localPol)
      check "ask /" in text
      check "allow ./" in text
      check ("allow " & etcHostsShown) in text
      # Parent policy is completely untouched.
      check readFile(parentPol) == parentText
      check sandbox.activePolicyPath(sub) == localPol
      check sandbox.checkRawPath("/etc/hosts", needsWrite = false).allowed

  test "grant materializes local .3code/sandbox from ancestor legacy .sandbox without editing parent":
    let base = getTempDir() / ("3code_asktest_ancleg_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    defer: removeDir(base)
    let parentDir = base / "parent"
    let subDir = parentDir / "sub"
    createDir(subDir)
    let parentPol = parentDir / ".sandbox"
    let parentText = "ask /\nallow ./\n"
    writeFile(parentPol, parentText)
    let sub = expandFilename(subDir)
    let prevDirCfg = dirsettings.dirConfigLocation
    dirsettings.dirConfigLocation = "project"
    defer: dirsettings.dirConfigLocation = prevDirCfg
    withPolicy(sub):
      check sandbox.activePolicyPath(sub) == expandFilename(parentPol)
      check sandbox.grantAskAllow("/etc/hosts")
      let localPol = sub / ".3code" / "sandbox"
      check fileExists(localPol)
      check ("allow " & etcHostsShown) in readFile(localPol)
      check readFile(parentPol) == parentText
      check sandbox.activePolicyPath(sub) == localPol

  test "deny answer materializes local .3code/sandbox without editing ancestor policy":
    let base = getTempDir() / ("3code_asktest_ancdeny_" & $getCurrentProcessId())
    if dirExists(base): removeDir(base)
    defer: removeDir(base)
    let parentDir = base / "parent"
    let subDir = parentDir / "sub"
    createDir(parentDir / ".3code")
    createDir(subDir)
    let parentPol = parentDir / ".3code" / "sandbox"
    let parentText = "ask /\nallow ./\n"
    writeFile(parentPol, parentText)
    let sub = expandFilename(subDir)
    let prevDirCfg = dirsettings.dirConfigLocation
    dirsettings.dirConfigLocation = "project"
    defer: dirsettings.dirConfigLocation = prevDirCfg
    withPolicy(sub):
      check sandbox.grantAskDeny("/etc/hosts")
      let localPol = sub / ".3code" / "sandbox"
      check fileExists(localPol)
      let text = readFile(localPol)
      check "ask /" in text
      check ("deny " & etcHostsShown) in text
      check readFile(parentPol) == parentText
      check not sandbox.askCoveredPath("/etc/hosts")

  test "grant materializes local policy from user policy without editing user policy":
    let dirt = pollutingLegacyAncestor()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      let base = getTempDir() / ("3code_asktest_user_" & $getCurrentProcessId())
      if dirExists(base): removeDir(base)
      createDir(base / "proj")
      let proj = expandFilename(base / "proj")
      defer: removeDir(base)
      let prevCfg = getEnv("XDG_CONFIG_HOME")
      putEnv("XDG_CONFIG_HOME", base / "cfg")
      defer: putEnv("XDG_CONFIG_HOME", prevCfg)
      let userPol = base / "cfg" / "3code" / "sandbox"
      createDir(userPol.parentDir)
      let userText = "ask /\nallow ./\n"
      writeFile(userPol, userText)
      let prevDirCfg = dirsettings.dirConfigLocation
      dirsettings.dirConfigLocation = "user"
      defer: dirsettings.dirConfigLocation = prevDirCfg
      withPolicy(proj):
        check sandbox.activePolicyPath(proj) == userPol
        check sandbox.askCoveredPath("/etc/hosts")
        check sandbox.grantAskAllow("/etc/hosts")
        let localPol = sandbox.repoPolicyPath(proj)
        check localPol != userPol
        check fileExists(localPol)
        check ("allow " & etcHostsShown) in readFile(localPol)
        # User/system policy is completely untouched.
        check readFile(userPol) == userText
        check sandbox.activePolicyPath(proj) == localPol
        check sandbox.checkRawPath("/etc/hosts", needsWrite = false).allowed

  test "grant materializes a policy file when only the default text is active":
    # No policy file anywhere up the tree and no user file: the
    # effective rules are the built-in default text (readPolicyText),
    # whose `ask /` floor is exactly what fires the gate. The grant
    # must land in a materialized repo file, not refuse at the
    # missing-file guard and turn the offered one-key grant into
    # "policy update failed".
    let dirt = pollutingLegacyAncestor()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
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
        let target = getHomeDir() / ".aws" / "credentials"
        let targetShown = when defined(windows): "~\\.aws\\credentials"
                          else: "~/.aws/credentials"
        check sandbox.askCoveredPath(target)
        check sandbox.grantAskAllow(target)
        let text = readFile(sandbox.repoPolicyPath(proj))
        check ("allow " & relCur) in text
        check ("allow " & targetShown) in text
        check sandbox.checkRawPath(target, needsWrite = false).allowed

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
      check ("allow " & relVault) in text
      check "ask ./vault" notin text
      check sandbox.checkRawPath(proj / "vault" / "k.txt",
        needsWrite = true).allowed

suite "one parse for sandbox commands":
  test "the bare spellings all parse as the same decision":
    # An alias is the same operation spelled differently: `:a`,
    # `:allow` and `:sandbox allow` must be indistinguishable before
    # anything is applied, or one of them drifts (the bug this parse
    # exists to prevent).
    for cmd in [":a", ":allow", ":sandbox allow", ":sb allow", " :a ",
                ":a!"]:
      let sc = parseSandboxCmd(cmd)
      check sc.kind == sckAnswer
      check sc.answer == saAllow
      check isAskAnswer(cmd)
    for cmd in [":f", ":allow-dir"]:
      let sc = parseSandboxCmd(cmd)
      check sc.kind == sckAnswer
      check sc.answer == saAllowDir
    for cmd in [":d", ":deny", ":sandbox deny", ":sb deny"]:
      let sc = parseSandboxCmd(cmd)
      check sc.kind == sckAnswer
      check sc.answer == saDeny

  test "an explicit argument is the ordinary rule operation":
    for cmd in [":a ./x", ":allow ./x", ":sandbox allow ./x",
                ":sb allow ./x"]:
      let sc = parseSandboxCmd(cmd)
      check sc.kind == sckRule
      check sc.verb == svAllow
      check sc.arg == "./x"
      check not isAskAnswer(cmd)
    for cmd in [":d ./x", ":deny ./x", ":sandbox deny ./x"]:
      let sc = parseSandboxCmd(cmd)
      check sc.kind == sckRule
      check sc.verb == svDeny
      check sc.arg == "./x"
    # `@d` is the same variable under its legacy spelling, and an
    # explicit argument like any other: it writes a rule.
    check parseSandboxCmd(":d @d").kind == sckRule
    check parseSandboxCmd(":sandbox allow @d").kind == sckRule
    check not isAskAnswer(":sandbox allow @d")
    # `@^` stays a token until the executor resolves it against the ask.
    check parseSandboxCmd(":d @^").arg == "@^"
    # `:f` keeps its directory conversion, and the path tail keeps its
    # spaces.
    let f = parseSandboxCmd(":f ./vault/k.txt")
    check f.kind == sckRule and f.verb == svAllow and f.dir
    check f.arg == "./vault/k.txt"
    check parseSandboxCmd(":sandbox allow my dir/f.txt").arg == "my dir/f.txt"

  test "status, edit and the invalid verb stay out of the rule path":
    check parseSandboxCmd(":sandbox readonly ./x").verb == svReadonly
    check parseSandboxCmd(":sandbox readonly ./x").kind == sckRule
    check parseSandboxCmd(":sandbox ask ./x").verb == svAsk
    check parseSandboxCmd(":sandbox clear ./x").verb == svClear
    check parseSandboxCmd(":sandbox edit").verb == svEdit
    check parseSandboxCmd(":sandbox edit").kind == sckRule
    check parseSandboxCmd(":sandbox").kind == sckStatus
    check parseSandboxCmd(":sandbox").verb == svShow
    check parseSandboxCmd(":sandbox show").kind == sckStatus
    check parseSandboxCmd(":sandbox on").verb == svOn
    check parseSandboxCmd(":sandbox off").verb == svOff
    check parseSandboxCmd(":sandbox nonsense").kind == sckInvalid
    check parseSandboxCmd(":sandbox nonsense").verbName == "nonsense"
    # Not sandbox commands at all: the ordinary deferral must survive.
    check parseSandboxCmd(":model").kind == sckNone
    check parseSandboxCmd(":s").kind == sckNone
    check parseSandboxCmd(":rd").kind == sckNone
    check parseSandboxCmd("hello").kind == sckNone
    check parseSandboxCmd("").kind == sckNone

suite "sandbox rule executor":
  test "allow, deny, readonly and ask write one rule each":
    let (base, proj) = newFixture("execverbs")
    defer: removeDir(base)
    withPolicy(proj):
      var r = sandbox.applySandboxCmd(parseSandboxCmd(":allow ./vault/k.txt"))
      check r.ok and r.changed and r.addedAllow
      check r.message == "sandbox allow ./vault/k.txt"
      r = sandbox.applySandboxCmd(
        parseSandboxCmd(":sandbox readonly ./locked"))
      check r.ok and r.changed and not r.addedAllow
      check r.message == "sandbox readonly ./locked"
      r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox ask ./vault2"))
      check r.ok and r.changed and not r.addedAllow
      r = sandbox.applySandboxCmd(
        parseSandboxCmd(":sandbox deny ./locked/x.txt"))
      check r.ok and r.changed and not r.addedAllow
      let text = readFile(proj / ".sandbox")
      check ("allow ./vault/k.txt") in text
      check ("readonly ./locked") in text
      check ("ask ./vault2") in text
      check ("deny ./locked/x.txt") in text

  test "an equivalent rule is no change at all":
    let (base, proj) = newFixture("execsame")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.applySandboxCmd(parseSandboxCmd(":allow ./vault/k.txt")).changed
      let r = sandbox.applySandboxCmd(parseSandboxCmd(":allow ./vault/k.txt"))
      check r.ok and not r.changed and not r.addedAllow
      # An upsert of the same target only rewrites the same line.
      check readFile(proj / ".sandbox").count("allow ./vault/k.txt") == 1

  test "clear removes the rule, and a missing rule is an error":
    let (base, proj) = newFixture("execclear")
    defer: removeDir(base)
    withPolicy(proj):
      var r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox clear ./locked"))
      check r.ok and r.changed and not r.addedAllow
      check "deny ./locked" notin readFile(proj / ".sandbox")
      r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox clear ./locked"))
      check not r.ok
      check "no sandbox rule for ./locked" in r.error

  test "removing a deny alone is not adding an allow":
    let (base, proj) = newFixture("execrmdeny")
    defer: removeDir(base)
    withPolicy(proj):
      let r = sandbox.applySandboxCmd(parseSandboxCmd(":deny ./vault/k.txt"))
      check r.ok and r.changed and not r.addedAllow
      let c = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox clear ./locked"))
      check c.ok and c.changed and not c.addedAllow

  test "a mixed edit with an added allow counts as adding an allow":
    # Two rules change in one write: the added allow is what the ask
    # gate retries for, even though the edit also removed something.
    let (base, proj) = newFixture("execmixed")
    defer: removeDir(base)
    let f = proj / ".sandbox"
    writeFile(f, "deny /\nallow ./\nask ./vault\ndeny ./locked\n")
    withPolicy(proj):
      let before = sandbox.ruleKeys(sandbox.sandboxPathInCwd())
      discard sandbox.removeRule(sandbox.sandboxPathInCwd(), "./locked")
      check sandbox.appendRule(sandbox.sandboxPathInCwd(), "./vault/k.txt",
        akWritable)
      let after = sandbox.ruleKeys(sandbox.sandboxPathInCwd())
      check before != after
      check sandbox.lastRuleDiff.added.len > 0
      # The decision is the parsed snapshot, not the display span: the
      # span can include untouched lines between two changes.
      check sandbox.addedAllowRule(before, after)
      let dropOnly = sandbox.ruleKeys(sandbox.sandboxPathInCwd())
      discard sandbox.removeRule(sandbox.sandboxPathInCwd(), "./vault/k.txt")
      check not sandbox.addedAllowRule(dropOnly,
        sandbox.ruleKeys(sandbox.sandboxPathInCwd()))

  test "comments and whitespace are not rule changes":
    let (base, proj) = newFixture("execcomment")
    defer: removeDir(base)
    let f = proj / ".sandbox"
    writeFile(f, "deny /\nallow ./\nask ./vault\n")
    withPolicy(proj):
      let before = sandbox.ruleKeys(f)
      writeFile(f, "# a note about the vault\n\ndeny /\n   allow ./   \n" &
        "ask ./vault\n")
      check sandbox.ruleKeys(f) == before
      # Multiplicity is part of the identity: a second identical rule is
      # one more rule, not a no-op.
      writeFile(f, "deny /\nallow ./\nask ./vault\nallow ./\n")
      check sandbox.ruleKeys(f).len == before.len + 1

  test "a missing argument is an error, and writes nothing":
    let (base, proj) = newFixture("execmissing")
    defer: removeDir(base)
    withPolicy(proj):
      let before = readFile(proj / ".sandbox")
      for cmd in [":sandbox readonly", ":sandbox ask", ":sandbox clear"]:
        let sc = parseSandboxCmd(cmd)
        check sc.kind == sckRule
        let r = sandbox.applySandboxCmd(sc)
        check not r.ok
        check r.error == "missing path"
      check readFile(proj / ".sandbox") == before

  test "a path with spaces stays one target":
    let (base, proj) = newFixture("execspaces")
    defer: removeDir(base)
    writeFile(proj / "sp ace.txt", "x")
    withPolicy(proj):
      let r = sandbox.applySandboxCmd(
        parseSandboxCmd(":sandbox readonly ./sp ace.txt"))
      check r.ok and r.changed
      check ("readonly ./sp ace.txt") in readFile(proj / ".sandbox")

suite "the asked-path variable":
  test "no ask yet is an error before anything is written":
    # `@^` names the ask the user is answering. With no ask in the
    # session there is no target, and that is an error - it must not
    # write a rule whose target is the token itself.
    let (base, proj) = newFixture("var_none")
    defer: removeDir(base)
    withPolicy(proj):
      let before = readFile(proj / ".sandbox")
      for cmd in [":allow @^", ":deny @^", ":sandbox readonly @^",
                  ":sandbox ask @^", ":sandbox clear @^", ":f @^",
                  ":d @d"]:
        let r = sandbox.applySandboxCmd(parseSandboxCmd(cmd))
        check not r.ok
        check "no sandbox ask yet" in r.error
      check readFile(proj / ".sandbox") == before

  test "the token follows the active ask, then the most recent one":
    let (base, proj) = newFixture("var_ask")
    defer: removeDir(base)
    withPolicy(proj):
      sandbox.noteAskRequested(proj / "vault" / "k.txt")
      check sandbox.lastAskDisplayPath() == "./vault/k.txt"
      var r = sandbox.applySandboxCmd(parseSandboxCmd(":allow @^"))
      check r.ok and r.changed and r.addedAllow
      check r.message == "sandbox allow ./vault/k.txt"
      check ("allow ./vault/k.txt") in readFile(proj / ".sandbox")
      # `:f @^` resolves the path first and only then takes its directory.
      sandbox.noteAskRequested(proj / "locked")
      r = sandbox.applySandboxCmd(parseSandboxCmd(":f @^"))
      check r.ok
      check r.message == "sandbox allow ./locked"
      # A second ask with another target moves the session's cursor.
      sandbox.noteAskRequested(proj / "vault" / "k.txt")
      sandbox.noteAskRequested(proj / "locked" / "f.txt")
      check sandbox.lastAskDisplayPath() == "./locked/f.txt"
      r = sandbox.applySandboxCmd(parseSandboxCmd(":d @^"))
      check r.ok and r.changed and not r.addedAllow
      check r.message == "sandbox deny ./locked/f.txt"
      check ("deny ./locked/f.txt") in readFile(proj / ".sandbox")
      # A waiting ask binds the token to the path ITS card displays, so
      # a newer ask elsewhere cannot redirect the decision.
      sandbox.noteAskRequested(proj / "vault")
      r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox allow @^"),
        "./locked/f.txt")
      check r.message == "sandbox allow ./locked/f.txt"
      # `@d` is the same variable under its legacy spelling.
      r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox deny @d"))
      check r.message == "sandbox deny ./vault"

suite "sandbox question colors":
  test "prompt rows carry their own magenta tone":
    let row = display.sandboxAskRow("  Ctrl-G   :a       yes")
    check row == util.MagentaFg & "  Ctrl-G   :a       yes" &
      util.Reset
    check display.sandboxAskRow("") == ""

suite "a bare answer with no card up reports, never writes":
  test "the idle prompt changes no policy":
    # A bare answer is a decision for a waiting ask. With nothing
    # waiting there is nothing to decide: the command says so and the
    # policy file stays byte-identical.
    let (base, proj) = newFixture("bare_idle")
    defer: removeDir(base)
    let before = readFile(proj / ".sandbox")
    var messages = %*[]
    var session = Session()
    var prof = Profile()
    var editor: minline.LineEditor
    let prevCwd = getCurrentDir()
    let wasActive = sandbox.active
    try:
      setCurrentDir(proj)
      sandbox.active = true
      for cmd in [":a", ":f", ":d", ":sandbox allow", ":sandbox deny"]:
        let r = handleCommandResult(cmd, messages, session, prof, editor)
        check not r.ok
        check "no sandbox ask is waiting" in r.body
      check readFile(proj / ".sandbox") == before
      check messages.len == 0
    finally:
      sandbox.active = wasActive
      setCurrentDir(prevCwd)

suite "the display diff is a display span, never the decision":
  when defined(posix):
    test "an untouched allow between two changes rides the span":
      # The scrollback receipt is a minimal single-edit span: two
      # changes around an untouched line include that line, so the span
      # can name an allow this edit never added. The ask gate must never
      # read it - it compares parsed snapshots instead.
      let (base, proj) = newFixture("span")
      defer:
        removeDir(base)
        putEnv("VISUAL", "")
      let edited = base / "edited-policy"
      let f = proj / ".sandbox"
      putEnv("VISUAL", "cp " & quoteShell(edited))
      withPolicy(proj):
        writeFile(f, "allow ./\nallow ./vault\ndeny ./locked\n" &
          "deny ./extra\n")
        let before = sandbox.ruleKeys(f)
        writeFile(edited, "readonly ./\nallow ./vault\ndeny ./locked\n" &
          "readonly ./extra\n")
        check sandbox.editPolicy(f) == "sandbox updated: edited " & f
        # The span spans both ends, so the untouched `allow ./vault`
        # between them is part of the added rows.
        check sandbox.lastRuleDiff.removed.len == 4
        check "allow ./vault" in sandbox.lastRuleDiff.added
        # The snapshot diff says what really happened: both ends of the
        # file changed access, but no allow rule was added, so this edit
        # is no grant.
        check sandbox.ruleKeys(f) != before
        check not sandbox.addedAllowRule(before, sandbox.ruleKeys(f))
        # One allow more than before IS a grant, span or no span.
        let before2 = sandbox.ruleKeys(f)
        writeFile(edited, "readonly ./\nallow ./vault\ndeny ./locked\n" &
          "readonly ./extra\nallow ./new\n")
        check sandbox.editPolicy(f).startsWith("sandbox updated:")
        check sandbox.addedAllowRule(before2, sandbox.ruleKeys(f))

suite "ask decisions belong to the card they answered":
  test "a decision stamped with another card's generation is not an answer":
    # Two cards in a row: the first card's press must not grant the
    # second request. The wait accepts only its own generation.
    check acceptsAnswer(true, 2, 2, false)
    check not acceptsAnswer(true, 1, 2, false)
    check not acceptsAnswer(true, 3, 2, false)
    check not acceptsAnswer(false, 2, 2, false)
  test "a cancel outranks a same-generation decision":
    # Ctrl-C wakes the gate without an answer, and the caller must
    # change no rule even if a decision landed in the same instant.
    check not acceptsAnswer(true, 2, 2, true)

suite "ask keys act only while an ask is ongoing":
  test "askKeyActs is exactly the armed gate (hard rule, 3CODE.md)":
    # Ctrl-G/Ctrl-O (and their aliases) do something only while a
    # sandbox ask waits; idle they are no-ops and must never submit
    # the same-named system command into the prompt. Ctrl-G is also
    # the retry key while a countdown shows, but the allow meaning
    # still waits for its own card (`askKeyStandsDown` yields).
    check askKeyActs(true)
    check not askKeyActs(false)

  test "the primary allow key stands down while a retry countdown shows":
    # Ctrl-G is both "allow" here and "retry now" on the notice row:
    # while a countdown is on screen the primary key yields to the
    # retry instead of silently granting, and the written commands
    # answer the card.
    check askKeyStandsDown(true, true)
    check not askKeyStandsDown(true, false)
    check not askKeyStandsDown(false, true)
    check not askKeyStandsDown(false, false)

suite "ask answers never ride the draft":
  test "isAskAnswerLine recognizes every bare answer spelling":
    # The Ctrl-key answer path drops a buffer holding one of these
    # instead of stashing it: a stashed answer preloads the next
    # prompt in this session and, via the draft sidecar, a new
    # session's startup - after the decision was already sent.
    for cmd in [":a", ":allow", ":f", ":allow-dir", ":d", ":deny",
                " :a ", ":sandbox allow", ":sandbox deny", ":sb allow"]:
      check isAskAnswerLine(cmd)
    # An explicit argument is a rule write, `@d` included: it must ride
    # the draft like any other command, never be dropped as an answer.
    for notAns in ["", "hello", ":a ./x", ":ra", ":rf", ":rd",
                   ":sandbox readonly @d", ":sandbox allow ./x",
                   ":sandbox allow @d", ":sandbox deny @d",
                   ":model", "explain :a"]:
      check not isAskAnswerLine(notAns)

suite "shim deny line":
  test "operation letter, call, path and error parse":
    let (ok, ev) = sandbox.parseShimDenyLine(
      "3code sandbox deny: W openat /home/u/a b/c.txt: Permission denied")
    check ok
    check ev.op == doWrite
    check ev.call == "openat"
    check ev.path == "/home/u/a b/c.txt"
    check ev.err == "Permission denied"
    let (okX, ex) = sandbox.parseShimDenyLine(
      "3code sandbox deny: X execve /bin/tool: Operation not permitted")
    check okX and ex.op == doExec and ex.path == "/bin/tool"
    let (okM, em) = sandbox.parseShimDenyLine(
      "3code sandbox deny: M stat /etc/shadow: Permission denied")
    check okM and em.op == doMeta
    check sandbox.shimDenyPath(
      "3code sandbox deny: R fopen /x:y/zed: Read-only file system") == "/x:y/zed"

  test "legacy line without the letter reads as a read":
    let (ok, ev) = sandbox.parseShimDenyLine(
      "3code sandbox deny: fopen /home/u/.ssh/id_ed25519: Permission denied")
    check ok
    check ev.op == doRead
    check ev.call == "fopen"

  test "suppression line and junk under the marker are not events":
    check not sandbox.parseShimDenyLine(
      "3code sandbox deny: further reports suppressed")[0]
    check not sandbox.parseShimDenyLine("3code sandbox deny: ")[0]
    check not sandbox.parseShimDenyLine("cat: /x: Permission denied")[0]
    check not sandbox.parseShimDenyLine("3code sandbox deny: R open : x")[0]

suite "seatbelt deny line":
  const compactPrefix =
    "2025-05-01 10:00:00.123 Df cat[100:200] [com.apple.security: Sandbox] "

  test "file and exec operations map to kinds":
    let (r, er) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: cat(100) deny(1) file-read-data /Users/u/p/vault/k.txt")
    check r and er.op == doRead and er.path == "/Users/u/p/vault/k.txt"
    let (w, ew) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: sh(1) deny(2) file-write-create /Users/u/p/vault/o.txt")
    check w and ew.op == doWrite
    let (x, ex) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: bash(1) deny(1) process-exec /Users/u/p/tool")
    check x and ex.op == doExec
    let (xStar, exStar) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: bash(1) deny(1) process-exec* /Users/u/p/tool")
    check xStar and exStar.op == doExec and exStar.path == "/Users/u/p/tool"
    let (sp, esp) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: cat(1) deny(1) file-read-data /Users/u/p/vault/my file.txt")
    check sp and esp.op == doRead and esp.path == "/Users/u/p/vault/my file.txt"
    let (u, eu) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: mv(1) deny(1) file-write-unlink /Users/u/p/vault/k.txt")
    check u and eu.op == doWrite and eu.path == "/Users/u/p/vault/k.txt"
    let (m, em) = sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: cat(1) deny(1) file-read-metadata /Users/u/p/vault")
    check m and em.op == doMeta

  test "non-file operations, duplicate summaries and system noise are ignored":
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: x(1) deny(1) mach-lookup com.apple.xpc")[0]
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: x(1) deny(1) sysctl-read kern.boottime")[0]
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: x(1) deny(1) file-read-data /System/Library/foo")[0]
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: x(1) deny(1) file-read-data /private/var/db/x")[0]
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: curl(1) deny(1) file-read-data /Users/u/Library/Preferences/.GlobalPreferences_m.plist")[0]
    check not sandbox.parseSeatbeltDenyLine(
      compactPrefix & "Sandbox: x(1) deny(1) file-read-data relative/x")[0]
    check not sandbox.parseSeatbeltDenyLine(
      "2026-12-04 14:35:19.846 E  kernel[0:4bcc] (Sandbox) 3 duplicate reports for Sandbox: ls(1299) deny(1) file-read-data /Users/u/p/vault")[0]
    check not sandbox.parseSeatbeltDenyLine(
      "2026-12-04 14:35:13.739 E  kernel[0:4b8a] (Sandbox) 1 duplicate report for Sandbox: ls(1278) deny(1) file-read-metadata /Users/u/p/vault")[0]
    check not sandbox.parseSeatbeltDenyLine("nothing here")[0]

  test "PINNED: the capture cannot tell a foreign denial from the child's":
    # macOS CI flake (OSX run 48587746646, test_ask_matrix case
    # bash-named-denial-outranks-mutation): while a sandboxed bash run was
    # capturing, CrashReporter wrote its DiagnosticMessagesHistory plist,
    # Seatbelt denied it, and that event outranked the command's own named
    # path - so an ask fired where the case expected none. The reader loop
    # (streamexec seatbeltReaderLoop) admits EVERY parsed line while the
    # capture window is open, and DenyEvent carries no pid, so another
    # process's denial is indistinguishable from the child's.
    #
    # Pinned as observed, not as wanted: when per-pid attribution lands this
    # expectation must flip to `not ... [0]` (recipe in
    # .agents/osx-ask-matrix-flake.md).
    const foreignLine =
      "2026-12-10 17:33:10.123 Df sandboxd[551:7f] [com.apple.security: Sandbox] " &
      "Sandbox: CrashReporter(mds)(551) deny(1) file-write-create " &
      "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist"
    let (ok, ev) = sandbox.parseSeatbeltDenyLine(foreignLine)
    check ok and ev.op == doWrite
    check ev.path == "/Library/Application Support/CrashReporter/" &
      "DiagnosticMessagesHistory.plist"

suite "ask necessity":
  test "SSH missing identity diagnostics do not request local access":
    let (base, proj) = newFixture("ssh_probe")
    defer: removeDir(base)
    withPolicy(proj):
      let key = proj / "vault" / "k.txt"
      let events = @[sandbox.DenyEvent(op: doRead, call: "open", path: key)]
      let output = "no such identity: " & key & ": No such file or directory\n" &
        "    + FullyQualifiedErrorId : UnauthorizedAccess\nWIN-08CQVFDPB0K"
      check sandbox.detectAskNecessity("vmssh beck hostname", output, 0,
        events).kind != avAsk
      check sandbox.detectAskNecessity("cat " & key, output, 0, events).kind == avAsk

  test "a denial the remote host printed asks nothing locally":
    # `mkdir: /Users/carlo/Library/Caches/swprobe: Operation not permitted`
    # arrived through an ssh wrapper from the macOS host it connected to.
    # The local fence never saw that path, and a local grant would lift
    # nothing on the retry.
    let (base, proj) = newFixture("ssh_remote")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let remote = "/Users/carlo/Library/Caches/swprobe"
      check sandbox.askCoveredPath(remote)
      let rawOut = "mkdir: " & remote & ": Operation not permitted\n" &
        "CACHE-WRITE-DENIED\n"
      check sandbox.deniedAskPath(
        "timeout 200 ~/vm/vmssh stefani 'swprobe'", rawOut) == remote
      check sandbox.detectAskNecessity(
        "timeout 20 ~/vm/vmssh stefani 'mkdir -p " & remote &
        "' 2>&1 | tail -15", rawOut, 0, @[]).kind == avNone
      # even a path this host has is the remote host's when the command
      # runs a remote session
      let localFile = base / "remote.txt"
      writeFile(localFile, "x")
      let named = "touch: cannot touch '" & localFile & "': Permission denied\n"
      check sandbox.detectAskNecessity("ssh box 'cat x'", named, 1,
        @[]).kind == avNone
      # the same denial scraped from a local command still asks
      let v = sandbox.detectAskNecessity("touch " & localFile, named, 1, @[])
      check v.kind == avAsk
      check sandbox.askCanonical(v.path) == expandFilename(localFile)

  test "denial-shaped text a command printed asks nothing":
    # Reading a file that quotes a denial (`sed` on this repo's own
    # sandbox.nim) used to pop a card for `/a b/x`: a path no fence
    # denied and no host has.
    let (base, proj) = newFixture("printed")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let rawOut = "## (`prog: cannot touch '/a b/x': Permission denied`); the phrase\n"
      check sandbox.deniedAskPath("sed -n 1,9p notes.txt", rawOut) == "/a b/x"
      check sandbox.detectAskNecessity("sed -n 1,9p notes.txt", rawOut, 0,
        @[]).kind == avNone

  test "case-insensitive denial shapes":
    for s in ["open /x: permission denied", "EACCES: permission denied, open '/x'",
              "java.nio.file.AccessDeniedException: /x",
              "mv: /x: Read-only file system", "cat: /x: Operation Not Permitted",
              "EPERM: operation not permitted"]:
      check sandbox.denialShaped(s)
    check not sandbox.denialShaped("rg: no matches")
    check sandbox.denialDetected("3code sandbox deny: R open /x: x")

  test "successful run with an uncorroborated read is a notice, not a prompt":
    let (base, proj) = newFixture("notice")
    defer: removeDir(base)
    withPolicy(proj):
      let v = sandbox.detectAskNecessity("echo hi", "hi\n", 0,
        @[sandbox.DenyEvent(op: doRead, call: "fopen",
                           path: proj / "vault" / "k.txt")])
      check v.kind == avOptionalNotice
      check v.path == proj / "vault" / "k.txt"
      check not v.hardDenied

  test "successful run with a probe of a missing file asks nothing":
    let (base, proj) = newFixture("phantom")
    defer: removeDir(base)
    withPolicy(proj):
      let v = sandbox.detectAskNecessity("echo hi", "hi\n", 0,
        @[sandbox.DenyEvent(op: doRead, call: "stat",
                           path: proj / "vault" / "missing.txt")])
      check v.kind == avNone

  test "successful piped denial asks when the command names the path":
    let (base, proj) = newFixture("piped")
    defer: removeDir(base)
    withPolicy(proj):
      let ev = sandbox.DenyEvent(op: doRead, call: "open",
                                 path: proj / "vault" / "k.txt")
      let v = sandbox.detectAskNecessity("cat vault/k.txt | wc -l", "0\n", 0, @[ev])
      check v.kind == avAsk
      check v.path == ev.path
      # named in the output: tier one
      let v2 = sandbox.detectAskNecessity("sh -c x",
        "cat: ./vault/k.txt: Permission denied\n", 0, @[ev])
      check v2.kind == avAsk
      check v2.path == ev.path

  test "semantic exit with a startup probe does not ask":
    let (base, proj) = newFixture("semantic")
    defer: removeDir(base)
    withPolicy(proj):
      let v = sandbox.detectAskNecessity("rg foo", "", 1,
        @[sandbox.DenyEvent(op: doRead, call: "stat",
                           path: proj / "vault" / "k.txt")],
        semanticExit = true)
      check v.kind in {avOptionalNotice, avNone}
      check v.kind != avAsk

  test "startup probe then a failing read: the mentioned target wins":
    let (base, proj) = newFixture("probe")
    defer: removeDir(base)
    withPolicy(proj):
      writeFile(proj / "vault" / "t.txt", "t")
      let v = sandbox.detectAskNecessity("nim r t.nim",
        "cannot open: ./vault/t.txt\n", 1,
        @[sandbox.DenyEvent(op: doRead, call: "stat",
                           path: proj / "vault" / "k.txt"),
          sandbox.DenyEvent(op: doRead, call: "fopen",
                           path: proj / "vault" / "t.txt")])
      check v.kind == avAsk
      check v.path == proj / "vault" / "t.txt"

  test "structured read beats the parsed redirect target":
    let (base, proj) = newFixture("redirect")
    defer: removeDir(base)
    withPolicy(proj):
      let ev = sandbox.DenyEvent(op: doRead, call: "open",
                                 path: proj / "vault" / "k.txt")
      let v = sandbox.detectAskNecessity("cat vault/k.txt > vault/out.txt", "", 1, @[ev])
      check v.kind == avAsk
      check v.path == ev.path
      check not v.readOnly

  test "readonly ask detection classifies reads, execs, writes, and fallbacks":
    let (base, proj) = newFixture("ro_detect")
    defer: removeDir(base)
    withPolicy(proj):
      let k = proj / "vault" / "k.txt"
      let outFile = proj / "vault" / "out.txt"
      # Structured read, exec, and metadata denials ask readonly.
      let vRead = sandbox.detectAskNecessity("cat vault/k.txt", "", 1,
        @[sandbox.DenyEvent(op: doRead, call: "open", path: k)])
      check vRead.kind == avAsk and vRead.readOnly
      let vExec = sandbox.detectAskNecessity("./vault/k.txt", "", 126,
        @[sandbox.DenyEvent(op: doExec, call: "execve", path: k)])
      check vExec.kind == avAsk and vExec.readOnly
      let vMeta = sandbox.detectAskNecessity("stat vault/k.txt", "", 1,
        @[sandbox.DenyEvent(op: doMeta, call: "stat", path: k)])
      check vMeta.kind == avAsk and vMeta.readOnly
      # Redirecting output outside the ask scope keeps the read ask readonly.
      let vOutOther = sandbox.detectAskNecessity(
        "cat vault/k.txt > other.txt", "", 1,
        @[sandbox.DenyEvent(op: doRead, call: "open", path: k)])
      check vOutOther.kind == avAsk and vOutOther.readOnly
      # A write event, or a read paired with a write in the same ask scope
      # (e.g. `sed -i` reading before writing), asks writable `allow`.
      let vWrite = sandbox.detectAskNecessity("echo x > vault/out.txt", "", 1,
        @[sandbox.DenyEvent(op: doWrite, call: "open", path: outFile)])
      check vWrite.kind == avAsk and not vWrite.readOnly
      let vMixed = sandbox.detectAskNecessity("myprog vault/k.txt", "", 1,
        @[sandbox.DenyEvent(op: doRead, call: "open", path: k),
          sandbox.DenyEvent(op: doWrite, call: "open", path: outFile)])
      check vMixed.kind == avAsk and not vMixed.readOnly
      let vSed = sandbox.detectAskNecessity("sed -i 's/a/b/' vault/k.txt", "", 1,
        @[sandbox.DenyEvent(op: doRead, call: "open", path: k)])
      check vSed.kind == avAsk and not vSed.readOnly
      # Stderr-only fallback: known read-only probes ask readonly, while
      # unknown/scripted commands stay conservatively writable (`allow`).
      let vCat = sandbox.detectAskNecessity("cat vault/k.txt",
        "cat: ./vault/k.txt: Permission denied\n", 1, @[])
      check vCat.kind == avAsk and vCat.readOnly
      let vWhich = sandbox.detectAskNecessity("which ls",
        "which: ./vault/k.txt: Permission denied\n", 1, @[])
      check vWhich.kind == avAsk and vWhich.readOnly
      let vScripted = sandbox.detectAskNecessity(
        "sh -c \"echo ./vault/out.txt: Permission denied; exit 13\"",
        "./vault/out.txt: Permission denied\n", 13, @[])
      check vScripted.kind == avAsk and not vScripted.readOnly
      let vNim = sandbox.detectAskNecessity("nim r t.nim",
        "cannot open: ./vault/k.txt [IOError]\n", 1, @[])
      check vNim.kind == avAsk and not vNim.readOnly

  test "hardDeniedEvent treats readonly exec as allowed and readonly write as hard-denied":
    let (base, proj) = newFixture("hard_ro_exec")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "deny /\nallow ./\nreadonly ./vault\n")
    withPolicy(proj):
      let k = proj / "vault" / "k.txt"
      check not sandbox.hardDeniedEvent(
        sandbox.DenyEvent(op: doExec, call: "execve", path: k))
      check sandbox.hardDeniedEvent(
        sandbox.DenyEvent(op: doWrite, call: "openat", path: k))

  test "grantAskReadAsk flips directory ask in place and keeps ask / exact":
    let (base, proj) = newFixture("grant_ro")
    defer: removeDir(base)
    writeFile(proj / ".sandbox",
      "deny /\nallow ./\nask ./vault\ndeny ./vault/secret.txt\n")
    withPolicy(proj):
      check sandbox.grantAskReadAsk(proj / "vault" / "k.txt")
      check sandbox.lastGrantDisplayPath() == "./vault"
      check readFile(proj / ".sandbox") ==
        "deny /\nallow ./\nread ./vault\ndeny ./vault/secret.txt\n"
    let outside = base / "outside"
    createDir(outside)
    let extFile = outside / "info.txt"
    writeFile(extFile, "info\n")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      # The grant takes the canonical target, as the ask gate passes it: the
      # rule it writes is then the display form the receipt shows, even when
      # the raw path reaches through a symlink (macOS /var -> /private/var).
      check sandbox.grantAskReadAsk(sandbox.askCanonical(extFile))
      let shown = sandbox.askPathDisplay(extFile)
      check sandbox.lastGrantDisplayPath() == shown
      check ("read " & shown & "\n") in readFile(proj / ".sandbox")
      check "read /\n" notin readFile(proj / ".sandbox")
      check sandbox.checkRawPath(extFile, needsWrite = false).allowed
      check not sandbox.checkRawPath(extFile, needsWrite = true).allowed

  test "addedReadOnlyRule tracks readonly additions in applySandboxCmd":
    let (base, proj) = newFixture("added_ro")
    defer: removeDir(base)
    withPolicy(proj):
      let r = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox readonly ./vault"))
      check r.ok and r.changed and r.addedReadOnly and not r.addedAllow
      let rAllow = sandbox.applySandboxCmd(parseSandboxCmd(":sandbox allow ./vault"))
      check rAllow.ok and rAllow.changed and rAllow.addedAllow and not rAllow.addedReadOnly

  when defined(macosx):
    test "an uncorroborated probe of an ask-covered directory is a notice":
      # Seatbelt denies the traversal metadata lookup of an ask-covered
      # DIRECTORY before any read inside it is attempted, so a command
      # that only probed the directory reports no read event at all. With
      # nothing corroborating it (no output, no mention in the command)
      # that is a skipped access: the quiet notice, never a question.
      let (base, proj) = newFixture("metadir")
      defer: removeDir(base)
      withPolicy(proj):
        let v = sandbox.detectAskNecessity("somecmd", "", 0,
          @[sandbox.DenyEvent(op: doMeta, call: "stat", path: proj / "vault")])
        check v.kind == avOptionalNotice
        check v.path == proj / "vault"
        check not v.hardDenied

  test "a directory metadata probe retargets to the file the output named":
    # Seatbelt denies the traversal metadata lookup of the parent
    # directory before the read of the file inside it is attempted, so a
    # `cat ext/b.txt` can report only a metadata event on `ext`. The ask
    # belongs to the file the command named (which the shell's denial
    # line repeats), not to the whole directory.
    let (base, proj) = newFixture("diretarget")
    defer: removeDir(base)
    withPolicy(proj):
      let ext = proj / "vault" / "ext"
      createDir(ext)
      writeFile(ext / "b.txt", "beta")
      let v = sandbox.detectAskNecessity("cat " & ext / "b.txt",
        "cat: " & ext / "b.txt" & ": Operation not permitted\n", 1,
        @[sandbox.DenyEvent(op: doMeta, call: "file-read-metadata", path: ext)])
      check v.kind == avAsk
      check v.path == ext / "b.txt"
      check v.readOnly

  test "uncorroborated metadata probe alone asks nothing":
    let (base, proj) = newFixture("meta")
    defer: removeDir(base)
    withPolicy(proj):
      let v = sandbox.detectAskNecessity("ls", "", 1,
        @[sandbox.DenyEvent(op: doMeta, call: "statx", path: proj / "vault")])
      check v.kind == avNone
      check not v.hardDenied

  test "hard deny is reported, not asked":
    let (base, proj) = newFixture("hard")
    defer: removeDir(base)
    withPolicy(proj):
      writeFile(proj / "locked" / "f.txt", "f")
      let v = sandbox.detectAskNecessity("echo x > locked/out.txt", "", 1,
        @[sandbox.DenyEvent(op: doWrite, call: "openat",
                           path: proj / "locked" / "out.txt")])
      check v.kind == avNone
      check v.hardDenied

  test "strerror-less open failure needs a path that exists":
    let (base, proj) = newFixture("nostr")
    defer: removeDir(base)
    withPolicy(proj):
      check sandbox.extractNoStrerrorAskPath(
        "cannot open: ./vault/k.txt [IOError]\n") == "./vault/k.txt"
      check sandbox.extractNoStrerrorAskPath(
        "cannot open: ./vault/missing.txt [IOError]\n") == ""
      check sandbox.extractNoStrerrorAskPath(
        "Failed to open: '" & proj / "vault" / "k.txt" & "'\n") ==
        proj / "vault" / "k.txt"
      let v = sandbox.detectAskNecessity("nim r t.nim",
        "cannot open: ./vault/k.txt [IOError]\n", 1, @[])
      check v.kind == avAsk
      check v.path == "./vault/k.txt"
      let none = sandbox.detectAskNecessity("nim r t.nim",
        "cannot open: ./vault/missing.txt [IOError]\n", 1, @[])
      check none.kind == avNone

  test "mount-mask ENOENT asks only when the path exists on host":
    let (base, proj) = newFixture("maskenoent")
    defer: removeDir(base)
    withPolicy(proj):
      let existing = sandbox.DenyEvent(op: doRead, call: "open",
        path: proj / "vault" / "k.txt", err: "No such file or directory")
      let v = sandbox.detectAskNecessity("cat vault/k.txt 2>/dev/null", "", 1,
        @[existing])
      check v.kind == avAsk
      check v.path == proj / "vault" / "k.txt"
      let missing = sandbox.DenyEvent(op: doRead, call: "open",
        path: proj / "vault" / "nope.txt", err: "No such file or directory")
      let v2 = sandbox.detectAskNecessity("cat vault/nope.txt", "", 1, @[missing])
      check v2.kind == avNone

  test "directory reads ask on failure and list all skipped paths on clean success":
    let (base, proj) = newFixture("dirprobe")
    defer: removeDir(base)
    createDir(proj / "other")
    writeFile(proj / ".sandbox",
      "deny /\nallow ./\nask ./vault\nask ./other\ndeny ./locked\n")
    withPolicy(proj):
      let dirProbe = sandbox.DenyEvent(op: doRead, call: "opendir",
        path: proj / "vault", err: "Permission denied")
      let openDir = sandbox.DenyEvent(op: doRead, call: "openat",
        path: proj / "vault", err: "Permission denied")
      let otherProbe = sandbox.DenyEvent(op: doRead, call: "opendir",
        path: proj / "other", err: "Permission denied")
      # On a failing command, non-runtime directory reads (`opendir`/`openat`)
      # ask instead of being silently suppressed (e.g. khard/td scanning data dirs).
      let vFail = sandbox.detectAskNecessity("khard list", "", 1, @[dirProbe])
      check vFail.kind == avAsk
      check vFail.readOnly
      check vFail.path == proj / "vault"
      let vOpen = sandbox.detectAskNecessity("khard list", "", 1, @[openDir])
      check vOpen.kind == avAsk
      check vOpen.readOnly
      # On a genuinely succeeding command (exit 0, no upstream pipe failure),
      # uncorroborated reads stay a quiet notice (no duplicate rerun of mutating
      # commands) and report EVERY distinct skipped path in order.
      let vOk = sandbox.detectAskNecessity(
        "td add task", "ok\n", 0, @[otherProbe, dirProbe, otherProbe])
      check vOk.kind == avOptionalNotice
      check vOk.skippedPaths == @[proj / "other", proj / "vault"]
      # On a piped command whose upstream stage failed (`upstreamFailed = true`),
      # even exit 0 asks for the uncorroborated read.
      let vPipe = sandbox.detectAskNecessity(
        "khard list | tail -20", "", 0, @[otherProbe, dirProbe],
        upstreamFailed = true)
      check vPipe.kind == avAsk
      check vPipe.readOnly
      check vPipe.path == proj / "vault"
      # Corroborated by command or output always asks.
      check sandbox.detectAskNecessity("ls vault", "", 0, @[dirProbe]).kind == avAsk
      check sandbox.detectAskNecessity("sh -c x",
        "ls: cannot open directory './vault': Permission denied\n",
        0, @[dirProbe]).kind == avAsk
      let chdirEv = sandbox.DenyEvent(op: doRead, call: "chdir",
        path: proj / "vault", err: "Permission denied")
      check sandbox.detectAskNecessity("sh -c x", "", 1, @[chdirEv]).kind == avAsk

  test "later tier-4 read wins over early probe and hard denies stay reported":
    let (base, proj) = newFixture("probemask")
    defer: removeDir(base)
    createDir(proj / "other")
    writeFile(proj / ".sandbox",
      "deny /\nallow ./\nask ./vault\nask ./other\ndeny ./locked\n")
    withPolicy(proj):
      let earlyDir = sandbox.DenyEvent(op: doRead, call: "opendir",
        path: proj / "other", err: "Permission denied")
      let fileRead = sandbox.DenyEvent(op: doRead, call: "fopen",
        path: proj / "vault" / "k.txt", err: "Permission denied")
      # Within tier 4, the later read overrides an earlier startup probe.
      let v = sandbox.detectAskNecessity("myprog", "", 1, @[earlyDir, fileRead])
      check v.kind == avAsk
      check v.path == proj / "vault" / "k.txt"
      # Upstream pipeline failure with a hard deny sets hardDenied even on exit 0.
      writeFile(proj / "locked" / "f.txt", "f")
      let hardEv = sandbox.DenyEvent(op: doWrite, call: "openat",
        path: proj / "locked" / "out.txt", err: "Permission denied")
      let vHard = sandbox.detectAskNecessity("myprog | tail -20", "", 0,
        @[hardEv], upstreamFailed = true)
      check vHard.kind == avNone
      check vHard.hardDenied

  when defined(linux):
    test "uncorroborated /run runtime probe stays a notice on unrelated failure":
      let target =
        if dirExists("/run/systemd/userdb"): "/run/systemd/userdb"
        elif dirExists("/run"): "/run"
        else: ""
      if target.len > 0:
        let (base, proj) = newFixture("runprobe")
        defer: removeDir(base)
        writeFile(proj / ".sandbox", "ask /\nallow ./\n")
        withPolicy(proj):
          let probe = sandbox.DenyEvent(op: doRead, call: "opendir",
            path: target, err: "Permission denied")
          let v = sandbox.detectAskNecessity(
            "ls -la nimble.paths config.nims; head -20 nimble.paths",
            "head: cannot open 'nimble.paths' for reading: No such file or directory\n",
            1, @[probe])
          check v.kind == avOptionalNotice
          check v.path == target
          # Naming the runtime path explicitly or writing to it still asks.
          check sandbox.detectAskNecessity("ls " & target, "", 2,
            @[probe]).kind == avAsk
          let writeEv = sandbox.DenyEvent(op: doWrite, call: "openat",
            path: target, err: "Permission denied")
          check sandbox.detectAskNecessity("myclient", "", 1,
            @[writeEv]).kind == avAsk
          # Even a regular-file read under /run stays a notice when uncorroborated.
          var runFile = ""
          for kind, p in walkDir("/run"):
            if kind == pcFile and fileExists(p):
              runFile = p
              break
          if runFile.len > 0:
            let fProbe = sandbox.DenyEvent(op: doRead, call: "fopen",
              path: runFile, err: "Permission denied")
            let vf = sandbox.detectAskNecessity("myprog", "", 1, @[fProbe])
            check vf.kind == avOptionalNotice
            check vf.path == runFile
            check sandbox.detectAskNecessity("cat " & runFile, "", 1,
              @[fProbe]).kind == avAsk

suite "missing-file bash grant widening":
  test "widenMissing lifts a non-existent target under ask / to its existing parent dir":
    # OS-level bash backends (Landlock on Linux, NTFS ACLs on Windows)
    # cannot attach a write rule to a file that does not exist yet, and
    # creating the file requires write access on its parent directory.
    # Under `ask /` the ask root is `/`, so widening to the nearest
    # existing ask-covered ancestor directory is the narrowest grant
    # that lets a retried bash command create the file.
    let (base, proj) = newFixture("widenmissing")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside)
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let missing = outside / "new.txt"
      check sandbox.grantAskAllow(missing, widenMissing = true)
      let expectedDir = sandbox.askPathDisplay(outside)
      check sandbox.lastGrantDisplayPath() == expectedDir
      let text = readFile(proj / ".sandbox")
      check ("allow " & expectedDir & "\n") in text
      check "new.txt" notin text
      check sandbox.checkRawPath(missing, needsWrite = true).allowed

  test "widenMissing walks up through missing subdirs and stops before filesystem root":
    let (base, proj) = newFixture("widennested")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside)
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let deep = outside / "a" / "b" / "new.txt"
      check sandbox.grantAskAllow(deep, widenMissing = true)
      let expectedDir = sandbox.askPathDisplay(outside)
      check sandbox.lastGrantDisplayPath() == expectedDir
      check ("allow " & expectedDir & "\n") in readFile(proj / ".sandbox")
      # A missing file directly under a filesystem root must never widen
      # to `/` or `C:\`.
      let rootMissing =
        when defined(windows): "C:\\3code_never_exists_root_test.txt"
        else: "/3code_never_exists_root_test.txt"
      check sandbox.grantAskAllow(rootMissing, widenMissing = true)
      let text = readFile(proj / ".sandbox")
      check "allow /\n" notin text
      check "allow C:\\\n" notin text
      check "3code_never_exists_root_test.txt" in text

  test "widenMissing keeps a device node instead of granting its parent dir":
    # `/dev/null` is neither a regular file nor a directory, so the
    # not-yet-existing test said "widen to the nearest existing parent"
    # and turned an ask on /dev/null into `allow /dev`: every device node
    # on the box, for a path that exists and needs no parent write.
    when defined(posix):
      let (base, proj) = newFixture("widendev")
      defer: removeDir(base)
      writeFile(proj / ".sandbox", "ask /\nallow ./\n")
      withPolicy(proj):
        check sandbox.grantAskAllow("/dev/null", widenMissing = true)
        let text = readFile(proj / ".sandbox")
        check "allow /dev/null\n" in text
        check "allow /dev\n" notin text

  test "widenMissing keeps file scope for existing files, default callers, and non-ask parents":
    let (base, proj) = newFixture("widenkeep")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside)
    let existing = outside / "existing.txt"
    writeFile(existing, "old")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      # Existing file: OS backends can grant the file directly.
      check sandbox.grantAskAllow(existing, widenMissing = true)
      check sandbox.lastGrantDisplayPath() == sandbox.askPathDisplay(existing)
      # In-process tool default (widenMissing = false): missing file keeps exact scope.
      let toolTarget = outside / "tool.txt"
      check sandbox.grantAskAllow(toolTarget)
      check sandbox.lastGrantDisplayPath() == sandbox.askPathDisplay(toolTarget)
    # A missing file whose parent is explicitly readonly must not widen
    # over the parent's readonly rule.
    let roParent = base / "roparent"
    createDir(roParent)
    writeFile(proj / ".sandbox",
      "ask /\nallow ./\nreadonly " & roParent & "\nask " & (roParent / "sub") & "\n")
    withPolicy(proj):
      let subTarget = roParent / "sub" / "new.txt"
      check sandbox.grantAskAllow(subTarget, widenMissing = true)
      let text = readFile(proj / ".sandbox")
      check ("allow " & sandbox.askPathDisplay(roParent) & "\n") notin text

suite "msys eisdir misclassification":
  test "extractWindowsEisdirPath classifies Is a directory on an existing regular file":
    let (base, proj) = newFixture("eisdir")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside)
    let existing = outside / "existing.txt"
    writeFile(existing, "old")
    let locked = base / "lockedfile"
    createDir(locked)
    let lockedFile = locked / "secret.txt"
    writeFile(lockedFile, "no")
    writeFile(proj / ".sandbox", "ask /\nallow ./\ndeny " & locked & "\n")
    withPolicy(proj):
      # Redirect denial on existing ask-covered regular file.
      let r1 = sandbox.extractWindowsEisdirPath(
        "cmd.sh: line 4: " & existing & ": Is a directory\n")
      check r1.askPath == existing
      check not r1.hardDenied
      # Coreutils quoted form (`touch: setting times of '...': Is a directory`).
      let r2 = sandbox.extractWindowsEisdirPath(
        "touch: setting times of '" & existing & "': Is a directory\n")
      check r2.askPath == existing
      check not r2.hardDenied
      # Genuine directory: must NOT be misclassified as a sandbox denial.
      let rDir = sandbox.extractWindowsEisdirPath(
        "cmd.sh: line 4: " & outside & ": Is a directory\n")
      check rDir.askPath == ""
      check not rDir.hardDenied
      # Non-existent path: not an existing-file EISDIR misclassification.
      let rMiss = sandbox.extractWindowsEisdirPath(
        "cmd.sh: line 4: " & (outside / "missing.txt") & ": Is a directory\n")
      check rMiss.askPath == ""
      check not rMiss.hardDenied
      # Hard-denied existing regular file: flags hardDenied, never asks.
      let rDeny = sandbox.extractWindowsEisdirPath(
        "cmd.sh: line 4: " & lockedFile & ": Is a directory\n")
      check rDeny.askPath == ""
      check rDeny.hardDenied

suite "relative paths after cd and bare names":
  test "cd shifts the base directory for scraped relative denial paths":
    let (base, proj) = newFixture("cdrel")
    defer: removeDir(base)
    let outside = base / "outside"
    let sub = outside / "Users" / "admin"
    createDir(sub)
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let cmd = "cd " & outside &
        " && ls Users/admin; echo ---; ls Users/admin/AppData 2>/dev/null | head -30"
      let rawOut = "ls: cannot open directory 'Users/admin': Permission denied\n---\n"
      let v = sandbox.detectAskNecessity(cmd, rawOut, 0, @[])
      check v.kind == avAsk
      check sandbox.askCanonical(v.path) == expandFilename(sub)

  test "bare single-component relative names scrape with and without cd":
    let (base, proj) = newFixture("barename")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside / "secret")
    writeFile(outside / "note.txt", "x")
    withPolicy(proj):
      # Without cd: bare directory name under ask ./vault.
      let p1 = sandbox.deniedAskPath("ls vault",
        "ls: cannot open directory 'vault': Permission denied\n")
      check p1.len > 0
      check sandbox.askCanonical(p1) == expandFilename(proj / "vault")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      # With cd: bare directory and file names resolve against the cd target.
      let p2 = sandbox.deniedAskPath("cd " & outside & " && ls secret",
        "ls: cannot open directory 'secret': Permission denied\n")
      check p2.len > 0
      check sandbox.askCanonical(p2) == expandFilename(outside / "secret")
      let p3 = sandbox.deniedAskPath("cd " & outside & " && cat note.txt",
        "cat: note.txt: Permission denied\n")
      check p3.len > 0
      check sandbox.askCanonical(p3) == expandFilename(outside / "note.txt")

  test "cd target resolves dot, chained cd failures, and multiple cd dirs":
    let (base, proj) = newFixture("cdmulti")
    defer: removeDir(base)
    let dirA = base / "dirA"
    let dirB = base / "dirB"
    createDir(dirA / "sub")
    createDir(dirB / "sub")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      # Bare '.' after cd resolves to the cd target, not cwd.
      let pDot = sandbox.deniedAskPath("cd " & dirA & " && ls",
        "ls: cannot open directory '.': Permission denied\n")
      check pDot.len > 0
      check sandbox.askCanonical(pDot) == expandFilename(dirA)
      # Failed second cd resolves against the first cd, not itself.
      let pCd = sandbox.deniedAskPath("cd " & dirA & " && cd sub && ls",
        "bash: cd: sub: Permission denied\n")
      check pCd.len > 0
      check sandbox.askCanonical(pCd) == expandFilename(dirA / "sub")
      # Statement-matched dir beats an earlier cd.
      let pMulti = sandbox.deniedAskPath(
        "cd " & dirA & " && ls a; cd " & dirB & " && ls sub",
        "ls: cannot open directory 'sub': Permission denied\n")
      check pMulti.len > 0
      check sandbox.askCanonical(pMulti) == expandFilename(dirB / "sub")

  test "cd applies to mutations, subshells, multiline, pushd, and shell wrappers":
    let (base, proj) = newFixture("cdforms")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside / "sub")
    writeFile(outside / "existing.txt", "old")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      # Redirect mutation with no path in stderr.
      let pMut = sandbox.deniedAskPath(
        "cd " & outside & " && echo hi > out.txt",
        "Access is denied.\n")
      check pMut.len > 0
      check sandbox.askCanonical(pMut) == expandFilename(outside) / "out.txt"
      # Multiline command.
      let pLine = sandbox.deniedAskPath(
        "cd " & outside & "\nls sub",
        "ls: cannot open directory 'sub': Permission denied\n")
      check pLine.len > 0
      check sandbox.askCanonical(pLine) == expandFilename(outside / "sub")
      # Subshell and pushd and bash -c.
      let pSub = sandbox.deniedAskPath(
        "(cd " & outside & " && ls sub)",
        "ls: cannot open directory 'sub': Permission denied\n")
      check pSub.len > 0
      check sandbox.askCanonical(pSub) == expandFilename(outside / "sub")
      let pPush = sandbox.deniedAskPath(
        "pushd " & outside & " && ls sub",
        "ls: cannot open directory 'sub': Permission denied\n")
      check pPush.len > 0
      check sandbox.askCanonical(pPush) == expandFilename(outside / "sub")
      let pWrap = sandbox.deniedAskPath(
        "bash -c \"cd " & outside & " && ls sub\"",
        "ls: cannot open directory 'sub': Permission denied\n")
      check pWrap.len > 0
      check sandbox.askCanonical(pWrap) == expandFilename(outside / "sub")
      # Relative EISDIR and strerror-less open failures after cd.
      let rEisdir = sandbox.extractWindowsEisdirPath(
        "cmd.sh: line 4: existing.txt: Is a directory\n",
        "cd " & outside & " && echo x > existing.txt")
      check rEisdir.askPath.len > 0
      check sandbox.askCanonical(rEisdir.askPath) ==
        expandFilename(outside / "existing.txt")
      let pNoStr = sandbox.extractNoStrerrorAskPath(
        "cannot open: existing.txt [IOError]\n",
        "cd " & outside & " && tool")
      check pNoStr.len > 0
      check sandbox.askCanonical(pNoStr) ==
        expandFilename(outside / "existing.txt")

  test "bare non-path prefixes never false-positive and hard denies stay silent":
    let (base, proj) = newFixture("bareneg")
    defer: removeDir(base)
    let outside = base / "outside"
    createDir(outside / "locked")
    writeFile(proj / ".sandbox",
      "ask /\nask ./\ndeny " & (outside / "locked") & "\n")
    withPolicy(proj):
      check sandbox.deniedAskPath("sh -c x", "sh: Permission denied\n") == ""
      check sandbox.deniedAskPath("mystery", "error: Permission denied\n") == ""
      check sandbox.deniedAskPath("somecmd", "somecmd: Operation not permitted\n") == ""
      check sandbox.deniedAskPath("echo error: Permission denied",
        "error: Permission denied\n") == ""
      # Hard-denied target after cd must not fall back to ask-covered cwd.
      check sandbox.deniedAskPath("cd " & outside & " && ls locked",
        "ls: cannot open directory 'locked': Permission denied\n") == ""

when defined(posix):
  suite "symlinked ask rules":
    # On macOS Seatbelt reports canonical paths (/private/tmp/..., or a
    # symlink's target) while user policies name the symlink (/tmp/...,
    # ./linkdir). Rule replacement and box resolution must match on the
    # canonical path so an accepted grant lifts the ask instead of
    # leaving the original ask rule behind to keep denying the retry.
    test "granting a file under a symlinked folder ask replaces the ask rule":
      let (base, proj) = newFixture("symlink_dir")
      defer: removeDir(base)
      let realDir = proj / "realdir"
      let linkDir = proj / "linkdir"
      createDir(realDir)
      writeFile(realDir / "k.txt", "secret\n")
      createSymlink(realDir, linkDir)
      writeFile(proj / ".sandbox", "ask /\nallow ./\nask ./linkdir\n")
      withPolicy(proj):
        check sandbox.askCoveredPath(realDir / "k.txt")
        check sandbox.grantAskAllow(realDir / "k.txt")
        let text = readFile(proj / ".sandbox")
        check "ask ./linkdir" notin text
        check "allow ./realdir" in text
        let resolved = sandbox.canonicalRules(sandbox.parsePolicy(text, proj)).resolve()
        check resolved.denied.len == 0
        check sandbox.checkRawPath(linkDir / "k.txt", needsWrite = true).allowed

    test "granting a symlinked file ask flips it in place":
      let (base, proj) = newFixture("symlink_file_a")
      defer: removeDir(base)
      let realDir = proj / "realdir"
      let linkDir = proj / "linkdir"
      createDir(realDir)
      writeFile(realDir / "k.txt", "secret\n")
      createSymlink(realDir, linkDir)
      writeFile(proj / ".sandbox", "ask /\nallow ./\nask ./linkdir/k.txt\n")
      withPolicy(proj):
        check sandbox.askCoveredPath(realDir / "k.txt")
        check sandbox.grantAskAllow(realDir / "k.txt")
        let text = readFile(proj / ".sandbox")
        check "ask ./linkdir/k.txt" notin text
        check "allow ./realdir/k.txt" in text
        let resolved = sandbox.canonicalRules(sandbox.parsePolicy(text, proj)).resolve()
        check resolved.denied.len == 0

    test "folder grant supersedes a symlinked file ask in canonical resolve":
      let (base, proj) = newFixture("symlink_file_f")
      defer: removeDir(base)
      let realDir = proj / "realdir"
      let linkDir = proj / "linkdir"
      createDir(realDir)
      writeFile(realDir / "k.txt", "secret\n")
      createSymlink(realDir, linkDir)
      writeFile(proj / ".sandbox", "ask /\nallow ./\nask ./linkdir/k.txt\n")
      withPolicy(proj):
        check sandbox.grantAskAllow(sandbox.dirComponent(realDir / "k.txt"))
        let text = readFile(proj / ".sandbox")
        check "allow ./realdir" in text
        let resolved = sandbox.canonicalRules(sandbox.parsePolicy(text, proj)).resolve()
        check resolved.denied.len == 0
        check sandbox.checkRawPath(linkDir / "k.txt", needsWrite = true).allowed

    test "removeRule clears a symlinked rule by its canonical path":
      let (base, proj) = newFixture("symlink_clear")
      defer: removeDir(base)
      let realDir = proj / "realdir"
      let linkDir = proj / "linkdir"
      createDir(realDir)
      createSymlink(realDir, linkDir)
      writeFile(proj / ".sandbox", "ask /\nallow ./\nask ./linkdir\n")
      withPolicy(proj):
        check sandbox.removeRule(proj / ".sandbox", realDir)
        let text = readFile(proj / ".sandbox")
        check "ask ./linkdir" notin text

suite "windows path consistency helpers":
  # Pure helpers shared across platforms so Windows policy parsing,
  # formatting, and MSYS translation stay verified on POSIX CI too.
  test "msysDrivePath and toMsysDrivePath round-trip drive spellings":
    check util.msysDrivePath("/c/Windows/System32") == "C:\\Windows\\System32"
    check util.msysDrivePath("\\d\\repos\\app") == "D:\\repos\\app"
    check util.msysDrivePath("/c") == "C:\\"
    check util.msysDrivePath("/c/") == "C:\\"
    check util.msysDrivePath("/") == "/"
    check util.msysDrivePath("/dev/null") == "/dev/null"
    check util.msysDrivePath("\\Users\\me") == "\\Users\\me"
    check util.msysDrivePath("\\\\server\\share") == "\\\\server\\share"
    check util.msysDrivePath("C:\\Windows") == "C:\\Windows"
    check util.toMsysDrivePath("C:\\Windows\\System32") == "/c/Windows/System32"
    check util.toMsysDrivePath("d:/repos/app") == "/d/repos/app"
    check util.toMsysDrivePath("C:\\") == "/c/"
    check util.toMsysDrivePath("\\\\server\\share") == ""
    check util.toMsysDrivePath("/tmp/x") == ""

  test "isWinAllDrivesTarget recognizes all-drives root spellings only":
    check sandbox.isWinAllDrivesTarget("*:\\")
    check sandbox.isWinAllDrivesTarget("*:/")
    check sandbox.isWinAllDrivesTarget("*:")
    check not sandbox.isWinAllDrivesTarget("*")
    check not sandbox.isWinAllDrivesTarget("C:\\")
    check not sandbox.isWinAllDrivesTarget("/")

  test "winPolicyTargetForSandwall normalizes native and MSYS targets":
    check sandbox.winPolicyTargetForSandwall("*:\\") == "/"
    check sandbox.winPolicyTargetForSandwall("*:/") == "/"
    check sandbox.winPolicyTargetForSandwall("\\") == "/"
    check sandbox.winPolicyTargetForSandwall("/") == "/"
    check sandbox.winPolicyTargetForSandwall("/c/Tools/nim") == "C:\\Tools\\nim"
    check sandbox.winPolicyTargetForSandwall("\\c\\Tools\\nim") == "C:\\Tools\\nim"
    check sandbox.winPolicyTargetForSandwall("c:\\Tools\\nim") == "C:\\Tools\\nim"
    check sandbox.winPolicyTargetForSandwall("d:/data") == "D:/data"
    check sandbox.winPolicyTargetForSandwall("\\\\nas\\share\\proj") == "//nas/share/proj"
    check sandbox.winPolicyTargetForSandwall(".\\vault") == ".\\vault"
    check sandbox.winPolicyTargetForSandwall("~\\AppData\\Local\\Temp") == "~\\AppData\\Local\\Temp"
    check sandbox.winPolicyTargetForSandwall("*") == "*"
    check sandbox.winPolicyTargetForSandwall("example.com:443") == "example.com:443"

  test "preprocessWindowsPolicyText rewrites rules while preserving comments and hosts":
    let raw = """
# Windows policy
ask *:\
allow ~\AppData\Local\Temp
allow /c/Tools/nim
deny \\nas\share\secrets
allow .\
allow github.com:443
"""
    let outText = sandbox.preprocessWindowsPolicyText(raw)
    check "# Windows policy\n" in outText
    check "ask /\n" in outText
    check "allow ~\\AppData\\Local\\Temp\n" in outText
    check "allow C:\\Tools\\nim\n" in outText
    check "deny //nas/share/secrets\n" in outText
    check "allow .\\\n" in outText
    check "allow github.com:443\n" in outText

  test "formatWindowsPolicyPath emits native Windows paths and contracts case-insensitively":
    let proj = "C:\\Users\\Admin\\work\\proj"
    let home = "C:\\Users\\Admin\\"
    check sandbox.formatWindowsPolicyPath("\\", proj, home) == "*:\\"
    check sandbox.formatWindowsPolicyPath("/", proj, home) == "*:\\"
    check sandbox.formatWindowsPolicyPath("*:\\", proj, home) == "*:\\"
    check sandbox.formatWindowsPolicyPath(proj, proj, home) == "."
    check sandbox.formatWindowsPolicyPath("c:\\users\\admin\\work\\proj\\vault\\k.txt", proj, home) ==
      ".\\vault\\k.txt"
    check sandbox.formatWindowsPolicyPath("/c/users/admin/work/proj/vault/k.txt", proj, home) ==
      ".\\vault\\k.txt"
    check sandbox.formatWindowsPolicyPath("C:\\Users\\Admin", proj, home) == "~"
    check sandbox.formatWindowsPolicyPath("/c/users/admin/AppData/Local/Temp", proj, home) ==
      "~\\AppData\\Local\\Temp"
    check sandbox.formatWindowsPolicyPath("c:/Windows/Temp/k.txt", proj, home) ==
      "C:\\Windows\\Temp\\k.txt"
    check sandbox.formatWindowsPolicyPath("/d/repos/foo", proj, home) ==
      "D:\\repos\\foo"
    check sandbox.formatWindowsPolicyPath("//nas/share/dir", proj, home) ==
      "\\\\nas\\share\\dir"

when defined(windows):
  suite "msys drive spellings":
    # A Windows bash child (MSYS2/Git-Bash) names `C:\dir\file` as
    # `/c/dir/file`, both in the commands the model writes and in the
    # denials the child prints. Read unconverted, Windows takes the form
    # as drive-relative (`<current drive>:\c\dir\file`), so the ask gate
    # judged a path the child never touched: the ask never fired, and an
    # accepted grant recorded `/c/...` and left the retry denied. The
    # mapping lands both sides on the native path, which is also the
    # spelling the policy file now records.
    proc msys(p: string): string =
      ## The MSYS spelling of an absolute Windows path.
      if p.len >= 2 and p[1] == ':':
        "/" & toLowerAscii(p[0]) & p[2 .. ^1].replace('\\', '/')
      else:
        p

    test "resolveRawPath maps the drive spelling onto the native path":
      check sandbox.resolveRawPath("/c/Windows/System32") ==
        "C:\\Windows\\System32"
      check sandbox.resolveRawPath("\\c\\Windows") == "C:\\Windows"
      check sandbox.resolveRawPath("*:\\") == "\\"
      # Everything that is not a drive spelling keeps its meaning: the
      # native path itself, the universal root, a POSIX-shaped device
      # path (a single letter is not enough - `dev` is longer), a
      # genuinely drive-relative path, and a UNC share.
      check sandbox.resolveRawPath("C:\\Windows") == "C:\\Windows"
      check sandbox.resolveRawPath("c:\\Windows") == "C:\\Windows"
      check sandbox.resolveRawPath("/") == "\\"
      check sandbox.resolveRawPath("/dev/null") == "\\dev\\null"
      check sandbox.resolveRawPath("\\Users\\me") == "\\Users\\me"
      check sandbox.resolveRawPath("\\\\server\\share") == "\\\\server\\share"

    test "a native ask rule covers the msys spelling":
      let (base, proj) = newFixture("msyscover")
      defer: removeDir(base)
      withPolicy(proj):
        let target = proj / "vault" / "k.txt"
        check sandbox.askCoveredPath(msys(target))
        check sandbox.askPathDisplay(msys(target)) == ".\\vault\\k.txt"
        # The denial scrape hands the path back in the form the child
        # printed it; the grant resolves it to the native path.
        check sandbox.deniedAskPath("touch " & msys(target),
          "touch: cannot touch '" & msys(target) & "': Permission denied\n") ==
          msys(target)

    test "ask *:\\ covers all drives, UNC shares, and MSYS paths":
      let (base, proj) = newFixture("winalldrives")
      defer: removeDir(base)
      writeFile(proj / ".sandbox", "ask *:\\\nallow .\\\n")
      withPolicy(proj):
        check sandbox.askCoveredPath("C:\\Tools\\nim\\bin\\nim.exe")
        check sandbox.askCoveredPath("D:\\repos\\other\\x.txt")
        check sandbox.askCoveredPath("/c/Tools/nim/bin/nim.exe")
        check sandbox.askCoveredPath("\\\\nas\\share\\file.txt")
        check not sandbox.askCoveredPath(proj / "inside.txt")

    test "ask C:\\ never widens a single grant to the whole C: drive":
      let (base, proj) = newFixture("windriveroot")
      defer: removeDir(base)
      let outside = base / "outside"
      createDir(outside)
      let f = outside / "item.txt"
      writeFile(f, "x")
      writeFile(proj / ".sandbox", "ask C:\\\nallow .\\\n")
      withPolicy(proj):
        check sandbox.grantAskAllow(f)
        let text = readFile(proj / ".sandbox")
        check "allow C:\\\n" notin text
        check ("allow " & sandbox.askPathDisplay(f) & "\n") in text

    test "hand-written /c/... and mixed case rules resolve and collapse cleanly":
      let (base, proj) = newFixture("winmixed")
      defer: removeDir(base)
      writeFile(proj / ".sandbox",
        "ask *:\\\nallow /c/Tools/Nim\ndeny c:\\tools\\nim\n")
      withPolicy(proj):
        let res = sandbox.canonicalRules(sandbox.current).resolve()
        check res.writable.len == 0
        check not sandbox.checkRawPath("C:\\Tools\\Nim\\bin", needsWrite = false).allowed
        check sandbox.removeRule(proj / ".sandbox", "/c/TOOLS/nim")
        check "Tools" notin readFile(proj / ".sandbox")

    test "pathMentionedIn matches MSYS spellings and differing case":
      let (base, proj) = newFixture("winmention")
      defer: removeDir(base)
      withPolicy(proj):
        let p = "C:\\Windows\\Temp\\Sample.txt"
        check sandbox.pathMentionedIn(p, "cat /c/windows/temp/sample.txt")
        check sandbox.pathMentionedIn(p, "cannot open c:/Windows/Temp/Sample.txt")

    test "the grant opens the native path the bash child touched":
      let (base, proj) = newFixture("msysgrant")
      defer: removeDir(base)
      withPolicy(proj):
        let target = proj / "vault" / "k.txt"
        check sandbox.grantAskAllow(msys(target))
        let text = readFile(proj / ".sandbox")
        check "/c/" notin text
        check sandbox.checkRawPath(target, needsWrite = true).allowed

    test "the ask card names an absolute target in native drive form":
      # The question the user answers must read exactly the way the policy
      # file records it: a drive path in its native spelling, never the
      # drive-relative `/c/...` the bash child printed.
      let (base, proj) = newFixture("msyscard")
      defer: removeDir(base)
      writeFile(proj / ".sandbox",
        "deny /\nallow " & proj & "\nask C:\\Windows\\Temp\\3code_asktest\n")
      withPolicy(proj):
        check sandbox.askCoveredPath("/c/Windows/Temp/3code_asktest/k.txt")
        check sandbox.askPathDisplay("/c/Windows/Temp/3code_asktest/k.txt") ==
          "C:\\Windows\\Temp\\3code_asktest\\k.txt"

    test "an absolute grant records the native drive path":
      let (base, proj) = newFixture("msysabs")
      defer: removeDir(base)
      writeFile(proj / ".sandbox", "deny /\nallow ./\n")
      withPolicy(proj):
        let outside = "C:\\Windows\\Temp\\3code_asktest\\k.txt"
        check sandbox.grantAskAllow(msys(outside))
        let text = readFile(proj / ".sandbox")
        check ("allow " & outside & "\n") in text
        check "/c/" notin text

    test "detectAskNecessity catches MSYS Is a directory on an existing ask-covered file":
      let (base, proj) = newFixture("msyseisdir")
      defer: removeDir(base)
      let outside = base / "outside"
      createDir(outside)
      let existing = outside / "existing.txt"
      writeFile(existing, "old")
      writeFile(proj / ".sandbox", "ask /\nallow ./\n")
      withPolicy(proj):
        let mp = msys(existing)
        let v = sandbox.detectAskNecessity(
          "echo hi > " & mp,
          "cmd.sh: line 4: " & mp & ": Is a directory\n", 1, @[])
        check v.kind == avAsk
        check v.path == mp
        let vDir = sandbox.detectAskNecessity(
          "echo hi > " & msys(outside),
          "cmd.sh: line 4: " & msys(outside) & ": Is a directory\n", 1, @[])
        check vDir.kind == avNone

    test "detectAskNecessity catches relative path denials after cd /c":
      let (base, proj) = newFixture("winrelcd")
      defer: removeDir(base)
      writeFile(proj / ".sandbox", "ask *:\\\nallow .\\\n")
      withPolicy(proj):
        let cmd =
          "cd /c && ls Users/admin; echo ---; " &
          "ls Users/admin/AppData/Local 2>/dev/null | head -30"
        let rawOut =
          "ls: cannot open directory 'Users/admin': Permission denied\n---\n"
        let v = sandbox.detectAskNecessity(cmd, rawOut, 0, @[])
        check v.kind == avAsk
        check sandbox.askCanonical(v.path) == "C:\\Users\\admin"
        # Single `&` separator (cmd.exe style) works too.
        let vAmp = sandbox.detectAskNecessity(
          "cmd /c \"cd /d C:\\ & dir Users\\admin\"",
          "dir: Users\\admin: Access is denied.\n", 1, @[])
        check vAmp.kind == avAsk
        check sandbox.askCanonical(vAmp.path) == "C:\\Users\\admin"

suite "the ask gate without a terminal":
  test "a timeout denies, writes no rule, and the question is magenta":
    # Headless, the gate never arms: the wait degrades to an immediate
    # timeout, which denies and writes nothing (a session that never
    # asked a user must not rewrite the policy either). The rows it
    # painted include the permission question.
    let (base, proj) = newFixture("gate_timeout")
    defer: removeDir(base)
    withPolicy(proj):
      let before = readFile(proj / ".sandbox")
      var rows: seq[string]
      let gate = turns.runAskGate(proj / "vault" / "k.txt", "",
        proc(line: string) = rows.add(line),
        proc(line: string) =
          if rows.len > 0:
            rows[^1] = line
        ,
        proc(): tuple[output: string, code: int, diff: string] =
          ("retried", 0, ""),
        "tool")
      check gate.fired
      check not gate.granted
      check gate.result.output == ""      # the retry never ran
      check readFile(proj / ".sandbox") == before
      var sawAllowRow = false
      for row in rows:
        if "▤ allow " & relVault & relSep & "k.txt?" in row:
          sawAllowRow = true
          check row.startsWith(util.MagentaFg)
      check sawAllowRow
      check rows.anyIt("denied" in it and "not retried" in it)
      var roRows: seq[string]
      let roGate = turns.runAskGate(proj / "vault" / "k.txt", "",
        proc(line: string) = roRows.add(line),
        proc(line: string) =
          if roRows.len > 0: roRows[^1] = line,
        proc(): tuple[output: string, code: int, diff: string] =
          ("retried", 0, ""),
        "tool", readOnly = true)
      check roGate.fired and not roGate.granted
      check roRows.anyIt(
        ("▤ read " & relVault & relSep & "k.txt?") in it and
        it.startsWith(util.MagentaFg))

proc captureStdout(body: proc()): string =
  ## Swap the `stdout` var for a temp file around the call (same pattern
  ## as test_sync_frames/test_display).
  let outPath = getTempDir() / "threecode_askcolor_" &
    $getCurrentProcessId() & ".txt"
  let saved = stdout
  let f = open(outPath, fmWrite)
  stdout = f
  try:
    body()
    stdout.flushFile()
  finally:
    stdout = saved
    close(f)
  result = readFile(outPath)
  removeFile(outPath)

suite "sandbox ask viewport":
  test "rerun sits below the diff with one blank line and one icon":
    let diff = (removed: @["ask ~"], added: @["allow ~"])
    let g = newGrid()
    g.resize(80, 24)
    g.feed(display.sandboxChangeBytes(diff, rerun = true))
    var rows: seq[string]
    for row in g.rows:
      var text = ""
      for cell in row: text.add cell.text
      rows.add text.strip(leading = false)
    check rows[0..3] == @["▤ -ask ~", "  +allow ~", "", "  command rerun"]
    # The rerun hint is the off-white tier (dark-mode `OffWhiteFg`, 252), a
    # step below the bright-white assistant tone.
    check g.cellAt(3, 2).fgColor == col256
    check g.cellAt(3, 2).fgColorIdx == 252
    check "command rerun" notin display.sandboxChangeBytes(diff)
    const warning = "Applying sandbox rule"
    when defined(windows):
      check rows.join("\n").count(warning) == 1
      check "may take a while" in rows[4]
    else:
      check warning notin rows.join("\n")
    check warning notin display.sandboxChangeBytes(diff)

  test "white command and magenta question with blank separators":
    var e: TerminalEngine
    var ed = initEditor(historyFile = "")
    ed.width = 80
    let (base, proj) = newFixture("card_layout")
    defer: removeDir(base)
    var view = initStreamingView(banner = "ls vault")
    view.setAlert(true)
    var card: seq[string]
    withPolicy(proj):
      discard turns.runAskGate(proj / "vault" / "k.txt", "",
        proc(line: string) = view.addLine(line),
        proc(line: string) = view.buf[^1] = line,
        proc(): tuple[output: string, code: int, diff: string] =
          ("retried", 0, ""),
        "tool", clearCard = proc() = card = view.viewportRowsAt(80))
    let bytes = captureStdout(proc() =
      e.renderToolViewport(card, noFooterFrame(),
        inputRunning = true, editor = addr ed, termW = 80,
        bannerRows = view.bannerRowCountAt(80), alert = view.alert))
    var g = newGrid()
    g.resize(80, 24)
    g.feed(bytes)
    var rows: seq[string]
    for r in 0 ..< g.rows.len:
      var text = ""
      for c in g.rows[r]:
        text.add c.text
      if rows.len == 0 and text.strip.len == 0: continue
      if rows.len == 9: break
      rows.add text.strip(leading = false)
      if text.strip.len == 0: continue
      const promptColor = when defined(windows): colBrightMagenta else: colMagenta
      let expected = if rows.len == 1: colBrightWhite else: promptColor
      for cell in g.rows[r]:
        if cell.text.strip.len > 0: check cell.fgColor == expected
    check rows.len >= 9
    if rows.len >= 9:
      check rows[0..7] == @["$ ls vault", "",
        "▤ allow " & relVault & relSep & "k.txt?", "",
        "  Ctrl-G   :a       yes",
        "  Ctrl-O   :f       yes, with parent directory",
        "  ESC      :d       no", ""]
      check rows[8].startsWith("  no in ")

suite "host ask rules and % all-hosts":
  test "% is canonical all-hosts and deprecated * aliases to %":
    let (base, proj) = newFixture("host_pct")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask %\n")
    withPolicy(proj):
      check sandbox.askCoveredHost("google.com", 443)
      check sandbox.askCoveredHost("foo.example.org", 80)
      check not sandbox.checkRawHost("google.com", 443)
      check "ask       %\n" in sandbox.renderSandbox(sandbox.current)
    # Deprecated `*` parses identically and normalizes to `%`.
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask *\n")
    withPolicy(proj):
      check sandbox.askCoveredHost("google.com", 443)
      check "ask       %\n" in sandbox.renderSandbox(sandbox.current)
      # `:sandbox allow *` replaces `ask *` in-place and writes `%`.
      check sandbox.appendRule(proj / ".sandbox", "*", akWritable)
      let text = readFile(proj / ".sandbox")
      check "allow %\n" in text
      check "ask *" notin text
      check sandbox.checkRawHost("google.com", 443)

  test "host rule precedence and wildcard apex+subdomain matching":
    let (base, proj) = newFixture("host_prec")
    defer: removeDir(base)
    writeFile(proj / ".sandbox",
      "ask /\nallow ./\nask %\nallow *.example.org\ndeny evil.example.org\n")
    withPolicy(proj):
      check sandbox.checkRawHostAccess("example.org", 443) == akWritable
      check sandbox.checkRawHostAccess("foo.example.org", 443) == akWritable
      check sandbox.checkRawHostAccess("a.b.example.org", 443) == akWritable
      check sandbox.checkRawHostAccess("evil.example.org", 443) == akDeny
      check sandbox.checkRawHostAccess("notexample.org", 443) == akAsk
      check sandbox.checkRawHostAccess("google.com", 443) == akAsk
    # Later `%` rule overrides an earlier allow (last-match-wins).
    writeFile(proj / ".sandbox",
      "ask /\nallow ./\nask %\nallow google.com\ndeny %\n")
    withPolicy(proj):
      check sandbox.checkRawHostAccess("google.com", 443) == akDeny

  test "hostDomainComponent widens subdomains and protects apexes and IPs":
    check sandbox.hostDomainComponent("foo.example.org") == "*.example.org"
    check sandbox.hostDomainComponent("a.b.example.org") == "*.example.org"
    check sandbox.hostDomainComponent("foo.example.org:443") == "*.example.org:443"
    check sandbox.hostDomainComponent("sub.example.co.uk") == "*.example.co.uk"
    check sandbox.hostDomainComponent("a.b.foo.github.io") == "*.foo.github.io"
    # Apex domains, multi-label public-suffix apexes, single-label hosts, IPs:
    check sandbox.hostDomainComponent("google.com") == "google.com"
    check sandbox.hostDomainComponent("example.org") == "example.org"
    check sandbox.hostDomainComponent("example.co.uk") == "example.co.uk"
    check sandbox.hostDomainComponent("foo.github.io") == "foo.github.io"
    check sandbox.hostDomainComponent("localhost") == "localhost"
    check sandbox.hostDomainComponent("127.0.0.1") == "127.0.0.1"
    check sandbox.hostDomainComponent("::1") == "::1"
    check sandbox.hostDomainComponent("%") == "%"
    check sandbox.hostDomainComponent("*.example.org") == "*.example.org"

  test "grantAskAllowHost appends under ask % and flips exact rules in place":
    let (base, proj) = newFixture("host_grant")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask %\n")
    withPolicy(proj):
      check sandbox.grantAskAllowHost("google.com", "google.com", 443)
      check readFile(proj / ".sandbox").endsWith("ask %\nallow google.com\n")
      check sandbox.checkRawHost("google.com", 443)
      check sandbox.askCoveredHost("foo.example.org", 443)
      # Entire-domain grant allows both apex and subdomains.
      check sandbox.grantAskAllowHost("*.example.org", "foo.example.org", 443)
      check sandbox.checkRawHost("example.org", 443)
      check sandbox.checkRawHost("foo.example.org", 443)
      check sandbox.checkRawHost("bar.example.org", 443)
    # Exact covering ask rule flips in place.
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask foo.example.org\ndeny bar.example.org\n")
    withPolicy(proj):
      check sandbox.grantAskAllowHost("foo.example.org", "foo.example.org", 443)
      check readFile(proj / ".sandbox") ==
        "ask /\nallow ./\nallow foo.example.org\ndeny bar.example.org\n"

  test ":f on a subdomain target widens to *.domain":
    let (base, proj) = newFixture("host_cmd_f")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask %\n")
    withPolicy(proj):
      sandbox.noteAskHostRequested("foo.example.org")
      let res = sandbox.applySandboxCmd(parseSandboxCmd(":f @^"))
      check res.ok
      check res.changed
      check res.addedAllow
      check "allow *.example.org" in readFile(proj / ".sandbox")
      check sandbox.checkRawHost("example.org", 443)
      check sandbox.checkRawHost("bar.example.org", 443)

  test "detectAskNecessity handles doConnect asks, hard denies, and optional notices":
    let (base, proj) = newFixture("host_detect")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask %\ndeny blocked.example\n")
    withPolicy(proj):
      # Failing command with host ask beats uncorroborated file read probe.
      let v1 = sandbox.detectAskNecessity("curl https://foo.example.org",
        "curl: (56) CONNECT tunnel failed, response 403\n", 56,
        @[
          DenyEvent(op: doRead, call: "openat", path: proj / "vault" / "k.txt", err: "Permission denied"),
          DenyEvent(op: doConnect, call: "connect", host: "foo.example.org", port: 443, err: "403 Forbidden")
        ])
      check v1.kind == avAsk
      check v1.isHost
      check v1.host == "foo.example.org"
      check v1.port == 443'u16
      # Plain HTTP 403 where curl exits 0 still asks.
      let v2 = sandbox.detectAskNecessity("curl http://google.com",
        "", 0,
        @[DenyEvent(op: doConnect, call: "http", host: "google.com", port: 80, err: "403 Forbidden")],
        allowedConnects = 0)
      check v2.kind == avAsk
      check v2.isHost
      check v2.host == "google.com"
      # Succeeding command that already connected elsewhere: uncorroborated
      # background connect (e.g. OCSP) is an optional notice, not a prompt.
      let v3 = sandbox.detectAskNecessity("curl https://google.com",
        "<html>ok</html>\n", 0,
        @[DenyEvent(op: doConnect, call: "http", host: "ocsp.pki.goog", port: 80, err: "403 Forbidden")],
        allowedConnects = 1)
      check v3.kind == avOptionalNotice
      check v3.isHost
      check v3.host == "ocsp.pki.goog"
      # Hard-denied host sets hardDenied and never asks.
      let v4 = sandbox.detectAskNecessity("curl https://blocked.example",
        "curl: (56) CONNECT tunnel failed, response 403\n", 56,
        @[DenyEvent(op: doConnect, call: "connect", host: "blocked.example", port: 443, err: "403 Forbidden")])
      check v4.kind == avNone
      check v4.hardDenied

  test "host ask card shows entire-domain option for subdomains only":
    let (base, proj) = newFixture("host_card")
    defer: removeDir(base)
    writeFile(proj / ".sandbox", "ask /\nallow ./\nask %\n")
    withPolicy(proj):
      var subLines: seq[string]
      discard turns.runAskHostGate("foo.example.org", 443'u16, "",
        proc(line: string) = subLines.add(line),
        proc(line: string) =
          if subLines.len > 0: subLines[^1] = line,
        proc(): tuple[output: string, code: int, diff: string] = ("", 0, ""),
        "command")
      let subText = subLines.join("\n")
      check "allow foo.example.org?" in subText
      check ":a" in subText
      check "yes" in subText
      check ":f" in subText
      check "yes, entire domain" in subText
      check ":d" in subText
      var apexLines: seq[string]
      discard turns.runAskHostGate("google.com", 443'u16, "",
        proc(line: string) = apexLines.add(line),
        proc(line: string) =
          if apexLines.len > 0: apexLines[^1] = line,
        proc(): tuple[output: string, code: int, diff: string] = ("", 0, ""),
        "command")
      let apexText = apexLines.join("\n")
      check "allow google.com?" in apexText
      check ":a" in apexText
      check "yes, entire domain" notin apexText
      check ":d" in apexText

  test "wallproxy captures ask denials and honors immediate updatePolicy":
    let (base, proj) = newFixture("host_proxy")
    defer: removeDir(base)
    let polFile = proj / ".sandbox"
    writeFile(polFile, "ask /\nallow ./\nask %\n")
    # Local upstream echo target on loopback
    let srv = newSocket(buffered = false)
    srv.setSockOpt(OptReuseAddr, true)
    srv.bindAddr(Port(0), "127.0.0.1")
    srv.listen()
    defer: srv.close()
    let srvPort = uint16(srv.getLocalAddr()[1])
    var proxy = wallproxy.startWallProxy(polFile, proj, port = 0)
    defer: wallproxy.stopWallProxy(proxy)
    # 1. Under `ask %`, CONNECT returns 403 and records an akAsk event.
    wallproxy.beginCapture(proxy)
    let c1 = newSocket()
    c1.connect("127.0.0.1", Port(proxy.port))
    c1.send("CONNECT 127.0.0.1:" & $srvPort & " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    let r1 = c1.recvLine(timeout = 3000)
    c1.close()
    check "403" in r1
    let cap1 = wallproxy.endCapture(proxy)
    check cap1.allowedCount == 0
    check cap1.events.len == 1
    check cap1.events[0].host == "127.0.0.1"
    check cap1.events[0].port == srvPort
    check cap1.events[0].access == akAsk
    # 2. Push `allow 127.0.0.1` immediately via updatePolicy (no mtime wait).
    let updated = sandbox.parsePolicy("ask /\nallow ./\nask %\nallow 127.0.0.1\n", proj)
    wallproxy.updatePolicy(proxy, updated)
    wallproxy.beginCapture(proxy)
    let c2 = newSocket()
    c2.connect("127.0.0.1", Port(proxy.port))
    c2.send("CONNECT 127.0.0.1:" & $srvPort & " HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    let r2 = c2.recvLine(timeout = 3000)
    c2.close()
    check "200" in r2
    let cap2 = wallproxy.endCapture(proxy)
    check cap2.allowedCount == 1
    check cap2.events.len == 0

  test "allow * / allow % allows all hosts and disables POSIX wall fencing":
    let (base, proj) = newFixture("host_allow_all")
    defer: removeDir(base)
    proc hostsAllowAll(text: string): bool =
      let pol = sandbox.parsePolicy(text, proj)
      sandbox.toHostList(pol.resolve().hosts).allowsAllHosts()
    check hostsAllowAll("ask /\nallow ./\n")
    check hostsAllowAll("ask /\nallow ./\nallow *\n")
    check hostsAllowAll("ask /\nallow ./\nallow %\n")
    check hostsAllowAll("ask /\nallow ./\nask %\nallow *\n")
    check hostsAllowAll("ask /\nallow ./\ndeny evil.com\nallow %\n")
    check hostsAllowAll("ask /\nallow ./\nallow %\nallow example.com\n")
    check not hostsAllowAll("ask /\nallow ./\nask %\n")
    check not hostsAllowAll("ask /\nallow ./\ndeny %\n")
    check not hostsAllowAll("ask /\nallow ./\nallow %\ndeny evil.com\n")
    check not hostsAllowAll("ask /\nallow ./\nallow %\nask evil.com\n")
    check not hostsAllowAll("ask /\nallow ./\nallow %:443\n")
    check not hostsAllowAll("ask /\nallow ./\nallow example.com\n")
    check not hostsAllowAll("ask /\nallow ./\ndeny evil.com\n")
    when defined(posix):
      check not sandbox.wallProxyNeeded(sandbox.parsePolicy("ask /\nallow ./\nallow *\n", proj))
      check not sandbox.wallProxyNeeded(sandbox.parsePolicy("ask /\nallow ./\nask %\nallow %\n", proj))
      check sandbox.wallProxyNeeded(sandbox.parsePolicy("ask /\nallow ./\nallow %\ndeny evil.com\n", proj))
      check sandbox.wallProxyNeeded(sandbox.parsePolicy("ask /\nallow ./\nallow %:443\n", proj))
    else:
      # Windows WFP blocks direct egress for the sandbox user unconditionally,
      # so any host rule still needs the wall proxy to carry traffic out.
      check sandbox.wallProxyNeeded(sandbox.parsePolicy("ask /\nallow ./\nallow *\n", proj))

  test "double path separators match output and batch denials ask first failure":
    let (base, proj) = newFixture("double_slash")
    defer: removeDir(base)
    let maildir = base / "Maildir"
    createDir(maildir / ".Archive")
    createDir(maildir / ".Trash")
    writeFile(proj / ".sandbox", "ask /\nallow ./\n")
    withPolicy(proj):
      let rootLock = maildir / ".mbsyncstate.lock"
      let archLock = maildir / ".Archive" / ".mbsyncstate.lock"
      let trashLock = maildir / ".Trash" / ".mbsyncstate.lock"
      let rawOut =
        "Error: cannot create lock file " & maildir & "//.mbsyncstate.lock: Permission denied\n" &
        "Error: cannot create lock file " & maildir & "//.Archive/.mbsyncstate.lock: Permission denied\n" &
        "Error: cannot create lock file " & maildir & "//.Trash/.mbsyncstate.lock: Permission denied\n"
      # Canonical single-slash event paths match double-slash output.
      check sandbox.pathMentionedIn(rootLock, rawOut)
      check sandbox.pathMentionedIn(archLock, rawOut)
      # Fallback scraper extracts the first double-slash lock path.
      let scraped = sandbox.deniedAskPath("mbsync -a", rawOut)
      check sandbox.askCanonical(scraped) == sandbox.askCanonical(rootLock)
      # Multiple tier-1 write denials pick the FIRST failure (Maildir root),
      # not the last (.Trash), even when events carry canonical single slashes
      # and output carries `//` (including on exit code 0).
      let events = @[
        sandbox.DenyEvent(op: doWrite, call: "openat", path: rootLock, err: "Permission denied"),
        sandbox.DenyEvent(op: doWrite, call: "openat", path: archLock, err: "Permission denied"),
        sandbox.DenyEvent(op: doWrite, call: "openat", path: trashLock, err: "Permission denied")
      ]
      let v1 = sandbox.detectAskNecessity("mbsync -a", rawOut, 1, events)
      check v1.kind == avAsk
      check not v1.readOnly
      check sandbox.askCanonical(v1.path) == sandbox.askCanonical(rootLock)
      let v0 = sandbox.detectAskNecessity("mbsync -a", rawOut, 0, events)
      check v0.kind == avAsk
      check sandbox.askCanonical(v0.path) == sandbox.askCanonical(rootLock)
      # Widening the missing lock file grants Maildir itself, covering all boxes.
      check sandbox.grantAskAllow(sandbox.askCanonical(v1.path), widenMissing = true)
      check sandbox.checkRawPath(trashLock, needsWrite = true).allowed
      # Retry budget accommodates multi-step commands (> 3 distinct grants).
      check turns.MaxBashAskRetries >= 16

  test "uncorroborated write/exec denial asks even on exit 0 (piped commands)":
    # A piped command like `vdirsyncer sync 2>&1 | tail -20` masks the
    # producer's non-zero exit code to 0, and tools like sqlite/vdirsyncer
    # often report `attempt to write a readonly database` without naming the
    # denied file path. A structured tier-3 write/exec denial on an ask or
    # `read`-covered path must still raise an ask card instead of falling
    # through to an unrelated startup probe notice (`skipped .../site-packages`).
    let (base, proj) = newFixture("piped_tier3_write")
    defer: removeDir(base)
    let sitePkgs = base / "site-packages"
    let statusDir = base / "vdirsyncer" / "status"
    createDir(sitePkgs)
    createDir(statusDir)
    let holidaysDb = statusDir / "holidays.items"
    let vacationDb = statusDir / "vacation.items"
    writeFile(holidaysDb, "db")
    writeFile(vacationDb, "db")
    writeFile(proj / ".sandbox",
      "ask /\nallow ./\nread " & statusDir & "\n")
    withPolicy(proj):
      let rawOut =
        "Syncing holidays\n" &
        "error: Unknown error occurred for holidays: attempt to write a readonly database\n" &
        "error: Use `-vdebug` to see the full traceback.\n" &
        "Syncing vacation\n" &
        "error: Unknown error occurred for vacation: attempt to write a readonly database\n" &
        "error: Use `-vdebug` to see the full traceback.\n"
      let siteProbe = sandbox.DenyEvent(
        op: doRead, call: "opendir", path: sitePkgs, err: "Permission denied")
      let holidaysWrite = sandbox.DenyEvent(
        op: doWrite, call: "open64", path: holidaysDb, err: "Permission denied")
      let vacationWrite = sandbox.DenyEvent(
        op: doWrite, call: "open64", path: vacationDb, err: "Permission denied")
      # Piped exit 0: first write denial wins over earlier read probe.
      let v0 = sandbox.detectAskNecessity(
        "vdirsyncer sync 2>&1 | tail -20", rawOut, 0,
        @[siteProbe, holidaysWrite, vacationWrite])
      check v0.kind == avAsk
      check not v0.readOnly
      check sandbox.askCanonical(v0.path) == sandbox.askCanonical(holidaysDb)
      # Semantic exit 1 (e.g. piped to `grep` with no matches) also asks.
      let vSem = sandbox.detectAskNecessity(
        "vdirsyncer sync 2>&1 | grep -i synced", "", 1,
        @[siteProbe, holidaysWrite], semanticExit = true)
      check vSem.kind == avAsk
      check not vSem.readOnly
      check sandbox.askCanonical(vSem.path) == sandbox.askCanonical(holidaysDb)
      # Piped multi-host command with upstreamFailed = true asks even when
      # allowedConnects > 0 (another host already succeeded).
      let vHostPipe = sandbox.detectAskNecessity(
        "vdirsyncer sync 2>&1 | tail -20", "", 0,
        @[DenyEvent(op: doConnect, call: "connect", host: "cal.example.org",
                    port: 443, err: "403 Forbidden")],
        allowedConnects = 1, upstreamFailed = true)
      check vHostPipe.kind == avNone # no `ask %` yet in this policy
      writeFile(proj / ".sandbox",
        "ask /\nallow ./\nread " & statusDir & "\nask %\n")
      sandbox.current = sandbox.loadPolicy(proj)
      let vHostPipeAsk = sandbox.detectAskNecessity(
        "vdirsyncer sync 2>&1 | tail -20", "", 0,
        @[DenyEvent(op: doConnect, call: "connect", host: "cal.example.org",
                    port: 443, err: "403 Forbidden")],
        allowedConnects = 1, upstreamFailed = true)
      check vHostPipeAsk.kind == avAsk
      check vHostPipeAsk.isHost and vHostPipeAsk.host == "cal.example.org"
      # Uncorroborated exec denial on exit 0 (piped) asks readOnly.
      let helperBin = base / "helper"
      writeFile(helperBin, "#!/bin/sh\n")
      let execEv = sandbox.DenyEvent(
        op: doExec, call: "execve", path: helperBin, err: "Permission denied")
      let vExec = sandbox.detectAskNecessity(
        "mytool 2>&1 | tail -20", "", 0, @[siteProbe, execEv])
      check vExec.kind == avAsk
      check vExec.readOnly
      check sandbox.askCanonical(vExec.path) == sandbox.askCanonical(helperBin)
      # A read event on a `read`-covered path is not ask-covered (only writes are).
      let roReadEv = sandbox.DenyEvent(
        op: doRead, call: "openat", path: holidaysDb, err: "Permission denied")
      let vRoRead = sandbox.detectAskNecessity(
        "vdirsyncer sync", "", 1, @[roReadEv])
      check vRoRead.kind == avNone
      # A hard-denied host still blocks falling through to uncorroborated tier-3
      # writes on exit 0.
      writeFile(proj / ".sandbox",
        "ask /\nallow ./\nread " & statusDir & "\ndeny blocked.example\n")
      sandbox.current = sandbox.loadPolicy(proj)
      let hardHostEv = sandbox.DenyEvent(
        op: doConnect, call: "connect", host: "blocked.example", port: 443,
        err: "403 Forbidden")
      let vHostDeny = sandbox.detectAskNecessity(
        "myclient 2>&1 | tail -20", "", 0, @[hardHostEv, holidaysWrite])
      check vHostDeny.kind == avNone
      check vHostDeny.hardDenied