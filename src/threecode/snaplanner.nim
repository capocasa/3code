## Pure deterministic three-way planner for snapshot apply.
##
## The planner reads three trees — the immutable base captured at snap
## creation (`<ws>/.3code/snapshot/`), the current snap working tree and
## the current parent tree — and decides what to write back to the
## parent. It never writes a file, takes a lock or calls a model:
##
## * a target the snap left alone keeps whatever the parent has now
##   (parent-only additions, edits, removals and type changes are
##   preserved);
## * identical changes on both sides (or a snapshot change against an
##   unchanged parent) become an operation, or nothing when the parent
##   already holds the converged state;
## * disjoint text changes are merged automatically with a line-level
##   three-way merge that keeps exact line terminators (including a
##   missing final newline);
## * overlapping text hunks, binary divergence, add/add, edit/delete,
##   type and mode disagreements come back as structured unresolved
##   cases with stable hunk ids — nothing is applied for those paths.
##
## Every target records the parent's content hash, absence or type next
## to its own base and snap observations, so a commit phase can
## revalidate the parent under its lock without re-planning blindly.

import std/[algorithm, os, strutils, tables, times]
import std/sha1
import threecode/[ignore, types, workspace]
from threecode/session import acquireDirLock, releaseDirLock, DirLocked

type
  PlanKind* = enum
    pkAbsent ## the path does not exist in this side
    pkFile
    pkDir
    pkLink

  TargetFingerprint* = object
    ## What one side holds at a target path. `hash` is the lowercase
    ## SHA-1 of the file bytes (or of the symlink target for `pkLink`),
    ## `size` the byte count (0 for absence/dir), `executable` the owner
    ## execute bit (`pkFile` only).
    kind*: PlanKind
    hash*: string
    size*: int
    executable*: bool

  TargetRecord* = object
    ## One target path with all three recorded sides.
    path*: string
    base*: TargetFingerprint
    snap*: TargetFingerprint
    parent*: TargetFingerprint

  PlanOpKind* = enum
    poWrite  ## create or replace `path` with `content`/`executable`
    poRemove ## delete `path` (parent holds the unchanged base bytes)

  PlanOp* = object
    ## One planned parent operation. `content` and `hash` are set for
    ## `poWrite`; `poRemove` carries only the path.
    path*: string
    kind*: PlanOpKind
    content*: string
    hash*: string
    executable*: bool

  ConflictKind* = enum
    ckTextHunks   ## overlapping text hunks (resolvable hunk by hunk)
    ckBinary      ## binary content divergence (either side binary)
    ckAddAdd      ## both sides added different content at the path
    ckEditDelete  ## snap changed the path, parent deleted it
    ckDeleteEdit  ## snap deleted the path, parent changed it
    ckType        ## file/dir/link disagreement, or unsupported type change
    ckMode        ## executable-bit disagreement without a base

  TextHunk* = object
    ## One overlapping hunk cluster in base coordinates. `baseLines`,
    ## `snapLines` and `parentLines` are full line lists with their
    ## original terminators; `baseStart` is the 0-based line index of
    ## `baseLines[0]` (or the insertion point when `baseLines` is
    ## empty). `id` is stable for a given plan (`<path>#<n>`).
    id*: string
    baseStart*: int
    baseLines*: seq[string]
    snapLines*: seq[string]
    parentLines*: seq[string]
    contextBefore*: seq[string]
    contextAfter*: seq[string]

  PlanConflict* = object
    ## One structured unresolved case. `hunks` is populated for
    ## `ckTextHunks`; every other kind carries an empty list.
    id*: string
    path*: string
    kind*: ConflictKind
    hunks*: seq[TextHunk]

  SnapPlan* = object
    ## The complete pure plan: every target recorded (sorted by path),
    ## the operations to apply (sorted by path) and the unresolved
    ## cases (sorted by path, kind, id).
    base*: string
    workspace*: string
    parent*: string
    targets*: seq[TargetRecord]
    ops*: seq[PlanOp]
    conflicts*: seq[PlanConflict]
    policy*: SnapshotPolicy  ## the policy used to select snap and parent

proc hasUnresolved*(plan: SnapPlan): bool =
  ## True when any unresolved case remains (the plan is not directly
  ## applicable).
  plan.conflicts.len > 0

# ---------------------------------------------------------------------------
# Fingerprints
# ---------------------------------------------------------------------------

proc hashBytes(data: string): string =
  ($secureHash(data)).toLowerAscii

proc joinRel(root, rel: string): string =
  root / rel.replace('/', DirSep)

proc linkFingerprintAt(path: string): TargetFingerprint =
  result.kind = pkLink
  var target = ""
  try:
    target = expandSymlink(ioPath(path))
  except CatchableError:
    target = ""
  result.hash = hashBytes(target)
  result.size = target.len

proc readTreeBytes(root, rel: string): string =
  let abs =
    try: extTarget(root, rel)
    except ValueError as e:
      raise newException(ValueError,
        "planned target is not readable inside its tree: " & e.msg)
  readFile(abs)

proc fileFingerprint(root, rel: string): TargetFingerprint =
  let abs =
    try: extTarget(root, rel)
    except ValueError as e:
      raise newException(ValueError,
        "snapshot target is not readable inside its tree: " & e.msg)
  let fi = getFileInfo(abs)
  result.kind = pkFile
  result.hash = ($secureHashFile(abs)).toLowerAscii
  result.size = fi.size.int
  result.executable = fpUserExec in fi.permissions

proc scanRawTree(root: string): Table[string, TargetFingerprint] =
  ## Base store scan: the captured bytes are already the selected set,
  ## so every file (and stray link) under the store is a target.
  result = initTable[string, TargetFingerprint]()
  var stack: seq[(string, string)] = @[(root, "")]
  while stack.len > 0:
    let (dir, relDir) = stack.pop()
    for kind, rawPath in walkDir(ioPath(dir), checkDir = false,
                                 skipSpecial = true):
      let p = plainPath(rawPath)
      let name = p.lastPathPart
      let rel = if relDir.len == 0: name else: relDir & "/" & name
      case kind
      of pcDir:
        stack.add (p, rel)
      of pcFile:
        result[rel] = fileFingerprint(root, rel)
      of pcLinkToFile, pcLinkToDir:
        result[rel] = linkFingerprintAt(p)

proc scanSelectedTree(root: string;
                      policy: SnapshotPolicy): Table[string, TargetFingerprint] =
  ## Selected files of a live tree under the pinned snapshot policy.
  ## Links and directories are never selected (they are probed only for
  ## type conflicts at target paths).
  result = initTable[string, TargetFingerprint]()
  var pol = policy
  let walked = walkTree(root, pol)
  for p in walked.keys:
    let rel = relativePath(p, root).replace('\\', '/')
    result[rel] =
      try: fileFingerprint(root, rel)
      except CatchableError: TargetFingerprint(kind: pkAbsent)

proc stateAt(root, rel: string;
             files: Table[string, TargetFingerprint]): TargetFingerprint =
  ## One side's state at `rel`: the selected file map first, then a
  ## non-following probe for directories and links. Regular files the
  ## policy excluded read as absent — ignored content is not a target.
  if files.hasKey(rel):
    return files[rel]
  let abs = joinRel(root, rel)
  if symlinkExists(ioPath(abs)):
    return linkFingerprintAt(abs)
  if dirExists(ioPath(abs)):
    return TargetFingerprint(kind: pkDir)
  TargetFingerprint(kind: pkAbsent)

proc sameContent(a, b: TargetFingerprint): bool =
  ## Same kind and same bytes/target, ignoring the execute bit.
  if a.kind != b.kind: return false
  case a.kind
  of pkFile, pkLink: a.hash == b.hash
  else: true

proc sameState(a, b: TargetFingerprint): bool =
  if not sameContent(a, b): return false
  if a.kind == pkFile: a.executable == b.executable
  else: true

proc mergeExec(base, snap, parent: bool): tuple[ok: bool; value: bool] =
  if snap == base: return (true, parent)
  if parent == base: return (true, snap)
  if snap == parent: return (true, snap)
  (false, base)

# ---------------------------------------------------------------------------
# Text detection and line handling
# ---------------------------------------------------------------------------

proc splitLinesKeepEnds(s: string): seq[string] =
  ## Lines with their `\n` terminators kept, so joining reproduces the
  ## exact bytes — including a file that lacks a final newline.
  var i = 0
  while i < s.len:
    let start = i
    while i < s.len and s[i] != '\n':
      inc i
    if i < s.len:
      inc i  # include the newline
    result.add s[start ..< i]

proc isBinaryBytes(s: string): bool =
  ## Deterministic binary heuristic: NUL or invalid UTF-8.
  if '\0' in s: return true
  var i = 0
  while i < s.len:
    let b = ord(s[i])
    if b < 0x80:
      inc i
    elif b >= 0xC2 and b <= 0xDF:
      if i + 1 >= s.len or (ord(s[i + 1]) and 0xC0) != 0x80: return true
      i += 2
    elif b >= 0xE0 and b <= 0xEF:
      if i + 2 >= s.len: return true
      let b1 = ord(s[i + 1])
      let b2 = ord(s[i + 2])
      if (b1 and 0xC0) != 0x80 or (b2 and 0xC0) != 0x80: return true
      if b == 0xE0 and b1 < 0xA0: return true
      if b == 0xED and b1 >= 0xA0: return true
      i += 3
    elif b >= 0xF0 and b <= 0xF4:
      if i + 3 >= s.len: return true
      let b1 = ord(s[i + 1])
      let b2 = ord(s[i + 2])
      let b3 = ord(s[i + 3])
      if (b1 and 0xC0) != 0x80 or (b2 and 0xC0) != 0x80 or
          (b3 and 0xC0) != 0x80: return true
      if b == 0xF0 and b1 < 0x90: return true
      if b == 0xF4 and b1 >= 0x90: return true
      i += 4
    else:
      return true
  false

# ---------------------------------------------------------------------------
# Line diff (Myers) and hunk merging
# ---------------------------------------------------------------------------

type
  Hunk = object
    baseStart: int  ## 0-based line index in base
    baseCount: int  ## number of base lines replaced (0 for an insertion)
    lines: seq[string]

  EditKind = enum ekEqual, ekDelete, ekInsert
  Edit = object
    kind: EditKind
    line: string

proc myersEdits(a, b: seq[string]): seq[Edit] =
  let n = a.len
  let m = b.len
  if n == 0:
    for line in b:
      result.add Edit(kind: ekInsert, line: line)
    return
  if m == 0:
    for line in a:
      result.add Edit(kind: ekDelete, line: line)
    return
  let maxD = n + m
  let off = maxD + 1
  var v = newSeq[int](2 * off + 3)
  var trace: seq[seq[int]] = @[]
  var dFound = -1
  for d in 0 .. maxD:
    trace.add v
    var k = -d
    while k <= d:
      var x: int
      if k == -d or (k != d and v[k - 1 + off] < v[k + 1 + off]):
        x = v[k + 1 + off]
      else:
        x = v[k - 1 + off] + 1
      var y = x - k
      while x < n and y < m and a[x] == b[y]:
        inc x
        inc y
      v[k + off] = x
      if x >= n and y >= m:
        dFound = d
        break
      k += 2
    if dFound >= 0:
      break
  var edits: seq[Edit] = @[]
  var x = n
  var y = m
  var d = dFound
  while d > 0:
    let vPrev = trace[d]
    let k = x - y
    var prevK: int
    if k == -d or (k != d and vPrev[k - 1 + off] < vPrev[k + 1 + off]):
      prevK = k + 1
    else:
      prevK = k - 1
    let prevX = vPrev[prevK + off]
    let prevY = prevX - prevK
    while x > prevX and y > prevY:
      edits.add Edit(kind: ekEqual, line: a[x - 1])
      dec x
      dec y
    if x == prevX:
      edits.add Edit(kind: ekInsert, line: b[y - 1])
      dec y
    else:
      edits.add Edit(kind: ekDelete, line: a[x - 1])
      dec x
    dec d
  while x > 0 and y > 0:
    edits.add Edit(kind: ekEqual, line: a[x - 1])
    dec x
    dec y
  result = edits
  result.reverse()

proc diffHunks(base, side: seq[string]): seq[Hunk] =
  ## Base-relative hunks turning `base` into `side`.
  var pre = 0
  while pre < base.len and pre < side.len and base[pre] == side[pre]:
    inc pre
  var suf = 0
  while suf < base.len - pre and suf < side.len - pre and
      base[base.len - 1 - suf] == side[side.len - 1 - suf]:
    inc suf
  let a = if pre < base.len - suf: base[pre ..< base.len - suf] else: @[]
  let b = if pre < side.len - suf: side[pre ..< side.len - suf] else: @[]
  if a.len == 0 and b.len == 0:
    return @[]
  let edits = myersEdits(a, b)
  var basePos = pre
  var i = 0
  while i < edits.len:
    if edits[i].kind == ekEqual:
      inc basePos
      inc i
      continue
    let hStart = basePos
    var delCount = 0
    var insLines: seq[string] = @[]
    while i < edits.len and edits[i].kind != ekEqual:
      if edits[i].kind == ekDelete:
        inc delCount
        inc basePos
      else:
        insLines.add edits[i].line
      inc i
    result.add Hunk(baseStart: hStart, baseCount: delCount, lines: insLines)

proc hunkEnd(h: Hunk): int = h.baseStart + h.baseCount

proc hunksOverlap(a, b: Hunk): bool =
  let a0 = a.baseStart
  let a1 = hunkEnd(a)
  let b0 = b.baseStart
  let b1 = hunkEnd(b)
  if a0 == a1 and b0 == b1:
    # Two insertions at the same point interact; at different points
    # they are disjoint.
    return a0 == b0
  if a0 == a1:
    # An insertion conflicts only when strictly inside the replaced span.
    return b0 < a0 and a0 < b1
  if b0 == b1:
    return a0 < b0 and b0 < a1
  max(a0, b0) < min(a1, b1)

proc hunksIdentical(a, b: Hunk): bool =
  a.baseStart == b.baseStart and a.baseCount == b.baseCount and
    a.lines == b.lines

proc sideVersion(base: seq[string]; lo, hi: int;
                 hunks: seq[Hunk]): seq[string] =
  ## What one side's version of `base[lo ..< hi]` looks like with its
  ## hunks applied (other side's exclusive hunks stay at base content).
  var pos = lo
  for h in hunks:
    for i in pos ..< h.baseStart:
      result.add base[i]
    for l in h.lines:
      result.add l
    pos = h.baseStart + h.baseCount
  for i in pos ..< hi:
    result.add base[i]

type
  MergeEvent = object
    baseStart: int
    baseCount: int
    lines: seq[string]
    isConflict: bool
    hunk: TextHunk

proc mergeTextCore(path, baseText, snapText, parentText: string;
    resolved: Table[string, seq[string]]; allowResolved: bool):
    tuple[ok: bool; merged: string; hunks: seq[TextHunk]] =
  ## Line-level three-way merge of one text file. On overlap the
  ## conflicting cluster comes back as a `TextHunk`; `ok` is false then
  ## and `merged` is empty — unless `allowResolved` holds an entry for
  ## that hunk id, in which case its lines stand in for the cluster.
  let base = splitLinesKeepEnds(baseText)
  let snap = splitLinesKeepEnds(snapText)
  let parent = splitLinesKeepEnds(parentText)
  let hs = diffHunks(base, snap)
  let hp = diffHunks(base, parent)
  let ns = hs.len
  let np = hp.len
  let total = ns + np
  var uf = newSeq[int](total)
  for i in 0 ..< total:
    uf[i] = i
  proc find(x: int): int =
    var r = x
    while uf[r] != r: r = uf[r]
    var c = x
    while uf[c] != r:
      let nxt = uf[c]
      uf[c] = r
      c = nxt
    r
  proc union(a, b: int) =
    let ra = find(a)
    let rb = find(b)
    if ra != rb: uf[ra] = rb
  for i in 0 ..< ns:
    for j in 0 ..< np:
      if hunksOverlap(hs[i], hp[j]):
        union(i, ns + j)
  var comps = initTable[int, seq[int]]()
  for i in 0 ..< total:
    let r = find(i)
    if comps.hasKey(r):
      comps[r].add i
    else:
      comps[r] = @[i]
  var events: seq[MergeEvent] = @[]
  for r, nodes in comps:
    if nodes.len == 1:
      let node = nodes[0]
      if node < ns:
        let h = hs[node]
        events.add MergeEvent(baseStart: h.baseStart,
          baseCount: h.baseCount, lines: h.lines)
      else:
        let h = hp[node - ns]
        events.add MergeEvent(baseStart: h.baseStart,
          baseCount: h.baseCount, lines: h.lines)
      continue
    if nodes.len == 2:
      let a = nodes[0]
      let b = nodes[1]
      var sNode = -1
      var pNode = -1
      if a < ns: sNode = a else: pNode = a - ns
      if b < ns: sNode = b else: pNode = b - ns
      if sNode >= 0 and pNode >= 0 and
          hunksIdentical(hs[sNode], hp[pNode]):
        let h = hs[sNode]
        events.add MergeEvent(baseStart: h.baseStart,
          baseCount: h.baseCount, lines: h.lines)
        continue
    # Unresolved cluster: reconstruct each side's version of the span.
    var lo = high(int)
    var hi = 0
    var sHunks: seq[Hunk] = @[]
    var pHunks: seq[Hunk] = @[]
    for node in nodes:
      let h = if node < ns: hs[node] else: hp[node - ns]
      if h.baseStart < lo: lo = h.baseStart
      if hunkEnd(h) > hi: hi = hunkEnd(h)
      if node < ns: sHunks.add h
      else: pHunks.add h
    sHunks.sort(proc (x, y: Hunk): int = cmp(x.baseStart, y.baseStart))
    pHunks.sort(proc (x, y: Hunk): int = cmp(x.baseStart, y.baseStart))
    var hunk: TextHunk
    hunk.baseStart = lo
    for i in lo ..< hi:
      hunk.baseLines.add base[i]
    hunk.snapLines = sideVersion(base, lo, hi, sHunks)
    hunk.parentLines = sideVersion(base, lo, hi, pHunks)
    let ctxLo = max(0, lo - 3)
    let ctxHi = min(base.len, hi + 3)
    for i in ctxLo ..< lo:
      hunk.contextBefore.add base[i]
    for i in hi ..< ctxHi:
      hunk.contextAfter.add base[i]
    events.add MergeEvent(baseStart: lo, baseCount: hi - lo,
      isConflict: true, hunk: hunk)
  events.sort(proc (x, y: MergeEvent): int =
    result = cmp(x.baseStart, y.baseStart)
    if result == 0:
      result = cmp(x.baseCount, y.baseCount)
    if result == 0:
      result = cmp(ord(x.isConflict), ord(y.isConflict)))
  var outLines: seq[string] = @[]
  var pos = 0
  var conflictHunks: seq[TextHunk] = @[]
  var conflictIdx = 0
  for e in events:
    if e.baseStart < pos:
      raise newException(ValueError,
        "internal planner error: overlapping merge events at line " &
        $e.baseStart & " of " & path)
    for i in pos ..< e.baseStart:
      outLines.add base[i]
    if e.isConflict:
      inc conflictIdx
      let h = TextHunk(
        id: path & "#" & $conflictIdx,
        baseStart: e.hunk.baseStart,
        baseLines: e.hunk.baseLines,
        snapLines: e.hunk.snapLines,
        parentLines: e.hunk.parentLines,
        contextBefore: e.hunk.contextBefore,
        contextAfter: e.hunk.contextAfter)
      if allowResolved and resolved.hasKey(h.id):
        for l in resolved[h.id]:
          outLines.add l
      else:
        conflictHunks.add h
    else:
      for l in e.lines:
        outLines.add l
    pos = e.baseStart + e.baseCount
  for i in pos ..< base.len:
    outLines.add base[i]
  if conflictHunks.len > 0:
    result.hunks = conflictHunks
    result.ok = false
    result.merged = ""
    return
  var merged = ""
  for l in outLines:
    merged.add l
  result.ok = true
  result.merged = merged
  result.hunks = @[]

proc mergeText(path, baseText, snapText, parentText: string):
    tuple[ok: bool; merged: string; hunks: seq[TextHunk]] =
  mergeTextCore(path, baseText, snapText, parentText,
    initTable[string, seq[string]](), false)

type
  HunkSide* = enum
    hsSnap   ## resolve the hunk with the snap side's lines
    hsParent ## resolve the hunk with the parent side's lines

proc reconstructResolvedLines*(plan: SnapPlan; conflict: PlanConflict;
    linesById: Table[string, seq[string]]):
    tuple[ok: bool; content: string; hash: string; executable: bool;
          error: string] =
  ## Rebuild candidate bytes for one text-hunk conflict using arbitrary
  ## replacement line sequences per hunk id (supporting snap, parent, or
  ## synthesized combined lines).
  if conflict.kind != ckTextHunks:
    return (false, "", "", false,
      "conflict is not resolvable text: " & conflict.id)
  var tgt: TargetRecord
  var found = false
  for t in plan.targets:
    if t.path == conflict.path:
      tgt = t
      found = true
      break
  if not found:
    return (false, "", "", false,
      "planned target is missing: " & conflict.path)
  if tgt.base.kind != pkFile or tgt.snap.kind != pkFile or
      tgt.parent.kind != pkFile:
    return (false, "", "", false,
      "target is not a three-way text file: " & conflict.path)
  let (execOk, finalExec) = mergeExec(tgt.base.executable,
    tgt.snap.executable, tgt.parent.executable)
  if not execOk:
    return (false, "", "", false,
      "execute bit disagrees: " & conflict.path)
  for h in conflict.hunks:
    if not linesById.hasKey(h.id):
      return (false, "", "", false, "missing resolution for hunk " & h.id)
  var baseBytes, snapBytes, parentBytes: string
  try:
    baseBytes = readTreeBytes(plan.base, conflict.path)
    snapBytes = readTreeBytes(plan.workspace, conflict.path)
    parentBytes = readTreeBytes(plan.parent, conflict.path)
  except CatchableError as e:
    return (false, "", "", false, e.msg)
  let merged = mergeTextCore(conflict.path, baseBytes, snapBytes,
    parentBytes, linesById, true)
  if not merged.ok:
    return (false, "", "", false,
      "unresolved hunks remain for " & conflict.path)
  result.ok = true
  result.content = merged.merged
  result.hash = hashBytes(merged.merged)
  result.executable = finalExec
  result.error = ""

proc reconstructResolved*(plan: SnapPlan; conflict: PlanConflict;
    sides: Table[string, HunkSide]):
    tuple[ok: bool; content: string; hash: string; executable: bool;
          error: string] =
  ## Rebuild the candidate bytes for one text-hunk conflict from the
  ## plan's own captured lines: a resolver only picks a side per hunk
  ## id, the merged file is reconstructed locally and never written.
  if conflict.kind != ckTextHunks:
    return (false, "", "", false,
      "conflict is not resolvable text: " & conflict.id)
  var resolved = initTable[string, seq[string]]()
  for h in conflict.hunks:
    if not sides.hasKey(h.id):
      return (false, "", "", false, "missing resolution for hunk " & h.id)
    resolved[h.id] = if sides[h.id] == hsSnap: h.snapLines else: h.parentLines
  reconstructResolvedLines(plan, conflict, resolved)

# ---------------------------------------------------------------------------
# Planning
# ---------------------------------------------------------------------------

proc conflictKindLabel*(k: ConflictKind): string =
  case k
  of ckTextHunks: "text"
  of ckBinary: "binary"
  of ckAddAdd: "add-add"
  of ckEditDelete: "edit-delete"
  of ckDeleteEdit: "delete-edit"
  of ckType: "type"
  of ckMode: "mode"

proc newConflict(path: string; kind: ConflictKind;
                 hunks: seq[TextHunk] = @[]): PlanConflict =
  PlanConflict(id: path & ":" & conflictKindLabel(kind), path: path,
    kind: kind, hunks: hunks)

proc decideTarget(base, snap, parent: string; path: string;
                  b, s, p: TargetFingerprint;
                  ops: var seq[PlanOp]; conflicts: var seq[PlanConflict]) =
  ## Classify one target. The caller has already skipped `snap == base`
  ## (snap untouched, preserve the parent) and `parent == snap`
  ## (converged); here the snap changed something relative to base.
  template addConflict(kind: ConflictKind) =
    conflicts.add newConflict(path, kind)
  template addTextConflict(hunks: seq[TextHunk]) =
    conflicts.add newConflict(path, ckTextHunks, hunks)
  template writeSnap() =
    let bytes = readTreeBytes(snap, path)
    ops.add PlanOp(path: path, kind: poWrite, content: bytes,
      hash: s.hash, executable: s.executable)

  case b.kind
  of pkAbsent:
    case s.kind
    of pkFile:
      case p.kind
      of pkAbsent:
        writeSnap()
      of pkFile:
        if s.hash == p.hash:
          # Same content added on both sides, different execute bit.
          addConflict(ckMode)
        else:
          let sBytes = readTreeBytes(snap, path)
          let pBytes = readTreeBytes(parent, path)
          if isBinaryBytes(sBytes) or isBinaryBytes(pBytes):
            addConflict(ckBinary)
          else:
            addConflict(ckAddAdd)
      else:
        addConflict(ckType)
    of pkDir:
      addConflict(ckType)
    of pkLink:
      addConflict(ckType)
    of pkAbsent:
      discard
  of pkFile:
    case s.kind
    of pkFile:
      case p.kind
      of pkAbsent:
        addConflict(ckEditDelete)
      of pkDir, pkLink:
        addConflict(ckType)
      of pkFile:
        let snapHashChanged = s.hash != b.hash
        let parentHashChanged = p.hash != b.hash
        let (execOk, finalExec) = mergeExec(b.executable, s.executable,
          p.executable)
        if not snapHashChanged:
          # Snap changed only the execute bit: parent content wins,
          # disjoint execute changes merge.
          if not execOk:
            addConflict(ckMode)
            return
          if finalExec == p.executable:
            # Final state equals what the parent already holds.
            return
          let pBytes = readTreeBytes(parent, path)
          ops.add PlanOp(path: path, kind: poWrite, content: pBytes,
            hash: p.hash, executable: finalExec)
          return
        if not parentHashChanged:
          # Parent content unchanged: take the snap content.
          if not execOk:
            addConflict(ckMode)
            return
          let bytes = readTreeBytes(snap, path)
          ops.add PlanOp(path: path, kind: poWrite, content: bytes,
            hash: s.hash, executable: finalExec)
          return
        if s.hash == p.hash:
          # Both changed to the same bytes; only the execute bit may
          # still differ.
          if not execOk:
            addConflict(ckMode)
            return
          if finalExec == p.executable:
            return  # already converged on the parent
          let bytes = readTreeBytes(snap, path)
          ops.add PlanOp(path: path, kind: poWrite, content: bytes,
            hash: s.hash, executable: finalExec)
          return
        # Both changed the content differently: text merge or conflict.
        let baseBytes = readTreeBytes(base, path)
        let snapBytes = readTreeBytes(snap, path)
        let parentBytes = readTreeBytes(parent, path)
        if isBinaryBytes(baseBytes) or isBinaryBytes(snapBytes) or
            isBinaryBytes(parentBytes):
          addConflict(ckBinary)
          return
        let merged = mergeText(path, baseBytes, snapBytes, parentBytes)
        if not merged.ok:
          addTextConflict(merged.hunks)
          if not execOk:
            addConflict(ckMode)
          return
        if not execOk:
          addConflict(ckMode)
          return
        let mergedHash = hashBytes(merged.merged)
        if mergedHash == p.hash and finalExec == p.executable:
          return  # merged result equals what the parent already holds
        ops.add PlanOp(path: path, kind: poWrite, content: merged.merged,
          hash: mergedHash, executable: finalExec)
        return
    of pkAbsent:
      case p.kind
      of pkAbsent:
        return  # both deleted: converged
      of pkFile:
        if sameState(p, b):
          ops.add PlanOp(path: path, kind: poRemove)
        else:
          addConflict(ckDeleteEdit)
      else:
        addConflict(ckType)
    of pkDir, pkLink:
      addConflict(ckType)
  of pkDir:
    case s.kind
    of pkAbsent:
      addConflict(ckType)
    of pkFile, pkLink:
      addConflict(ckType)
    of pkDir:
      discard
  of pkLink:
    addConflict(ckType)

proc planThreeWay*(baseDir, snapDir, parentDir: string;
                   policy: SnapshotPolicy): SnapPlan =
  ## The pure planner over three directories: `baseDir` holds the
  ## captured base bytes (`<ws>/.3code/snapshot/`), `snapDir` the
  ## current snap tree and `parentDir` the current parent tree. The
  ## pinned `policy` selects snap and parent files. No file is written
  ## and no model or lock is touched.
  let baseAbs = absoluteRoot(baseDir)
  let snapAbs = absoluteRoot(snapDir)
  let parentAbs = absoluteRoot(parentDir)
  if not dirExists(ioPath(baseAbs)):
    raise newException(ValueError, "snapshot base is missing: " & baseAbs)
  if not dirExists(ioPath(snapAbs)):
    raise newException(ValueError, "snapshot workspace is missing: " & snapAbs)
  if not dirExists(ioPath(parentAbs)):
    raise newException(ValueError, "snapshot parent is missing: " & parentAbs)
  result.base = baseAbs
  result.workspace = snapAbs
  result.parent = parentAbs
  result.policy = policy
  let baseFiles = scanRawTree(baseAbs)
  let snapFiles = scanSelectedTree(snapAbs, policy)
  let parentFiles = scanSelectedTree(parentAbs, policy)
  var pathSet = initTable[string, bool]()
  for k in baseFiles.keys: pathSet[k] = true
  for k in snapFiles.keys: pathSet[k] = true
  for k in parentFiles.keys: pathSet[k] = true
  var paths: seq[string] = @[]
  for k in pathSet.keys: paths.add k
  paths.sort()
  for rel in paths:
    discard safeRelativeTarget(rel)
    let b = stateAt(baseAbs, rel, baseFiles)
    let s = stateAt(snapAbs, rel, snapFiles)
    let p = stateAt(parentAbs, rel, parentFiles)
    result.targets.add TargetRecord(path: rel, base: b, snap: s, parent: p)
    if sameState(s, b):
      continue  # snap untouched: preserve the parent side
    if sameState(p, s):
      continue  # both sides converged on the same state
    decideTarget(baseAbs, snapAbs, parentAbs, rel, b, s, p,
      result.ops, result.conflicts)
  # An unresolved conflict at a path blocks automatic operations beneath
  # it (e.g. a parent file blocking a snap-created directory).
  var conflictPaths: seq[string] = @[]
  for c in result.conflicts:
    conflictPaths.add c.path
  var keptOps: seq[PlanOp] = @[]
  for op in result.ops:
    var blocked = false
    for cp in conflictPaths:
      if op.path.len > cp.len and op.path.startsWith(cp) and
          op.path[cp.len] == '/':
        blocked = true
        break
    if not blocked:
      keptOps.add op
  result.ops = keptOps
  result.targets.sort(proc (x, y: TargetRecord): int = cmp(x.path, y.path))
  result.ops.sort(proc (x, y: PlanOp): int = cmp(x.path, y.path))
  result.conflicts.sort(proc (x, y: PlanConflict): int =
    result = cmp(x.path, y.path)
    if result == 0: result = cmp(ord(x.kind), ord(y.kind))
    if result == 0: result = cmp(x.id, y.id))

proc planSnap*(ws: string): SnapPlan =
  ## Plan over a validated workspace: the manifest's pinned policy, the
  ## workspace's captured base and its recorded parent tree.
  let root = absoluteRoot(ws)
  let m = validateSnapWorkspace(root)
  let parentRoot = absoluteRoot(m.parent)
  if not dirExists(ioPath(parentRoot)):
    raise newException(ValueError,
      "snapshot parent directory is missing: " & parentRoot)
  let policy = parsePolicyText(m.policy)
  result = planThreeWay(baseCaptureDirFor(root), root, parentRoot, policy)

# ---------------------------------------------------------------------------
# Apply commit phase
# ---------------------------------------------------------------------------

const
  ApplyLockWaitMs* = 500
  ApplyLockPollMs* = 25
  ApplyMaxAttempts* = 3
  ApplyWorkDirName* = "apply"
  ApplyStageDirName* = "staging"
  ApplyBackupDirName* = "backup"

type
  ApplyOutcome* = enum
    aoCommitted   ## every operation was applied to the parent
    aoNoChanges   ## the approved batch was empty; nothing was touched
    aoBusy        ## the parent directory lock stayed held elsewhere
    aoLockFailed  ## the parent lock could not be acquired for another reason
    aoDrift       ## the parent kept changing/redirecting past the retry bound
    aoUnapproved  ## the replanned batch needs reconfirmation and got none
    aoInvalid     ## the batch does not match its plan (nothing written)
    aoFailed      ## a batch failed mid-way; parent restored, backups kept

  ApplyReconfirmResult* = object
    ## What a reconfirming callback approves for a replanned batch.
    ok*: bool
    ops*: seq[PlanOp]
    error*: string

  ApplyReconfirmProc* = proc (newPlan: SnapPlan;
      previousOps: seq[PlanOp]): ApplyReconfirmResult {.closure.}

  ApplyCommitOptions* = object
    sessionPath*: string     ## recorded in the parent lock owner record
    lockWaitMs*: int         ## short bounded wait for the parent lock
    lockPollMs*: int
    maxAttempts*: int        ## bounded replan retries on parent drift
    parentLockHeld*: bool    ## caller already owns the lock (never released)
    holdLockOnSuccess*: bool ## keep the lock this call acquired
    reconfirm*: ApplyReconfirmProc

  ApplyCommitResult* = object
    ok*: bool
    outcome*: ApplyOutcome
    error*: string
    attempts*: int
    applied*: seq[PlanOp]
    backupDir*: string  ## mirror of original parent bytes kept on failure
    restored*: bool     ## true when the parent matches its pre-batch bytes
    lockHeld*: bool     ## this process still owns the parent lock

var applyFaultHook*: proc (path: string) {.gcsafe, raises: [CatchableError].} = nil
  ## Test/recovery seam: called with each operation path right before it is
  ## applied; a raise triggers the rollback path.

proc conflictsEqual*(a, b: SnapPlan): bool =
  ## True when two plans carry the same unresolved conflicts (same kinds,
  ## paths, hunk ids and hunk lines), so a previous resolution still fits
  ## the replanned tree.
  if a.conflicts.len != b.conflicts.len: return false
  for i in 0 ..< a.conflicts.len:
    let x = a.conflicts[i]
    let y = b.conflicts[i]
    if x.id != y.id or x.path != y.path or x.kind != y.kind: return false
    if x.hunks.len != y.hunks.len: return false
    for j in 0 ..< x.hunks.len:
      let hx = x.hunks[j]
      let hy = y.hunks[j]
      if hx.id != hy.id or hx.baseStart != hy.baseStart or
          hx.baseLines != hy.baseLines or hx.snapLines != hy.snapLines or
          hx.parentLines != hy.parentLines or
          hx.contextBefore != hy.contextBefore or
          hx.contextAfter != hy.contextAfter:
        return false
  true

proc planRel(rel: string): string =
  safeRelativeTarget(rel).replace('\\', '/')

proc joinPlanRel(root, rel: string): string =
  root / rel.replace('/', DirSep)

proc lexicalExt(path: string): string =
  ## Purely lexical extended-length spelling (never resolves symlinks).
  when defined(windows):
    windowsExtendedPath(path)
  else:
    path

proc applyPathPresent(path: string): bool =
  let iop = ioPath(path)
  symlinkExists(iop) or fileExists(iop) or dirExists(iop)

proc pathHasHazard(root, rel: string; allowFinalLink: bool): bool =
  ## True when a component below `root` is a symlink, or an ancestor that
  ## must be a directory is a plain file / other object.
  var parts: seq[string] = @[]
  for seg in rel.split('/'):
    if seg.len > 0 and seg != ".": parts.add seg
  var cur = root
  for i in 0 ..< parts.len:
    cur = cur / parts[i]
    let isFinal = i == parts.len - 1
    if isFinal and allowFinalLink:
      break
    if symlinkExists(ioPath(cur)):
      return true
    if not isFinal:
      if dirExists(ioPath(cur)):
        continue
      if applyPathPresent(cur):
        return true
      return false
  false

type
  ParentCheck = object
    ok: bool
    drifted: bool
    error: string

proc driftCheck(msg: string): ParentCheck =
  ParentCheck(ok: false, drifted: true, error: msg)

proc invalidCheck(msg: string): ParentCheck =
  ParentCheck(ok: false, drifted: false, error: msg)

proc validateApplyBatch(plan: SnapPlan; ops: seq[PlanOp];
    parentRoot: string;
    currentFiles: Table[string, TargetFingerprint]): ParentCheck =
  ## Revalidate the planned parent state under the parent lock: target
  ## identities, hashes and absence. A mismatch is drift (replan); a
  ## malformed batch is refused without touching the parent.
  if not dirExists(ioPath(parentRoot)):
    return driftCheck("parent directory is missing: " & parentRoot)
  var expectedParent: string
  try:
    expectedParent = absoluteRoot(plan.parent)
  except CatchableError as e:
    return invalidCheck("planned parent is invalid: " & e.msg)
  if canonicalPath(parentRoot) != expectedParent:
    return driftCheck("parent directory was redirected: " & parentRoot)
  var targets = initTable[string, TargetRecord]()
  for t in plan.targets:
    let rel =
      try: planRel(t.path)
      except CatchableError as e:
        return invalidCheck("planned target is invalid: " & t.path & ": " & e.msg)
    targets[rel] = t
  for t in plan.targets:
    let rel = planRel(t.path)
    let allowLink = t.parent.kind == pkLink
    if pathHasHazard(parentRoot, rel, allowLink):
      return driftCheck("parent path was redirected or blocked: " & rel)
    let now = stateAt(parentRoot, rel, currentFiles)
    if not sameState(now, t.parent):
      return driftCheck("parent changed at " & rel)
  var seen = initTable[string, bool]()
  for op in ops:
    let rel =
      try: planRel(op.path)
      except CatchableError as e:
        return invalidCheck("operation path is invalid: " & op.path & ": " & e.msg)
    if seen.hasKey(rel):
      return invalidCheck("duplicate operation for " & rel)
    seen[rel] = true
    if not targets.hasKey(rel):
      return invalidCheck("operation has no planned target: " & rel)
    let t = targets[rel]
    case op.kind
    of poWrite:
      if op.hash.toLowerAscii != hashBytes(op.content):
        return invalidCheck("write content does not match its hash: " & rel)
      if t.parent.kind != pkFile and t.parent.kind != pkAbsent:
        return invalidCheck("write target is not a file or absent: " & rel)
      if pathHasHazard(parentRoot, rel, false):
        return driftCheck("parent path was redirected or blocked: " & rel)
    of poRemove:
      if t.parent.kind != pkFile:
        return invalidCheck("remove target is not a parent file: " & rel)
      if pathHasHazard(parentRoot, rel, false):
        return driftCheck("parent path was redirected or blocked: " & rel)
  ParentCheck(ok: true)

proc acquireParentLockBounded*(parent: string; sessionPath = "";
    waitMs = ApplyLockWaitMs; pollMs = ApplyLockPollMs):
    tuple[ok: bool; busy: bool; error: string] =
  ## Claim the parent directory lock (`session.acquireDirLock`), polling
  ## for at most `waitMs`. `busy` distinguishes contention from any other
  ## lock failure.
  let wait = max(0, waitMs)
  let poll = max(1, pollMs)
  let deadline = epochTime() + wait.float / 1000.0
  var lastErr = ""
  while true:
    try:
      acquireDirLock(parent, sessionPath)
      return (true, false, "")
    except DirLocked as e:
      lastErr = e.msg
    except CatchableError as e:
      return (false, false, e.msg)
    let remainingMs = (deadline - epochTime()) * 1000.0
    if remainingMs <= 0:
      break
    sleep(int(min(remainingMs, poll.float)))
  (false, true,
   if lastErr.len > 0: lastErr else: "parent directory is busy: " & parent)

proc normalizeApplyOps(ops: seq[PlanOp]): seq[PlanOp] =
  for op in ops:
    var o = op
    o.hash = o.hash.toLowerAscii
    result.add o
  result.sort(proc (x, y: PlanOp): int = cmp(x.path, y.path))

proc describePlanConflicts(plan: SnapPlan): string =
  var parts: seq[string] = @[]
  for c in plan.conflicts:
    parts.add c.path & " (" & conflictKindLabel(c.kind) & ")"
  if parts.len == 0: "none" else: parts.join(", ")

proc applyWorkDirFor*(ws: string): string =
  ## The workspace-side staging/backup work directory for apply.
  absoluteRoot(ws) / ".3code" / ApplyWorkDirName

proc cleanupApplyDir(wsRoot: string) =
  let rel = ".3code/" & ApplyWorkDirName
  let applyPlain = joinPlanRel(wsRoot, rel)
  if applyPathPresent(applyPlain):
    let real = deleteTarget(wsRoot, rel)
    removeDir(lexicalExt(real))

proc makeApplyTemp(base: string): string =
  var n = 0
  while true:
    let candidate = base & ".3code-apply-" & $getCurrentProcessId() &
      "-" & $n & ".tmp"
    if not applyPathPresent(candidate):
      return candidate
    inc n

proc placeWrittenFile(parentRoot, rel, stageAbs: string;
    executable: bool; hadFile: bool; createdDirs: var seq[string]) =
  let parts = rel.split('/')
  var cur = parentRoot
  for i in 0 ..< parts.len - 1:
    cur = cur / parts[i]
    if symlinkExists(ioPath(cur)):
      raise newException(IOError, "path redirected while applying: " & rel)
    if dirExists(ioPath(cur)):
      continue
    if applyPathPresent(cur):
      raise newException(IOError, "not a directory while applying: " & rel)
    createDir(lexicalExt(cur))
    createdDirs.add cur
  if pathHasHazard(parentRoot, rel, false):
    raise newException(IOError, "path redirected while applying: " & rel)
  let targetPlain = joinPlanRel(parentRoot, rel)
  if symlinkExists(ioPath(targetPlain)):
    raise newException(IOError, "target is a link while applying: " & rel)
  if dirExists(ioPath(targetPlain)):
    raise newException(IOError, "target is a directory while applying: " & rel)
  let targetOut = lexicalExt(targetPlain)
  let tmp = makeApplyTemp(targetOut)
  try:
    if not copyBeforeBytes(stageAbs, tmp):
      raise newException(IOError, "could not stage bytes for " & rel)
    var perms: set[FilePermission]
    if hadFile:
      try:
        perms = getFilePermissions(targetOut)
      except CatchableError:
        perms = {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead}
    else:
      perms = {fpUserRead, fpUserWrite, fpGroupRead, fpOthersRead}
    if executable:
      perms.incl fpUserExec
    else:
      perms.excl fpUserExec
    setFilePermissions(tmp, perms)
    moveFile(tmp, targetOut)
  except CatchableError:
    try:
      if applyPathPresent(tmp): removeFile(tmp)
    except CatchableError:
      discard
    raise

proc restoreOriginalFile(parentRoot, rel, backupPlain: string) =
  if pathHasHazard(parentRoot, rel, false):
    raise newException(IOError, "path redirected while restoring: " & rel)
  let targetPlain = joinPlanRel(parentRoot, rel)
  if dirExists(ioPath(targetPlain)):
    raise newException(IOError, "directory blocks restore of " & rel)
  if symlinkExists(ioPath(targetPlain)):
    removeFile(lexicalExt(targetPlain))
  let targetOut = lexicalExt(targetPlain)
  let tmp = makeApplyTemp(targetOut)
  try:
    if not copyBeforeBytes(lexicalExt(backupPlain), tmp):
      raise newException(IOError, "could not read backup for " & rel)
    moveFile(tmp, targetOut)
  except CatchableError:
    try:
      if applyPathPresent(tmp): removeFile(tmp)
    except CatchableError:
      discard
    raise

proc removeEmptyCreatedDirs(createdDirs: seq[string]) =
  for i in countdown(createdDirs.len - 1, 0):
    let d = createdDirs[i]
    try:
      if dirExists(ioPath(d)) and not symlinkExists(ioPath(d)):
        var empty = true
        for _ in walkDir(ioPath(d), checkDir = false):
          empty = false
        if empty:
          removeDir(lexicalExt(d))
    except CatchableError:
      discard

type
  ApplyBatchResult = object
    ok: bool
    error: string
    backupDir: string
    restored: bool

proc applyBatchUnderLock(wsRoot: string; plan: SnapPlan; ops: seq[PlanOp];
    parentRoot: string): ApplyBatchResult =
  ## Stage every write and preserve every rollback byte before touching
  ## the parent, then apply the batch. A mid-batch failure restores the
  ## parent from the backups and keeps the backup directory (inside the
  ## snap's own `.3code/apply/`) for recovery.
  let applyPlain = joinPlanRel(wsRoot, ".3code/" & ApplyWorkDirName)
  let stagePlain = applyPlain / ApplyStageDirName
  let backupPlain = applyPlain / ApplyBackupDirName
  try:
    if applyPathPresent(applyPlain):
      let real = deleteTarget(wsRoot, ".3code/" & ApplyWorkDirName)
      removeDir(lexicalExt(real))
    let storePlain = joinPlanRel(wsRoot, ".3code")
    if symlinkExists(ioPath(storePlain)):
      raise newException(IOError, "workspace store is a link")
    if not dirExists(ioPath(storePlain)):
      createDir(lexicalExt(storePlain))
    createDir(lexicalExt(applyPlain))
    createDir(lexicalExt(stagePlain))
    createDir(lexicalExt(backupPlain))
  except CatchableError as e:
    result.error = "could not prepare apply staging: " & e.msg
    result.restored = true
    return
  var targets = initTable[string, TargetRecord]()
  for t in plan.targets:
    targets[planRel(t.path)] = t
  try:
    for op in ops:
      let rel = planRel(op.path)
      let tgt = targets[rel]
      if op.kind == poWrite:
        let stageAbs = lexicalExt(joinPlanRel(stagePlain, rel))
        createDir(stageAbs.parentDir)
        writeFile(stageAbs, op.content)
        if getFileSize(stageAbs) != op.content.len:
          raise newException(IOError, "staged write is incomplete: " & rel)
      if tgt.parent.kind == pkFile:
        let srcPlain = joinPlanRel(parentRoot, rel)
        if symlinkExists(ioPath(srcPlain)) or not fileExists(ioPath(srcPlain)):
          raise newException(IOError,
            "parent file is not available for backup: " & rel)
        let dstPlain = joinPlanRel(backupPlain, rel)
        if not copyBeforeBytes(lexicalExt(srcPlain), lexicalExt(dstPlain)):
          raise newException(IOError, "could not back up " & rel)
        let backupHash = ($secureHashFile(lexicalExt(dstPlain))).toLowerAscii
        if backupHash != tgt.parent.hash:
          raise newException(IOError, "backup bytes differ for " & rel)
  except CatchableError as e:
    try:
      cleanupApplyDir(wsRoot)
    except CatchableError:
      discard
    result.error = "staging failed: " & e.msg
    result.restored = true
    return
  var applied: seq[PlanOp] = @[]
  var createdDirs: seq[string] = @[]
  try:
    for op in ops:
      let rel = planRel(op.path)
      if applyFaultHook != nil:
        applyFaultHook(rel)
      if pathHasHazard(parentRoot, rel, false):
        raise newException(IOError, "path redirected while applying: " & rel)
      let tgt = targets[rel]
      case op.kind
      of poWrite:
        let stageAbs = lexicalExt(joinPlanRel(stagePlain, rel))
        if not fileExists(stageAbs):
          raise newException(IOError, "staged write is missing: " & rel)
        let stageHash = ($secureHashFile(stageAbs)).toLowerAscii
        if stageHash != op.hash.toLowerAscii:
          raise newException(IOError, "staged write bytes differ: " & rel)
        let hadFile = tgt.parent.kind == pkFile
        if hadFile:
          let curPlain = joinPlanRel(parentRoot, rel)
          if symlinkExists(ioPath(curPlain)) or
              not fileExists(ioPath(curPlain)):
            raise newException(IOError,
              "parent file vanished before write: " & rel)
        placeWrittenFile(parentRoot, rel, stageAbs, op.executable,
          hadFile, createdDirs)
      of poRemove:
        let curPlain = joinPlanRel(parentRoot, rel)
        if symlinkExists(ioPath(curPlain)):
          raise newException(IOError, "refusing to remove a link: " & rel)
        if not fileExists(ioPath(curPlain)):
          raise newException(IOError,
            "parent file vanished before removal: " & rel)
        removeFile(lexicalExt(curPlain))
      applied.add op
    try:
      cleanupApplyDir(wsRoot)
    except CatchableError:
      discard
    result.ok = true
    return
  except CatchableError as e:
    let failMsg = e.msg
    var rollbackErr = ""
    for i in countdown(applied.len - 1, 0):
      let op = applied[i]
      let rel = planRel(op.path)
      let tgt = targets[rel]
      try:
        if tgt.parent.kind == pkFile:
          restoreOriginalFile(parentRoot, rel, joinPlanRel(backupPlain, rel))
        else:
          let curPlain = joinPlanRel(parentRoot, rel)
          if symlinkExists(ioPath(curPlain)):
            raise newException(IOError,
              "link blocks rollback removal: " & rel)
          if fileExists(ioPath(curPlain)):
            removeFile(lexicalExt(curPlain))
      except CatchableError as re:
        if rollbackErr.len > 0:
          rollbackErr.add "; "
        rollbackErr.add rel & ": " & re.msg
    removeEmptyCreatedDirs(createdDirs)
    try:
      let stageRel = ".3code/" & ApplyWorkDirName & "/" & ApplyStageDirName
      if applyPathPresent(joinPlanRel(wsRoot, stageRel)):
        let realStage = deleteTarget(wsRoot, stageRel)
        removeDir(lexicalExt(realStage))
    except CatchableError:
      discard
    result.ok = false
    result.error = failMsg
    if rollbackErr.len > 0:
      result.error.add "; rollback failed: " & rollbackErr
    result.backupDir = backupPlain
    result.restored = rollbackErr.len == 0
    return

proc commitSnapApply*(ws: string; plan: SnapPlan; ops: seq[PlanOp];
    opts: ApplyCommitOptions = ApplyCommitOptions()): ApplyCommitResult =
  ## Commit an approved apply batch to the snapshot's parent directory.
  ##
  ## The parent directory lock (`session.acquireDirLock`) is taken with a
  ## short bounded wait, then every planned target is revalidated under
  ## the lock (identity, hash, absence, no redirected path). On drift the
  ## lock is released, the workspace is replanned, and any replanned
  ## conflict goes through `opts.reconfirm` before the next bounded
  ## attempt. Once valid, every write is staged and every replaced or
  ## removed parent file is backed up inside the snap's `.3code/apply/`
  ## before the batch touches the parent; a mid-batch failure restores
  ## the parent and leaves the snap and backups recoverable.
  let maxAttempts =
    if opts.maxAttempts > 0: opts.maxAttempts else: ApplyMaxAttempts
  let waitMs =
    if opts.lockWaitMs > 0: opts.lockWaitMs else: ApplyLockWaitMs
  let pollMs =
    if opts.lockPollMs > 0: opts.lockPollMs else: ApplyLockPollMs
  var curPlan = plan
  var curOps = normalizeApplyOps(ops)
  var wsRoot: string
  var parentRoot: string
  try:
    wsRoot = absoluteRoot(ws)
  except CatchableError as e:
    result.outcome = aoInvalid
    result.error = "workspace root is invalid: " & e.msg
    return
  try:
    parentRoot = absoluteRoot(plan.parent)
  except CatchableError as e:
    result.outcome = aoInvalid
    result.error = "snapshot parent is invalid: " & e.msg
    return
  var acquired = false
  var lastDrift = ""
  while result.attempts < maxAttempts:
    inc result.attempts
    if not opts.parentLockHeld:
      let got = acquireParentLockBounded(parentRoot, opts.sessionPath,
        waitMs, pollMs)
      if not got.ok:
        if got.busy:
          result.outcome = aoBusy
        else:
          result.outcome = aoLockFailed
        result.error = got.error
        result.lockHeld = false
        return
      acquired = true
    var currentFiles = initTable[string, TargetFingerprint]()
    var scanErr = ""
    try:
      if not dirExists(ioPath(parentRoot)):
        scanErr = "parent directory is missing: " & parentRoot
      else:
        currentFiles = scanSelectedTree(parentRoot, curPlan.policy)
    except CatchableError as e:
      scanErr = e.msg
    if scanErr.len > 0:
      if acquired:
        releaseDirLock(parentRoot)
        acquired = false
      result.outcome = aoFailed
      result.error = "could not scan the parent: " & scanErr
      result.lockHeld = opts.parentLockHeld
      return
    let chk = validateApplyBatch(curPlan, curOps, parentRoot, currentFiles)
    if not chk.ok:
      if not chk.drifted:
        if acquired:
          releaseDirLock(parentRoot)
          acquired = false
        result.outcome = aoInvalid
        result.error = chk.error
        result.lockHeld = opts.parentLockHeld
        return
      lastDrift = chk.error
      if acquired:
        releaseDirLock(parentRoot)
        acquired = false
      var newPlan: SnapPlan
      try:
        if curPlan.base != baseCaptureDirFor(wsRoot):
          newPlan = planThreeWay(curPlan.base, wsRoot, parentRoot, curPlan.policy)
        else:
          newPlan = planSnap(wsRoot)
      except CatchableError as e:
        result.outcome = aoFailed
        result.error = "replan failed: " & e.msg
        result.lockHeld = opts.parentLockHeld
        return
      if newPlan.conflicts.len == 0:
        curPlan = newPlan
        curOps = normalizeApplyOps(newPlan.ops)
      else:
        if opts.reconfirm == nil:
          result.outcome = aoUnapproved
          result.error = "parent changed after planning; conflict(s) need " &
            "reconfirmation: " & describePlanConflicts(newPlan)
          result.lockHeld = opts.parentLockHeld
          return
        let rec = opts.reconfirm(newPlan, curOps)
        if not rec.ok:
          result.outcome = aoUnapproved
          result.error =
            if rec.error.len > 0: rec.error
            else: "changed resolutions were not reconfirmed"
          result.lockHeld = opts.parentLockHeld
          return
        curPlan = newPlan
        curOps = normalizeApplyOps(rec.ops)
      continue
    if curOps.len == 0:
      result.ok = true
      result.outcome = aoNoChanges
      if acquired and not opts.holdLockOnSuccess:
        releaseDirLock(parentRoot)
        acquired = false
      result.lockHeld = acquired or opts.parentLockHeld
      return
    let batch = applyBatchUnderLock(wsRoot, curPlan, curOps, parentRoot)
    if batch.ok:
      result.ok = true
      result.outcome = aoCommitted
      result.applied = curOps
      if acquired and not opts.holdLockOnSuccess:
        releaseDirLock(parentRoot)
        acquired = false
      result.lockHeld = acquired or opts.parentLockHeld
      return
    if acquired:
      releaseDirLock(parentRoot)
      acquired = false
    result.outcome = aoFailed
    result.error = batch.error
    result.backupDir = batch.backupDir
    result.restored = batch.restored
    result.lockHeld = opts.parentLockHeld
    return
  if acquired:
    releaseDirLock(parentRoot)
    acquired = false
  result.outcome = aoDrift
  result.error = "parent kept changing or redirecting while committing " &
    "(" & $maxAttempts & " attempts): " & lastDrift
  result.lockHeld = opts.parentLockHeld
