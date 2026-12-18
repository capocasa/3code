## The ignore cascade: parser, matcher, cascade order, and the pruning
## rule, at unit level. Walk-level behavior (what armManifest records)
## lives in test_session_diff.nim.

import std/[os, strutils, tables, tempfiles, unittest]
import threecode/[actions, ignore, snap, types]

proc chain(rules: string; scope = ""): seq[IgnoreRule] =
  parseIgnore(rules, scope)

proc bare(rules: string): IgnoreCascade =
  IgnoreCascade(base: @[], final: @[])

suite "ignore parsing":
  test "comments and blanks skip":
    check parseIgnore("# c\n\n   \nfoo\n", "").len == 1

  test "negation, dirOnly, anchoring":
    let r = parseIgnore("!build/keep\nbuild/\n/rooted\na/b\nplain\n", "")
    check r[0].pat.negated and r[0].pat.anchored
    check not r[0].pat.dirOnly  # no trailing slash on the negation
    check r[1].pat.dirOnly and not r[1].pat.anchored
    check r[2].pat.anchored and not r[2].pat.dirOnly
    check r[3].pat.anchored  # an interior slash anchors too
    check not r[4].pat.anchored and not r[4].pat.dirOnly

  test "embedded defaults replace wholesale when the file is absent":
    let old = globalIgnoreFile
    globalIgnoreFile = getTempDir() / "no-such-nimignore"
    defer: globalIgnoreFile = old
    let g = globalRules()
    check g.len == 8
    let c = IgnoreCascade(base: g, final: @[])
    check c.ignored(@[], ".3code/snapshot/f.txt", false)
    check c.ignored(@[], "deep/.git/config", false)
    check not c.ignored(@[], "real.txt", false)

suite "pattern matching":
  let c = bare("")

  test "name patterns match any depth":
    check c.ignored(chain("foo"), "foo", false)
    check c.ignored(chain("foo"), "a/b/foo", false)
    check not c.ignored(chain("foo"), "foobar", false)

  test "dir-only patterns match dirs and their contents, not files":
    check c.ignored(chain("foo/"), "foo", true)
    check not c.ignored(chain("foo/"), "foo", false)
    check c.ignored(chain("foo/"), "foo/bar.txt", false)

  test "anchors hold the scope root":
    check c.ignored(chain("/foo"), "foo", false)
    check not c.ignored(chain("/foo"), "a/foo", false)
    check c.ignored(chain("a/b"), "a/b", false)
    check not c.ignored(chain("a/b"), "x/a/b", false)

  test "globs: star, query, classes, double-star":
    check c.ignored(chain("*.log"), "x/keep.log", false)
    check not c.ignored(chain("*.log"), "x/keep.logs", false)
    check c.ignored(chain("file?.txt"), "file1.txt", false)
    check c.ignored(chain("f[0-9].txt"), "f7.txt", false)
    check not c.ignored(chain("f[0-9].txt"), "fx.txt", false)
    check c.ignored(chain("f[!0-9].txt"), "fx.txt", false)
    check c.ignored(chain("docs/**"), "docs/a/b.md", false)
    check not c.ignored(chain("docs/**"), "docs", false)
    check c.ignored(chain("**/logs"), "a/b/logs", false)

  test "last match wins, negation re-includes":
    check not c.ignored(chain("foo\n!foo"), "foo", false)
    check c.ignored(chain("!foo\nfoo"), "foo", false)

  test "deeper gitignore overrides shallower":
    let ch = chain("*.log") & chain("!keep.log", "sub")
    check not c.ignored(ch, "sub/keep.log", false)
    check c.ignored(ch, "other.log", false)
    check c.ignored(ch, "sub/other.log", false)

suite "cascade tiers":
  test "the final tier beats the base and the chain":
    let c2 = IgnoreCascade(base: chain("node_modules/\n"),
                           final: chain("!node_modules/\n"))
    check not c2.ignored(@[], "node_modules/pkg/junk.js", false)
    # the chain (a deeper gitignore) beats the base tier
    check not c2.ignored(chain("!node_modules/"), "node_modules/x.js", false)
    # the final tier beats the chain
    let c3 = IgnoreCascade(base: @[], final: chain("special/\n"))
    check c3.ignored(chain("!special/"), "special/f.txt", false)

  test "the final tier wins over a deeper gitignore":
    let c2 = IgnoreCascade(base: @[], final: chain("!special\n"))
    let ch = chain("special\n", "deep")
    check not c2.ignored(ch, "deep/special", false)

suite "the pruning rule":
  let c = bare("")

  test "an anchored negation beneath the dir blocks pruning":
    check c.couldReinclude(@[], chain("!build/keep.log"), "build")
    check c.couldReinclude(chain("x/"), chain("!build/**"), "build")
    # a negation scoped inside the dir itself counts as a source too
    check c.couldReinclude(@[], chain("!/keep.log", "build"), "build")

  test "a negation before the ignoring line never blocks pruning":
    # last match wins: `!tests/**` cannot beat the later `tests/out/`
    # below that directory, so the directory prunes like git's does
    let ch = chain("!tests/*/*.nim\n!tests/testdata/**\ntests/testdata/output/\n")
    let at = c.ignoredAtSegs(ch, "tests/testdata/output".split('/'), true)
    check at == 2
    check not c.couldReinclude(@[], ch, "tests/testdata/output", after = at)
    # without the position the old answer stands (the negation exists)
    check c.couldReinclude(@[], ch, "tests/testdata/output")
    # the documented case keeps working: the negation comes after
    let ch2 = chain("build/\n!build/output.txt\n")
    let at2 = c.ignoredAtSegs(ch2, "build".split('/'), true)
    check at2 == 0
    check c.couldReinclude(@[], ch2, "build", after = at2)
    # a whitelisted dir has no position
    check c.ignoredAtSegs(chain("!x/"), "x".split('/'), true) == -1

  test "a bare-name negation never blocks pruning":
    check not c.couldReinclude(@[], chain("!keep.log"), "build")

  test "an anchored negation elsewhere does not block pruning":
    check not c.couldReinclude(@[], chain("!other/keep.log"), "build")

suite "newCascade reads .3code/ignore":
  test "the override point loads from the project root":
    let dir = createTempDir("ignore-cascade-", "")
    defer: removeDir(dir)
    createDir(dir / ".3code")
    writeFile(dir / ".3code" / "ignore", "!node_modules/\nextra/\n")
    let c = newCascade(dir)
    check not c.ignored(@[], "node_modules/x.js", false)
    check c.ignored(@[], "extra/x.js", false)

  test "no .3code/ignore means just the base tier":
    let dir = createTempDir("ignore-cascade-", "")
    defer: removeDir(dir)
    let c = newCascade(dir)
    check c.final.len == 0
    check c.base.len == 8

# ---------------------------------------------------------------------------
# The snapshot selection policy
# ---------------------------------------------------------------------------

template hermeticGlobals(text: string; body: untyped) =
  ## Point the base tier at a fresh global defaults file for one test.
  let oldGlobal = globalIgnoreFile
  let globalDir = createTempDir("snap-global-", "")
  writeFile(globalDir / "nimignore", text)
  globalIgnoreFile = globalDir / "nimignore"
  try:
    body
  finally:
    globalIgnoreFile = oldGlobal
    removeDir(globalDir)

proc treePath(dir, rel: string): string =
  result = dir
  for part in rel.split('/'):
    result = result / part

proc writeTree(dir: string; files: openArray[(string, string)]) =
  for (rel, text) in files:
    let p = treePath(dir, rel)
    createDir(p.parentDir)
    writeFile(p, text)

suite "snapshot selection policy":
  test "tier precedence: globals < nested < .gitignore < alternate < .3code/snap":
    hermeticGlobals("g1.txt\n*.gen\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      let altDir = createTempDir("snap-alt-", "")
      defer: removeDir(altDir)
      let altFile = altDir / "altignore"
      writeFile(altFile, "!alt.txt\nalt2.txt\n")
      writeTree(dir, [
        (".ignore", "!g1.txt\nn2g.txt\n!g2n.txt\n"),
        (".gitignore", "!n2g.txt\ng2n.txt\nalt.txt\n.env\n"),
        (".3code/snap", "[ignore]\ninclude = alt2.txt\nexclude = snapwins.txt\n!.env\n"),
      ])
      let p = loadPolicy(dir, alternateIgnoreFile = altFile)
      let c = p.dirRules(dir, "")
      # base globals
      check p.ignored(c, "thing.gen", false)
      # nested rules beat the base globals
      check not p.ignored(c, "g1.txt", false)
      # .gitignore beats nested rules, both ways
      check not p.ignored(c, "n2g.txt", false)
      check p.ignored(c, "g2n.txt", false)
      # the alternate file beats .gitignore
      check not p.ignored(c, "alt.txt", false)
      # .3code/snap beats the alternate file and .gitignore
      check not p.ignored(c, "alt2.txt", false)
      check p.ignored(c, "snapwins.txt", false)
      check not p.ignored(c, ".env", false)

  test "`.3code/snap` conf include/exclude parse in order":
    let rules = parseSnapConf("[ignore]\nexclude = a.txt\ninclude = b.txt\n!.keep\n" &
                              "# comment\n[other]\nexclude = c.txt\ntitle = x\n")
    check rules.len == 3
    check rules[0].pat.segs == @["a.txt"] and not rules[0].pat.negated
    check rules[1].pat.segs == @["b.txt"] and rules[1].pat.negated
    check rules[2].pat.segs == @[".keep"] and rules[2].pat.negated
    # last match wins inside the conf, in file order
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-conf-", "")
      defer: removeDir(dir)
      writeTree(dir, [(".3code/snap", "[ignore]\ninclude = x.txt\nexclude = x.txt\n" &
                                    "exclude = y.txt\ninclude = !y.txt\n")])
      let p = loadPolicy(dir)
      let c = p.dirRules(dir, "")
      check p.ignored(c, "x.txt", false)
      check not p.ignored(c, "y.txt", false)

  test "deeper files win inside a tier, but a lower tier never beats a higher one":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      writeTree(dir, [
        (".gitignore", "*.tmp\n*.log\n"),
        ("sub/.ignore", "!a.tmp\n"),
        ("sub/.gitignore", "a.tmp\n!keep.log\n"),
      ])
      let p = loadPolicy(dir)
      let c = mergeRules(p.dirRules(dir, ""), p.dirRules(dir / "sub", "sub"))
      # deeper .gitignore wins inside the gitignore tier
      check p.ignored(c, "sub/a.tmp", false)
      check not p.ignored(c, "sub/keep.log", false)
      check p.ignored(c, "other.log", false)
      check p.ignored(c, "sub/other.log", false)
      # a nested rule under sub/ cannot beat the root .gitignore
      check p.ignored(c, "sub/b.tmp", false)

  test "ignored ancestors prune unless a later-tier negation reopens them":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      writeTree(dir, [
        (".gitignore", "build/\nout/\n"),
        (".ignore", "!build/keep.txt\n"),
        (".3code/snap", "[ignore]\ninclude = out/keep.txt\n"),
      ])
      let p = loadPolicy(dir)
      let c = p.dirRules(dir, "")
      # a descendant of an ignored ancestor is ignored
      check p.ignored(c, "build", true)
      check p.ignored(c, "build/keep.txt", false)
      # ... and the ancestor prunes: the nested-tier negation is earlier
      let atBuild = p.ignoredAt(c, @["build"], true)
      check atBuild >= 0
      check not p.couldReinclude(c, WalkRules(), @["build"], after = atBuild)
      # a .3code/snap inclusion after the ignoring line reopens it
      check not p.ignored(c, "out/keep.txt", false)
      let atOut = p.ignoredAt(c, @["out"], true)
      check atOut >= 0
      check p.couldReinclude(c, WalkRules(), @["out"], after = atOut)
      # a bare-name negation never blocks pruning
      writeTree(dir, [(".3code/snap", "[ignore]\nexclude = bare/\n!keep.txt\n")])
      let pb = loadPolicy(dir)
      let cb = pb.dirRules(dir, "")
      let atBare = pb.ignoredAt(cb, @["bare"], true)
      check atBare >= 0
      check not pb.couldReinclude(cb, WalkRules(), @["bare"], after = atBare)

  test "`.3code` is excluded at every depth even on explicit reinclusion":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      writeTree(dir, [
        (".gitignore", "!.3code/\n!.3code/secret.txt\n"),
        (".3code/snap", "[ignore]\ninclude = .3code\ninclude = .3code/secret.txt\n" &
                        "include = sub/.3code/\ninclude = **\n"),
      ])
      let p = loadPolicy(dir)
      let c = p.dirRules(dir, "")
      check p.ignored(c, ".3code/secret.txt", false)
      check p.ignored(c, ".3code", true)
      check p.ignored(c, "sub/.3code/x", false)
      check p.ignored(c, "a/b/.3code/c", false)
      # the store directory never un-prunes, even against `include = **`
      let at = p.ignoredAt(c, @[".3code"], true)
      check at >= 0
      check not p.couldReinclude(c, WalkRules(), @[".3code"], after = at)
      check not p.couldReinclude(WalkRules(), WalkRules(),
                                 @["sub", ".3code"], after = -1)

  test "works in a non-Git tree (`.gitignore` read as data)":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-nogit-", "")
      defer: removeDir(dir)
      writeTree(dir, [(".gitignore", "*.log\n"), ("sub/.gitignore", "local.txt\n")])
      check not dirExists(dir / ".git")
      check not fileExists(dir / ".git")
      let p = loadPolicy(dir)
      let c = mergeRules(p.dirRules(dir, ""), p.dirRules(dir / "sub", "sub"))
      check p.ignored(c, "a.log", false)
      check p.ignored(c, "sub/local.txt", false)
      check p.ignored(c, "sub/b.log", false)
      check not p.ignored(c, "sub/real.txt", false)

  test "an alternate ignore file is root scoped and can suppress .gitignore":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      let altDir = createTempDir("snap-alt-", "")
      defer: removeDir(altDir)
      let altFile = altDir / "altignore"
      writeFile(altFile, "/rooted.txt\nalt.log\n")
      writeTree(dir, [(".gitignore", "*.log\n"), (".ignore", "nested.txt\n")])
      let p = loadPolicy(dir, alternateIgnoreFile = altFile)
      let c = p.dirRules(dir, "")
      check p.ignored(c, "rooted.txt", false)
      check not p.ignored(c, "sub/rooted.txt", false)
      check p.ignored(c, "sub/alt.log", false)
      check p.ignored(c, "nested.txt", false)
      # the suppression switch turns only the .gitignore tier off
      let off = loadPolicy(dir, honorGitignore = false,
                           alternateIgnoreFile = altFile)
      let co = off.dirRules(dir, "")
      check not off.ignored(co, "other.log", false)
      check off.ignored(co, "nested.txt", false)
      check off.ignored(co, "alt.log", false)

  test "a later `.3code/snap` edit changes selection; a resolved policy does not":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-policy-", "")
      defer: removeDir(dir)
      let altDir = createTempDir("snap-alt-", "")
      defer: removeDir(altDir)
      let altFile = altDir / "altignore"
      writeFile(altFile, "alt.log\n")
      writeTree(dir, [
        (".gitignore", ".env\n"),
        (".3code/snap", "[ignore]\nexclude = notes.txt\n"),
      ])
      let p1 = loadPolicy(dir, alternateIgnoreFile = altFile)
      let c1 = p1.dirRules(dir, "")
      check p1.ignored(c1, "notes.txt", false)
      check p1.ignored(c1, ".env", false)
      check p1.ignored(c1, "alt.log", false)
      # a later edit of the conf and the alternate file changes what a
      # freshly resolved policy selects
      writeFile(treePath(dir, ".3code/snap"),
                "[ignore]\ninclude = notes.txt\nexclude = .env\n")
      writeFile(altFile, "!alt.log\n")
      let p2 = loadPolicy(dir, alternateIgnoreFile = altFile)
      let c2 = p2.dirRules(dir, "")
      check not p2.ignored(c2, "notes.txt", false)
      check p2.ignored(c2, ".env", false)
      check not p2.ignored(c2, "alt.log", false)
      # the policy resolved before the edits still selects the old set
      let replay = parsePolicyText(policyText(p1))
      let cr = replay.dirRules(dir, "")
      check replay.ignored(cr, "notes.txt", false)
      check replay.ignored(cr, ".env", false)
      check replay.ignored(cr, "alt.log", false)

  test "policy round trip preserves every field and every selection":
    hermeticGlobals("*.gen\ngone/\n"):
      let dir = createTempDir("snap-roundtrip-", "")
      defer: removeDir(dir)
      let altDir = createTempDir("snap-alt-", "")
      defer: removeDir(altDir)
      let altFile = altDir / "alt ignore"
      writeFile(altFile, "alt.log\n!altdir/keep\n")
      writeTree(dir, [
        (".3code/ignore", "legacy.txt\n"),
        (".3code/snap", "[ignore]\nexclude = build/\nexclude = f[0-9].txt\n" &
                        "include = .env\nindex = ignored-key\n!.keep\n"),
        (".gitignore", ".env\n*.log\n"),
        ("sub/.gitignore", "!keep.log\n"),
      ])
      let p = loadPolicy(dir, alternateIgnoreFile = altFile)
      let text = policyText(p)
      let back = parsePolicyText(text)
      check back == p
      check policyText(back) == text
      check back.cascade.base.len == 2
      check back.cascade.final.len == 7
      let cA = mergeRules(p.dirRules(dir, ""), p.dirRules(dir / "sub", "sub"))
      let cB = mergeRules(back.dirRules(dir, ""), back.dirRules(dir / "sub", "sub"))
      for rel in ["a.gen", "gone/x.txt", "alt.log", "altdir/keep", "legacy.txt",
                  "build/x.txt", "build", "f7.txt", "fx.txt", ".env",
                  "sub/keep.log", "sub/other.log", ".3code/snap", "src/main.nim"]:
        let isDir = rel in ["build"]
        check p.ignored(cA, rel, isDir) == back.ignored(cB, rel, isDir)
      # the suppressed-gitignore flag round trips too
      let off = loadPolicy(dir, honorGitignore = false, alternateIgnoreFile = altFile)
      let offBack = parsePolicyText(policyText(off))
      check offBack == off
      check not offBack.honorGitignore
      # malformed policy text is an error, never an empty selection
      expect ValueError:
        discard parsePolicyText("not a policy")
      expect ValueError:
        discard parsePolicyText(text[0 ..< text.len div 2])

  test "capture persists the resolved policy with the manifest and fold replays it":
    hermeticGlobals("keep-global.txt\n"):
      let dir = createTempDir("snap-fold-policy-", "")
      defer: removeDir(dir)
      writeTree(dir, [
        ("keep.txt", "keep\n"),
        ("notes.txt", "notes\n"),
        (".gitignore", "*.log\n"),
        (".3code/snap", "[ignore]\nexclude = notes.txt\n"),
      ])
      let keepPath = treePath(dir, "keep.txt")
      let notesPath = treePath(dir, "notes.txt")
      let cache = newReadCache()
      check armManifest(cache, dir)
      # the resolved policy rode along with the manifest
      let armed = cache.manifestPolicy
      check armed.len > 0
      check parsePolicyText(armed).root == absolutePath(dir)
      check parsePolicyText(armed).chains.len > 0
      check keepPath in cache.manifest
      check notesPath notin cache.manifest
      # a later conf edit plus a .gitignore edit would change selection
      # for a freshly resolved policy ...
      writeTree(dir, [
        (".3code/snap", "[ignore]\ninclude = notes.txt\n"),
        (".gitignore", "*.log\nkeep.txt\n"),
      ])
      let fresh = loadPolicy(absolutePath(dir))
      let fc = fresh.dirRules(dir, "")
      check not fresh.ignored(fc, "notes.txt", false)
      check fresh.ignored(fc, "keep.txt", false)
      # ... but capture/fold keep the policy persisted at arm time
      writeFile(keepPath, "keep2\n")
      writeFile(notesPath, "notes2\n")
      foldManifest(cache)
      check cache.manifestPolicy == armed
      check keepPath in cache.changes
      check cache.changes[keepPath].before == "keep\n"
      check cache.changes[keepPath].after == "keep2\n"
      check notesPath notin cache.changes
      check notesPath notin cache.manifest
      # the persisted policy round trips with its captured chains
      check parsePolicyText(armed) == parsePolicyText(policyText(parsePolicyText(armed)))
      # and the replayed policy still selects exactly the arm-time set
      let replayed = parsePolicyText(armed)
      let rc = replayed.dirRules(dir, "")
      check replayed.ignored(rc, "notes.txt", false)
      check not replayed.ignored(rc, "keep.txt", false)
