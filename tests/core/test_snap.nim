## Workspace layout: the cache roots created on demand inside `.3code/`
## (each with its own `.gitignore` + `CACHEDIR.TAG`), the committable and
## unrelated files left beside them, the extended-length Windows path
## spelling, the root/target validation — traversal, redirects and
## recursive-delete targets, the strict complete-copy capture a
## workspace's merge base is built from, snapshot name canonicalization
## and allocation, and the strict workspace manifest round trip.

import std/[algorithm, json, os, osproc, sequtils, strtabs, strutils, tables,
               tempfiles, times, unittest]
when defined(posix):
  import std/posix
import ../stub_helpers
import threecode/workspace
import threecode/dirsettings
import threecode/ignore
import threecode/capture
import threecode/types
import threecode/snap
import threecode/snapselect
import threecode/prompts
import threecode/cwdtrans
import threecode/config
import threecode/session
import threecode/streamexec
import threecode/minline
import threecode/ui
import threecode/snaplanner
import threecode/snapresolve
from threecode/util import pidAlive

const TagSig = "Signature: 8a477f597d28d172789f06886806bc55"

proc withRoot(body: proc (root: string)) =
  let root = createTempDir("snap-ws-", "")
  defer:
    try: removeDir(root)
    except CatchableError: discard
  body(root)

proc filesUnder(dir: string): seq[string] =
  for p in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile}):
    result.add relativePath(p, dir).replace('\\', '/')
  result.sort()

proc trySymlink(target, link: string): bool =
  try:
    createSymlink(target, link)
    result = symlinkExists(link)
  except CatchableError:
    result = false

proc dropLink(path: string) =
  ## Remove a test symlink before the tree goes away, so cleanup never
  ## depends on walk order through a dangling link.
  if symlinkExists(path):
    try: removeFile(path)
    except CatchableError: discard

suite "workspace cache roots":
  test "cache roots are created on demand with exact marker bytes":
    withRoot proc (root: string) =
      let real = canonicalPath(root)
      # The path helpers are pure: nothing exists until a root is asked for.
      check snapsDirFor(root) == root / ".3code" / "snaps"
      check subsDirFor(root) == root / ".3code" / "subs"
      check goalCacheDirFor(root) == root / ".3code" / "goal"
      check snapConfigPath(root) == root / ".3code" / "snap"
      check not dirExists(root / ".3code")

      let snaps = ensureCacheRoot(root, crSnaps)
      check snaps == real / ".3code" / "snaps"
      check dirExists(snaps)
      let ignore = readFile(snaps / CacheIgnoreName)
      check ignore == "*\n"
      check ignore.len == 2
      check ignore[0] == '*' and ignore[1] == '\n'
      let tag = readFile(snaps / CacheTagName)
      check tag == CacheTagContent
      check tag.startsWith(TagSig & "\n")
      check tag.splitLines()[0] == TagSig
      check CacheTagSignature == TagSig
      # The markers live inside the cache root, never in `.3code/` itself.
      check not fileExists(root / ".3code" / CacheIgnoreName)
      check not fileExists(root / ".3code" / CacheTagName)
      # Asking for one root does not create the others.
      check not dirExists(root / ".3code" / "goal")
      check not dirExists(root / ".3code" / "subs")

      let goal = ensureCacheRoot(root, crGoal)
      check goal == real / ".3code" / "goal"
      check readFile(goal / CacheIgnoreName) == "*\n"
      check readFile(goal / CacheTagName) == CacheTagContent
      let subs = ensureCacheRoot(root, crSubs)
      check subs == real / ".3code" / "subs"
      check readFile(subs / CacheIgnoreName) == "*\n"
      check readFile(subs / CacheTagName) == CacheTagContent

  test "committable config and unrelated files are left untouched":
    withRoot proc (root: string) =
      let store = root / ".3code"
      createDir(store)
      writeFile(store / "config", "[settings]\nsandbox = off\n")
      writeFile(store / "snap", "[snap]\nkeep = .env\n")
      writeFile(store / "notes.txt", "mine\n")
      for which in [crSnaps, crGoal, crSubs]:
        discard ensureCacheRoot(root, which)
      check readFile(store / "config") == "[settings]\nsandbox = off\n"
      check readFile(store / "snap") == "[snap]\nkeep = .env\n"
      check readFile(store / "notes.txt") == "mine\n"
      check not fileExists(store / CacheIgnoreName)
      check not fileExists(store / CacheTagName)
      check filesUnder(store) == @[
        "config",
        "goal/.gitignore", "goal/CACHEDIR.TAG",
        "notes.txt",
        "snap",
        "snaps/.gitignore", "snaps/CACHEDIR.TAG",
        "subs/.gitignore", "subs/CACHEDIR.TAG"]

  test "existing markers and foreign files in a cache root stay as they are":
    withRoot proc (root: string) =
      let snaps = root / ".3code" / "snaps"
      createDir(snaps)
      writeFile(snaps / CacheIgnoreName, "# custom\n")
      writeFile(snaps / "keep.txt", "keep\n")
      check ensureCacheRoot(root, crSnaps) ==
        canonicalPath(root) / ".3code" / "snaps"
      check readFile(snaps / CacheIgnoreName) == "# custom\n"
      check readFile(snaps / "keep.txt") == "keep\n"
      check readFile(snaps / CacheTagName) == CacheTagContent
      # Idempotent: asking again rewrites nothing.
      check ensureCacheRoot(root, crSnaps) ==
        canonicalPath(root) / ".3code" / "snaps"
      check readFile(snaps / CacheIgnoreName) == "# custom\n"
      check readFile(snaps / CacheTagName) == CacheTagContent
      check filesUnder(snaps) ==
        @[".gitignore", "CACHEDIR.TAG", "keep.txt"]

  test "nested roots are independent":
    withRoot proc (root: string) =
      let outer = ensureCacheRoot(root, crSnaps)
      let outerIgnore = readFile(outer / CacheIgnoreName)
      let outerTag = readFile(outer / CacheTagName)
      let nested = outer / "ws1"
      createDir(nested)
      let nestedSnaps = ensureCacheRoot(nested, crSnaps)
      let nestedGoal = ensureCacheRoot(nested, crGoal)
      let nestedSubs = ensureCacheRoot(nested, crSubs)
      check nestedSnaps == canonicalPath(nested) / ".3code" / "snaps"
      check readFile(nestedSnaps / CacheIgnoreName) == "*\n"
      check readFile(nestedSnaps / CacheTagName) == CacheTagContent
      check readFile(nestedGoal / CacheIgnoreName) == "*\n"
      check readFile(nestedGoal / CacheTagName) == CacheTagContent
      check readFile(nestedSubs / CacheIgnoreName) == "*\n"
      check readFile(nestedSubs / CacheTagName) == CacheTagContent
      # The outer root's markers are untouched and the workspace directory
      # itself carries no marker: everything lives under its `.3code/`.
      check readFile(outer / CacheIgnoreName) == outerIgnore
      check readFile(outer / CacheTagName) == outerTag
      check filesUnder(outer) == @[
        ".gitignore", "CACHEDIR.TAG",
        "ws1/.3code/goal/.gitignore", "ws1/.3code/goal/CACHEDIR.TAG",
        "ws1/.3code/snaps/.gitignore", "ws1/.3code/snaps/CACHEDIR.TAG",
        "ws1/.3code/subs/.gitignore", "ws1/.3code/subs/CACHEDIR.TAG"]

  test "the goal cache root follows an external user store":
    withRoot proc (root: string) =
      let oldLoc = dirsettings.dirConfigLocation
      let oldXdg = getEnv("XDG_CONFIG_HOME")
      let oldData = getEnv("XDG_DATA_HOME")
      putEnv("XDG_CONFIG_HOME", root / "cfg")
      putEnv("XDG_DATA_HOME", root / "data")
      dirsettings.dirConfigLocation = "user"
      defer:
        dirsettings.dirConfigLocation = oldLoc
        if oldXdg.len > 0: putEnv("XDG_CONFIG_HOME", oldXdg)
        else: delEnv("XDG_CONFIG_HOME")
        if oldData.len > 0: putEnv("XDG_DATA_HOME", oldData)
        else: delEnv("XDG_DATA_HOME")
      let canon = canonicalPath(root)
      let store = canonicalPath(dirsettings.storeDirFor(canon))
      check store.startsWith(canon / "cfg" / "3code" / "dirs")
      let goal = ensureCacheRoot(root, crGoal)
      check goal == canonicalPath(dirsettings.goalStoreDirFor(canon))
      check readFile(goal / CacheIgnoreName) == "*\n"
      check readFile(goal / CacheTagName) == CacheTagContent
      # The project tree gains nothing for the goal store.
      check not dirExists(root / ".3code")
      # The in-tree workspace roots stay in the project.
      let snaps = ensureCacheRoot(root, crSnaps)
      check snaps == canon / ".3code" / "snaps"
      check readFile(snaps / CacheIgnoreName) == "*\n"

  test "a redirected cache root is refused":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let outside = root / "outside"
      createDir(proj / ".3code")
      createDir(outside)
      let snapsLink = proj / ".3code" / "snaps"
      if not trySymlink(outside, snapsLink):
        skip()
      else:
        defer: dropLink(snapsLink)
        expect ValueError:
          discard ensureCacheRoot(proj, crSnaps)
        # Nothing was written through the link.
        check not fileExists(outside / CacheIgnoreName)
        check not fileExists(outside / CacheTagName)
        # A symlinked store is refused the same way, for every root.
        let proj2 = root / "proj2"
        let outside2 = root / "outside2"
        createDir(proj2)
        createDir(outside2)
        let storeLink = proj2 / ".3code"
        if trySymlink(outside2, storeLink):
          defer: dropLink(storeLink)
          expect ValueError:
            discard ensureCacheRoot(proj2, crSnaps)
          expect ValueError:
            discard ensureCacheRoot(proj2, crGoal)
          expect ValueError:
            discard ensureCacheRoot(proj2, crSubs)
          check not dirExists(outside2 / "snaps")
          check not dirExists(outside2 / "goal")
          check not dirExists(outside2 / "subs")

suite "workspace path validation":
  test "roots must be absolute and free of parent references":
    expect ValueError:
      discard absoluteRoot("")
    expect ValueError:
      discard absoluteRoot("relative" / "path")
    expect ValueError:
      discard absoluteRoot(".")
    expect ValueError:
      discard absoluteRoot("~")
    withRoot proc (root: string) =
      check absoluteRoot(root) == canonicalPath(root)
      # Spelled raw: Nim's `/` collapses `..` lexically.
      expect ValueError:
        discard absoluteRoot(root & $DirSep & ".." & $DirSep & "other")
      expect ValueError:
        discard absoluteRoot(root & "\0x")

  test "relative targets reject traversal and absolute spellings":
    check safeRelativeTarget("a/b.txt") == "a" / "b.txt"
    check safeRelativeTarget("./a/b.txt") == "a" / "b.txt"
    check safeRelativeTarget("a//b/") == "a" / "b"
    expect ValueError:
      discard safeRelativeTarget("")
    expect ValueError:
      discard safeRelativeTarget(".")
    expect ValueError:
      discard safeRelativeTarget("..")
    expect ValueError:
      discard safeRelativeTarget("a/../b")
    expect ValueError:
      discard safeRelativeTarget("a/..")
    expect ValueError:
      discard safeRelativeTarget("../x")
    expect ValueError:
      discard safeRelativeTarget("a\0b")
    expect ValueError:
      discard safeRelativeTarget("/etc/passwd")
    when defined(windows):
      expect ValueError:
        discard safeRelativeTarget("C:\\Windows\\x")
      expect ValueError:
        discard safeRelativeTarget("C:x")
      expect ValueError:
        discard safeRelativeTarget("\\x")

  test "resolveTarget keeps targets inside the canonical tree":
    withRoot proc (root: string) =
      let real = canonicalPath(root)
      check resolveTarget(root, "sub/file.txt") == real / "sub" / "file.txt"
      check resolveTarget(root, "./a/b") == real / "a" / "b"
      expect ValueError:
        discard resolveTarget(root, "../outside.txt")
      expect ValueError:
        discard resolveTarget(root, ".")
      expect ValueError:
        discard resolveTarget(root, real / "abs.txt")
      expect ValueError:
        discard resolveTarget("relative", "x")

  test "canonical paths expand links before collapsing parent refs":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let deep = root / "outside" / "deep"
      createDir(proj)
      createDir(deep)
      let link = proj / "link"
      if trySymlink(deep, link):
        defer: dropLink(link)
        # `link/..` is the link target's parent, not the project dir.
        # Spelled raw: Nim's `/` collapses `..` lexically.
        check canonicalPath(proj & $DirSep & "link" & $DirSep & ".." &
                            $DirSep & "x") ==
          canonicalPath(root / "outside" / "x")
        check isInsideTree(proj, proj / "new" / "file.txt")
        check not isInsideTree(proj, deep / "file.txt")
        createDir(root / "proj2")
        check not isInsideTree(proj, root / "proj2")

  test "symlinks escaping the tree are redirects and are refused":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let outside = root / "outside"
      createDir(proj)
      createDir(outside)
      writeFile(outside / "secret.txt", "secret\n")
      let link = proj / "linkDir"
      if not trySymlink(outside, link):
        skip()
      else:
        defer: dropLink(link)
        check resolveTarget(proj, "plain/file.txt") ==
          canonicalPath(proj) / "plain" / "file.txt"
        expect ValueError:
          discard resolveTarget(proj, "linkDir/secret.txt")
        expect ValueError:
          discard resolveTarget(proj, "linkDir")
        expect ValueError:
          discard deleteTarget(proj, "linkDir")
        expect ValueError:
          discard deleteTarget(proj, "linkDir/secret.txt")
        # A link that stays inside the tree resolves to its real target.
        let inner = proj / "inner"
        createDir(inner)
        let alias = proj / "alias"
        if trySymlink(inner, alias):
          defer: dropLink(alias)
          check resolveTarget(proj, "alias/f.txt") ==
            canonicalPath(inner) / "f.txt"
          # Recursive delete never goes through a link, even in-tree.
          expect ValueError:
            discard deleteTarget(proj, "alias")
          expect ValueError:
            discard deleteTarget(proj, "alias/f.txt")

  test "recursive delete targets must stay strictly inside the root":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let snaps = ensureCacheRoot(proj, crSnaps)
      discard ensureCacheRoot(proj, crGoal)
      discard ensureCacheRoot(proj, crSubs)
      let ws = snaps / "ws1"
      createDir(ws)
      writeFile(ws / "f.txt", "x\n")
      check deleteTarget(snaps, "ws1") == canonicalPath(ws)
      check deleteTarget(proj, ".3code/snaps/ws1") == canonicalPath(ws)
      expect ValueError:
        discard deleteTarget(snaps, "")
      expect ValueError:
        discard deleteTarget(snaps, ".")
      expect ValueError:
        discard deleteTarget(snaps, "..")
      expect ValueError:
        discard deleteTarget(snaps, "../config")
      expect ValueError:
        discard deleteTarget(snaps, "a/../../b")
      expect ValueError:
        discard deleteTarget(snaps, canonicalPath(ws))
      # The store and the cache roots themselves are never delete targets.
      expect ValueError:
        discard deleteTarget(proj, ".3code")
      expect ValueError:
        discard deleteTarget(proj, ".3code/snaps")
      expect ValueError:
        discard deleteTarget(proj, ".3code/goal")
      expect ValueError:
        discard deleteTarget(proj, ".3code/subs")

suite "extended-length path spelling":
  test "drive paths and UNC shares take their extended prefixes":
    check windowsExtendedPath("C:\\proj\\a\\b.txt") ==
      "\\\\?\\C:\\proj\\a\\b.txt"
    check windowsExtendedPath("C:/proj/a") == "\\\\?\\C:\\proj\\a"
    check windowsExtendedPath("\\\\server\\share\\dir\\f.txt") ==
      "\\\\?\\UNC\\server\\share\\dir\\f.txt"
    check windowsExtendedPath("\\\\server\\share") ==
      "\\\\?\\UNC\\server\\share"
    # Already extended: unchanged apart from separator normalization.
    check windowsExtendedPath("\\\\?\\C:\\proj\\a") == "\\\\?\\C:\\proj\\a"
    check windowsExtendedPath("\\\\?\\UNC\\server\\share\\a") ==
      "\\\\?\\UNC\\server\\share\\a"
    check windowsExtendedPath("\\\\?\\C:/proj/a") == "\\\\?\\C:\\proj\\a"

  test "relative, drive-relative, device and unnormalized paths are refused":
    for bad in ["", "proj\\a", "C:a", "C:", "\\\\.\\pipe\\x",
                "C:\\proj\\..\\a", "C:\\proj\\.\\a", "\\\\server",
                "\\\\\\x", "\\x"]:
      expect ValueError:
        discard windowsExtendedPath(bad)

  test "extPath is the absolute I/O spelling":
    withRoot proc (root: string) =
      let abs = absoluteRoot(root)
      when defined(windows):
        check extPath(root).startsWith("\\\\?\\")
        check extPath(root) == windowsExtendedPath(abs)
      else:
        check extPath(root) == abs
      check extTarget(root, "sub/f.txt") ==
        extPath(canonicalPath(root) / "sub" / "f.txt")
      expect ValueError:
        discard extPath("")
      expect ValueError:
        discard extTarget(root, "../escape")

# ---------------------------------------------------------------------------
# Strict complete-copy capture
# ---------------------------------------------------------------------------

proc withPair(body: proc (src, ws: string)) =
  ## A source tree and an empty destination workspace beside it.
  let root = createTempDir("snap-cap-", "")
  defer:
    try: removeDir(root)
    except CatchableError: discard
  let src = root / "src"
  let ws = root / "ws"
  createDir(src)
  createDir(ws)
  body(src, ws)

template hermetic(body: untyped) =
  ## Point the base ignore tier at an empty file: the selection under
  ## test is driven by the tree's own rules, never a machine's globals.
  let oldGlobal = globalIgnoreFile
  let globalDir = createTempDir("snap-cap-global-", "")
  writeFile(globalDir / "nimignore", "")
  globalIgnoreFile = globalDir / "nimignore"
  try:
    body
  finally:
    globalIgnoreFile = oldGlobal
    try: removeDir(globalDir)
    except CatchableError: discard

proc binaryBytes(n: int): string =
  ## Deterministic binary payload: every byte value, NULs included.
  result = newString(n)
  for i in 0 ..< n:
    result[i] = char((i * 7 + (i shr 8)) mod 256)

proc setMode(path: string; perms: set[FilePermission]) =
  when not defined(windows):
    setFilePermissions(path, perms)
  else:
    discard

proc readable(path: string): bool =
  try:
    discard readFile(path)
    result = true
  except CatchableError:
    result = false

proc snapEntries(dir: string): seq[string] =
  ## The entry names directly inside `.3code/snaps/`, sorted.
  if not dirExists(dir): return @[]
  for kind, name in walkDir(dir, relative = true, checkDir = false,
                            skipSpecial = false):
    result.add name
  result.sort()

var stubBin = ""
var stubBuilt = false

proc stubBinary(): string =
  ## The real 3code binary built with the test stub provider, reused
  ## across the dispatch tests. The compiled test binary may run from an
  ## empty temp cwd, so build from the checkout that holds this source.
  if not stubBuilt:
    let root = currentSourcePath().parentDir.parentDir.parentDir
    let saved = getCurrentDir()
    setCurrentDir(root)
    try:
      stubBin = ensureStubBinary()
    finally:
      setCurrentDir(saved)
    stubBuilt = true
  stubBin

proc childEnv(home: string): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  result["HOME"] = home
  result["XDG_CONFIG_HOME"] = home / "cfg"
  result["XDG_DATA_HOME"] = home / "data"
  result["XDG_CACHE_HOME"] = home / "cache"
  result["TMPDIR"] = home / "tmp"
  when defined(windows):
    result["USERPROFILE"] = home
    result["TEMP"] = home / "tmp"
    result["TMP"] = home / "tmp"

proc stubToolCall(id, name: string; args: JsonNode): JsonNode =
  %*{"id": id, "type": "function",
     "function": {"name": name, "arguments": $args}}

proc runStub(proj, home: string; responses: JsonNode;
             args: openArray[string] = @["-x", "snap", "--", "do it"]):
             tuple[outp: string; code: int] =
  createDir(home / "cfg" / "3code")
  createDir(home / "data")
  createDir(home / "cache")
  createDir(home / "tmp")
  let conf = home / "cfg" / "3code" / "config"
  writeFile(conf, """
[provider]
name = "stub"
url = "stub://provider"
key = "stub"
family = "glm"
models = "stub-model"

[settings]
current = "stub.stub-model"
""")
  let respPath = home / "stub_responses.json"
  writeFile(respPath, $responses)
  mergeChildConf(conf, test = [("stub_responses", respPath)])
  let cmd = quoteShell(stubBinary()) & " " &
    args.toSeq.mapIt(quoteShell(it)).join(" ")
  let (outp, code) = execCmdEx(cmd, options = {poStdErrToStdOut, poUsePath},
                               env = childEnv(home), workingDir = proj)
  (outp, code)

proc setupProject(dir: string) =
  ## A parent tree with a real selection policy: a `.gitignore`, a
  ## `.3code/snap` override and a few files.
  createDir(dir)
  createDir(dir / dirsettings.StoreDirName)
  createDir(dir / "sub")
  writeFile(dir / ".gitignore", "*.log\n")
  writeFile(snapConfigPath(dir), "[ignore]\nexclude = *.tmp\n")
  writeFile(dir / "keep.txt", "parent\n")
  writeFile(dir / "sub" / "deep.txt", "deep\n")
  writeFile(dir / "skip.log", "ignored\n")
  writeFile(dir / "skip.tmp", "ignored\n")

proc freshCache(): ReadCache =
  ## A fresh read cache for arming a goal, the minimal state
  ## `actions.newReadCache` builds without pulling in `actions`.
  ReadCache(state: initTable[string, (times.Time, int)]())

# Cancellation probe state: a gcsafe closure cannot capture locals, and a
# plain int global carries no GC'd memory, so the probe stays gcsafe.
var cancelAfter = -1
var cancelCalls = 0

proc countingCancel(): bool {.gcsafe.} =
  if cancelAfter < 0: return false
  inc cancelCalls
  cancelCalls > cancelAfter

suite "strict complete-copy capture":
  test "binary and oversized files are copied byte for byte":
    hermetic:
      withPair proc (src, ws: string) =
        let bin = binaryBytes(4096)
        writeFile(src / "bin.dat", bin)
        # Bigger than the goal store's per-file ceiling: strict capture
        # has no budget, so the whole file lands in the base.
        let big = binaryBytes(2 * SnapshotFileCap + 12345)
        check big.len > SnapshotFileCap
        writeFile(src / "big.bin", big)
        writeFile(src / "small.txt", "hello\n")
        writeFile(src / "skip.log", "ignored\n")
        createDir(src / ".3code")
        writeFile(src / ".3code" / "snap", "[ignore]\nexclude = skip.log\n")
        let res = captureComplete(src, ws)
        check res.ok
        check res.outcome == coComplete
        check res.policy.len > 0
        let base = baseCaptureDirFor(ws)
        check base == ws / ".3code" / "snapshot"
        check readFile(base / "bin.dat") == bin
        check readFile(base / "big.bin") == big
        check readFile(base / "small.txt") == "hello\n"
        # Only the selection policy decides: ignored content and the
        # store itself never enter the base.
        check not fileExists(base / "skip.log")
        check not fileExists(base / ".3code")
        let realSrc = canonicalPath(src)
        check res.manifest.len == 3
        check res.manifest.hasKey(realSrc / "bin.dat")
        check res.manifest.hasKey(realSrc / "big.bin")
        check res.manifest.hasKey(realSrc / "small.txt")
        check not res.manifest.hasKey(realSrc / "skip.log")
        when not defined(windows):
          # A real copy, never a hardlink to the source file.
          check getFileInfo(realSrc / "bin.dat").id.file !=
            getFileInfo(base / "bin.dat").id.file
          check getFileInfo(realSrc / "big.bin").id.file !=
            getFileInfo(base / "big.bin").id.file

  test "executable bits survive the capture":
    hermetic:
      withPair proc (src, ws: string) =
        writeFile(src / "run.sh", "#!/bin/sh\necho hi\n")
        writeFile(src / "plain.txt", "plain\n")
        when not defined(windows):
          setFilePermissions(src / "run.sh", {fpUserRead, fpUserWrite,
            fpUserExec, fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
          setFilePermissions(src / "plain.txt", {fpUserRead, fpUserWrite})
        let res = captureComplete(src, ws)
        check res.ok
        let base = baseCaptureDirFor(ws)
        when not defined(windows):
          let runPerms = getFilePermissions(base / "run.sh")
          check fpUserExec in runPerms
          check fpGroupExec in runPerms
          check fpOthersExec in runPerms
          let plainPerms = getFilePermissions(base / "plain.txt")
          check fpUserExec notin plainPerms
          check fpGroupExec notin plainPerms
        check readFile(base / "run.sh") == "#!/bin/sh\necho hi\n"
        check readFile(base / "plain.txt") == "plain\n"

  test "opaque shell rewrites and deletes leave the base intact":
    hermetic:
      withPair proc (src, ws: string) =
        writeFile(src / "a.txt", "before\n")
        writeFile(src / "b.txt", "keep\n")
        writeFile(src / "c.txt", "to delete\n")
        let res = captureComplete(src, ws)
        check res.ok
        let base = baseCaptureDirFor(ws)
        # Opaque mutations, exactly what a shell command does behind the
        # harness' back: rewrite one file (a fresh inode with new size),
        # delete one and create one.
        removeFile(src / "a.txt")
        writeFile(src / "a.txt", "after the shell rewrite, longer\n")
        removeFile(src / "c.txt")
        writeFile(src / "new.txt", "created\n")
        check readFile(base / "a.txt") == "before\n"
        check readFile(base / "b.txt") == "keep\n"
        check readFile(base / "c.txt") == "to delete\n"
        check not fileExists(base / "new.txt")
        check readFile(src / "a.txt") == "after the shell rewrite, longer\n"
        check not fileExists(src / "c.txt")
        # A fresh capture of the mutated tree reflects the new state.
        let ws2 = ws.parentDir / "ws2"
        createDir(ws2)
        let res2 = captureComplete(src, ws2)
        check res2.ok
        let base2 = baseCaptureDirFor(ws2)
        check readFile(base2 / "a.txt") == "after the shell rewrite, longer\n"
        check readFile(base2 / "new.txt") == "created\n"
        check not fileExists(base2 / "c.txt")

  test "an unreadable file fails the capture as incomplete":
    when defined(posix):
      if geteuid() == 0: skip()
    hermetic:
      withPair proc (src, ws: string) =
        writeFile(src / "ok.txt", "ok\n")
        writeFile(src / "secret.txt", "nope\n")
        try:
          setMode(src / "secret.txt", {})
        except CatchableError: discard
        defer:
          try: setMode(src / "secret.txt", {fpUserRead, fpUserWrite})
          except CatchableError: discard
        if readable(src / "secret.txt"):
          skip()
          return
        let res = captureComplete(src, ws)
        check not res.ok
        check res.outcome == coIncomplete
        check res.manifest.len == 0
        # No partial base is left behind for a later merge to trust.
        check not dirExists(baseCaptureDirFor(ws))
        check not fileExists(baseCaptureDirFor(ws) / "ok.txt")

  test "cancellation stops the capture and removes the partial base":
    hermetic:
      withPair proc (src, ws: string) =
        for i in 0 ..< 40:
          writeFile(src / "f" & $i & ".txt", "payload " & $i)
        defer:
          cancelAfter = -1
          cancelCalls = 0
        cancelAfter = 5
        cancelCalls = 0
        let res = captureComplete(src, ws, countingCancel)
        check cancelCalls > 0
        check not res.ok
        check res.outcome == coCancelled
        check res.manifest.len == 0
        check not dirExists(baseCaptureDirFor(ws))
        # Cancelled before the walk even starts: same clean answer.
        cancelAfter = 0
        cancelCalls = 0
        let res2 = captureComplete(src, ws, countingCancel)
        check not res2.ok
        check res2.outcome == coCancelled
        check not dirExists(baseCaptureDirFor(ws))

  test "copy and source stay independent after editing either side":
    hermetic:
      withPair proc (src, ws: string) =
        writeFile(src / "doc.txt", "original\n")
        writeFile(src / "other.txt", "other\n")
        let res = captureComplete(src, ws)
        check res.ok
        let base = baseCaptureDirFor(ws)
        # Editing the captured copy never touches the source.
        writeFile(base / "doc.txt", "edited copy\n")
        check readFile(src / "doc.txt") == "original\n"
        # Editing the source never touches the captured copy.
        writeFile(src / "other.txt", "edited source\n")
        check readFile(base / "other.txt") == "other\n"
        check readFile(base / "doc.txt") == "edited copy\n"

  test "a stale base is replaced and unrelated .3code state is kept":
    hermetic:
      withPair proc (src, ws: string) =
        let base = baseCaptureDirFor(ws)
        createDir(base)
        writeFile(base / "stale.txt", "stale\n")
        writeFile(ws / ".3code" / "manifest", "{}")
        writeFile(src / "fresh.txt", "fresh\n")
        let res = captureComplete(src, ws)
        check res.ok
        check not fileExists(base / "stale.txt")
        check readFile(base / "fresh.txt") == "fresh\n"
        check readFile(ws / ".3code" / "manifest") == "{}"

  test "a redirected store is refused and links are never followed":
    hermetic:
      withPair proc (src, ws: string) =
        let outside = ws.parentDir / "outside"
        createDir(outside)
        writeFile(outside / "secret.txt", "outside\n")
        writeFile(src / "inside.txt", "inside\n")
        if not trySymlink(outside / "secret.txt", src / "link.txt"):
          skip()
          return
        defer: dropLink(src / "link.txt")
        # A link in the tree is dropped by the walk, never copied.
        createDir(ws / ".3code")
        let link = ws / ".3code" / "snapshot"
        if not trySymlink(outside, link):
          skip()
          return
        defer: dropLink(link)
        let res = captureComplete(src, ws)
        check not res.ok
        check res.outcome == coIncomplete
        # Nothing was written through the redirected store.
        check not fileExists(outside / "inside.txt")

  test "roots and destinations must be absolute directories":
    hermetic:
      withRoot proc (root: string) =
        expect ValueError:
          discard captureComplete("relative", root)
        expect ValueError:
          discard captureComplete(root, "relative")
        expect ValueError:
          discard captureComplete(
            root & $DirSep & ".." & $DirSep & "elsewhere", root)
        # A missing source or destination is an incomplete capture, not
        # an exception and not a silently empty base.
        let missing = root / "missing"
        let dest = root / "dest"
        createDir(dest)
        let noSrc = captureComplete(missing, dest)
        check not noSrc.ok
        check noSrc.outcome == coIncomplete
        check not dirExists(baseCaptureDirFor(dest))
        let noDest = captureComplete(dest, missing)
        check not noDest.ok
        check noDest.outcome == coIncomplete
        check not dirExists(baseCaptureDirFor(missing))

  test "a tree over the walk budget is refused, not truncated":
    hermetic:
      withPair proc (src, ws: string) =
        createDir(src / "many")
        for i in 0 ..< ManifestMaxEntries:
          writeFile(src / "many" / "f" & $i, "x")
        let res = captureComplete(src, ws)
        check not res.ok
        check res.outcome == coTooManyFiles
        check res.manifest.len == 0
        check not dirExists(baseCaptureDirFor(ws))

# ---------------------------------------------------------------------------
# Snapshot names
# ---------------------------------------------------------------------------

suite "snapshot names":
  test "names canonicalize to lowercase letters, digits and hyphens":
    check canonicalSnapName("a") == "a"
    check canonicalSnapName("z") == "z"
    check canonicalSnapName("Z") == "z"
    check canonicalSnapName("MySnap-2") == "mysnap-2"
    check canonicalSnapName("ABC123") == "abc123"
    check canonicalSnapName("a-b") == "a-b"
    check canonicalSnapName("9") == "9"
    check canonicalSnapName("fix-bug-2") == "fix-bug-2"
    let longest = "abcdefghijklmnopqrst"
    check longest.len == SnapNameMaxLen
    check canonicalSnapName(longest) == longest
    # 20 characters is the limit; 21 is refused.
    expect ValueError:
      discard canonicalSnapName(longest & "u")

  test "empty and unsafe spellings are rejected":
    for bad in ["", "a/b", "a\\b", "a b", "a.b", "..", ".", "../x",
                "a:b", "a*b", "a?b", "snap\t", "a\nb", "a\0b",
                "aé", "-a", "a-", "-", "--a", "a$b",
                "C:", "a..b", "my snap"]:
      expect ValueError:
        discard canonicalSnapName(bad)

  test "Windows device names are rejected in any case":
    var devices = @["con", "nul", "aux", "prn"]
    for i in 1 .. 9:
      devices.add "com" & $i
      devices.add "lpt" & $i
    for d in devices:
      check isReservedSnapName(d)
      check isReservedSnapName(d.toUpperAscii)
      expect ValueError:
        discard canonicalSnapName(d)
      expect ValueError:
        discard canonicalSnapName(d.toUpperAscii)
      expect ValueError:
        discard canonicalSnapName(d[0].toUpperAscii & d[1 .. ^1])
    # Near-misses that are ordinary names.
    for ok in ["console", "com0", "com10", "lpt0", "lpt10", "con-1",
               "nul2", "aux-a", "prn1"]:
      check not isReservedSnapName(ok)
      check canonicalSnapName(ok) == ok

  test "the :snap verbs are not workspace names":
    # `:snap apply` and `:snap drop` are the merge and discard verbs, so a
    # workspace under either word could never be entered in a session.
    for verb in ["apply", "drop"]:
      expect ValueError:
        discard canonicalSnapName(verb)
      expect ValueError:
        discard canonicalSnapName(verb.toUpperAscii)
    # Near-misses stay ordinary names.
    for ok in ["applied", "apply-2", "dropped", "drop-1"]:
      check canonicalSnapName(ok) == ok

  test "lowest free auto name walks a..z then aa, ab":
    withRoot proc (root: string) =
      let snaps = root / ".3code" / "snaps"
      # Nothing exists: "a", and allocation creates nothing.
      check allocateSnapName(root) == "a"
      check not dirExists(root / ".3code")
      # Holes are filled from the bottom: a and c taken leaves b.
      createDir(snaps / "a")
      createDir(snaps / "c")
      check allocateSnapName(root) == "b"
      createDir(snaps / "b")
      check allocateSnapName(root) == "d"
      for c in 'd' .. 'y':
        createDir(snaps / $c)
      check allocateSnapName(root) == "z"
      createDir(snaps / "z")
      check allocateSnapName(root) == "aa"
      createDir(snaps / "aa")
      check allocateSnapName(root) == "ab"
      # A reserved name is skipped without creating anything.
      check allocateSnapName(root, ["ab", "ac"]) == "ad"
      check not dirExists(snaps / "ab")

  test "allocation crosses the two-letter boundary to aaa":
    withRoot proc (root: string) =
      let snaps = root / ".3code" / "snaps"
      createDir(snaps)
      for c in 'a' .. 'z': createDir(snaps / $c)
      for x in 'a' .. 'z':
        for y in 'a' .. 'z':
          createDir(snaps / ($x & $y))
      check allocateSnapName(root) == "aaa"
      createDir(snaps / "aaa")
      check allocateSnapName(root) == "aab"

  test "case collisions and occupied entries are refused":
    withRoot proc (root: string) =
      let snaps = ensureCacheRoot(root, crSnaps)
      # Uppercase in, canonical out: the same entry either way.
      createDir(snaps / "foo")
      let upper = namedSnapEntry(root, "FOO")
      check upper.name == "foo"
      check upper.kind == sekReopen
      check upper.path == snaps / "foo"
      # A free name is a create, and its path does not exist yet.
      let fresh = namedSnapEntry(root, "Bar-2")
      check fresh.name == "bar-2"
      check fresh.kind == sekCreate
      check fresh.path == snaps / "bar-2"
      check not dirExists(fresh.path)
      # A directory spelled in another case is a collision, whichever
      # spelling the caller uses.
      createDir(snaps / "Baz")
      expect ValueError:
        discard namedSnapEntry(root, "baz")
      expect ValueError:
        discard namedSnapEntry(root, "Baz")
      # Auto allocation never hands out a case variant as free.
      createDir(snaps / "A")
      check allocateSnapName(root) == "b"
      # A non-directory entry is not a workspace.
      writeFile(snaps / "plain", "x")
      expect ValueError:
        discard namedSnapEntry(root, "plain")
      # A link where the workspace should be is refused.
      let outside = root / "outside"
      createDir(outside)
      let link = snaps / "linked"
      if not trySymlink(outside, link):
        skip()
        return
      defer: dropLink(link)
      expect ValueError:
        discard namedSnapEntry(root, "linked")

  test "only an explicit name may reopen an existing snap":
    withRoot proc (root: string) =
      let snaps = ensureCacheRoot(root, crSnaps)
      createDir(snaps / "a")
      # The bare entry allocates the lowest free name and never reopens.
      let bare = newSnapEntry(root)
      check bare.name == "b"
      check bare.kind == sekCreate
      # Nothing was created by resolving it, so a second bare entry
      # resolves to the same fresh name rather than reopening it.
      let again = newSnapEntry(root)
      check again.name == "b"
      check again.kind == sekCreate
      check not dirExists(snaps / "b")
      # The existing snap reopens only when named explicitly.
      let named = namedSnapEntry(root, "a")
      check named.name == "a"
      check named.kind == sekReopen
      check named.path == snaps / "a"

  test "direct entry is discovered from inside .3code/snaps/<name>":
    withRoot proc (root: string) =
      let snaps = ensureCacheRoot(root, crSnaps)
      let real = canonicalPath(root)
      let ws = snaps / "alpha"
      createDir(ws / ".3code")
      createDir(ws / "sub" / "deep")
      # From the workspace root itself.
      let atRoot = discoverSnapWorkspace(ws)
      check atRoot.found
      check atRoot.name == "alpha"
      check atRoot.root == real / ".3code" / "snaps" / "alpha"
      check atRoot.parent == real
      # From a subdirectory of the workspace.
      let nested = discoverSnapWorkspace(ws / "sub" / "deep")
      check nested.found
      check nested.name == "alpha"
      check nested.root == atRoot.root
      check nested.parent == real
      # The parent tree, the snaps directory and a missing path are not
      # workspaces.
      check not discoverSnapWorkspace(root).found
      check not discoverSnapWorkspace(snaps).found
      check not discoverSnapWorkspace(root / "missing").found
      check not discoverSnapWorkspace("").found
      # A workspace nested inside a workspace: the innermost wins and its
      # parent is the outer workspace.
      let inner = ws / ".3code" / "snaps" / "beta"
      createDir(inner)
      let innerRef = discoverSnapWorkspace(inner)
      check innerRef.found
      check innerRef.name == "beta"
      check innerRef.root == canonicalPath(inner)
      check innerRef.parent == canonicalPath(ws)
      check discoverSnapWorkspace(inner / ".3code").name == "beta"
      # The outer workspace still resolves to itself.
      check discoverSnapWorkspace(ws / "sub").name == "alpha"
      # A case-variant directory is found under its own spelling; the
      # canonical form then does not match and entry is a collision.
      createDir(snaps / "Gamma")
      let gamma = discoverSnapWorkspace(snaps / "Gamma")
      check gamma.found
      check gamma.name == "Gamma"
      check canonicalSnapName(gamma.name) != gamma.name
      expect ValueError:
        discard namedSnapEntry(gamma.parent, gamma.name)

# ---------------------------------------------------------------------------
# Workspace manifest
# ---------------------------------------------------------------------------

proc setupWorkspace(base, name: string): tuple[proj, ws: string, m: SnapManifest] =
  ## A parent tree with real ignore rules, a snap workspace beside it with
  ## a complete merge base, and the manifest that describes it.
  let proj = base / "proj"
  createDir(proj)
  writeFile(proj / ".gitignore", "*.log\n")
  createDir(proj / dirsettings.StoreDirName)
  writeFile(snapConfigPath(proj), "[ignore]\nexclude = *.tmp\n")
  writeFile(proj / "keep.txt", "parent\n")
  var pol = loadPolicy(proj)
  let ws = snapsDirFor(proj) / name
  createDir(ws / dirsettings.StoreDirName / BaseCaptureDirName)
  writeFile(baseCaptureDirFor(ws) / "keep.txt", "base\n")
  (proj, ws, SnapManifest(
    name: name,
    title: "Fix the parser",
    createdAt: "2026-05-12T10:11:12Z",
    parent: absoluteRoot(proj),
    policy: policyText(pol),
    baseRef: baseCaptureRel()))

proc rewriteManifest(ws: string; mutate: proc (n: JsonNode)) =
  ## Edit the manifest on disk the way a truncation or an older writer
  ## would leave it.
  let path = snapManifestPath(ws)
  var node = parseJson(readFile(path))
  mutate(node)
  writeFile(path, pretty(node))

suite "workspace manifest":
  test "timestamps round trip at second resolution in UTC":
    let stamp = "2026-05-12T10:11:12Z"
    check formatSnapTimestamp(parseSnapTimestamp(stamp)) == stamp
    let now = snapTimestampNow()
    check now.len == 20
    check now[^1] == 'Z'
    check formatSnapTimestamp(parseSnapTimestamp(now)) == now
    for bad in ["", "now", "2026-05-12 10:11:12", "2026-05-12T10:11:12",
                "2026-05-12T10:11:12+00:00", "2026-13-12T10:11:12Z",
                "2026-05-12T10:11:12.5Z", "abcdefghijklmnopqrst"]:
      expect ValueError:
        discard parseSnapTimestamp(bad)

  test "manifest round trips every field under the snap's own .3code":
    hermetic:
      withRoot proc (root: string) =
        let (proj, ws, m) = setupWorkspace(root, "alpha")
        writeSnapManifest(ws, m)
        let path = snapManifestPath(ws)
        check path == ws / ".3code" / "manifest.json"
        check fileExists(path)
        # Nothing beside it, and nothing in the parent's store: the
        # manifest belongs to the snap's own `.3code/`.
        check filesUnder(ws / ".3code") ==
          @["manifest.json", "snapshot/keep.txt"]
        check filesUnder(proj / ".3code") ==
          @["snap", "snaps/alpha/.3code/manifest.json",
            "snaps/alpha/.3code/snapshot/keep.txt"]
        let loaded = loadSnapManifest(ws)
        check loaded.name == "alpha"
        check loaded.title == "Fix the parser"
        check loaded.createdAt == "2026-05-12T10:11:12Z"
        check loaded.parent == absoluteRoot(proj)
        check loaded.baseRef == baseCaptureRel()
        check loaded.baseRef == ".3code/snapshot"
        check loaded.policy == m.policy
        # The persisted selection policy is the full resolved text: it
        # parses back into the same policy.
        var parsed = parsePolicyText(loaded.policy)
        check policyText(parsed) == loaded.policy
        # A whole workspace validates: manifest plus its merge base.
        let whole = validateSnapWorkspace(ws)
        check whole == loaded
        # Rewriting is idempotent and leaves no temp file behind.
        writeSnapManifest(ws, loaded)
        check loadSnapManifest(ws) == loaded
        check filesUnder(ws / ".3code") ==
          @["manifest.json", "snapshot/keep.txt"]

  test "a title round trips as free text, empty included":
    hermetic:
      withRoot proc (root: string) =
        var (proj, ws, m) = setupWorkspace(root, "alpha")
        for title in ["", "fix: \"quotes\" & \\slashes\\", "multi\nline\n"]:
          m.title = title
          writeSnapManifest(ws, m)
          check loadSnapManifest(ws).title == title

  test "the writer refuses a bad record and writes nothing":
    hermetic:
      withRoot proc (root: string) =
        var (proj, ws, m) = setupWorkspace(root, "alpha")
        let path = snapManifestPath(ws)
        var bad = m
        bad.name = "beta"  # does not match the directory
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.name = "Alpha"  # not canonical
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.createdAt = "yesterday"
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.parent = "relative/path"
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.parent = absoluteRoot(proj) & $DirSep & ".." & $DirSep & "proj"
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.parent = ""
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.baseRef = "elsewhere"
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.policy = "not a snapshot policy"
        expect ValueError:
          writeSnapManifest(ws, bad)
        bad = m
        bad.policy = ""
        expect ValueError:
          writeSnapManifest(ws, bad)
        check not fileExists(path)
        check filesUnder(ws / ".3code") == @["snapshot/keep.txt"]

  test "corrupt or incomplete metadata is an error, never a fallback":
    hermetic:
      withRoot proc (root: string) =
        let (proj, ws, m) = setupWorkspace(root, "alpha")
        let path = snapManifestPath(ws)
        # No manifest at all.
        expect ValueError:
          discard loadSnapManifest(ws)
        expect ValueError:
          discard validateSnapWorkspace(ws)
        writeSnapManifest(ws, m)
        check loadSnapManifest(ws) == m
        # Malformed JSON, non-object JSON, truncated text.
        writeFile(path, "{")
        expect ValueError:
          discard loadSnapManifest(ws)
        writeFile(path, "")
        expect ValueError:
          discard loadSnapManifest(ws)
        writeFile(path, "[]")
        expect ValueError:
          discard loadSnapManifest(ws)
        writeSnapManifest(ws, m)
        let full = readFile(path)
        writeFile(path, full[0 ..< full.len div 2])
        expect ValueError:
          discard loadSnapManifest(ws)
        # Every field is required: dropping any one is incomplete.
        for field in ["name", "title", "created_at", "parent", "policy",
                      "base_ref"]:
          writeSnapManifest(ws, m)
          let key = field
          rewriteManifest(ws) do (n: JsonNode):
            n.delete(key)
          expect ValueError:
            discard loadSnapManifest(ws)
        # A wrong type and an unknown field are both corrupt.
        writeSnapManifest(ws, m)
        rewriteManifest(ws) do (n: JsonNode):
          n["name"] = %5
        expect ValueError:
          discard loadSnapManifest(ws)
        rewriteManifest(ws) do (n: JsonNode):
          n["name"] = %"alpha"
          n["birth"] = %5
        expect ValueError:
          discard loadSnapManifest(ws)
        writeSnapManifest(ws, m)
        rewriteManifest(ws) do (n: JsonNode):
          n["birth"] = %5
        expect ValueError:
          discard loadSnapManifest(ws)
        # Bad field values: name, timestamp, parent, base reference,
        # policy — each one refused.
        for (key, val) in [("name", "beta"), ("name", "Alpha"),
                           ("created_at", "whenever"),
                           ("parent", "relative"),
                           ("parent", ""),
                           ("base_ref", "elsewhere"),
                           ("policy", "garbage")]:
          writeSnapManifest(ws, m)
          let k = key
          let v = val
          rewriteManifest(ws) do (n: JsonNode):
            n[k] = %v
          expect ValueError:
            discard loadSnapManifest(ws)
        # A manifest naming a different snap than its directory.
        let other = snapsDirFor(proj) / "beta"
        createDir(other / dirsettings.StoreDirName / BaseCaptureDirName)
        writeFile(other / dirsettings.StoreDirName / BaseCaptureDirName / "x",
                  "x")
        writeSnapManifest(ws, m)
        writeFile(snapManifestPath(other), readFile(path))
        expect ValueError:
          discard loadSnapManifest(other)

  test "a case-collided workspace directory is refused":
    hermetic:
      withRoot proc (root: string) =
        let (proj, ws, m) = setupWorkspace(root, "alpha")
        writeSnapManifest(ws, m)
        # A directory spelled `Alpha` holding a manifest that says `alpha`.
        let upper = snapsDirFor(proj) / "Alpha"
        createDir(upper / dirsettings.StoreDirName / BaseCaptureDirName)
        writeFile(snapManifestPath(upper), readFile(snapManifestPath(ws)))
        expect ValueError:
          discard loadSnapManifest(upper)
        expect ValueError:
          discard validateSnapWorkspace(upper)

  test "a workspace without its merge base is incomplete":
    hermetic:
      withRoot proc (root: string) =
        let (proj, ws, m) = setupWorkspace(root, "alpha")
        writeSnapManifest(ws, m)
        check validateSnapWorkspace(ws).name == "alpha"
        # The manifest still loads, the workspace does not validate.
        removeDir(baseCaptureDirFor(ws))
        check loadSnapManifest(ws).name == "alpha"
        expect ValueError:
          discard validateSnapWorkspace(ws)
        # A merge base redirected out of the tree is refused too.
        let outside = root / "outside"
        createDir(outside)
        let link = baseCaptureDirFor(ws)
        createDir(ws / dirsettings.StoreDirName)
        if not trySymlink(outside, link):
          skip()
          return
        defer: dropLink(link)
        expect ValueError:
          discard validateSnapWorkspace(ws)

  test "the base capture reference names the snap's own merge base":
    hermetic:
      withRoot proc (root: string) =
        let (proj, ws, m) = setupWorkspace(root, "alpha")
        check m.baseRef == baseCaptureRel()
        check baseCaptureDirFor(ws) == ws / ".3code" / "snapshot"
        writeSnapManifest(ws, m)
        let loaded = loadSnapManifest(ws)
        let base = resolveTarget(ws, loaded.baseRef)
        check base == canonicalPath(baseCaptureDirFor(ws))
        check fileExists(base / "keep.txt")
        # The manifest never points at the parent's tree.
        check not loaded.baseRef.contains(absoluteRoot(proj))

# ---------------------------------------------------------------------------
# Atomic create/open
# ---------------------------------------------------------------------------

suite "atomic create/open":
  test "create publishes a complete workspace whose work files are the base":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = snapsDirFor(projAbs)
        createDir(proj / "bin")
        writeFile(proj / "bin" / "run.sh", "#!/bin/sh\necho hi\n")
        when not defined(windows):
          setMode(proj / "bin" / "run.sh",
                  {fpUserRead, fpUserWrite, fpUserExec})
        let entry = namedSnapEntry(projAbs, "Alpha")
        check entry.kind == sekCreate
        check entry.explicit
        let res = openSnapWorkspace(projAbs, entry, title = "Fix the parser")
        check res.ok
        check res.created
        check not res.nameTaken
        check res.outcome == coComplete
        check res.name == "alpha"
        let ws = snaps / "alpha"
        check res.path == ws
        # Manifest, merge base and the work files copied out of the base.
        check filesUnder(ws) == @[
          ".3code/manifest.json",
          ".3code/snapshot/.gitignore",
          ".3code/snapshot/bin/run.sh",
          ".3code/snapshot/keep.txt",
          ".3code/snapshot/sub/deep.txt",
          ".gitignore",
          "bin/run.sh",
          "keep.txt",
          "sub/deep.txt"]
        # Work files are the captured base bytes, never a second read of
        # the parent and never a link to the base.
        check readFile(ws / "keep.txt") == "parent\n"
        check readFile(ws / "sub" / "deep.txt") == "deep\n"
        check readFile(baseCaptureDirFor(ws) / "keep.txt") == "parent\n"
        when not defined(windows):
          check getFileInfo(ws / "keep.txt").id.file !=
            getFileInfo(baseCaptureDirFor(ws) / "keep.txt").id.file
          check fpUserExec in getFilePermissions(ws / "bin" / "run.sh")
          check fpUserExec in
            getFilePermissions(baseCaptureDirFor(ws) / "bin" / "run.sh")
        # Ignored content and the store never enter the copy.
        check not fileExists(ws / "skip.log")
        check not fileExists(ws / "skip.tmp")
        check not dirExists(ws / ".3code" / "snaps")
        # No staging tree survives the publish.
        check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG", "alpha"]
        # The manifest governs the published tree.
        let m = validateSnapWorkspace(ws)
        check m.name == "alpha"
        check m.title == "Fix the parser"
        check m.parent == projAbs
        check m.baseRef == baseCaptureRel()
        check m.createdAt.len == 20
        # Editing the copy touches neither the base nor the parent.
        writeFile(ws / "keep.txt", "edited in snap\n")
        check readFile(baseCaptureDirFor(ws) / "keep.txt") == "parent\n"
        check readFile(projAbs / "keep.txt") == "parent\n"
        check not dirExists(projAbs / ".3code" / "snapshot")

  test "two competing auto-named creators publish different names":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = ensureCacheRoot(projAbs, crSnaps)
        # Both creators allocate before either publishes: same name.
        let first = newSnapEntry(projAbs)
        let second = newSnapEntry(projAbs)
        check first.name == "a"
        check second.name == "a"
        check first.kind == sekCreate
        check not first.explicit
        var s1 = stageSnapWorkspace(projAbs, first.name)
        var s2 = stageSnapWorkspace(projAbs, second.name)
        check s1.ok
        check s2.ok
        check s1.dir != s2.dir
        check s1.dir.parentDir == snaps
        check s1.dir.lastPathPart.startsWith(".")
        # A staged tree is never usable under a snap name: the name is
        # still free and the staging directory cannot be opened as one.
        check not dirExists(snaps / "a")
        let r = discoverSnapWorkspace(s1.dir)
        check r.found
        expect ValueError:
          discard openSnapWorkspace(projAbs,
            SnapEntry(name: r.name, path: r.root, kind: sekReopen,
                      explicit: true))
        # The first publisher wins the name.
        check publishStagedSnap(s1)
        check s1.dir.len == 0
        let firstFiles = filesUnder(snaps / "a")
        # The loser's publish collides and replaces nothing.
        check not publishStagedSnap(s2, "a")
        check s2.dir.len > 0
        check s2.name == "a"
        check filesUnder(snaps / "a") == firstFiles
        check validateSnapWorkspace(snaps / "a").name == "a"
        # It republishes under the next free name instead.
        let nextName = allocateSnapName(projAbs)
        check nextName == "b"
        check publishStagedSnap(s2, nextName)
        check s2.dir.len == 0
        check s2.name == "b"
        check validateSnapWorkspace(snaps / "a").name == "a"
        check validateSnapWorkspace(snaps / "b").name == "b"
        check filesUnder(snaps / "a") == firstFiles
        check readFile(snaps / "b" / "keep.txt") == "parent\n"
        # Only the two published workspaces (plus the cache markers).
        check snapEntries(snaps) ==
          @[".gitignore", "CACHEDIR.TAG", "a", "b"]

  test "an auto-named open steps to the next free name when one is taken":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = ensureCacheRoot(projAbs, crSnaps)
        let entry = newSnapEntry(projAbs)
        check entry.name == "a"
        # A competitor occupies "a" between allocation and publish; an
        # empty directory is an occupied entry too.
        createDir(snaps / "a")
        let res = openSnapWorkspace(projAbs, entry)
        check res.ok
        check res.created
        check not res.nameTaken
        check res.name == "b"
        check res.path == snaps / "b"
        check res.manifest.name == "b"
        check validateSnapWorkspace(snaps / "b").name == "b"
        # The occupied entry was not replaced or filled.
        check filesUnder(snaps / "a").len == 0
        check snapEntries(snaps) ==
          @[".gitignore", "CACHEDIR.TAG", "a", "b"]

  test "an explicit name taken concurrently is refused, never replaced":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = ensureCacheRoot(projAbs, crSnaps)
        # The name was free when the entry was resolved, then a competitor
        # published under it.
        let entry = namedSnapEntry(projAbs, "alpha")
        check entry.kind == sekCreate
        createDir(snaps / "alpha")
        let res = openSnapWorkspace(projAbs, entry)
        check not res.ok
        check not res.created
        check res.nameTaken
        check res.outcome == coIncomplete
        check res.name == "alpha"
        # Nothing was written into the taken entry and no staging tree or
        # second workspace is left behind.
        check filesUnder(snaps / "alpha").len == 0
        check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG", "alpha"]

  test "explicit reopen preserves edits and created_at":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = ensureCacheRoot(projAbs, crSnaps)
        let created = openSnapWorkspace(projAbs,
          namedSnapEntry(projAbs, "alpha"), title = "Fix the parser")
        check created.ok
        check created.created
        let ws = created.path
        # Pin the timestamp so preservation is checked exactly.
        var m = loadSnapManifest(ws)
        m.createdAt = "2026-05-12T10:11:12Z"
        writeSnapManifest(ws, m)
        # Edit the snap the way a session does.
        writeFile(ws / "keep.txt", "edited in snap\n")
        writeFile(ws / "new.txt", "added in snap\n")
        removeFile(ws / "sub" / "deep.txt")
        # The parent moves on at the same time.
        writeFile(projAbs / "keep.txt", "edited in parent\n")
        let entry = namedSnapEntry(projAbs, "ALPHA")
        check entry.kind == sekReopen
        check entry.explicit
        let reopened = openSnapWorkspace(projAbs, entry,
                                         title = "different title")
        check reopened.ok
        check not reopened.created
        check not reopened.nameTaken
        check reopened.name == "alpha"
        check reopened.path == ws
        check reopened.manifest.createdAt == "2026-05-12T10:11:12Z"
        check reopened.manifest.title == "Fix the parser"
        # The edits survive the reopen untouched.
        check readFile(ws / "keep.txt") == "edited in snap\n"
        check readFile(ws / "new.txt") == "added in snap\n"
        check not fileExists(ws / "sub" / "deep.txt")
        # The merge base still holds the captured before-bytes: not the
        # snap's edits and not the parent's later edit.
        check readFile(baseCaptureDirFor(ws) / "keep.txt") == "parent\n"
        check readFile(baseCaptureDirFor(ws) / "sub" / "deep.txt") == "deep\n"
        # No second workspace and no staging tree was created.
        check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG", "alpha"]

  test "reopening an incomplete or corrupt snap is refused, never recreated":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = ensureCacheRoot(projAbs, crSnaps)
        # A directory that only looks like a snap: no manifest, no base.
        createDir(snaps / "half")
        let half = namedSnapEntry(projAbs, "half")
        check half.kind == sekReopen
        expect ValueError:
          discard openSnapWorkspace(projAbs, half)
        check filesUnder(snaps / "half").len == 0
        # A created workspace whose merge base went missing.
        let ws = openSnapWorkspace(projAbs,
          namedSnapEntry(projAbs, "alpha")).path
        removeDir(baseCaptureDirFor(ws))
        expect ValueError:
          discard openSnapWorkspace(projAbs, namedSnapEntry(projAbs, "alpha"))
        # Corrupt metadata is an error, never a silent re-create.
        writeFile(snapManifestPath(ws), "{\"name\":\"alpha\"}\n")
        expect ValueError:
          discard openSnapWorkspace(projAbs, namedSnapEntry(projAbs, "alpha"))
        # A reopen entry that points outside this root's snaps is refused.
        let elsewhere = root / "elsewhere"
        createDir(elsewhere)
        expect ValueError:
          discard openSnapWorkspace(projAbs,
            SnapEntry(name: "alpha", path: elsewhere, kind: sekReopen,
                      explicit: true))
        check snapEntries(snaps) ==
          @[".gitignore", "CACHEDIR.TAG", "alpha", "half"]

  test "a failed capture leaves no usable partial snap":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let snaps = snapsDirFor(projAbs)
        defer:
          cancelAfter = -1
          cancelCalls = 0
        # Cancelled mid-capture: nothing is published, nothing staged.
        cancelAfter = 3
        cancelCalls = 0
        let cancelled = openSnapWorkspace(projAbs,
          namedSnapEntry(projAbs, "alpha"), cancelled = countingCancel)
        check cancelCalls > 0
        check not cancelled.ok
        check not cancelled.created
        check cancelled.outcome == coCancelled
        check not dirExists(snaps / "alpha")
        check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG"]
        # Cancelled before the walk even starts: same clean answer.
        cancelAfter = 0
        cancelCalls = 0
        let early = openSnapWorkspace(projAbs,
          namedSnapEntry(projAbs, "alpha"), cancelled = countingCancel)
        check not early.ok
        check early.outcome == coCancelled
        check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG"]
        # A source file that cannot be read fails the whole create.
        cancelAfter = -1
        when defined(posix):
          if geteuid() != 0:
            writeFile(proj / "secret.txt", "nope\n")
            try:
              setMode(proj / "secret.txt", {})
            except CatchableError: discard
            defer:
              try: setMode(proj / "secret.txt", {fpUserRead, fpUserWrite})
              except CatchableError: discard
            if not readable(proj / "secret.txt"):
              let failed = openSnapWorkspace(projAbs,
                namedSnapEntry(projAbs, "alpha"))
              check not failed.ok
              check failed.outcome == coIncomplete
              check not dirExists(snaps / "alpha")
              check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG"]
              # Once the file is readable again the create succeeds: the
              # failure left nothing behind that blocks it.
              try: setMode(proj / "secret.txt", {fpUserRead, fpUserWrite})
              except CatchableError: discard
              let ok = openSnapWorkspace(projAbs,
                namedSnapEntry(projAbs, "alpha"))
              check ok.ok
              check validateSnapWorkspace(snaps / "alpha").name == "alpha"

  test "publishing never replaces any existing entry":
    withRoot proc (root: string) =
      createDir(root / "src")
      writeFile(root / "src" / "f.txt", "x\n")
      # A plain file at the target name.
      writeFile(root / "f", "not a dir\n")
      check not publishDirNoReplace(root / "src", root / "f")
      check readFile(root / "f") == "not a dir\n"
      check fileExists(root / "src" / "f.txt")
      # A populated directory.
      createDir(root / "full")
      writeFile(root / "full" / "keep.txt", "keep\n")
      check not publishDirNoReplace(root / "src", root / "full")
      check readFile(root / "full" / "keep.txt") == "keep\n"
      check fileExists(root / "src" / "f.txt")
      # An existing empty directory: nothing is swapped into it.
      createDir(root / "empty")
      check not publishDirNoReplace(root / "src", root / "empty")
      check not fileExists(root / "empty" / "f.txt")
      # A dangling link at the target name.
      if not trySymlink(root / "nowhere", root / "link"):
        skip()
        return
      defer: dropLink(root / "link")
      check not publishDirNoReplace(root / "src", root / "link")
      check symlinkExists(root / "link")
      check fileExists(root / "src" / "f.txt")
      # Only a free name publishes, and the source moves.
      check publishDirNoReplace(root / "src", root / "moved")
      check fileExists(root / "moved" / "f.txt")
      check not dirExists(root / "src")

  test "a goal armed inside a created snap never damages the merge base":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        let res = openSnapWorkspace(projAbs,
          namedSnapEntry(projAbs, "alpha"))
        check res.ok
        let ws = res.path
        let baseFile = baseCaptureDirFor(ws) / "keep.txt"
        check readFile(baseFile) == "parent\n"
        # Arm a goal inside the snap copy, the way goal mode does.
        let cache = freshCache()
        check armManifest(cache, ws)
        check cache.manifestArmed
        # The goal baseline is the goal store's own directory...
        check goalBaselineDirFor(ws) == ws / ".3code" / "goal" / "baseline"
        check readFile(goalBaselineDirFor(ws) / "keep.txt") == "parent\n"
        # ...and the merge base is untouched: same bytes, no goal store
        # inside it, still a valid workspace.
        check readFile(baseFile) == "parent\n"
        check filesUnder(baseCaptureDirFor(ws)) ==
          @[".gitignore", "keep.txt", "sub/deep.txt"]
        check validateSnapWorkspace(ws).name == "alpha"
        # A shell edit folds against the goal baseline, not the base.
        # The replacement is a different length on purpose: the manifest
        # signature is (mtime, size, inode), and a same-size rewrite
        # inside the arm's clock tick is indistinguishable from the arm
        # on a filesystem with coarse (jiffy) mtime granularity.
        writeFile(ws / "keep.txt", "edited by the snap shell\n")
        foldManifest(cache)
        check cache.changes[ws / "keep.txt"].before == "parent\n"
        check readFile(baseFile) == "parent\n"
        # Disarm cleanup owns only goal/baseline/.
        syncManifest(cache, ws, "", false)
        check not dirExists(goalBaselineDirFor(ws))
        check readFile(baseFile) == "parent\n"
        check validateSnapWorkspace(ws).name == "alpha"


suite "pending snap selection":
  proc feedAll(chunks: openArray[string]): tuple[visible: string;
      name, title: string; tagSeen, malformed: bool] =
    var p = SnapTagParser()
    for c in chunks:
      result.visible.add p.feed(c)
    result.visible.add p.finish()
    result.name = p.name
    result.title = p.title
    result.tagSeen = p.tagSeen
    result.malformed = p.malformed

  test "the control tag is stripped at every chunk split point":
    let reply = "<snap name=\"alpha\" title=\"first cut\" />\n\nHello world\n"
    const Want = "\n\nHello world\n"
    let whole = parseSnapReply(reply)
    check whole.visible == Want
    check whole.name == "alpha"
    check whole.title == "first cut"
    check whole.tagSeen
    check not whole.malformed
    # Every two-chunk split, and a byte-at-a-time stream, show and store
    # exactly the same text and the same name.
    for cut in 0 .. reply.len:
      let r = feedAll([reply[0 ..< cut], reply[cut .. ^1]])
      check r.visible == Want
      check r.name == "alpha"
      check r.title == "first cut"
      check r.tagSeen
      check not r.malformed
    var singles: seq[string]
    for ch in reply: singles.add $ch
    let oneByOne = feedAll(singles)
    check oneByOne.visible == Want
    check oneByOne.name == "alpha"
    check oneByOne.title == "first cut"

  test "a tag anywhere in the reply is suppressed, the first one wins":
    let mid = parseSnapReply("Sure, setting up.\n" &
      "<snap name=\"alpha\" title=\"mid reply\" />\nworking")
    check mid.visible == "Sure, setting up.\n\nworking"
    check mid.name == "alpha"
    check mid.title == "mid reply"
    check mid.tagSeen
    # A late duplicate is dropped too, and never renames the workspace.
    let dup = parseSnapReply(
      "<snap name=\"one\" title=\"first\" />x" &
      "<snap name=\"two\" title=\"late\" />y")
    check dup.visible == "xy"
    check dup.name == "one"
    check dup.title == "first"
    check dup.tagSeen
    # The self-closing slash is not required.
    let bare = parseSnapReply("<snap name=\"plain\" title=\"t\">text")
    check bare.visible == "text"
    check bare.name == "plain"
    check bare.tagSeen
    # A `>` or `/` inside a quoted attribute belongs to the value.
    let quoted = parseSnapReply(
      "<snap name=\"q\" title=\"a > b/ c\" />rest")
    check quoted.visible == "rest"
    check quoted.name == "q"
    check quoted.title == "a > b/ c"
    check quoted.tagSeen

  test "ordinary text is preserved exactly when no tag is present":
    for text in ["", "plain reply", "line1\nline2\n", "a < b and c > d",
                 "use <snapshot> tags", "compare <snapx> too",
                 "trailing <sn", "ends with <"]:
      let r = parseSnapReply(text)
      check r.visible == text
    # A held opener that never became a tag is handed back at stream close.
    var p = SnapTagParser()
    check p.feed("plain <sn") == "plain "
    check p.finish() == "<sn"
    check not p.tagSeen

  test "a malformed tag is dropped and reports itself at stream close":
    for bad in ["<snap name=\"\" />", "<snap title=\"only\" />",
                "<snap name=alpha />", "<snap name=\"x\" junk />"]:
      let r = parseSnapReply(bad & " after")
      check r.visible == " after"
      check not r.tagSeen
      check r.malformed
    # An unterminated candidate never reaches the display as text.
    let cut = parseSnapReply("Hello <snap name=\"a\" title=\"unfinished")
    check cut.visible == "Hello "
    check not cut.tagSeen
    check cut.malformed
    # A tag split across chunks but complete at close parses normally.
    var p = SnapTagParser()
    check p.feed("<snap name=\"sp") == ""
    check p.feed("lit\" title=\"t\" />") == ""
    check p.tagSeen
    check p.name == "split"
    check p.finish() == ""

  test "unsafe or occupied names fall back to the lowest free auto name":
    withRoot proc (root: string) =
      let proj = absoluteRoot(root)
      # Unsafe spellings never become a workspace name: each one falls
      # back to the lowest free auto name.
      for bad in ["..", "a/b", "con", "nul", "-lead", "trail-", "sp ace",
                  "AAAAAAAAAAAAAAAAAAAAA", "caf\u00e9"]:
        let c = chooseSnapName(proj, bad)
        check c.ok
        check c.name == "a"
        check not c.explicit
        check c.rejected.len > 0
      # A safe, free name is taken as proposed (canonicalized).
      let fresh = chooseSnapName(proj, "Fresh-One")
      check fresh.ok
      check fresh.name == "fresh-one"
      check fresh.explicit
      check fresh.rejected == ""
      # An occupied name is refused, never reopened by the bare path.
      createDir(snapsDirFor(proj) / "a")
      createDir(snapsDirFor(proj) / "fresh-one")
      let occupied = chooseSnapName(proj, "a")
      check occupied.ok
      check occupied.name == "b"
      check not occupied.explicit
      check "already exists" in occupied.rejected
      let taken = chooseSnapName(proj, "fresh-one")
      check taken.ok
      check taken.name == "b"
      check "already exists" in taken.rejected
      # A case-collided entry is refused the same way.
      createDir(snapsDirFor(proj) / "Mixed")
      let collided = chooseSnapName(proj, "mixed")
      check collided.ok
      check collided.name == "b"
      check "collides by case" in collided.rejected
      # The fallback steps past every occupied auto name.
      createDir(snapsDirFor(proj) / "b")
      let stepped = chooseSnapName(proj, "a")
      check stepped.name == "c"

  test "the pending state asks for one tag on Turn 1 only":
    hermetic:
      withRoot proc (root: string) =
        let proj = absoluteRoot(root)
        beginPendingSnap(proj, honourGitignore = false,
                         alternateIgnoreFile = "alt.ignore")
        check pendingSnapActive()
        check pendingSnapArmed()
        check pendingSnapParent() == proj
        check not pendingSnapHonourGitignore()
        check pendingSnapAlternateIgnoreFile() == "alt.ignore"
        let note = pendingSnapInstruction()
        check note.len > 0
        check "<snap name=" in note
        # The display filter holds the tag back across a chunk split.
        resetPendingSnapDisplay()
        check filterPendingSnapDelta("<snap na") == ""
        check filterPendingSnapDelta("me=\"beta\" title=\"t\" />Hi") == "Hi"
        check flushPendingSnapStream() == ""
        # Turn 1's reply commits exactly one name and spends the pending
        # state; the tag is gone from the text.
        let sel = applyPendingSnapReply(
          "<snap name=\"beta\" title=\"the title\" />Hi")
        check sel.visible == "Hi"
        check sel.tagSeen
        check sel.title == "the title"
        check sel.choice.ok
        check sel.choice.name == "beta"
        check sel.choice.explicit
        markPendingSnapEntered("beta", "the title", snapsDirFor(proj) / "beta")
        check not pendingSnapActive()
        check pendingSnapArmed()
        check pendingSnapName() == "beta"
        check pendingSnapPath() == snapsDirFor(proj) / "beta"
        check pendingSnapInstruction() == ""
        # After commit nothing is suppressed and nothing is parsed again:
        # a later tag-shaped reply stays ordinary text.
        check filterPendingSnapDelta("<snap name=\"later\" />") ==
          "<snap name=\"later\" />"
        let after = applyPendingSnapReply("<snap name=\"later\" />still text")
        check after.visible == "<snap name=\"later\" />still text"
        check not after.tagSeen
        check not after.choice.ok

  test "a missing tag falls back to the lowest free auto name":
    hermetic:
      withRoot proc (root: string) =
        let proj = absoluteRoot(root)
        createDir(snapsDirFor(proj) / "a")
        beginPendingSnap(proj)
        let none = applyPendingSnapReply("no control tag at all")
        check none.visible == "no control tag at all"
        check not none.tagSeen
        check none.title == ""
        check none.choice.ok
        check none.choice.name == "b"
        check not none.choice.explicit
        abortPendingSnap()
        check not pendingSnapActive()
        check not pendingSnapArmed()
        check pendingSnapInstruction() == ""
        # A malformed tag at close falls back the same way.
        beginPendingSnap(proj)
        let broken = applyPendingSnapReply("<snap name=\"\" />text")
        check broken.visible == "text"
        check broken.malformed
        check broken.choice.ok
        check broken.choice.name == "b"
        check not broken.choice.explicit
        abortPendingSnap()

  test "the Turn-1 instruction rides the system prompt until the name lands":
    hermetic:
      withRoot proc (root: string) =
        let proj = absoluteRoot(root)
        let prof = Profile(name: "stub", family: "glm", model: "stub-model")
        # No pending snap: the prompt is the plain profile prompt.
        let plain = buildSystemPrompt(prof)
        check pendingSnapInstruction() == ""
        beginPendingSnap(proj)
        let armed = buildSystemPrompt(prof)
        check armed.len > plain.len
        check armed.startsWith(plain)
        check "<snap name=" in armed
        # Turn 1 names the workspace: the instruction leaves the system
        # prompt (Turn 1 only) while everything else stays byte-identical.
        var messages = %*[{"role": "system", "content": armed}]
        var state = PromptState()
        state.system = messages[0]
        discard applyPendingSnapReply("<snap name=\"alpha\" title=\"t\" />hi")
        markPendingSnapEntered("alpha", "t", snapsDirFor(proj) / "alpha")
        dropPendingSnapPrompt(messages, prof, state)
        let settled = messages[0]{"content"}.getStr("")
        check settled == plain
        check "<snap name=" notin settled
        check state.system == messages[0]

  test "a cancelled creation leaves the session in the parent":
    hermetic:
      withRoot proc (root: string) =
        let proj = root / "proj"
        setupProject(proj)
        let projAbs = absoluteRoot(proj)
        var session = Session(cwd: projAbs, savePath: "")
        cancelAfter = 2
        cancelCalls = 0
        defer: cancelAfter = -1
        let res = createSnapForSession(session, projAbs, "alpha", "t",
                                       true, cancelled = countingCancel)
        check not res.ok
        check "cancelled" in res.error
        check res.path == ""
        check session.cwd == projAbs
        check not dirExists(snapsDirFor(projAbs) / "alpha")
        check snapEntries(snapsDirFor(projAbs)) ==
          @[".gitignore", "CACHEDIR.TAG"]


suite "first-turn dispatch gate":
  let nl = $char(10)

  test "early shell and file-write calls run once inside the created snap":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let home = root / "home"
      createDir(proj)
      createDir(proj / dirsettings.StoreDirName)
      let projAbs = absoluteRoot(proj)
      let sentinel = "parent-sentinel" & nl
      writeFile(proj / "parent_sentinel.txt", sentinel)
      let cmd = "echo \"$(cat ../../../parent_sentinel.txt)\" " &
        ">> parent_view.log; echo shell >> parent_sentinel.txt; " &
        "echo first >> exec.log"
      let helloBody = "hello" & nl
      let responses = %*[
        {"role": "assistant",
         "content": "<snap name=\"alpha\" title=\"gate test\" /> working",
         "tool_calls": [
           stubToolCall("c1", "bash", %*{"command": cmd}),
           stubToolCall("c2", "write",
             %*{"path": "written.txt", "body": helloBody})]},
        {"role": "assistant", "content": "done"}]
      let r = runStub(proj, home, responses)
      check r.code == 0
      let ws = snapsDirFor(projAbs) / "alpha"
      check dirExists(ws)
      let m = loadSnapManifest(ws)
      check m.name == "alpha"
      check m.title == "gate test"
      check m.parent == projAbs
      # The parent sentinel is byte-identical throughout; the shell
      # mutation landed only in the copy.
      check readFile(proj / "parent_sentinel.txt") == sentinel
      check readFile(ws / "parent_sentinel.txt") == sentinel & "shell" & nl
      check readFile(ws / "exec.log") == "first" & nl
      check readFile(ws / "written.txt") == "hello" & nl
      check readFile(ws / "parent_view.log") == sentinel
      check not fileExists(proj / "exec.log")
      check not fileExists(proj / "written.txt")
      check not fileExists(proj / "parent_view.log")

  test "multiple tool-only rounds execute in order and exactly once":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let home = root / "home"
      createDir(proj)
      createDir(proj / dirsettings.StoreDirName)
      let projAbs = absoluteRoot(proj)
      let sentinel = "parent-sentinel" & nl
      writeFile(proj / "parent_sentinel.txt", sentinel)
      let fourBody = "four" & nl
      let responses = %*[
        {"role": "assistant", "content": newJNull(),
         "tool_calls": [
           stubToolCall("c1", "bash",
             %*{"command": "echo one >> order.log"}),
           stubToolCall("c2", "bash",
             %*{"command": "echo two >> order.log"})]},
        {"role": "assistant", "content": newJNull(),
         "tool_calls": [
           stubToolCall("c3", "bash",
             %*{"command": "echo three >> order.log"}),
           stubToolCall("c4", "write",
             %*{"path": "note.txt", "body": fourBody})]},
        {"role": "assistant", "content": "done"}]
      let r = runStub(proj, home, responses,
                      @["-x", "snap", "--", "tool only"])
      check r.code == 0
      # No tag: the fallback auto name is the lowest free one (`a`).
      let snaps = snapsDirFor(projAbs)
      check snapEntries(snaps) == @[".gitignore", "CACHEDIR.TAG", "a"]
      let ws = snaps / "a"
      check loadSnapManifest(ws).title == ""
      check readFile(ws / "order.log") == "one" & nl & "two" & nl & "three" & nl
      check readFile(ws / "note.txt") == "four" & nl
      check readFile(proj / "parent_sentinel.txt") == sentinel
      check not fileExists(proj / "order.log")
      check not fileExists(proj / "note.txt")

  test "a cancelled first turn discards the queued calls":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let home = root / "home"
      createDir(proj)
      createDir(proj / dirsettings.StoreDirName)
      let projAbs = absoluteRoot(proj)
      let sentinel = "parent-sentinel" & nl
      writeFile(proj / "parent_sentinel.txt", sentinel)
      let nopeBody = "nope" & nl
      let responses = %*[
        {"role": "assistant", "content": "<snap name=\"alpha\" />",
         "spuriousInterrupt": true,
         "tool_calls": [
           stubToolCall("c1", "bash",
             %*{"command": "echo nope >> exec.log"}),
           stubToolCall("c2", "write",
             %*{"path": "written.txt", "body": nopeBody})]}]
      let r = runStub(proj, home, responses)
      check "interrupted by user" in r.outp
      check not dirExists(snapsDirFor(projAbs))
      check readFile(proj / "parent_sentinel.txt") == sentinel
      check not fileExists(proj / "exec.log")
      check not fileExists(proj / "written.txt")

  test "a creation failure surfaces the error and discards the calls":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let home = root / "home"
      let outside = root / "outside"
      createDir(proj)
      createDir(proj / dirsettings.StoreDirName)
      createDir(outside)
      let projAbs = absoluteRoot(proj)
      if not trySymlink(outside, proj / ".3code" / "snaps"):
        skip()
        return
      let sentinel = "parent-sentinel" & nl
      writeFile(proj / "parent_sentinel.txt", sentinel)
      let nopeBody = "nope" & nl
      let responses = %*[
        {"role": "assistant", "content": "<snap name=\"alpha\" />",
         "tool_calls": [
           stubToolCall("c1", "bash",
             %*{"command": "echo nope >> exec.log"}),
           stubToolCall("c2", "write",
             %*{"path": "written.txt", "body": nopeBody})]}]
      let r = runStub(proj, home, responses)
      check "snap: cache root redirects" in r.outp
      check readFile(proj / "parent_sentinel.txt") == sentinel
      check not fileExists(proj / "exec.log")
      check not fileExists(proj / "written.txt")
      check snapEntries(outside).len == 0
      check symlinkExists(proj / ".3code" / "snaps")

  test "a provider failure on the first turn starts no tool and no snap":
    withRoot proc (root: string) =
      let proj = root / "proj"
      let home = root / "home"
      createDir(proj)
      createDir(proj / dirsettings.StoreDirName)
      let projAbs = absoluteRoot(proj)
      let sentinel = "parent-sentinel" & nl
      writeFile(proj / "parent_sentinel.txt", sentinel)
      let nopeBody = "nope" & nl
      let responses = %*[
        {"role": "assistant", "content": "<snap name=\"alpha\" />",
         "failure": "401", "delayMs": 0,
         "tool_calls": [
           stubToolCall("c1", "bash",
             %*{"command": "echo nope >> exec.log"}),
           stubToolCall("c2", "write",
             %*{"path": "written.txt", "body": nopeBody})]}]
      discard runStub(proj, home, responses)
      check not dirExists(snapsDirFor(projAbs))
      check readFile(proj / "parent_sentinel.txt") == sentinel
      check not fileExists(proj / "exec.log")
      check not fileExists(proj / "written.txt")


# ---------------------------------------------------------------------------
# Snapshot retirement (:snap drop; shared path for :snap apply)
# ---------------------------------------------------------------------------

var removeFaultArmed {.threadvar.}: bool

proc failRemoveOnce(path: string) {.gcsafe, raises: [CatchableError].} =
  if removeFaultArmed:
    raise newException(IOError, "simulated removal failure for " & path)

proc fileTreeBytes(dir: string; skipPrefixes: openArray[string] = []):
    seq[(string, string)] =
  ## Every regular file under `dir` as (relative path, bytes), sorted,
  ## skipping entries under any `skipPrefixes` root-relative prefix.
  for p in walkDirRec(dir, yieldFilter = {pcFile}, checkDir = false,
                      skipSpecial = true):
    let rel = relativePath(p, dir).replace('\\', '/')
    var skipped = false
    for s in skipPrefixes:
      if rel == s or rel.startsWith(s & "/"):
        skipped = true
        break
    if not skipped:
      result.add (rel, readFile(p))
  result.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))

suite "snapshot retirement (:snap drop)":
  let nl = $char(10)
  var savedCwd, savedXdg, savedCfg, savedTmp, oldGlobalIgnore: string
  var root, proj, ignoreDir: string
  var settingsBefore: SettingsSnapshot
  var seed = 0

  setup:
    savedCwd = getCurrentDir()
    savedXdg = getEnv("XDG_DATA_HOME")
    savedCfg = getEnv("XDG_CONFIG_HOME")
    savedTmp = getEnv("TMPDIR")
    oldGlobalIgnore = globalIgnoreFile
    inc seed
    root = canonicalPath(createTempDir("snap-retire-", ""))
    proj = root / "proj"
    createDir(proj)
    createDir(root / "tmp")
    ignoreDir = createTempDir("snap-retire-ignore-", "")
    writeFile(ignoreDir / "nimignore", "")
    globalIgnoreFile = ignoreDir / "nimignore"
    putEnv("XDG_DATA_HOME", root / "data")
    putEnv("XDG_CONFIG_HOME", root / "cfg")
    putEnv("TMPDIR", root / "tmp")
    settingsBefore = snapshotSettings()
    setCurrentDir(proj)

  teardown:
    removeFaultArmed = false
    snapRemoveFaultHook = nil
    globalIgnoreFile = oldGlobalIgnore
    restoreSettings(settingsBefore)
    try: setCurrentDir(savedCwd) except CatchableError: discard
    releaseActiveDirLock()
    releaseActiveSessionLock()
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: delEnv("XDG_DATA_HOME")
    if savedCfg.len > 0: putEnv("XDG_CONFIG_HOME", savedCfg)
    else: delEnv("XDG_CONFIG_HOME")
    if savedTmp.len > 0: putEnv("TMPDIR", savedTmp)
    else: delEnv("TMPDIR")
    try: removeDir(ignoreDir) except CatchableError: discard
    try: removeDir(root) except CatchableError: discard

  proc freshSession(): Session =
    let sp = newSessionPath()
    writeFile(sp, "saved conversation\n")
    Session(savePath: sp, cwd: absoluteRoot(proj))

  proc enterSnap(sess: var Session; name: string): string =
    acquireDirLock(absoluteRoot(proj), sess.savePath)
    let res = enterNamedSnap(absoluteRoot(proj), name)
    doAssert res.ok
    let t = switchCwd(sess, res.path)
    doAssert t.ok
    res.path

  test "retirement verifies ownership and parent identity":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    # Not inside a snapshot: nothing to retire.
    expect ValueError:
      discard retireTargetFor(projAbs)
    let created = enterNamedSnap(projAbs, "alpha")
    check created.ok and created.created
    let snapPath = created.path
    # Ownership/identity hold for the fresh workspace.
    let target = retireTargetFor(snapPath)
    check target.ws == snapPath
    check target.parent == projAbs
    check target.name == "alpha"
    check target.manifest.name == "alpha"
    # A manifest whose parent identity names another tree is refused.
    let other = root / "other"
    createDir(other)
    rewriteManifest(snapPath, proc (n: JsonNode) =
      n["parent"] = %canonicalPath(other))
    expect ValueError:
      discard retireTargetFor(snapPath)
    # Never removed while unowned/mismatched.
    check dirExists(snapPath)
    # Restoring the true parent re-enables the validated target.
    rewriteManifest(snapPath, proc (n: JsonNode) =
      n["parent"] = %projAbs)
    check retireTargetFor(snapPath).name == "alpha"

  test "drop leaves the parent byte-identical and an unrelated sibling intact":
    setupProject(proj)
    writeFile(proj / "parent_sentinel.txt", "parent-original" & nl)
    let projAbs = absoluteRoot(proj)
    # Sibling beta exists with its own edits, manifest and merge base.
    let beta = enterNamedSnap(projAbs, "beta")
    check beta.ok
    writeFile(beta.path / "beta_edit.txt", "beta-only" & nl)
    let betaManifest = readFile(snapManifestPath(beta.path))
    let betaBefore = fileTreeBytes(beta.path)
    var sess = freshSession()
    let alphaPath = enterSnap(sess, "alpha")
    writeFile(alphaPath / "alpha_edit.txt", "alpha-only" & nl)
    writeFile(alphaPath / "keep.txt", "edited in alpha" & nl)
    # Seed cached-file state inside and outside the workspace: retirement
    # closes workspace handles and drops only signatures under the tree.
    var rc = ReadCache(state: initTable[string, (times.Time, int)]())
    rc.state[alphaPath / "keep.txt"] = (times.Time(), 1)
    rc.state[projAbs / "keep.txt"] = (times.Time(), 2)
    sess.readCache = rc
    let savePathBefore = sess.savePath
    let savedBytes = readFile(sess.savePath)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    let r = retireSnapForSession(sess, getCurrentDir(), parentLockWaitMs = 100)
    check r.ok
    check r.movedOut
    check r.removed
    check not r.stayedInSnap
    check r.retained.len == 0
    check r.name == "alpha"
    check r.parent == projAbs
    # Session continuity: same chat file, same directory state.
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check sess.savePath == savePathBefore
    check readFile(sess.savePath) == savedBytes
    # Only the validated workspace directory is gone; the sibling is whole.
    check not dirExists(alphaPath)
    check dirExists(beta.path)
    check fileTreeBytes(beta.path) == betaBefore
    check readFile(snapManifestPath(beta.path)) == betaManifest
    check validateSnapWorkspace(beta.path).name == "beta"
    # Parent content is byte-identical (the cache-root markers stay).
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check readFile(proj / "parent_sentinel.txt") == "parent-original" & nl
    check not fileExists(proj / "alpha_edit.txt")
    check fileExists(proj / ".3code" / "snaps" / ".gitignore")
    check fileExists(proj / ".3code" / "snaps" / "CACHEDIR.TAG")
    # Workspace handles closed; the parent lock is the one now held.
    check not hasKey(sess.readCache.state, alphaPath / "keep.txt")
    check hasKey(sess.readCache.state, projAbs / "keep.txt")
    check not probeOsLockHeld(dirLockPathFor(alphaPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))

  test "a busy parent keeps the session safely in the snapshot":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    let snapPath = enterSnap(sess, "alpha")
    writeFile(snapPath / "work.txt", "unapplied work" & nl)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    let snapBefore = fileTreeBytes(snapPath)
    # A second holder owns the parent directory lock: a same-process
    # acquireDirLock is an independent OS lock, exactly like another
    # process holding it.
    acquireDirLock(projAbs, sess.savePath)
    let r = retireSnapForSession(sess, getCurrentDir(), parentLockWaitMs = 80)
    check not r.ok
    check not r.movedOut
    check not r.removed
    check r.stayedInSnap
    check r.retained.len == 0
    check "parent directory is busy" in r.error
    # Still safely in the snapshot: cwd, session, lock, files intact.
    check sess.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    check dirExists(snapPath)
    check fileTreeBytes(snapPath) == snapBefore
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    # Once the parent lock frees, the same retirement succeeds.
    releaseDirLock(projAbs)
    let retry = retireSnapForSession(sess, getCurrentDir(),
                                     parentLockWaitMs = 200)
    check retry.ok and retry.removed and retry.movedOut
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check not dirExists(snapPath)
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))

  test "a live session-owned child process is stopped and reaped":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    let snapPath = enterSnap(sess, "alpha")
    let pidFile = root / "child.pid"
    when defined(windows):
      let cmd = "powershell -NoProfile -NonInteractive -Command " &
        "'$PID | Set-Content -Encoding ascii \"" & pidFile &
        "\"; Start-Sleep -Seconds 60' </dev/null >/dev/null 2>&1 &"
      let (_, code, _) = runStreamingBash(Action(kind: akBash, body: cmd),
                                          nil, nil)
      check code == 0
      for _ in 0..<100:
        if fileExists(pidFile) and readFile(pidFile).strip.len > 0: break
        sleep(50)
      check fileExists(pidFile)
    else:
      let (_, code, _) = runStreamingBash(
        Action(kind: akBash, body:
          "sleep 60 </dev/null >/dev/null 2>&1 & echo $! > " &
          quoteShell(pidFile)), nil, nil)
      check code == 0
      check fileExists(pidFile)
    let childPid = parseInt(readFile(pidFile).strip)
    check childPid > 0
    check pidAlive(childPid)
    defer:
      if pidAlive(childPid):
        when defined(windows):
          discard execCmdEx("taskkill /F /T /PID " & $childPid,
                            options = {poStdErrToStdOut})
        else:
          discard posix.kill(Pid(childPid), SIGKILL)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    let r = retireSnapForSession(sess, getCurrentDir(),
                                 parentLockWaitMs = 100)
    check r.ok
    check r.removed
    check r.stoppedChildren >= 1
    check not pidAlive(childPid)
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "the :snap drop UI path returns the conversation and refuses a busy parent":
    setupProject(proj)
    writeFile(proj / "parent_sentinel.txt", "parent-kept" & nl)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    acquireDirLock(projAbs, sess.savePath)
    var messages = %*[{"role": "system", "content": "s"},
                      {"role": "user", "content": "hello"},
                      {"role": "assistant", "content": "hi"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = handleCommandResult(":snap alpha", messages, sess, prof,
                                      editor)
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    check sess.cwd == snapPath
    writeFile(snapPath / "copy_only.txt", "edit" & nl)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    let conversationBefore = $messages
    # Busy parent: the UI reports refusal and keeps the session in the snap.
    acquireDirLock(projAbs, sess.savePath)
    let busy = handleCommandResult(":snap drop", messages, sess, prof, editor)
    check busy.recognized and not busy.ok
    check "parent directory is busy" in busy.body
    check "still in snap 'alpha'" in busy.body
    check sess.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    check dirExists(snapPath)
    check probeOsLockHeld(dirLockPathFor(snapPath))
    releaseDirLock(projAbs)
    # The same command now retires the snapshot through the UI path.
    let dropped = handleCommandResult(":snap drop", messages, sess, prof, editor)
    check dropped.recognized and dropped.ok
    check "snap 'alpha' discarded; working in " & projAbs in dropped.body
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check not dirExists(snapPath)
    check $messages == conversationBefore
    check readFile(proj / "parent_sentinel.txt") == "parent-kept" & nl
    check not fileExists(proj / "copy_only.txt")
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))

  test "the :snap drop UI path reports a retained cleanup path and recovers":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    acquireDirLock(projAbs, sess.savePath)
    var messages = %*[{"role": "system", "content": "s"},
                      {"role": "user", "content": "hello"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = handleCommandResult(":snap alpha", messages, sess, prof,
                                      editor)
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "work.txt", "unapplied" & nl)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    snapRemoveFaultHook = failRemoveOnce
    removeFaultArmed = true
    let failed = handleCommandResult(":snap drop", messages, sess, prof, editor)
    check failed.recognized and not failed.ok
    check ("cleanup remains at " & snapPath) in failed.body
    check "simulated removal failure" in failed.body
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check dirExists(snapPath)
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    # Recovery through the UI: reopen the retained workspace and drop it.
    removeFaultArmed = false
    let reopened = handleCommandResult(":snap alpha", messages, sess, prof,
                                       editor)
    check reopened.recognized and reopened.ok
    check sess.cwd == snapPath
    let dropped = handleCommandResult(":snap drop", messages, sess, prof, editor)
    check dropped.recognized and dropped.ok
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore

  test "a deletion failure reports the retained path and stays recoverable":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    let snapPath = enterSnap(sess, "alpha")
    writeFile(snapPath / "work.txt", "still here" & nl)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    let snapBefore = fileTreeBytes(snapPath)
    snapRemoveFaultHook = failRemoveOnce
    removeFaultArmed = true
    let r = retireSnapForSession(sess, getCurrentDir(), parentLockWaitMs = 100)
    check not r.ok
    check r.movedOut
    check not r.removed
    check not r.stayedInSnap
    check r.retained == snapPath
    check "simulated removal failure" in r.error
    # The session is back in the parent with its parent lock, while the
    # workspace remains as the reported cleanup path (edits intact).
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check dirExists(snapPath)
    check fileTreeBytes(snapPath) == snapBefore
    check validateSnapWorkspace(snapPath).name == "alpha"
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))
    # Recovery: re-enter the retained workspace and retire it again.
    removeFaultArmed = false
    let back = switchCwd(sess, snapPath)
    check back.ok
    check sess.cwd == snapPath
    let retry = retireSnapForSession(sess, getCurrentDir(),
                                     parentLockWaitMs = 100)
    check retry.ok and retry.removed and retry.movedOut
    check retry.retained.len == 0
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check probeOsLockHeld(dirLockPathFor(projAbs))

# ---------------------------------------------------------------------------
# Snapshot apply (:snap apply)
# ---------------------------------------------------------------------------

var applyFailArmed {.threadvar.}: bool

proc failApplyOnce(path: string) {.gcsafe, raises: [CatchableError].} =
  if applyFailArmed:
    raise newException(IOError, "simulated apply failure for " & path)

suite "snapshot apply (:snap apply)":
  let nl = $char(10)
  var savedCwd, savedXdg, savedCfg, savedTmp, oldGlobalIgnore: string
  var root, proj, ignoreDir: string
  var settingsBefore: SettingsSnapshot

  setup:
    savedCwd = getCurrentDir()
    savedXdg = getEnv("XDG_DATA_HOME")
    savedCfg = getEnv("XDG_CONFIG_HOME")
    savedTmp = getEnv("TMPDIR")
    oldGlobalIgnore = globalIgnoreFile
    root = canonicalPath(createTempDir("snap-apply-", ""))
    proj = root / "proj"
    createDir(proj)
    createDir(root / "tmp")
    ignoreDir = createTempDir("snap-apply-ignore-", "")
    writeFile(ignoreDir / "nimignore", "")
    globalIgnoreFile = ignoreDir / "nimignore"
    putEnv("XDG_DATA_HOME", root / "data")
    putEnv("XDG_CONFIG_HOME", root / "cfg")
    putEnv("TMPDIR", root / "tmp")
    settingsBefore = snapshotSettings()
    setCurrentDir(proj)

  teardown:
    applyFailArmed = false
    applyFaultHook = nil
    resolveHook = nil
    removeFaultArmed = false
    snapRemoveFaultHook = nil
    globalIgnoreFile = oldGlobalIgnore
    restoreSettings(settingsBefore)
    try: setCurrentDir(savedCwd) except CatchableError: discard
    releaseActiveDirLock()
    releaseActiveSessionLock()
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: delEnv("XDG_DATA_HOME")
    if savedCfg.len > 0: putEnv("XDG_CONFIG_HOME", savedCfg)
    else: delEnv("XDG_CONFIG_HOME")
    if savedTmp.len > 0: putEnv("TMPDIR", savedTmp)
    else: delEnv("TMPDIR")
    try: removeDir(ignoreDir) except CatchableError: discard
    try: removeDir(root) except CatchableError: discard

  proc freshSession(): Session =
    let sp = newSessionPath()
    writeFile(sp, "saved conversation\n")
    Session(savePath: sp, cwd: absoluteRoot(proj))

  proc enterUi(sess: var Session; messages: var JsonNode;
               prof: var Profile; editor: var LineEditor;
               verb: string): CommandResult =
    acquireDirLock(absoluteRoot(proj), sess.savePath)
    handleCommandResult(verb, messages, sess, prof, editor)

  test "the :snap apply UI path merges parallel parent edits and keeps the conversation":
    setupProject(proj)
    writeFile(proj / "shared.txt", "line1" & nl & "line2" & nl)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    sess.promptState = PromptState(identity: "live-id", skills: "skill-a")
    var messages = %*[{"role": "system", "content": "s"},
                      {"role": "user", "content": "hello"},
                      {"role": "assistant", "content": "hi"}]
    let msgsBefore = $messages
    let saveBefore = sess.savePath
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    check sess.cwd == snapPath
    createDir(pendingDraftPathFor(snapPath).parentDir)
    writeFile(pendingDraftPathFor(snapPath), "half typed prompt")
    writeFile(snapPath / "shared.txt", "line1" & nl & "line2-snap" & nl)
    writeFile(snapPath / "snap_only.txt", "snap-new" & nl)
    removeFile(snapPath / "keep.txt")
    writeFile(proj / "shared.txt", "line1-parent" & nl & "line2" & nl)
    writeFile(proj / "parent_only.txt", "parent-new" & nl)
    let applied = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check applied.recognized and applied.ok
    check "snap 'alpha' applied" in applied.body
    check ("working in " & projAbs) in applied.body
    check readFile(proj / "shared.txt") ==
      "line1-parent" & nl & "line2-snap" & nl
    check readFile(proj / "snap_only.txt") == "snap-new" & nl
    check readFile(proj / "parent_only.txt") == "parent-new" & nl
    check not fileExists(proj / "keep.txt")
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    check $messages == msgsBefore
    check sess.savePath == saveBefore
    check sess.promptState.identity == "live-id"
    check sess.promptState.skills == "skill-a"
    check fileExists(pendingDraftPathFor(projAbs))
    check readFile(pendingDraftPathFor(projAbs)) == "half typed prompt"
    check not fileExists(pendingDraftPathFor(snapPath))

  test "the :snap apply UI path refuses a busy parent and retries cleanly":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"},
                      {"role": "user", "content": "u"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "busy_merge.txt", "merged" & nl)
    # Another holder of the parent lock (an independent lock description
    # in this process) makes the commit's bounded wait expire.
    acquireDirLock(projAbs, "holder-session")
    let busy = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check busy.recognized and not busy.ok
    check "nothing applied" in busy.body
    check "already open" in busy.body
    check not fileExists(proj / "busy_merge.txt")
    check dirExists(snapPath)
    check sess.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    check not applyCommitted(snapPath)
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))
    releaseDirLock(projAbs)
    let retry = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check retry.recognized and retry.ok
    check "snap 'alpha' applied" in retry.body
    check readFile(proj / "busy_merge.txt") == "merged" & nl
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "a spanning conflict with one possible outcome applies without confirmation":
    # snap rewrote line 2 and line 5; the parent rewrote lines 2-3 into
    # exactly the text snap's line-2 rewrite produces. Both sides spell the
    # same span, so there is no choice to present: no provider call, no
    # proposed resolutions, no `:snap apply yes` — the merge just lands.
    setupProject(proj)
    writeFile(proj / "span.txt", "a\nb\nc\nd\ne\n")
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "span.txt", "a\nX\nc\nd\nZ\n")
    writeFile(proj / "span.txt", "a\nX\nc\nd\ne\n")
    let applied = handleCommandResult(":snap apply", messages, sess, prof,
                                      editor)
    check applied.recognized and applied.ok
    check "proposed resolutions" notin applied.body
    check ":snap apply yes" notin applied.body
    check "snap 'alpha' applied (1 file)" in applied.body
    check readFile(proj / "span.txt") == "a\nX\nc\nd\nZ\n"
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs

  test "the :snap apply UI path with no changes returns to the parent":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    let parentBefore = fileTreeBytes(proj, [".3code/snaps"])
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap noop")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "noop"
    let res = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check res.recognized and res.ok
    check "snap 'noop' had no changes" in res.body
    check ("working in " & projAbs) in res.body
    check fileTreeBytes(proj, [".3code/snaps"]) == parentBefore
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "conflicting hunks need :snap apply yes and then merge":
    setupProject(proj)
    writeFile(proj / "conflict.txt", "a" & nl & "b" & nl & "c" & nl)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "conflict.txt", "a" & nl & "snap-b" & nl & "c" & nl)
    writeFile(proj / "conflict.txt", "a" & nl & "parent-b" & nl & "c" & nl)
    # No proposal yet: the confirm verb refuses and changes nothing.
    let noProposal = handleCommandResult(":snap apply yes", messages, sess, prof,
                                         editor)
    check noProposal.recognized and not noProposal.ok
    check "no proposed resolutions" in noProposal.body
    check sess.cwd == snapPath
    check not applyCommitted(snapPath)
    resolveHook = proc (p: Profile, preamble, prompt: string):
        tuple[ok: bool, text: string, err: string] {.closure.} =
      var hunkId = ""
      for line in prompt.splitLines:
        let s = line.strip
        if s.startsWith("Hunk "):
          let toks = s.splitWhitespace()
          if toks.len >= 2:
            hunkId = toks[1]
            break
      if hunkId.len == 0: return (false, "", "no hunk id in prompt")
      (true, "RESOLVE " & hunkId & " snap", "")
    let proposed = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check proposed.recognized and proposed.ok
    check "proposed resolutions:" in proposed.body
    check "hunk conflict.txt#1 (base line 2) -> snap" in proposed.body
    check ":snap apply yes" in proposed.body
    check readFile(proj / "conflict.txt") ==
      "a" & nl & "parent-b" & nl & "c" & nl
    check sess.cwd == snapPath
    check dirExists(snapPath)
    check not applyCommitted(snapPath)
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check not probeOsLockHeld(dirLockPathFor(projAbs))
    let confirmed = handleCommandResult(":snap apply yes", messages, sess, prof,
                                        editor)
    check confirmed.recognized and confirmed.ok
    check "snap 'alpha' applied" in confirmed.body
    check readFile(proj / "conflict.txt") ==
      "a" & nl & "snap-b" & nl & "c" & nl
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "a committed apply with cleanup pending finishes cleanup without replaying":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "work.txt", "v1" & nl)
    snapRemoveFaultHook = failRemoveOnce
    removeFaultArmed = true
    let applied = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check applied.recognized and not applied.ok
    check "committed" in applied.body
    check ("cleanup remains at " & snapPath) in applied.body
    check "simulated removal failure" in applied.body
    check readFile(proj / "work.txt") == "v1" & nl
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check dirExists(snapPath)
    check applyCommitted(snapPath)
    check fileExists(applyMarkerPath(snapPath))
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))
    # Retry cleanup through reopen: retirement only, no merge replay.
    removeFaultArmed = false
    let reopened = handleCommandResult(":snap alpha", messages, sess, prof,
                                       editor)
    check reopened.recognized and reopened.ok
    check sess.cwd == snapPath
    let retried = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check retried.recognized and retried.ok
    check "already committed; cleanup complete" in retried.body
    check readFile(proj / "work.txt") == "v1" & nl
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "a committed apply refuses to replay the merge over newer edits":
    setupProject(proj)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "work.txt", "v1" & nl)
    snapRemoveFaultHook = failRemoveOnce
    removeFaultArmed = true
    let applied = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check applied.recognized and not applied.ok
    check applyCommitted(snapPath)
    removeFaultArmed = false
    # The parent changes after the commit; the retained workspace's v1
    # must never be replayed over the newer parent bytes.
    writeFile(proj / "work.txt", "v2-parent" & nl)
    let reopened = handleCommandResult(":snap alpha", messages, sess, prof,
                                       editor)
    check reopened.recognized and reopened.ok
    check sess.cwd == snapPath
    let retry = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check retry.recognized and not retry.ok
    check "was already committed" in retry.body
    check readFile(proj / "work.txt") == "v2-parent" & nl
    check dirExists(snapPath)
    check sess.cwd == snapPath
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check not probeOsLockHeld(dirLockPathFor(projAbs))

  test "an unapplied failure leaves no commit marker and retries":
    setupProject(proj)
    writeFile(proj / "edit.txt", "base" & nl)
    let projAbs = absoluteRoot(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let entered = enterUi(sess, messages, prof, editor, ":snap alpha")
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    writeFile(snapPath / "edit.txt", "snap edit" & nl)
    writeFile(snapPath / "new.txt", "new" & nl)
    applyFaultHook = failApplyOnce
    applyFailArmed = true
    let failed = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check failed.recognized and not failed.ok
    check "nothing committed" in failed.body
    check "parent restored" in failed.body
    check "simulated apply failure" in failed.body
    check not applyCommitted(snapPath)
    check not fileExists(applyMarkerPath(snapPath))
    check readFile(proj / "edit.txt") == "base" & nl
    check not fileExists(proj / "new.txt")
    check sess.cwd == snapPath
    check canonicalPath(getCurrentDir()) == snapPath
    check dirExists(snapPath)
    check probeOsLockHeld(dirLockPathFor(snapPath))
    check not probeOsLockHeld(dirLockPathFor(projAbs))
    applyFailArmed = false
    let retry = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check retry.recognized and retry.ok
    check "snap 'alpha' applied" in retry.body
    check readFile(proj / "edit.txt") == "snap edit" & nl
    check readFile(proj / "new.txt") == "new" & nl
    check not dirExists(snapPath)
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    check probeOsLockHeld(dirLockPathFor(projAbs))
    check not probeOsLockHeld(dirLockPathFor(snapPath))

  test "the :snap apply UI path refuses outside a snapshot and bad usage":
    setupProject(proj)
    var sess = freshSession()
    var messages = %*[{"role": "system", "content": "s"}]
    var prof = Profile()
    var editor = LineEditor()
    let outside = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check outside.recognized and not outside.ok
    check "snap apply: not inside a snapshot" in outside.body
    let usage = handleCommandResult(":snap apply maybe", messages, sess, prof,
                                    editor)
    check usage.recognized and not usage.ok
    check "usage: :snap apply [yes]" in usage.body

# ---------------------------------------------------------------------------
# End-to-end workflow validation
# ---------------------------------------------------------------------------

suite "workflow validation":
  let nl = $char(10)
  var savedCwd, savedXdg, savedCfg, savedTmp, oldGlobalIgnore: string
  var root, ignoreDir: string
  var settingsBefore: SettingsSnapshot

  setup:
    savedCwd = getCurrentDir()
    savedXdg = getEnv("XDG_DATA_HOME")
    savedCfg = getEnv("XDG_CONFIG_HOME")
    savedTmp = getEnv("TMPDIR")
    oldGlobalIgnore = globalIgnoreFile
    root = canonicalPath(createTempDir("snap-flow-", ""))
    createDir(ioPath(root / "tmp"))
    ignoreDir = createTempDir("snap-flow-ignore-", "")
    writeFile(ioPath(ignoreDir / "nimignore"), "")
    globalIgnoreFile = ignoreDir / "nimignore"
    putEnv("XDG_DATA_HOME", root / "data")
    putEnv("XDG_CONFIG_HOME", root / "cfg")
    putEnv("TMPDIR", root / "tmp")
    settingsBefore = snapshotSettings()

  teardown:
    applyFailArmed = false
    applyFaultHook = nil
    resolveHook = nil
    removeFaultArmed = false
    snapRemoveFaultHook = nil
    globalIgnoreFile = oldGlobalIgnore
    restoreSettings(settingsBefore)
    try: setCurrentDir(savedCwd) except CatchableError: discard
    releaseActiveDirLock()
    releaseActiveSessionLock()
    if savedXdg.len > 0: putEnv("XDG_DATA_HOME", savedXdg)
    else: delEnv("XDG_DATA_HOME")
    if savedCfg.len > 0: putEnv("XDG_CONFIG_HOME", savedCfg)
    else: delEnv("XDG_CONFIG_HOME")
    if savedTmp.len > 0: putEnv("TMPDIR", savedTmp)
    else: delEnv("TMPDIR")
    try: removeDir(ioPath(ignoreDir)) except CatchableError: discard
    try: removeDir(ioPath(root)) except CatchableError: discard

  proc makeFixture(dir: string; gitFixture: bool) =
    createDir(ioPath(dir))
    createDir(ioPath(dir / dirsettings.StoreDirName))
    createDir(ioPath(dir / "sub"))
    writeFile(ioPath(dir / ".gitignore"), "*.log\n")
    writeFile(ioPath(snapConfigPath(dir)), "[ignore]\nexclude = *.tmp\n")
    writeFile(ioPath(dir / "keep.txt"), "keep" & nl)
    writeFile(ioPath(dir / "shared.txt"),
              "line1" & nl & "line2" & nl & "line3" & nl)
    writeFile(ioPath(dir / "sub" / "deep.txt"), "deep" & nl)
    writeFile(ioPath(dir / "ignored.log"), "log" & nl)
    writeFile(ioPath(dir / "ignored.tmp"), "tmp" & nl)
    if gitFixture:
      createDir(ioPath(dir / ".git"))
      createDir(ioPath(dir / ".git" / "refs"))
      createDir(ioPath(dir / ".git" / "refs" / "heads"))
      writeFile(ioPath(dir / ".git" / "config"),
                "[core]" & nl & "\trepositoryformatversion = 0" & nl)
      writeFile(ioPath(dir / ".git" / "HEAD"), "ref: refs/heads/main" & nl)
      writeFile(ioPath(dir / ".git" / "refs" / "heads" / "main"),
                "0123456789abcdef0123456789abcdef01234567" & nl)

  test "non-Git tree and Git fixture share the snap/apply workflow":
    for gitFixture in [false, true]:
      let tag = if gitFixture: "git" else: "plain"
      let dir = root / ("proj-" & tag)
      makeFixture(dir, gitFixture)
      let projAbs = absoluteRoot(dir)
      setCurrentDir(dir)
      var sess = Session(savePath: newSessionPath(), cwd: projAbs)
      var messages = %*[{"role": "system", "content": "s"},
                        {"role": "user", "content": "u"}]
      var prof = Profile()
      var editor = LineEditor()
      acquireDirLock(projAbs, sess.savePath)
      let entered = handleCommandResult(":snap alpha", messages, sess, prof,
                                        editor)
      check entered.recognized and entered.ok
      let snapPath = projAbs / ".3code" / "snaps" / "alpha"
      check sess.cwd == snapPath
      check canonicalPath(getCurrentDir()) == snapPath
      # Selected files copied; ignored content and any `.git` metadata
      # never enter the workspace or its merge base.
      check readFile(ioPath(snapPath / "keep.txt")) == "keep" & nl
      check readFile(ioPath(snapPath / "shared.txt")) ==
        "line1" & nl & "line2" & nl & "line3" & nl
      check readFile(ioPath(snapPath / "sub" / "deep.txt")) == "deep" & nl
      check not fileExists(ioPath(snapPath / "ignored.log"))
      check not fileExists(ioPath(snapPath / "ignored.tmp"))
      check not dirExists(ioPath(snapPath / ".git"))
      check not fileExists(ioPath(baseCaptureDirFor(snapPath) / "ignored.log"))
      check not dirExists(ioPath(baseCaptureDirFor(snapPath) / ".git"))
      check validateSnapWorkspace(snapPath).name == "alpha"
      let gitConfigBefore =
        if gitFixture: readFile(ioPath(dir / ".git" / "config"))
        else: ""
      # Parallel edits in the copy and the parent: disjoint lines merge
      # automatically; ignored files in the parent stay untouched.
      writeFile(ioPath(snapPath / "shared.txt"),
                "line1" & nl & "line2-snap" & nl & "line3" & nl)
      writeFile(ioPath(snapPath / "snap_only.txt"), "snap" & nl)
      writeFile(ioPath(dir / "shared.txt"),
                "line1-parent" & nl & "line2" & nl & "line3" & nl)
      writeFile(ioPath(dir / "parent_only.txt"), "parent" & nl)
      let applied = handleCommandResult(":snap apply", messages, sess, prof,
                                        editor)
      check applied.recognized and applied.ok
      check "snap 'alpha' applied" in applied.body
      check readFile(ioPath(dir / "shared.txt")) ==
        "line1-parent" & nl & "line2-snap" & nl & "line3" & nl
      check readFile(ioPath(dir / "snap_only.txt")) == "snap" & nl
      check readFile(ioPath(dir / "parent_only.txt")) == "parent" & nl
      check readFile(ioPath(dir / "ignored.log")) == "log" & nl
      check readFile(ioPath(dir / "ignored.tmp")) == "tmp" & nl
      if gitFixture:
        check dirExists(ioPath(dir / ".git"))
        check readFile(ioPath(dir / ".git" / "config")) == gitConfigBefore
        check fileExists(ioPath(dir / ".git" / "HEAD"))
      check not dirExists(ioPath(snapPath))
      check sess.cwd == projAbs
      check canonicalPath(getCurrentDir()) == projAbs
      releaseActiveDirLock()
      releaseActiveSessionLock()

  test "long nested paths survive snap, edit and apply":
    let dir = root / "proj-long"
    makeFixture(dir, false)
    var deepRel = ""
    for i in 0..<8:
      deepRel = deepRel / ("segment" & $i & "_" & repeat('x', 24))
    let deepDir = dir / deepRel
    createDir(ioPath(deepDir))
    let deepFile = deepDir / "deep.txt"
    check deepFile.len > 260
    writeFile(ioPath(deepFile),
      "long-line1" & nl & "long-line2" & nl & "long-line3" & nl)
    writeFile(ioPath(deepDir / "ignored.log"), "ignored-long" & nl)
    let projAbs = absoluteRoot(dir)
    setCurrentDir(dir)
    var sess = Session(savePath: newSessionPath(), cwd: projAbs)
    var messages = %*[{"role": "system", "content": "s"},
                      {"role": "user", "content": "u"}]
    var prof = Profile()
    var editor = LineEditor()
    acquireDirLock(projAbs, sess.savePath)
    let entered = handleCommandResult(":snap alpha", messages, sess, prof,
                                      editor)
    check entered.recognized and entered.ok
    let snapPath = projAbs / ".3code" / "snaps" / "alpha"
    check readFile(ioPath(snapPath / deepRel / "deep.txt")) ==
      "long-line1" & nl & "long-line2" & nl & "long-line3" & nl
    check not fileExists(ioPath(snapPath / deepRel / "ignored.log"))
    check validateSnapWorkspace(snapPath).name == "alpha"
    writeFile(ioPath(snapPath / deepRel / "deep.txt"),
      "long-line1" & nl & "long-line2-snap" & nl & "long-line3" & nl)
    writeFile(ioPath(snapPath / deepRel / "deep_new.txt"), "deep-new" & nl)
    writeFile(ioPath(deepFile),
      "long-line1-parent" & nl & "long-line2" & nl & "long-line3" & nl)
    let applied = handleCommandResult(":snap apply", messages, sess, prof, editor)
    check applied.recognized and applied.ok
    check "snap 'alpha' applied" in applied.body
    check readFile(ioPath(deepFile)) ==
      "long-line1-parent" & nl & "long-line2-snap" & nl & "long-line3" & nl
    check readFile(ioPath(deepDir / "deep_new.txt")) == "deep-new" & nl
    check readFile(ioPath(deepDir / "ignored.log")) == "ignored-long" & nl
    check not dirExists(ioPath(snapPath))
    check sess.cwd == projAbs
    check canonicalPath(getCurrentDir()) == projAbs
    releaseActiveDirLock()
    releaseActiveSessionLock()
