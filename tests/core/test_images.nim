import std/[base64, json, os, osproc, strformat, strutils, unittest]
import threecode/images

const Images = "testdata/images"

# The fixture generators shell out; use whichever ImageMagick binary the
# box has (IM7 `magick`, IM6 `convert`). A bare `magick` breaks IM6-only
# images (ubuntu runners ship IM6 `convert` without a `magick` symlink).
let resizer = block:
  if findExe("magick").len > 0: "magick"
  elif findExe("convert").len > 0: "convert"
  else: ""

proc genImage(spec, dest: string) =
  # Fixture generator: the tool must actually run; a silent failure
  # surfaces later as a misleading "dest does not exist" from
  # encodeForVision, so fail here with the tool's own output.
  let (outp, code) = execCmdEx(&"{resizer} {spec} {quoteShell(dest)}")
  doAssert code == 0, resizer & " failed: " & outp

suite "images: dimension sniffing":
  test "fixtures parse (png, jpeg, gif, webp, bmp)":
    check imageDimensions(Images / "tiny.png") == (16, 12)
    check imageDimensions(Images / "tiny.jpg") == (16, 12)
    check imageDimensions(Images / "tiny.gif") == (16, 12)
    check imageDimensions(Images / "tiny.webp") == (16, 12)
    check imageDimensions(Images / "tiny.bmp") == (16, 12)

  test "missing and non-image files are (0, 0)":
    check imageDimensions(Images / "nope.png") == (0, 0)
    check imageDimensions("tests/core/test_images.nim") == (0, 0)

  test "isImagePath by extension, case-insensitive":
    check isImagePath("shot.png")
    check isImagePath("photo.JPG")
    check isImagePath("a/b/c.jpeg")
    check isImagePath("x.webp") and isImagePath("x.gif") and isImagePath("x.bmp")
    check not isImagePath("readme.md")
    check not isImagePath("noext")

suite "images: content identification":
  let bmp = base64.decode(
    "Qk1uAAAAAAAAAD4AAAAoAAAAEAAAAAwAAAABAAEAAAAAADAAAAAAAAAAAAAAAAIAAAACAAAA" &
    "zGYzAP///wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" &
    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
  let webpLossless = base64.decode(
    "UklGRh4AAABXRUJQVlA4TBEAAAAvD8ACAAdQs86Uuf+BiOh/AAA=")
  let webpExtended = base64.decode(
    "UklGRh4AAABXRUJQVlA4WAoAAAAAAAAADwAACwAAuf+BiOh/AAA=")

  test "magic bytes identify every supported format without a filename":
    check imageFormatFromData(readFile(Images / "tiny.png")) == "png"
    check imageFormatFromData(readFile(Images / "tiny.jpg")) == "jpeg"
    check imageFormatFromData(readFile(Images / "tiny.gif")) == "gif"
    check imageFormatFromData(readFile(Images / "tiny.webp")) == "webp"
    check imageDimensionsFromData(webpLossless) == (16, 12)
    check imageDimensionsFromData(webpExtended) == (16, 12)
    # Dimension sniffing also receives decoded data-URI prefixes, so a
    # complete header must not require the entire pixel chunk.
    check imageDimensionsFromData(readFile(Images / "tiny.webp")[0 ..< 30]) == (16, 12)
    check imageDimensionsFromData(webpLossless[0 ..< 25]) == (16, 12)
    check imageDimensionsFromData(webpExtended[0 ..< 30]) == (16, 12)
    check imageFormatFromData(bmp) == "bmp"
    check imageFormatFromData("plain text, not an image") == ""
    check imageFormatFromData("") == ""

  test "BMP dimensions support Windows info and OS/2 core headers":
    check imageDimensionsFromData(bmp) == (16, 12)
    var core = bmp
    core[14] = '\x0C'; core[15] = '\x00'; core[16] = '\x00'; core[17] = '\x00'
    core[18] = '\x10'; core[19] = '\x00'; core[20] = '\x0C'; core[21] = '\x00'
    check imageDimensionsFromData(core) == (16, 12)
    var topDown = bmp
    topDown[22] = '\xF4'; topDown[23] = '\xFF'; topDown[24] = '\xFF'; topDown[25] = '\xFF'
    check imageDimensionsFromData(topDown) == (16, 12)

  test "truncated headers and malformed dimensions are rejected":
    let png = readFile(Images / "tiny.png")
    let jpeg = readFile(Images / "tiny.jpg")
    let gif = readFile(Images / "tiny.gif")
    let webp = readFile(Images / "tiny.webp")
    let fixtures = [png, jpeg, gif, webp, bmp]
    for data in fixtures:
      var completeAt = 0
      for n in 1 .. data.len:
        if imageDimensionsFromData(data[0 ..< n]) != (0, 0):
          completeAt = n
          break
      require completeAt > 0
      check imageDimensionsFromData(data[0 ..< completeAt]) == (16, 12)
      for n in 0 ..< completeAt:
        check imageDimensionsFromData(data[0 ..< n]) == (0, 0)
    for data in [webpLossless, webpExtended]:
      for n in 0 ..< (if data == webpLossless: 25 else: 30):
        check imageDimensionsFromData(data[0 ..< n]) == (0, 0)

    proc zeroed(data: string, first, last: int): string =
      result = data
      for i in first .. last: result[i] = '\x00'

    for malformed in [
      zeroed(png, 16, 19), zeroed(png, 20, 23),
      zeroed(jpeg, 165, 166), zeroed(jpeg, 163, 164),
      zeroed(gif, 6, 7), zeroed(gif, 8, 9),
      zeroed(webp, 26, 27), zeroed(webp, 28, 29),
      zeroed(bmp, 18, 21), zeroed(bmp, 22, 25)]:
      check imageDimensionsFromData(malformed) == (0, 0)
    var negativeWidth = bmp
    negativeWidth[18] = '\xF0'; negativeWidth[19] = '\xFF'
    negativeWidth[20] = '\xFF'; negativeWidth[21] = '\xFF'
    check imageDimensionsFromData(negativeWidth) == (0, 0)
    var shortInfoHeader = bmp
    for i in 14 .. 17: shortInfoHeader[i] = '\x00'
    check imageDimensionsFromData(shortInfoHeader) == (0, 0)
    check imageDimensionsFromData("BM" & repeat('\x00', 100)) == (0, 0)
    var badWebpChunkSize = webp
    for i in 16 .. 19: badWebpChunkSize[i] = '\xFF'
    check imageDimensionsFromData(badWebpChunkSize) == (0, 0)
    check imageDimensionsFromData("not an image") == (0, 0)

  test "file identification ignores misleading and missing extensions":
    let work = getTempDir() / "3code-image-content-" & $getCurrentProcessId()
    removeDir(work)
    createDir(work)
    defer: removeDir(work)
    let fixtures = [
      ("png", readFile(Images / "tiny.png")),
      ("jpeg", readFile(Images / "tiny.jpg")),
      ("gif", readFile(Images / "tiny.gif")),
      ("webp", readFile(Images / "tiny.webp")),
      ("bmp", bmp)]
    for (format, data) in fixtures:
      let misleading = work / (format & ".txt")
      let extensionless = work / format
      writeFile(misleading, data)
      writeFile(extensionless, data)
      check imageFormat(misleading) == format
      check imageFormat(extensionless) == format
      check imageDimensions(misleading) == (16, 12)
      check imageDimensions(extensionless) == (16, 12)
    writeFile(work / "fake.png", "plain text")
    check imageFormat(work / "fake.png") == ""
    check imageDimensions(work / "fake.png") == (0, 0)
    check imageFormat(work / "missing") == ""

suite "images: encodeForVision":
  let hasResizer = resizer.len > 0
  let work = getTempDir() / "3code-images-" & $getCurrentProcessId()
  setup:
    createDir(work)
  teardown:
    removeDir(work)

  test "fits 1280 box and budget":
    # unittest's skip() marks the test but does not stop its body, so
    # the generator runs inside the else arm only.
    if not hasResizer: skip()
    else:
      let big = work / "big.png"
      genImage("-size 2000x1200 gradient:red-blue", big)
      let (info, err) = encodeForVision(big, work / "out", 1)
      check err == ""
      check info.format == "jpeg"
      check info.width == 2000 and info.height == 1200
      check max(info.deliveredWidth, info.deliveredHeight) <= 1280
      check info.deliveredWidth > 0 and info.deliveredHeight > 0
      let size = getFileSize(info.path)
      check ((size + 2) div 3) * 4 <= 190 * 1024

  test "budget ladder fires on incompressible input":
    # unittest's skip() marks the test but does not stop its body, so
    # the generator runs inside the else arm only.
    if not hasResizer: skip()
    else:
      # Random noise defeats JPEG compression, forcing the quality/downscale
      # ladder to actually run.
      let noise = work / "noise.png"
      genImage("-size 1600x1200 xc:gray +noise Random", noise)
      let (info, err) = encodeForVision(noise, work / "out", 7)
      check err == ""
      check max(info.deliveredWidth, info.deliveredHeight) <= 1280
      let size = getFileSize(info.path)
      check ((size + 2) div 3) * 4 <= 190 * 1024

  test "deterministic: same source, same flags, same bytes":
    # unittest's skip() marks the test but does not stop its body, so
    # the generator runs inside the else arm only.
    if not hasResizer: skip()
    else:
      let big = work / "big.png"
      genImage("-size 1800x900 gradient:green-blue", big)
      let (a, ea) = encodeForVision(big, work / "a", 3)
      let (b, eb) = encodeForVision(big, work / "b", 3)
      check ea == "" and eb == ""
      check a.path != b.path
      check readFile(a.path) == readFile(b.path)

  test "fidelity delivers png":
    # unittest's skip() marks the test but does not stop its body, so
    # the generator runs inside the else arm only.
    if not hasResizer: skip()
    else:
      let big = work / "big.png"
      genImage("-size 2000x1200 gradient:red-blue", big)
      let (info, err) = encodeForVision(big, work / "out", 2, fidelity = true)
      check err == ""
      check info.format == "png"
      check info.path.endsWith(".png")
      check max(info.deliveredWidth, info.deliveredHeight) <= 1280

  test "unreadable image errors, not crashes":
    let (info, err) = encodeForVision(work / "garbage.png", work / "out", 1)
    check err.len > 0
    check info.path == ""

suite "images: no resizer installed":
  test "small originals pass through, big ones name the missing tool":
    # The oversize fixture is generated with the resizer before PATH is
    # cleared, so this suite needs one to exist somewhere on the box
    # (mac runners ship neither magick nor convert; it skips there),
    # and skip() alone does not stop the body.
    if resizer == "": skip()
    else:
      let work = getTempDir() / "3code-images-norez-" & $getCurrentProcessId()
      createDir(work)
      defer: removeDir(work)
      let big = work / "big.png"
      genImage("-size 1400x1400 xc:gray +noise Random", big)
      let savedPath = getEnv("PATH")
      putEnv("PATH", "")
      defer: putEnv("PATH", savedPath)
      let small = work / "small.png"
      copyFile(Images / "tiny.png", small)
      let (pass, perr) = encodeForVision(small, work / "out", 1)
      check perr == ""
      check pass.format == "png"
      check (pass.deliveredWidth, pass.deliveredHeight) == (16, 12)
      check readFile(pass.path) == readFile(small)
      let extensionless = work / "extensionless"
      copyFile(Images / "tiny.png", extensionless)
      let (noExt, noExtErr) = encodeForVision(extensionless, work / "out", 2)
      check noExtErr == ""
      check noExt.format == "png"
      let misleading = work / "misleading.txt"
      copyFile(Images / "tiny.bmp", misleading)
      let (bmpPass, bmpErr) = encodeForVision(misleading, work / "out", 3)
      check bmpErr == ""
      check bmpPass.format == "bmp"
      check (bmpPass.deliveredWidth, bmpPass.deliveredHeight) == (16, 12)
      check readFile(bmpPass.path) == readFile(misleading)
      let (fail, ferr) = encodeForVision(big, work / "out", 1)
      check ferr.len > 0
      check "ImageMagick" in ferr

suite "images: message blocks":
  test "golden shape: text first, then image_url data URIs":
    let (info, err) = encodeForVision(Images / "tiny.png", getTempDir() / "3code-images-msg", 5)
    check err == ""
    let m = imageUserMessage("describe this", @[info])
    check m{"role"}.getStr == "user"
    let c = m{"content"}
    check c.kind == JArray
    check c.len == 2
    check c[0]{"type"}.getStr == "text"
    check c[0]{"text"}.getStr == "describe this"
    check c[1]{"type"}.getStr == "image_url"
    let uri = c[1]{"image_url"}{"url"}.getStr
    check uri.startsWith("data:image/") and ";base64," in uri

  test "more than three images: first three attach, rest noted by name":
    var infos: seq[ImageInfo]
    for i in 1..5:
      let (info, err) = encodeForVision(Images / "tiny.png", getTempDir() / "3code-images-msg", i)
      check err == ""
      infos.add info
    let c = imageContentBlocks("hello", infos)
    check c.len == 4 # text + 3 images
    var imageBlocks = 0
    for b in c.getElems:
      if b{"type"}.getStr == "image_url": inc imageBlocks
    check imageBlocks == 3
    check "[2 more image(s) not attached:" in c[0]{"text"}.getStr

  test "userTextContent: string passes through, array joins blocks":
    check userTextContent(%*{"role": "user", "content": "plain"}) == "plain"
    check userTextContent(%*{"role": "user"}) == ""
    let m = %*{"role": "user", "content": [
      {"type": "text", "text": "line one"},
      {"type": "image_url", "image_url": {"url": "data:image/png;base64," &
        encode(readFile(Images / "tiny.png"))}},
      {"type": "text", "text": "line two"}]}
    let text = userTextContent(m)
    check "line one" in text and "line two" in text
    check "[image 16x12]" in text
    check "base64" notin text

suite "images: read receipt and banner":
  test "receipt format and banner round-trip":
    let info = ImageInfo(width: 1920, height: 1080,
      deliveredWidth: 1280, deliveredHeight: 720, format: "jpeg",
      path: "/x/001.jpeg", name: "logo.png")
    let r = imageReceipt("logo.png", info)
    check r == "image logo.png 1920x1080 PNG -> delivered 1280x720 JPEG; " &
      "attached below"
    check isImageReceipt(r)
    check imageReadBanner(r) == "· read img logo.png 1920x1080 -> 1280x720"
    check not isImageReceipt("plain text that starts with image-ish words")
    let noted = imageReceipt("shot.jpg", info,
      "offset/limit ignored for images")
    check isImageReceipt(noted)
    check imageReadBanner(noted) == "· read img shot.jpg 1920x1080 -> 1280x720"
    check noted.endsWith("; offset/limit ignored for images")

  test "banner degrades gracefully on unknown shapes":
    check imageReadBanner("image") == "image"

  test "nextImageIndex allocates past existing files":
    let work = getTempDir() / "3code-images-idx-" & $getCurrentProcessId()
    removeDir(work)
    createDir(work)
    defer: removeDir(work)
    check nextImageIndex(work) == 1
    writeFile(work / "001.jpeg", "x")
    writeFile(work / "002.jpeg", "x")
    check nextImageIndex(work) == 3
    writeFile(work / "007.png", "x")
    check nextImageIndex(work) == 8
    writeFile(work / "notes.txt", "x")
    check nextImageIndex(work) == 8
