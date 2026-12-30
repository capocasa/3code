## Near-silent auto-update. Mimics Claude Code's UX:
##
## - On launch, fork a fully detached worker (`<exe> --self-update-check`)
##   that polls the GitHub releases API, downloads the matching tarball,
##   and atomically swaps the running binary's path. The current process
##   keeps using the old inode; the next launch picks up the new one.
## - Throttled so we hit the API at most once per 4h.
## - On the first launch after a swap, print one dim line on stderr.
##
## The build-time default is **off** — source-installed binaries
## (`nimble install`) shouldn't quietly self-replace what the user just
## built. CI passes `-d:autoUpdate` for prebuilt release binaries, which
## flips the default on. Either way, an explicit `auto-update =
## "true"`/`"false"` under `[settings]` in `~/.config/3code/config`
## wins.

import std/[httpclient, json, os, osproc, parsecfg, parseutils, streams, strutils, times]
import libsha/sha256
import config, prompts, util

const autoUpdate {.booldefine.} = false

const
  Repo = "capocasa/3code"
  ThrottleSecs = 4 * 60 * 60

const Tarball =
  when defined(android):
    "3code-termux-arm64.tar.gz"
  elif defined(linux) and (defined(amd64) or defined(x86_64)):
    "3code-linux-amd64.tar.gz"
  elif defined(linux) and (defined(arm64) or defined(aarch64)):
    "3code-linux-arm64.tar.gz"
  elif defined(macosx):
    "3code-macos-universal.tar.gz"
  elif defined(windows) and (defined(amd64) or defined(x86_64)):
    "3code-windows-amd64.zip"
  else:
    ""  # unsupported platform — no auto-update

const BinName =
  when defined(windows): "3code.exe"
  else: "3code"

proc autoUpdateEnabled*(): bool =
  ## Resolution: explicit config value wins; otherwise fall back to the
  ## build-time default. Read `parsecfg` directly so the update path
  ## doesn't drag in the rest of the config machinery. `configPath()` is
  ## as far as the shared state goes, so `-c/--config` applies here too.
  ## `auto-update` is the setting's only spelling.
  if autoUpdateSetting != "": return autoUpdateSetting == "on"
  let path = configPath()
  if fileExists(path):
    try:
      let cfg = loadConfig(path)
      let v = cfg.getSectionValue("settings", "auto-update").strip.toLowerAscii
      if v in ["true", "yes", "on", "1"]: return true
      if v in ["false", "no", "off", "0"]: return false
    except CatchableError: discard
  autoUpdate

proc lastVersionMarker(): string = userDataRoot() / "last-version"
proc updateCheckMarker(): string = userDataRoot() / "last-update-check"

proc validReleaseTag*(tag: string): bool =
  ## Strict release-tag syntax (`v?N.N.N`): prevents URL path traversal,
  ## query injection, or pre-release tags from driving auto-update.
  var t = tag
  if t.len > 0 and t[0] == 'v': t = t[1 .. ^1]
  let parts = t.split('.')
  if parts.len != 3: return false
  for p in parts:
    if p.len == 0 or p.len > 8: return false
    for ch in p:
      if ch notin {'0'..'9'}: return false
  true

proc parseSemver*(s: string): seq[int] =
  var t = s.strip
  if t.len > 0 and t[0] == 'v': t = t[1 .. ^1]
  # Drop any pre-release (`-rc.1`) or build metadata (`+...`) before
  # splitting on `.` so `1.2.3-rc.1` never parses as `@[1, 2, 3, 1]`
  # and ranks above stable `1.2.3`.
  let dash = t.find({'-', '+'})
  if dash >= 0: t = t[0 ..< dash]
  for part in t.split('.'):
    var n = 0
    discard parseutils.parseInt(part, n, 0)
    result.add n

proc semverGt*(a, b: string): bool =
  let pa = parseSemver(a)
  let pb = parseSemver(b)
  for i in 0 ..< max(pa.len, pb.len):
    let av = if i < pa.len: pa[i] else: 0
    let bv = if i < pb.len: pb[i] else: 0
    if av != bv: return av > bv
  false

proc throttleExpired(): bool =
  let path = updateCheckMarker()
  if not fileExists(path): return true
  try:
    let ts = readFile(path).strip.parseFloat
    return epochTime() - ts > ThrottleSecs.float
  except CatchableError:
    return true

proc touchThrottle() =
  try:
    createDir(userDataRoot())
    writeFile(updateCheckMarker(), $epochTime())
  except CatchableError: discard

proc fetchLatestTag(): string =
  try:
    let client = newHttpClient(timeout = 10_000, userAgent = "3code-update",
                               sslContext = bundledSslContext())
    defer: client.close()
    let resp = guardedHttp(client.get("https://api.github.com/repos/" & Repo &
                            "/releases/latest"), IOError, "fetching releases")
    if resp.code.int div 100 != 2: return ""
    let j = parseJson(resp.body)
    j{"tag_name"}.getStr("")
  except CatchableError as e:
    debugOut "fetchLatestTag failed: " & e.msg
    ""

proc sha256FileHex*(path: string): string =
  ## Compute lowercase 64-char hex SHA-256 of `path` using streaming reads.
  let st = newFileStream(path, fmRead)
  if st == nil: return ""
  defer: st.close()
  var h = newSha256()
  var buf = newString(65536)
  while true:
    let n = st.readData(addr buf[0], buf.len)
    if n <= 0: break
    if n == buf.len:
      discard h.add(buf)
    else:
      discard h.add(buf[0 ..< n])
  h.finish()
  result = newStringOfCap(64)
  for w in h.values:
    result.add toHex(w, 8).toLowerAscii

proc verifySha256*(filePath, assetName, sumsText: string): bool =
  ## Verify `filePath` matches the `<64-hex>  <assetName>` entry in
  ## GitHub release's `SHASUMS256.txt`.
  var expected = ""
  for rawLine in sumsText.splitLines:
    let ln = rawLine.strip
    if ln.len < 66: continue
    let sp = ln.find({' ', '\t'})
    if sp != 64: continue
    let hexPart = ln[0 ..< 64].toLowerAscii
    var validHex = true
    for ch in hexPart:
      if ch notin {'0'..'9', 'a'..'f'}:
        validHex = false
        break
    if not validHex: continue
    var fname = ln[sp .. ^1].strip
    if fname.startsWith("*"): fname = fname[1 .. ^1]
    if fname == assetName:
      expected = hexPart
      break
  if expected.len != 64: return false
  let actual = sha256FileHex(filePath)
  actual.len == 64 and actual == expected

proc downloadAsset(tag, asset, dest: string): bool =
  if not validReleaseTag(tag): return false
  if asset.len == 0 or '/' in asset or '\\' in asset or ".." in asset or
      '?' in asset or '#' in asset:
    return false
  let url = "https://github.com/" & Repo & "/releases/download/" &
            tag & "/" & asset
  try:
    let client = newHttpClient(timeout = 60_000, userAgent = "3code-update",
                               sslContext = bundledSslContext())
    defer: client.close()
    let resp = guardedHttp(client.get(url), IOError, "downloading " & url)
    if resp.code.int div 100 != 2: return false
    writeFile(dest, resp.body)
    fileExists(dest) and getFileSize(dest) > 0
  except CatchableError as e:
    debugOut "downloadAsset failed: " & e.msg
    false

proc archiveEntrySafe(entry: string): bool =
  ## Reject absolute paths, drive-letter paths, and `..` traversal components
  ## inside a release archive before extraction.
  let e = entry.strip.replace('\\', '/')
  if e.len == 0: return true
  if e.startsWith("/"): return false
  if e.len >= 2 and e[1] == ':': return false
  for seg in e.split('/'):
    if seg == "..": return false
  true

proc runTar(args: openArray[string]): tuple[output: string, code: int] =
  try:
    let p = startProcess("tar", args = args,
                         options = {poUsePath, poStdErrToStdOut})
    defer: p.close()
    let outp = p.outputStream.readAll()
    let code = p.waitForExit()
    (outp, code)
  except CatchableError:
    ("", -1)

proc extractArchive*(archive, workDir: string): string =
  ## Extract `archive` into `workDir` (wiped first). Returns the path to
  ## the directory containing the extracted binary (and any bundled
  ## sibling libs), or "" on failure. Tarballs on Linux/macOS use
  ## gzipped tar; Windows ships a zip and Win10's bsdtar handles both via
  ## `tar -xf` (autodetects compression). Inspects archive entries before
  ## extraction and rejects any traversal or symlink member.
  try: removeDir(workDir) except CatchableError: discard
  try: createDir(workDir) except CatchableError: return ""
  let listArgs =
    when defined(windows): @["-tf", archive]
    else: @["-tzf", archive]
  let (listing, listRc) = runTar(listArgs)
  if listRc != 0: return ""
  for ln in listing.splitLines:
    if not archiveEntrySafe(ln):
      return ""
  let extractArgs =
    when defined(windows): @["-xf", archive, "-C", workDir]
    else: @["-xzf", archive, "-C", workDir]
  let (_, rc) = runTar(extractArgs)
  if rc != 0:
    try: removeDir(workDir) except CatchableError: discard
    return ""
  for kind, path in walkDir(workDir, relative = false):
    if kind in {pcLinkToFile, pcLinkToDir}:
      try: removeDir(workDir) except CatchableError: discard
      return ""
  for f in walkDirRec(workDir, yieldFilter = {pcLinkToFile, pcLinkToDir}):
    discard f
    try: removeDir(workDir) except CatchableError: discard
    return ""
  for f in walkDirRec(workDir):
    if f.extractFilename == BinName:
      return parentDir(f)
  ""

const zipDocMembers = ["README.md", "LICENSE", "VERSION"]

proc swapInstall*(srcDir, destBin: string): bool =
  ## Replace the executable at exactly `destBin` — whatever it is named —
  ## and install sibling runtime library files beside it. The archive's
  ## canonical binary member (`BinName`) maps to `destBin` itself, so a
  ## renamed install is updated in place rather than gaining a new
  ## `3code` sibling; every other member keeps its archive name under
  ## `destBin`'s directory. README/LICENSE/VERSION are skipped — those
  ## are zip-bundle documentation, not part of the running install.
  ##
  ## A bundle without the canonical binary member is rejected before any
  ## file is touched (no partial installs reported as success), as is a
  ## destination whose name collides with a non-skipped bundle member —
  ## iteration order would otherwise decide which copy wins. `result` is
  ## true only if the expected executable actually landed at `destBin`.
  ##
  ## POSIX: stage each file as `<dest>.new` and atomic-rename. The running
  ## process keeps the old inode for any file it has open (the .exe / any
  ## already-mapped libs).
  ##
  ## Windows: rename the in-use file to `<dest>.old` first — Windows
  ## allows rename of an open file (the lock permits DELETE), just not
  ## overwrite — then write the new file to the target name; the `.old`
  ## path derives from the actual destination. `.old` cleanup happens
  ## at next launch via `cleanupStaleBinaries`.
  let destDir = parentDir(destBin)
  let destName = destBin.extractFilename
  var hasBin = false
  for entry in walkDir(srcDir):
    if entry.kind == pcFile and
        entry.path.extractFilename == BinName:
      hasBin = true
      break
  if not hasBin: return false
  if destName != BinName and destName notin zipDocMembers and
      fileExists(srcDir / destName): return false
  for entry in walkDir(srcDir):
    if entry.kind != pcFile: continue
    let name = entry.path.extractFilename
    if name in zipDocMembers: continue
    let dest = if name == BinName: destBin else: destDir / name
    when defined(windows):
      if fileExists(dest):
        let stale = dest & ".old"
        try: removeFile(stale) except CatchableError: discard
        try: moveFile(dest, stale) except CatchableError: discard
      try: copyFile(entry.path, dest)
      except CatchableError: return false
    else:
      let stage = dest & ".new"
      try:
        copyFile(entry.path, stage)
        if name == BinName:
          let perm = {fpUserRead, fpUserWrite, fpUserExec,
                      fpGroupRead, fpGroupExec,
                      fpOthersRead, fpOthersExec}
          setFilePermissions(stage, perm)
        moveFile(stage, dest)
      except CatchableError:
        try: removeFile(stage) except CatchableError: discard
        return false
  fileExists(destBin)

proc cleanupStaleBinaries*() =
  ## Windows-only: delete `<name>.old` files left behind by `swapInstall`
  ## from a prior auto-update. They couldn't be deleted at swap time
  ## because the previous process still held them mapped; the new
  ## process doesn't, so the delete now succeeds.
  when defined(windows):
    let dir = parentDir(getAppFilename())
    for f in walkDir(dir):
      if f.kind == pcFile and f.path.endsWith(".old"):
        try: removeFile(f.path) except CatchableError: discard

proc selfUpdateCheck*(curVersion = Version, targetPath = "",
                      force = false) =
  ## Worker entry point. Runs in the detached background process.
  ## Strictly silent — never writes to stdout/stderr.
  ##
  ## `curVersion` / `targetPath` exist for tests: they spoof the
  ## "running version" and the binary path so the live pipeline can be
  ## exercised without affecting the installed binary. `force` skips
  ## the config gate (tests + manual invocation override).
  if not force and not autoUpdateEnabled(): return
  if Tarball.len == 0: return
  let latest = fetchLatestTag()
  if not validReleaseTag(latest): return
  if not semverGt(latest, curVersion): return
  let cache = userDataRoot() / "update"
  try: createDir(cache) except CatchableError: return
  let tarPath = cache / Tarball
  let sumsPath = cache / "SHASUMS256.txt"
  defer:
    try: removeFile(tarPath) except CatchableError: discard
    try: removeFile(sumsPath) except CatchableError: discard
  if not downloadAsset(latest, "SHASUMS256.txt", sumsPath): return
  if not downloadAsset(latest, Tarball, tarPath): return
  let sumsText = try: readFile(sumsPath) except CatchableError: ""
  if not verifySha256(tarPath, Tarball, sumsText):
    debugOut "selfUpdateCheck: SHA-256 verification failed for " & Tarball
    return
  let extractDir = cache / "extract"
  defer:
    try: removeDir(extractDir) except CatchableError: discard
  let srcDir = extractArchive(tarPath, extractDir)
  if srcDir.len == 0: return
  let dest = if targetPath.len > 0: targetPath else: getAppFilename()
  discard swapInstall(srcDir, dest)

when defined(posix):
  import std/posix

  proc c_exit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

  proc spawnBackgroundUpdateMaybe*() =
    ## Double-fork + setsid so the worker survives the parent exiting and
    ## SIGHUP from the controlling terminal. Throttle is claimed and argv
    ## is prepared before fork() so the post-fork child never touches
    ## Nim's allocator in a multithreaded process.
    if not autoUpdateEnabled() or Tarball.len == 0: return
    if not throttleExpired(): return
    touchThrottle()
    let exe = getAppFilename()
    let argv = allocCStringArray([exe, "--self-update-check"])
    defer: deallocCStringArray(argv)
    let pid = posix.fork()
    if pid < 0: return
    if pid > 0:
      var status: cint
      discard posix.waitpid(pid, status, 0)
      return
    discard posix.setsid()
    let pid2 = posix.fork()
    if pid2 < 0: c_exit(1)
    if pid2 > 0: c_exit(0)
    let fd = posix.open("/dev/null", O_RDWR)
    if fd >= 0:
      discard posix.dup2(fd, 0)
      discard posix.dup2(fd, 1)
      discard posix.dup2(fd, 2)
      if fd > 2: discard posix.close(fd)
    discard posix.execv(exe.cstring, argv)
    c_exit(1)
elif defined(windows):
  proc spawnBackgroundUpdateMaybe*() =
    ## Windows: spawn the worker detached via `poDaemon`. The worker
    ## survives the parent exiting and runs without a console window.
    ## Throttle is claimed before the spawn so concurrent launches
    ## don't pile up.
    if not autoUpdateEnabled() or Tarball.len == 0: return
    if not throttleExpired(): return
    touchThrottle()
    let exe = getAppFilename()
    try:
      let p = startProcess(exe, args = ["--self-update-check"],
                           options = {poDaemon})
      p.close()
    except OSError: discard
else:
  proc spawnBackgroundUpdateMaybe*() = discard

proc showUpdateNoticeMaybe*() =
  ## If the recorded last-seen version differs from the running version,
  ## emit one dim line on stderr and update the marker. First launch
  ## (no marker) is silent - only writes the marker.
  let marker = lastVersionMarker()
  var prev = ""
  if fileExists(marker):
    try: prev = readFile(marker).strip
    except CatchableError: discard
  if prev.len > 0 and prev != Version:
    try:
      stderr.write(GreyFg & "  · updated to v" & Version & Reset & "\n")
    except CatchableError:
      try: stderr.writeLine "  · updated to v" & Version
      except CatchableError: discard
  when defined(windows) and not defined(providerStub):
    if prev != Version:
      # Cold launch of a new unsigned exe pays a multi-second Defender /
      # SmartScreen scan before main() even runs. Warn once per version
      # so the user knows the first slow start is the scan, not 3code.
      try:
        stderr.write(GreyFg & "  · first run of a new 3code.exe may " &
          "take a few seconds: Windows is scanning the new binary " &
          "(Microsoft Defender / SmartScreen). Later starts are fast." &
          Reset & "\n")
      except CatchableError:
        try:
          stderr.writeLine "  · first run of a new 3code.exe may take " &
            "a few seconds: Windows is scanning the new binary " &
            "(Microsoft Defender / SmartScreen). Later starts are fast."
        except CatchableError: discard
  if prev != Version:
    try:
      createDir(userDataRoot())
      writeFile(marker, Version)
    except CatchableError: discard
