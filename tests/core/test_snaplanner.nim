## The pure three-way snapshot planner: clean merges (additions,
## removals, same-size rewrites, disjoint and identical text changes,
## exact final newline handling, overlapping spans whose two sides spell
## the same text), parent-only preservation, structured unresolved cases
## (add/add, edit/delete, overlapping hunks, binary, type and mode
## conflicts), deterministic ordering, no writes, and the
## workspace-level `planSnap` entry over the pinned manifest policy.
##
## The last suite covers provider-assisted hunk resolution: a recording
## stub provider asserts clean merges make zero calls, only conflicting
## hunks reach the request, a second process can lock the parent during
## inference, and refusal, malformed output or interruption leaves both
## trees intact.

import std/[algorithm, os, osproc, sequtils, strutils, tables, tempfiles,
  unittest]
import threecode/[ignore, session, snaplanner, snapresolve, types,
  workspace]

if paramCount() == 3 and paramStr(1) == "--dirlocktry":
  try:
    acquireDirLock(paramStr(2))
    writeFile(paramStr(3), "owned:" & $getCurrentProcessId())
    releaseActiveDirLock()
  except DirLocked:
    writeFile(paramStr(3), "refused")
  quit(0)

if paramCount() == 4 and paramStr(1) == "--dirhold":
  try:
    acquireDirLock(paramStr(2))
    writeFile(paramStr(3), "held:" & $getCurrentProcessId())
    sleep(parseInt(paramStr(4)))
    releaseActiveDirLock()
  except DirLocked:
    writeFile(paramStr(3), "refused")
  quit(0)

var cancelFlag = false

proc cancelRequested(): bool {.gcsafe.} =
  cancelFlag
type
  ThreeTrees = object
    root, base, snap, parent: string

proc withTrees(body: proc (t: var ThreeTrees)) =
  let root = createTempDir("snaplanner-", "")
  defer:
    try: removeDir(root)
    except CatchableError: discard
  var t = ThreeTrees(root: root, base: root / "base",
    snap: root / "snap", parent: root / "parent")
  createDir(t.base)
  createDir(t.snap)
  createDir(t.parent)
  body(t)

proc put(root, rel, data: string) =
  let p = root / rel
  createDir(p.parentDir)
  writeFile(p, data)

proc putTree(root: string; files: openArray[(string, string)]) =
  for (rel, data) in files:
    put(root, rel, data)

proc dropFile(root, rel: string) =
  let p = root / rel
  if fileExists(p):
    removeFile(p)

proc treePolicy(root: string): SnapshotPolicy =
  result.root = root
  result.honorGitignore = false

proc planOf(t: ThreeTrees): SnapPlan =
  planThreeWay(t.base, t.snap, t.parent, treePolicy(t.snap))

type
  WsFixture = object
    root, parent, ws: string

proc withWorkspace(body: proc (f: var WsFixture)) =
  let oldGlobal = globalIgnoreFile
  let globalDir = createTempDir("snapcommit-global-", "")
  writeFile(globalDir / "nimignore", "")
  globalIgnoreFile = globalDir / "nimignore"
  let root = createTempDir("snapcommit-", "")
  try:
    var f = WsFixture(root: root, parent: root / "parent")
    createDir(f.parent)
    put(f.parent, "a.txt", "a base\n")
    put(f.parent, "edit.txt", "edit base\n")
    put(f.parent, "keep.txt", "keep\n")
    let opened = openSnapWorkspace(f.parent, namedSnapEntry(f.parent, "a"))
    doAssert opened.ok, "snap workspace open failed: " & $opened.outcome
    f.ws = opened.path
    body(f)
  finally:
    globalIgnoreFile = oldGlobal
    try: removeDir(root)
    except CatchableError: discard
    try: removeDir(globalDir)
    except CatchableError: discard

const FaultPathMax = 1024
var applyFailPathBuf: array[FaultPathMax, char]
var applyFailPathLen = 0
var faultLockProbeBuf: array[FaultPathMax, char]
var faultLockProbeLen = 0
var faultLockSeen = false

proc storeFaultPath(buf: var array[FaultPathMax, char]; n: var int;
    s: string) =
  n = min(s.len, buf.len)
  for i in 0 ..< n:
    buf[i] = s[i]

proc loadFaultPath(buf: array[FaultPathMax, char]; n: int): string =
  result = newString(n)
  for i in 0 ..< n:
    result[i] = buf[i]

proc failApplyHook(path: string) {.gcsafe, raises: [CatchableError].} =
  let probePath = loadFaultPath(faultLockProbeBuf, faultLockProbeLen)
  faultLockSeen = probeOsLockHeld(probePath)
  let failPath = loadFaultPath(applyFailPathBuf, applyFailPathLen)
  if failPath.len > 0 and path == failPath:
    raise newException(IOError, "injected apply failure at " & path)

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
  if symlinkExists(path):
    try: removeFile(path)
    except CatchableError: discard

suite "three-way planner: clean merges":
  test "addition becomes sorted write operations and writes nothing":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("keep.txt", "keep\n")])
      putTree(t.snap, [("keep.txt", "keep\n"), ("b.txt", "bee\n"),
        ("a.txt", "ay\n")])
      putTree(t.parent, [("keep.txt", "keep\n")])
      let before = (filesUnder(t.base), filesUnder(t.snap),
        filesUnder(t.parent))
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 2
      check plan.ops.mapIt(it.path) == @["a.txt", "b.txt"]
      check plan.ops[0].kind == poWrite
      check plan.ops[0].content == "ay\n"
      check plan.ops[0].hash.len > 0
      check plan.ops[1].content == "bee\n"
      check plan.targets.mapIt(it.path) == @["a.txt", "b.txt", "keep.txt"]
      let a = plan.targets[0]
      check a.base.kind == pkAbsent
      check a.snap.kind == pkFile
      check a.parent.kind == pkAbsent
      check a.parent.hash == ""
      # Purity: the planner wrote nothing to any tree.
      check (filesUnder(t.base), filesUnder(t.snap),
        filesUnder(t.parent)) == before
      check not fileExists(t.parent / "a.txt")
      check not fileExists(t.parent / "b.txt")

  test "removal becomes a remove operation when the parent is unchanged":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("gone.txt", "bye\n")])
      put(t.snap, "unrelated.txt", "x\n")
      putTree(t.base, [("unrelated.txt", "x\n")])
      putTree(t.parent, [("gone.txt", "bye\n"), ("unrelated.txt", "x\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 1
      check plan.ops[0].path == "gone.txt"
      check plan.ops[0].kind == poRemove
      let tgt = plan.targets.filterIt(it.path == "gone.txt")[0]
      check tgt.base.kind == pkFile
      check tgt.snap.kind == pkAbsent
      check tgt.parent.kind == pkFile
      check tgt.parent.hash == tgt.base.hash
      check fileExists(t.parent / "gone.txt")

  test "same-size rewrite is detected by content hash":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("same-size.txt", "abc\n"), ("unchanged.txt", "zz\n")])
      putTree(t.snap, [("same-size.txt", "xyz\n"), ("unchanged.txt", "zz\n")])
      putTree(t.parent, [("same-size.txt", "abc\n"),
        ("unchanged.txt", "zz\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 1
      check plan.ops[0].path == "same-size.txt"
      check plan.ops[0].kind == poWrite
      check plan.ops[0].content == "xyz\n"
      let tgt = plan.targets.filterIt(it.path == "same-size.txt")[0]
      check tgt.base.size == tgt.snap.size
      check tgt.base.hash != tgt.snap.hash
      check tgt.parent.hash == tgt.base.hash

  test "identical additions and modifications converge without operations":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("mod.txt", "old\n")])
      putTree(t.snap, [("mod.txt", "new\n"), ("added.txt", "same\n")])
      putTree(t.parent, [("mod.txt", "new\n"), ("added.txt", "same\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 0
      check plan.targets.mapIt(it.path) == @["added.txt", "mod.txt"]
      for tgt in plan.targets:
        check tgt.snap.kind == pkFile
        check tgt.parent.kind == pkFile
        check tgt.snap.hash == tgt.parent.hash

  test "disjoint edits merge cleanly and include parent edits":
    withTrees proc (t: var ThreeTrees) =
      let baseText = "one\ntwo\nthree\nfour\nfive\n"
      putTree(t.base, [("f.txt", baseText)])
      putTree(t.snap, [("f.txt", "one\nTWO\nthree\nfour\nfive\n")])
      putTree(t.parent, [("f.txt", "one\ntwo\nthree\nFOUR\nfive\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 1
      check plan.ops[0].path == "f.txt"
      check plan.ops[0].content == "one\nTWO\nthree\nFOUR\nfive\n"
      let tgt = plan.targets[0]
      check tgt.parent.hash != tgt.base.hash
      check tgt.parent.hash != plan.ops[0].hash

  test "identical hunk changes coalesce with disjoint edits":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "one\ntwo\nthree\nfour\nfive\n")])
      putTree(t.snap, [("f.txt", "one\nTWO\nthree\nFOUR\nfive\n")])
      putTree(t.parent, [("f.txt", "one\nTWO\nthree\nfour\nFIVE\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 1
      check plan.ops[0].content == "one\nTWO\nthree\nFOUR\nFIVE\n"
      # When the merged result equals the parent already, no op is needed.
      withTrees proc (t2: var ThreeTrees) =
        putTree(t2.base, [("f.txt", "one\ntwo\nthree\n")])
        putTree(t2.snap, [("f.txt", "one\nTWO\nthree\n")])
        putTree(t2.parent, [("f.txt", "one\nTWO\nthree\n")])
        let p2 = planOf(t2)
        check p2.conflicts.len == 0
        check p2.ops.len == 0

  test "parent-only edits, additions and removals are preserved":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("edited.txt", "base\n"), ("removed.txt", "base\n")])
      putTree(t.snap, [("edited.txt", "base\n"), ("removed.txt", "base\n")])
      putTree(t.parent, [("edited.txt", "parent-edit\n"),
        ("added.txt", "parent-add\n")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.len == 0
      check plan.targets.mapIt(it.path) ==
        @["added.txt", "edited.txt", "removed.txt"]
      let added = plan.targets[0]
      check added.base.kind == pkAbsent
      check added.snap.kind == pkAbsent
      check added.parent.kind == pkFile
      check added.parent.hash != ""
      let edited = plan.targets[1]
      check edited.base.hash != edited.parent.hash
      check edited.snap.kind == pkFile
      let removed = plan.targets[2]
      check removed.parent.kind == pkAbsent
      check removed.parent.hash == ""
      check removed.base.kind == pkFile
      # The parent keeps its own edit and addition on disk.
      check readFile(t.parent / "edited.txt") == "parent-edit\n"
      check readFile(t.parent / "added.txt") == "parent-add\n"

  test "missing final newline is preserved through disjoint merges":
    withTrees proc (t: var ThreeTrees) =
      # Snap edits the first line; parent edits the second; both sides
      # have no final newline in base.
      putTree(t.base, [("a.txt", "alpha\nbeta")])
      putTree(t.snap, [("a.txt", "ALPHA\nbeta")])
      putTree(t.parent, [("a.txt", "alpha\nBETA")])
      # Snap removes the final newline; parent edits the first line.
      putTree(t.base, [("b.txt", "alpha\nbeta\n")])
      putTree(t.snap, [("b.txt", "alpha\nbeta")])
      putTree(t.parent, [("b.txt", "ALPHA\nbeta\n")])
      # Snap adds the final newline; parent edits the first line.
      putTree(t.base, [("c.txt", "a\nb")])
      putTree(t.snap, [("c.txt", "a\nb\n")])
      putTree(t.parent, [("c.txt", "A\nb")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 3
      let byPath = plan.ops.mapIt((it.path, it.content)).toTable
      check byPath["a.txt"] == "ALPHA\nBETA"
      check byPath["b.txt"] == "ALPHA\nbeta"
      check byPath["c.txt"] == "A\nb\n"

  test "last-line newline divergence conflicts as a text hunk":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "a\nb")])
      putTree(t.snap, [("f.txt", "a\nb\n")])
      putTree(t.parent, [("f.txt", "a\nB")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.len == 1
      let c = plan.conflicts[0]
      check c.path == "f.txt"
      check c.kind == ckTextHunks
      check c.hunks.len == 1
      let h = c.hunks[0]
      check h.id == "f.txt#1"
      check h.baseStart == 1
      check h.baseLines == @["b"]
      check h.snapLines == @["b\n"]
      check h.parentLines == @["B"]
      check h.contextBefore == @["a\n"]

  test "an overlapping cluster whose two sides spell the same text merges":
    # snap rewrote line 2 and line 5; the parent rewrote lines 2-3 into
    # exactly the text the snap's rewrite of line 2 produces. The two
    # hunks overlap and are not identical hunks, but both sides yield the
    # same span text: there is only one possible resolution, so the span
    # merges as a plain step — no conflict, no hunk id, no provider call.
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "a\nb\nc\nd\ne\n"),
                       ("other.txt", "x\n")])
      putTree(t.snap, [("f.txt", "a\nX\nc\nd\nZ\n"),
                       ("other.txt", "x\n")])
      putTree(t.parent, [("f.txt", "a\nX\nc\nd\ne\n"),
                         ("other.txt", "x\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      check plan.ops.len == 1
      check plan.ops[0].path == "f.txt"
      check plan.ops[0].content == "a\nX\nc\nd\nZ\n"

suite "three-way planner: unresolved cases":
  test "add/add differs into a structured conflict; identical converges":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.snap, [("diff.txt", "snap\n"), ("same.txt", "identical\n")])
      putTree(t.parent, [("diff.txt", "parent\n"),
        ("same.txt", "identical\n")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.len == 1
      check plan.conflicts[0].path == "diff.txt"
      check plan.conflicts[0].kind == ckAddAdd
      check plan.conflicts[0].id == "diff.txt:add-add"
      check plan.conflicts[0].hunks.len == 0
      let same = plan.targets.filterIt(it.path == "same.txt")[0]
      check same.snap.hash == same.parent.hash

  test "edit/delete and delete/edit conflicts leave the parent alone":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("ed.txt", "old\n"), ("del.txt", "old\n")])
      putTree(t.snap, [("ed.txt", "new\n")])
      putTree(t.parent, [("del.txt", "parent-new\n")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.len == 2
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("del.txt", ckDeleteEdit), ("ed.txt", ckEditDelete)]
      let ed = plan.targets.filterIt(it.path == "ed.txt")[0]
      check ed.parent.kind == pkAbsent
      let del = plan.targets.filterIt(it.path == "del.txt")[0]
      check del.snap.kind == pkAbsent
      check readFile(t.parent / "del.txt") == "parent-new\n"
      check not fileExists(t.parent / "ed.txt")

  test "overlapping hunks come back with stable hunk ids and context":
    withTrees proc (t: var ThreeTrees) =
      let baseText = "l1\nl2\nl3\nl4\nl5\nl6\nl7\n"
      putTree(t.base, [("conf.txt", baseText), ("clean.txt", "a\nb\n")])
      putTree(t.snap, [("conf.txt",
        "l1\nS2\nl3\nl4\nl5\nS6\nl7\n"),
        ("clean.txt", "A\nb\n")])
      putTree(t.parent, [("conf.txt",
        "l1\nP2\nl3\nl4\nl5\nP6\nl7\n"),
        ("clean.txt", "a\nB\n")])
      let plan = planOf(t)
      # The unrelated clean file still plans an operation.
      check plan.ops.len == 1
      check plan.ops[0].path == "clean.txt"
      check plan.ops[0].content == "A\nB\n"
      check plan.conflicts.len == 1
      let c = plan.conflicts[0]
      check c.path == "conf.txt"
      check c.kind == ckTextHunks
      check c.hunks.len == 2
      check c.hunks[0].id == "conf.txt#1"
      check c.hunks[0].baseStart == 1
      check c.hunks[0].baseLines == @["l2\n"]
      check c.hunks[0].snapLines == @["S2\n"]
      check c.hunks[0].parentLines == @["P2\n"]
      check c.hunks[0].contextBefore == @["l1\n"]
      check c.hunks[0].contextAfter == @["l3\n", "l4\n", "l5\n"]
      check c.hunks[1].id == "conf.txt#2"
      check c.hunks[1].baseStart == 5
      check c.hunks[1].baseLines == @["l6\n"]
      check c.hunks[1].snapLines == @["S6\n"]
      check c.hunks[1].parentLines == @["P6\n"]

  test "same-point insertions conflict as an empty base hunk":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "a\nb\n")])
      putTree(t.snap, [("f.txt", "snap-ins\na\nb\n")])
      putTree(t.parent, [("f.txt", "parent-ins\na\nb\n")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.len == 1
      let c = plan.conflicts[0]
      check c.kind == ckTextHunks
      check c.hunks.len == 1
      check c.hunks[0].baseStart == 0
      check c.hunks[0].baseLines.len == 0
      check c.hunks[0].snapLines == @["snap-ins\n"]
      check c.hunks[0].parentLines == @["parent-ins\n"]
      check c.hunks[0].contextAfter == @["a\n", "b\n"]

  test "binary divergence conflicts while one-sided binary edits apply":
    withTrees proc (t: var ThreeTrees) =
      let baseBin = "a\0b"
      let snapBin = "a\0c"
      let parentBin = "a\0d"
      putTree(t.base, [("conf.bin", baseBin), ("one.bin", baseBin),
        ("same.bin", baseBin), ("text.bin", "hi\n")])
      putTree(t.snap, [("conf.bin", snapBin), ("one.bin", snapBin),
        ("same.bin", snapBin), ("text.bin", "x\0y")])
      putTree(t.parent, [("conf.bin", parentBin), ("one.bin", baseBin),
        ("same.bin", snapBin), ("text.bin", "other\n")])
      let plan = planOf(t)
      check plan.ops.len == 1
      check plan.ops[0].path == "one.bin"
      check plan.ops[0].content == snapBin
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("conf.bin", ckBinary), ("text.bin", ckBinary)]
      check plan.conflicts[0].hunks.len == 0

  test "type conflicts are structured and block descendant operations":
    withTrees proc (t: var ThreeTrees) =
      # Snap replaces a tracked file with a directory tree.
      putTree(t.base, [("x", "old\n")])
      putTree(t.snap, [("x/inner.txt", "in\n")])
      putTree(t.parent, [("x", "old\n")])
      # Snap adds a file where the parent has a directory.
      put(t.base, "blocked-placeholder.txt", "p\n")
      putTree(t.snap, [("blocked-placeholder.txt", "p\n"), ("block", "s\n")])
      put(t.parent, "blocked-placeholder.txt", "p\n")
      createDir(t.parent / "block")
      let plan = planOf(t)
      check plan.ops.len == 0  # x/inner.txt is suppressed by x's conflict
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("block", ckType), ("x", ckType)]
      let x = plan.targets.filterIt(it.path == "x")[0]
      check x.base.kind == pkFile
      check x.snap.kind == pkDir
      check x.parent.kind == pkFile
      check plan.targets.filterIt(it.path == "x/inner.txt").len == 1
      check not fileExists(t.parent / "block")

  test "symlink type conflicts and parent-only type changes":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("s.txt", "old\n"), ("p.txt", "base\n")])
      putTree(t.snap, [("s.txt", "new\n"), ("p.txt", "base\n")])
      putTree(t.parent, [("p.txt/inner.txt", "parent\n")])
      let linked = trySymlink("p.txt", t.parent / "s.txt")
      if not linked:
        return
      defer: dropLink(t.parent / "s.txt")
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("s.txt", ckType)]
      let s = plan.targets.filterIt(it.path == "s.txt")[0]
      check s.parent.kind == pkLink
      # Parent-only type change while the snap is untouched: preserved.
      let p = plan.targets.filterIt(it.path == "p.txt")[0]
      check p.base.kind == pkFile
      check p.snap.kind == pkFile
      check p.parent.kind == pkDir

  test "parent directory blocking a snap-added file conflicts":
    withTrees proc (t: var ThreeTrees) =
      put(t.base, "keep.txt", "k\n")
      putTree(t.snap, [("keep.txt", "k\n"), ("d/f.txt", "in\n")])
      putTree(t.parent, [("keep.txt", "k\n"), ("d", "i am a file\n")])
      let plan = planOf(t)
      check plan.ops.len == 0
      check plan.conflicts.mapIt((it.path, it.kind)) == @[("d", ckType)]

  test "add/add with identical bytes but different modes conflicts":
    when defined(windows):
      skip()
    else:
      withTrees proc (t: var ThreeTrees) =
        put(t.snap, "m.sh", "echo hi\n")
        put(t.parent, "m.sh", "echo hi\n")
        setFilePermissions(t.parent / "m.sh",
          {fpUserRead, fpUserWrite, fpUserExec})
        let plan = planOf(t)
        check plan.ops.len == 0
        check plan.conflicts.mapIt((it.path, it.kind)) ==
          @[("m.sh", ckMode)]
        let tg = plan.targets.filterIt(it.path == "m.sh")[0]
        check not tg.snap.executable
        check tg.parent.executable

  test "ordering is deterministic and sorted for targets, ops and conflicts":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("z.txt", "z\n"), ("m.txt", "m\n"), ("a.txt", "a\n")])
      putTree(t.snap, [("z.txt", "Z\n"), ("m.txt", "snap-m\n"),
        ("a.txt", "A\n"), ("n-new.txt", "new\n")])
      putTree(t.parent, [("z.txt", "parent-z\n"), ("m.txt", "parent-m\n"),
        ("a.txt", "parent-a\n")])
      let plan = planOf(t)
      check plan.targets.mapIt(it.path) ==
        @["a.txt", "m.txt", "n-new.txt", "z.txt"]
      # m.txt is add/add-ish? No, base file => text conflict; a/z too.
      check plan.ops.len == 1
      check plan.ops[0].path == "n-new.txt"
      check plan.conflicts.mapIt(it.path) == @["a.txt", "m.txt", "z.txt"]

  test "planSnap reads the pinned policy, base and parent from a workspace":
    let root = createTempDir("snaplanner-ws-", "")
    defer:
      try: removeDir(root)
      except CatchableError: discard
    let parent = root / "project"
    createDir(parent)
    putTree(parent, [("keep.txt", "keep\n"), ("edit.txt", "old\n"),
      ("other.txt", "x\ny\n"), ("ignored.tmp", "ignore me\n")])
    createDir(parent / ".3code")
    writeFile(parent / ".3code" / "snap", "[ignore]\nexclude = *.tmp\n")
    let entry = namedSnapEntry(parent, "s1")
    let opened = openSnapWorkspace(parent, entry)
    check opened.ok
    check opened.created
    let ws = opened.path
    check dirExists(ws)
    # Edit the copy on two files; edit the parent disjointly and touch a
    # parent-only file the snap left alone.
    writeFile(ws / "new.txt", "added\n")
    writeFile(ws / "other.txt", "X\ny\n")
    writeFile(parent / "other.txt", "x\nY\n")
    writeFile(parent / "edit.txt", "parent-edit\n")
    writeFile(parent / "pnew.txt", "parent-add\n")
    let parentBefore = filesUnder(parent)
    let plan = planSnap(ws)
    check plan.base == baseCaptureDirFor(ws)
    check plan.workspace == absoluteRoot(ws)
    check plan.parent == absoluteRoot(parent)
    check plan.conflicts.len == 0
    check plan.ops.mapIt(it.path) == @["new.txt", "other.txt"]
    let byPath = plan.ops.mapIt((it.path, it.content)).toTable
    check byPath["new.txt"] == "added\n"
    check byPath["other.txt"] == "X\nY\n"
    var paths = plan.targets.mapIt(it.path)
    check "new.txt" in paths
    check "other.txt" in paths
    check "edit.txt" in paths
    check "pnew.txt" in paths
    check "ignored.tmp" notin paths
    check ".3code/snap" notin paths
    let edit = plan.targets.filterIt(it.path == "edit.txt")[0]
    check edit.base.hash != edit.parent.hash
    check edit.snap.hash == edit.base.hash
    # Parent files are untouched by planning, and no extra files appear.
    check filesUnder(parent) == parentBefore
    check readFile(parent / "other.txt") == "x\nY\n"

suite "three-way planner: determinism and purity":
  test "repeated planning produces identical results":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("a.txt", "one\ntwo\nthree\n"), ("b.txt", "b\n")])
      putTree(t.snap, [("a.txt", "one\nTWO\nthree\n"), ("b.txt", "B\n"),
        ("c.txt", "new\n")])
      putTree(t.parent, [("a.txt", "one\nPARENT\nthree\n"),
        ("b.txt", "b\n")])
      let p1 = planOf(t)
      let p2 = planOf(t)
      check p1.ops.len == p2.ops.len
      check p1.conflicts.len == p2.conflicts.len
      if p1.ops.len > 0:
        check p1.ops[0].path == p2.ops[0].path
        check p1.ops[0].content == p2.ops[0].content
      for i in 0 ..< p1.conflicts.len:
        check p1.conflicts[i].id == p2.conflicts[i].id
        check p1.conflicts[i].kind == p2.conflicts[i].kind
        check p1.conflicts[i].hunks.len == p2.conflicts[i].hunks.len
        for j in 0 ..< p1.conflicts[i].hunks.len:
          check p1.conflicts[i].hunks[j].baseLines ==
            p2.conflicts[i].hunks[j].baseLines

suite "three-way planner: provider-assisted hunk resolution":
  let prof = Profile(name: "stub", family: "glm", model: "stub-model")

  proc treeSnapshot(t: ThreeTrees): seq[(string, string)] =
    for side in [t.base, t.snap, t.parent]:
      for rel in filesUnder(side):
        result.add (side & "/" & rel, readFile(side / rel))

  test "clean merges make zero provider calls and keep the plan ops":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "one\ntwo\nthree\n"), ("keep.txt", "k\n")])
      putTree(t.snap, [("f.txt", "one\nTWO\nthree\n"), ("keep.txt", "k\n"),
        ("new.txt", "added\n")])
      putTree(t.parent, [("f.txt", "one\ntwo\nTHREE\n"), ("keep.txt", "k\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 0
      var calls = 0
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        inc calls
        (true, "", "")
      defer: resolveHook = nil
      let before = treeSnapshot(t)
      let res = resolveSnapPlan(prof, plan)
      check calls == 0
      check res.ok
      check res.outcome == roClean
      check res.files.len == 0
      check res.ops.mapIt(it.path) == @["f.txt", "new.txt"]
      check res.ops.mapIt(it.path) == plan.ops.mapIt(it.path)
      check treeSnapshot(t) == before

  test "a proposal whose hunk sides spell the same text offers no choice":
    # The gate both `:snap apply` and `3code snap apply` consult before
    # showing a proposal: a resolution whose every hunk has identical snap
    # and parent lines has only one possible outcome, so it is neither
    # displayed nor sent through the confirmation step.
    proc planWith(parentLines: seq[string]): SnapPlan =
      SnapPlan(conflicts: @[PlanConflict(id: "f.txt:text", path: "f.txt",
        kind: ckTextHunks, hunks: @[TextHunk(id: "f.txt#1", baseStart: 0,
          baseLines: @["b\n"], snapLines: @["X\n"],
          parentLines: parentLines)])])
    let sameSides = ConflictResolution(ok: true, outcome: roProposed,
      plan: planWith(@["X\n"]))
    check not resolutionHasChoice(sameSides)
    let differing = ConflictResolution(ok: true, outcome: roProposed,
      plan: planWith(@["P\n"]))
    check resolutionHasChoice(differing)
    # Only a live proposal can carry a choice.
    check not resolutionHasChoice(ConflictResolution(ok: true,
      outcome: roClean, plan: planWith(@["P\n"])))
    check not resolutionHasChoice(ConflictResolution(ok: false,
      outcome: roRefused, plan: planWith(@["P\n"])))

  test "the request carries only the conflicting hunks and their context":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "l1\nl2\nCONFLICT\nl4\nl5\n"),
        ("clean.txt", "c1\nc2\n")])
      putTree(t.snap, [("f.txt", "l1\nl2\nSNAP-CONFLICT\nl4\nl5\n"),
        ("clean.txt", "c1\nc2\n"), ("snap-only.txt", "snap-new\n")])
      putTree(t.parent, [("f.txt", "l1\nl2\nPARENT-CONFLICT\nl4\nl5\n"),
        ("clean.txt", "c1\nPARENT-CLEAN-SECRET-91\n"),
        ("parent-secret.txt", "PARENT-ONLY-SECRET-7f3\n")])
      let plan = planOf(t)
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("f.txt", ckTextHunks)]
      let cwdBefore = getCurrentDir()
      var recordings: seq[(string, string)] = @[]
      var seenCwd = ""
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        recordings.add (preamble, prompt)
        seenCwd = getCurrentDir()
        (true, "thinking it over\nRESOLVE f.txt#1 snap\ndone", "")
      defer: resolveHook = nil
      let before = treeSnapshot(t)
      let res = resolveSnapPlan(prof, plan)
      check recordings.len == 1
      check seenCwd == cwdBefore  # inference never chdirs out of the snap
      let (preamble, prompt) = recordings[0]
      check preamble == ResolvePreamble
      check "f.txt#1" in prompt
      check "SNAP-CONFLICT" in prompt
      check "PARENT-CONFLICT" in prompt
      check "CONFLICT" in prompt
      check "l5" in prompt  # captured base context travels with the hunk
      # Unrelated parent (and snap) content is absent from the request.
      check "PARENT-ONLY-SECRET-7f3" notin prompt
      check "PARENT-CLEAN-SECRET-91" notin prompt
      check "snap-new" notin prompt
      check "clean.txt" notin prompt
      check res.ok
      check res.outcome == roProposed
      check res.files.len == 1
      check res.files[0].path == "f.txt"
      check res.files[0].content ==
        "l1\nl2\nSNAP-CONFLICT\nl4\nl5\n"
      check res.files[0].decisions.len == 1
      check res.files[0].decisions[0].hunkId == "f.txt#1"
      check res.files[0].decisions[0].choice == hcSnap
      check res.ops.mapIt(it.path) == @["f.txt", "snap-only.txt"]
      let resolvedOp = res.ops.filterIt(it.path == "f.txt")[0]
      check resolvedOp.kind == poWrite
      check resolvedOp.hash == res.files[0].hash
      check resolvedOp.content == res.files[0].content
      # A proposal writes nothing: both trees are byte-identical.
      check treeSnapshot(t) == before
      check readFile(t.parent / "f.txt") ==
        "l1\nl2\nPARENT-CONFLICT\nl4\nl5\n"

  test "reconstruction keeps the parent's disjoint hunks and the chosen side":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "a\nb\nc\nd\ne\nf\ng\n")])
      putTree(t.snap, [("f.txt", "a\nb\nSNAP-C\nd\ne\nf\ng\n")])
      putTree(t.parent, [("f.txt", "a\nb\nPAR-C\nd\ne\nf\nPAR-G\n")])
      var reply = "RESOLVE f.txt#1 snap"
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, reply, "")
      defer: resolveHook = nil
      let plan = planOf(t)
      check plan.conflicts.len == 1
      let snapPick = resolveSnapPlan(prof, plan)
      check snapPick.ok
      check snapPick.outcome == roProposed
      check snapPick.files[0].content ==
        "a\nb\nSNAP-C\nd\ne\nf\nPAR-G\n"
      reply = "RESOLVE f.txt#1 parent"
      let parentPick = resolveSnapPlan(prof, plan)
      check parentPick.ok
      check parentPick.outcome == roProposed
      check parentPick.files[0].content ==
        "a\nb\nPAR-C\nd\ne\nf\nPAR-G\n"
      # The parent-side pick changes nothing relative to the parent, so
      # no operation is planned for that path.
      check parentPick.ops.len == 0

  test "a second process can lock the parent during inference":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "one\ntwo\nthree\n")])
      putTree(t.snap, [("f.txt", "one\nSNAP\nthree\n")])
      putTree(t.parent, [("f.txt", "one\nPARENT\nthree\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 1
      let parentDir = t.parent
      let outFile = t.root / "dirlock-result.txt"
      var childResult = ""
      var probeBefore = probeOsLockHeld(dirLockPathFor(parentDir))
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        let child = startProcess(getAppFilename(),
          args = @["--dirlocktry", parentDir, outFile],
          options = {poStdErrToStdOut})
        discard child.waitForExit()
        child.close()
        childResult = if fileExists(outFile): readFile(outFile) else: ""
        (true, "RESOLVE f.txt#1 snap", "")
      defer: resolveHook = nil
      check not probeBefore
      let res = resolveSnapPlan(prof, plan)
      check res.ok
      check res.outcome == roProposed
      check childResult.startsWith("owned:")
      # No parent lock was kept either: this process can take it now.
      check not probeOsLockHeld(dirLockPathFor(parentDir))
      var lockTaken = true
      try:
        acquireDirLock(parentDir)
      except DirLocked:
        lockTaken = false
      check lockTaken
      if lockTaken:
        check probeOsLockHeld(dirLockPathFor(parentDir))
        releaseActiveDirLock()
      check not probeOsLockHeld(dirLockPathFor(parentDir))
      # The lock holder never saw a write from resolution.
      check readFile(parentDir / "f.txt") == "one\nPARENT\nthree\n"

  test "unsupported binary and type conflicts are refused before any call":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("bin.dat", "a\0b"), ("d", "x\n")])
      putTree(t.snap, [("bin.dat", "a\0c"), ("d/inner.txt", "in\n")])
      putTree(t.parent, [("bin.dat", "a\0d"), ("d", "x\n")])
      let plan = planOf(t)
      check plan.conflicts.mapIt((it.path, it.kind)) ==
        @[("bin.dat", ckBinary), ("d", ckType)]
      var calls = 0
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        inc calls
        (true, "RESOLVE bin.dat#1 snap", "")
      defer: resolveHook = nil
      let before = treeSnapshot(t)
      let res = resolveSnapPlan(prof, plan)
      check calls == 0
      check not res.ok
      check res.outcome == roRefused
      check res.files.len == 0
      check res.ops.len == 0
      check res.refused.mapIt(it.path) == @["bin.dat", "d"]
      check "unsupported conflicts" in res.error
      check "bin.dat (binary)" in res.error
      check "d (type)" in res.error
      check treeSnapshot(t) == before

  test "mode conflicts are refused without a provider call":
    when defined(windows):
      skip()
    else:
      withTrees proc (t: var ThreeTrees) =
        put(t.snap, "m.sh", "echo hi\n")
        put(t.parent, "m.sh", "echo hi\n")
        setFilePermissions(t.parent / "m.sh",
          {fpUserRead, fpUserWrite, fpUserExec})
        let plan = planOf(t)
        check plan.conflicts.mapIt((it.path, it.kind)) ==
          @[("m.sh", ckMode)]
        var calls = 0
        resolveHook = proc (p: Profile, preamble, prompt: string):
            tuple[ok: bool, text: string, err: string] =
          inc calls
          (true, "", "")
        defer: resolveHook = nil
        let before = treeSnapshot(t)
        let res = resolveSnapPlan(prof, plan)
        check calls == 0
        check not res.ok
        check res.outcome == roRefused
        check "m.sh (mode)" in res.error
        check res.ops.len == 0
        check treeSnapshot(t) == before

  test "malformed replies fail validation against the hunk ids":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("a.txt", "one\ntwo\nthree\n"),
        ("b.txt", "one\ntwo\nthree\n")])
      putTree(t.snap, [("a.txt", "one\nSNAP-A\nthree\n"),
        ("b.txt", "one\nSNAP-B\nthree\n")])
      putTree(t.parent, [("a.txt", "one\nPAR-A\nthree\n"),
        ("b.txt", "one\nPAR-B\nthree\n")])
      let plan = planOf(t)
      check plan.conflicts.mapIt(it.path) == @["a.txt", "b.txt"]
      var reply = ""
      var hookOk = true
      var hookErr = ""
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (hookOk, reply, hookErr)
      defer: resolveHook = nil
      let before = treeSnapshot(t)
      type Case = tuple[reply: string; ok: bool; err: string;
                        needle: string]
      let cases: seq[Case] = @[
        ("RESOLVE a.txt#1 snap", true, "", "missing resolution for hunk b.txt#1"),
        ("", true, "", "missing resolution for hunk a.txt#1"),
        ("RESOLVE a.txt#1 snap\nRESOLVE b.txt#1 snap\nRESOLVE ghost#9 snap",
          true, "", "unknown hunk id"),
        ("RESOLVE a.txt#1 snap\nRESOLVE a.txt#1 parent\nRESOLVE b.txt#1 snap",
          true, "", "duplicate resolution for hunk a.txt#1"),
        ("RESOLVE a.txt#1 both\nRESOLVE b.txt#1 snap", true, "",
          "invalid resolution choice"),
        ("RESOLVE a.txt#1\nRESOLVE b.txt#1 snap", true, "",
          "malformed resolution line"),
        ("RESOLVE a.txt#1 snap\nRESOLVE b.txt#1 snap", false, "network down",
          "network down"),
      ]
      for c in cases:
        reply = c.reply
        hookOk = c.ok
        hookErr = c.err
        let res = resolveSnapPlan(prof, plan)
        check not res.ok
        check res.files.len == 0
        check res.ops.len == 0
        check c.needle in res.error
        check res.outcome ==
          (if c.ok: roMalformed else: roCallFailed)
        check treeSnapshot(t) == before

  test "interruption before or during inference leaves both trees intact":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "one\ntwo\nthree\n")])
      putTree(t.snap, [("f.txt", "one\nSNAP\nthree\n")])
      putTree(t.parent, [("f.txt", "one\nPARENT\nthree\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 1
      var calls = 0
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        inc calls
        cancelFlag = true
        (true, "RESOLVE f.txt#1 snap", "")
      defer: resolveHook = nil
      let before = treeSnapshot(t)
      # Cancelled before the call: the provider is never asked.
      cancelFlag = true
      let early = resolveSnapPlan(prof, plan, cancelRequested)
      check calls == 0
      check not early.ok
      check early.outcome == roInterrupted
      check early.files.len == 0
      check early.ops.len == 0
      check treeSnapshot(t) == before
      # Cancelled during inference: the reply is discarded.
      cancelFlag = false
      let mid = resolveSnapPlan(prof, plan, cancelRequested)
      check calls == 1
      check not mid.ok
      check mid.outcome == roInterrupted
      check mid.files.len == 0
      check mid.ops.len == 0
      check treeSnapshot(t) == before
      cancelFlag = false

  test "the proposal shows both sides and gates on explicit approval":
    withTrees proc (t: var ThreeTrees) =
      putTree(t.base, [("f.txt", "one\ntwo\nthree\n"),
        ("b.txt", "one\ntwo\nthree\n")])
      putTree(t.snap, [("f.txt", "one\nSNAP-F\nthree\n"),
        ("b.txt", "one\ntwo\nthree\n")])
      putTree(t.parent, [("f.txt", "one\nPARENT-F\nthree\n")])
      let plan = planOf(t)
      check plan.conflicts.len == 1
      var reply = "RESOLVE f.txt#1 parent"
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, reply, "")
      defer: resolveHook = nil
      let res = resolveSnapPlan(prof, plan)
      check res.ok
      check res.outcome == roProposed
      let rendered = renderResolutionProposal(res)
      check "f.txt#1" in rendered
      check "-> parent" in rendered
      check "SNAP-F" in rendered
      check "PARENT-F" in rendered
      check "base line 2" in rendered
      check "candidate:" in rendered
      check res.files[0].hash in rendered
      var asked = ""
      let approved = approveResolution(res, proc (proposal: string): bool =
        asked = proposal
        true)
      check approved
      check asked == rendered
      let declined = approveResolution(res, proc (proposal: string): bool =
        false)
      check not declined
      # Only a complete proposal is ever shown for approval.
      reply = "RESOLVE nope#1 snap"
      let bad = resolveSnapPlan(prof, plan)
      check bad.outcome == roMalformed
      check renderResolutionProposal(bad) == ""
      var askedBad = false
      let badApproved = approveResolution(bad, proc (proposal: string): bool =
        askedBad = true
        true)
      check not badApproved
      check not askedBad

suite "three-way planner: apply commit phase":
  test "clean batch commits, preserves untouched files and releases the lock":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "added.txt", "new\n")
      writeFile(f.ws / "edit.txt", "snap edit\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 0
      check plan.ops.mapIt(it.path) == @["added.txt", "edit.txt"]
      let res = commitSnapApply(f.ws, plan, plan.ops)
      check res.ok
      check res.outcome == aoCommitted
      check res.attempts == 1
      check not res.lockHeld
      check res.applied.len == 2
      check readFile(f.parent / "added.txt") == "new\n"
      check readFile(f.parent / "edit.txt") == "snap edit\n"
      check readFile(f.parent / "keep.txt") == "keep\n"
      check readFile(f.parent / "a.txt") == "a base\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))
      check validateSnapWorkspace(f.ws).name == "a"

  test "empty batch is a no-op with no lock leak":
    withWorkspace proc (f: var WsFixture) =
      let plan = planSnap(f.ws)
      check plan.ops.len == 0
      let res = commitSnapApply(f.ws, plan, plan.ops)
      check res.ok
      check res.outcome == aoNoChanges
      check res.attempts == 1
      check not res.lockHeld
      check res.applied.len == 0
      check readFile(f.parent / "edit.txt") == "edit base\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))

  test "lock contention times out without releasing the holder's lock":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "new.txt", "snap\n")
      let plan = planSnap(f.ws)
      let parentCanon = canonicalPath(f.parent)
      acquireDirLock(parentCanon)
      defer: releaseDirLock(parentCanon)
      let res = commitSnapApply(f.ws, plan, plan.ops,
        ApplyCommitOptions(lockWaitMs: 80, lockPollMs: 10))
      check not res.ok
      check res.outcome == aoBusy
      check res.attempts == 1
      check not res.lockHeld
      check not fileExists(f.parent / "new.txt")
      check probeOsLockHeld(dirLockPathFor(parentCanon))
      releaseDirLock(parentCanon)
      check not probeOsLockHeld(dirLockPathFor(parentCanon))

  test "bounded lock wait commits once a competing holder releases":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "new.txt", "snap\n")
      let plan = planSnap(f.ws)
      let parentCanon = canonicalPath(f.parent)
      let ready = f.root / "ready.txt"
      let child = startProcess(getAppFilename(),
        args = @["--dirhold", parentCanon, ready, "300"],
        options = {poStdErrToStdOut})
      var waited = 0
      while not fileExists(ready) and waited < 3000:
        sleep(10)
        waited += 10
      check fileExists(ready)
      check readFile(ready).startsWith("held:")
      check probeOsLockHeld(dirLockPathFor(parentCanon))
      let res = commitSnapApply(f.ws, plan, plan.ops,
        ApplyCommitOptions(lockWaitMs: 2000, lockPollMs: 20))
      let code = waitForExit(child)
      child.close()
      check code == 0
      check res.ok
      check res.outcome == aoCommitted
      check res.attempts == 1
      check readFile(f.parent / "new.txt") == "snap\n"
      check not probeOsLockHeld(dirLockPathFor(parentCanon))

  test "parent-only edit between plan and commit is preserved":
    withWorkspace proc (f: var WsFixture) =
      writeFile(f.ws / "edit.txt", "snap edit\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 0
      check plan.ops.mapIt(it.path) == @["edit.txt"]
      writeFile(f.parent / "keep.txt", "parent keep edit\n")
      let res = commitSnapApply(f.ws, plan, plan.ops)
      check res.ok
      check res.outcome == aoCommitted
      check res.attempts == 2
      check readFile(f.parent / "keep.txt") == "parent keep edit\n"
      check readFile(f.parent / "edit.txt") == "snap edit\n"
      check readFile(f.parent / "a.txt") == "a base\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))

  test "concurrent parent creation at a planned addition is not overwritten":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "new.txt", "snap\n")
      let plan = planSnap(f.ws)
      check plan.ops.mapIt(it.path) == @["new.txt"]
      writeFile(f.parent / "new.txt", "parent created\n")
      let res = commitSnapApply(f.ws, plan, plan.ops)
      check not res.ok
      check res.outcome == aoUnapproved
      check res.attempts == 1
      check res.error.contains("new.txt")
      check readFile(f.parent / "new.txt") == "parent created\n"
      check not res.lockHeld
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))
      check validateSnapWorkspace(f.ws).name == "a"

  test "concurrent creation with identical bytes converges as a no-op":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "new.txt", "same\n")
      let plan = planSnap(f.ws)
      writeFile(f.parent / "new.txt", "same\n")
      let res = commitSnapApply(f.ws, plan, plan.ops)
      check res.ok
      check res.outcome == aoNoChanges
      check res.attempts == 2
      check readFile(f.parent / "new.txt") == "same\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))

  test "symlink swap of a parent directory is refused after bounded retries":
    withWorkspace proc (f: var WsFixture) =
      put(f.ws, "sub/new.txt", "snap\n")
      let plan = planSnap(f.ws)
      check plan.ops.mapIt(it.path) == @["sub/new.txt"]
      let outside = f.root / "outside"
      createDir(outside)
      writeFile(outside / "new.txt", "outside\n")
      if not trySymlink(outside, f.parent / "sub"):
        skip()
        return
      defer: dropLink(f.parent / "sub")
      let res = commitSnapApply(f.ws, plan, plan.ops,
        ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10, maxAttempts: 3))
      check not res.ok
      check res.outcome == aoDrift
      check res.attempts == 3
      check symlinkExists(f.parent / "sub")
      check readFile(outside / "new.txt") == "outside\n"
      check not res.lockHeld
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))
      check validateSnapWorkspace(f.ws).name == "a"

  test "symlink swap of a target file refuses without writing through it":
    withWorkspace proc (f: var WsFixture) =
      writeFile(f.ws / "edit.txt", "snap edit\n")
      let plan = planSnap(f.ws)
      let outside = f.root / "outside.txt"
      writeFile(outside, "edit base\n")
      removeFile(f.parent / "edit.txt")
      if not trySymlink(outside, f.parent / "edit.txt"):
        skip()
        return
      defer: dropLink(f.parent / "edit.txt")
      let res = commitSnapApply(f.ws, plan, plan.ops,
        ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10))
      check not res.ok
      check res.outcome == aoUnapproved
      check res.attempts == 1
      check symlinkExists(f.parent / "edit.txt")
      check readFile(outside) == "edit base\n"
      check not res.lockHeld
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))

  test "mid-batch failure restores the parent and keeps recoverable backups":
    withWorkspace proc (f: var WsFixture) =
      removeFile(f.ws / "a.txt")
      writeFile(f.ws / "edit.txt", "snap edit\n")
      writeFile(f.ws / "keep.txt", "snap keep\n")
      put(f.ws, "bdir/created.txt", "created\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 0
      check plan.ops.mapIt(it.path) ==
        @["a.txt", "bdir/created.txt", "edit.txt", "keep.txt"]
      let parentCanon = canonicalPath(f.parent)
      storeFaultPath(applyFailPathBuf, applyFailPathLen, "keep.txt")
      let lockProbe = dirLockPathFor(parentCanon)
      storeFaultPath(faultLockProbeBuf, faultLockProbeLen, lockProbe)
      faultLockSeen = false
      applyFaultHook = failApplyHook
      defer:
        applyFaultHook = nil
        applyFailPathLen = 0
        faultLockProbeLen = 0
      let res = commitSnapApply(f.ws, plan, plan.ops,
        ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10))
      check faultLockSeen  # the parent lock was held while applying
      check not res.ok
      check res.outcome == aoFailed
      check res.restored
      check res.error.contains("injected apply failure")
      check res.error.contains("keep.txt")
      check res.backupDir.len > 0
      check res.backupDir.startsWith(canonicalPath(f.ws))
      # The parent is back to its exact pre-batch tree: no temp files,
      # the removed file restored, the written file rolled back, the
      # created directory pruned.
      check filesUnder(f.parent).filterIt(not it.startsWith(".3code/")) ==
        @["a.txt", "edit.txt", "keep.txt"]
      check not dirExists(f.parent / ".3code" / "apply")
      check readFile(f.parent / "a.txt") == "a base\n"
      check readFile(f.parent / "edit.txt") == "edit base\n"
      check readFile(f.parent / "keep.txt") == "keep\n"
      check not dirExists(f.parent / "bdir")
      # Backups inside the snap mirror every original parent byte.
      check readFile(res.backupDir / "a.txt") == "a base\n"
      check readFile(res.backupDir / "edit.txt") == "edit base\n"
      check readFile(res.backupDir / "keep.txt") == "keep\n"
      check not dirExists(applyWorkDirFor(f.ws) / "staging")
      # The snap and its edits are still intact and recoverable.
      check validateSnapWorkspace(f.ws).name == "a"
      check readFile(f.ws / "edit.txt") == "snap edit\n"
      check readFile(f.ws / "keep.txt") == "snap keep\n"
      check fileExists(f.ws / "bdir" / "created.txt")
      check not res.lockHeld
      check not probeOsLockHeld(lockProbe)
      # Retrying after clearing the fault commits the same approved batch.
      applyFaultHook = nil
      applyFailPathLen = 0
      let retry = commitSnapApply(f.ws, plan, plan.ops)
      check retry.ok
      check retry.outcome == aoCommitted
      check retry.attempts == 1
      check not fileExists(f.parent / "a.txt")
      check readFile(f.parent / "edit.txt") == "snap edit\n"
      check readFile(f.parent / "keep.txt") == "snap keep\n"
      check readFile(f.parent / "bdir" / "created.txt") == "created\n"
      check not dirExists(applyWorkDirFor(f.ws))
      check not probeOsLockHeld(dirLockPathFor(parentCanon))

  test "drift replan reconfirms an unchanged resolution and applies it":
    withWorkspace proc (f: var WsFixture) =
      let prof = Profile(name: "stub", family: "glm", model: "stub-model")
      writeFile(f.ws / "edit.txt", "snap line\n")
      writeFile(f.parent / "edit.txt", "parent line\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 1
      check plan.conflicts[0].kind == ckTextHunks
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, "RESOLVE edit.txt#1 snap", "")
      defer: resolveHook = nil
      let resolved = resolveSnapPlan(prof, plan)
      check resolved.ok
      check resolved.outcome == roProposed
      check resolved.ops.mapIt(it.path) == @["edit.txt"]
      let approvedOps = resolved.ops
      writeFile(f.parent / "keep.txt", "parent keep edit\n")
      var reconfirmCalls = 0
      var sawSameConflicts = false
      let options = ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10,
        reconfirm: proc (newPlan: SnapPlan;
            previousOps: seq[PlanOp]): ApplyReconfirmResult =
          inc reconfirmCalls
          sawSameConflicts = conflictsEqual(plan, newPlan)
          var opsOut = newPlan.ops
          for op in approvedOps:
            opsOut.add op
          ApplyReconfirmResult(ok: true, ops: opsOut))
      let res = commitSnapApply(f.ws, plan, approvedOps, options)
      check res.ok
      check res.outcome == aoCommitted
      check res.attempts == 2
      check reconfirmCalls == 1
      check sawSameConflicts
      check readFile(f.parent / "edit.txt") == "snap line\n"
      check readFile(f.parent / "keep.txt") == "parent keep edit\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))

  test "a changed resolution must be reconfirmed before applying":
    withWorkspace proc (f: var WsFixture) =
      let prof = Profile(name: "stub", family: "glm", model: "stub-model")
      writeFile(f.ws / "edit.txt", "snap line\n")
      writeFile(f.parent / "edit.txt", "parent line\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 1
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, "RESOLVE edit.txt#1 snap", "")
      defer: resolveHook = nil
      let resolved = resolveSnapPlan(prof, plan)
      check resolved.ok
      check resolved.outcome == roProposed
      writeFile(f.parent / "edit.txt", "parent line two\n")
      var reconfirmCalls = 0
      var sawSameConflicts = true
      let options = ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10,
        reconfirm: proc (newPlan: SnapPlan;
            previousOps: seq[PlanOp]): ApplyReconfirmResult =
          inc reconfirmCalls
          sawSameConflicts = conflictsEqual(plan, newPlan)
          ApplyReconfirmResult(ok: false,
            error: "resolution changed; ask again"))
      let res = commitSnapApply(f.ws, plan, resolved.ops, options)
      check not res.ok
      check res.outcome == aoUnapproved
      check res.attempts == 1
      check reconfirmCalls == 1
      check not sawSameConflicts
      check res.error == "resolution changed; ask again"
      check readFile(f.parent / "edit.txt") == "parent line two\n"
      check readFile(f.ws / "edit.txt") == "snap line\n"
      check not res.lockHeld
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))
      check validateSnapWorkspace(f.ws).name == "a"

  test "a changed resolution can be reconfirmed through the provider":
    withWorkspace proc (f: var WsFixture) =
      let prof = Profile(name: "stub", family: "glm", model: "stub-model")
      writeFile(f.ws / "edit.txt", "snap line\n")
      writeFile(f.parent / "edit.txt", "parent line\n")
      let plan = planSnap(f.ws)
      check plan.conflicts.len == 1
      var hookReply = "RESOLVE edit.txt#1 snap"
      resolveHook = proc (p: Profile, preamble, prompt: string):
          tuple[ok: bool, text: string, err: string] =
        (true, hookReply, "")
      defer: resolveHook = nil
      let resolved = resolveSnapPlan(prof, plan)
      check resolved.ok
      check resolved.outcome == roProposed
      writeFile(f.parent / "edit.txt", "parent line two\n")
      var reconfirmCalls = 0
      var providerCalls = 0
      let options = ApplyCommitOptions(lockWaitMs: 200, lockPollMs: 10,
        reconfirm: proc (newPlan: SnapPlan;
            previousOps: seq[PlanOp]): ApplyReconfirmResult =
          inc reconfirmCalls
          if conflictsEqual(plan, newPlan):
            return ApplyReconfirmResult(ok: true, ops: previousOps)
          hookReply = "RESOLVE edit.txt#1 parent"
          inc providerCalls
          let again = resolveSnapPlan(prof, newPlan)
          if not again.ok:
            return ApplyReconfirmResult(ok: false, error: again.error)
          if not approveResolution(again,
              proc (proposal: string): bool = true):
            return ApplyReconfirmResult(ok: false,
              error: "resolution not approved")
          ApplyReconfirmResult(ok: true, ops: again.ops))
      let res = commitSnapApply(f.ws, plan, resolved.ops, options)
      check res.ok
      check res.outcome == aoNoChanges
      check res.attempts == 2
      check reconfirmCalls == 1
      check providerCalls == 1
      check readFile(f.parent / "edit.txt") == "parent line two\n"
      check readFile(f.ws / "edit.txt") == "snap line\n"
      check not probeOsLockHeld(dirLockPathFor(canonicalPath(f.parent)))
      check not dirExists(applyWorkDirFor(f.ws))
