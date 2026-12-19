## macOS NSPasteboard acquisition through built-in osascript/JavaScript for
## Automation (JXA), with optional pngpaste acceleration. Included by
## clipboard.nim only on macOS; deterministic tests include it directly.
##
## Metadata and encoded image data use separate direct-exec helper calls.
## Untrusted clipboard values are returned as data and never interpolated into
## JavaScript or a shell. No temporary files are created by this backend.

import std/[base64, json]

const
  MaxMacOsMetadataBytes* = MaxClipboardTextBytes * 6 + 64 * 1024
    ## JSON escaping can expand each input byte to a six-byte \uXXXX escape.
    ## Acquisition still enforces the exact 512 KiB decoded text limit.
  MacOsScriptTimeoutMs* = 5_000
    ## Cold osascript/JXA startup on macOS can approach two seconds. Keep a
    ## firm bound, but do not confuse normal AppKit initialization with a hang.
  MaxMacOsImageTransportBytes* = ((MaxClipboardImageBytes + 2) div 3) * 4 + 4096
  MacOsMetadataMode* = "metadata"
  MacOsImageMode* = "image-base64"
  MacOsConvertPngMode* = "convert-png-base64"
  MaxMacOsImagePixels* = 40_000_000

  MacOsImageTypes = [
    ("public.png", "image/png"),
    ("public.jpeg", "image/jpeg"),
    ("public.jpg", "image/jpeg"),
    ("public.gif", "image/gif"),
    ("public.webp", "image/webp"),
    ("public.bmp", "image/bmp"),
    ("com.microsoft.bmp", "image/bmp"),
    ("public.tiff", "image/png"),
    ("public.tif", "image/png")
  ]

## One process returns a structured view of one pasteboard generation. Finder
## file references are identified before NSImage: Finder supplies thumbnails,
## and consuming those would attach an icon instead of the copied file.
const MacOsMetadataScript* = """
ObjC.import('AppKit');
ObjC.import('Foundation');
function run(argv) {
  const pb = $.NSPasteboard.generalPasteboard;
  if (pb.isNil()) throw new Error('general pasteboard unavailable');
  const files = ObjC.deepUnwrap(pb.propertyListForType('NSFilenamesPboardType')) || [];
  const fileUrl = ObjC.deepUnwrap(pb.stringForType('public.file-url')) || '';
  let normalizedFileUrl = '';
  let fileUrlPath = '';
  if (files.length === 1) {
    const url = $.NSURL.fileURLWithPath($(files[0]));
    if (!url.isNil()) normalizedFileUrl = ObjC.deepUnwrap(url.absoluteString);
  }
  if (fileUrl) {
    const url = $.NSURL.URLWithString($(fileUrl));
    // Absent Objective-C properties can bridge as functions rather than
    // JavaScript null. Normalize before testing so empty components are not
    // mistaken for present values (and present values are not ignored).
    const host = ObjC.deepUnwrap(url.host) || '';
    const query = ObjC.deepUnwrap(url.query) || '';
    const fragment = ObjC.deepUnwrap(url.fragment) || '';
    const user = ObjC.deepUnwrap(url.user) || '';
    const password = ObjC.deepUnwrap(url.password) || '';
    const port = ObjC.deepUnwrap(url.port) || '';
    if (!url.isNil() && url.isFileURL && (!host || host === 'localhost') &&
        !query && !fragment && !user && !password && !port) {
      fileUrlPath = ObjC.deepUnwrap(url.path) || '';
      if (!normalizedFileUrl) normalizedFileUrl = ObjC.deepUnwrap(url.absoluteString) || '';
    }
  }
  const result = {
    types: ObjC.deepUnwrap(pb.types) || [],
    files: files,
    fileUrl: fileUrl,
    normalizedFileUrl: normalizedFileUrl,
    fileUrlPath: fileUrlPath,
    text: (() => {
      const value = ObjC.deepUnwrap(pb.stringForType('public.utf8-plain-text'));
      return value === undefined ? null : value;
    })(),
    imageType: '',
    changeCount: Number(pb.changeCount)
  };
  const candidates = ['public.png', 'public.jpeg', 'public.jpg', 'public.gif',
    'public.webp', 'public.bmp', 'com.microsoft.bmp', 'public.tiff', 'public.tif'];
  const types = result.types;
  for (let i = 0; i < candidates.length; i++) {
    if (types.indexOf(candidates[i]) >= 0) {
      result.imageType = candidates[i];
      break;
    }
  }
  $.NSFileHandle.fileHandleWithStandardOutput.writeData(
    $(JSON.stringify(result)).dataUsingEncoding($.NSUTF8StringEncoding));
}
"""

const MacOsImageScript* = """
ObjC.import('AppKit');
ObjC.import('Foundation');
function run(argv) {
  if (argv.length !== 1) throw new Error('expected one pasteboard type');
  const data = $.NSPasteboard.generalPasteboard.dataForType($(argv[0]));
  if (data.isNil()) throw new Error('pasteboard image offer disappeared');
  const encoded = data.base64EncodedStringWithOptions(0);
  if (encoded.isNil()) throw new Error('image encoding failed');
  $.NSFileHandle.fileHandleWithStandardOutput.writeData(
    encoded.dataUsingEncoding($.NSUTF8StringEncoding));
}
"""

const MacOsConvertPngScript* = """
ObjC.import('AppKit');
ObjC.import('Foundation');
function run(argv) {
  if (argv.length !== 1) throw new Error('expected one pasteboard type');
  const data = $.NSPasteboard.generalPasteboard.dataForType($(argv[0]));
  if (data.isNil()) throw new Error('pasteboard image offer disappeared');
  const bitmap = $.NSBitmapImageRep.imageRepWithData(data);
  if (bitmap.isNil()) throw new Error('image cannot be decoded');
  const width = Number(bitmap.pixelsWide);
  const height = Number(bitmap.pixelsHigh);
  if (!(width > 0) || !(height > 0) || width > 40000000 / height) {
    throw new Error('image dimensions exceed the input limit');
  }
  const png = bitmap.representationUsingTypeProperties(
    $.NSBitmapImageFileTypePNG, $({}));
  if (png.isNil()) throw new Error('PNG conversion failed');
  const encoded = png.base64EncodedStringWithOptions(0);
  $.NSFileHandle.fileHandleWithStandardOutput.writeData(
    encoded.dataUsingEncoding($.NSUTF8StringEncoding));
}
"""

type
  MacOsMetadata = object
    types: seq[string]
    files: seq[string]
    fileUrl: string
    normalizedFileUrl: string
    fileUrlPath: string
    text: string
    hasText: bool
    imageType: string
    changeCount: int64

proc macosJsonStringArray(node: JsonNode; field: string): seq[string] =
  if node.kind != JArray:
    raise newException(ValueError, field & " must be an array")
  for item in node:
    if item.kind != JString:
      raise newException(ValueError, field & " must contain only strings")
    result.add item.getStr()

proc parseMacOsMetadata(data: string): MacOsMetadata =
  if data.len == 0 or data.len > MaxMacOsMetadataBytes:
    raise newException(ValueError, "invalid metadata size")
  let root = parseJson(data)
  if root.kind != JObject:
    raise newException(ValueError, "metadata must be an object")
  for field in ["types", "files", "fileUrl", "normalizedFileUrl", "fileUrlPath",
      "imageType", "changeCount"]:
    if not root.hasKey(field):
      raise newException(ValueError, "metadata is missing " & field)
  result.types = macosJsonStringArray(root["types"], "types")
  result.files = macosJsonStringArray(root["files"], "files")
  if root["fileUrl"].kind != JString or
      root["normalizedFileUrl"].kind != JString or
      root["fileUrlPath"].kind != JString or
      root["imageType"].kind != JString or
      root["changeCount"].kind notin {JInt, JFloat}:
    raise newException(ValueError, "metadata has invalid field types")
  result.fileUrl = root["fileUrl"].getStr()
  result.normalizedFileUrl = root["normalizedFileUrl"].getStr()
  result.fileUrlPath = root["fileUrlPath"].getStr()
  result.imageType = root["imageType"].getStr()
  result.changeCount = root["changeCount"].getBiggestInt()
  if root.hasKey("text"):
    if root["text"].kind == JString:
      result.hasText = true
      result.text = root["text"].getStr()
      if result.text.len > MaxClipboardTextBytes:
        raise newException(ValueError, "metadata text exceeds the input limit")
    elif root["text"].kind != JNull:
      raise newException(ValueError, "metadata text must be a string or null")

proc macosImageMime(uti: string): string =
  for (candidate, mime) in MacOsImageTypes:
    if candidate == uti:
      return mime
  ""

proc macosNeedsPngConversion(uti: string): bool =
  uti == "public.tiff" or uti == "public.tif"

proc macosBase64DecodedSizeValid*(encoded: string; maxBytes: int): bool =
  ## Reject bad alphabet/padding and oversized allocations before base64.decode.
  if encoded.len == 0 or encoded.len mod 4 != 0:
    return false
  var padding = 0
  if encoded[^1] == '=': inc padding
  if encoded.len > 1 and encoded[^2] == '=': inc padding
  if encoded.len div 4 > (maxBytes + padding + 2) div 3:
    return false
  for i, c in encoded:
    if c in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '+', '/'}:
      if i >= encoded.len - padding:
        return false
    elif c == '=':
      if i < encoded.len - padding:
        return false
    else:
      return false
  let decodedSize = encoded.len div 4 * 3 - padding
  decodedSize > 0 and decodedSize <= maxBytes

proc decodeMacOsImage(encoded: string): ClipboardOutcome =
  if not macosBase64DecodedSizeValid(encoded, MaxClipboardImageBytes):
    return failedOutcome(cfMalformed, "macOS clipboard image has invalid encoding or size")
  try:
    let data = base64.decode(encoded)
    if data.len == 0 or data.len > MaxClipboardImageBytes:
      return failedOutcome(cfMalformed, "macOS clipboard image exceeds the input limit")
    ClipboardOutcome(kind: ckImage, image: ClipboardImage(data: data))
  except CatchableError:
    failedOutcome(cfMalformed, "macOS clipboard image has invalid encoding")

proc macosFileReference(files: seq[string]; fileUrl, normalizedFileUrl,
    fileUrlPath: string): ClipboardOutcome =
  if files.len == 0 and fileUrlPath.len == 0:
    return emptyOutcome()
  if files.len > 1:
    return failedOutcome(cfMalformed, "macOS clipboard contains multiple file references")
  let path = if files.len == 1: files[0] else: fileUrlPath
  let syntaxProbe = proc(_: string): PastedPathFileKind
      {.closure, gcsafe, raises: [].} = ppfRegularFile
  if recognizeStructuredPath(path, syntaxProbe, pppPosix).kind != pprLocalFile:
    return failedOutcome(cfMalformed, "macOS clipboard file reference has an invalid path")
  if fileUrl.len > 0 and (fileUrl != normalizedFileUrl or
      (files.len == 1 and fileUrlPath.len > 0 and fileUrlPath != path)):
    return failedOutcome(cfMalformed,
      "macOS clipboard file path and URI disagree")
  # fileUrlPath is populated only after NSURL established a local file URL
  # without host/userinfo/port/query/fragment. Require that proof even when a
  # filename list is present; native normalization is not a syntax bypass.
  if fileUrl.len > 0 and (normalizedFileUrl.len == 0 or fileUrlPath.len == 0):
    return failedOutcome(cfMalformed, "macOS clipboard file URI is not a strict local file URL")
  ClipboardOutcome(kind: ckImageFile, file: ClipboardFileReference(
    path: path, uri: fileUrl, nativeNormalized: true))

proc runMacOsScript(run: ClipboardProcessRunner; executable, script: string;
    args: seq[string]; maxBytes: int): HelperProcessResult =
  # Image scripts receive exactly their UTI. No clipboard value is evaluated
  # as JavaScript; it is passed as a direct process argument.
  run(executable, @["-l", "JavaScript", "-e", script] & args,
    maxBytes, MacOsScriptTimeoutMs)

proc macosClipboardSnapshot*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder; allowPngPaste = true): ClipboardSnapshot
    {.raises: [].} =
  ## Take one metadata snapshot, then fetch only the selected representation.
  ## AppKit does not offer an atomic multi-request transaction, so an explicit
  ## offer that disappears is a failure rather than permission to paste older
  ## or lower-priority text. pngpaste performs its own single NSImage read.
  try:
    let osascript = finder("osascript")
    if osascript.len == 0:
      return failedSnapshot(cfUnavailable, "osascript is unavailable")
    let listed = runMacOsScript(run, osascript, MacOsMetadataScript,
      @[MacOsMetadataMode], MaxMacOsMetadataBytes)
    if listed.kind != hprCompleted:
      return failedSnapshot(processFailure(listed), "macOS pasteboard is unavailable")
    if listed.exitCode != 0:
      return failedSnapshot(cfRejected, "macOS pasteboard read failed")
    let meta = try: parseMacOsMetadata(listed.output)
               except CatchableError:
                 return failedSnapshot(cfMalformed, "macOS pasteboard returned invalid metadata")

    if meta.files.len > 0 or meta.fileUrlPath.len > 0:
      return ClipboardSnapshot(file: some(macosFileReference(meta.files,
        meta.fileUrl, meta.normalizedFileUrl, meta.fileUrlPath)))

    if meta.imageType.len > 0:
      let mime = macosImageMime(meta.imageType)
      if mime.len == 0:
        return ClipboardSnapshot(image: some(failedOutcome(cfMalformed,
          "macOS pasteboard returned an unknown image type")))
      if allowPngPaste:
        let pngpaste = finder("pngpaste")
        if pngpaste.len > 0:
          let accelerated = run(pngpaste, @["-"], MaxClipboardImageBytes,
            ClipboardHelperTimeoutMs)
          if accelerated.kind == hprCompleted and accelerated.exitCode == 0:
            if accelerated.output.len == 0:
              return ClipboardSnapshot(image: some(emptyOutcome()))
            var image = ClipboardOutcome(kind: ckImage, image: ClipboardImage(
              data: accelerated.output, mimeType: "image/png"))
            return ClipboardSnapshot(image: some(image))
          if accelerated.kind != hprCompleted:
            return ClipboardSnapshot(image: some(failedOutcome(processFailure(accelerated),
              "pngpaste clipboard image read failed")))
          # An installed helper can reject an image representation that JXA
          # can still read. Fall back to JXA; as with metadata/fetch below, an
          # owner can change between processes and that race is not hidden.
      let converting = macosNeedsPngConversion(meta.imageType)
      # TIFF is read and converted inside AppKit rather than passing megabytes
      # of base64 through argv (macOS ARG_MAX is commonly only 1 MiB).
      let image = runMacOsScript(run, osascript,
        if converting: MacOsConvertPngScript else: MacOsImageScript,
        @[meta.imageType], MaxMacOsImageTransportBytes)
      if image.kind != hprCompleted:
        return ClipboardSnapshot(image: some(failedOutcome(processFailure(image),
          "macOS clipboard image read failed")))
      if image.exitCode != 0:
        return ClipboardSnapshot(image: some(failedOutcome(cfRejected,
          if converting: "macOS clipboard image could not be converted to PNG"
          else: "macOS clipboard image offer disappeared")))
      var outcome = decodeMacOsImage(image.output)
      if outcome.kind == ckImage:
        outcome.image.mimeType = mime
      return ClipboardSnapshot(image: some(outcome))

    if meta.hasText:
      return ClipboardSnapshot(text: some(ClipboardOutcome(kind: ckText, text: meta.text)))
    ClipboardSnapshot()
  except CatchableError:
    failedSnapshot(cfRejected, "macOS clipboard read failed")

proc nativeMacOsClipboardBackend*(): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    macosClipboardSnapshot(runClipboardProcess, findClipboardExecutable)

proc macosClipboardAvailable*(): bool =
  findExe("osascript").len > 0
