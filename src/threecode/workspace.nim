## Workspace layout for snapshots: the in-tree `.3code/` store, the
## cache roots created on demand inside it, and the path validation
## every snapshot filesystem operation runs through.
##
## Layout (see `snap.md`)::
##
##   .3code/
##     snap                committable config (conf format, no extension)
##     snaps/              user workspaces (cache root)
##       <name>/           an active workspace, self-contained `.3code/`
##     goal/               goal store + `baseline/` mirror (cache root)
##     subs/               reserved subagent workspaces (cache root)
##
## Each cache root carries its own `.gitignore` (`*`) and `CACHEDIR.TAG`
## inside itself — never in `.3code/` itself — so repo-level configs and
## skills stay committable while the caches are invisible to git, ripgrep
## and indexers. Nothing here creates a directory at import or startup
## time: `ensureCacheRoot` runs on demand.
##
## Roots are absolute across cwd changes, and Windows snapshot I/O goes
## through the extended-length (`\\?\`) spelling `extPath` produces,
## since `.3code/snaps/<name>/...` paths outrun MAX_PATH quickly.
##
## Snapshot paths are validated before any filesystem call: a root must
## be absolute and free of `..`, a relative target must not leave the
## tree (no `..`, no absolute spelling), a symlinked component that
## points outside the tree is a redirect and refused, and a recursive
## delete target must name something strictly inside the root that is
## not reached through a link.
##
## The module also owns the strict capture a workspace is built from
## (`captureComplete`): the policy walk (`walkTree`), the stat signature
## (`localSig`) and before-bytes materialization (`copyBeforeBytes`),
## with no budget-based omission at all. A workspace is created by
## staging that capture under a temporary sibling name inside
## `.3code/snaps/`, writing its manifest and copying the work files out
## of the staged merge base, then publishing the whole tree with one
## rename that never replaces an existing entry (`openSnapWorkspace`).
## It lives here, not in `capture.nim`, because creating a workspace
## needs both the capture and this module's naming and manifest rules;
## `capture.nim` re-exports these names for the goal arm.

import std/[algorithm, json, os, sequtils, strutils, tables, times]
when defined(posix):
  from std/posix import EEXIST, EISDIR, ENOTDIR, ENOTEMPTY
when defined(windows):
  from std/winlean import ERROR_ACCESS_DENIED, ERROR_FILE_EXISTS, moveFileExW
  const ErrorAlreadyExists = 183
    ## `ERROR_ALREADY_EXISTS`, which `winlean` does not export.
import types, dirsettings, ignore

const
  SnapsDirName* = "snaps"
    ## `<store>/snaps/`: the user workspaces (`.3code/snaps/<name>/`).
  SubsDirName* = "subs"
    ## `<store>/subs/`: reserved ephemeral subagent workspaces.
  BurstDirName* = "bursts"
    ## `<store>/bursts/`: isolated parallel burst-mode workspaces and shared
    ## wave merge bases (`.3code/bursts/<runId>/`).
  SnapConfigName* = "snap"
    ## `.3code/snap`: the committable workspace config.
  BaseCaptureDirName* = "snapshot"
    ## The snap workspace's own merge base inside its `.3code/`:
    ## `<ws>/.3code/snapshot/`. The same name as the legacy goal mirror,
    ## which is why goal capture treats that path inside `.3code/snaps/`
    ## as the workspace's base and never migrates or deletes it.
  CacheIgnoreName* = ".gitignore"
  CacheIgnoreContent* = "*\n"
    ## What a cache root's `.gitignore` holds: the single line `*`.
  CacheTagName* = "CACHEDIR.TAG"
  CacheTagSignature* = "Signature: 8a477f597d28d172789f06886806bc55"
  CacheTagContent* = CacheTagSignature & "\n" &
    "# This file is a cache directory tag created by 3code.\n" &
    "# For information about cache directory tags, see:\n" &
    "#\thttps://bford.info/cachedir/\n"
    ## The standard cache directory tag (bford.info/cachedir), with 3code
    ## as the creating application.
  ExtPathPrefix* = "\\\\?\\"
  ExtUncPrefix* = "\\\\?\\UNC\\"

type
  CacheRoot* = enum
    ## The store subdirectories that hold disposable caches: created on
    ## demand, each with its own `.gitignore` and `CACHEDIR.TAG`.
    crSnaps, crGoal, crSubs, crBurst

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------

proc snapConfigPath*(root: string): string =
  ## `.3code/snap`, the committable workspace config. Committable means
  ## it lives in the project's own store whatever `dirconfig` says.
  root / dirsettings.StoreDirName / SnapConfigName

proc snapsDirFor*(root: string): string =
  ## `root/.3code/snaps/`: user workspaces. In-tree whatever `dirconfig`
  ## says — a workspace is a copy of this tree and must stay inside it.
  root / dirsettings.StoreDirName / SnapsDirName

proc subsDirFor*(root: string): string =
  ## `root/.3code/subs/`: reserved subagent workspaces, in-tree.
  root / dirsettings.StoreDirName / SubsDirName

proc burstDirFor*(root: string): string =
  ## `root/.3code/bursts/`: parallel burst workspaces, in-tree.
  root / dirsettings.StoreDirName / BurstDirName

proc goalCacheDirFor*(root: string): string =
  ## `<store>/goal/`: the goal store (prompt plus `baseline/`). Follows
  ## `dirsettings.storeDirFor`, so a `dirconfig = "user"` store keeps its
  ## goal state out of the project; the default layout is `.3code/goal/`.
  dirsettings.goalStoreDirFor(root)

proc cacheRootDirFor*(root: string; which: CacheRoot): string =
  ## The cache root directory for `which` (`goalCacheDirFor` for the
  ## goal store, in-tree for the others). A pure path computation: no
  ## directory is created.
  case which
  of crSnaps: snapsDirFor(root)
  of crGoal: goalCacheDirFor(root)
  of crSubs: subsDirFor(root)
  of crBurst: burstDirFor(root)

proc baseCaptureDirFor*(ws: string): string =
  ## The merge base of a snap workspace: `<ws>/.3code/snapshot/`, where
  ## the workspace's complete before-bytes copy lives. Pure: nothing is
  ## created.
  ws / dirsettings.StoreDirName / BaseCaptureDirName

proc baseCaptureRel*(): string =
  ## The merge base as a root-relative target, for `deleteTarget` and
  ## `resolveTarget`.
  dirsettings.StoreDirName & "/" & BaseCaptureDirName

# ---------------------------------------------------------------------------
# Canonical paths and validation
# ---------------------------------------------------------------------------

proc ioPath*(path: string): string =
  ## Filesystem I/O spelling for a path: absolute Windows paths take the
  ## extended-length form so workspace I/O outruns MAX_PATH; POSIX paths
  ## come back unchanged. Pure string operation (no symlink resolution).
  when defined(windows):
    if path.len == 0: return path
    var p = path.replace('/', '\\')
    if p.startsWith(ExtPathPrefix) or p.startsWith(ExtUncPrefix): return p
    if p.startsWith("\\\\"):
      return ExtUncPrefix & p[2 .. ^1]
    if p.len >= 3 and p[1] == ':' and p[2] == '\\':
      return ExtPathPrefix & p
    return path
  else:
    path

proc plainPath*(path: string): string =
  ## Strip an extended-length Windows prefix from a path a filesystem
  ## enumeration returned, so logical manifest keys stay normal paths.
  when defined(windows):
    if path.startsWith(ExtUncPrefix): "\\\\" & path[ExtUncPrefix.len .. ^1]
    elif path.startsWith(ExtPathPrefix): path[ExtPathPrefix.len .. ^1]
    else: path
  else:
    path

proc canonicalPath*(path: string): string =
  ## Canonical form of `path`: absolute, resolved left to right with
  ## symlinks expanded before `..` is collapsed (the lookup order the OS
  ## uses, so `<tree>/link/../x` cannot look like `<tree>/x` when `link`
  ## points elsewhere). Components that do not exist yet are appended
  ## lexically — write targets may not exist. Empty for empty input.
  ## Mirrors the sandbox gate's `resolveRawPath`; kept local so the
  ## layout module stays below the policy gate.
  if path.len == 0: return ""
  var p = path
  when defined(windows):
    p = p.replace('/', '\\')
    if not (p.len >= 2 and p[1] == ':' or p.startsWith("\\")):
      try: p = absolutePath(p)
      except CatchableError: discard
  else:
    if not p.startsWith("/"):
      try: p = absolutePath(p)
      except CatchableError: discard
  when defined(windows):
    var root = ""
    var rest = p
    if rest.len >= 2 and rest[1] == ':':
      root = rest[0].toUpperAscii & ":\\"
      rest = if rest.len >= 3 and rest[2] == '\\': rest[3 .. ^1]
             else: rest[2 .. ^1]
    elif rest.startsWith("\\\\"):
      let s1 = rest.find('\\', 2)
      if s1 > 2:
        let s2 = rest.find('\\', s1 + 1)
        if s2 > s1:
          root = rest[0 .. s2]
          rest = rest[s2 + 1 .. ^1]
        else:
          root = rest & "\\"
          rest = ""
      else:
        return rest.normalizedPath
    else:
      root = "\\"
      rest = rest[1 .. ^1]
    var stack: seq[string] = @[]
    var pending: seq[string] = @[]
    let parts = rest.split('\\')
    for i in countdown(parts.len - 1, 0):
      if parts[i].len > 0: pending.add parts[i]
    var links = 0
    const MaxLinkDepth = 40
    while pending.len > 0:
      let seg = pending.pop()
      if seg.len == 0 or seg == ".": continue
      if seg == "..":
        if stack.len > 0: discard stack.pop()
        continue
      let cur = if stack.len == 0: root & seg
                else: root & stack.join("\\") & "\\" & seg
      if links < MaxLinkDepth and symlinkExists(ioPath(cur)):
        let target = plainPath(
          try: expandSymlink(ioPath(cur)).replace('/', '\\')
          except CatchableError: "")
        if target.len > 0:
          inc links
          var t = target
          if t.len >= 3 and t[1] == ':' and t[2] == '\\':
            root = t[0].toUpperAscii & ":\\"
            stack.setLen(0)
            t = t[3 .. ^1]
          elif t.startsWith("\\\\"):
            let s1 = t.find('\\', 2)
            let s2 = if s1 > 2: t.find('\\', s1 + 1) else: -1
            if s2 > s1:
              root = t[0 .. s2]
              stack.setLen(0)
              t = t[s2 + 1 .. ^1]
          elif t.startsWith("\\"):
            stack.setLen(0)
            t = t[1 .. ^1]
          let tParts = t.split('\\')
          for i in countdown(tParts.len - 1, 0):
            if tParts[i].len > 0: pending.add tParts[i]
          continue
      stack.add seg
    if stack.len == 0: return root
    return root & stack.join("\\")
  else:
    var stack: seq[string] = @[]
    var pending: seq[string] = @[]
    let parts = p.split('/')
    for i in countdown(parts.len - 1, 0):
      if parts[i].len > 0: pending.add parts[i]
    var links = 0
    const MaxLinkDepth = 40
    while pending.len > 0:
      let seg = pending.pop()
      if seg.len == 0 or seg == ".": continue
      if seg == "..":
        if stack.len > 0: discard stack.pop()
        continue
      let cur = if stack.len == 0: "/" & seg
                else: "/" & stack.join("/") & "/" & seg
      if links < MaxLinkDepth and symlinkExists(cur):
        let target =
          try: expandSymlink(cur)
          except CatchableError: ""
        if target.len > 0:
          inc links
          if target.startsWith("/"):
            stack.setLen(0)
          let tParts = target.split('/')
          for i in countdown(tParts.len - 1, 0):
            if tParts[i].len > 0: pending.add tParts[i]
          continue
      stack.add seg
    if stack.len == 0: return "/"
    return "/" & stack.join("/")

const TargetSeps = when defined(windows): {'/', '\\'} else: {'/'}

proc hasParentRef*(path: string): bool =
  ## True when any separator-delimited segment of `path` is `..`.
  for seg in path.split({'/', '\\'}):
    if seg == "..": return true
  false

proc insideCanonical(ancestor, path: string): bool =
  if ancestor.len == 0 or path.len == 0: return false
  if path == ancestor: return true
  let prefix = if ancestor[^1] in {'/', '\\'}: ancestor
               else: ancestor & $DirSep
  when defined(windows):
    path.len >= prefix.len and
      path[0 ..< prefix.len].cmpIgnoreCase(prefix) == 0
  else:
    path.startsWith(prefix)

proc isInsideTree*(root, path: string): bool =
  ## True when the canonical `path` is `root` or lies below it. Both
  ## sides are canonicalized, so a symlinked root (`/tmp` on macOS)
  ## compares by its real location and a link that leaves the tree is
  ## not inside it.
  let r = canonicalPath(root)
  let p = canonicalPath(path)
  insideCanonical(r, p)

proc absoluteRoot*(root: string): string =
  ## The canonical form of a workspace root: absolute, symlinks resolved
  ## and `..` refused. Raises ValueError for an empty, relative or
  ## parent-traversing root — a workspace root must name the same
  ## directory across cwd changes.
  if root.len == 0:
    raise newException(ValueError, "workspace root is empty")
  if '\0' in root:
    raise newException(ValueError, "workspace root contains a NUL byte")
  if hasParentRef(root):
    raise newException(ValueError, "workspace root contains '..': " & root)
  when defined(windows):
    let absolute = (root.len >= 2 and root[1] == ':') or
                   root.startsWith("\\")
  else:
    let absolute = root.startsWith("/")
  if not absolute:
    raise newException(ValueError, "workspace root must be absolute: " & root)
  canonicalPath(root)

proc safeRelativeTarget*(target: string): string =
  ## Validate a root-relative target (`a/b.txt`, `./a`): rejects empty,
  ## absolute and drive-qualified spellings, `..` segments and NUL
  ## bytes, and returns the normalized relative path. Raises ValueError.
  ## The root itself (`.` or an empty result) is not a target.
  if target.len == 0:
    raise newException(ValueError, "relative target is empty")
  if '\0' in target:
    raise newException(ValueError, "relative target contains a NUL byte")
  when defined(windows):
    if target[0] in {'/', '\\'}:
      raise newException(ValueError,
        "relative target must not be absolute: " & target)
    if target.len >= 2 and target[1] == ':':
      raise newException(ValueError,
        "relative target must not name a drive: " & target)
  else:
    if target[0] == '/':
      raise newException(ValueError,
        "relative target must not be absolute: " & target)
  for seg in target.split(TargetSeps):
    if seg == "..":
      raise newException(ValueError,
        "relative target must not contain '..': " & target)
  var norm = target
  when DirSep != '/':
    norm = norm.replace('/', DirSep)
  norm = normalizedPath(norm)
  if norm.len == 0 or norm == ".":
    raise newException(ValueError,
      "relative target names the root itself: " & target)
  norm

proc resolveTarget*(root, target: string): string =
  ## The canonical path of `target` inside `root`. `root` must be an
  ## absolute root and `target` an in-tree relative path; a symlinked
  ## component under the root that points outside the tree — or back at
  ## the root itself — is a redirect and refused. Raises ValueError.
  let realRoot = absoluteRoot(root)
  let rel = safeRelativeTarget(target)
  let real = canonicalPath(realRoot / rel)
  if real.len == 0 or real == realRoot or
     not insideCanonical(realRoot, real):
    raise newException(ValueError,
      "target escapes the workspace root: " & target & " (root " & root & ")")
  real

proc deleteTarget*(root, target: string): string =
  ## The canonical path a recursive workspace delete may remove: a safe
  ## relative target strictly inside `root`, reached without any
  ## symlinked component on the way (a link could redirect the delete
  ## out of the tree) and never the store or a cache root itself.
  ## Raises ValueError.
  let realRoot = absoluteRoot(root)
  let rel = safeRelativeTarget(target)
  if rel == dirsettings.StoreDirName:
    raise newException(ValueError,
      "recursive delete target must not be the store: " & target)
  var cur = realRoot
  for seg in rel.split(TargetSeps):
    if seg.len == 0 or seg == ".": continue
    cur = cur / seg
    if symlinkExists(ioPath(cur)):
      raise newException(ValueError,
        "recursive delete target goes through a link: " & target)
  let real = canonicalPath(realRoot / rel)
  if real.len == 0 or real == realRoot or
     not insideCanonical(realRoot, real):
    raise newException(ValueError,
      "delete target escapes the workspace root: " & target &
      " (root " & root & ")")
  for which in [crSnaps, crGoal, crSubs, crBurst]:
    if real == canonicalPath(cacheRootDirFor(realRoot, which)):
      raise newException(ValueError,
        "recursive delete target must not be a cache root: " & target)
  real

# ---------------------------------------------------------------------------
# Cache roots (on demand)
# ---------------------------------------------------------------------------

proc ensureMarkerFile*(path, content: string) =
  ## Write `path` with `content` when nothing is there yet. An existing
  ## file — our marker or someone else's — is left exactly as it is. The
  ## bytes land through a sibling temp file, so an interruption never
  ## leaves a half-written marker in place.
  let iop = ioPath(path)
  if fileExists(iop) or symlinkExists(iop): return
  let iot = ioPath(path & "." & $getCurrentProcessId() & ".tmp")
  var done = false
  try:
    writeFile(iot, content)
    if fileExists(iop) or symlinkExists(iop):
      return
    try:
      moveFile(iot, iop)
      done = true
    except OSError:
      # Another creator published the marker first; theirs is as good.
      if not (fileExists(iop) or symlinkExists(iop)): raise
      done = true
  finally:
    if not done:
      try: discard tryRemoveFile(iot)
      except CatchableError: discard

proc cacheRootAnchor(root: string; which: CacheRoot): string =
  ## The tree a cache root must stay inside: the project root for the
  ## in-tree roots; for the goal store, the store's parent — the project
  ## root, or `<user config>/dirs` when `dirconfig = "user"` moved the
  ## store out of the project.
  case which
  of crSnaps, crSubs, crBurst:
    absoluteRoot(root)
  of crGoal:
    absoluteRoot(dirsettings.storeDirFor(root).parentDir)

proc ensureCacheRoot*(root: string; which: CacheRoot): string =
  ## Create cache root `which` under `root` on demand: the directory, an
  ## `.gitignore` holding exactly `*` and a `CACHEDIR.TAG` signature,
  ## each written only when absent. Existing content — markers, older
  ## markers, unrelated files, nested workspaces — is never touched, and
  ## nothing at all is written when the root is already there. Raises
  ## ValueError when `root` is not an absolute root or the cache root
  ## redirects out of its tree (a symlinked `.3code` or `.3code/snaps`
  ## pointing elsewhere). Returns the canonical directory.
  let base = absoluteRoot(root)
  let anchor = cacheRootAnchor(base, which)
  let dir = cacheRootDirFor(base, which)
  let real = canonicalPath(dir)
  if real.len == 0 or real == anchor or not insideCanonical(anchor, real):
    raise newException(ValueError,
      "cache root redirects out of the tree: " & dir)
  createDir(ioPath(real))
  ensureMarkerFile(real / CacheIgnoreName, CacheIgnoreContent)
  ensureMarkerFile(real / CacheTagName, CacheTagContent)
  real

# ---------------------------------------------------------------------------
# Windows extended-length paths
# ---------------------------------------------------------------------------

proc windowsExtendedPath*(path: string): string =
  ## The extended-length Windows spelling of an absolute path: `\\?\`
  ## for a drive path (`C:\dir` → `\\?\C:\dir`) and `\\?\UNC\` for a UNC
  ## share (`\\server\share\dir` → `\\?\UNC\server\share\dir`). Raises
  ## ValueError for an empty, relative, drive-relative, device (`\\.\`)
  ## or parent-traversing path: Windows does not normalize an extended
  ## path, so the input must already be a clean absolute path.
  ## Already-extended paths pass through with separators normalized.
  if path.len == 0:
    raise newException(ValueError, "extended path is empty")
  if '\0' in path:
    raise newException(ValueError, "extended path contains a NUL byte")
  let p = path.replace('/', '\\')
  for seg in p.split('\\'):
    if seg == "." or seg == "..":
      raise newException(ValueError,
        "extended path must be normalized: " & path)
  if p.startsWith(ExtUncPrefix) or p.startsWith(ExtPathPrefix):
    return p
  if p.startsWith("\\\\.\\"):
    raise newException(ValueError,
      "device path is not a file path: " & path)
  if p.startsWith("\\\\"):
    let rest = p[2 .. ^1]
    let parts = rest.split('\\')
    if parts.len < 2 or parts[0].len == 0 or parts[1].len == 0:
      raise newException(ValueError, "UNC path names no share: " & path)
    return ExtUncPrefix & rest
  if p.len >= 2 and p[1] == ':':
    if p.len < 3 or p[2] != '\\':
      raise newException(ValueError, "path is drive-relative: " & path)
    return ExtPathPrefix & p
  raise newException(ValueError, "extended path must be absolute: " & path)

proc extPath*(path: string): string =
  ## The spelling snapshot I/O hands to the filesystem: absolute, and on
  ## Windows extended-length (`\\?\` / `\\?\UNC\`) so nested workspace
  ## paths outrun MAX_PATH. POSIX paths come back as the plain canonical
  ## absolute path. Raises ValueError for an empty path.
  if path.len == 0:
    raise newException(ValueError, "path is empty")
  let abs = canonicalPath(path)
  when defined(windows):
    windowsExtendedPath(abs)
  else:
    abs

proc extTarget*(root, target: string): string =
  ## The extended-length spelling of a validated in-tree target: what
  ## snapshot I/O opens after `resolveTarget`.
  extPath(resolveTarget(root, target))

# ---------------------------------------------------------------------------
# Strict workspace capture (`captureComplete`)
# ---------------------------------------------------------------------------

const
  ManifestMaxEntries* = 20000
    ## Walk budget: the manifest stops recording (and the walk stops)
    ## past this many paths. A tree this size is already far past what
    ## the capped feeds can render; the degradation is documented, not
    ## silent — folds past the budget surface as "content not captured".
  SnapshotRefuseFiles* = ManifestMaxEntries
    ## A walk that hit the entry budget found more paths than any
    ## snapshot could serve: refuse rather than arm a truncated store.

type CaptureOutcome* = enum
  ## How a strict workspace capture ended. `coComplete` means every
  ## selected file's before-bytes are in the destination's merge base;
  ## every other value is a failure — the partial store is removed and
  ## the manifest is empty. `coTooManyFiles` is the walk's entry budget
  ## refusing the tree, `coCancelled` the probe firing mid-walk or
  ## mid-copy, `coIncomplete` any selected file whose before-bytes could
  ## not be read and copied (the `soIncomplete`-style answer: a
  ## workspace base is either complete or absent).
  coComplete, coTooManyFiles, coCancelled, coIncomplete

proc localSig*(path: string): ManifestSig =
  ## (mtime, size, inode); size -1 on stat failure, which callers treat
  ## as "unreadable, skip" rather than as a real signature. Mirrors
  ## actions.fileSig's shape but carries the inode (rename identity)
  ## and is local: actions imports snap for the fold, so the dependency
  ## only points one way.
  try:
    let fi = getFileInfo(ioPath(path))
    (fi.lastWriteTime, fi.size.int, int64(fi.id.file))
  except CatchableError:
    (Time(), -1, 0'i64)

proc relUnder(root, path: string): string =
  ## The `/`-spelled relative path of `path` below the absolute `root`.
  path.substr(root.len + 1).replace('\\', '/')

proc gitfileGitDir(path: string): string =
  ## The gitdir a nested directory's `.git` gitfile points at: a linked
  ## git worktree lives elsewhere and only leaves this file behind (a
  ## real checkout has `.git/` as a directory, already excluded by the
  ## cascade). "" when `.git` is not a resolvable gitfile.
  let dotGit = ioPath(path / ".git")
  try:
    if not fileExists(dotGit): return ""
    for l in readFile(dotGit).splitLines:
      let line = l.strip
      if line.startsWith("gitdir:"):
        let g = line.substr("gitdir:".len).strip
        if g.len == 0: return ""
        let resolved = if isAbsolute(g): g else: path / g
        return absolutePath(resolved)
    ""
  except CatchableError:
    ""

proc walkTree*(root: string; policy: var SnapshotPolicy;
              cancelled: proc (): bool {.gcsafe.} = nil): Table[string, ManifestSig] =
  ## The policy walk: the resolved selection policy (`ignore.nim`) —
  ## base globals, nested `.ignore` rules, `.gitignore`, alternate file,
  ## `.3code/snap` overrides — decides every path. A directory is pruned
  ## only when its evaluation ends ignored AND no anchored negation
  ## *after* the ignoring line in the cascade could match beneath it
  ## (last match wins, like git); every surviving file is filtered at
  ## record time against the full list. `.3code/` is excluded at every
  ## depth by the evaluator itself, and links are never followed:
  ## `walkDir` reports them as links and the `else` arm drops them.
  ##
  ## `policy` is `var` because the walk pins every visited directory's
  ## own `.ignore`/`.gitignore` rules into it as it goes (see
  ## `recordDirRules`), so the caller can persist the resolved selection.
  ## A nested git worktree (a `.git` gitfile resolving to another
  ## checkout's gitdir, or to a different one than the root's own) is
  ## pruned like ignored content: another tree's bytes never enter the
  ## manifest or the store.
  let rootGitDir = gitfileGitDir(root)
  type DirCtx = tuple[path: string, segs: seq[string], rules: WalkRules]
  var stack: seq[DirCtx] =
    @[(root, @[], policy.recordDirRules(root, ""))]
  while stack.len > 0:
    if cancelled != nil and cancelled(): return
    let ctx = stack.pop()
    # skipSpecial: fifos and device nodes must never enter the manifest,
    # because the fold (and the store copy, now) reads what the walk
    # records and opening a fifo read-only blocks until a writer appears -
    # test debris (the still repo's suite leaves one in build/tests) would
    # brick the session with no cancel watcher in sight.
    var fileSegs = ctx.segs  # scratch: one alloc per directory, not per file
    for kind, rawPath in walkDir(ioPath(ctx.path), checkDir = false,
                                 skipSpecial = true):
      if result.len >= ManifestMaxEntries: return
      let p = plainPath(rawPath)
      let name = p.lastPathPart
      case kind
      of pcDir:
        var segs = ctx.segs
        segs.add name
        let wtGitDir = gitfileGitDir(p)
        if wtGitDir.len > 0 and wtGitDir != rootGitDir:
          # A nested worktree of another checkout: pruned like ignored
          # content — it belongs to a different tree, so neither the
          # manifest nor the store ever sees it.
          continue
        let rel = segs.join("/")
        let childOwn = policy.recordDirRules(p, rel)
        let at = policy.ignoredAt(ctx.rules, segs, isDir = true)
        if at >= 0 and
            not policy.couldReinclude(ctx.rules, childOwn, segs, after = at):
          continue
        stack.add (p, segs, mergeRules(ctx.rules, childOwn))
      of pcFile:
        fileSegs.add name
        let kept = not policy.ignoredSegs(ctx.rules, fileSegs, isDir = false)
        fileSegs.setLen ctx.segs.len
        if kept:
          let sig = localSig(p)
          if sig.size >= 0: result[p] = sig
      else: discard  # symlinks and specials: never followed or recorded

proc copyBeforeBytes*(src, dst: string): bool =
  ## Copy `src` to `dst` as a real byte copy: parent directories created,
  ## never a hardlink or a link back to the source (the content is always
  ## read and rewritten, so editing either side never touches the other),
  ## mode bits preserved (executable files stay executable) and the byte
  ## count verified against the source. False on any failure, with the
  ## partial destination removed so a half-copy can never pass for
  ## before-bytes.
  let s = ioPath(src)
  let d = ioPath(dst)
  try:
    createDir(ioPath(d.parentDir))
    copyFileWithPermissions(s, d, ignorePermissionErrors = false)
    if getFileSize(d) != getFileSize(s):
      raise newException(IOError, "byte count mismatch after copy")
    result = true
  except CatchableError:
    try:
      if fileExists(d): removeFile(d)
    except CatchableError: discard
    result = false

type CompleteCapture* = object
  ## Result of a strict complete copy: the resolved selection policy and
  ## the manifest of the selected set. `ok` is true only when every
  ## selected file's before-bytes are in the destination's merge base;
  ## otherwise `outcome` says why and `manifest` is empty — the partial
  ## store is already gone.
  ok*: bool
  outcome*: CaptureOutcome
  manifest*: Table[string, ManifestSig]
  policy*: string  ## the resolved selection policy, as `policyText`

proc captureComplete*(root, dest: string;
                      cancelled: proc (): bool {.gcsafe.} = nil;
                      honourGitignore = true;
                      alternateIgnoreFile = ""): CompleteCapture =
  ## Strict complete-copy mode for workspaces: walk `root` under the
  ## snapshot selection policy and copy every selected file's bytes into
  ## the destination's own merge base (`<dest>/.3code/snapshot/`).
  ##
  ## Unlike the goal arm there is no per-file or total byte budget and no
  ## marker floor: a file the walk selected either lands in the store
  ## byte for byte — a real copy, never a hardlink to the parent — or the
  ## capture fails. The walk's entry budget (`SnapshotRefuseFiles`) is a
  ## refusal, not an omission. Outcomes (`CaptureOutcome`): `coComplete`
  ## on success, `coTooManyFiles` over the walk budget, `coCancelled`
  ## when the probe fires, `coIncomplete` when the root or destination is
  ## not a directory, a path redirects out of its tree, or any selected
  ## file could not be read and copied. On any failure the partial store is
  ## removed and `manifest` is empty: a failed capture leaves no usable
  ## base. Any previous content of `<dest>/.3code/snapshot/` is replaced
  ## (it is the store this call owns); the rest of `<dest>/.3code/` is
  ## never touched. Raises ValueError for a non-absolute or `..`-
  ## traversing `root`/`dest`.
  result.outcome = coIncomplete
  let base = absoluteRoot(root)
  let destAbs = absoluteRoot(dest)
  if not dirExists(ioPath(base)) or not dirExists(ioPath(destAbs)): return
  var policy = loadPolicy(base, honourGitignore, alternateIgnoreFile)
  let walked = walkTree(base, policy, cancelled)
  result.policy = policyText(policy)
  if cancelled != nil and cancelled():
    result.outcome = coCancelled
    return
  if walked.len >= SnapshotRefuseFiles:
    result.outcome = coTooManyFiles
    return
  let store =
    try:
      # The store is ours to replace; `deleteTarget` refuses a `.3code`
      # or `snapshot` redirected through a link out of the tree.
      let real = deleteTarget(destAbs, baseCaptureRel())
      if dirExists(ioPath(real)): removeDir(ioPath(real))
      createDir(ioPath(real))
      real
    except CatchableError:
      return
  var done = false
  defer:
    if not done:
      try: removeDir(ioPath(store))
      except CatchableError: discard
  let storeExt = extPath(store)
  var manifest = initTable[string, ManifestSig]()
  for p in toSeq(walked.keys).sorted:
    if cancelled != nil and cancelled():
      result.outcome = coCancelled
      return
    let rel = relUnder(base, p)
    # Per-file the source goes through the extended-length, in-tree
    # validated spelling (a link swapped in under the tree is a redirect);
    # the destination store is fresh, so its relative spellings are ours.
    let src =
      try: extTarget(base, rel)
      except CatchableError: return
    let dst =
      try: storeExt / safeRelativeTarget(rel)
      except CatchableError: return
    if not copyBeforeBytes(src, dst):
      return
    manifest[p] = walked[p]
  done = true
  result.ok = true
  result.outcome = coComplete
  result.manifest = manifest

# ---------------------------------------------------------------------------
# Snapshot names
# ---------------------------------------------------------------------------

const
  SnapNameMaxLen* = 20
    ## Longest canonical snapshot name.
  SnapManifestName* = "manifest.json"
    ## `<ws>/.3code/manifest.json`: the workspace's own metadata, beside
    ## its merge base inside the snap's `.3code/` — never in the parent.
    ## The name cannot collide with `.3code/snap` (the committable project
    ## config), which lives in the parent's store, not in the snap's.
  SnapTimestampFormat* = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    ## `created_at`: UTC, second resolution, `Z` suffix.
  ReservedDeviceNames = [
    "con", "nul", "aux", "prn",
    "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
    "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9"]
    ## Windows device names a snapshot directory must never take, in any
    ## case: a directory spelled `nul` is unusable on Windows, and a name
    ## that works on one platform and not another is not a name.
  SnapVerbNames = ["apply", "drop"]
    ## The `:snap` verbs: a workspace under either word could never be
    ## entered in a session, because `:snap apply` and `:snap drop` mean
    ## the merge and the discard.

proc isReservedSnapName*(name: string): bool =
  ## True for a Windows device name (`con`, `nul`, `aux`, `prn`,
  ## `com1`-`com9`, `lpt1`-`lpt9`), whatever case it is spelled in.
  let lower = name.toLowerAscii
  for d in ReservedDeviceNames:
    if lower == d: return true
  false

proc canonicalSnapName*(raw: string): string =
  ## Canonicalize a snapshot name: 1-20 characters of lowercase ASCII
  ## letters, digits or hyphens. Rejects empty, over-long, unsafe
  ## spellings (path separators, dots, spaces, other punctuation and
  ## non-ASCII), names starting or ending with `-` (a leading `-` is a
  ## CLI flag, a trailing one reads as a prefix), Windows device names
  ## and the `:snap` verbs (`apply`, `drop`). Raises ValueError.
  if raw.len == 0:
    raise newException(ValueError, "snap name is empty")
  if raw.len > SnapNameMaxLen:
    raise newException(ValueError,
      "snap name is longer than " & $SnapNameMaxLen & " characters: " & raw)
  for c in raw:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '-'}:
      raise newException(ValueError,
        "snap name contains a character outside [a-z0-9-]: " & raw)
  result = raw.toLowerAscii
  if result[0] == '-' or result[^1] == '-':
    raise newException(ValueError,
      "snap name must not start or end with '-': " & raw)
  if isReservedSnapName(result):
    raise newException(ValueError,
      "snap name is a reserved device name: " & raw)
  if result in SnapVerbNames:
    raise newException(ValueError,
      "snap name is a :snap verb: " & raw)

proc snapshotLockDir*(parent, name: string): string =
  ## Directory whose lock `3code -s <name>` takes. The process cwd becomes
  ## this path (`<parent>/.3code/snaps/<name>`), so the claim is that
  ## workspace and never `parent` — the main directory lock. Distinct
  ## names therefore do not share a lock.
  snapsDirFor(absoluteRoot(parent)) / canonicalSnapName(name)

proc nextAutoSnapName(name: string): string =
  ## The successor of an auto name in enumeration order: `a` -> `b`, `z`
  ## -> `aa`, `az` -> `ba`, `zz` -> `aaa`. "" once the last length-20
  ## name is used up.
  var i = name.len - 1
  while i >= 0 and name[i] == 'z':
    dec i
  if i < 0:
    # Every letter is already `z`: grow to the next length, unless the
    # name is at the length limit.
    if name.len >= SnapNameMaxLen: return ""
    return "a" & repeat('a', name.len)
  result = name[0 ..< i] & chr(name[i].ord + 1) &
           repeat('a', name.len - i - 1)

proc snapDirEntries(snapsDir: string): seq[string] =
  ## The entry names directly inside a snaps directory (nothing when the
  ## directory does not exist yet). Links and specials are included by
  ## name so an occupied name is never mistaken for a free one.
  result = @[]
  if not dirExists(ioPath(snapsDir)): return
  for kind, name in walkDir(ioPath(snapsDir), relative = true, checkDir = false,
                            skipSpecial = false):
    result.add name

proc allocateSnapNameIn*(snapsDir: string; reserved: openArray[string] = []): string =
  ## The lowest free auto name in `snapsDir`: `a`..`z`, then `aa`, `ab`,
  ## ... in enumeration order. Every existing entry counts as occupied
  ## compared lowercased, so a case variant of a name is never handed out
  ## twice; `reserved` names (e.g. a name a live session is about to
  ## take) are skipped too. "" when the name space is exhausted.
  var taken: seq[string] = @[]
  for e in snapDirEntries(snapsDir):
    taken.add e.toLowerAscii
  for r in reserved:
    taken.add r.toLowerAscii
  var cand = "a"
  while cand.len > 0:
    if cand notin taken: return cand
    cand = nextAutoSnapName(cand)
  ""

proc allocateSnapName*(root: string; reserved: openArray[string] = []): string =
  ## `allocateSnapNameIn` under the project root's `.3code/snaps/`. Pure:
  ## nothing is created.
  allocateSnapNameIn(snapsDirFor(absoluteRoot(root)), reserved)

type
  SnapEntryKind* = enum
    ## How a snap name resolves against `.3code/snaps/`.
    sekCreate,  ## the name is free: the workspace does not exist yet
    sekReopen   ## an existing snap an explicit name may open
  SnapEntry* = object
    name*: string  ## canonical name
    path*: string  ## workspace directory (`<root>/.3code/snaps/<name>`)
    kind*: SnapEntryKind
    explicit*: bool
      ## True when the caller named the snap. Publishing an explicit name
      ## that appeared concurrently is a refusal (never a silent reopen
      ## and never a replace), while an auto name steps to the next free
      ## one.

proc newSnapEntry*(root: string): SnapEntry =
  ## The bare/lazy entry: the lowest free auto name, always a fresh
  ## workspace. It never reopens an existing snap — only an explicit
  ## name may — and it creates nothing. Raises ValueError when the name
  ## space is exhausted.
  let snapsDir = snapsDirFor(absoluteRoot(root))
  let name = allocateSnapNameIn(snapsDir)
  if name.len == 0:
    raise newException(ValueError, "no free snapshot name is left in " & snapsDir)
  SnapEntry(name: name, path: snapsDir / name, kind: sekCreate,
            explicit: false)

proc namedSnapEntry*(root, raw: string): SnapEntry =
  ## Resolve an explicit snap name under `root`: canonicalize `raw`
  ## (ValueError for an unsafe, over-long or device name), refuse a case
  ## collision with an existing entry, and report whether the workspace
  ## already exists (`sekReopen`) or must be created (`sekCreate`). A
  ## link where the workspace should be is refused: a snap is always a
  ## real directory inside the tree.
  let snapsDir = snapsDirFor(absoluteRoot(root))
  let name = canonicalSnapName(raw)
  for existing in snapDirEntries(snapsDir):
    if existing != name and existing.toLowerAscii == name:
      raise newException(ValueError,
        "snap name collides by case with existing entry '" & existing &
        "': " & raw)
  let path = snapsDir / name
  if symlinkExists(ioPath(path)):
    raise newException(ValueError, "snap entry is a link, not a workspace: " & path)
  if dirExists(ioPath(path)):
    SnapEntry(name: name, path: path, kind: sekReopen, explicit: true)
  elif fileExists(ioPath(path)):
    raise newException(ValueError, "snap entry is a file, not a workspace: " & path)
  else:
    SnapEntry(name: name, path: path, kind: sekCreate, explicit: true)

type
  SnapManifest* = object
    ## One snap workspace's `.3code/manifest.json`: what it is called,
    ## which parent tree it was copied from and how that copy selected
    ## its files, plus where its merge base lives.
    name*: string       ## canonical name, equal to the directory name
    title*: string      ## free-form human title (may be empty)
    createdAt*: string  ## UTC timestamp, `SnapTimestampFormat`
    parent*: string     ## canonical absolute path of the parent tree
    policy*: string     ## resolved selection policy, `policyText`
    baseRef*: string    ## merge base reference, `baseCaptureRel()`
    ##
    ## Every field is required on disk: a manifest with a missing field
    ## is incomplete metadata, not a manifest with a default.

const ManifestFieldNames = ["name", "title", "created_at", "parent",
                            "policy", "base_ref"]

proc snapManifestPath*(ws: string): string =
  ## `<ws>/.3code/manifest.json`: the workspace's own metadata.
  ws / dirsettings.StoreDirName / SnapManifestName

proc formatSnapTimestamp*(t: Time): string =
  ## `created_at` spelling of a moment (UTC, `Z` suffix).
  t.utc.format(SnapTimestampFormat)

proc snapTimestampNow*(): string =
  ## The current moment as a manifest `created_at` value.
  formatSnapTimestamp(getTime())

proc parseSnapTimestamp*(s: string): Time =
  ## Parse a manifest `created_at` value. Raises ValueError for anything
  ## not exactly `yyyy-MM-ddTHH:mm:ssZ`.
  if s.len != 20:
    raise newException(ValueError, "snap timestamp is malformed: " & s)
  try:
    result = parse(s, SnapTimestampFormat, utc()).toTime
  except CatchableError:
    raise newException(ValueError, "snap timestamp is malformed: " & s)

proc formatSnapAge*(createdAt: string; now = getTime()): string =
  ## Short age for the reuse notice (`Continuing existing snap '<name>'
  ## (created <age> ago)`): seconds, minutes, hours or days.
  let then = parseSnapTimestamp(createdAt)
  var secs = toUnix(now) - toUnix(then)
  if secs < 0: secs = 0
  if secs < 60: result = $secs & "s"
  elif secs < 3600: result = $(secs div 60) & "m"
  elif secs < 86400: result = $(secs div 3600) & "h"
  else: result = $(secs div 86400) & "d"

proc checkManifestRecord(m: SnapManifest) =
  ## Every rule about a manifest record that does not depend on where it
  ## sits: a canonical name, a parseable timestamp, a canonical absolute
  ## parent, the expected base reference and a selection policy that
  ## parses. Raises ValueError.
  if m.name != canonicalSnapName(m.name):
    raise newException(ValueError,
      "manifest name is not canonical: " & m.name)
  if '\0' in m.title:
    raise newException(ValueError, "manifest title contains a NUL byte")
  discard parseSnapTimestamp(m.createdAt)
  if m.parent.len == 0:
    raise newException(ValueError, "manifest parent is empty")
  if absoluteRoot(m.parent) != m.parent:
    raise newException(ValueError,
      "manifest parent is not a canonical absolute path: " & m.parent)
  if m.baseRef != baseCaptureRel():
    raise newException(ValueError,
      "manifest base reference is unexpected: " & m.baseRef)
  try:
    discard parsePolicyText(m.policy)
  except ValueError as e:
    raise newException(ValueError,
      "manifest selection policy is corrupt: " & e.msg)

proc checkManifest(wsRoot: string; m: SnapManifest) =
  ## Every rule about a manifest record, shared by the writer and the
  ## loader: the record's own rules plus the canonical name matching the
  ## workspace directory. Raises ValueError.
  checkManifestRecord(m)
  let dirName = wsRoot.lastPathPart
  if dirName != m.name:
    if dirName.toLowerAscii == m.name:
      raise newException(ValueError,
        "manifest name '" & m.name & "' collides by case with workspace " &
        "directory '" & dirName & "'")
    raise newException(ValueError,
      "manifest name '" & m.name & "' does not match workspace directory '" &
      dirName & "'")

proc writeManifestFile(path: string; m: SnapManifest) =
  ## Write a validated record to `path` through a sibling temp file
  ## renamed into place, so an interrupted write never leaves a
  ## half-written manifest. Raises IOError.
  let node = %*{
    "name": m.name,
    "title": m.title,
    "created_at": m.createdAt,
    "parent": m.parent,
    "policy": m.policy,
    "base_ref": m.baseRef}
  let iop = ioPath(path)
  let iot = ioPath(path & "." & $getCurrentProcessId() & ".tmp")
  createDir(ioPath(path.parentDir))
  var done = false
  try:
    writeFile(iot, pretty(node) & "\n")
    moveFile(iot, iop)
    done = true
  finally:
    if not done:
      try: discard tryRemoveFile(iot)
      except CatchableError: discard

proc writeSnapManifest*(ws: string; m: SnapManifest) =
  ## Persist the manifest under the workspace's own `.3code/`. The record
  ## is validated first (a bad name, timestamp, parent, base reference or
  ## policy is refused here, not found later), then written through a
  ## sibling temp file renamed into place. Raises ValueError / IOError.
  let root = absoluteRoot(ws)
  checkManifest(root, m)
  writeManifestFile(snapManifestPath(root), m)

proc writeStagedManifest(staging: string; m: SnapManifest) =
  ## Write the record into a staging tree, which still carries a
  ## temporary internal name: every record rule applies, and publishing
  ## under the final name is what makes the directory match. Raises
  ## ValueError / IOError.
  checkManifestRecord(m)
  writeManifestFile(snapManifestPath(absoluteRoot(staging)), m)

proc loadSnapManifest*(ws: string): SnapManifest =
  ## Read and validate `<ws>/.3code/manifest.json`. Strict: a missing or
  ## unreadable file, malformed JSON, a missing, mistyped or unknown
  ## field, a non-canonical or dir-mismatched name, an unparseable
  ## timestamp, a non-canonical parent, an unexpected base reference or a
  ## policy that does not parse all raise ValueError — corrupt metadata
  ## is an error, never a silent fallback to defaults.
  let root = absoluteRoot(ws)
  let path = snapManifestPath(root)
  let iop = ioPath(path)
  if symlinkExists(iop) or not fileExists(iop):
    raise newException(ValueError, "snap manifest is missing: " & path)
  let text =
    try: readFile(iop)
    except CatchableError as e:
      raise newException(ValueError, "snap manifest is unreadable: " & e.msg)
  let node =
    try: parseJson(text)
    except ValueError as e:
      raise newException(ValueError, "snap manifest is not valid JSON: " & e.msg)
  if node.kind != JObject:
    raise newException(ValueError, "snap manifest is not a JSON object: " & path)
  for key, _ in node.pairs:
    if key notin ManifestFieldNames:
      raise newException(ValueError,
        "snap manifest has an unknown field '" & key & "': " & path)
  for key in ManifestFieldNames:
    if not node.hasKey(key):
      raise newException(ValueError,
        "snap manifest is missing field '" & key & "': " & path)
    if node[key].kind != JString:
      raise newException(ValueError,
        "snap manifest field '" & key & "' is not a string: " & path)
  result = SnapManifest(
    name: node["name"].getStr,
    title: node["title"].getStr,
    createdAt: node["created_at"].getStr,
    parent: node["parent"].getStr,
    policy: node["policy"].getStr,
    baseRef: node["base_ref"].getStr)
  checkManifest(root, result)

proc validateSnapWorkspace*(ws: string): SnapManifest =
  ## Load and validate a whole workspace: a strict manifest plus the
  ## merge base it points at present, in-tree and not redirected. Any
  ## failure raises ValueError — an incomplete workspace is never opened
  ## as if it were whole.
  let root = absoluteRoot(ws)
  result = loadSnapManifest(root)
  let base =
    try: resolveTarget(root, baseCaptureRel())
    except ValueError as e:
      raise newException(ValueError,
        "snap merge base escapes the workspace: " & e.msg)
  if not dirExists(ioPath(base)):
    raise newException(ValueError, "snap merge base is missing: " & base)

const ApplyMarkerName* = "applied"
  ## Marker in a workspace's own `.3code/`: its presence means the merge
  ## into the parent already committed and only cleanup (leaving and
  ## removing the workspace) remains, so a retry must never replan or
  ## replay the merge.

proc applyMarkerPath*(ws: string): string =
  ## Where the committed-apply marker of a workspace lives.
  ws / dirsettings.StoreDirName / ApplyMarkerName

proc applyCommitted*(ws: string): bool =
  ## True when `ws` already committed its apply into the parent and a
  ## retry may only finish cleanup. A missing or corrupt marker reads
  ## as not committed.
  try: fileExists(ioPath(applyMarkerPath(ws)))
  except CatchableError: false

proc markApplyCommitted*(ws: string; summary = ""): bool =
  ## Atomically record that `ws`'s apply already committed. Best effort:
  ## true when the marker landed, false when it could not be written.
  let path = ioPath(applyMarkerPath(ws))
  let tmp = ioPath(applyMarkerPath(ws) & "." & $getCurrentProcessId() & ".tmp")
  try:
    writeFile(tmp, "committed\n" & summary)
    moveFile(tmp, path)
    result = true
  except CatchableError:
    result = false
    try: removeFile(tmp)
    except CatchableError: discard

type
  SnapWorkspaceRef* = object
    ## Where a directory sits in the snap layout: what a direct entry
    ## (`cd .3code/snaps/<name> && 3code`) resolves to.
    found*: bool
    root*: string    ## canonical workspace root
    name*: string    ## workspace directory name
    parent*: string  ## canonical parent tree the workspace belongs to

proc discoverSnapWorkspace*(dir: string): SnapWorkspaceRef =
  ## Recognize a direct entry: `dir` or one of its ancestors is a
  ## `.3code/snaps/<name>` directory. The innermost such directory wins,
  ## so a workspace nested inside another workspace belongs to its own
  ## parent. The returned name is the directory's spelling as found;
  ## validating it (`canonicalSnapName`) and the manifest is the
  ## caller's job. `.3code/snaps` itself is not a workspace.
  let real = canonicalPath(dir)
  if real.len == 0: return
  let marker = $DirSep & dirsettings.StoreDirName & $DirSep & SnapsDirName & $DirSep
  var idx = -1
  var startPos = 0
  while true:
    let i = real.find(marker, startPos)
    if i < 0: break
    idx = i
    startPos = i + 1
  if idx < 0: return
  let nameStart = idx + marker.len
  let rest = real.substr(nameStart)
  if rest.len == 0: return
  let name = rest.split(DirSep)[0]
  if name.len == 0: return
  let wsRoot = real.substr(0, nameStart - 1) & name
  if not dirExists(ioPath(wsRoot)): return
  let parent = if idx <= 0: $DirSep else: real.substr(0, idx - 1)
  SnapWorkspaceRef(found: true, root: wsRoot, name: name, parent: parent)

type
  SnapSummary* = object
    ## One row of the snapshot listing: a workspace the parent tree can
    ## reopen by name.
    name*: string
    title*: string      ## manifest title, "" when it has none
    createdAt*: string  ## manifest `created_at`
    path*: string       ## the workspace directory

proc listSnapWorkspaces*(root: string): seq[SnapSummary] =
  ## Every complete snapshot under `root/.3code/snaps/`, newest first.
  ## Staging directories (leading `.`) and entries that do not validate as
  ## a whole workspace are skipped: the listing offers only what
  ## `3code snap NAME` can actually enter.
  let snapsDir = snapsDirFor(absoluteRoot(root))
  if not dirExists(ioPath(snapsDir)): return
  for kind, name in walkDir(ioPath(snapsDir), relative = true, checkDir = false,
                            skipSpecial = false):
    if kind != pcDir: continue
    if name.len == 0 or name[0] == '.': continue
    let ws = snapsDir / name
    try:
      let m = validateSnapWorkspace(ws)
      result.add SnapSummary(name: m.name, title: m.title,
                             createdAt: m.createdAt, path: ws)
    except ValueError:
      discard
  result.sort(proc (a, b: SnapSummary): int =
    result = cmp(b.createdAt, a.createdAt)
    if result == 0: result = cmp(a.name, b.name))

# ---------------------------------------------------------------------------
# Atomic create/open
# ---------------------------------------------------------------------------

when defined(posix):
  proc cRename(src, dst: cstring): cint {.importc: "rename", header: "<stdio.h>".}

proc pathPresent(path: string): bool =
  ## True when any entry — directory, file or link (dangling included) —
  ## occupies `path`.
  let iop = ioPath(path)
  symlinkExists(iop) or fileExists(iop) or dirExists(iop)

proc publishDirNoReplace*(src, dst: string): bool =
  ## Move the complete directory `src` to `dst` in one rename, never
  ## replacing an existing entry. False when something already occupies
  ## `dst` — directory, file or link — with neither side touched; other
  ## rename failures raise OSError.
  ##
  ## The existence check rejects any entry already there, and the rename
  ## itself refuses to displace a populated directory — every real
  ## workspace holds `.3code/`. A competing creator publishes a complete
  ## tree the same way, so the loser meets an existing entry and never a
  ## partial copy.
  if pathPresent(dst): return false
  when defined(windows):
    # `moveFileExW` without MOVEFILE_REPLACE_EXISTING refuses an existing
    # destination, and src/dst are siblings, so there is no cross-volume
    # copy to expose.
    if moveFileExW(newWideCString(ioPath(src)), newWideCString(ioPath(dst)),
                   0'i32) != 0'i32:
      return true
    let err = osLastError()
    if int(err) == ERROR_ACCESS_DENIED or int(err) == ERROR_FILE_EXISTS or
       int(err) == ErrorAlreadyExists:
      return false
    raiseOSError(err, $(src, dst))
  else:
    if cRename(src.cstring, dst.cstring) == 0'i32: return true
    let err = osLastError()
    if int(err) == int(EEXIST) or int(err) == int(ENOTEMPTY) or
       int(err) == int(ENOTDIR) or int(err) == int(EISDIR):
      return false
    raiseOSError(err, $(src, dst))

proc freshStagingDir(snapsDir: string): string =
  ## A fresh temporary sibling name inside `.3code/snaps/`. The name
  ## starts with `.`, so it is never a canonical snap name: while a
  ## workspace is being built no entry resolution can mistake the
  ## staging tree for a workspace. Raises IOError when no name is free.
  let pid = $getCurrentProcessId()
  let stamp = $getTime().toUnix()
  var i = 0
  while true:
    let cand = snapsDir / (".staging-" & pid & "-" & stamp & "-" & $i)
    if not pathPresent(cand):
      createDir(ioPath(cand))
      if dirExists(ioPath(cand)): return cand
    inc i
    if i > 10000:
      raise newException(IOError, "no free staging name in " & snapsDir)

proc populateSnapWorkTree(staging: string): bool =
  ## Copy every file of the staged merge base into the workspace tree.
  ## The work files come from the staged base itself — the exact bytes
  ## merge will diff against — never from a second read of the parent,
  ## which another process may have changed in the meantime.
  let baseExt = extPath(baseCaptureDirFor(staging))
  let wsExt = extPath(staging)
  if not dirExists(baseExt): return false
  for rawP in walkDirRec(baseExt, yieldFilter = {pcFile}, checkDir = false,
                         skipSpecial = true):
    let p = plainPath(rawP)
    let rel = relativePath(p, plainPath(baseExt))
    let dstRel =
      try: safeRelativeTarget(rel)
      except CatchableError: return false
    if not copyBeforeBytes(p, wsExt / dstRel): return false
  result = true

type
  StagedSnap* = object
    ## A complete workspace under a temporary sibling name inside
    ## `.3code/snaps/`, not yet visible under a snap name.
    ok*: bool
    outcome*: CaptureOutcome
    dir*: string       ## staging directory; "" once published or dropped
    name*: string      ## the manifest's name: what publishing will use
    manifest*: SnapManifest

proc stageSnapWorkspace*(root: string; name: string; title = "";
                         cancelled: proc (): bool {.gcsafe.} = nil;
                         honourGitignore = true;
                         alternateIgnoreFile = ""): StagedSnap =
  ## Build a complete workspace under a fresh staging name inside
  ## `.3code/snaps/`: the strict capture of `root`'s selected files into
  ## the staging tree's own merge base, the manifest naming it `name`,
  ## and the work files copied out of that base. Nothing is visible under
  ## a canonical snap name until `publishStagedSnap` renames the whole
  ## tree into place.
  ##
  ## On any failure the staging tree is removed and `ok` is false with
  ## `outcome` saying why: a failed capture leaves no partial snap behind.
  ## Raises ValueError for a non-canonical name, a non-absolute root or a
  ## cache root redirected out of the tree.
  result = StagedSnap(ok: false, outcome: coIncomplete)
  let base = absoluteRoot(root)
  let canon = canonicalSnapName(name)
  let snaps = ensureCacheRoot(base, crSnaps)
  result.name = canon
  result.dir = freshStagingDir(snaps)
  var keepStaging = false
  defer:
    if not keepStaging and result.dir.len > 0:
      try: removeDir(ioPath(result.dir))
      except CatchableError: discard
  let cap = captureComplete(base, result.dir, cancelled, honourGitignore,
                            alternateIgnoreFile)
  if not cap.ok:
    result.outcome = cap.outcome
    return
  let m = SnapManifest(
    name: canon,
    title: title,
    createdAt: snapTimestampNow(),
    parent: base,
    policy: cap.policy,
    baseRef: baseCaptureRel())
  writeStagedManifest(result.dir, m)
  if not populateSnapWorkTree(result.dir):
    result.outcome = coIncomplete
    return
  result.ok = true
  result.outcome = coComplete
  result.manifest = m
  keepStaging = true

proc discardStagedSnap*(staged: var StagedSnap): bool =
  ## Remove an unpublished staging tree. True when nothing is left
  ## behind; false when the tree could not be removed (`staged.dir`
  ## still names it, so the caller can report the retained path).
  if staged.dir.len == 0: return true
  try:
    removeDir(ioPath(staged.dir))
    staged.dir = ""
    staged.ok = false
    result = true
  except CatchableError:
    result = false

proc publishStagedSnap*(staged: var StagedSnap; target = ""): bool =
  ## Publish a staged workspace under its final name: one rename of the
  ## complete staging tree into `.3code/snaps/<name>`, never replacing an
  ## existing entry. False when the name is already taken — by a
  ## directory, a file or a link — with the staging tree left intact and
  ## `staged.name` carrying the name it was prepared for, so the caller
  ## may retry under another free name. Raises ValueError when nothing is
  ## staged or the name is not canonical, OSError for a rename failure
  ## that is not a collision.
  if not staged.ok or staged.dir.len == 0:
    raise newException(ValueError, "no staged workspace to publish")
  let name = if target.len > 0: canonicalSnapName(target) else: staged.name
  let staging = absoluteRoot(staged.dir)
  let dst = staging.parentDir / name
  if staged.manifest.name != name:
    var m = staged.manifest
    m.name = name
    writeStagedManifest(staging, m)
    staged.manifest = m
  staged.name = name
  if not publishDirNoReplace(staging, dst): return false
  staged.dir = ""
  true

type
  SnapOpenResult* = object
    ## Result of create/open: whether the workspace is usable, whether
    ## this call published it, and the manifest that governs it.
    ok*: bool
    created*: bool      ## a fresh workspace was published
    outcome*: CaptureOutcome
    nameTaken*: bool    ## an explicit name appeared concurrently; nothing replaced
    name*: string
    path*: string
    manifest*: SnapManifest

const OpenPublishRetries = 64

proc openSnapWorkspace*(root: string; entry: SnapEntry; title = "";
                        cancelled: proc (): bool {.gcsafe.} = nil;
                        honourGitignore = true;
                        alternateIgnoreFile = ""): SnapOpenResult =
  ## Create or reopen a workspace.
  ##
  ## `sekReopen` (an explicit name that already exists): validate the
  ## whole workspace strictly — manifest and merge base — and return the
  ## manifest as it stands. Edits inside the snap and `created_at` are
  ## preserved: nothing is recaptured, restaged or rewritten.
  ##
  ## `sekCreate`: stage a complete copy and publish it with one rename
  ## that never replaces an existing entry. A competing creator that took
  ## the name first turns an auto name into the next free one; an
  ## explicit name that appeared concurrently is reported (`nameTaken`)
  ## with the staging tree dropped, never reopened behind the caller's
  ## back. On a capture failure nothing is published at all.
  ##
  ## Raises ValueError for an invalid workspace on reopen or a
  ## non-absolute root; callers resolve the name first
  ## (`newSnapEntry` / `namedSnapEntry`).
  let base = absoluteRoot(root)
  if entry.kind == sekReopen:
    let ws = absoluteRoot(entry.path)
    let expected = snapsDirFor(base) / canonicalSnapName(entry.name)
    if ws != expected:
      raise newException(ValueError,
        "snap entry does not name a workspace under this root: " & entry.path)
    result.ok = true
    result.created = false
    result.outcome = coComplete
    result.name = ws.lastPathPart
    result.path = ws
    result.manifest = validateSnapWorkspace(ws)
    return
  let snaps = ensureCacheRoot(base, crSnaps)
  var name = entry.name
  if name.len == 0:
    name = allocateSnapNameIn(snaps)
    if name.len == 0:
      raise newException(ValueError,
        "no free snapshot name is left in " & snaps)
  name = canonicalSnapName(name)
  var staged = stageSnapWorkspace(base, name, title, cancelled,
                                  honourGitignore, alternateIgnoreFile)
  if not staged.ok:
    result.outcome = staged.outcome
    return
  for _ in 0 ..< OpenPublishRetries:
    if publishStagedSnap(staged, name):
      result.ok = true
      result.created = true
      result.outcome = coComplete
      result.name = name
      result.path = snaps / name
      result.manifest = staged.manifest
      return
    # Someone published under this name first: never replaced.
    if entry.explicit:
      result.nameTaken = true
      result.outcome = coIncomplete
      result.name = name
      result.path = snaps / name
      discard discardStagedSnap(staged)
      return
    let next = allocateSnapNameIn(snaps)
    if next.len == 0:
      result.outcome = coIncomplete
      discard discardStagedSnap(staged)
      return
    name = next
  result.outcome = coIncomplete
  discard discardStagedSnap(staged)

type
  DirectSnapEntry* = object
    ## Result of the direct entry check (`cd .3code/snaps/<name> && 3code`):
    ## whether the directory sits in a snap workspace and, when it does,
    ## the validated reopen.
    found*: bool
    parent*: string
    ws*: SnapOpenResult

proc enterNamedSnap*(root, rawName: string; honourGitignore = true;
                     alternateIgnoreFile = "";
                     cancelled: proc (): bool {.gcsafe.} = nil): SnapOpenResult =
  ## The explicit CLI entry (`3code snap [name]`): resolve `rawName`
  ## under `root` (an empty name allocates the lowest free auto name)
  ## and create or reopen that workspace. A named entry reopens an
  ## existing workspace without touching it; only an explicit name may
  ## reopen, never a silent fallback.
  let base = absoluteRoot(root)
  let entry =
    if rawName.len > 0: namedSnapEntry(base, rawName)
    else: newSnapEntry(base)
  openSnapWorkspace(base, entry, "", cancelled, honourGitignore,
                    alternateIgnoreFile)

proc enterDirectSnap*(dir: string): DirectSnapEntry =
  ## The direct CLI entry (`cd .3code/snaps/<name> && 3code`): locate the
  ## innermost snap workspace containing `dir`, resolve its manifest root
  ## and validate it. Outside a snap path `found` is false and nothing
  ## is created or written; a workspace that exists but is incomplete or
  ## corrupt raises ValueError.
  let wsRef = discoverSnapWorkspace(dir)
  if not wsRef.found: return
  result.found = true
  result.parent = wsRef.parent
  let entry = namedSnapEntry(wsRef.parent, wsRef.name)
  if entry.kind != sekReopen:
    raise newException(ValueError,
      "snap workspace is missing: " & wsRef.root)
  result.ws = openSnapWorkspace(wsRef.parent, entry)


# ---------------------------------------------------------------------------
# Shared retirement path
# ---------------------------------------------------------------------------

type
  SnapRetireTarget* = object
    ## A validated workspace that may be discarded: its canonical root,
    ## the parent tree it belongs to and its own manifest.
    ws*: string
    parent*: string
    name*: string
    manifest*: SnapManifest

  SnapRemoveResult* = object
    ok*: bool
    retained*: string  ## cleanup path left behind when removal failed
    error*: string

  SnapRetireHooks* = object
    ## Session-layer callbacks the shared retirement path invokes in
    ## order — `:snap drop` and `:snap apply` provide the same hooks with their
    ## own lock/transition details:
    ##
    ## * `acquireParentLock` takes the parent directory lock (a busy
    ##   parent returns ok=false and the session stays safely in the
    ##   workspace, nothing changed);
    ## * `stopChildren` stops and reaps session-owned child processes;
    ## * `closeHandles` closes the workspace handles (the workspace's
    ##   directory lock and any session state bound to the tree);
    ## * `chdirOut` moves the live session to the parent (settings,
    ##   sandbox root, cwd and session paths refreshed).
    ##
    ## A nil callback is a no-op for a caller that manages that step
    ## itself.
    acquireParentLock*: proc (parent: string):
      tuple[ok: bool; error: string] {.closure.}
    releaseParentLock*: proc (parent: string) {.closure.}
    stopChildren*: proc ():
      tuple[ok: bool; stopped: int; remaining: int; error: string] {.closure.}
    closeHandles*: proc (ws: string):
      tuple[ok: bool; error: string] {.closure.}
    chdirOut*: proc (ws, parent: string):
      tuple[ok: bool; error: string] {.closure.}

  SnapRetireResult* = object
    ## Outcome of the shared retirement path.
    ok*: bool           ## fully retired: session left and directory removed
    name*: string
    snapPath*: string   ## workspace that was retired (or retained)
    parent*: string     ## parent tree returned to
    movedOut*: bool     ## the session is back in the parent
    removed*: bool      ## the validated workspace directory is gone
    stayedInSnap*: bool ## nothing moved: the session is still in the snap
    retained*: string   ## cleanup path left behind when removal failed
    stoppedChildren*: int
    error*: string

var snapRemoveFaultHook*: proc (path: string) {.gcsafe, raises: [CatchableError].}
  ## Test seam for a deletion failure: called immediately before the
  ## workspace directory is removed, so a fixture can inject a failure
  ## the platform cannot be asked for portably.

proc retireTargetFor*(dir: string): SnapRetireTarget =
  ## Verify that `dir` sits in a workspace this session may retire: the
  ## directory is `<parent>/.3code/snaps/<name>` with a canonical name,
  ## no symlinked component on the way to it, a strict manifest whose
  ## own name and parent identity match that path, and a whole merge
  ## base. Raises ValueError otherwise — an unowned or mismatched tree
  ## is never removed.
  let wref = discoverSnapWorkspace(dir)
  if not wref.found:
    raise newException(ValueError,
      "not inside a snapshot workspace: " & dir)
  let ws = absoluteRoot(wref.root)
  let parent = absoluteRoot(wref.parent)
  let name =
    try: canonicalSnapName(wref.name)
    except ValueError as e:
      raise newException(ValueError,
        "snap workspace directory name is invalid: " & e.msg)
  if name != wref.name:
    raise newException(ValueError,
      "snap workspace directory name is not canonical: " & wref.name)
  if not dirExists(ioPath(parent)):
    raise newException(ValueError,
      "snap parent directory is missing: " & parent)
  let rel = dirsettings.StoreDirName & "/" & SnapsDirName & "/" & name
  let real =
    try: deleteTarget(parent, rel)
    except ValueError as e:
      raise newException(ValueError,
        "snap workspace is not a safe delete target: " & e.msg)
  if real != ws:
    raise newException(ValueError,
      "snap workspace path does not match its canonical location: " & ws)
  let m = validateSnapWorkspace(ws)
  if m.name != name:
    raise newException(ValueError,
      "snap manifest names '" & m.name & "', workspace directory is '" &
      name & "'")
  if m.parent != parent:
    raise newException(ValueError,
      "snap parent identity mismatch: manifest names " & m.parent &
      ", workspace path is under " & parent)
  SnapRetireTarget(ws: ws, parent: parent, name: name, manifest: m)

proc removeSnapWorkspace*(target: SnapRetireTarget): SnapRemoveResult =
  ## Remove only the validated workspace directory. The target is
  ## re-validated immediately before deletion (so a link swapped in or a
  ## replaced manifest can never be removed), and any failure reports the
  ## retained cleanup path with the reason. Never touches a sibling
  ## workspace, the parent's files or the cache root markers.
  let ws = target.ws
  try:
    if not pathPresent(ws):
      return SnapRemoveResult(ok: true)
    let fresh =
      try: retireTargetFor(ws)
      except ValueError as e:
        return SnapRemoveResult(ok: false, retained: ws, error: e.msg)
    if fresh.ws != target.ws or fresh.parent != target.parent or
       fresh.name != target.name:
      return SnapRemoveResult(ok: false, retained: ws,
        error: "snap workspace identity changed before removal")
    let rel = dirsettings.StoreDirName & "/" & SnapsDirName & "/" & fresh.name
    let del =
      try: deleteTarget(fresh.parent, rel)
      except ValueError as e:
        return SnapRemoveResult(ok: false, retained: ws, error: e.msg)
    if del != fresh.ws:
      return SnapRemoveResult(ok: false, retained: ws,
        error: "snap workspace path changed before removal")
    if snapRemoveFaultHook != nil:
      snapRemoveFaultHook(del)
    removeDir(extPath(del))
    if pathPresent(del):
      return SnapRemoveResult(ok: false, retained: ws,
        error: "snap workspace directory is still present after removal")
    SnapRemoveResult(ok: true)
  except CatchableError as e:
    SnapRemoveResult(ok: false, retained: ws, error: e.msg)

proc retireSnapWorkspace*(dir: string; hooks: SnapRetireHooks):
    SnapRetireResult =
  ## The shared retirement path for `:snap drop` and `:snap apply`.
  ##
  ## Order: verify workspace ownership and parent identity
  ## (`retireTargetFor`), acquire the parent directory lock (a busy
  ## parent returns with the session safely in the snap and nothing
  ## changed), stop and reap session-owned children, close workspace
  ## handles, chdir out to the parent, then remove only the validated
  ## workspace directory. A failure before leaving releases the parent
  ## lock again and keeps the session in the snap; a deletion failure
  ## after leaving reports the retained cleanup path in `retained`.
  result = SnapRetireResult()
  var target: SnapRetireTarget
  try:
    target = retireTargetFor(dir)
  except ValueError as e:
    result.error = e.msg
    return
  result.name = target.name
  result.snapPath = target.ws
  result.parent = target.parent

  var parentHeld = false
  template abortStay(msg: string) =
    if parentHeld and hooks.releaseParentLock != nil:
      hooks.releaseParentLock(target.parent)
    result.stayedInSnap = true
    result.error = msg
    return

  if hooks.acquireParentLock != nil:
    let got = hooks.acquireParentLock(target.parent)
    if not got.ok:
      result.stayedInSnap = true
      result.error =
        if got.error.len > 0: got.error
        else: "parent directory is busy: " & target.parent
      return
    parentHeld = true

  if hooks.stopChildren != nil:
    let ch = hooks.stopChildren()
    result.stoppedChildren = ch.stopped
    if not ch.ok or ch.remaining > 0:
      abortStay(
        if ch.error.len > 0: ch.error
        else: "session-owned children are still running")

  if hooks.closeHandles != nil:
    let closed = hooks.closeHandles(target.ws)
    if not closed.ok:
      abortStay(
        if closed.error.len > 0: closed.error
        else: "could not close workspace handles")

  if hooks.chdirOut != nil:
    let moved = hooks.chdirOut(target.ws, target.parent)
    if not moved.ok:
      abortStay(
        if moved.error.len > 0: moved.error
        else: "could not move out of " & target.ws)

  result.movedOut = true
  let rem = removeSnapWorkspace(target)
  result.removed = rem.ok
  result.ok = rem.ok
  if not rem.ok:
    result.retained = if rem.retained.len > 0: rem.retained else: target.ws
    result.error = rem.error

# ---------------------------------------------------------------------------
# Burst-mode shared wave base & worker workspaces (`.3code/burst/`)
# ---------------------------------------------------------------------------

type
  BurstWaveBase* = object
    ## A single read-only wave baseline captured once under
    ## `<parent>/.3code/burst/<runId>/base/` and shared by all parallel worker
    ## workspaces launched in that wave.
    ok*: bool
    outcome*: CaptureOutcome
    parent*: string
    runDir*: string
    baseDir*: string
    policyText*: string
    error*: string

proc copyBaseFilesInto(baseDir, dstDir: string): bool =
  let baseExt = extPath(baseDir)
  let dstExt = extPath(dstDir)
  if not dirExists(baseExt): return false
  createDir(dstExt)
  for rawP in walkDirRec(baseExt, yieldFilter = {pcFile}, checkDir = false,
                         skipSpecial = true):
    let p = plainPath(rawP)
    let rel = relativePath(p, plainPath(baseExt))
    let dstRel =
      try: safeRelativeTarget(rel)
      except CatchableError: return false
    if not copyBeforeBytes(p, dstExt / dstRel): return false
  true

proc createBurstWaveBase*(root, runId: string;
                          cancelled: proc (): bool {.gcsafe.} = nil;
                          honourGitignore = true;
                          alternateIgnoreFile = ""): BurstWaveBase =
  ## Capture `root` once into `<root>/.3code/burst/<runId>/base/` using the
  ## strict complete-copy snapshot policy. All parallel workers in the wave
  ## materialize their working trees from this immutable base and three-way
  ## merge against it.
  result.outcome = coIncomplete
  let base = absoluteRoot(root)
  let burstRoot = ensureCacheRoot(base, crBurst)
  let cleanId = canonicalSnapName(runId)
  let runDir = burstRoot / cleanId
  let baseHolder = runDir / ".base-holder"
  var keep = false
  defer:
    if not keep:
      try:
        if dirExists(ioPath(runDir)): removeDir(ioPath(runDir))
      except CatchableError: discard
  try:
    createDir(ioPath(baseHolder))
  except CatchableError as e:
    result.error = "could not create burst run dir: " & e.msg
    return
  let cap = captureComplete(base, baseHolder, cancelled, honourGitignore,
                            alternateIgnoreFile)
  if not cap.ok:
    result.outcome = cap.outcome
    result.error =
      case cap.outcome
      of coCancelled: "burst snapshot cancelled"
      of coTooManyFiles: "tree has too many files to snapshot for burst mode"
      else: "could not capture burst baseline"
    return
  let capturedDir = baseCaptureDirFor(baseHolder)
  let finalBase = runDir / "base"
  try:
    moveDir(ioPath(capturedDir), ioPath(finalBase))
    removeDir(ioPath(baseHolder))
  except CatchableError as e:
    result.error = "could not finalize burst baseline: " & e.msg
    return
  keep = true
  result.ok = true
  result.outcome = coComplete
  result.parent = base
  result.runDir = runDir
  result.baseDir = finalBase
  result.policyText = cap.policy

proc createBurstWorkerWorkspace*(wave: BurstWaveBase;
                                 workerName: string):
    tuple[ok: bool, path: string, error: string] =
  ## Materialize one isolated worker working tree under
  ## `<wave.runDir>/<workerName>/` from the shared immutable `wave.baseDir`.
  if not wave.ok or wave.baseDir.len == 0:
    return (false, "", "burst wave base is not initialized")
  let clean = canonicalSnapName(workerName)
  let wsDir = wave.runDir / clean
  try:
    if dirExists(ioPath(wsDir)): removeDir(ioPath(wsDir))
    createDir(ioPath(wsDir))
  except CatchableError as e:
    return (false, "", "could not create worker workspace: " & e.msg)
  if not copyBaseFilesInto(wave.baseDir, wsDir):
    try: removeDir(ioPath(wsDir))
    except CatchableError: discard
    return (false, "", "could not copy wave baseline into " & wsDir)
  (true, wsDir, "")

proc removeBurstWorkerWorkspace*(wsDir: string): bool =
  ## Remove a retired burst worker workspace safely.
  if wsDir.len == 0 or not dirExists(ioPath(wsDir)):
    return true
  try:
    removeDir(ioPath(wsDir))
    true
  except CatchableError:
    false

proc cleanupBurstRunDir*(wave: BurstWaveBase) =
  ## Remove the shared wave base once all workers finish, and remove `runDir`
  ## itself if no retained failed-merge workspaces remain inside it.
  if wave.baseDir.len > 0 and dirExists(ioPath(wave.baseDir)):
    try: removeDir(ioPath(wave.baseDir))
    except CatchableError: discard
  if wave.runDir.len > 0 and dirExists(ioPath(wave.runDir)):
    var empty = true
    for _ in walkDir(ioPath(wave.runDir), checkDir = false):
      empty = false
      break
    if empty:
      try: removeDir(ioPath(wave.runDir))
      except CatchableError: discard
