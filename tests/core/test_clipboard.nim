discard """
  action: run
"""

import std/[options, unittest]
import threecode/[clipboard, pastedpaths]

proc imageOutcome(data = "image bytes"): ClipboardOutcome =
  ClipboardOutcome(kind: ckImage, image: ClipboardImage(
    data: data, mimeType: "image/png"))

proc fileOutcome(path = "/tmp/clipboard image.png";
    uri = "file:///tmp/clipboard%20image.png"): ClipboardOutcome =
  ClipboardOutcome(kind: ckImageFile, file: ClipboardFileReference(
    path: path, uri: uri))

proc textOutcome(text: string): ClipboardOutcome =
  ClipboardOutcome(kind: ckText, text: text)

proc failureOutcome(kind: ClipboardFailureKind): ClipboardOutcome =
  ClipboardOutcome(kind: ckFailure, failure: ClipboardFailure(
    kind: kind, message: "simulated backend failure"))

proc offerings(image, file, text: ClipboardOutcome): ClipboardSnapshot =
  ClipboardSnapshot(image: some(image), file: some(file), text: some(text))

proc emptyOfferings(): ClipboardSnapshot =
  offerings(ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
    ClipboardOutcome(kind: ckEmpty))

type
  ScriptedClipboard = ref object
    snapshots: seq[ClipboardSnapshot]
    next: int
    calls: int

  ProbeScript = ref object
    paths: seq[string]
    kind: PastedPathFileKind

proc reader(script: ScriptedClipboard): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    inc script.calls
    if script.next >= script.snapshots.len:
      return emptyOfferings()
    result = script.snapshots[script.next]
    inc script.next

proc simulated(image, file, text: ClipboardOutcome):
    (ClipboardBackend, ScriptedClipboard) =
  let script = ScriptedClipboard(snapshots: @[offerings(image, file, text)])
  (reader(script), script)

proc scriptedProbe(script: ProbeScript): PastedPathProbe =
  result = proc(path: string): PastedPathFileKind {.closure, gcsafe, raises: [].} =
    script.paths.add path
    script.kind

proc regularProbe(): (PastedPathProbe, ProbeScript) =
  let script = ProbeScript(kind: ppfRegularFile)
  (scriptedProbe(script), script)

suite "clipboard acquisition priority":
  test "raw image wins when image, file, and text are offered together":
    let (backend, script) = simulated(
      imageOutcome("new image"), fileOutcome(), textOutcome("ordinary text"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImage
    check outcome.image.data == "new image"
    check script.calls == 1
    check probeScript.paths.len == 0

  test "image recognition is deferred to capture rather than a MIME hint":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckImage, image: ClipboardImage(data: "bytes")),
      ClipboardOutcome(kind: ckEmpty), textOutcome("must not appear"))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImage
    check outcome.image.mimeType == ""

  test "lower-priority malformed offerings cannot displace an image":
    let (backend, script) = simulated(
      imageOutcome(), failureOutcome(cfMalformed), failureOutcome(cfTimeout))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImage
    check script.calls == 1

  test "a file reference wins over simultaneously offered text":
    let (backend, script) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(), textOutcome("fallback"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImageFile
    check outcome.file.path == "/tmp/clipboard image.png"
    check outcome.file.uri == "file:///tmp/clipboard%20image.png"
    check script.calls == 1
    check probeScript.paths == @["/tmp/clipboard image.png"]

  test "malformed text cannot displace a valid file reference":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(), failureOutcome(cfMalformed))
    let (probe, _) = regularProbe()
    check acquireClipboard(backend, probe, pppPosix).kind == ckImageFile

  test "unavailable image and empty file stages reach current text":
    let (backend, script) = simulated(
      failureOutcome(cfUnavailable), ClipboardOutcome(kind: ckEmpty),
      textOutcome("current text"))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckText
    check outcome.text == "current text"
    check script.calls == 1

  test "empty text remains text rather than becoming a stale fallback":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
      textOutcome(""))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckText
    check outcome.text == ""

suite "clipboard acquisition failures and recovery":
  test "an entirely empty backend is explicitly empty":
    let (backend, script) = simulated(
      ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
      ClipboardOutcome(kind: ckEmpty))
    let (probe, _) = regularProbe()
    check acquireClipboard(backend, probe, pppPosix).kind == ckEmpty
    check script.calls == 1

  test "a default snapshot is empty and a missing backend is unavailable":
    let emptyBackend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
      ClipboardSnapshot()
    check acquireClipboard(emptyBackend).kind == ckEmpty
    let outcome = acquireClipboard(nil)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfUnavailable

  test "a whole-backend timeout and unavailable result stay explicit":
    for kind in [cfTimeout, cfUnavailable]:
      let backend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
        ClipboardSnapshot(failure: some(ClipboardFailure(
          kind: kind, message: "backend operation failed")))
      let outcome = acquireClipboard(backend)
      check outcome.kind == ckFailure
      check outcome.failure.kind == kind

  test "a backend cannot mix whole failure with representation offerings":
    let backend = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
      ClipboardSnapshot(
        failure: some(ClipboardFailure(kind: cfTimeout)),
        text: some(textOutcome("must not appear")))
    let outcome = acquireClipboard(backend)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfMalformed

  test "all unavailable stages return unavailable without cached text":
    let (backend, _) = simulated(
      failureOutcome(cfUnavailable), failureOutcome(cfUnavailable),
      failureOutcome(cfUnavailable))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfUnavailable

  test "an unavailable higher stage can fall back to an empty lower stage":
    let (backend, _) = simulated(
      failureOutcome(cfUnavailable), failureOutcome(cfUnavailable),
      ClipboardOutcome(kind: ckEmpty))
    let (probe, _) = regularProbe()
    check acquireClipboard(backend, probe, pppPosix).kind == ckEmpty

  test "malformed image data fails closed instead of using lower priority text":
    let (backend, script) = simulated(
      failureOutcome(cfMalformed), fileOutcome(), textOutcome("must not appear"))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfMalformed
    check script.calls == 1

  test "a timed-out image backend fails closed and does not reuse older text":
    let (backend, _) = simulated(
      failureOutcome(cfTimeout), fileOutcome(), textOutcome("stale text"))
    let (probe, _) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfTimeout

  test "rejected and timed-out file stages do not get replaced by text":
    for kind in [cfRejected, cfTimeout, cfMalformed]:
      let (backend, _) = simulated(
        ClipboardOutcome(kind: ckEmpty), failureOutcome(kind),
        textOutcome("must not appear"))
      let (probe, _) = regularProbe()
      let outcome = acquireClipboard(backend, probe, pppPosix)
      check outcome.kind == ckFailure
      check outcome.failure.kind == kind

  test "wrong representation variants and empty images are malformed":
    let (wrongBackend, _) = simulated(
      textOutcome("wrong stage"), ClipboardOutcome(kind: ckEmpty),
      textOutcome("must not appear"))
    let (probe, _) = regularProbe()
    let wrong = acquireClipboard(wrongBackend, probe, pppPosix)
    check wrong.kind == ckFailure
    check wrong.failure.kind == cfMalformed

    let (emptyBackend, _) = simulated(
      imageOutcome(""), ClipboardOutcome(kind: ckEmpty), textOutcome("text"))
    let empty = acquireClipboard(emptyBackend, probe, pppPosix)
    check empty.kind == ckFailure
    check empty.failure.kind == cfMalformed

  test "a structured path containing spaces needs no shell quoting":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty),
      fileOutcome(path = "/tmp/clipboard image.png", uri = ""),
      textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImageFile
    check outcome.file.path == "/tmp/clipboard image.png"
    check outcome.file.uri == ""
    check probeScript.paths == @["/tmp/clipboard image.png"]

  test "a URI-only reference is normalized before capture":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty),
      fileOutcome(path = "", uri = "file:///tmp/clipboard%20image.png"),
      textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImageFile
    check outcome.file.path == "/tmp/clipboard image.png"
    check probeScript.paths == @["/tmp/clipboard image.png"]

  test "structured POSIX paths preserve literal backslashes and quotes":
    let path = "/tmp/a \\ b \"c\".png"
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(path = path, uri = ""),
      textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckImageFile
    check outcome.file.path == path
    check probeScript.paths == @[path]

  test "native Windows structured paths and URIs retain Windows semantics":
    let windowsPath = "C:\\Users\\Alice\\My Pictures\\shot.png"
    let windowsUri = "file:///C:/Users/Alice/My%20Pictures/shot.png"
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(windowsPath, windowsUri),
      textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppWindows)
    check outcome.kind == ckImageFile
    check outcome.file.path == windowsPath
    check probeScript.paths == @[windowsPath]

    let (uncBackend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty),
      fileOutcome("\\\\server\\share\\shot.png", ""),
      textOutcome("must not appear"))
    let unc = acquireClipboard(uncBackend, probe, pppWindows)
    check unc.kind == ckFailure
    check unc.failure.kind == cfMalformed

  test "invalid and non-regular file references are rejected without text fallback":
    let (remoteBackend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty),
      fileOutcome(uri = "file://remotehost/tmp/image.png"),
      textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let remote = acquireClipboard(remoteBackend, probe, pppPosix)
    check remote.kind == ckFailure
    check remote.failure.kind == cfMalformed
    check probeScript.paths.len == 0

    let (missingBackend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(), textOutcome("must not appear"))
    let missingProbe = ProbeScript(kind: ppfMissing)
    let missing = acquireClipboard(missingBackend, scriptedProbe(missingProbe), pppPosix)
    check missing.kind == ckFailure
    check missing.failure.kind == cfRejected

  test "mismatched path and URI references are malformed":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty),
      fileOutcome(path = "/tmp/other.png"), textOutcome("must not appear"))
    let (probe, probeScript) = regularProbe()
    let outcome = acquireClipboard(backend, probe, pppPosix)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfMalformed
    check probeScript.paths.len == 0

  test "a nil file probe is explicitly unavailable":
    let (backend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), fileOutcome(), textOutcome("must not appear"))
    let outcome = acquireClipboard(backend, nil, pppPosix)
    check outcome.kind == ckFailure
    check outcome.failure.kind == cfUnavailable

  test "oversized image and text payloads are rejected at the acquisition boundary":
    let (imageBackend, _) = simulated(
      imageOutcome(newString(MaxClipboardImageBytes + 1)),
      ClipboardOutcome(kind: ckEmpty), textOutcome("must not appear"))
    let (probe, _) = regularProbe()
    let image = acquireClipboard(imageBackend, probe, pppPosix)
    check image.kind == ckFailure
    check image.failure.kind == cfMalformed

    let (textBackend, _) = simulated(
      ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
      textOutcome(newString(MaxClipboardTextBytes + 1)))
    let text = acquireClipboard(textBackend, probe, pppPosix)
    check text.kind == ckFailure
    check text.failure.kind == cfMalformed

  test "malformed and timed-out text stages remain explicit failures":
    for kind in [cfMalformed, cfTimeout]:
      let (backend, _) = simulated(
        ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
        failureOutcome(kind))
      let (probe, _) = regularProbe()
      let outcome = acquireClipboard(backend, probe, pppPosix)
      check outcome.kind == ckFailure
      check outcome.failure.kind == kind

  test "repeated reads recover without returning an earlier clipboard generation":
    let script = ScriptedClipboard(snapshots: @[
      offerings(imageOutcome("old image"), fileOutcome(), textOutcome("old text")),
      offerings(failureOutcome(cfTimeout), fileOutcome(), textOutcome("stale text")),
      offerings(ClipboardOutcome(kind: ckEmpty), ClipboardOutcome(kind: ckEmpty),
        textOutcome("fresh text")),
      emptyOfferings()])
    let backend = reader(script)
    let (probe, _) = regularProbe()

    let first = acquireClipboard(backend, probe, pppPosix)
    check first.kind == ckImage
    check first.image.data == "old image"

    let second = acquireClipboard(backend, probe, pppPosix)
    check second.kind == ckFailure
    check second.failure.kind == cfTimeout

    let third = acquireClipboard(backend, probe, pppPosix)
    check third.kind == ckText
    check third.text == "fresh text"

    let fourth = acquireClipboard(backend, probe, pppPosix)
    check fourth.kind == ckEmpty
    check script.calls == 4
