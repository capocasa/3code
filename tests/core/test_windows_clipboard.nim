discard """
  action: run
"""

import std/[base64, options, os, strutils, unicode, unittest]
import threecode/[clipboard, pastedpaths]

when defined(windows) and isMainModule:
  # Dispatch before unittest's module initialization runs any suite in a child.
  if paramCount() > 0 and paramStr(1) == "clipboard-process-helper":
    case paramStr(2)
    of "arguments":
      writeFile(paramStr(3), paramStr(4))
    of "large":
      stdout.write newString(8192)
      stdout.flushFile()
    of "verbose":
      stderr.write newString(65536)
      stderr.flushFile()
      stdout.write "done"
      stdout.flushFile()
    of "early-close":
      stdout.write "done"
      stdout.flushFile()
      stdout.close()
      stderr.close()
      sleep(50)
    of "blocked":
      writeFile(paramStr(3), $getCurrentProcessId())
      sleep(30_000)
    else:
      quit(2)
    quit(0)

# Include the platform parser on development hosts. Production includes these
# files from clipboard.nim; this is deterministic coverage, not native proof.
when not defined(windows):
  when defined(posix):
    from std/osproc import Process, close, errorHandle, outputHandle, peekExitCode,
      kill, processID, startProcess, poUsePath
    include threecode/clipboard_process
  include threecode/clipboard_windows
when defined(linux):
  include threecode/clipboard_wsl

const
  PngBytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00binary\xffpayload\x00"

type
  HelperResult = object
    exitCode: int
    stdout: string
    stderr: string
    timeout: bool
    oversized: bool
    unavailable: bool
    started: bool

  HelperCall = object
    executable: string
    args: seq[string]
    maxOutputBytes: int
    timeoutMs: int

  FakeHelpers = ref object
    calls: seq[HelperCall]
    results: seq[HelperResult]

proc reply(exitCode = 0; stdout = ""; stderr = ""): HelperResult =
  HelperResult(exitCode: exitCode, stdout: stdout, stderr: stderr)

proc runFake(script: FakeHelpers; executable: string; args: seq[string];
    maxOutputBytes: int; timeoutMs: int): HelperProcessResult {.gcsafe, raises: [].} =
  script.calls.add HelperCall(executable: executable, args: args,
    maxOutputBytes: maxOutputBytes, timeoutMs: timeoutMs)
  if script.results.len == 0:
    return HelperProcessResult(kind: hprUnavailable)
  let next = script.results[0]
  script.results.delete(0)
  if next.unavailable:
    return HelperProcessResult(started: next.started, kind: hprUnavailable)
  if next.timeout:
    return HelperProcessResult(started: true, kind: hprTimeout)
  if next.oversized or next.stdout.len > maxOutputBytes:
    return HelperProcessResult(started: true, kind: hprTooLarge)
  HelperProcessResult(started: true, kind: hprCompleted, exitCode: next.exitCode,
    output: next.stdout, error: next.stderr)

proc fakeRunner(script: FakeHelpers): ClipboardProcessRunner =
  result = proc(executable: string; args: seq[string]; maxOutputBytes: int;
      timeoutMs: int): HelperProcessResult {.closure, gcsafe, raises: [].} =
    runFake(script, executable, args, maxOutputBytes, timeoutMs)

proc fakeFinder(script: FakeHelpers; missing = ""): ClipboardExecutableFinder =
  result = proc(name: string): string {.closure, gcsafe, raises: [].} =
    if name == missing: "" else: "/fake/" & name

proc fakeSnapshot(script: FakeHelpers; missing = ""): ClipboardSnapshot =
  windowsClipboardSnapshot(fakeRunner(script), fakeFinder(script, missing))

proc fakeBackend(script: FakeHelpers): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    fakeSnapshot(script)

proc u32le(value: int): string =
  let v = value.uint32
  result = newString(4)
  for i in 0 ..< 4:
    result[i] = chr((v shr (i * 8)) and 0xff'u32)

proc field(value: string): string =
  u32le(value.len) & value

proc emptyFrame(): string =
  WindowsClipboardMagic & "\x01"

proc imageFrame(data = PngBytes; mime = "image/png"): string =
  WindowsClipboardMagic & "\x02" & field(mime) & field(data)

proc fileFrame(path: string; uri = ""; nativeNormalized = false): string =
  WindowsClipboardMagic & "\x03" & field(path) & field(uri) &
    (if nativeNormalized: "\x01" else: "\x00")

proc textFrame(text: string): string =
  WindowsClipboardMagic & "\x04" & field(text)

type
  FixedSnapshot = ref object
    value: ClipboardSnapshot

proc fixedBackend(fixed: FixedSnapshot): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    fixed.value

type
  ProbeScript = ref object
    paths: seq[string]
    kind: PastedPathFileKind

proc probe(script: ProbeScript): PastedPathProbe =
  result = proc(path: string): PastedPathFileKind {.closure, gcsafe, raises: [].} =
    script.paths.add path
    script.kind

proc regularProbe(): (PastedPathProbe, ProbeScript) =
  let script = ProbeScript(kind: ppfRegularFile)
  (probe(script), script)

suite "Windows binary clipboard transport":
  test "bitmap PNG bytes are binary-safe and PowerShell is bounded STA encoded-command":
    let script = FakeHelpers(results: @[reply(stdout = imageFrame())])
    let snapshot = fakeSnapshot(script)
    check snapshot.failure.isNone
    check snapshot.image.get.kind == ckImage
    check snapshot.image.get.image.data == PngBytes
    check snapshot.image.get.image.mimeType == "image/png"
    check snapshot.file.isNone
    check snapshot.text.isNone
    check script.calls.len == 1
    let call = script.calls[0]
    check call.executable == "/fake/powershell.exe"
    check call.args.contains("-NoProfile")
    check call.args.contains("-NonInteractive")
    check call.args.contains("-STA")
    check call.args.contains("-EncodedCommand")
    check call.maxOutputBytes == MaxWindowsClipboardTransportBytes
    check call.timeoutMs == WindowsClipboardTimeoutMs
    let encoded = call.args[^1]
    var utf16 = base64.decode(encoded)
    check utf16.len mod 2 == 0
    var decoded = ""
    for i in countup(0, utf16.len - 1, 2):
      check utf16[i + 1] == '\x00'
      decoded.add utf16[i]
    check decoded == WindowsClipboardScript
    check "DeviceIndependentBitmap" in decoded
    check "ImageFormat]::Png" in decoded
    check "40_000_000" in decoded or "40000000" in decoded
    check "Invoke-Expression" notin decoded
    check "New-TemporaryFile" notin decoded

  test "one Unicode file-drop path retains spaces quotes and metacharacters as data":
    let path = "C:\\Users\\Carlo\\✓ image #1 'quoted' $(not-run).png"
    let script = FakeHelpers(results: @[reply(stdout = fileFrame(path))])
    let snapshot = fakeSnapshot(script)
    check snapshot.file.get.kind == ckImageFile
    check snapshot.file.get.file.path == path
    check snapshot.file.get.file.uri.len == 0
    check not snapshot.file.get.file.nativeNormalized
    check snapshot.image.isNone
    check snapshot.text.isNone
    check PngBytes notin script.calls[0].args[^1]
    check path notin script.calls[0].args[^1]
    let (fileProbe, paths) = regularProbe()
    let outcome = acquireClipboard(fixedBackend(FixedSnapshot(value: snapshot)),
      fileProbe, pppWindows)
    check outcome.kind == ckImageFile
    check outcome.file.path == path
    check paths.paths == @[path]

  test "empty clipboard and exact Unicode multiline or empty text stay distinct":
    var script = FakeHelpers(results: @[reply(stdout = emptyFrame())])
    var snapshot = fakeSnapshot(script)
    check snapshot.failure.isNone
    check snapshot.image.isNone and snapshot.file.isNone and snapshot.text.isNone
    check acquireClipboard(fixedBackend(FixedSnapshot(value: snapshot))).kind == ckEmpty

    for text in ["first line\r\nsecond ✓ line\nthird √ [Image #1]", ""]:
      script = FakeHelpers(results: @[reply(stdout = textFrame(text))])
      snapshot = fakeSnapshot(script)
      check snapshot.text.get.kind == ckText
      check snapshot.text.get.text == text
      check acquireClipboard(fixedBackend(FixedSnapshot(value: snapshot))).kind == ckText

  test "malformed frames and invalid UTF-8 fail closed":
    let frames = [
      "not a clipboard frame",
      WindowsClipboardMagic,
      WindowsClipboardMagic & "\x7f",
      WindowsClipboardMagic & "\x02" & field("image/png") & u32le(100) & "short",
      imageFrame() & "trailing",
      textFrame("\xc0\xaf"),
      WindowsClipboardMagic & "\x03" & field("C:\\image.png") & field("") & "\x02"
    ]
    for frame in frames:
      let script = FakeHelpers(results: @[reply(stdout = frame)])
      let snapshot = fakeSnapshot(script)
      check snapshot.failure.isSome
      check snapshot.failure.get.kind == cfMalformed
      check snapshot.image.isNone and snapshot.file.isNone and snapshot.text.isNone

  test "missing helper timeout oversize and rejected reads remain explicit":
    let missing = FakeHelpers()
    var snapshot = windowsClipboardSnapshot(fakeRunner(missing),
      proc(_: string): string {.closure, gcsafe, raises: [].} = "")
    check snapshot.failure.get.kind == cfUnavailable
    check missing.calls.len == 0

    var script = FakeHelpers(results: @[HelperResult(timeout: true)])
    snapshot = fakeSnapshot(script)
    check snapshot.failure.get.kind == cfTimeout

    script = FakeHelpers(results: @[HelperResult(oversized: true)])
    snapshot = fakeSnapshot(script)
    check snapshot.failure.get.kind == cfMalformed

    script = FakeHelpers(results: @[reply(exitCode = 1, stdout = textFrame("stale"),
      stderr = "clipboard denied")])
    snapshot = fakeSnapshot(script)
    check snapshot.failure.get.kind == cfRejected
    check snapshot.text.isNone

  test "successive reads never return an earlier clipboard generation":
    let script = FakeHelpers(results: @[
      reply(stdout = textFrame("old text")), reply(stdout = emptyFrame()),
      reply(stdout = textFrame("new ✓ text"))])
    check fakeSnapshot(script).text.get.text == "old text"
    let empty = fakeSnapshot(script)
    check empty.failure.isNone and empty.text.isNone
    check fakeSnapshot(script).text.get.text == "new ✓ text"

when defined(linux):
  type
    FallbackState = ref object
      calls: int
      snapshot: ClipboardSnapshot

  proc fallback(state: FallbackState): ClipboardBackend =
    result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
      inc state.calls
      state.snapshot

  type
    ConverterState = ref object
      paths: seq[string]
      outcome: ClipboardOutcome

  proc pathConverter(state: ConverterState): WslPathConverter =
    result = proc(path: string): ClipboardOutcome {.closure, gcsafe, raises: [].} =
      state.paths.add path
      state.outcome

  proc converted(path: string): ClipboardOutcome =
    ClipboardOutcome(kind: ckImageFile, file: ClipboardFileReference(path: path))

  proc conversionFailure(kind: ClipboardFailureKind): ClipboardOutcome =
    ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
      kind: kind, message: "simulated conversion failure"))

  proc wslSnapshot(script: FakeHelpers; convert: WslPathConverter;
      linux: ClipboardBackend; allowInterop = true): ClipboardSnapshot =
    wslClipboardSnapshot(fakeRunner(script), fakeFinder(script), convert, linux,
      allowInterop)

  suite "WSL2 interoperability and path conversion":
    test "documented interop disablement is recognized without treating unset WSL_INTEROP as disabled":
      check not wslInteropDisabled("enabled\n", "", "")
      check wslInteropDisabled("disabled\n", "", "")
      check wslInteropDisabled("", "[interop]\nenabled=false\n", "")
      check not wslInteropDisabled("", "[automount]\nenabled=false\n", "")
      check not wslInteropDisabled("", "[interop]\nenabled=true\n", "")
      check wslInteropDisabled("enabled\n", "", "true")

    test "a Windows file-drop path is converted before the POSIX filesystem probe":
      let windowsPath = "C:\\Users\\Carlo\\✓ image #1.png"
      let posixPath = "/mnt/c/Users/Carlo/✓ image #1.png"
      let script = FakeHelpers(results: @[reply(stdout = fileFrame(windowsPath))])
      let convertState = ConverterState(outcome: converted(posixPath))
      let linuxState = FallbackState(snapshot: ClipboardSnapshot(
        text: some(ClipboardOutcome(kind: ckText, text: "wrong generation"))))
      let snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
      check snapshot.file.get.kind == ckImageFile
      check snapshot.file.get.file.path == posixPath
      check snapshot.file.get.file.uri.len == 0
      check convertState.paths == @[windowsPath]
      check linuxState.calls == 0
      let (fileProbe, paths) = regularProbe()
      let outcome = acquireClipboard(fixedBackend(FixedSnapshot(value: snapshot)),
        fileProbe, pppPosix)
      check outcome.kind == ckImageFile
      check outcome.file.path == posixPath
      check paths.paths == @[posixPath]

    test "image and text passes through without path conversion or Linux fallback":
      for frame in [imageFrame(), textFrame("windows text ✓")]:
        let script = FakeHelpers(results: @[reply(stdout = frame)])
        let convertState = ConverterState(outcome: conversionFailure(cfRejected))
        let linuxState = FallbackState(snapshot: ClipboardSnapshot(
          text: some(ClipboardOutcome(kind: ckText, text: "wrong generation"))))
        let snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
        check snapshot.failure.isNone
        check convertState.paths.len == 0
        check linuxState.calls == 0
        if frame[WindowsClipboardMagic.len] == '\x02':
          check snapshot.image.get.image.data == PngBytes
        else:
          check snapshot.text.get.text == "windows text ✓"

    test "disabled or unavailable interop recovers through the Linux clipboard":
      let linuxState = FallbackState(snapshot: ClipboardSnapshot(
        text: some(ClipboardOutcome(kind: ckText, text: "linux current text"))))
      let convertState = ConverterState(outcome: converted("/unused"))
      let script = FakeHelpers()
      var snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState),
        allowInterop = false)
      check snapshot.text.get.text == "linux current text"
      check script.calls.len == 0
      check linuxState.calls == 1

      script.results = @[]
      snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
      check snapshot.text.get.text == "linux current text"
      check linuxState.calls == 2

      script.results = @[reply(stdout = imageFrame())]
      snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
      check snapshot.image.get.image.data == PngBytes
      check linuxState.calls == 2

    test "a started helper with an I/O failure never falls back to Linux":
      let script = FakeHelpers(results: @[HelperResult(unavailable: true, started: true)])
      let convertState = ConverterState(outcome: converted("/unused"))
      let linuxState = FallbackState(snapshot: ClipboardSnapshot(
        text: some(ClipboardOutcome(kind: ckText, text: "must not appear"))))
      let snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
      check snapshot.failure.get.kind == cfUnavailable
      check snapshot.text.isNone
      check linuxState.calls == 0

    test "timeout malformed and rejected Windows reads never mix in a Linux generation":
      for result in [HelperResult(timeout: true), HelperResult(oversized: true),
          reply(exitCode = 1, stderr = "clipboard read failed"),
          reply(stdout = "bad frame")]:
        let script = FakeHelpers(results: @[result])
        let convertState = ConverterState(outcome: converted("/unused"))
        let linuxState = FallbackState(snapshot: ClipboardSnapshot(
          text: some(ClipboardOutcome(kind: ckText, text: "must not appear"))))
        let snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
        check snapshot.failure.isSome
        check snapshot.text.isNone
        check linuxState.calls == 0

    test "file conversion failure stays attached to the explicit file offer":
      let script = FakeHelpers(results: @[reply(
        stdout = fileFrame("C:\\Users\\Carlo\\image.png"))])
      let convertState = ConverterState(outcome: conversionFailure(cfUnavailable))
      let linuxState = FallbackState(snapshot: ClipboardSnapshot(
        text: some(ClipboardOutcome(kind: ckText, text: "must not appear"))))
      let snapshot = wslSnapshot(script, pathConverter(convertState), fallback(linuxState))
      check snapshot.failure.isNone
      check snapshot.file.get.kind == ckFailure
      check snapshot.file.get.failure.kind == cfUnavailable
      check snapshot.text.isNone
      check linuxState.calls == 0

    test "native wslpath conversion uses direct arguments and strict bounded output":
      let windowsPath = "C:\\Users\\Carlo\\✓ image.png"
      let posixPath = "/mnt/c/Users/Carlo/✓ image.png"
      let script = FakeHelpers(results: @[reply(stdout = posixPath & "\n")])
      let convertPath = nativeWslPathConverter(fakeRunner(script), fakeFinder(script))
      var outcome = convertPath(windowsPath)
      check outcome.kind == ckImageFile
      check outcome.file.path == posixPath
      check script.calls.len == 1
      check script.calls[0].executable == "/fake/wslpath"
      check script.calls[0].args == @["-a", "-u", windowsPath]
      check script.calls[0].maxOutputBytes == MaxPastedPathBytes + 1
      check script.calls[0].timeoutMs == ClipboardHelperTimeoutMs

      for output in ["", "/mnt/c/two\nlines\n", newString(MaxPastedPathBytes + 1),
          "/mnt/c/\xc0\xaf\n"]:
        let bad = FakeHelpers(results: @[reply(stdout = output)])
        outcome = nativeWslPathConverter(fakeRunner(bad), fakeFinder(bad))(windowsPath)
        check outcome.kind == ckFailure
        check outcome.failure.kind == cfMalformed

      let missing = FakeHelpers()
      outcome = nativeWslPathConverter(fakeRunner(missing),
        proc(_: string): string {.closure, gcsafe, raises: [].} = "")(windowsPath)
      check outcome.kind == ckFailure
      check outcome.failure.kind == cfUnavailable

      let timeout = FakeHelpers(results: @[HelperResult(timeout: true)])
      outcome = nativeWslPathConverter(fakeRunner(timeout), fakeFinder(timeout))(windowsPath)
      check outcome.kind == ckFailure
      check outcome.failure.kind == cfTimeout

when defined(windows):
  import std/[monotimes, times]
  import std/winlean

  suite "Windows native bounded subprocess adapter":
    test "direct arguments output limits timeout and process cleanup":
      let dir = getTempDir() / ("imgpaste-task9-process-" & $getCurrentProcessId())
      createDir(dir)
      defer: removeDir(dir)
      let executable = getAppFilename()
      let log = dir / "arguments log.txt"
      let marker = dir / "must-not-exist"
      let argument = "path with spaces;$(touch " & marker & ") ' ✓ \" \\"
      var result = runClipboardProcess(executable,
        @["clipboard-process-helper", "arguments", log, argument],
        MaxClipboardTextBytes, 5_000)
      check result.kind == hprCompleted
      check result.exitCode == 0
      check readFile(log) == argument
      check not fileExists(marker)

      result = runClipboardProcess(executable,
        @["clipboard-process-helper", "large"], 1024, 5_000)
      check result.kind == hprTooLarge

      result = runClipboardProcess(executable,
        @["clipboard-process-helper", "verbose"], 1024, 5_000)
      check result.kind == hprCompleted
      check result.output == "done"
      check result.error.len == MaxClipboardErrorBytes

      result = runClipboardProcess(executable,
        @["clipboard-process-helper", "early-close"], 1024, 5_000)
      check result.kind == hprCompleted
      check result.exitCode == 0
      check result.output == "done"

      let pidFile = dir / "child pid.txt"
      let started = getMonoTime()
      result = runClipboardProcess(executable,
        @["clipboard-process-helper", "blocked", pidFile], 1024, 2_000)
      check result.kind == hprTimeout
      check inMilliseconds(getMonoTime() - started) < 6_000
      var attempts = 0
      while (not fileExists(pidFile) or readFile(pidFile).strip.len == 0) and attempts < 100:
        sleep(10)
        inc attempts
      check fileExists(pidFile)
      let childPid = parseInt(readFile(pidFile).strip)
      let processHandle = openProcess(SYNCHRONIZE or PROCESS_QUERY_LIMITED_INFORMATION,
        0, childPid.int32)
      if processHandle == 0:
        check true
      else:
        let waitResult = waitForSingleObject(processHandle, 2_000)
        check waitResult == WAIT_OBJECT_0
        discard closeHandle(processHandle)

