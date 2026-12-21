discard """
  action: run
  disabled: "win"
"""

import std/[base64, json, options, os, sequtils, strutils, unittest]
import threecode/[clipboard, pastedpaths]

# The backend is platform-selected in production. Including its parser here
# gives deterministic coverage on development hosts without pretending that
# this is native macOS validation.
when not defined(macosx):
  when defined(posix):
    from std/osproc import Process, close, errorHandle, outputHandle, peekExitCode,
      kill, processID, startProcess, poUsePath
    include threecode/clipboard_process
  include threecode/clipboard_macos
when defined(macosx):
  import std/[monotimes, posix, times]

  suite "macOS native bounded subprocess adapter":
    test "direct arguments, output limits, timeout and child reaping":
      let dir = getTempDir() / ("imgpaste-task8-process " & $getCurrentProcessId())
      createDir(dir)
      defer: removeDir(dir)
      let log = dir / "arguments log"
      let helper = dir / "helper with spaces"
      writeFile(helper, "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"$CLIPBOARD_TEST_LOG\"\n")
      setFilePermissions(helper, {fpUserExec, fpUserWrite, fpUserRead})
      putEnv("CLIPBOARD_TEST_LOG", log)
      defer: delEnv("CLIPBOARD_TEST_LOG")
      let marker = "imgpaste-should-not-exist-" & $getCurrentProcessId()
      let argument = "path with spaces;$(touch " & marker & ") ' \" \\"
      var result = runClipboardProcess(helper, @["--type", argument],
        MaxClipboardTextBytes, 2_000)
      check result.kind == hprCompleted
      check result.exitCode == 0
      check readFile(log) == "--type\n" & argument & "\n"
      check not fileExists(dir / marker)

      let large = dir / "large"
      writeFile(large, "#!/bin/sh\nexec head -c 8192 /dev/zero\n")
      setFilePermissions(large, {fpUserExec, fpUserWrite, fpUserRead})
      result = runClipboardProcess(large, @[], 1024, 2_000)
      check result.kind == hprTooLarge

      let blocked = dir / "blocked"
      let pidFile = dir / "child pid"
      writeFile(blocked, "#!/bin/sh\necho $$ > \"" & pidFile & "\"\nexec sleep 30\n")
      setFilePermissions(blocked, {fpUserExec, fpUserWrite, fpUserRead})
      let started = getMonoTime()
      result = runClipboardProcess(blocked, @[], 1024, 100)
      check result.kind == hprTimeout
      check inMilliseconds(getMonoTime() - started) < 5_000
      let childPid = parseInt(readFile(pidFile).strip)
      var status: cint
      check waitpid(childPid.Pid, status, WNOHANG) == -1
      check errno == ECHILD

const
  PngBytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00binary\xffpayload\x00"

type
  HelperResult = object
    exitCode: int
    stdout: string
    stderr: string
    timeout: bool
    oversized: bool

  HelperCall = object
    executable: string
    args: seq[string]

  FakeHelpers = ref object
    calls: seq[HelperCall]
    results: seq[HelperResult]

proc reply(exitCode = 0; stdout = ""; stderr = ""): HelperResult =
  HelperResult(exitCode: exitCode, stdout: stdout, stderr: stderr)

proc runFake(script: FakeHelpers; executable: string; args: seq[string];
    maxOutputBytes: int; timeoutMs: int): HelperProcessResult {.gcsafe, raises: [].} =
  script.calls.add HelperCall(executable: executable, args: args)
  if script.results.len == 0:
    return HelperProcessResult(kind: hprUnavailable)
  let next = script.results[0]
  script.results.delete(0)
  if next.timeout:
    return HelperProcessResult(kind: hprTimeout)
  if next.oversized or next.stdout.len > maxOutputBytes:
    return HelperProcessResult(kind: hprTooLarge)
  HelperProcessResult(kind: hprCompleted, exitCode: next.exitCode,
    output: next.stdout, error: next.stderr)

proc fakeRunner(script: FakeHelpers): ClipboardProcessRunner =
  result = proc(executable: string; args: seq[string]; maxOutputBytes: int;
      timeoutMs: int): HelperProcessResult {.closure, gcsafe, raises: [].} =
    runFake(script, executable, args, maxOutputBytes, timeoutMs)

proc fakeFinder(script: FakeHelpers; missing = ""): ClipboardExecutableFinder =
  result = proc(name: string): string {.closure, gcsafe, raises: [].} =
    if name == missing: "" else: "/fake/" & name

proc fakeSnapshot(script: FakeHelpers; allowPngPaste = true;
    missing = ""): ClipboardSnapshot =
  macosClipboardSnapshot(fakeRunner(script), fakeFinder(script, missing),
    allowPngPaste)

proc fakeBackend(script: FakeHelpers; allowPngPaste = true): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    fakeSnapshot(script, allowPngPaste)

type FixedSnapshot = ref object
  value: ClipboardSnapshot

proc fixedBackend(fixed: FixedSnapshot): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    fixed.value

proc metadata(types: seq[string] = @[]; files: seq[string] = @[];
    fileUrl = ""; normalizedFileUrl = ""; fileUrlPath = "";
    text: JsonNode = newJNull(); imageType = ""; changeCount = 1): string =
  $(%*{
    "types": types,
    "files": files,
    "fileUrl": fileUrl,
    "normalizedFileUrl": normalizedFileUrl,
    "fileUrlPath": fileUrlPath,
    "text": text,
    "imageType": imageType,
    "changeCount": changeCount
  })

proc wrongImageTypeMetadata(): string =
  $(%*{
    "types": [], "files": [], "fileUrl": "", "normalizedFileUrl": "",
    "fileUrlPath": "", "text": nil, "imageType": 42, "changeCount": 1
  })

suite "macOS native pasteboard metadata and image acquisition":
  test "a raw PNG image wins and uses native AppKit without temporary files":
    let image = base64.encode(PngBytes)
    let script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.png"], imageType = "public.png")),
      reply(stdout = image)])
    let snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.image.get.kind == ckImage
    check snapshot.image.get.image.data == PngBytes
    check snapshot.image.get.image.mimeType == "image/png"
    check snapshot.file.isNone
    check snapshot.text.isNone
    check script.calls.len == 2
    check script.calls[0].executable == "/fake/osascript"
    check script.calls[0].args[0 ..< 2] == @["-l", "JavaScript"]
    check script.calls[0].args.contains(MacOsMetadataMode)
    check script.calls[1].args[^1] == "public.png"
    check MacOsImageMode notin script.calls[1].args
    check script.calls.allIt(not it.args.anyIt(it.contains("tmp") or it.contains("mktemp")))

  test "pngpaste acceleration uses binary stdout and requires no JXA image conversion":
    let script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.tiff"], imageType = "public.tiff")),
      reply(stdout = PngBytes)])
    let snapshot = fakeSnapshot(script)
    check snapshot.image.get.image.data == PngBytes
    check snapshot.image.get.image.mimeType == "image/png"
    check script.calls.len == 2
    check script.calls[1].executable == "/fake/pngpaste"
    check script.calls[1].args == @["-"]

  test "native TIFF screenshots are converted to PNG by AppKit":
    let script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.tiff"], imageType = "public.tiff")),
      reply(stdout = base64.encode(PngBytes))])
    let snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.image.get.image.data == PngBytes
    check snapshot.image.get.image.mimeType == "image/png"
    check script.calls.len == 2
    check script.calls[1].args[^1] == "public.tiff"
    check MacOsConvertPngMode notin script.calls[1].args

  test "JPEG GIF WebP and BMP representations retain their actual MIME type":
    for (uti, mime) in [("public.jpeg", "image/jpeg"),
        ("public.gif", "image/gif"), ("public.webp", "image/webp"),
        ("public.bmp", "image/bmp"), ("com.microsoft.bmp", "image/bmp")]:
      let script = FakeHelpers(results: @[
        reply(stdout = metadata(types = @[uti], imageType = uti)),
        reply(stdout = base64.encode(PngBytes))])
      let snapshot = fakeSnapshot(script, allowPngPaste = false)
      check snapshot.image.get.image.mimeType == mime

  test "empty native clipboard is empty and performs no image request":
    let script = FakeHelpers(results: @[reply(stdout = metadata(changeCount = 0))])
    let snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.isNone
    check snapshot.image.isNone
    check snapshot.file.isNone
    check snapshot.text.isNone
    check script.calls.len == 1

  test "ordinary multiline Unicode text preserves exact bytes and empty text stays text":
    for text in ["first line\nsecond ✓ line\n", "", "literal √ and [Image #1]"]:
      let script = FakeHelpers(results: @[
        reply(stdout = metadata(types = @["public.utf8-plain-text"], text = %text))])
      let snapshot = fakeSnapshot(script, allowPngPaste = false)
      check snapshot.text.get.kind == ckText
      check snapshot.text.get.text == text
      check script.calls.len == 1
      check acquireClipboard(fixedBackend(FixedSnapshot(value: snapshot))).kind == ckText

suite "macOS Finder file references":
  test "one Finder file preserves Unicode spaces quotes backslashes and URI":
    let path = "/tmp/✓ image #1 'quoted' \\ name.png"
    let uri = "file:///tmp/%E2%9C%93%20image%20%231%20'quoted'%20%5C%20name.png"
    let script = FakeHelpers(results: @[reply(stdout = metadata(
      types = @["NSFilenamesPboardType", "public.file-url", "public.tiff"],
      files = @[path], fileUrl = uri, normalizedFileUrl = uri, fileUrlPath = path,
      text = %"icon name", imageType = "public.tiff"))])
    let snapshot = fakeSnapshot(script)
    check snapshot.image.isNone
    check snapshot.file.get.kind == ckImageFile
    check snapshot.file.get.file.path == path
    check snapshot.file.get.file.uri == uri
    check snapshot.text.isNone
    check script.calls.len == 1

  test "file reference wins over Finder thumbnail and basename text":
    let script = FakeHelpers(results: @[reply(stdout = metadata(
      types = @["NSFilenamesPboardType", "public.png"],
      files = @["/tmp/copied.png"], fileUrl = "file:///tmp/copied.png",
      normalizedFileUrl = "file:///tmp/copied.png", fileUrlPath = "/tmp/copied.png",
      text = %"copied.png", imageType = "public.png"))])
    let snapshot = fakeSnapshot(script)
    check snapshot.image.isNone
    check snapshot.file.get.file.path == "/tmp/copied.png"
    check snapshot.text.isNone
    check script.calls.len == 1

  test "a URL-only file reference preserves its native decoded path":
    let path = "/tmp/url only ✓.png"
    let uri = "file:///tmp/url%20only%20%E2%9C%93.png"
    let script = FakeHelpers(results: @[reply(stdout = metadata(
      files = @[], fileUrl = uri, normalizedFileUrl = uri, fileUrlPath = path,
      text = %"url only ✓.png"))])
    let snapshot = fakeSnapshot(script)
    check snapshot.image.isNone
    check snapshot.file.get.kind == ckImageFile
    check snapshot.file.get.file.path == path
    check snapshot.file.get.file.uri == uri

  test "native normalization still rejects remote and non-file URL components":
    for uri in ["file://remotehost/tmp/image.png",
        "file:///tmp/image.png?query=yes", "file:///tmp/image.png#fragment",
        "https://example.test/image.png"]:
      let script = FakeHelpers(results: @[reply(stdout = metadata(
        files = @["/tmp/image.png"], fileUrl = uri, normalizedFileUrl = "",
        fileUrlPath = "", text = %"must not appear"))])
      let snapshot = fakeSnapshot(script)
      check snapshot.file.get.kind == ckFailure
      check snapshot.file.get.failure.kind == cfMalformed
      check snapshot.text.isNone

  test "multiple Finder files and disagreeing file URI fail closed":
    var script = FakeHelpers(results: @[reply(stdout = metadata(
      files = @["/tmp/one.png", "/tmp/two.png"],
      fileUrl = "file:///tmp/one.png", normalizedFileUrl = "", fileUrlPath = "",
      text = %"one.png"))])
    var snapshot = fakeSnapshot(script)
    check snapshot.file.get.kind == ckFailure
    check snapshot.file.get.failure.kind == cfMalformed
    check snapshot.text.isNone

    script = FakeHelpers(results: @[reply(stdout = metadata(
      files = @["/tmp/one.png"], fileUrl = "file:///tmp/two.png",
      normalizedFileUrl = "file:///tmp/one.png", fileUrlPath = "/tmp/one.png",
      text = %"must not become fallback"))])
    snapshot = fakeSnapshot(script)
    check snapshot.file.get.kind == ckFailure
    check snapshot.file.get.failure.kind == cfMalformed

  test "a real file reference is checked by acquisition rather than trusted as an image":
    let dir = getTempDir() / ("imgpaste-task8-mac file ✓ " & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    let path = dir / "copied image.png"
    writeFile(path, PngBytes)
    let uri = "file://" & path.replace(" ", "%20").replace("✓", "%E2%9C%93")
    let script = FakeHelpers(results: @[reply(stdout = metadata(
      files = @[path], fileUrl = uri, normalizedFileUrl = uri, fileUrlPath = path))])
    let outcome = acquireClipboard(fakeBackend(script), platform = pppPosix)
    check outcome.kind == ckImageFile
    check outcome.file.path == path
    check outcome.file.nativeNormalized

    removeFile(path)
    let missingScript = FakeHelpers(results: @[reply(stdout = metadata(
      files = @[path], fileUrl = uri, normalizedFileUrl = uri, fileUrlPath = path))])
    let missing = acquireClipboard(fakeBackend(missingScript), platform = pppPosix)
    check missing.kind == ckFailure
    check missing.failure.kind == cfRejected

suite "macOS malformed unavailable and bounded failures":
  test "invalid JSON wrong shapes and invalid base64 fail closed":
    for payload in ["not json", "[]", wrongImageTypeMetadata(),
        metadata(types = @["public.png"], imageType = "public.png")]:
      let results = if payload.contains("public.png"):
        @[reply(stdout = payload), reply(stdout = "%%%not-base64%%%")]
      else:
        @[reply(stdout = payload)]
      let script = FakeHelpers(results: results)
      let snapshot = fakeSnapshot(script, allowPngPaste = false)
      check snapshot.failure.isSome or snapshot.image.get.kind == ckFailure
      if snapshot.image.isSome:
        check snapshot.image.get.failure.kind == cfMalformed
        check snapshot.text.isNone

  test "missing osascript timeout oversize and nonzero exits remain explicit":
    let missing = FakeHelpers()
    var snapshot = macosClipboardSnapshot(fakeRunner(missing),
      proc(_: string): string {.closure, gcsafe, raises: [].} = "", false)
    check snapshot.failure.get.kind == cfUnavailable
    check missing.calls.len == 0

    var script = FakeHelpers(results: @[HelperResult(timeout: true)])
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.get.kind == cfTimeout

    script = FakeHelpers(results: @[HelperResult(oversized: true)])
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.get.kind == cfMalformed

    script = FakeHelpers(results: @[reply(exitCode = 1, stderr = "pasteboard denied")])
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.get.kind == cfRejected

  test "an offered image that disappears or fails never becomes stale text":
    let script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.png"], imageType = "public.png",
        text = %"must not appear")),
      HelperResult(exitCode: 1, stderr: "owner changed")])
    let snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfRejected
    check snapshot.text.isNone
    check script.calls.len == 2

  test "image and text transport limits include base64 expansion before decode":
    var script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.png"], imageType = "public.png")),
      HelperResult(oversized: true)])
    var snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.image.get.failure.kind == cfMalformed

    script = FakeHelpers(results: @[
      reply(stdout = metadata(types = @["public.png"], imageType = "public.png")),
      reply(stdout = newString(MaxMacOsImageTransportBytes + 1))])
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.image.get.failure.kind == cfMalformed

    script = FakeHelpers(results: @[reply(stdout = newString(MaxMacOsMetadataBytes + 1))])
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.get.kind == cfMalformed

  test "decoded text retains the 512 KiB contract despite JSON transport expansion":
    let script = FakeHelpers(results: @[reply(stdout = metadata(
      text = %"\"".repeat(MaxClipboardTextBytes)))])
    let snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.text.get.kind == ckText
    check snapshot.text.get.text.len == MaxClipboardTextBytes

    let oversized = FakeHelpers(results: @[reply(stdout = metadata(
      text = %"\"".repeat(MaxClipboardTextBytes + 1)))])
    let rejected = fakeSnapshot(oversized, allowPngPaste = false)
    check rejected.failure.get.kind == cfMalformed

  test "native image conversion enforces pixel and decoded-byte bounds":
    check macosBase64DecodedSizeValid(base64.encode(PngBytes), MaxClipboardImageBytes)
    check not macosBase64DecodedSizeValid(newString(MaxMacOsImageTransportBytes), MaxClipboardImageBytes)

  test "successive reads never cache an earlier clipboard generation":
    let script = FakeHelpers(results: @[
      reply(stdout = metadata(text = %"old text")),
      reply(stdout = metadata()),
      reply(stdout = metadata(text = %"new ✓ text"))])
    var snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.text.get.text == "old text"
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.failure.isNone and snapshot.text.isNone
    snapshot = fakeSnapshot(script, allowPngPaste = false)
    check snapshot.text.get.text == "new ✓ text"
    check script.calls.len == 3
