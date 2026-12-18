## Directory-specific settings: the `.3code` store, cascading up parents.
##
## Every directory can carry its own settings store: a `.3code` directory
## right in it (the default), or a per-directory directory under the user
## config root (`~/.config/3code/dirs/<mangled-path>/`) when
## `[settings] dirconfig = "user"` says so. The store holds the
## directory's own `config` (an ini whose `[settings]` section overrides
## the user config: `current`, `sandbox = off`, ...), its `sandbox`
## policy file, the file-based harness mode files (`cybernetic`, ...)
## and the goal store (`goal/prompt` plus `goal/baseline/`). Goal mode's
## live state is the conversation; the goal store only carries the
## legacy prompt file and the arm mirror.
##
## Resolution cascades: for a setting, the directory's own store wins,
## then each ancestor's store, nearest first; the user config is the
## floor. A store that does not set a key never blocks a farther one.
## Every key in a store decides freely — an explicit `:sandbox off` is
## the user's own choice in that directory, and the nearest store's
## answer is honored wherever the store lives.
## Legacy layouts stay readable: a root-level `.sandbox` policy file
## and the old `~/.local/share/3code/dirs/<mangled>.current`
## sticky-current file are consulted as fallbacks so an upgraded tree
## keeps working.

import std/[os, options, parsecfg, streams, strutils, tables]
import types, util
from algorithm import reversed

const
  StoreDirName* = ".3code"
    ## The directory-specific store, directly in the project dir.
  StoreConfigFile* = "config"
    ## The store's config override (`[settings]` section).
  DirConfigValues* = ["project", "user"]
    ## Legal `[settings] dirconfig` values.

var dirConfigLocation* = "project"
  ## Where directory-specific settings live: "project" (default) puts
  ## the store at `<dir>/.3code`, "user" puts it at
  ## `userConfigRoot()/dirs/<mangled-dir>`. Read from the user config's
  ## `[settings] dirconfig` before any store lookup.

var dirCurrentBaseline* = ""
  ## The sticky `provider.model` this session resolved for its cwd at
  ## startup (the same read `resolveDefaultCurrent`'s first rung makes).
  ## `saveDirCurrentStore` diffs against it so a session that has been
  ## open while another session switched the same directory's sticky
  ## never clobbers that newer pick with its own stale view — the same
  ## concurrent-instance rule `writeConfigFile` applies to the user
  ## config's `current` via `baselineCurrent`. Empty in callers that
  ## never ran the startup ladder (their writes stay unconditional).

var dirSandboxOverridden* = false
var dirWallWarnOverridden* = false
  ## True once a directory config set `sandbox` / `sandbox_wall_warn`,
  ## so `writeConfigFile` does not leak the directory's effective value
  ## into the user config as if the user had set it there.
var globalSandboxEnabled* = true
var globalWallWarn* = true
  ## The user-config values before the directory overlay. While an
  ## override is in effect, `writeConfigFile` persists THESE (not the
  ## effective value) so a directory's `sandbox = off` never edits the
  ## user config, and a global `off` is never dropped because a
  ## directory turned the sandbox back on.

# ---------------------------------------------------------------------------
# Store locations
# ---------------------------------------------------------------------------

proc mangleDirPath*(dir: string): string =
  ## Collision-free flat name for `dir` (same scheme as session.nim's
  ## `mangleCwd`: escape `_` to `__`, then separators to `_`, cap + digest
  ## past NAME_MAX), used as the per-directory directory name under the
  ## user config root.
  var s = dir.replace('\\', '/')
  if s.startsWith("/"): s = s[1 ..< s.len]
  s = s.replace("_", "__")
  s = s.replace("/", "_")
  when defined(windows):
    s = s.replace(":", "_")
  if s.len == 0: s = "root"
  if s.len > util.MangledNameCap:
    s = s[0 ..< util.MangledNameCap - 17] & "-" & fnv1aHex(s)
  s

proc storeDirFor*(dir: string): string =
  ## The settings store directory for `dir` (which need not exist).
  if dirConfigLocation == "user":
    userConfigRoot() / "dirs" / mangleDirPath(dir)
  else:
    dir / StoreDirName

proc storeFileFor*(dir, name: string): string =
  ## Path of `name` (e.g. "config", "sandbox") in `dir`'s store.
  storeDirFor(dir) / name

proc ancestorsNearestFirst*(cwd: string): seq[string] =
  ## `cwd` and every ancestor, nearest first. Stops at the filesystem
  ## root; a relative `cwd` degenerates to just itself.
  # A trailing separator is dropped first: `splitPath` reports an empty
  # tail for it, which ends the walk before the first parent. `getTempDir()`
  # and user-supplied directories both come spelled that way.
  var d = cwd
  while d.len > 1 and d[^1] == DirSep: d.setLen(d.len - 1)
  when DirSep != '/':
    while d.len > 1 and d[^1] == '/': d.setLen(d.len - 1)
  result.add d
  while true:
    let (head, tail) = splitPath(d)
    if tail.len == 0 or head == d: break
    result.add head
    d = head

proc cascadeStoreFile*(cwd, name: string): string =
  ## The nearest existing `<store>/name` walking cwd upward; "" if no
  ## ancestor store carries one. Read-side companion of `storeFileFor`.
  for d in ancestorsNearestFirst(cwd):
    let p = storeFileFor(d, name)
    if fileExists(p): return p
  ""

# ---------------------------------------------------------------------------
# The goal store: `<store>/goal/prompt` + `<store>/goal/baseline/`
# ---------------------------------------------------------------------------
#
# The goal store is a directory, not a file: the mode's prompt lives at
# `<store>/goal/prompt` and the goal-mode arm mirror at
# `<store>/goal/baseline/`. The legacy layout put a `goal` FILE where
# that directory now goes and the mirror in `<root>/.3code/snapshot/`;
# both stay readable and are upgraded in place below.

const
  GoalStoreDirName* = "goal"
  GoalPromptName* = "prompt"
  GoalBaselineDirName* = "baseline"
  LegacySnapshotDirName* = "snapshot"

proc goalStoreDirFor*(dir: string): string =
  ## The goal store directory inside `dir`'s settings store.
  storeDirFor(dir) / GoalStoreDirName

proc goalPromptFor*(dir: string): string =
  ## The goal prompt path: `<store>/goal/prompt`. Freshly computed it is
  ## a path without the file: an empty `<store>/goal/` directory arms
  ## nothing.
  goalStoreDirFor(dir) / GoalPromptName

proc goalBaselineDirFor*(dir: string): string =
  ## The goal-mode arm mirror: `<store>/goal/baseline/`.
  goalStoreDirFor(dir) / GoalBaselineDirName

proc legacyGoalPromptTmpFor*(dir: string): string =
  ## Recovery staging path for the legacy `<store>/goal` prompt file. It
  ## sits in the store directory, not inside `<store>/goal/`, because
  ## the legacy file blocks creating that directory until it is gone.
  storeDirFor(dir) / (GoalStoreDirName & "." & GoalPromptName & ".tmp")

proc legacyGoalPromptFileFor*(dir: string): string =
  ## The legacy goal prompt source when one exists, "" otherwise: the
  ## store's old `goal` FILE first, then the project store's
  ## `<dir>/.3code/goal` (the layout a `dirconfig = "user"` upgrade
  ## leaves behind). A directory at either path is the goal store
  ## itself, never a legacy file.
  let storeLegacy = storeFileFor(dir, GoalStoreDirName)
  if fileExists(storeLegacy): return storeLegacy
  let projectLegacy = dir / StoreDirName / GoalStoreDirName
  if projectLegacy != storeLegacy and fileExists(projectLegacy):
    return projectLegacy
  ""

proc legacyGoalSnapshotDirFor*(dir: string): string =
  ## The pre-goal-store arm mirror `<root>/.3code/snapshot/`. The old
  ## code hardcoded the project store whatever `dirconfig` says, so the
  ## legacy path does too.
  dir / StoreDirName / LegacySnapshotDirName

proc legacyGoalSnapshotTmpFor*(dir: string): string =
  ## Recovery staging directory for the legacy mirror migration.
  goalStoreDirFor(dir) / (GoalBaselineDirName & ".tmp")

proc insideSnapWorkspace*(dir: string): bool =
  ## True when `dir` is (or is inside) a snap workspace, the layout the
  ## snapshot feature nests under `<root>/.3code/snaps/<name>/`. Inside
  ## one, `.3code/snapshot/` is the snap's own merge base, not a legacy
  ## goal mirror: goal machinery must never migrate or delete it.
  var cur = absolutePath(dir)
  while true:
    let (head, tail) = splitPath(cur)
    if tail == "snaps" and head.len > 0 and head.lastPathPart == StoreDirName:
      return true
    if tail.len == 0 or head == cur: break
    cur = head
  false

proc migrateGoalPrompt*(dir: string): bool =
  ## Arm-upgrade the legacy `<store>/goal` prompt file into the goal
  ## store's `<store>/goal/prompt`. Recoverable: the bytes are staged in
  ## `<store>/goal.prompt.tmp` before the legacy file is removed, so an
  ## interruption at any step leaves the text readable at one of the two
  ## paths (readers accept both, so an armed goal stays armed) and the
  ## next run finishes the move. Returns true when the disk changed.
  let legacy = legacyGoalPromptFileFor(dir)
  let prompt = goalPromptFor(dir)
  let tmp = legacyGoalPromptTmpFor(dir)
  if legacy.len > 0:
    try:
      createDir(tmp.parentDir)
      if fileExists(tmp): discard tryRemoveFile(tmp)
      copyFile(legacy, tmp)
      removeFile(legacy)
    except CatchableError:
      return false
  if fileExists(prompt):
    if fileExists(tmp):
      try: discard tryRemoveFile(tmp)
      except CatchableError: discard
    return false
  if not fileExists(tmp):
    return false
  try:
    createDir(prompt.parentDir)
    moveFile(tmp, prompt)
    result = true
  except CatchableError:
    result = false

proc copyTreePlain(src, dst: string) =
  ## Recursive plain copy of the legacy mirror: cross-volume safe, no
  ## hardlinks, symlinks and specials skipped like the store walk never
  ## recorded them.
  createDir(dst)
  for kind, p in walkDir(src, checkDir = false, skipSpecial = true):
    let target = dst / p.lastPathPart
    case kind
    of pcDir: copyTreePlain(p, target)
    of pcFile: copyFile(p, target)
    else: discard

proc migrateGoalBaseline*(dir: string): bool =
  ## Arm-upgrade the legacy `<dir>/.3code/snapshot/` mirror into
  ## `<store>/goal/baseline/`. Recoverable: the copy lands in
  ## `<store>/goal/baseline.tmp/` and is renamed into place only when
  ## complete, and the legacy directory is removed last, so an
  ## interruption leaves either the legacy tree, the published baseline
  ## or both. Never runs inside a snap workspace: there the legacy path
  ## is the snap's own merge base.
  if insideSnapWorkspace(dir): return false
  let legacy = legacyGoalSnapshotDirFor(dir)
  if not dirExists(legacy): return false
  let dst = goalBaselineDirFor(dir)
  let tmp = legacyGoalSnapshotTmpFor(dir)
  if not dirExists(dst):
    try:
      if dirExists(tmp): removeDir(tmp)
      createDir(dst.parentDir)
      copyTreePlain(legacy, tmp)
      moveDir(tmp, dst)
    except CatchableError:
      try:
        if dirExists(tmp): removeDir(tmp)
      except CatchableError: discard
      return false
  try:
    removeDir(legacy)
    result = true
  except CatchableError:
    result = false

proc retireLegacyGoalMirror*(dir: string): bool =
  ## Drop the legacy `<dir>/.3code/snapshot/` mirror once a fresh goal
  ## baseline is in place. Only called after the new baseline exists, so
  ## a crash before this point leaves the legacy tree as the recovery
  ## copy. Never inside a snap workspace (see `migrateGoalBaseline`).
  if insideSnapWorkspace(dir): return false
  let legacy = legacyGoalSnapshotDirFor(dir)
  if not dirExists(legacy): return false
  if not dirExists(goalBaselineDirFor(dir)): return false
  try:
    removeDir(legacy)
    result = true
  except CatchableError:
    result = false

# ---------------------------------------------------------------------------
# The store's config override
# ---------------------------------------------------------------------------

proc readStoreSettings*(storeDir: string): Table[string, string] =
  ## The `[settings]` map from a store's `config` file, raw values.
  ## Missing or malformed file reads empty: a store that carries only a
  ## sandbox policy is still a valid store.
  let path = storeDir / StoreConfigFile
  if not fileExists(path): return result
  let stream = newFileStream(path, fmRead)
  if stream == nil: return result
  var p: CfgParser
  p.open(stream, path)
  var section = ""
  while true:
    var e: CfgEvent
    try: e = p.next
    except CatchableError: break
    case e.kind
    of cfgEof: break
    of cfgSectionStart: section = e.section
    of cfgKeyValuePair, cfgOption:
      if section == "settings": result[e.key] = e.value
    else: discard
  p.close()

proc cascadeConfigValue*(cwd, key: string): string =
  ## Nearest-wins `[settings] key` from the store cascade; "" when no
  ## ancestor store sets it. The user config's own value is NOT in this
  ## cascade — callers apply it first and treat this as the override.
  for d in ancestorsNearestFirst(cwd):
    let t = readStoreSettings(storeDirFor(d))
    if t.hasKey(key) and t[key].strip != "":
      return t[key].strip
  ""

proc cascadeStoreSettings*(cwd: string): Table[string, string] =
  ## Every `[settings]` key the store cascade carries, nearest store
  ## winning per key (a store that sets a key always overrides a
  ## farther one; a store that omits it never blocks one). The user
  ## config is NOT in this cascade — callers apply it first and treat
  ## this as the override layer, so the full ladder reads: compiled
  ## default < user config < nearest store.
  for d in ancestorsNearestFirst(cwd):
    for k, v in readStoreSettings(storeDirFor(d)).pairs:
      if v.strip != "": result[k] = v.strip

proc applyStoreBooleans*(storeDir: string) =
  ## Apply one store's `sandbox` / `sandbox_wall_warn` switches to the
  ## process globals. Called nearest-last so nearer stores win.
  ##
  ## Every store in the cascade decides freely: the user ran
  ## `:sandbox off` in this directory, and that choice is stored and
  ## honored, whatever owns the store directory.
  let t = readStoreSettings(storeDir)
  template boolean(key: string): Option[bool] =
    let v = t.getOrDefault(key, "").strip.toLowerAscii
    case v
    of "on", "true", "yes", "1": some(true)
    of "off", "false", "no", "0": some(false)
    else: none(bool)
  proc enforce(b: Option[bool]; cur: var bool; overridden: var bool) =
    if b.isNone:
      return
    if b.get != cur:
      cur = b.get
      overridden = true
  # Conflicting aliases resolve deterministically to the primary
  # spelling: `sandbox` decides, `sandbox_enabled` only when absent.
  let sb = boolean("sandbox")
  enforce(if sb.isSome: sb else: boolean("sandbox_enabled"),
          sandboxEnabled, dirSandboxOverridden)
  enforce(boolean("sandbox_wall_warn"), sandboxWallWarn,
          dirWallWarnOverridden)

proc applyDirConfig*(cwd: string) =
  ## Overlay the store cascade's settings onto the globals, farthest
  ## store first so the nearest directory wins per key. Idempotent; runs at startup before the
  ## sandbox arms and again after the full config parse (which
  ## re-applies the user config's own switches).
  dirSandboxOverridden = false
  dirWallWarnOverridden = false
  globalSandboxEnabled = sandboxEnabled
  globalWallWarn = sandboxWallWarn
  var existing: seq[string]
  for d in ancestorsNearestFirst(cwd):
    let s = storeDirFor(d)
    if dirExists(s): existing.add s
  for s in existing.reversed:
    applyStoreBooleans(s)

# ---------------------------------------------------------------------------
# Sticky current provider
# ---------------------------------------------------------------------------

proc legacyDirCurrentPath*(cwd: string): string =
  ## The pre-store sticky-current file (`<data>/dirs/<mangled>.current`).
  userDataRoot() / "dirs" / (mangleDirPath(cwd) & ".current")

proc legacyDirCurrentFor*(cwd: string): string =
  ## The legacy sticky current for exactly `cwd` (never an ancestor):
  ## that is all the old format ever recorded.
  let path = legacyDirCurrentPath(cwd)
  if fileExists(path): readFile(path).strip else: ""

proc dirCurrentFor*(cwd: string): string =
  ## The sticky `provider.model` for this directory: the nearest store
  ## whose config sets `current`, else the legacy `.current` file.
  let v = cascadeConfigValue(cwd, "current")
  if v != "": return v
  legacyDirCurrentFor(cwd)

proc writeStoreLine(path, key, value: string) =
  ## Rewrite `path`'s `[settings]` so `key = "value"`, preserving every
  ## other line. Raises on I/O failure.
  var lines: seq[string]
  if fileExists(path):
    lines = readFile(path).splitLines
    if lines.len > 0 and lines[^1].len == 0: lines.setLen(lines.len - 1)
  var outLines: seq[string]
  var inSettings = false
  var sawSettings = false
  var replaced = false
  for line in lines:
    let t = line.strip
    if t.startsWith('[') and t.endsWith(']'):
      inSettings = t[1 ..< t.len - 1].strip.toLowerAscii == "settings"
      if inSettings: sawSettings = true
    if inSettings and not replaced:
      let (k, v) = block:
        let eq = t.find('=')
        if eq < 0: ("", "")
        else: (t[0 ..< eq].strip, t[eq + 1 ..^ 1].strip)
      if k.toLowerAscii == key:
        outLines.add key & " = \"" & value & "\""
        replaced = true
        continue
    outLines.add line
  if not replaced:
    if not sawSettings:
      outLines.add "[settings]"
    outLines.add key & " = \"" & value & "\""
  let tmp = path & ".tmp"
  writeFile(tmp, outLines.join("\n") & "\n")
  moveFile(tmp, path)

proc saveStoreSetting*(cwd, key, value: string) =
  ## Record `key = "value"` in `cwd`'s OWN store (never an ancestor's),
  ## in the `config` file's `[settings]` section, preserving every other
  ## line. A silent no-op when the store cannot be created or written
  ## (read-only tree, unwritable config root).
  let path = storeFileFor(cwd, StoreConfigFile)
  try:
    createDir(path.parentDir)
    writeStoreLine(path, key, value)
  except CatchableError:
    discard

proc saveDirCurrentStore*(cwd, current: string) =
  ## Record `current` in `cwd`'s OWN store (never an ancestor's), in the
  ## `config` file's `[settings]` section, preserving every other line.
  ## Falls back to the legacy `.current` file when the store cannot be
  ## created (read-only tree, unwritable config root).
  # Concurrent-instance guard: the store's current as it reads from disk
  # right now. When it moved since this session's startup ladder (and it
  # is neither the value we recorded then nor the one being written),
  # another session switched this directory while we were open — the
  # newer pick stands, our stale view must not win the rename race.
  let disk = dirCurrentFor(cwd)
  if dirCurrentBaseline != "" and disk != "" and
     disk != dirCurrentBaseline and disk != current:
    return
  let path = storeFileFor(cwd, StoreConfigFile)
  try:
    createDir(path.parentDir)
    writeStoreLine(path, "current", current)
  except CatchableError:
    let legacy = legacyDirCurrentPath(cwd)
    try:
      createDir(legacy.parentDir)
      let tmp = legacy & ".tmp"
      writeFile(tmp, current & "\n")
      moveFile(tmp, legacy)
    except CatchableError:
      discard
