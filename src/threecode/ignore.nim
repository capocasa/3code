## The goal-mode ignore cascade: gitignore syntax, three sources, one
## in-harness evaluator.
##
## Nothing here runs git or reads inside `.git/`: `.gitignore` files are
## plain pattern lists read as data, parsed by this module alone (the
## single evaluator rule — no external ignore evaluator of any kind).
## The cascade concatenates three sources, last match wins, `!`
## negation in a later source re-includes what an earlier one
## excluded:
##
## 1. global defaults — `~/p/nimignore` when that file exists, else the
##    embedded copy (same content: VCS internals, dependency trees,
##    build caches, and `.3code/` itself, so the snapshot store sits
##    outside the walk);
## 2. `.gitignore` — per directory, git's own order, deepest wins;
## 3. `.3code/ignore` — the override point, always evaluated last.
##
## Pruning rule: a directory is pruned from the walk only when its own
## evaluation ends ignored AND no anchored negation from any source
## could match beneath it — plain ignores never prune, so
## `build/` + `!build/output.txt` in the cascade keeps `output.txt`
## reachable (git cannot do this; it never descends into `build/`).
## Bare-name negations (`!keep.log`) do not block pruning: they name no
## subtree, so honoring them would un-prune every ignored directory in
## the tree, `.git/` included. Nor does an anchored negation that sits
## *before* the ignoring line in the cascade (last match wins: it can
## never beat the later line below that directory) — `!tests/**` then
## `tests/out/` prunes `tests/out/` like git does. Under an already-pruned directory they
## behave exactly as git does — silently unreachable.
##
## Subset honored: comments, blank lines, name/glob patterns
## (`*`, `?`, `[...]`, `**`), trailing-`/` dirs, leading-`/` and
## interior-slash anchors, `!` negation, `\` escapes. Matching is
## case-sensitive except on Windows.
##
## The snapshot selection policy (`SnapshotPolicy`) is the one place a
## snapshot decides what it selects. It combines, in precedence order
## (last match wins, each tier beating every earlier one):
##
##   1. base globals — `globalRules()` (the ripgrep-style defaults);
##   2. nested rules — per-directory `.ignore` files, deepest wins;
##   3. `.gitignore` — per-directory, deepest wins, off with
##      `honorGitignore = false`;
##   4. the alternate ignore file (`--ignore-file`), root scoped;
##   5. `.3code/snap` overrides — the legacy `.3code/ignore` then the
##      conf file's ordered include/exclude entries (e.g. `!.env`).
##
## `.3code/` is excluded at every depth by the evaluator itself, never
## by a pattern: no reinclusion in any tier can put it back in the walk,
## and no negation aimed at it blocks pruning. The resolved policy is
## serializable (`policyText`/`parsePolicyText`) so it can be persisted
## with the manifest and replayed by capture and diff/apply alike.

import std/[options, os, strutils]

type
  IgnorePattern* = object
    ## One gitignore-syntax line, parsed.
    negated*: bool     ## leading `!`
    dirOnly*: bool     ## trailing `/`
    anchored*: bool    ## leading `/` or an interior `/`: matches only
                       ## from the source file's directory
    segs*: seq[string]  ## pattern split on `/`; `**` is its own segment
    plain*: seq[bool]  ## per segment: no wildcard chars (fast compare)

  IgnoreRule* = object
    ## A pattern plus the scope it was read in: the directory (relative
    ## to the walk root, `@[]` is the root) whose `.gitignore` carried
    ## it. Global and `.3code/ignore` rules scope to the root.
    scopeSegs*: seq[string]
    pat*: IgnorePattern

  IgnoreCascade* = object
    ## The per-walk rule store: the base (global defaults) and final
    ## (overrides) tiers. The middle tiers — the per-directory nested
    ## `.ignore` chain and `.gitignore` chain — are built by the walker
    ## and passed to `ignored` as the chain between the two.
    base*: seq[IgnoreRule]
    final*: seq[IgnoreRule]

  WalkRules* = object
    ## The per-directory chains one walk accumulates: the nested
    ## `.ignore` tier and the `.gitignore` tier, each in walk order
    ## (root first, deepest last — deepest wins inside a tier).
    nested*: seq[IgnoreRule]
    git*: seq[IgnoreRule]

  DirRuleSet* = object
    ## One directory's own rules as a capture read them, keyed by the
    ## directory's path relative to the policy root ("" is the root).
    rel*: string
    own*: WalkRules

  SnapshotPolicy* = object
    ## One resolved selection policy for a tree (see the module
    ## header for the tier order): base globals < nested rules <
    ## `.gitignore` < alternate file < `.3code/snap`.
    root*: string
    honorGitignore*: bool
      ## false (`--no-gitignore`): `.gitignore` files are not read;
      ## nested `.ignore` files still are.
    alternateIgnoreFile*: string
      ## The alternate ignore file the rules were resolved from, ""
      ## when none; kept so a round trip names the same sources.
    cascade*: IgnoreCascade
      ## `base` is the global-defaults tier; `final` holds the alternate
      ## file, the legacy `.3code/ignore` and the `.3code/snap`
      ## overrides, in that order.
    chains*: seq[DirRuleSet]
      ## The per-directory rules a capture recorded. A policy carrying
      ## chains replays those instead of the tree's current `.ignore` /
      ## `.gitignore` files, so capture and every later diff/apply walk
      ## select the same paths even if an ignore file is edited in
      ## between. Empty on a freshly resolved policy.

const
  IgnoreStoreDirName* = ".3code"
    ## The project store directory, excluded at every depth.
  SnapConfName* = "snap"
    ## `.3code/snap`: the committable conf with the ignore overrides.
  NestedIgnoreName* = ".ignore"
    ## Per-directory nested ignore rules (the tier below `.gitignore`).
  GitIgnoreName* = ".gitignore"
  LegacyIgnoreName* = "ignore"
    ## `.3code/ignore`: the pre-conf override file.

var globalIgnoreFile* = getHomeDir() / "p" / "nimignore"
  ## The global defaults source. When absent (or unreadable — a
  ## directory of the same name counts), the embedded defaults below
  ## apply. A var so tests can point it somewhere hermetic.

const EmbeddedGlobalIgnore* = """.git/
.hg/
node_modules/
__pycache__/
target/
nimcache/
.nimcache/
.3code/
"""
  ## The shipped defaults: the old `ManifestSkipDirs` list as patterns.

# ---------------------------------------------------------------------------
# Pattern matching
# ---------------------------------------------------------------------------

proc matchAtom(p: string; pi: var int; c: char): bool =
  ## Match the atom at `p[pi]` against `c`, advancing `pi` past it.
  ## `\` takes the next char literally, `?` matches any char, `[...]` a
  ## character class (with `!`/`^` negation and `a-z` ranges); anything
  ## else matches itself. A class without a closing `]` is treated as a
  ## literal `[`.
  if p[pi] == '\\' and pi + 1 < p.len:
    result = p[pi + 1] == c
    inc pi, 2
  elif p[pi] == '?':
    result = true
    inc pi
  elif p[pi] == '[':
    var j = pi + 1
    var neg = false
    if j < p.len and p[j] in {'!', '^'}:
      neg = true
      inc j
    var matched = false
    var first = true
    while j < p.len and (p[j] != ']' or first):
      first = false
      if p[j] == '\\' and j + 1 < p.len:
        if p[j + 1] == c: matched = true
        inc j
      elif j + 2 < p.len and p[j + 1] == '-' and p[j + 2] != ']':
        if p[j] <= c and c <= p[j + 2]: matched = true
        inc j, 3
      else:
        if p[j] == c: matched = true
        inc j
    if j >= p.len:
      result = p[pi] == c
      inc pi
      return
    result = matched != neg
    pi = j + 1
  else:
    result = p[pi] == c
    inc pi

proc segMatchRaw(p, s: string; plainP: bool): bool =
  ## Glob match within one path segment: `*` (any run, via
  ## backtracking), `?`, classes, escapes. A wildcard-free pattern (the
  ## common case) is a plain compare.
  if plainP: return p == s
  var pi = 0
  var si = 0
  var starPi = -1
  var starSi = 0
  while si < s.len:
    if pi < p.len and p[pi] == '*':
      starPi = pi
      inc pi
      starSi = si
      continue
    if pi < p.len:
      var pp = pi
      if matchAtom(p, pp, s[si]):
        pi = pp
        inc si
        continue
      if starPi >= 0:
        pi = starPi + 1
        inc starSi
        si = starSi
        continue
      return false
    elif starPi >= 0:
      pi = starPi + 1
      inc starSi
      si = starSi
    else:
      return false
  while pi < p.len and p[pi] == '*': inc pi
  pi == p.len

proc segMatchPlain(p, s: string; plainP: bool): bool =
  when defined(windows):
    segMatchRaw(p.toLowerAscii, s.toLowerAscii, plainP)
  else:
    segMatchRaw(p, s, plainP)

proc segMatch*(p, s: string): bool =
  segMatchPlain(p, s, p.find({'*', '?', '[', '\\'}) < 0)

proc matchAt(ps: seq[string]; plain: seq[bool]; ts: seq[string];
             pi, ti, tiEnd: int): bool =
  ## Full match of pattern segments `ps[pi..]` against path segments
  ## `ts[ti ..< tiEnd]`; a `**` segment matches zero or more path
  ## segments (one or more when trailing).
  if pi == ps.len: return ti == tiEnd
  if ps[pi] == "**":
    # A trailing `**` matches everything INSIDE (one or more segments);
    # elsewhere `**` may also absorb nothing (`a/**/b` matches `a/b`).
    let least = if pi == ps.len - 1: 1 else: 0
    var skip = least
    while ti + skip <= tiEnd:
      if matchAt(ps, plain, ts, pi + 1, ti + skip, tiEnd): return true
      inc skip
    return false
  if ti >= tiEnd: return false
  if not segMatchPlain(ps[pi], ts[ti], plain[pi]): return false
  matchAt(ps, plain, ts, pi + 1, ti + 1, tiEnd)

func scopePrefixLen(r: IgnoreRule; segs: seq[string]): int =
  ## The rule's scope length when it is a prefix of `segs`, else -1.
  ## Index walk, no slicing: this runs per rule per walked path.
  if r.scopeSegs.len > segs.len: return -1
  for i in 0 ..< r.scopeSegs.len:
    if r.scopeSegs[i] != segs[i]: return -1
  r.scopeSegs.len

proc patMatch(pat: IgnorePattern; segs: seq[string]; lo, hiEx: int): bool =
  ## Does `pat` match `segs[lo ..< hiEx]`?
  if pat.anchored:
    matchAt(pat.segs, pat.plain, segs, 0, lo, hiEx)
  else:
    hiEx > lo and segMatchPlain(pat.segs[0], segs[hiEx - 1], pat.plain[0])

proc ruleMatchesPath(r: IgnoreRule; segs: seq[string]; isDir: bool): bool =
  ## Does the rule decide the path `segs`? It matches the path itself
  ## (a dir-only pattern requires a directory) or any ancestor
  ## directory (git's exclusion propagation: contents of an ignored
  ## directory are ignored — which here also propagates negations).
  let sLen = scopePrefixLen(r, segs)
  if sLen < 0: return false
  if segs.len == sLen: return false
  if not r.pat.anchored:
    # Single-segment pattern: it matches the subject's own basename
    # and any ancestor — one scan over the segments instead of a
    # patMatch per ancestor. This is the hot path (the defaults and
    # most gitignore lines are plain names).
    let s0 = r.pat.segs[0]
    let s0Plain = r.pat.plain[0]
    let last =
      if r.pat.dirOnly and not isDir: segs.len - 1  # ancestors only
      else: segs.len
    for i in sLen ..< last:
      if segMatchPlain(s0, segs[i], s0Plain): return true
    return false
  if (not r.pat.dirOnly or isDir) and
      patMatch(r.pat, segs, sLen, segs.len): return true
  for i in sLen + 1 ..< segs.len:
    if patMatch(r.pat, segs, sLen, i): return true
  false

# ---------------------------------------------------------------------------
# Parsing
# ---------------------------------------------------------------------------

proc parseIgnoreLine(l: string): Option[IgnorePattern] =
  var s = l
  # Trailing spaces are stripped unless escaped (gitignore rule).
  var e = s.len
  while e > 0 and s[e - 1] in {' ', '\t'}:
    if e >= 2 and s[e - 2] == '\\': break
    dec e
  s = s[0 ..< e]
  s = s.strip(leading = true)
  if s.len == 0 or s[0] == '#': return
  var pat = IgnorePattern()
  if s[0] == '!':
    pat.negated = true
    s = s[1 ..^ 1]
  elif s.len >= 2 and s[0] == '\\' and s[1] == '!':
    s = s[1 ..^ 1]  # escaped literal !
  if s.len == 0: return
  while s.len > 0 and s[^1] == '/':
    pat.dirOnly = true
    s = s[0 ..< s.len - 1]
  if s.len == 0: return
  if s[0] == '/':
    pat.anchored = true
    s = s[1 ..^ 1]
  if s.len == 0: return
  if '/' in s: pat.anchored = true
  for seg in s.split('/'):
    if seg.len > 0:
      pat.segs.add seg
      pat.plain.add seg.find({'*', '?', '[', '\\'}) < 0
  if pat.segs.len == 0: return
  some pat

proc ioPath(path: string): string =
  ## Extended-length spelling for a long absolute Windows path (rule files
  ## at a deeply nested snapshot root); POSIX/relative paths unchanged.
  when defined(windows):
    var p = path.replace('/', '\\')
    if p.len == 0: return p
    if p.startsWith("\\\\?\\"): return p
    if p.startsWith("\\\\"):
      return "\\\\?\\UNC\\" & p[2 .. ^1]
    if p.len >= 3 and p[1] == ':' and p[2] == '\\':
      return "\\\\?\\" & p
    return p
  else:
    path

proc parseIgnore*(text, scope: string): seq[IgnoreRule] =
  ## Parse gitignore-syntax text into rules scoped to `scope` (a
  ## directory relative to the walk root; "" is the root).
  let scopeSegs = if scope.len == 0: @[] else: scope.split('/')
  for l in text.splitLines:
    let p = parseIgnoreLine(l)
    if p.isSome:
      result.add IgnoreRule(scopeSegs: scopeSegs, pat: p.get)

proc globalRules*(): seq[IgnoreRule] =
  ## The base tier: `~/p/nimignore` when present (it replaces the
  ## defaults wholesale), else the embedded copy.
  let text =
    try:
      let gp = ioPath(globalIgnoreFile)
      if fileExists(gp): readFile(gp) else: ""
    except CatchableError:
      ""
  if text.strip.len > 0: parseIgnore(text, "")
  else: parseIgnore(EmbeddedGlobalIgnore, "")

proc readTextFilePlain(path: string): string =
  ## A rule source read as data: absent or unreadable is simply empty.
  try:
    let ip = ioPath(path)
    if fileExists(ip): readFile(ip) else: ""
  except CatchableError:
    ""

proc parseSnapConf*(text: string): seq[IgnoreRule] =
  ## The `.3code/snap` overrides, in file order. The file is a conf
  ## (`[ignore]` section, `exclude = PAT` / `include = PAT` keys) whose
  ## `[ignore]` section also accepts bare gitignore-syntax lines, so a
  ## plain pattern list works unchanged and `!.env` is a literal line.
  ## `include` is the negation of its pattern; a value starting with
  ## `!` is kept as written. Lines before any section header count as
  ## `[ignore]`; other sections and unknown keys are not ours to read.
  var section = ""
  for raw in text.splitLines:
    let line = raw.strip
    if line.len == 0 or line[0] in {'#', ';'}: continue
    if line[0] == '[' and line[^1] == ']':
      section = line[1 ..< line.len - 1].strip.toLowerAscii
      continue
    if section.len > 0 and section != "ignore": continue
    var patLine = line
    let eq = line.find('=')
    if eq >= 0:
      let key = line[0 ..< eq].strip.toLowerAscii
      let val = line[eq + 1 .. ^1].strip
      case key
      of "exclude", "ignore":
        patLine = val
      of "include":
        patLine = if val.len > 0 and val[0] == '!': val else: "!" & val
      else:
        # A conf key for another part of the file (`key = value` with a
        # plain identifier key): not a pattern. An `=` inside a pattern
        # (`a=b.txt`, no spaces around it) stays a pattern.
        var ident = key.len > 0 and key[0] in {'a'..'z', '_'}
        for ch in key:
          if ch notin {'a'..'z', '0'..'9', '_', '-'}: ident = false
        let spaced = (eq > 0 and line[eq - 1] in {' ', '\t'}) or
                     (eq + 1 < line.len and line[eq + 1] in {' ', '\t'})
        if ident and spaced: continue
    let p = parseIgnoreLine(patLine)
    if p.isSome:
      result.add IgnoreRule(scopeSegs: @[], pat: p.get)

proc loadPolicy*(root: string; honorGitignore = true;
                 alternateIgnoreFile = ""): SnapshotPolicy =
  ## Resolve the snapshot selection policy for `root`: global defaults,
  ## the alternate ignore file when given, the legacy `.3code/ignore`
  ## and the `.3code/snap` overrides. The nested `.ignore` and
  ## `.gitignore` tiers are per-directory tree data and are read by
  ## `dirRules` during the walk.
  result.root = root
  result.honorGitignore = honorGitignore
  result.alternateIgnoreFile = alternateIgnoreFile
  result.cascade.base = globalRules()
  var final: seq[IgnoreRule]
  if alternateIgnoreFile.len > 0:
    let alt = readTextFilePlain(alternateIgnoreFile)
    if alt.len > 0: final.add parseIgnore(alt, "")
  let legacy = readTextFilePlain(root / IgnoreStoreDirName / LegacyIgnoreName)
  if legacy.len > 0: final.add parseIgnore(legacy, "")
  let conf = readTextFilePlain(root / IgnoreStoreDirName / SnapConfName)
  if conf.len > 0: final.add parseSnapConf(conf)
  result.cascade.final = final

proc newCascade*(root: string): IgnoreCascade =
  ## The cascade of the resolved selection policy for `root` (without
  ## the alternate file): base globals plus the final overrides tier.
  ## The nested `.ignore` and `.gitignore` tiers are accumulated by the
  ## walker between them.
  loadPolicy(root).cascade

# ---------------------------------------------------------------------------
# Evaluation
# ---------------------------------------------------------------------------

proc storePath(segs: openArray[string]): bool =
  ## `.3code/` is excluded at every depth by the evaluator itself,
  ## never by a pattern: a path with a `.3code` segment anywhere is the
  ## snapshot store's, and no rule — reinclusion included — selects it.
  for s in segs:
    if s == IgnoreStoreDirName: return true
  false

proc evalTiers(c: IgnoreCascade; nested, git: openArray[IgnoreRule];
               segs: seq[string]; isDir: bool; at: var int): bool =
  ## The single evaluator: base tier, then the nested chain, then the
  ## `.gitignore` chain, then the final tier — last match wins. `at`
  ## carries the winning rule's cascade position (-1 when nothing
  ## matches or the last match is a negation), which feeds
  ## `couldReinclude(after =)`.
  at = -1
  if storePath(segs):
    at = 0
    return true
  var i = 0
  template scan(rules: untyped) =
    for r in rules:
      if ruleMatchesPath(r, segs, isDir):
        if r.pat.negated:
          at = -1
          result = false
        else:
          at = i
          result = true
      inc i
  scan(c.base)
  scan(nested)
  scan(git)
  scan(c.final)

proc ignoredAtSegs*(c: IgnoreCascade; chain: openArray[IgnoreRule];
                   segs: seq[string]; isDir: bool): int =
  ## `ignoredSegs` plus the cascade position of the winning rule: the
  ## index of the last matching rule in the concatenated cascade — base
  ## tier, then the chain in walk order (root first, deepest last), then
  ## the final tier — when that rule ignores; -1 when nothing matches or
  ## the last match is a negation. This is git's last-match-wins. The
  ## position feeds `couldReincludeSegs(after =)`.
  var at: int
  discard evalTiers(c, chain, [], segs, isDir, at)
  at

proc ignoredSegs*(c: IgnoreCascade; chain: openArray[IgnoreRule];
                  segs: seq[string]; isDir: bool): bool =
  ## Last-match-wins over the concatenated cascade. No match at all
  ## means not ignored; a `.3code` path is always ignored.
  var at: int
  evalTiers(c, chain, [], segs, isDir, at)

proc ignored*(c: IgnoreCascade; chain: openArray[IgnoreRule];
              rel: string; isDir: bool): bool =
  ignoredSegs(c, chain, rel.split('/'), isDir)

proc feasibleUnder(ps: seq[string]; plain: seq[bool];
                   segs: seq[string]; pi, qi, qiEnd: int): bool =
  ## Could the anchored pattern `ps` match some path strictly beneath
  ## the directory `segs[qi ..< qiEnd]`? Walks it positionally: every
  ## segment must be matchable, and the pattern must have at least one
  ## segment left to spend below it (`**` absorbs freely).
  if qi == qiEnd: return pi < ps.len
  if pi == ps.len: return false
  if ps[pi] == "**":
    return feasibleUnder(ps, plain, segs, pi + 1, qi, qiEnd) or
        feasibleUnder(ps, plain, segs, pi, qi + 1, qiEnd)
  if not segMatchPlain(ps[pi], segs[qi], plain[pi]): return false
  feasibleUnder(ps, plain, segs, pi + 1, qi + 1, qiEnd)

proc couldReincludeOne(r: IgnoreRule; dirSegs: seq[string]): bool =
  ## Does this single rule reopen a path beneath `dirSegs`? Only anchored
  ## negations can, and nothing aimed at the `.3code` store qualifies —
  ## that store is never reopened.
  if not r.pat.negated or not r.pat.anchored: return false
  if storePath(r.pat.segs) or storePath(r.scopeSegs): return false
  let sLen = scopePrefixLen(r, dirSegs)
  if sLen < 0: return false
  feasibleUnder(r.pat.segs, r.pat.plain, dirSegs, 0, sLen, dirSegs.len)

proc couldReincludeFlat(c: IgnoreCascade; chain, childOwn: openArray[IgnoreRule];
                        dirSegs: seq[string]; after = -1): bool =
  ## The single-chain rule: base tier, chain, the directory's own rules,
  ## final tier — one flat position space, `after` in it.
  if storePath(dirSegs): return false
  var i = 0
  template scan(rules: untyped) =
    for r in rules:
      let pos = i
      inc i
      if pos <= after: continue
      if couldReincludeOne(r, dirSegs): return true
  scan(c.base)
  scan(chain)
  scan(childOwn)
  scan(c.final)
  false

proc couldReincludeTiers(c: IgnoreCascade;
                        nested, git, childNested, childGit: openArray[IgnoreRule];
                        dirSegs: seq[string]; after = -1): bool =
  ## The tiered rule (the policy walk's): base, nested (ancestors then
  ## the directory's own), gitignore (ancestors then own), final. `after`
  ## must be a position from `ignoredAt` on the SAME ancestor chain
  ## (`nested`, `git`): a negation only wins beneath the ignoring line
  ## when it comes after it in this fuller order. A negation written
  ## before the ignoring line can never rescue anything below, so the
  ## directory prunes. (-1 disables the check.)
  if storePath(dirSegs): return false
  let bLen = c.base.len
  let nLen = nested.len
  let gLen = git.len
  let nAll = nLen + childNested.len
  let gAll = gLen + childGit.len
  # Map `after` (evaluated over base, ancestor nested, ancestor git,
  # final) into the fuller order with the directory's own rules in place.
  var afterFull = after
  if after >= 0:
    if after < bLen:
      afterFull = after
    elif after < bLen + nLen:
      afterFull = bLen + (after - bLen)
    elif after < bLen + nLen + gLen:
      afterFull = bLen + nAll + (after - bLen - nLen)
    else:
      afterFull = bLen + nAll + gAll + (after - bLen - nLen - gLen)
  var pos = 0
  template scan(rules: untyped) =
    for r in rules:
      let p0 = pos
      inc pos
      if p0 <= afterFull: continue
      if couldReincludeOne(r, dirSegs): return true
  scan(c.base)
  scan(nested)
  scan(childNested)
  scan(git)
  scan(childGit)
  scan(c.final)
  false

proc couldReincludeSegs*(c: IgnoreCascade; chain, childOwn: openArray[IgnoreRule];
                        dirSegs: seq[string]; after = -1): bool =
  couldReincludeFlat(c, chain, childOwn, dirSegs, after)

proc couldReinclude*(c: IgnoreCascade; chain, childOwn: openArray[IgnoreRule];
                     relDir: string; after = -1): bool =
  couldReincludeSegs(c, chain, childOwn, relDir.split('/'), after)

# ---------------------------------------------------------------------------
# The snapshot selection policy: walking and evaluation
# ---------------------------------------------------------------------------

proc readDirRules(p: SnapshotPolicy; dir, rel: string): WalkRules =
  ## The rules the tree's own files carry right now: the directory's
  ## `.ignore` (nested tier, always read) and — unless `honorGitignore`
  ## is off — its `.gitignore` (git tier).
  let nestedText = readTextFilePlain(dir / NestedIgnoreName)
  if nestedText.len > 0:
    result.nested = parseIgnore(nestedText, rel)
  if p.honorGitignore:
    let gitText = readTextFilePlain(dir / GitIgnoreName)
    if gitText.len > 0:
      result.git = parseIgnore(gitText, rel)

proc dirRules*(p: SnapshotPolicy; dir, rel: string): WalkRules =
  ## The ignore rules a directory carries: the chain the policy recorded
  ## for this scope when it has one (a replay), else the tree's current
  ## `.ignore` / `.gitignore` files. `dir` is the directory on disk,
  ## `rel` its path relative to the policy root ("" for the root).
  for e in p.chains:
    if e.rel == rel: return e.own
  readDirRules(p, dir, rel)

proc recordDirRules*(p: var SnapshotPolicy; dir, rel: string): WalkRules =
  ## `dirRules` for a capture: the directory's rules are pinned into the
  ## policy's chains the first time the scope is seen (a later replay
  ## keeps the capture-time rules).
  for e in p.chains:
    if e.rel == rel: return e.own
  result = readDirRules(p, dir, rel)
  p.chains.add DirRuleSet(rel: rel, own: result)

proc mergeRules*(a, b: WalkRules): WalkRules =
  ## The chain of a subdirectory: the directory's own rules follow its
  ## ancestors' inside their own tier (deepest wins).
  result.nested = a.nested & b.nested
  result.git = a.git & b.git

proc ignoredAt*(p: SnapshotPolicy; chain: WalkRules; segs: seq[string];
                isDir: bool): int =
  ## `ignored` plus the cascade position of the winning rule (-1 when
  ## nothing matches or the last match is a negation), for
  ## `couldReinclude(after =)`.
  var at: int
  discard evalTiers(p.cascade, chain.nested, chain.git, segs, isDir, at)
  at

proc ignoredSegs*(p: SnapshotPolicy; chain: WalkRules; segs: seq[string];
                  isDir: bool): bool =
  ## Does the policy ignore `segs`? Last match wins over the tiers in
  ## precedence order; `.3code` paths are always ignored.
  var at: int
  evalTiers(p.cascade, chain.nested, chain.git, segs, isDir, at)

proc ignored*(p: SnapshotPolicy; chain: WalkRules; rel: string;
              isDir: bool): bool =
  ignoredSegs(p, chain, rel.split('/'), isDir)

proc couldReinclude*(p: SnapshotPolicy; chain, childOwn: WalkRules;
                     dirSegs: seq[string]; after = -1): bool =
  ## Could any anchored negation after the ignoring line still match
  ## beneath `dirSegs`? The one pruning rule for the policy walk; the
  ## `.3code` store never qualifies.
  couldReincludeTiers(p.cascade, chain.nested, chain.git,
                      childOwn.nested, childOwn.git, dirSegs, after)

proc couldReinclude*(p: SnapshotPolicy; chain, childOwn: WalkRules;
                     relDir: string; after = -1): bool =
  couldReinclude(p, chain, childOwn, relDir.split('/'), after)

# ---------------------------------------------------------------------------
# Policy persistence: the resolved policy travels with the manifest
# ---------------------------------------------------------------------------

const PolicyHeader = "3code-snapshot-policy 1"

proc encField(s: string): string =
  ## One serialized token: anything at or below space, DEL, or `%` is
  ## percent-encoded, everything else stays readable.
  const hex = "0123456789ABCDEF"
  for c in s:
    let o = ord(c)
    if o <= 0x20 or o == 0x7F or c == '%':
      result.add '%'
      result.add hex[(o shr 4) and 0xF]
      result.add hex[o and 0xF]
    else:
      result.add c

proc decField(s: string): string =
  proc hexVal(c: char): int =
    if c in {'0'..'9'}: ord(c) - ord('0')
    elif c in {'a'..'f'}: ord(c) - ord('a') + 10
    elif c in {'A'..'F'}: ord(c) - ord('A') + 10
    else: raise newException(ValueError, "bad escape")
  var i = 0
  while i < s.len:
    if s[i] == '%':
      if i + 2 >= s.len: raise newException(ValueError, "truncated escape")
      result.add chr(hexVal(s[i + 1]) * 16 + hexVal(s[i + 2]))
      inc i, 3
    else:
      result.add s[i]
      inc i

proc encSegs(segs: openArray[string]): string =
  var first = true
  for s in segs:
    if not first: result.add '/'
    first = false
    result.add encField(s)

proc decSegs(s: string): seq[string] =
  if s.len == 0: return
  for part in s.split('/'):
    if part.len == 0: raise newException(ValueError, "empty path segment")
    result.add decField(part)

proc encRule(r: IgnoreRule): string =
  let flags = (if r.pat.negated: "1" else: "0") &
              (if r.pat.dirOnly: "1" else: "0") &
              (if r.pat.anchored: "1" else: "0")
  flags & "\t" & encSegs(r.scopeSegs) & "\t" & encSegs(r.pat.segs)

proc decRule(line: string): IgnoreRule =
  let parts = line.split('\t')
  if parts.len != 3: raise newException(ValueError, "bad rule fields")
  let flags = parts[0]
  if flags.len != 3 or flags[0] notin {'0', '1'} or
     flags[1] notin {'0', '1'} or flags[2] notin {'0', '1'}:
    raise newException(ValueError, "bad rule flags")
  result.scopeSegs = decSegs(parts[1])
  let segs = decSegs(parts[2])
  if segs.len == 0: raise newException(ValueError, "empty pattern")
  result.pat.negated = flags[0] == '1'
  result.pat.dirOnly = flags[1] == '1'
  result.pat.anchored = flags[2] == '1'
  result.pat.segs = segs
  for seg in segs:
    result.pat.plain.add seg.find({'*', '?', '[', '\\'}) < 0

proc policyText*(p: SnapshotPolicy): string =
  ## The resolved policy as text: the rule lists (and the captured
  ## per-directory chains) themselves, so a later `.3code/snap`,
  ## `.gitignore`, alternate-file or global-defaults edit cannot change
  ## what a previously resolved policy selects.
  result = PolicyHeader & "\n"
  result.add "root\t" & encField(p.root) & "\n"
  result.add "gitignore\t" & (if p.honorGitignore: "1" else: "0") & "\n"
  result.add "alternate\t" & encField(p.alternateIgnoreFile) & "\n"
  result.add "base\t" & $p.cascade.base.len & "\n"
  for r in p.cascade.base:
    result.add "rule\t" & encRule(r) & "\n"
  result.add "final\t" & $p.cascade.final.len & "\n"
  for r in p.cascade.final:
    result.add "rule\t" & encRule(r) & "\n"
  result.add "chains\t" & $p.chains.len & "\n"
  for e in p.chains:
    result.add "chain\t" & encField(e.rel) & "\t" &
               $e.own.nested.len & "\t" & $e.own.git.len & "\n"
    for r in e.own.nested:
      result.add "rule\t" & encRule(r) & "\n"
    for r in e.own.git:
      result.add "rule\t" & encRule(r) & "\n"

proc policyFail(msg: string) {.noreturn.} =
  raise newException(ValueError, "snapshot policy: " & msg)

proc parseCount(s: string): int =
  try:
    result = parseInt(s.strip)
  except ValueError:
    policyFail("bad count")
  if result < 0: policyFail("bad count")

proc parsePolicyText*(text: string): SnapshotPolicy =
  ## Inverse of `policyText`. Strict: a malformed policy is an error, not
  ## a silent empty selection.
  let lines = text.splitLines
  var i = 0
  if lines.len == 0 or lines[0] != PolicyHeader: policyFail("bad header")
  inc i
  template next(): string =
    if i >= lines.len: policyFail("truncated policy")
    let l = lines[i]
    inc i
    l
  template keyed(key: string; arity: int): seq[string] =
    let parts = next().split('\t')
    if parts.len != arity or parts[0] != key: policyFail("expected " & key)
    parts
  template rules(count: int): seq[IgnoreRule] =
    (block:
      var acc: seq[IgnoreRule]
      for _ in 0 ..< count:
        let line = next()
        if not line.startsWith("rule\t"): policyFail("missing rule")
        acc.add decRule(line.substr("rule\t".len))
      acc)
  let rootParts = keyed("root", 2)
  result.root = decField(rootParts[1])
  let gitParts = keyed("gitignore", 2)
  if gitParts[1] != "0" and gitParts[1] != "1": policyFail("expected gitignore")
  result.honorGitignore = gitParts[1] == "1"
  let altParts = keyed("alternate", 2)
  result.alternateIgnoreFile = decField(altParts[1])
  let baseParts = keyed("base", 2)
  result.cascade.base = rules(parseCount(baseParts[1]))
  let finalParts = keyed("final", 2)
  result.cascade.final = rules(parseCount(finalParts[1]))
  let chainParts = keyed("chains", 2)
  for _ in 0 ..< parseCount(chainParts[1]):
    let cparts = keyed("chain", 4)
    var e: DirRuleSet
    e.rel = decField(cparts[1])
    e.own.nested = rules(parseCount(cparts[2]))
    e.own.git = rules(parseCount(cparts[3]))
    result.chains.add e
  for j in i ..< lines.len:
    if lines[j].strip.len > 0: policyFail("unexpected trailing line")
