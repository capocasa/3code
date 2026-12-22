## Unit tests for burst workspaces (`.3code/burst/` shared wave base) and the
## 3-tier automatic merge pipeline (`burstmerge.nim`):
##   Tier 1: deterministic 3-way merge (0 tokens)
##   Tier 2: contextless AI side-call supporting snap, parent, synthesized merge,
##           and text add-add conflicts
##   Tier 3: tool-using agent fallback for structural conflicts + workspace
##           preservation on failure.

import std/[os, strutils, tables, unittest]
import threecode/[types, ignore, workspace, snaplanner, burstmerge]

proc newTempDir(tag: string): string =
  result = getTempDir() / ("3code_burstmerge_test_" & tag & "_" & $getCurrentProcessId())
  if dirExists(result): removeDir(result)
  createDir(result)

suite "burst shared wave base and workspaces":
  test "createBurstWaveBase uses .3code/bursts (not .3code/snaps) with cache markers":
    let root = newTempDir("wavebase")
    defer: removeDir(root)
    writeFile(root / "hello.txt", "line1\nline2\n")
    createDir(root / "sub")
    writeFile(root / "sub" / "a.nim", "echo 1\n")

    let wave = createBurstWaveBase(root, "run1")
    check wave.ok
    check wave.runDir.startsWith(burstDirFor(root))
    check not dirExists(snapsDirFor(root))
    check fileExists(burstDirFor(root) / CacheIgnoreName)
    check fileExists(burstDirFor(root) / CacheTagName)
    check fileExists(wave.baseDir / "hello.txt")

    let w1 = createBurstWorkerWorkspace(wave, "w1")
    let w2 = createBurstWorkerWorkspace(wave, "w2")
    check w1.ok and w2.ok
    check readFile(w1.path / "hello.txt") == "line1\nline2\n"
    check readFile(w2.path / "sub" / "a.nim") == "echo 1\n"

    # Editing w1 does not touch wave.baseDir, w2, or parent
    writeFile(w1.path / "hello.txt", "changed\n")
    check readFile(wave.baseDir / "hello.txt") == "line1\nline2\n"
    check readFile(w2.path / "hello.txt") == "line1\nline2\n"
    check readFile(root / "hello.txt") == "line1\nline2\n"

    check removeBurstWorkerWorkspace(w1.path)
    check removeBurstWorkerWorkspace(w2.path)
    cleanupBurstRunDir(wave)
    check not dirExists(wave.runDir)

suite "burst 3-tier automatic merge":
  test "Tier 1 merges disjoint files and disjoint hunks cleanly with zero AI calls":
    let root = newTempDir("tier1")
    defer: removeDir(root)
    writeFile(root / "shared.nim",
      "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n")
    writeFile(root / "a.nim", "a0\n")
    writeFile(root / "b.nim", "b0\n")

    let wave = createBurstWaveBase(root, "t1")
    check wave.ok
    let w1 = createBurstWorkerWorkspace(wave, "w1")
    let w2 = createBurstWorkerWorkspace(wave, "w2")
    check w1.ok and w2.ok

    # Worker 1 edits top of shared.nim + a.nim
    writeFile(w1.path / "shared.nim",
      "LINE1_W1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10\n")
    writeFile(w1.path / "a.nim", "a_from_w1\n")

    # Worker 2 edits bottom of shared.nim + b.nim
    writeFile(w2.path / "shared.nim",
      "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nLINE10_W2\n")
    writeFile(w2.path / "b.nim", "b_from_w2\n")

    var aiCalls = 0
    burstMergeHook = proc(p: Profile; pre, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      inc aiCalls
      (false, "", "should not call AI for clean merge")
    defer: burstMergeHook = nil

    let pol = parsePolicyText(wave.policyText)
    let r1 = applyBurstWorkspace(Profile(), wave.baseDir, w1.path, root, pol, "task 1")
    check r1.ok
    check r1.tier == bmtClean
    let r2 = applyBurstWorkspace(Profile(), wave.baseDir, w2.path, root, pol, "task 2")
    check r2.ok
    check r2.tier == bmtClean
    check aiCalls == 0

    let finalShared = readFile(root / "shared.nim")
    check "LINE1_W1" in finalShared
    check "LINE10_W2" in finalShared
    check readFile(root / "a.nim") == "a_from_w1\n"
    check readFile(root / "b.nim") == "b_from_w2\n"

  test "Tier 2 synthesizes overlapping text hunks AND text add-add conflicts":
    let root = newTempDir("tier2")
    defer: removeDir(root)
    writeFile(root / "imports.nim", "import std/os\n\necho \"hi\"\n")

    let wave = createBurstWaveBase(root, "t2")
    check wave.ok
    let w1 = createBurstWorkerWorkspace(wave, "w1")
    let w2 = createBurstWorkerWorkspace(wave, "w2")
    check w1.ok and w2.ok

    # Worker 1 adds import strutils and creates new_mod.nim
    writeFile(w1.path / "imports.nim", "import std/os\nimport std/strutils\n\necho \"hi\"\n")
    writeFile(w1.path / "new_mod.nim", "proc fromW1*() = discard\n")

    # Worker 2 adds import tables at same spot and ALSO creates new_mod.nim
    writeFile(w2.path / "imports.nim", "import std/os\nimport std/tables\n\necho \"hi\"\n")
    writeFile(w2.path / "new_mod.nim", "proc fromW2*() = discard\n")

    let pol = parsePolicyText(wave.policyText)
    # Worker 1 lands cleanly first
    let r1 = applyBurstWorkspace(Profile(), wave.baseDir, w1.path, root, pol, "add strutils + fromW1")
    check r1.ok
    check r1.tier == bmtClean

    # Worker 2 hits BOTH overlapping hunk in imports.nim AND add-add on new_mod.nim!
    var sawPrompt = ""
    burstMergeHook = proc(p: Profile; pre, prompt: string):
        tuple[ok: bool, text: string, err: string] =
      sawPrompt = prompt
      let reply = """RESOLVE imports.nim#1 merge
<<<MERGE imports.nim#1
import std/strutils
import std/tables
MERGE>>>
RESOLVE add-add:new_mod.nim merge
<<<MERGE add-add:new_mod.nim
proc fromW1*() = discard
proc fromW2*() = discard
MERGE>>>"""
      (true, reply, "")
    defer: burstMergeHook = nil

    let r2 = applyBurstWorkspace(Profile(), wave.baseDir, w2.path, root, pol, "add tables + fromW2")
    check r2.ok
    check r2.tier == bmtSideCall
    check "imports.nim" in r2.resolvedConflicts
    check "new_mod.nim" in r2.resolvedConflicts
    check "add tables + fromW2" in sawPrompt

    let mergedImports = readFile(root / "imports.nim")
    check "import std/os" in mergedImports
    check "import std/strutils" in mergedImports
    check "import std/tables" in mergedImports
    let mergedNew = readFile(root / "new_mod.nim")
    check "proc fromW1*()" in mergedNew
    check "proc fromW2*()" in mergedNew

  test "parseBurstMergeReply strictly validates ids and blocks":
    let good = parseBurstMergeReply(
      "RESOLVE a.nim#1 snap\nRESOLVE b.nim#1 parent\n",
      @["a.nim#1", "b.nim#1"])
    check good.ok
    check good.decisions["a.nim#1"].kind == bhcSnap
    check good.decisions["b.nim#1"].kind == bhcParent

    check not parseBurstMergeReply("RESOLVE a.nim#1 snap\n", @["a.nim#1", "b.nim#1"]).ok
    check not parseBurstMergeReply("RESOLVE bogus#1 snap\n", @["a.nim#1"]).ok
    check not parseBurstMergeReply("RESOLVE a.nim#1 merge\n<<<MERGE a.nim#1\nfoo\n", @["a.nim#1"]).ok

  test "Tier 3 escalates structural edit-delete conflicts and preserves workspace on failure":
    let root = newTempDir("tier3")
    defer: removeDir(root)
    writeFile(root / "legacy.nim", "old\n")
    writeFile(root / "clean.nim", "c0\n")

    let wave = createBurstWaveBase(root, "t3")
    check wave.ok
    let w1 = createBurstWorkerWorkspace(wave, "w1")
    let w2 = createBurstWorkerWorkspace(wave, "w2")
    check w1.ok and w2.ok

    # Worker 1 deletes legacy.nim
    removeFile(w1.path / "legacy.nim")
    # Worker 2 edits legacy.nim AND edits clean.nim
    writeFile(w2.path / "legacy.nim", "updated_by_w2\n")
    writeFile(w2.path / "clean.nim", "c_from_w2\n")

    let pol = parsePolicyText(wave.policyText)
    check applyBurstWorkspace(Profile(), wave.baseDir, w1.path, root, pol, "delete legacy").ok

    # Without a fallback, Tier 3 fails gracefully and preserves w2.path
    # while STILL having landed the clean non-conflicting file clean.nim!
    let rFail = applyBurstWorkspace(Profile(), wave.baseDir, w2.path, root, pol, "edit legacy")
    check not rFail.ok
    check rFail.tier == bmtFailed
    check rFail.preservedWorkspace == w2.path
    check dirExists(w2.path)
    check readFile(root / "clean.nim") == "c_from_w2\n"

    # With Tier 3 agent fallback succeeding:
    var sawConflicts: seq[PlanConflict]
    let rOk = applyBurstWorkspace(
      Profile(), wave.baseDir, w2.path, root, pol, "edit legacy",
      agentFallback = proc(pDir, bDir, wDir, tText: string;
                           conflicts: seq[PlanConflict];
                           u: var Usage): tuple[ok: bool, summary: string, err: string] =
        sawConflicts = conflicts
        writeFile(pDir / "legacy.nim", "reconciled\n")
        (true, "reconciled legacy.nim", ""))
    check rOk.ok
    check rOk.tier == bmtAgentFallback
    check sawConflicts.len == 1
    check sawConflicts[0].kind == ckEditDelete
    check readFile(root / "legacy.nim") == "reconciled\n"
