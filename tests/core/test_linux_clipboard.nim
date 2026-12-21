discard """
  action: run
  disabled: "win"
  disabled: "osx"
"""

import std/[monotimes, options, os, sequtils, strutils, times, unittest]
when defined(linux):
  import std/posix
import threecode/clipboard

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

proc findFake(script: FakeHelpers; name: string): string {.gcsafe, raises: [].} =
  "/fake/" & name

proc fakeRunner(script: FakeHelpers): ClipboardProcessRunner =
  result = proc(executable: string; args: seq[string]; maxOutputBytes: int;
      timeoutMs: int): HelperProcessResult {.closure, gcsafe, raises: [].} =
    runFake(script, executable, args, maxOutputBytes, timeoutMs)

proc fakeFinder(script: FakeHelpers; missing = ""): ClipboardExecutableFinder =
  result = proc(name: string): string {.closure, gcsafe, raises: [].} =
    if name == missing: "" else: findFake(script, name)

proc fakeSnapshot(script: FakeHelpers; allowWayland = true; allowX11 = true;
    allowXsel = true; missing = ""): ClipboardSnapshot =
  linuxClipboardSnapshot(fakeRunner(script), fakeFinder(script, missing),
    allowWayland, allowX11, allowXsel)

proc fakeBackend(script: FakeHelpers): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    fakeSnapshot(script)

proc reply(exitCode = 0; stdout = ""; stderr = ""): HelperResult =
  HelperResult(exitCode: exitCode, stdout: stdout, stderr: stderr)

suite "Linux clipboard helper process boundaries":
  test "Wayland image reads are binary-safe and use explicit PNG and no-newline arguments":
    let script = FakeHelpers(results: @[
      reply(stdout = "image/png\ntext/uri-list\ntext/plain;charset=utf-8\n"),
      reply(stdout = PngBytes)])
    let snapshot = fakeBackend(script)()
    check snapshot.failure.isNone
    check snapshot.image.isSome
    check snapshot.image.get.kind == ckImage
    check snapshot.image.get.image.data == PngBytes
    check snapshot.image.get.image.mimeType == "image/png"
    check script.calls.len == 2
    check script.calls[0].executable.endsWith("wl-paste")
    check script.calls[0].args == @["--no-newline", "--list-types"]
    check script.calls[1].args == @["--no-newline", "--type", "image/png"]
    check "--primary" notin script.calls[1].args
    check "-p" notin script.calls[1].args

  test "Wayland image has priority over file references and text from its type snapshot":
    let script = FakeHelpers(results: @[
      reply(stdout = "text/plain\nimage/png\ntext/uri-list\n"),
      reply(stdout = PngBytes)])
    let snapshot = fakeBackend(script)()
    check snapshot.image.get.image.data == PngBytes
    check snapshot.file.isNone
    check snapshot.text.isNone
    check script.calls.len == 2

  test "a standard URI-list file reference preserves spaces and takes priority over text":
    let uri = "file:///tmp/clipboard%20image%20%231.png"
    let script = FakeHelpers(results: @[
      reply(stdout = "text/uri-list\ntext/plain;charset=utf-8\n"),
      reply(stdout = "# copied in Files\r\n" & uri & "\r\n"),
      reply(stdout = uri & "\n")])
    let snapshot = fakeBackend(script)()
    check snapshot.image.isNone
    check snapshot.file.isSome
    check snapshot.file.get.kind == ckImageFile
    check snapshot.file.get.file.path == "/tmp/clipboard image #1.png"
    check snapshot.file.get.file.uri == uri
    check snapshot.text.isNone
    check script.calls.len == 2
    check script.calls[1].args == @["--no-newline", "--type", "text/uri-list"]

  test "URI-list comments, CRLF, localhost and literal plus signs are handled":
    let cases = [
      ("file:///tmp/a%20b.png\r\n", "/tmp/a b.png"),
      ("# comment\nfile://localhost/tmp/a+b.png\n", "/tmp/a+b.png"),
      ("\n\r\nfile:///tmp/%E2%9C%93.png\r\n", "/tmp/✓.png")]
    for (payload, expected) in cases:
      let script = FakeHelpers(results: @[
        reply(stdout = "text/uri-list\n"), reply(stdout = payload)])
      let snapshot = fakeBackend(script)()
      check snapshot.file.get.kind == ckImageFile
      check snapshot.file.get.file.path == expected

  test "empty URI-lists fall through to text while malformed and multiple entries fail closed":
    for payload in ["", "# only a comment\r\n"]:
      let script = FakeHelpers(results: @[
        reply(stdout = "text/uri-list\ntext/plain\n"), reply(stdout = payload),
        reply(stdout = "ordinary fallback")])
      let snapshot = fakeBackend(script)()
      check snapshot.file.get.kind == ckEmpty
      check snapshot.text.get.text == "ordinary fallback"
      check script.calls.len == 3

    let payloads = [
      "file://remotehost/tmp/image.png\n",
      "https://example.test/image.png\n",
      "file:///tmp/bad%ZZ.png\n",
      "file:///tmp/one.png\nfile:///tmp/two.png\n",
      "/tmp/not-a-uri.png\n"]
    for payload in payloads:
      let script = FakeHelpers(results: @[
        reply(stdout = "text/uri-list\ntext/plain\n"), reply(stdout = payload)])
      let snapshot = fakeBackend(script)()
      check snapshot.file.get.kind == ckFailure
      check snapshot.file.get.failure.kind == cfMalformed
      check snapshot.text.isNone
      check script.calls.len == 2

  test "an empty Wayland URI offer still reaches current text":
    let script = FakeHelpers(results: @[
      reply(stdout = "text/uri-list\ntext/plain\n"),
      HelperResult(exitCode: 1, stderr: "Nothing is copied\n"),
      reply(stdout = "current text")])
    let snapshot = fakeBackend(script)()
    check snapshot.file.get.kind == ckEmpty
    check snapshot.text.get.text == "current text"
    check script.calls.len == 3

  test "ordinary Wayland text preserves empty text, newlines and Unicode":
    for text in ["", "first line\nsecond ✓ line\n", "literal [Image #1]"]:
      let script = FakeHelpers(results: @[
        reply(stdout = "text/plain;charset=utf-8\n"), reply(stdout = text)])
      let snapshot = fakeBackend(script)()
      check snapshot.image.isNone
      check snapshot.file.isNone
      check snapshot.text.get.kind == ckText
      check snapshot.text.get.text == text
      check script.calls[1].args == @[
        "--no-newline", "--type", "text/plain;charset=utf-8"]

  test "unsupported Wayland offerings produce an explicit empty snapshot":
    let script = FakeHelpers(results: @[reply(stdout = "application/x-custom\n")])
    let snapshot = fakeBackend(script)()
    check snapshot.failure.isNone
    check snapshot.image.isNone
    check snapshot.file.isNone
    check snapshot.text.isNone

  test "X11 fallback reads CLIPBOARD TARGETS, PNG, URI-list and UTF8 text without PRIMARY":
    let uri = "file:///tmp/x11%20image.png"
    let script = FakeHelpers(results: @[
      reply(stdout = "TARGETS\nimage/png\ntext/uri-list\nUTF8_STRING\n"),
      reply(stdout = PngBytes)])
    var snapshot = fakeSnapshot(script, allowWayland = false, allowX11 = true)
    check snapshot.image.get.image.data == PngBytes
    check script.calls[0].executable.endsWith("xclip")
    check script.calls[0].args == @[
      "-selection", "clipboard", "-target", "TARGETS", "-out"]
    check script.calls[1].args == @[
      "-selection", "clipboard", "-target", "image/png", "-out"]
    check "primary" notin script.calls[0].args
    check "primary" notin script.calls[1].args

    script.results = @[
      reply(stdout = "TARGETS\ntext/uri-list\nUTF8_STRING\n"),
      reply(stdout = uri & "\n"), reply(stdout = "fallback text")]
    script.calls.setLen(0)
    snapshot = fakeSnapshot(script, allowWayland = false, allowX11 = true)
    check snapshot.file.get.file.path == "/tmp/x11 image.png"
    check snapshot.text.isNone
    check script.calls.len == 2
    check script.calls[1].args == @[
      "-selection", "clipboard", "-target", "text/uri-list", "-out"]

    script.results = @[
      reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "fallback text")]
    script.calls.setLen(0)
    snapshot = fakeSnapshot(script, allowWayland = false, allowX11 = true)
    check snapshot.text.get.text == "fallback text"
    check script.calls[1].args == @[
      "-selection", "clipboard", "-target", "UTF8_STRING", "-out"]

  test "X11 probes older owners without TARGETS and treats an unowned selection as empty":
    let missing = HelperResult(exitCode: 1,
      stderr: "Error: target image/png not available")
    let script = FakeHelpers(results: @[
      HelperResult(exitCode: 1, stderr: "Error: target TARGETS not available"),
      missing, missing, missing, missing, missing,
      HelperResult(exitCode: 1, stderr: "Error: target text/uri-list not available"),
      HelperResult(exitCode: 1, stderr: "Error: target UTF8_STRING not available"),
      reply(stdout = "legacy owner text")])
    let snapshot = fakeSnapshot(script, allowWayland = false, allowXsel = false)
    check snapshot.text.get.text == "legacy owner text"
    check script.calls.len == 9
    check script.calls.allIt(it.executable.endsWith("xclip"))
    check script.calls.allIt("clipboard" in it.args)
    check script.calls.allIt("primary" notin it.args)

    script.results = @[
      HelperResult(exitCode: 1, stderr: "Error: target TARGETS not available")]
    for target in ["image/png", "image/jpeg", "image/gif", "image/webp", "image/bmp",
        "text/uri-list", "UTF8_STRING", "text/plain;charset=utf-8", "text/plain",
        "STRING", "TEXT"]:
      script.results.add HelperResult(exitCode: 1,
        stderr: "Error: target " & target & " not available")
    script.calls.setLen(0)
    let empty = fakeSnapshot(script, allowWayland = false, allowXsel = false)
    check empty.failure.isNone
    check empty.image.isNone
    check empty.file.isNone
    check empty.text.isNone
    let emptyBackend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
      ClipboardSnapshot()
    check acquireClipboard(emptyBackend).kind == ckEmpty

  test "empty Wayland clipboard is empty rather than a rejected helper read":
    let script = FakeHelpers(results: @[
      HelperResult(exitCode: 1, stderr: "Nothing is copied\n"),
      reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "wrong X11 generation")])
    let snapshot = fakeBackend(script)()
    check snapshot.failure.isNone
    check snapshot.image.isNone
    check snapshot.file.isNone
    check snapshot.text.isNone
    check script.calls.len == 1
    check script.calls.allIt(it.executable.endsWith("wl-paste"))

  test "an empty image offer falls through to file or text within the same backend":
    let script = FakeHelpers(results: @[
      reply(stdout = "image/png\ntext/plain\n"), reply(stdout = ""),
      reply(stdout = "current text")])
    let snapshot = fakeBackend(script)()
    check snapshot.image.get.kind == ckEmpty
    check snapshot.text.get.text == "current text"

  test "X11 STRING is a text fallback and xsel is clipboard-only text fallback":
    let script = FakeHelpers(results: @[
      reply(stdout = "TARGETS\nSTRING\n"), reply(stdout = "legacy text")])
    var snapshot = fakeSnapshot(script, allowWayland = false, allowX11 = true)
    check snapshot.text.get.text == "legacy text"
    check script.calls[1].args == @[
      "-selection", "clipboard", "-target", "STRING", "-out"]

    script.results = @[reply(stdout = "xsel text")]
    script.calls.setLen(0)
    snapshot = fakeSnapshot(script,
      allowWayland = false, allowX11 = false, allowXsel = true)
    check snapshot.text.get.text == "xsel text"
    check script.calls.len == 1
    check script.calls[0].executable.endsWith("xsel")
    check script.calls[0].args == @["--clipboard", "--output"]
    check "--primary" notin script.calls[0].args
    check "-p" notin script.calls[0].args

    script.results = @[reply(stdout = "fallback without xclip")]
    script.calls.setLen(0)
    snapshot = fakeSnapshot(script, allowWayland = false, missing = "xclip")
    check snapshot.text.get.text == "fallback without xclip"
    check script.calls.len == 1
    check script.calls[0].executable.endsWith("xsel")

  test "an unavailable Wayland display falls back to X11 but a live Wayland failure does not mix generations":
    let script = FakeHelpers(results: @[
      HelperResult(exitCode: 1, stderr: "Failed to connect to a Wayland server"),
      reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "x11 text")])
    var snapshot = fakeBackend(script)()
    check snapshot.text.get.text == "x11 text"
    check script.calls.len == 3
    check script.calls[1].executable.endsWith("xclip")

    script.results = @[reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "x11 only")]
    script.calls.setLen(0)
    snapshot = fakeSnapshot(script, missing = "wl-paste")
    check snapshot.text.get.text == "x11 only"
    check script.calls.len == 2
    check script.calls.allIt(it.executable.endsWith("xclip"))

    script.results = @[
      reply(stdout = "image/png\ntext/plain\n"),
      HelperResult(exitCode: 1, stderr: "clipboard owner disappeared")]
    script.calls.setLen(0)
    snapshot = fakeBackend(script)()
    check snapshot.failure.isNone
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfRejected
    check snapshot.file.isNone
    check snapshot.text.isNone
    script.results = @[
      reply(stdout = "image/png\ntext/plain\n"),
      HelperResult(exitCode: 1, stderr: "clipboard owner disappeared")]
    let outcome = acquireClipboard(fakeBackend(script))
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfRejected
    check script.calls.len == 4
    check script.calls.allIt(it.executable.endsWith("wl-paste"))

    script.results = @[
      reply(stdout = "image/png\n"),
      HelperResult(exitCode: 1, stderr: "exec cat: No such file or directory\n"),
      reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "wrong fallback")]
    script.calls.setLen(0)
    snapshot = fakeBackend(script)()
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfRejected
    check snapshot.text.isNone
    check script.calls.len == 2
    check script.calls.allIt(it.executable.endsWith("wl-paste"))

  test "missing helpers and unavailable displays are explicit and recoverable":
    let script = FakeHelpers()
    var snapshot = fakeBackend(script)()
    check snapshot.failure.get.kind == cfUnavailable

    script.results = @[
      HelperResult(exitCode: 1, stderr: "Failed to connect to a Wayland server"),
      HelperResult(exitCode: 1, stderr: "Error: Can't open display:"),
      HelperResult(exitCode: 1, stderr: "Can't open display")]
    snapshot = fakeBackend(script)()
    check snapshot.failure.get.kind == cfUnavailable

    let noHelpers = FakeHelpers()
    let missing = linuxClipboardSnapshot(fakeRunner(noHelpers),
      proc(_: string): string {.closure, gcsafe, raises: [].} = "")
    check missing.failure.get.kind == cfUnavailable
    check noHelpers.calls.len == 0

    script.results = @[
      HelperResult(exitCode: 1, stderr: "Failed to connect to a Wayland server"),
      reply(stdout = "TARGETS\nUTF8_STRING\n"), reply(stdout = "recovered")]
    snapshot = fakeBackend(script)()
    check snapshot.text.get.text == "recovered"

  test "helper output is bounded before allocation and execution has a real deadline":
    let script = FakeHelpers(results: @[
      reply(stdout = "image/png\n"), HelperResult(oversized: true)])
    var snapshot = fakeBackend(script)()
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfMalformed

    script.results = @[
      reply(stdout = "text/plain\n"), HelperResult(timeout: true)]
    script.calls.setLen(0)
    snapshot = fakeBackend(script)()
    check snapshot.text.get.kind == ckFailure
    check snapshot.text.get.failure.kind == cfTimeout
    script.results = @[
      reply(stdout = "text/plain\n"), HelperResult(timeout: true)]
    check acquireClipboard(fakeBackend(script)).failure.kind == cfTimeout

    script.results = @[
      reply(stdout = "text/plain\n"),
      reply(stdout = newString(MaxClipboardTextBytes + 1))]
    snapshot = fakeBackend(script)()
    check snapshot.text.get.kind == ckFailure
    check snapshot.text.get.failure.kind == cfMalformed
    script.results = @[
      reply(stdout = "text/plain\n"),
      reply(stdout = newString(MaxClipboardTextBytes + 1))]
    check acquireClipboard(fakeBackend(script)).failure.kind == cfMalformed

  test "an X11 offer that disappears after TARGETS fails closed instead of becoming text":
    let script = FakeHelpers(results: @[
      reply(stdout = "TARGETS\nimage/png\ntext/uri-list\nUTF8_STRING\n"),
      HelperResult(exitCode: 1, stderr: "Error: target image/png not available"),
      reply(stdout = "must not become text")])
    let snapshot = fakeSnapshot(script, allowWayland = false, allowXsel = false)
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfRejected
    check snapshot.text.isNone
    check script.calls.len == 2

    script.results = @[
      reply(stdout = "TARGETS\ntext/uri-list\nUTF8_STRING\n"),
      HelperResult(exitCode: 1, stderr: "Error: target text/uri-list not available"),
      reply(stdout = "must not become text")]
    script.calls.setLen(0)
    let fileSnapshot = fakeSnapshot(script, allowWayland = false, allowXsel = false)
    check fileSnapshot.file.get.kind == ckFailure
    check fileSnapshot.file.get.failure.kind == cfRejected
    check fileSnapshot.text.isNone
    check script.calls.len == 2

    script.results = @[
      reply(stdout = "TARGETS\nUTF8_STRING\n"),
      HelperResult(exitCode: 1, stderr: "Error: target UTF8_STRING not available")]
    script.calls.setLen(0)
    let textSnapshot = fakeSnapshot(script, allowWayland = false, allowXsel = false)
    check textSnapshot.text.get.kind == ckFailure
    check textSnapshot.text.get.failure.kind == cfRejected
    check script.calls.len == 2

  test "nonzero helper exits are rejected rather than parsed as clipboard data":
    let script = FakeHelpers(results: @[
      reply(stdout = "image/png\n"),
      HelperResult(exitCode: 1, stdout: PngBytes, stderr: "read failed"),
      reply(stdout = "image/png\n"),
      HelperResult(exitCode: 1, stdout: PngBytes, stderr: "read failed")])
    let snapshot = fakeBackend(script)()
    check snapshot.image.get.kind == ckFailure
    check snapshot.image.get.failure.kind == cfRejected
    check acquireClipboard(fakeBackend(script)).failure.kind == cfRejected

when defined(linux):
  suite "Linux native subprocess adapter":
    test "fake executable arguments preserve spaces and metacharacters without a shell":
      let dir = getTempDir() / "imgpaste-task7 adapter " & $getCurrentProcessId()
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
      let result = runClipboardProcess(helper,
        @["--type", argument], MaxClipboardTextBytes, 2_000)
      check result.kind == hprCompleted
      check result.exitCode == 0
      check readFile(log) == "--type\n" & argument & "\n"
      check not fileExists(dir / marker)
      check not fileExists(getCurrentDir() / marker)

    test "real subprocess adapter enforces output limits and kills a blocked helper":
      let dir = getTempDir() / "imgpaste-task7 limits " & $getCurrentProcessId()
      createDir(dir)
      defer: removeDir(dir)
      let large = dir / "large"
      writeFile(large, "#!/bin/sh\nexec head -c 8192 /dev/zero\n")
      setFilePermissions(large, {fpUserExec, fpUserWrite, fpUserRead})
      var result = runClipboardProcess(large, @[], 1024, 2_000)
      check result.kind == hprTooLarge

      let verbose = dir / "verbose"
      writeFile(verbose, "#!/bin/sh\nhead -c 65536 /dev/zero >&2\nprintf done\n")
      setFilePermissions(verbose, {fpUserExec, fpUserWrite, fpUserRead})
      result = runClipboardProcess(verbose, @[], 1024, 2_000)
      check result.kind == hprCompleted
      check result.output == "done"
      check result.error.len == MaxClipboardErrorBytes

      let closesEarly = dir / "closes early"
      writeFile(closesEarly, "#!/bin/sh\nprintf done\nexec 1>&- 2>&-\nsleep 0.05\n")
      setFilePermissions(closesEarly, {fpUserExec, fpUserWrite, fpUserRead})
      result = runClipboardProcess(closesEarly, @[], 1024, 2_000)
      check result.kind == hprCompleted
      check result.exitCode == 0
      check result.output == "done"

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
