## Tab completion and the `:provider` discoverability surfaces.
##
## `@` at the start of a word turns the rest of the word into a path
## fragment completed against the cwd (like a shell). Subdirectories get
## a trailing `/`, results are alphabetical, and the existing `:`-command
## and model/provider completions are unaffected. The `:provider` tests
## cover the key-reentry discoverability work: the verb vocabulary in
## the second completion slot and the hint line on the bare listing.
import std/[json, os, strutils, unittest]
import threecode/[config, minline, sandbox, types, ui]

## A temp cwd populated with a known tree, restored on scope exit. Each test
## builds its own so the cwd change is live while the test body runs (the
## `suite`/`test` templates defer execution past any setup at registration
## time, so the fixture must be constructed inside the test).
template withTempCwd(body: untyped) =
  block:
    let prev = try: getCurrentDir() except OSError: "/"
    let root = getTempDir() / ("compl_test_" & $getCurrentProcessId())
    if dirExists(root): removeDir(root)
    createDir(root)
    defer:
      try: setCurrentDir(prev) except OSError: discard
      removeDir(root)
    setCurrentDir(root)
    createDir(root / "alpha")
    createDir(root / "beta")
    writeFile(root / "alpha" / "foo.txt", "")
    writeFile(root / "alpha" / "fresh.md", "")
    writeFile(root / "beta" / "one.nim", "")
    writeFile(root / "apple.nim", "")
    body

suite "completionFor: :model provider.model completion":
  var savedProviders: seq[ProviderRec]
  var savedCurrent: string

  setup:
    savedProviders = activeProviders
    savedCurrent = activeCurrent
    activeProviders = @[
      ProviderRec(name: "zai", models: @["glm-5.2", "glm-5.3"]),
      ProviderRec(name: "baseten", models: @["zai-org/GLM-5.2"])]
    activeCurrent = "zai.glm-5.2"

  teardown:
    activeProviders = savedProviders
    activeCurrent = savedCurrent

  test "provider prefix completes to provider.model entries":
    let c = completionFor(":model baseten.")
    check c == @["baseten.glm-5.2"]

  test "current provider's bare models are unaffected":
    let c = completionFor(":model ")
    check "glm-5.2" in c
    check "glm-5.3" in c
    check "baseten.glm-5.2" notin c

  test "dotted model fragment stays a current-provider completion":
    # `glm-5.` is not a provider prefix, so it completes the short
    # names that start with it (the callback list is prefix-filtered
    # by minline, so this returns the provider's models as-is)
    let c = completionFor(":model glm-5.")
    check "glm-5.2" in c
    check "glm-5.3" in c

suite "completionFor: @ path completion":
  test "bare @ lists cwd entries, dirs suffixed with slash":
    withTempCwd:
      let c = completionFor("@")
      check "@alpha/" in c
      check "@beta/" in c
      check "@apple.nim" in c

  test "@ prefix narrows to matching names":
    withTempCwd:
      let c = completionFor("@a")
      check "@alpha/" in c
      check "@apple.nim" in c
      check c.len > 0
      for m in c:
        check m.startsWith("@a")
      check "@beta/" notin c

  test "@<dir>/ descends into the subdirectory":
    withTempCwd:
      let c = completionFor("@alpha/")
      check "@alpha/foo.txt" in c
      check "@alpha/fresh.md" in c
      check c.len > 0
      for m in c:
        check m.startsWith("@alpha/")

  test "@<dir>/<prefix> narrows inside the directory":
    withTempCwd:
      let c = completionFor("@alpha/f")
      check "@alpha/foo.txt" in c
      check "@alpha/fresh.md" in c

  test "results are sorted alphabetically":
    withTempCwd:
      let c = completionFor("@alpha/")
      check c == @["@alpha/foo.txt", "@alpha/fresh.md"]

  test "no matches returns empty":
    withTempCwd:
      check completionFor("@nope").len == 0

  test "completes the @-word when it is not the first word":
    withTempCwd:
      let c = completionFor("explain @a")
      check "@alpha/" in c
      check "@apple.nim" in c

  test "non-@ words and commands are unchanged":
    check ":help" in completionFor(":")

test "pathCompletions against a nonexistent dir returns empty":
  check pathCompletions("definitely-not-here/").len == 0

suite "provider verb discoverability":
  # A user whose key was revoked meets `:provider` before anything
  # else. Both surfaces must teach the verbs: the second completion
  # slot (typing) and the bare listing (exploring).
  var savedProviders: seq[ProviderRec]
  var savedCurrent: string

  setup:
    savedProviders = activeProviders
    savedCurrent = activeCurrent
    activeProviders = @[
      ProviderRec(name: "nvidia", url: "https://integrate.api.nvidia.com/v1",
                  key: "nvapi-x", models: @["openai/gpt-oss-20b"]),
      ProviderRec(name: "zai", url: "https://api.z.ai/v1", key: "k",
                  models: @["glm-5.2"])]
    activeCurrent = "nvidia.openai/gpt-oss-20b"

  teardown:
    activeProviders = savedProviders
    activeCurrent = savedCurrent

  test "second slot offers the verbs before provider names":
    let c = completionFor(":provider ")
    for v in ["add", "edit", "update", "new", "pull", "rm"]:
      check v in c
    check "nvidia" in c
    check "zai" in c
    check c.find("edit") < c.find("nvidia")

  test "a provider named like a verb is not duplicated":
    activeProviders = @[ProviderRec(name: "new", models: @["m"])
                        ] & activeProviders
    var news = 0
    for m in completionFor(":provider "):
      if m == "new": inc news
    check news == 1

  test "verb slot leaves the name slots intact":
    check completionFor(":provider edit ") == @["nvidia", "zai"]
    check completionFor(":provider rm ") == @["nvidia", "zai"]

  test "bare :provider listing names the verbs and the key fix":
    var messages = %* []
    var session = Session()
    var prof = Profile()
    var editor: minline.LineEditor
    let res = handleCommandResult(":provider", messages, session, prof,
                                  editor)
    check res.recognized and res.ok
    check "nvidia" in res.body
    check "verbs: add edit update new pull rm" in res.body
    check "edit <name> re-enters its key or renews a login" in res.body

suite "completionFor: dynamic directory tokens":
  test "$ prefix completes the eight tokens":
    for line in [":sandbox allow $", ":sb readonly $", ":sandbox deny $",
                 ":sandbox ask $", ":sandbox clear $", ":a $", ":allow $",
                 ":d $", ":deny $", ":f $", ":allow-dir $"]:
      let c = completionFor(line)
      check c == @["$tmp", "$usertmp", "$config", "$data", "$cache",
                   "$state", "$bin", "$repo"]
  test "a typed prefix narrows as minline does":
    # minline keeps only the matches that start with the typed prefix
    var narrowed: seq[string]
    for m in completionFor(":sandbox allow $ca"):
      if m.startsWith("$ca"): narrowed.add m
    check narrowed == @["$cache"]
  test "non-$ targets and other slots stay untouched":
    check completionFor(":sandbox allow /tmp") == newSeq[string]()
    check completionFor(":sandbox allow ./x") == newSeq[string]()
    check completionFor(":a /tmp") == newSeq[string]()

suite "completionFor: :snap command and snapshot names":
  test ":snap is in the command word completion":
    check ":snap" in completionFor(":")
    check ":snap" in completionFor(":sn")

  test ":snap <tab> lists existing snapshot directories, sorted":
    withTempCwd:
      check completionFor(":snap ") == newSeq[string]()
      createDir(".3code" & $DirSep & "snaps")
      createDir(".3code" & $DirSep & "snaps" & $DirSep & "zeta")
      createDir(".3code" & $DirSep & "snaps" & $DirSep & "alpha")
      # In-flight staging names (leading dot) never complete into a name.
      createDir(".3code" & $DirSep & "snaps" & $DirSep & ".staging-1-2-0")
      writeFile(".3code" & $DirSep & "snaps" & $DirSep & ".gitignore", "*\n")
      check completionFor(":snap ") == @["alpha", "zeta"]
      check completionFor(":snap al") == @["alpha", "zeta"]

suite "completionFor: file fallback for plain words":
  test "a single matching file in the cwd completes":
    withTempCwd:
      check completionFor("app") == @["apple.nim"]
      check completionFor("apple.") == @["apple.nim"]

  test "a matching directory in the cwd completes with a trailing slash":
    withTempCwd:
      check completionFor("alph") == @["alpha/"]

  test "alpha/foo completes inside a subdirectory":
    withTempCwd:
      check completionFor("alpha/foo") == @["alpha/foo.txt"]

  test "an absolute word completes against its own directory":
    withTempCwd:
      let root = getCurrentDir()
      check completionFor(root / "alpha" / "foo") ==
        @[root / "alpha" / "foo.txt"]

  test "a ~/-style word expands against the home directory":
    withTempCwd:
      let savedHome = getEnv("HOME")
      putEnv("HOME", getCurrentDir())
      defer:
        if savedHome.len == 0: delEnv("HOME") else: putEnv("HOME", savedHome)
      check completionFor("~/alpha/foo") == @["~/alpha/foo.txt"]

  test "a basename shorter than three characters returns empty":
    withTempCwd:
      check completionFor("ap") == newSeq[string]()
      check completionFor("alpha/fo") == newSeq[string]()

  test "a nonexistent directory returns empty":
    withTempCwd:
      check completionFor("nope/foo") == newSeq[string]()
      check completionFor("/definitely/not/here/foo") == newSeq[string]()

  test ":command, @path and $ completions stay unchanged":
    withTempCwd:
      check ":help" in completionFor(":he")
      check "apple.nim" notin completionFor(":he")
      check completionFor("@a") == @["@alpha/", "@apple.nim"]
      check completionFor(":sandbox allow $") == @["$tmp", "$usertmp",
        "$config", "$data", "$cache", "$state", "$bin", "$repo"]

  test "an unmatched command-prefixed word does not fall back to files":
    withTempCwd:
      let c = completionFor(":app")
      check c.len > 0
      for m in c:
        check m.startsWith(":")
      check "apple.nim" notin c
      check completionFor(":zzz app") == newSeq[string]()

  test "a cursor mid-line completes the word before the cursor":
    withTempCwd:
      check completionFor("app hello", 3) == @["apple.nim"]
      check completionFor("alpha/foo world", 9) == @["alpha/foo.txt"]
      check completionFor("app hello", 1) == newSeq[string]()
      # A cursor past the end behaves like the default (end of line).
      check completionFor("app hello", 999) == completionFor("app hello")

suite "completionFor: file fallback cycling and cache":
  # `walkDir` order is not sorted, so every assertion checks membership and
  # distinctness rather than a fixed sequence.
  test "cycling yields each matching file once and then exhausts":
    withTempCwd:
      let expected = @["cycle_a.txt", "cycle_b.txt", "cycle_c.txt"]
      for name in expected:
        writeFile(name, "")
      let first = completionFor("cycle")
      check first.len == 1
      check first[0] in expected
      var seen = first
      for i in 0 ..< 3:
        let more = completionExtendFor(seen)
        if seen.len == expected.len:
          check more == newSeq[string]()
        else:
          check more.len == 1
          check more[0] in expected
          check more[0] notin seen
          seen.add more
      check seen.len == expected.len
      check completionExtendFor(seen) == newSeq[string]()

  test "repeated lookups of the same word replay the cached first match":
    withTempCwd:
      let expected = @["replay_a.txt", "replay_b.txt"]
      for name in expected:
        writeFile(name, "")
      let first = completionFor("replay")
      check first.len == 1
      check first[0] in expected
      let ext = completionExtendFor(first)
      check ext.len == 1
      check ext[0] in expected
      check ext[0] != first[0]
      check completionFor("replay") == first

  test "repeated calls for a nonmatching word return empty consistently":
    withTempCwd:
      for i in 0 ..< 3:
        check completionFor("zzzznope") == newSeq[string]()
      check completionExtendFor(@["zzzznope"]) == newSeq[string]()

  test "changing the prefix resets the completion state":
    withTempCwd:
      let broad = @["reset_a.txt", "reset_b.txt", "resetlong.txt"]
      for name in broad:
        writeFile(name, "")
      let first = completionFor("reset")
      check first.len == 1
      check first[0] in broad
      let second = completionExtendFor(first)
      check second.len == 1
      check second[0] in broad
      check second[0] != first[0]
      let narrowed = completionFor("resetlong")
      check narrowed == @["resetlong.txt"]
      check completionExtendFor(narrowed) == newSeq[string]()
      let again = completionFor("reset")
      check again.len == 1
      check again[0] in broad

proc newSandboxFixture(name: string): tuple[base, proj: string] =
  let base = getTempDir() / ("3code_complsb_" & name & "_" &
    $getCurrentProcessId())
  if dirExists(base): removeDir(base)
  result = (base, base / "proj")
  for d in ["vault", "locked", "ro", "rd", "plain"]:
    createDir(result.proj / d)
  writeFile(result.proj / "vault" / "vkey.txt", "x")
  writeFile(result.proj / "locked" / "lkey.txt", "x")
  writeFile(result.proj / "ro" / "rkey.txt", "x")
  writeFile(result.proj / "rd" / "dkey.txt", "x")
  writeFile(result.proj / "plain" / "pkey.txt", "x")
  writeFile(result.proj / ".sandbox",
    "deny /\nallow ./\nask ./vault\ndeny ./locked\nreadonly ./ro\nread ./rd\n")

template withSandboxPolicy(proj: string; body: untyped) =
  # Same shape as test_sandbox_ask's withPolicy: chdir into the fixture
  # project and arm its policy, restoring cwd, active flag and policy on
  # scope exit. Inlined so unittest's `check` keeps its status context.
  let prevCwd = getCurrentDir()
  let wasActive = sandbox.active
  let saved = sandbox.current
  setCurrentDir(proj)
  sandbox.active = true
  sandbox.current = sandbox.loadPolicy(proj)
  try:
    body
  finally:
    sandbox.active = wasActive
    sandbox.current = saved
    setCurrentDir(prevCwd)

suite "completionFor: file fallback respects the sandbox gate":
  test "a deny or ask directory produces no file completions":
    let (base, proj) = newSandboxFixture("denyask")
    defer: removeDir(base)
    withSandboxPolicy(proj):
      let policyBefore = readFile(proj / ".sandbox")
      let grantsBefore = sandbox.sessionGrantsSnapshot()
      let renderedBefore = sandbox.renderSandbox(sandbox.current)
      check completionFor("locked/lke") == newSeq[string]()
      check completionFor("vault/vke") == newSeq[string]()
      check completionFor("locked/lke") == newSeq[string]()
      # nothing was asked, granted, or written
      check sandbox.sessionGrantsSnapshot() == grantsBefore
      check readFile(proj / ".sandbox") == policyBefore
      check sandbox.renderSandbox(sandbox.current) == renderedBefore

  test "readonly and read rules still allow completion":
    let (base, proj) = newSandboxFixture("readrules")
    defer: removeDir(base)
    withSandboxPolicy(proj):
      # the read-only rules are in effect: writes are refused
      check not sandbox.checkRawPath(proj / "ro" / "rkey.txt",
        needsWrite = true).allowed
      check not sandbox.checkRawPath(proj / "rd" / "dkey.txt",
        needsWrite = true).allowed
      check completionFor("ro/rke") == @["ro/rkey.txt"]
      check completionFor("rd/dke") == @["rd/dkey.txt"]
      check completionFor("plain/pke") == @["plain/pkey.txt"]

  test "inactive or disabled sandbox behaves normally":
    let (base, proj) = newSandboxFixture("inactive")
    defer: removeDir(base)
    withSandboxPolicy(proj):
      let wasEnabled = sandboxEnabled
      defer: sandboxEnabled = wasEnabled
      sandboxEnabled = false
      check completionFor("locked/lke") == @["locked/lkey.txt"]
      sandboxEnabled = wasEnabled
      sandbox.active = false
      check completionFor("vault/vke") == @["vault/vkey.txt"]
      check completionFor("plain/pke") == @["plain/pkey.txt"]
