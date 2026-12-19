## Opt-in native macOS clipboard probe. The companion runner preserves and
## restores the user's pasteboard and exercises real AppKit clipboard cases.

import std/[options, os, strutils]
import threecode/[clipboard, images, pastedpaths]

proc require(condition: bool; message: string) =
  if not condition:
    raise newException(ValueError, message)

proc main() =
  let mode = paramStr(1)
  if mode == "raw-snapshot":
    when defined(macosx):
      let snapshot = nativeMacOsClipboardBackend()()
      echo "failure=", isSome(snapshot.failure)
      if isSome(snapshot.failure):
        echo "failure-kind=", snapshot.failure.get.kind,
          " message=", snapshot.failure.get.message
      echo "image=", isSome(snapshot.image), " file=", isSome(snapshot.file),
        " text=", isSome(snapshot.text)
      if isSome(snapshot.image):
        echo "image-kind=", snapshot.image.get.kind
        if snapshot.image.get.kind == ckFailure:
          echo "image-failure=", snapshot.image.get.failure.kind,
            " message=", snapshot.image.get.failure.message
    return

  if mode == "script":
    let which = paramStr(2)
    when defined(macosx):
      case which
      of MacOsMetadataMode: stdout.write MacOsMetadataScript
      of MacOsImageMode: stdout.write MacOsImageScript
      of MacOsConvertPngMode: stdout.write MacOsConvertPngScript
      else: raise newException(ValueError, "unknown script")
    return

  let fixture = if paramCount() >= 2: paramStr(2) else: ""
  let outcome = acquireClipboard(nativeMacOsClipboardBackend(), platform = pppPosix)
  if outcome.kind == ckFailure:
    echo "clipboard failure kind=", outcome.failure.kind,
      " message=", outcome.failure.message
  case mode
  of "image":
    require(outcome.kind == ckImage, "expected image, got " & $outcome.kind)
    if paramCount() >= 4 and paramStr(4) == "converted":
      let expected = readFile(fixture)
      require(imageDimensionsFromData(outcome.image.data) ==
        imageDimensionsFromData(expected), "converted dimensions differ")
      require(imageFormatFromData(outcome.image.data) == "png",
        "converted data is not PNG")
    else:
      require(outcome.image.data == readFile(fixture), "image bytes differ")
    require(outcome.image.mimeType == "image/png", "wrong image MIME")
    if paramCount() >= 3:
      writeFile(paramStr(3), outcome.image.data)
    echo "image ok bytes=", outcome.image.data.len
  of "file":
    require(outcome.kind == ckImageFile, "expected file, got " & $outcome.kind)
    require(outcome.file.path == fixture, "path differs: " & outcome.file.path)
    echo "file ok path=", outcome.file.path
  of "text":
    require(outcome.kind == ckText, "expected text, got " & $outcome.kind)
    require(outcome.text == fixture, "text differs")
    echo "text ok bytes=", outcome.text.len, " value=", outcome.text.escape()
  of "empty":
    require(outcome.kind == ckEmpty, "expected empty, got " & $outcome.kind)
    echo "empty ok"
  else:
    raise newException(ValueError, "unknown mode: " & mode)

when isMainModule:
  main()
