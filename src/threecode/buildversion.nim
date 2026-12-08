## Build identity. Under --ic:on the compiler caches every compile-time
## evaluation whose module is unchanged, so no compile-time hook can track
## HEAD across builds. The version parts are therefore resolved at runtime,
## once per process start, whenever the running binary sits inside its
## source repo; builds that leave the repo (installed releases, CI
## packages, cross-compiled Windows exes) fall back to the values baked in
## at compile time below.
import std/[strutils, os, osproc]

proc sh(cmd: string): string {.compileTime.} =
  ## Empty output unless `cmd` succeeded. The exit code decides, not the
  ## output: staticExec merges stderr into its result, so `git describe`
  ## failing with "fatal: no tag exactly matches" used to read as a tag
  ## match (that is what made Windows builds report plain 0.9.0). The
  ## `2>/dev/null` this used to append is not cmd.exe syntax either, so on
  ## Windows the command never ran at all.
  try:
    let (outp, code) = gorgeEx(cmd)
    if code == 0:
      # Trailing only: a porcelain status line starts with the staging
      # column, which is a space for the common " M path" record.
      return outp.strip(leading = false)
  except CatchableError:
    discard

proc buildToplevel(): string {.compileTime.} =
  currentSourcePath().parentDir.parentDir.parentDir

proc nimbleVersion(): string {.compileTime.} =
  # Relative to this file so staticRead uses the host's path separator
  # when cross-compiling (e.g. Linux -> Windows with -d:mingw).
  let data = staticRead("../../threecode.nimble")
  for line in data.splitLines():
    let s = line.strip()
    let open = s.find('"')
    if s.startsWith("version") and open >= 0:
      let close = s.rfind('"')
      if close > open:
        return s[open + 1 .. close - 1]
  return "devel"

proc unstagedFromPorcelain(status: string): bool =
  ## Sources differ from HEAD. Like config.nims before it: untracked files
  ## do not count (CI stages dlls/ before rebuilding, and it must not show).
  if status == "":
    return false
  for line in status.splitLines():
    if line.len >= 3 and line[2] == ' ' and
        line[0] in {' ', 'M', 'A', 'D', 'R', 'C', 'U'} and
        line[1] in {' ', 'M', 'A', 'D', 'R', 'C', 'U'}:
      return true
  return false

const BaseVersion* = nimbleVersion()
  ## The nimble version, the only part that must be compile-time: it has to
  ## survive into binaries that leave the source tree.
const CtBranch* = if sh("git describe --tags --exact-match HEAD") != "": "" else: "-" & sh("git branch --show-current")
  ## `-<branch>` (e.g. `-main`) on a branch build; empty on a tag.
const CtCommit* = if CtBranch == "": "" else: "-" & sh("git rev-parse --short=8 HEAD")
  ## `-<short8 commit>`; empty on a tag.
const CtStage* = if unstagedFromPorcelain(sh("git status --porcelain=v1 --untracked-files=no")): "-unstaged" else: ""

type Parts = tuple[branch, commit, stage: string]

proc shIn(dir, cmd: string): string =
  ## Empty output when git is missing or dir is not a repo. execCmdEx merges
  ## stderr into its output, so like `sh` this trusts the exit code only.
  try:
    let (outp, code) = execCmdEx(cmd, workingDir = dir)
    if code == 0:
      return outp.strip(leading = false)
  except CatchableError:
    discard

proc liveParts(): Parts =
  ## The exe's own repo state, not the cwd's: an installed binary must not
  ## report whatever repo it happens to sit in, so the exe's work tree must
  ## be the very tree the binary was compiled from.
  let dir = getAppDir()
  # git prints forward slashes even on Windows, currentSourcePath does not:
  # compare normalized paths or every Windows build falls back to the
  # compile-time values.
  if cmpPaths(shIn(dir, "git rev-parse --show-toplevel"), buildToplevel()) != 0:
    return (CtBranch, CtCommit, CtStage)
  let tag = shIn(dir, "git describe --tags --exact-match HEAD")
  result.branch = if tag == "": "-" & shIn(dir, "git branch --show-current") else: ""
  result.commit = if tag == "": "-" & shIn(dir, "git rev-parse --short=8 HEAD") else: ""
  result.stage =
    if unstagedFromPorcelain(shIn(dir, "git status --porcelain=v1 --untracked-files=no")):
      "-unstaged"
    else:
      ""

let VersionParts* = liveParts()
let Version* = BaseVersion & VersionParts.branch & VersionParts.commit & VersionParts.stage
let VersionBranch* = VersionParts.branch
let VersionCommit* = VersionParts.commit
let VersionStage* = VersionParts.stage

proc version*(): string =
  ## gcsafe read path for async code; the process-global is set once at
  ## startup, before any thread spawns.
  {.cast(gcsafe).}:
    Version
