## Read+execute roots discovered from the running host's binary layout.
##
## The static FHS baseline (`/usr`, `/bin`, `/lib*`, `/etc`) only covers
## distro package layouts. On NixOS, Guix and custom prefixes every
## binary the bash tool execs lives somewhere else, and an ungranted
## `execve` fails with EACCES before the command runs: the deny shim
## never sees it (it interposes path syscalls, not exec), so the ask
## gate cannot fire, and the probe that decides whether bash runs
## confined fails first, degrading the whole session to unconfined bash.
##
## The roots are derived, never listed per distro: every `$PATH` entry,
## the running binary's own directory, and the directories of the shared
## objects this process maps (`/proc/self/maps`) are resolved through
## symlinks, then collapsed to the package store they live in
## (`/nix/store/<hash>-pkg/...` -> `/nix/store`) or to their own prefix
## (`/opt/foo/bin` -> `/opt/foo`). `/run/current-system/sw/bin` on NixOS
## resolves into a store path and so lands on `/nix/store` with no
## `/nix/store` hardcoded here.
##
## Only directories the current user cannot write are taken: an
## untrusted `~/bin` on `$PATH` must never widen the wall to `$HOME`,
## and a root that would cover `$HOME`, tmp or the project dir is
## refused even if it is root-owned.

import std/[os, posix, strutils]
import sandwall
from sandwall/paths import isPathUnder

const
  fhsRoots = ["/usr", "/bin", "/sbin", "/lib", "/lib64", "/lib32", "/etc",
              "/proc", "/sys"]

proc collapseRoot(dir: string): string =
  ## `<prefix>/store/<hash>-pkg/...` -> `<prefix>/store`; a bin or lib
  ## directory collapses to its parent prefix so it brings the tree it
  ## belongs to (`/opt/foo/bin` and `/opt/foo/lib` both -> `/opt/foo`).
  ## Anything else stays as it is: stripping the last component blindly
  ## would widen a PATH entry like `/opt/pipx_bin` to the whole `/opt`.
  let parts = dir.split('/')
  for i in 1 ..< parts.len:
    if parts[i] == "store":
      return parts[0 .. i].join("/")
  const subtreeNames = ["bin", "sbin", "lib", "lib32", "lib64", "libx32",
                        "libexec"]
  if dir.extractFilename in subtreeNames:
    let parent = dir.parentDir
    if parent.len > 0 and parent != dir: return parent
  dir

proc acceptableRoot(root: string): bool =
  ## Whether `root` is safe to auto-grant read+exec for the session.
  if root.len == 0 or root == "/": return false
  for sensitive in [getHomeDir(), getTempDir(), "/tmp", "/var",
                    getCurrentDir()]:
    if sensitive.len > 0 and isPathUnder(sensitive, root): return false
  for f in fhsRoots:
    if isPathUnder(root, f): return false
  var st: Stat
  if posix.stat(root.cstring, st) != 0: return false
  if st.st_uid == 0: return true
  let writeMask = Mode(S_IWUSR or S_IWGRP or S_IWOTH)
  (st.st_mode and writeMask) == 0

proc mappedDirs(): seq[string] =
  ## Directories of the files this process has mapped: the dynamic
  ## loader and every shared object it pulled in. Reading the running
  ## process's own map is free (no fork, no exec at init) and on a
  ## store-based layout names the same store root a spawned shell would.
  when defined(linux):
    try:
      for line in readFile("/proc/self/maps").splitLines():
        let f = line.splitWhitespace()
        if f.len < 6 or not f[5].startsWith("/"): continue
        var p = f[5]
        if p.endsWith(" (deleted)"): p.setLen(p.len - 10)
        if p.len > 0: result.add p.parentDir
    except CatchableError:
      discard

proc hostRoots*(): seq[string] =
  ## Auto-grantable read+exec roots for this host, empty on the platforms
  ## the static baseline already covers (macOS, Windows) and on any FHS
  ## host whose `$PATH` stays inside the baseline.
  when defined(linux):
    var cands: seq[string]
    for e in getEnv("PATH").split(':'):
      if e.len == 0: continue
      cands.add e
    try:
      cands.add getAppFilename()
    except CatchableError:
      discard
    cands.add mappedDirs()
    for c in cands:
      var resolved = ""
      try: resolved = expandFilename(c)
      except CatchableError: continue
      if resolved.len == 0: continue
      if not dirExists(resolved): resolved = resolved.parentDir
      let root = collapseRoot(resolved).normalizedPath
      if root.len == 0 or root in result: continue
      if not acceptableRoot(root): continue
      result.add root

proc injectHostRoots*(pol: var seq[Rule]) =
  ## Add a hidden read-only rule per discovered host root, placed right
  ## after the last rule that strictly contains it (the broad `ask /`
  ## floor the default policy opens with, or a `deny /`). checkPath is
  ## last-covering-rule-wins, so a file rule that names the root itself
  ## or a path under it still lands after and narrows it, while the
  ## broad floor can no longer swallow the grant. Hidden so `:sandbox
  ## show` keeps rendering the user's policy.
  for root in hostRoots():
    var at = 0
    for i, r in pol:
      if r.kind == rkPath and not r.selfOnly and r.path.len < root.len and
          isPathUnder(root, r.path):
        at = i + 1
    pol.insert(Rule(kind: rkPath, access: akReadOnly, hidden: true,
                    path: root), at)
