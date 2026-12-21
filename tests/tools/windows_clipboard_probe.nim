## Opt-in native Windows clipboard acquisition probe.
import std/[monotimes, options, os, strutils, times]
import threecode/[clipboard, images, pastedpaths]

proc require(condition: bool; message: string) =
  if not condition:
    raise newException(ValueError, message)

proc main() =
  let mode = paramStr(1)
  if mode == "script":
    stdout.write WindowsClipboardScript
    return
  if mode == "raw-snapshot":
    let snapshot = nativeWindowsClipboardBackend()()
    echo "failure=", snapshot.failure.isSome
    if snapshot.failure.isSome:
      echo "failure-kind=", snapshot.failure.get.kind
    echo "image=", snapshot.image.isSome, " file=", snapshot.file.isSome,
      " text=", snapshot.text.isSome
    return
  let fixture = if paramCount() >= 2: paramStr(2) else: ""
  let platform = when defined(windows): pppWindows else: pppPosix
  let started = getMonoTime()
  let outcome = acquireClipboard(nativeWindowsClipboardBackend(), platform = platform)
  let elapsedMs = inMilliseconds(getMonoTime() - started)
  if outcome.kind == ckFailure:
    echo "clipboard failure kind=", outcome.failure.kind,
      " elapsedMs=", elapsedMs, " message=", outcome.failure.message
  case mode
  of "image":
    require(outcome.kind == ckImage, "expected image, got " & $outcome.kind)
    let expected = readFile(fixture)
    if paramCount() >= 4 and paramStr(4) == "converted":
      require(imageDimensionsFromData(outcome.image.data) ==
        imageDimensionsFromData(expected), "converted dimensions differ")
      require(imageFormatFromData(outcome.image.data) == "png",
        "converted data is not PNG")
    else:
      require(outcome.image.data == expected, "image bytes differ")
    require(outcome.image.mimeType == "image/png", "wrong image MIME")
    if paramCount() >= 3:
      writeFile(paramStr(3), outcome.image.data)
    echo "image ok bytes=", outcome.image.data.len,
      " dimensions=", imageDimensionsFromData(outcome.image.data)
  of "file":
    require(outcome.kind == ckImageFile, "expected file, got " & $outcome.kind)
    require(outcome.file.path == fixture,
      "path differs: " & outcome.file.path)
    echo "file ok path=", outcome.file.path
  of "text":
    require(outcome.kind == ckText, "expected text, got " & $outcome.kind)
    if outcome.text != fixture:
      echo "expected=", fixture.escape(), " actual=", outcome.text.escape()
    require(outcome.text == fixture, "text differs")
    echo "text ok bytes=", outcome.text.len, " value=", outcome.text.escape()
  of "empty":
    require(outcome.kind == ckEmpty, "expected empty, got " & $outcome.kind)
    echo "empty ok"
  of "failure":
    require(outcome.kind == ckFailure, "expected failure, got " & $outcome.kind)
    let expectedKind = if paramCount() >= 2: paramStr(2) else: ""
    if expectedKind.len > 0:
      require($outcome.failure.kind == expectedKind,
        "expected failure kind " & expectedKind & ", got " & $outcome.failure.kind)
    echo "failure ok kind=", outcome.failure.kind
  else:
    raise newException(ValueError, "unknown mode: " & mode)

when isMainModule:
  main()
