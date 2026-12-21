## WSL2 clipboard interoperability. Included by clipboard.nim on Linux after
## the shared process adapter, Windows backend, and Linux fallback backend.
##
## powershell.exe reads the Windows clipboard in STA mode. Copied Windows file
## paths are converted with wslpath -a -u before the ordinary POSIX regular-file
## probe. If interop is disabled or powershell.exe is unavailable, the current
## Linux clipboard backend is used. Once a Windows helper starts and returns a
## result, its explicit failure is never mixed with another clipboard generation.

const
  WslInteropDisableEnv* = "THREECODE_WSL_CLIPBOARD_DISABLED"

type
  WslPathConverter* = proc(path: string): ClipboardOutcome
    {.closure, gcsafe, raises: [].}

proc nativeWslPathConverter*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder): WslPathConverter =
  result = proc(path: string): ClipboardOutcome {.closure, gcsafe, raises: [].} =
    try:
      let executable = finder("wslpath")
      if executable.len == 0:
        return failedOutcome(cfUnavailable, "wslpath is unavailable")
      let converted = run(executable, @["-a", "-u", path], MaxPastedPathBytes + 1,
        ClipboardHelperTimeoutMs)
      if converted.kind != hprCompleted:
        return failedOutcome(processFailure(converted),
          "Windows clipboard path conversion failed")
      if converted.exitCode != 0:
        return failedOutcome(cfRejected,
          "Windows clipboard path could not be converted")
      var posixPath = converted.output
      if posixPath.endsWith("\n"):
        posixPath.setLen(posixPath.len - 1)
      if posixPath.endsWith("\r"):
        posixPath.setLen(posixPath.len - 1)
      let syntaxProbe = proc(_: string): PastedPathFileKind
          {.closure, gcsafe, raises: [].} = ppfRegularFile
      let parsed = recognizeStructuredPath(posixPath, syntaxProbe, pppPosix)
      if parsed.kind != pprLocalFile or posixPath.len == 0 or
          posixPath[0] != '/' or converted.output.count('\n') > 1:
        return failedOutcome(cfMalformed,
          "Windows clipboard path conversion returned an invalid path")
      ClipboardOutcome(kind: ckImageFile,
        file: ClipboardFileReference(path: parsed.path))
    except CatchableError:
      failedOutcome(cfRejected, "Windows clipboard path conversion failed")

proc wslInteropDisabled*(binfmtContent, configContent, optOut: string): bool =
  ## Microsoft documents WSL_INTEROP as an optional per-session socket under
  ## /run/WSL; it may be unset and inherited discovery still works. Actual
  ## disablement is the binfmt WSLInterop entry or /etc/wsl.conf [interop].
  case optOut.toLowerAscii()
  of "1", "true", "yes", "on": return true
  else: discard
  for line in binfmtContent.splitLines():
    if line.strip().cmpIgnoreCase("disabled") == 0:
      return true
  var section = ""
  for line in configContent.splitLines():
    let trimmed = line.strip()
    if trimmed.startsWith("[") and trimmed.endsWith("]"):
      section = trimmed.toLowerAscii()
      continue
    if section != "[interop]" or trimmed.startsWith("#") or
        trimmed.startsWith(";"):
      continue
    let equals = trimmed.find('=')
    if equals > 0 and trimmed[0 ..< equals].strip().cmpIgnoreCase("enabled") == 0 and
        trimmed[equals + 1 ..^ 1].strip().cmpIgnoreCase("false") == 0:
      return true
  false

proc wslInteropDisabled*(): bool =
  var binfmt = ""
  var config = ""
  try: binfmt = readFile("/proc/sys/fs/binfmt_misc/WSLInterop")
  except CatchableError: discard
  try: config = readFile("/etc/wsl.conf")
  except CatchableError: discard
  wslInteropDisabled(binfmt, config, getEnv(WslInteropDisableEnv))

proc wslClipboardSnapshot*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder; convertPath: WslPathConverter;
    linuxFallback: ClipboardBackend; allowInterop = true): ClipboardSnapshot
    {.raises: [].} =
  if not allowInterop:
    if linuxFallback == nil:
      return failedSnapshot(cfUnavailable, "WSL clipboard interoperability is disabled")
    return linuxFallback()
  try:
    let executable = finder("powershell.exe")
    if executable.len == 0:
      if linuxFallback == nil:
        return failedSnapshot(cfUnavailable, "WSL clipboard interoperability is unavailable")
      return linuxFallback()
    var started = false
    let snapshot = windowsClipboardSnapshot(run, finder, started)
    if snapshot.failure.isSome:
      let failure = snapshot.failure.get
      # Only failure to create the process means interop is absent. Once a
      # helper starts, I/O failure/timeout/malformed/rejected stays explicit.
      if not started and failure.kind == cfUnavailable and linuxFallback != nil:
        return linuxFallback()
      return snapshot
    if snapshot.file.isSome and snapshot.file.get.kind == ckImageFile:
      if convertPath == nil:
        return ClipboardSnapshot(file: some(failedOutcome(cfUnavailable,
          "WSL clipboard path conversion is unavailable")))
      let original = snapshot.file.get.file
      let converted = convertPath(original.path)
      case converted.kind
      of ckImageFile:
        var reference = converted.file
        reference.uri = original.uri
        reference.nativeNormalized = false
        return ClipboardSnapshot(file: some(ClipboardOutcome(kind: ckImageFile,
          file: reference)))
      of ckFailure:
        return ClipboardSnapshot(file: some(converted))
      else:
        return ClipboardSnapshot(file: some(failedOutcome(cfMalformed,
          "WSL clipboard path conversion returned the wrong representation")))
    snapshot
  except CatchableError:
    failedSnapshot(cfRejected, "WSL clipboard read failed")

proc nativeWslClipboardBackend*(): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    wslClipboardSnapshot(runClipboardProcess, findClipboardExecutable,
      nativeWslPathConverter(runClipboardProcess, findClipboardExecutable),
      nativeLinuxClipboardBackend(), allowInterop = not wslInteropDisabled())

proc wslClipboardAvailable*(): bool =
  not wslInteropDisabled() and
    (findExe("powershell.exe").len > 0 or linuxClipboardAvailable())
