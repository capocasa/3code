discard """
  # Exactly one policy file is active: the repo `.sandbox` when it
  # exists, else the user file `~/.config/3code/sandbox` when the
  # user wrote one, else the built-in default in memory. 3code never
  # creates the user file: a user who never configured anything always
  # gets the current shipped default, not the default a long-ago first
  # run froze to disk. The repo slot is the directory store's
  # `.3code/sandbox` with the legacy root-level `.sandbox` as fallback,
  # and the selection cascades up the parent directories (nearest
  # wins; the store-file selection and cascade are covered in
  # tests/config/test_dirsettings.nim). The parser itself is
  # exhaustively tested in sandwall's test_rules; these tests cover
  # the 3code-facing surface: file selection via `activePolicyPath`,
  # the default fallback, the materialization in `appendRule`, and
  # the mtime-driven `reloadIfChanged` that picks up mid-session
  # policy edits.
"""
import std/[unittest, os, times, strutils, json]
import threecode/sandbox
import threecode/types
import threecode/util
import threecode/[minline, ui, dirsettings]

# Use platform-appropriate absolute paths so the test is meaningful on
# both Unix and Windows. On Windows a bare "/opt" is not absolute (no
# drive letter), so policy path normalization would resolve it relative
# to cwd and the path assertions would fail.
when defined(windows):
  const opt = "C:\\opt"
  const varDir = "C:\\var"
  const proj = "C:\\proj"
  const allRoot = "*:\\"
  const relCur = ".\\"
  const relSep = "\\"
else:
  const opt = "/opt"
  const varDir = "/var"
  const proj = "/proj"
  const allRoot = "/"
  const relCur = "./"
  const relSep = "/"

proc pollutingAncestorSlot(): string =
  ## The first existing policy slot at or above the temp root, "" when
  ## clean. A leftover /tmp/.3code/sandbox from some earlier session
  ## hijacks the ancestor cascade of every fixture under getTempDir(),
  ## so tests that assert what loads when the fixture itself has no
  ## file cannot run on such a machine. Not a product bug - the slot
  ## loads exactly as designed - the fixture just cannot control
  ## machine-global ancestors, so those tests skip with the culprit
  ## named instead of failing.
  for d in dirsettings.ancestorsNearestFirst(getTempDir()):
    for p in [d / StoreDirName / "sandbox", d / ".sandbox"]:
      if fileExists(p): return p
  ""

proc newFixture(name: string): tuple[home, proj: string] =
  ## Isolated XDG config home + project dir; restores env on teardown
  ## via the caller's defer.
  let base = getTempDir() / ("3code_sbtest_" & name & "_" & $getCurrentProcessId())
  if dirExists(base): removeDir(base)
  result = (base / "xdg", base / "proj")
  createDir(result.home)
  createDir(result.proj)
  # The directory-settings store exists so tests that write a policy
  # straight to `repoPolicyPath` (the `.3code/sandbox` slot) need no
  # createDir of their own.
  createDir(result.proj / ".3code")
  putEnv("XDG_CONFIG_HOME", result.home)

suite "single active policy file":
  test "default text asks root, keeps tmp and cwd writable":
    let s = canonicalRules(parsePolicy(defaultPolicyText(), proj))
    # The floor is ask, not deny: unmentioned paths close the same way
    # (and the OS backends enforce ask like deny), but the file tools
    # and bash offer the user a one-key grant instead of failing
    # silent and forever.
    check s.checkPath("/") == akAsk
    when defined(windows):
      check s.checkPath(getHomeDir() / "AppData" / "Local" / "Temp") == akWritable
      # The WFP fence blocks every non-loopback connect for the
      # sandbox user, so the wall proxy is the only egress and it
      # only runs when the policy names a host: `ask %` arms the proxy
      # and prompts interactively on first connect.
      check s.resolve().hosts.len == 1
      check s.resolve().hosts[0].access == akAsk
      check s.resolve().hosts[0].host == AllHostsTarget
      check toHostList(s.resolve().hosts).checkHost("google.com", 443) == akAsk
    else:
      # bash needs /tmp for heredocs (and the model drops scratch files
      # there by the system prompt) are writable out of the box.
      check s.checkPath(resolveRawPath("/tmp")) == akWritable
      check s.checkPath(resolveRawPath("/var/tmp")) == akWritable
      # Default host floor: `ask %` routes through the wall proxy and
      # prompts interactively on first connect.
      check s.resolve().hosts.len == 1
      check s.resolve().hosts[0].access == akAsk
      check s.resolve().hosts[0].host == AllHostsTarget
      check toHostList(s.resolve().hosts).checkHost("google.com", 443) == akAsk

  test "default text keeps development working":
    # The dev-home rules exist because the tools are fatal without
    # them: git aborts every command when ~/.gitconfig exists but is
    # unreadable (community report: "the sandbox blocks git"), and
    # the file tools need /usr/bin/env and the shells to read
    # projects. Everything else under $HOME - toolchain caches and
    # binaries included - rides the `ask /` floor: closed, grantable
    # on one key. Lock the resolved behaviour in so a default-policy
    # edit has to notice.
    let s = canonicalRules(parsePolicy(defaultPolicyText(), proj))
    let h = getHomeDir()
    when defined(windows):
      # HOME is the per-run tmp for the bash child, so VCS user config
      # is seeded as a file copy instead of granted by rule.
      check s.checkPath(h / "AppData" / "Local" / "Temp") == akWritable
      # `allow $tmp` is the environment's temp dir (getTempDir)
      check s.checkPath(resolveRawPath(getTempDir()) / "sub" / "x") == akWritable
      check s.checkPath(h / "AppData" / "Local" / "npm-cache") == akAsk
      # Windows OS baseline trees are explicit readonly rules so reads
      # under them do not trigger ask prompts while drive root stays ask.
      check s.checkPath(r"C:\Windows\System32\cmd.exe") == akReadOnly
      check s.checkPath(r"C:\Program Files\Git\bin\git.exe") == akReadOnly
      check s.checkPath(r"C:\Program Files (x86)\Common Files") == akReadOnly
      check s.checkPath(r"C:\") == akAsk
    else:
      check s.checkPath(h / ".gitconfig") == akReadOnly
      check s.checkPath(h / ".config" / "git") == akReadOnly
      check s.checkPath(h / ".hgrc") == akReadOnly
      check s.checkPath(h / ".config" / "hg") == akReadOnly
      check s.checkPath(h / ".local" / "bin") == akReadOnly
      check s.checkPath(h / ".cache" / "go-build") == akWritable
      check s.checkPath(resolveRawPath("/tmp")) == akWritable
      check s.checkPath(resolveRawPath("/var/tmp")) == akWritable
      # The default spells these with dynamic tokens: `$tmp` is /tmp,
      # `$usertmp` the environment's temp dir (a custom TMPDIR, macOS
      # /var/folders/..., not just /tmp).
      check s.checkPath(resolveRawPath("/tmp") / "x") == akWritable
      check s.checkPath(resolveRawPath(getTempDir()) / "sub" / "x") == akWritable
      when defined(macosx):
        check s.checkPath(h / "Library" / "Caches") == akWritable
        check s.checkPath("/System/Library") == akReadOnly
        check s.checkPath("/Applications") == akReadOnly
      else:
        check s.checkPath(h / "Library" / "Caches") == akAsk
        check s.checkPath(resolveRawPath("/lib")) == akReadOnly
        check s.checkPath(resolveRawPath("/proc")) == akReadOnly
      # OS baseline paths live in the default rules directly (no hidden
      # baseline injected by sandwall).
      check s.checkPath(resolveRawPath("/usr/bin/env")) == akReadOnly
      check s.checkPath(resolveRawPath("/bin/sh")) == akReadOnly
      check s.checkPath(resolveRawPath("/etc/hosts")) == akReadOnly
      check s.checkPath(resolveRawPath("/dev/null")) == akWritable
      check s.checkPath(resolveRawPath("/dev/ptmx")) == akWritable
    # Toolchain homes are not pre-granted: `ask /` handles them on
    # demand (they used to be allow/readonly lines here).
    for p in [h / "go" / "pkg" / "mod", h / ".cargo" / "registry",
              h / ".cargo" / "bin" / "cargo", h / ".rustup" / "toolchains",
              h / ".nimble" / "pkgs2", h / ".choosenim" / "toolchains",
              h / ".npm" / "_cacache", h / "AppData" / "Local" / "zig"]:
      check s.checkPath(p) == akAsk
    # Token-bearing dotfiles stay fenced: ask, not silent deny.
    check s.checkPath(h / ".npmrc") == akAsk
    check s.checkPath(h / ".cargo" / "credentials") == akAsk
    check s.checkPath(h / ".git-credentials") == akAsk
    # ~/.ssh opens only config and known_hosts (on every OS): ssh
    # keeps resolving hosts and identities. Everything else under it
    # - the OpenSSH default identities and a freely named key alike -
    # is ask, never silently denied and never readable.
    check s.checkPath(h / ".ssh") == akAsk
    check s.checkPath(h / ".ssh" / "config") == akReadOnly
    check s.checkPath(h / ".ssh" / "known_hosts") == akReadOnly
    check s.checkPath(h / ".ssh" / "id_ed25519") == akAsk
    check s.checkPath(h / ".ssh" / "work_key") == akAsk
    check s.checkPath(h / ".ssh" / "id_ed25519.pub") == akAsk
    # Project dir stays writable on every OS.
    check s.checkPath(proj) == akWritable

  test "repo file wins over the user file; never both":
    let dirt = pollutingAncestorSlot()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      let (home, projDir) = newFixture("sel")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        removeDir(home.parentDir)
      let userFile = home / "3code" / "sandbox"
      check not fileExists(userFile)
      # No file at all -> the built-in default is the policy text, and
      # nothing is written into the user config dir.
      check readPolicyText(projDir) == defaultPolicyText()
      check not fileExists(userFile)
      # The bash box child needs a file; the default materializes in
      # the per-run temp area, never in the user config.
      let mat = defaultPolicyFilePath(projDir)
      check mat != userFile
      check fileExists(mat)
      check readFile(mat) == defaultPolicyText()
      check not fileExists(userFile)
      # A user file the user wrote is respected and never overwritten.
      createDir(userFile.parentDir)
      writeFile(userFile, "deny /\nallow " & opt & "\n")
      check readPolicyText(projDir) == "deny /\nallow " & opt & "\n"
      check defaultPolicyFilePath(projDir) == userFile
      check activePolicyPath(projDir) == userFile
      # Repo file appears -> it alone is active.
      writeFile(repoPolicyPath(projDir), "allow /\n")
      check activePolicyPath(projDir) == repoPolicyPath(projDir)

  test "materialized default keeps the project dir writable":
    let dirt = pollutingAncestorSlot()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      let (home, projDir) = newFixture("mat")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        removeDir(home.parentDir)
      # The built-in default grants the project dir via `allow ./`.
      let s = parsePolicy(defaultPolicyText(), projDir)
      check s.checkPath(projDir) == akWritable
      # The materialized file must not be `.sandbox`-named: the box
      # child resolves relative targets against the parent of a
      # `.sandbox`-named policy file, which for a temp-dir
      # materialization would redirect `allow ./` from the project dir
      # to the temp dir (regression: the project was unwritable by
      # default).
      let mat = defaultPolicyFilePath(projDir)
      check mat.extractFilename != PolicyFile
      # Resolved against the real project dir, the materialized text
      # still grants it.
      let m = parsePolicy(readFile(mat), projDir)
      check m.checkPath(projDir) == akWritable

  test "appendRule materializes the repo file from the user file":
    let dirt = pollutingAncestorSlot()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      let (home, projDir) = newFixture("edit")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        removeDir(home.parentDir)
      let userFile = home / "3code" / "sandbox"
      createDir(userFile.parentDir)
      writeFile(userFile, "deny /\nallow " & opt & "\n")
      let repoFile = repoPolicyPath(projDir)
      check not fileExists(repoFile)
      let oldCwd = getCurrentDir()
      setCurrentDir(projDir)
      try:
        check appendRule(repoFile, varDir, akReadOnly)
      finally:
        setCurrentDir(oldCwd)
      # The repo file starts from the user's baseline, then the new rule.
      let text = readFile(repoFile)
      check text.contains("allow " & opt)
      check text.contains("readonly " & varDir)
      # The user file is untouched by the repo edit.
      check readFile(userFile) == "deny /\nallow " & opt & "\n"

  test "appendRule writes portable relative targets and native absolute ones":
    let (home, projDir) = newFixture("portable")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let userFile = home / "3code" / "sandbox"
    createDir(userFile.parentDir)
    writeFile(userFile, "deny /\n")
    let repoFile = repoPolicyPath(projDir)
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      # absolute path under the project dir writes relative
      check appendRule(repoFile, projDir / "src" / "foo.nim", akWritable)
      # ./ form stays, home contracts to ~
      check appendRule(repoFile, "./build/out", akWritable)
      check appendRule(repoFile, getHomeDir() / "dl", akDeny)
      # absolute path outside project/home stays absolute
      check appendRule(repoFile, varDir, akReadOnly)
    finally:
      setCurrentDir(oldCwd)
    let text = readFile(repoFile)
    check text.contains("allow " & relCur & "src" & relSep & "foo.nim\n")
    check text.contains("allow " & relCur & "build" & relSep & "out\n")
    check text.contains("deny ~" & relSep & "dl\n")
    check text.contains("readonly " & varDir & "\n")
    check projDir notin text.splitLines[^4..^1].join("\n")

  test "appendRule replaces an existing rule at its line, in place":
    # Order is meaning in this policy (last match wins), so flipping a
    # verb must not move the rule behind later rules: `:sandbox ask /`
    # over `deny /` used to re-stack the rule at the end and swallow
    # every allow written after it.
    let (home, projDir) = newFixture("inplace")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile,
      "deny " & opt & "\nallow " & varDir & "\nallow ./\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      check appendRule(repoFile, opt, akAsk)
    finally:
      setCurrentDir(oldCwd)
    check readFile(repoFile) ==
      "ask " & opt & "\n" &
      "allow " & varDir & "\n" &
      "allow ./\n"

  test "appendRule matches a rule written in another spelling":
    # `./foo` in the file and the absolute <proj>/foo from the command
    # are the same rule: the written line keeps its place and spelling
    # is what the command wrote.
    let (home, projDir) = newFixture("spelling")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile,
      "allow ./\nallow ./foo\ndeny " & varDir & "\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      check appendRule(repoFile, projDir / "foo", akDeny)
    finally:
      setCurrentDir(oldCwd)
    check readFile(repoFile) ==
      "allow ./\ndeny " & relCur & "foo\ndeny " & varDir & "\n"

  test "appendRule collapses stacked duplicates for one target":
    # Files edited by the old strip-and-append behavior can carry two
    # rules for one target; a flip replaces the first and drops the
    # rest instead of keeping the stale one around.
    let (home, projDir) = newFixture("dedup")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile,
      "deny " & opt & "\nallow ./\nallow " & opt & "\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      check appendRule(repoFile, opt, akReadOnly)
    finally:
      setCurrentDir(oldCwd)
    check readFile(repoFile) ==
      "readonly " & opt & "\nallow ./\n"

  test "appendRule flips host rules in place too":
    let (home, projDir) = newFixture("hostflip")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile,
      "allow github.com:443\nallow ./\ndeny evil.com\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      check appendRule(repoFile, "github.com:443", akDeny)
    finally:
      setCurrentDir(oldCwd)
    check readFile(repoFile) ==
      "deny github.com:443\nallow ./\ndeny evil.com\n"

  test "editPolicy runs $VISUAL on the file and reloads":
    # `cp SRC` as $VISUAL makes the editor append the policy path as
    # its second argument, so the "editor" rewrites the file in one
    # shot: exactly what a real editor leaving the file changed must
    # achieve for the reload to matter.
    let (home, projDir) = newFixture("edit")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      putEnv("VISUAL", "")
      removeDir(home.parentDir)
    let edited = home / "edited-policy"
    writeFile(edited, "deny " & opt & "\nallow ./\n")
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "allow " & opt & "\nallow ./\n")
    when defined(windows):
      putEnv("VISUAL", "copy /y " & quoteShell(edited))
    else:
      putEnv("VISUAL", "cp " & quoteShell(edited))
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      let msg = editPolicy(repoFile)
      check msg == "sandbox updated: edited " & repoFile
      # The file carries the editor's version...
      check readFile(repoFile) == "deny " & opt & "\nallow ./\n"
      # ...and the reload made it the live policy.
      check renderSandbox(current).contains(
        "deny      " & opt)
    finally:
      setCurrentDir(oldCwd)

  when defined(posix):
    test "editPolicy reports a failing editor":
      let (home, projDir) = newFixture("editfail")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        putEnv("VISUAL", "")
        removeDir(home.parentDir)
      let repoFile = repoPolicyPath(projDir)
      writeFile(repoFile, "allow ./\n")
      putEnv("VISUAL", "false")
      let oldCwd = getCurrentDir()
      setCurrentDir(projDir)
      try:
        check editPolicy(repoFile) == "error: editor exited with status 1"
      finally:
        setCurrentDir(oldCwd)

  test "handleCommandResult drives the :sandbox verbs on the file":
    # The REPL glue the UI runs, headless: the rule verbs and edit must
    # land the same file effects as the direct proc tests above.
    let (home, projDir) = newFixture("dispatch")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      putEnv("VISUAL", "")
      removeDir(home.parentDir)
    let edited = home / "edited-policy"
    writeFile(edited, "deny " & opt & "\nallow ./\n")
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "deny " & opt & "\nallow " & varDir & "\n")
    when defined(windows):
      putEnv("VISUAL", "copy /y " & quoteShell(edited))
    else:
      putEnv("VISUAL", "cp " & quoteShell(edited))
    var messages = %* []
    var session = Session()
    var prof = Profile()
    var editor: minline.LineEditor
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      block askVerb:
        let r = handleCommandResult(":sb ask " & opt, messages, session,
                                    prof, editor)
        check r.ok
        # The item IS the receipt: icon and the diff. The existing
        # deny for the same target flips in place to ask.
        check r.body == "▤ -deny " & opt &
          "\r\n  +ask " & opt & "\r\n"
        check readFile(repoFile) ==
          "ask " & opt & "\n" &
          "allow " & varDir & "\n"
      block editVerb:
        let r = handleCommandResult(":sandbox edit", messages, session,
                                    prof, editor)
        check r.ok
        # The editor rewrote ask opt -> deny opt and allow varDir ->
        # allow ./; nothing is common to before and after, so the diff
        # is the whole receipt.
        check r.body.contains("-ask " & opt)
        check r.body.contains("-allow " & varDir)
        check r.body.contains("+deny " & opt)
        check r.body.contains("+allow ./")
        check readFile(repoFile) == "deny " & opt & "\nallow ./\n"
    finally:
      setCurrentDir(oldCwd)

  test "a :sandbox allow receipt is the diff":
    # The rule verbs' receipt is icon+diff; replacing ask opt adds one
    # + row, riding the icon line.
    let (home, projDir) = newFixture("allowreceipt")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "ask " & opt & "\n")
    var messages = %* []
    var session = Session()
    var prof = Profile()
    var editor: minline.LineEditor
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      let r = handleCommandResult(":sandbox allow ./work", messages,
                                  session, prof, editor)
      check r.ok
      check r.body == "▤ +allow " & relCur & "work\r\n"
      check readFile(repoFile) ==
        "ask " & opt & "\nallow " & relCur & "work\n"
    finally:
      setCurrentDir(oldCwd)

  test ":sandbox status lines omit unconfined and built-in default tails":
    proc stripAnsi(s: string): string =
      var i = 0
      while i < s.len:
        if s[i] == '\x1b' and i + 1 < s.len and s[i + 1] == '[':
          i += 2
          while i < s.len and s[i] notin {'@'..'~'}: inc i
          if i < s.len: inc i
        else:
          result.add s[i]
          inc i
    let (home, projDir) = newFixture("statuslines")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    var messages = %* []
    var session = Session()
    var prof = Profile()
    var editor: minline.LineEditor
    let oldCwd = getCurrentDir()
    let prevEnabled = sandboxEnabled
    let prevActive = sandbox.active
    let dirt = pollutingAncestorSlot()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      setCurrentDir(projDir)
      try:
        # No policy file on disk -> built-in default: bare `▤ on`
        let rOnDef = handleCommandResult(":sandbox on", messages,
                                         session, prof, editor)
        check rOnDef.ok
        check stripAnsi(rOnDef.body).strip == "▤ on"
        let rShowDef = handleCommandResult(":sandbox", messages,
                                           session, prof, editor)
        check rShowDef.ok
        check stripAnsi(rShowDef.body).splitLines[0] == "▤ on"
        check "built-in default" notin rShowDef.body

        # Off -> bare `▤ off` for both `:sandbox off` and `:sandbox`
        let rOff = handleCommandResult(":sandbox off", messages,
                                       session, prof, editor)
        check rOff.ok
        check stripAnsi(rOff.body).strip == "▤ off"
        check "unconfined" notin rOff.body
        let rShowOff = handleCommandResult(":sandbox", messages,
                                           session, prof, editor)
        check rShowOff.ok
        check stripAnsi(rShowOff.body).strip == "▤ off"
        check "unconfined" notin rShowOff.body

        # With a policy file on disk -> `▤ on  <path>`
        let repoFile = repoPolicyPath(projDir)
        writeFile(repoFile, "ask /\nallow ./\n")
        let rOnFile = handleCommandResult(":sandbox on", messages,
                                          session, prof, editor)
        check rOnFile.ok
        check stripAnsi(rOnFile.body).strip.startsWith("▤ on  ")
        check ".3code" in stripAnsi(rOnFile.body)
        let rShowFile = handleCommandResult(":sandbox", messages,
                                            session, prof, editor)
        check rShowFile.ok
        check stripAnsi(rShowFile.body).splitLines[0].startsWith("▤ on  ")

        # `:f` writes an allow rule for the parent directory; `:ra`/`:rf`/`:rd` are gone
        let rFolder = handleCommandResult(":f ./work/foo.txt", messages,
                                          session, prof, editor)
        check rFolder.ok
        check rFolder.body == "▤ +allow work\r\n"
        check "allow work\n" in readFile(repoFile)
        for dead in [":ra", ":rf", ":rd"]:
          let rd = handleCommandResult(dead, messages, session, prof, editor)
          check not rd.ok
      finally:
        sandboxEnabled = prevEnabled
        if not prevActive: sandbox.disarm()
        setCurrentDir(oldCwd)

  test "renderSandbox contracts project and home paths":
    let (home, projDir) = newFixture("contract")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    writeFile(repoPolicyPath(projDir),
      "deny /\nallow\ndeny ./.git\nreadonly " & getHomeDir() / "x" & "\n" &
      "allow " & varDir & "\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      let s = renderSandbox(loadPolicy(projDir))
      check s.contains(relCur & ".git")
      check not s.contains(projDir)
      check s.contains("~" & relSep & "x")
      check s.contains(varDir)
      # The project-dir rule renders with an explicit target: a bare
      # access word is the project dir one level (the same as `.`), and
      # the dump says so instead of looking as if the directory the
      # session started in fell out of the policy (Windows report,
      # issue 21). The trailing separator is the subtree form, so a
      # `allow ./` line renders with it and a bare/`.` one without. The
      # universal root renders as `/` on POSIX and `*:\` on Windows.
      check ("allow     .\n") in s
      check ("deny      " & allRoot & "\n") in s
      when defined(windows):
        check "deny      \\\n" notin s
        check "deny      /\n" notin s
    finally:
      setCurrentDir(oldCwd)

  test "mid-session arm and disarm flip the live gates":
    # `:sandbox on` / `:sandbox off` mid-session call sandbox.arm /
    # sandbox.disarm: the same steps launch uses, so the in-process
    # checks and ask coverage follow the setting without a restart, and
    # a re-arm reads the policy file fresh from disk.
    let (home, projDir) = newFixture("arm_disarm")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    writeFile(repoPolicyPath(projDir), "allow ./\n")
    let wasActive = sandbox.active
    let saved = sandbox.current
    let savedHidden = sandbox.hiddenRules
    let wasEnabled = sandboxEnabled
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    sandboxEnabled = true
    try:
      sandbox.arm(projDir)
      check sandbox.active
      let (okIn, _) = checkRawPath(projDir / "file.txt", needsWrite = true)
      check okIn
      let (okOut, reason) = checkRawPath(opt / "locked.txt", needsWrite = true)
      check not okOut
      check "denied by the policy" in reason
      # Ask coverage only ever exists while armed.
      check not sandbox.askCoveredPath(opt / "locked.txt")

      sandbox.disarm()
      check not sandbox.active
      check sandbox.current.len == 0
      let (okLifted, _) = checkRawPath(opt / "locked.txt", needsWrite = true)
      check okLifted
      check not sandbox.askCoveredPath(opt / "locked.txt")

      # A rule written while disarmed must be live after the re-arm:
      # loadPolicy re-reads the file instead of trusting stale state.
      sleep(1100)
      writeFile(repoPolicyPath(projDir),
        "allow ./\nallow " & opt & "\n")
      sandbox.arm(projDir)
      check sandbox.active
      let (okGranted, _) = checkRawPath(opt / "locked.txt", needsWrite = true)
      check okGranted
      let (okStillIn, _) = checkRawPath(projDir / "file.txt", needsWrite = true)
      check okStillIn
    finally:
      sandbox.active = wasActive
      sandbox.current = saved
      sandbox.hiddenRules = savedHidden
      sandboxEnabled = wasEnabled
      setCurrentDir(oldCwd)

  test "checkRawPath messages show the contracted path":
    let (home, projDir) = newFixture("msg")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let target = (projDir / "locked").normalizedPath
    writeFile(repoPolicyPath(projDir), "allow ./\ndeny " & target & "\n")
    let wasActive = sandbox.active
    let saved = sandbox.current
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    sandbox.active = true
    try:
      sandbox.current = sandbox.loadPolicy(projDir)
      let (ok, reason) = checkRawPath(target, needsWrite = true)
      check not ok
      check (relCur & "locked") in reason
      check (projDir / "locked") notin reason
    finally:
      sandbox.active = wasActive
      sandbox.current = saved
      setCurrentDir(oldCwd)

  test "policy file paths are always read-only, hidden from the dump":
    # loadPolicy appends hiddenRules last; seeded with the two policy
    # paths as read-only guards, they survive any rule in the file and
    # never show in renderSandbox.
    let (home, projDir) = newFixture("guard")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    sandbox.hiddenRules = sandbox.guardRules(projDir)
    defer: sandbox.hiddenRules = @[]
    let userFile = (home / "3code" / "sandbox").normalizedPath
    createDir(userFile.parentDir)
    writeFile(userFile, "allow /\n")
    let repoFile = repoPolicyPath(projDir)
    # No repo file: the user file is active; both paths stay read-only.
    var p = loadPolicy(projDir)
    check p.checkPath(repoFile) == akReadOnly
    check p.checkPath(userFile) == akReadOnly
    # A repo file that explicitly allows the policy paths loses to the
    # appended guards (it alone is active, and it cannot free itself).
    writeFile(repoFile, "allow /\nallow ./.sandbox\nallow " & userFile & "\n")
    p = loadPolicy(projDir)
    check p.checkPath(repoFile) == akReadOnly
    check p.checkPath(userFile) == akReadOnly
    # A cwd == the XDG config dir collapses the two paths into one rule.
    let confDir = home / "3code"
    sandbox.hiddenRules = sandbox.guardRules(confDir)
    writeFile(confDir / ".sandbox", "allow /\n")
    p = loadPolicy(confDir)
    check p.checkPath(confDir / ".sandbox") == akReadOnly
    # The guards are enforced but never rendered.
    check ".sandbox" notin renderSandbox(p)
    check userFile notin renderSandbox(p)

  test "every loadable policy slot is guarded before it exists":
    # activePolicyPath cascades ancestors nearest-first and prefers the
    # store slot over the legacy file, so any ancestor's slot — not just
    # the active file's — is a loadable policy path. Creating one was a
    # policy hijack: the write landed under the project's `allow ./`,
    # then the next reload parsed the attacker's file (a garbage payload
    # even bricked the session to deny-all). Every slot rides as a
    # read-only guard whether or not it holds a file yet.
    let (home, projDir) = newFixture("guardslots")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let nested = projDir / "a" / "b"
    createDir(nested / ".3code")
    sandbox.hiddenRules = sandbox.guardRules(nested)
    defer: sandbox.hiddenRules = @[]
    let userFile = (home / "3code" / "sandbox").normalizedPath
    # The active file sits in the project itself; every ancestor slot
    # above it stays a guard even though none exists on disk yet.
    writeFile(repoPolicyPath(nested), "allow /\n")
    var p = loadPolicy(nested)
    check p.checkPath(userFile) == akReadOnly
    for d in dirsettings.ancestorsNearestFirst(nested):
      check p.checkPath(storePolicyPath(d)) == akReadOnly
      check p.checkPath(d / ".sandbox") == akReadOnly
      if d == nested or d == projDir:
        # Fixture-owned dirs only: the project's own slot holds the
        # active test file after this write, and machine-owned
        # ancestors like /tmp may carry unrelated leftovers.
        check not fileExists(d / ".sandbox")
      if d == projDir:
        check not fileExists(storePolicyPath(d))
    # An ancestor allow cannot free its own slot either: the appended
    # guard wins last, in-process and in the box child's resolved set.
    let ancestor = projDir
    writeFile(repoPolicyPath(nested),
      "allow /\nallow " & storePolicyPath(ancestor) &
      "\nallow " & ancestor / ".sandbox" & "\n")
    p = loadPolicy(nested)
    check p.checkPath(storePolicyPath(ancestor)) == akReadOnly
    check p.checkPath(ancestor / ".sandbox") == akReadOnly
    let r = p.resolve()
    check (storePolicyPath(ancestor).normalizedPath) in r.readonly
    check ((ancestor / ".sandbox").normalizedPath) in r.readonly

  test "writing a policy slot says only the user can change sandbox rules":
    # The guard keeps denying, but the denial names what the file is:
    # a policy slot no rule and no ask grant can open, only the user
    # (:sandbox edit). Every spelling asks that way: the legacy
    # `.sandbox`, the store `.3code/sandbox`, and the user `3code/sandbox`
    # under the config root. A plain `readonly` rule keeps the generic
    # read-only text, and reads of the policy stay allowed (the denial
    # hint points the model at the file).
    let (home, projDir) = newFixture("policyslot_msg")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let userFile = (home / "3code" / "sandbox").normalizedPath
    createDir(userFile.parentDir)
    writeFile(userFile, "allow /\n")
    writeFile(repoPolicyPath(projDir),
      "allow ./\nreadonly " & (projDir / "ro.txt").normalizedPath & "\n")
    let wasActive = sandbox.active
    let saved = sandbox.current
    let savedHidden = sandbox.hiddenRules
    let wasEnabled = sandboxEnabled
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    sandboxEnabled = true
    try:
      sandbox.arm(projDir)
      for slot in [projDir / ".sandbox", repoPolicyPath(projDir), userFile]:
        let (ok, reason) = checkRawPath(slot, needsWrite = true)
        check not ok
        check "can only be changed by the user" in reason
        check ":sandbox edit" in reason
        check "is read-only" notin reason
      check checkRawPath(repoPolicyPath(projDir),
        needsWrite = false).allowed
      let (okRo, reasonRo) = checkRawPath(projDir / "ro.txt", needsWrite = true)
      check not okRo
      check "is read-only" in reasonRo
      check "user" notin reasonRo
    finally:
      sandbox.active = wasActive
      sandbox.current = saved
      sandbox.hiddenRules = savedHidden
      sandboxEnabled = wasEnabled
      setCurrentDir(oldCwd)

  test "the user config and the store configs are read-only guards":
    # The files whose sandbox switches are authoritative are guarded:
    # the model can neither flip them mid-session nor edit them so the
    # NEXT launch changes the fence. A repo policy that explicitly
    # allows the config root loses to the appended guards, exactly
    # like the policy files themselves.
    let (home, projDir) = newFixture("guardsettings")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let userCfg = userConfigRoot() / "config"
    createDir(userCfg.parentDir)
    writeFile(userCfg, "[settings]\nsandbox = \"off\"\n")
    sandbox.hiddenRules = sandbox.guardRules(projDir)
    defer: sandbox.hiddenRules = @[]
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "allow /\nallow " & userCfg & "\n")
    var p = loadPolicy(projDir)
    check p.checkPath(userCfg) == akReadOnly
    # The project store config decides the sandbox switch now, so it
    # rides the guards too: its goals and sticky currents stay writable
    # through the store, but the switch itself is out of reach.
    let projStoreCfg = projDir / ".3code" / "config"
    createDir(projStoreCfg.parentDir)
    writeFile(projStoreCfg, "[settings]\nsandbox = \"on\"\n")
    check p.checkPath(projStoreCfg) == akReadOnly

  test "user-mode store configs in the cascade are guarded too":
    let (home, projDir) = newFixture("guarduserstore")
    let sub = projDir / "sub"
    createDir(sub)
    dirsettings.dirConfigLocation = "user"
    defer:
      dirsettings.dirConfigLocation = "project"
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let storeCfg = dirsettings.storeFileFor(projDir,
      dirsettings.StoreConfigFile)
    createDir(storeCfg.parentDir)
    writeFile(storeCfg, "[settings]\nsandbox = \"off\"\n")
    sandbox.hiddenRules = sandbox.guardRules(sub)
    defer: sandbox.hiddenRules = @[]
    let repoFile = repoPolicyPath(sub)
    createDir(repoFile.parentDir)
    writeFile(repoFile, "allow /\nallow " & (home / "3code") & "\n")
    var p = loadPolicy(sub)
    # The whole session cascade is covered: the sub store (absent, but
    # the write target) and the ancestor's.
    check p.checkPath(storeCfg) == akReadOnly
    check p.checkPath(dirsettings.storeFileFor(sub,
      dirsettings.StoreConfigFile)) == akReadOnly

  test "out-of-tree .3code store gets full sandbox access except policy/config":
    let (home, projDir) = newFixture("userstoreallow")
    dirsettings.dirConfigLocation = "user"
    defer:
      dirsettings.dirConfigLocation = "project"
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    sandbox.hiddenRules = sandbox.guardRules(projDir)
    defer: sandbox.hiddenRules = @[]
    let p = parsePolicy(defaultPolicyText(), projDir) & sandbox.hiddenRules
    let c = canonicalRules(p)
    let storeDir = resolveRawPath(dirsettings.storeDirFor(projDir))
    check c.checkPath(storeDir / "cyber") == akWritable
    check c.checkPath(storeDir / "notes.txt") == akWritable
    check c.checkPath(storeDir / "sandbox") == akReadOnly
    check c.checkPath(storeDir / "config") == akReadOnly
    check policySlotShaped(storeDir / "sandbox")

  test "box policy resolution keeps the policy file read-only":
    # The bash subprocess re-loads the policy itself; the hidden guards
    # must land in the backend's read-only set there too.
    let (home, projDir) = newFixture("guardbox")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    sandbox.hiddenRules = sandbox.guardRules(projDir)
    defer: sandbox.hiddenRules = @[]
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "allow /\n")
    let pol = parsePolicy(readFile(repoFile), projDir) & sandbox.hiddenRules
    let r = pol.resolve()
    check (repoFile.normalizedPath) in r.readonly

  test "private transcript dir is denied under any policy, hidden from the dump":
    # The private sessions directory rides as a hidden deny guard: an
    # ordinary (non-private) session able to read it would hand private
    # conversations to exactly the providers private mode fences them
    # from, so no policy file may open it - not `allow /`, not a targeted
    # allow, not the ask flow.
    let (home, projDir) = newFixture("guardpriv")
    let dataHome = home / "data"
    createDir(dataHome)
    putEnv("XDG_DATA_HOME", dataHome)
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      putEnv("XDG_DATA_HOME", "")
      removeDir(home.parentDir)
    sandbox.hiddenRules = sandbox.guardRules(projDir)
    defer: sandbox.hiddenRules = @[]
    let priv = privateSessionDir().normalizedPath
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "allow /\n")
    var p = loadPolicy(projDir)
    check p.checkPath(priv) == akDeny
    check p.checkPath(priv / "20260101T000000.3log") == akDeny
    check "sessions-private" notin renderSandbox(p)
    # A targeted allow in the file loses to the appended guard.
    writeFile(repoFile, "allow /\nallow " & priv & "\n")
    p = loadPolicy(projDir)
    check p.checkPath(priv) == akDeny
    # And the box child sees the compensating deny next to the allow.
    let r = p.resolve()
    check priv in r.denied

  test "sandboxEnabled default is on (types.nim contract)":
    # The gate lives in types.nim; assert the default so a future change
    # to the declaration is caught here, not in production.
    check sandboxEnabled == true

suite "policy reload (reloadIfChanged)":
  test "mtime change reloads the policy":
    # Drive a real repo policy file: load, tighten it on disk, expect the
    # next reloadIfChanged to pick up the new rule.
    let (home, projDir) = newFixture("reload")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    let target = (projDir / "locked").normalizedPath
    writeFile(repoFile, "allow ./\n")
    let wasActive = sandbox.active
    let saved = sandbox.current
    sandbox.active = true
    try:
      sandbox.current = sandbox.loadPolicy(projDir)
      check sandbox.current.checkPath(target) == akWritable
      check not sandbox.reloadIfChanged(projDir)
      # mtime granularity: ensure the rewrite lands on a later tick.
      sleep(1100)
      writeFile(repoFile, "allow ./\ndeny " & target & "\n")
      check sandbox.reloadIfChanged(projDir)
      check sandbox.current.checkPath(target) == akDeny
    finally:
      sandbox.active = wasActive
      sandbox.current = saved

  test "removeRule materializes local .3code/sandbox from ancestor policy only on match":
    let (home, projDir) = newFixture("rmcascade")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let parentPol = projDir / ".3code" / "sandbox"
    let parentText = "ask /\nallow ./\nreadonly " & opt & "\n"
    writeFile(parentPol, parentText)
    let sub = projDir / "sub"
    createDir(sub)
    let oldCwd = getCurrentDir()
    setCurrentDir(sub)
    try:
      let subPol = repoPolicyPath(sub)
      check not fileExists(subPol)
      # Non-matching target must not create a local policy file.
      check not removeRule(subPol, varDir)
      check not fileExists(subPol)
      # Matching target materializes cwd's policy without that rule,
      # leaving the ancestor policy untouched.
      check removeRule(subPol, opt)
      check fileExists(subPol)
      let subText = readFile(subPol)
      check opt notin subText
      check "allow ./" in subText
      check readFile(parentPol) == parentText
    finally:
      setCurrentDir(oldCwd)

  when defined(posix):
    test "removeRule materializes local policy when sandboxFile reaches cwd through a symlink":
      # macOS getTempDir is /var/folders/..., a symlink into /private, so
      # repoPolicyPath(sub) carries the symlinked prefix while getCurrentDir()
      # returns the canonical /private/... path.
      let (home, projDir) = newFixture("rmcascadelink")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        removeDir(home.parentDir)
      let parentPol = projDir / ".3code" / "sandbox"
      let parentText = "ask /\nallow ./\nreadonly " & opt & "\n"
      writeFile(parentPol, parentText)
      let sub = projDir / "sub"
      createDir(sub)
      let projLink = projDir.parentDir / "projlink"
      createSymlink(projDir, projLink)
      let subViaLink = projLink / "sub"
      let oldCwd = getCurrentDir()
      setCurrentDir(subViaLink)
      try:
        let subPol = repoPolicyPath(subViaLink)
        check not fileExists(subPol)
        check removeRule(subPol, opt)
        check fileExists(subPol)
        check opt notin readFile(subPol)
        check readFile(parentPol) == parentText
      finally:
        setCurrentDir(oldCwd)

  test "reloadIfChanged detects when activePolicyPath switches to a new local policy":
    let (home, projDir) = newFixture("reloadswitch")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    writeFile(projDir / ".3code" / "sandbox", "allow ./\n")
    let sub = projDir / "sub"
    createDir(sub)
    let target = (sub / "locked").normalizedPath
    let wasActive = sandbox.active
    let saved = sandbox.current
    sandbox.active = true
    try:
      sandbox.current = sandbox.loadPolicy(sub)
      check sandbox.current.checkPath(target) == akWritable
      # Creating sub/.3code/sandbox even within the same mtime tick must
      # still trigger a reload because the active policy path changed.
      createDir(sub / ".3code")
      writeFile(sub / ".3code" / "sandbox",
        "allow ./\ndeny " & target & "\n")
      check sandbox.reloadIfChanged(sub)
      check sandbox.current.checkPath(target) == akDeny
    finally:
      sandbox.active = wasActive
      sandbox.current = saved

  test ":sandbox show reloads an externally created local policy":
    let (home, projDir) = newFixture("showreload")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    writeFile(projDir / ".3code" / "sandbox", "allow ./\n")
    let sub = projDir / "sub"
    createDir(sub)
    let wasActive = sandbox.active
    let saved = sandbox.current
    let wasEnabled = sandboxEnabled
    let oldCwd = getCurrentDir()
    setCurrentDir(sub)
    sandboxEnabled = true
    sandbox.active = true
    try:
      sandbox.current = sandbox.loadPolicy(sub)
      var messages = %*[]
      var session = Session()
      var prof = Profile()
      var editor: minline.LineEditor
      createDir(sub / ".3code")
      writeFile(sub / ".3code" / "sandbox",
        "ask /\nallow ./\nreadonly " & opt & "\n")
      let r = handleCommandResult(":sandbox", messages, session, prof, editor)
      check r.ok
      check ("readonly  " & opt) in r.body
    finally:
      sandbox.active = wasActive
      sandbox.current = saved
      sandboxEnabled = wasEnabled
      setCurrentDir(oldCwd)

  test "wallPolicyText falls back to defaultPolicyText when no policy file exists":
    let dirt = pollutingAncestorSlot()
    if dirt.len > 0:
      echo "skip: machine ancestor slot " & dirt & " owns the cascade"
      skip()
    else:
      let (home, projDir) = newFixture("walldefault")
      defer:
        putEnv("XDG_CONFIG_HOME", "")
        removeDir(home.parentDir)
      check wallPolicyText(projDir).strip == defaultPolicyText().strip

  test "resolve surfaces narrowing denies (deny under an allow)":
    let s = parsePolicy("allow " & opt & "\ndeny " & opt / "locked" & "\n", proj)
    let r = canonicalRules(s).resolve()
    check r.writable == @[opt]
    check r.denied == @[opt / "locked"]
    # A deny for a path under no surviving allow is not carried...
    # unless it narrows a backend baseline root (macOS baselineRead
    # includes /opt, so there it must be carried through).
    let s2 = canonicalRules(parsePolicy("deny /\ndeny " & opt & "\n", proj))
    when defined(macosx):
      check s2.resolve().denied == @[opt]
    else:
      check s2.resolve().denied.len == 0

suite "dynamic directory tokens ($var)":
  # The tokens themselves are parsed per OS in sandwall (tested there);
  # these cover the 3code-facing surface: policy targets that use them,
  # the fail-closed skip when one cannot resolve, and the rule-edit
  # paths (`appendRule` keeps the token, dedup matches the resolved
  # path, unknown tokens are refused with an error).

  test "policy targets resolve per OS and enforce":
    let (home, projDir) = newFixture("dynvar")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let pol = canonicalRules(parsePolicy(
      "ask /\nallow $usertmp/\nallow $tmp/\nallow $cache/pip/\n" &
      "readonly $bin/\nallow $config/app/\nallow $data/\nallow $state/\n",
      projDir))
    let tmp = resolveRawPath(getTempDir())
    check pol.checkPath(tmp / "scratch" / "deep.txt") == akWritable
    # `$tmp/` resolves per OS (`getTempDir()`: /tmp on Linux, the
    # inherited /var/folders/... on macOS, %TEMP% on Windows), so assert
    # the rule through the token instead of the Linux spelling
    let (okTmp, tmpDir) = expandDynamicPath("$tmp", projDir)
    check okTmp
    check pol.checkPath(resolveRawPath(tmpDir) / "x") == akWritable
    let (okCache, cacheDir) = expandDynamicPath("$cache/pip", projDir)
    check okCache
    check pol.checkPath(resolveRawPath(cacheDir) / "http" / "x") == akWritable
    let (okBin, binDir) = expandDynamicPath("$bin", projDir)
    check okBin
    check pol.checkPath(resolveRawPath(binDir) / "tool") == akReadOnly
    for t in ["$config/app", "$data", "$state"]:
      let (ok, d) = expandDynamicPath(t, projDir)
      check ok
      check pol.checkPath(resolveRawPath(d) / "file") == akWritable

  test "$repo resolves to the git root from a subdirectory":
    let (home, projDir) = newFixture("dynrepo")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    createDir(projDir / ".git")
    let sub = projDir / "a" / "b"
    createDir(sub)
    let pol = canonicalRules(parsePolicy(
      "ask /\nallow $repo/\nreadonly $repo/docs/\n", sub))
    let root = resolveRawPath(projDir)
    check pol.checkPath(root / "file.txt") == akWritable
    check pol.checkPath(root / "docs" / "page.md") == akReadOnly
    # the subdirectory itself is inside the granted root
    check pol.checkPath(resolveRawPath(sub) / "x") == akWritable

  test "$repo outside a git repository is skipped, never widened":
    let (home, projDir) = newFixture("dynnogit")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let (okRepo, _) = expandDynamicPath("$repo", projDir)
    if okRepo:
      # A machine ancestor has a .git: the fixture cannot control that.
      skip()
    else:
      let pol = canonicalRules(parsePolicy(
        "ask /\nallow $repo\nallow ./\n", projDir))
      check pol.len == 2
      check pol.checkPath("/") == akAsk
      # canonical paths: macOS TMPDIR lives under /var, /private/var to the
      # kernel, and `canonicalRules` resolves every rule root
      check pol.checkPath(resolveRawPath(projDir) / "x.txt") == akWritable
      check pol.checkPath(resolveRawPath("/etc/hosts")) == akAsk

  test "unknown and malformed tokens are skipped by the parser":
    let (home, projDir) = newFixture("dynbogus")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let pol = canonicalRules(parsePolicy(
      "ask /\nallow $bogus\nallow $\nallow $TMP\nallow $tmpdir\n" &
      "allow $cache2\nallow $tmp/\n", projDir))
    # only `ask /` and the one valid token survive
    check pol.len == 2
    check pol.checkPath(resolveRawPath("/etc/hosts")) == akAsk
    # the surviving token rule is a subtree grant: assert its root and a
    # child under it, not a path recomputed from getTempDir() - on macOS
    # $usertmp (and $tmp) live in /var/folders/..., which the kernel sees
    # as /private/var/folders/..., so a recomputed spelling need not match
    # the root the rule actually stored
    check pol.checkPath(pol[1].path / "x") == akWritable

  test "appendRule keeps the token, dedup matches the resolved path":
    let (home, projDir) = newFixture("dynwrite")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "ask /\nallow ./\n")
    let (_, cacheDir) = expandDynamicPath("$cache/foo", projDir)
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      check appendRule(repoFile, "$cache/foo", akWritable)
      check readFile(repoFile) == "ask /\nallow ./\nallow $cache/foo\n"
      # the literal spelling names the same rule and flips it in place
      check appendRule(repoFile, cacheDir, akDeny)
      check readFile(repoFile) ==
        "ask /\nallow ./\ndeny " & contractPolicyPath(cacheDir) & "\n"
      # clearing by token drops that same line
      check removeRule(repoFile, "$cache/foo")
      check readFile(repoFile) == "ask /\nallow ./\n"
      # two different unresolved tokens never strip each other
      check appendRule(repoFile, "$unknown1", akWritable)
      check appendRule(repoFile, "$unknown2", akWritable)
      check readFile(repoFile) ==
        "ask /\nallow ./\nallow $unknown1\nallow $unknown2\n"
      # `:f` / `:allow-dir` widens a token target to its parent dir
      let (_, pipFile) = expandDynamicPath("$cache/pip/thing.txt", projDir)
      check expandScopeTarget("$cache/pip/thing.txt") ==
        contractPolicyPath(parentDir(pipFile))
    finally:
      setCurrentDir(oldCwd)

  test ":sandbox refuses an unknown token with an error":
    let (home, projDir) = newFixture("dyncmd")
    defer:
      putEnv("XDG_CONFIG_HOME", "")
      removeDir(home.parentDir)
    let repoFile = repoPolicyPath(projDir)
    writeFile(repoFile, "ask /\nallow ./\n")
    let oldCwd = getCurrentDir()
    setCurrentDir(projDir)
    try:
      let bad = applySandboxCmd(parseSandboxCmd(":sandbox allow $bogus"))
      check not bad.ok
      check "unknown dynamic directory: $bogus" in bad.error
      check "$cache" in bad.error
      check readFile(repoFile) == "ask /\nallow ./\n"
      let good = applySandboxCmd(parseSandboxCmd(":sandbox allow $cache/pip"))
      check good.ok
      check readFile(repoFile) ==
        "ask /\nallow ./\nallow $cache/pip\n"
      let cleared = applySandboxCmd(parseSandboxCmd(":sandbox clear $cache/pip"))
      check cleared.ok
      check readFile(repoFile) == "ask /\nallow ./\n"
    finally:
      setCurrentDir(oldCwd)

  test "dynamicTargetError names the usable tokens":
    check dynamicTargetError("$nope") ==
      "unknown dynamic directory: $nope (known: $tmp, $usertmp, $config, " &
      "$data, $cache, $state, $bin, $repo)"
    check dynamicTargetError("$cache/pip") == ""
    check dynamicTargetError("./x") == ""
    check dynamicTargetError("api.example.org") == ""
