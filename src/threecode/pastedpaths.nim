## Conservative recognition of one local file path in a pasted payload.
##
## Recognition is deliberately separate from clipboard acquisition, image
## capture, and editor insertion. Every result retains the exact input in
## `originalText`: rejected payloads can therefore go to the ordinary text
## paste handler without reconstruction or normalization. A successful result
## means one syntactically unambiguous path which the probe reports as an
## existing regular file, not that its contents are an image.

import std/[os, strutils]

const MaxPastedPathBytes* = 32 * 1024

type
  PastedPathPlatform* = enum
    pppNative   ## Use the host platform's path rules.
    pppPosix    ## Explicit POSIX rules, including for deterministic tests.
    pppWindows  ## Explicit native Windows rules, including drive letters.

  PastedPathFileKind* = enum
    ppfMissing
    ppfRegularFile
    ppfDirectory
    ppfSpecialFile

  PastedPathProbe* = proc(path: string): PastedPathFileKind
    {.closure, gcsafe, raises: [].}
    ## Filesystem boundary. Implementations must not open or read the file.

  PastedPathResultKind* = enum
    pprText       ## Preserve and insert the complete payload as ordinary text.
    pprLocalFile  ## One existing local regular file; capture is a later step.

  PastedPathResult* = object
    originalText*: string
    case kind*: PastedPathResultKind
    of pprText:
      discard
    of pprLocalFile:
      path*: string

proc textResult(payload: string): PastedPathResult =
  PastedPathResult(originalText: payload, kind: pprText)

proc nativeProbe*(path: string): PastedPathFileKind {.gcsafe, raises: [].} =
  ## Stat only; following a symlink validates its target without reading data.
  try:
    let info = getFileInfo(path, followSymlink = true)
    if info.kind == pcDir: ppfDirectory
    elif info.kind == pcFile and not info.isSpecial: ppfRegularFile
    else: ppfSpecialFile
  except CatchableError:
    ppfMissing

proc nativePlatform(): PastedPathPlatform =
  when defined(windows): pppWindows else: pppPosix

proc validUtf8(s: string): bool =
  ## Strict UTF-8 validation: unlike the permissive std/unicode helper, this
  ## also rejects overlong encodings, surrogates, and values above U+10FFFF.
  var i = 0
  while i < s.len:
    let b0 = uint8(s[i])
    if b0 <= 0x7F:
      inc i
    elif b0 >= 0xC2 and b0 <= 0xDF:
      if i + 1 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xBF'u8:
        return false
      inc i, 2
    elif b0 == 0xE0:
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0xA0'u8 .. 0xBF'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 3
    elif (b0 >= 0xE1 and b0 <= 0xEC) or (b0 >= 0xEE and b0 <= 0xEF):
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xBF'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 3
    elif b0 == 0xED:
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0x9F'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 3
    elif b0 == 0xF0:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x90'u8 .. 0xBF'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 4
    elif b0 >= 0xF1 and b0 <= 0xF3:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xBF'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 4
    elif b0 == 0xF4:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0x8F'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xBF'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xBF'u8: return false
      inc i, 4
    else:
      return false
  true

proc hasForbiddenControl(s: string): bool =
  for c in s:
    if uint8(c) < 0x20 or uint8(c) == 0x7F: return true
  false

proc hexValue(c: char): int =
  case c
  of '0' .. '9': ord(c) - ord('0')
  of 'a' .. 'f': ord(c) - ord('a') + 10
  of 'A' .. 'F': ord(c) - ord('A') + 10
  else: -1

proc percentDecode(s: string; decoded: var string): bool =
  ## Decode percent escapes only. In particular, '+' remains a literal plus.
  decoded = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] != '%':
      decoded.add s[i]
      inc i
    else:
      if i + 2 >= s.len: return false
      let high = hexValue(s[i + 1])
      let low = hexValue(s[i + 2])
      if high < 0 or low < 0: return false
      decoded.add chr((high shl 4) or low)
      inc i, 3
  true

proc hasUriScheme(s: string): bool =
  if s.len == 0 or s[0] notin {'A' .. 'Z', 'a' .. 'z'}: return false
  var i = 1
  while i < s.len and s[i] in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '+', '-', '.'}:
    inc i
  i < s.len and s[i] == ':'

proc isDriveAbsolute(s: string): bool =
  s.len >= 3 and s[0] in {'A' .. 'Z', 'a' .. 'z'} and s[1] == ':' and
    s[2] in {'/', '\\'}

proc reservedWindowsComponent(component: string): bool =
  let dot = component.find('.')
  let base = if dot < 0: component else: component[0 ..< dot]
  for name in ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"]:
    if cmpIgnoreCase(base, name) == 0: return true
  base.len == 4 and
    (base[0 ..< 3].cmpIgnoreCase("COM") == 0 or
     base[0 ..< 3].cmpIgnoreCase("LPT") == 0) and
    base[3] in {'1' .. '9'}

proc validWindowsPath(s: string; quoted: bool): bool =
  if s.len == 0 or s[0] in {'/', '\\'}: return false
  let drive = isDriveAbsolute(s)
  for i, c in s:
    if c in {'<', '>', '"', '|', '?', '*'} or uint8(c) < 0x20:
      return false
    if c == ':' and not (drive and i == 1): return false
    if c in Whitespace and not quoted: return false
  # Trailing dots/spaces are normalized by Windows and can alias another file.
  var componentStart = 0
  for i in 0 .. s.len:
    if i == s.len or s[i] in {'/', '\\'}:
      if i > componentStart and s[i - 1] in {' ', '.'}: return false
      if reservedWindowsComponent(s[componentStart ..< i]): return false
      componentStart = i + 1
  true

proc decodeFileUri(candidate: string; platform: PastedPathPlatform;
                   path: var string): bool =
  if candidate.len < 7 or cmpIgnoreCase(candidate[0 ..< 7], "file://") != 0:
    return false
  let rest = candidate[7 ..^ 1]
  let slash = rest.find('/')
  if slash < 0: return false
  let authority = rest[0 ..< slash]
  if authority.len > 0 and cmpIgnoreCase(authority, "localhost") != 0:
    return false
  let encodedPath = rest[slash ..^ 1]
  if encodedPath.find({'?', '#'}) >= 0 or '\\' in encodedPath: return false
  for c in encodedPath:
    if c in Whitespace: return false
  var decoded = ""
  if not percentDecode(encodedPath, decoded): return false
  if decoded.len == 0 or not validUtf8(decoded) or hasForbiddenControl(decoded) or
      '\\' in decoded or decoded.startsWith("//"): return false

  if platform == pppWindows:
    # The URI form of a drive path is `/C:/...`; convert only that exact form.
    if decoded.len < 4 or decoded[0] != '/' or not isDriveAbsolute(decoded[1 ..^ 1]):
      return false
    path = decoded[1 ..^ 1].replace('/', '\\')
    if not validWindowsPath(path, quoted = true): return false
  else:
    if decoded[0] != '/': return false
    path = decoded
  true

proc unquoted(candidate: string; body: var string; quoted: var bool): bool =
  body = candidate
  quoted = false
  if body.len == 0: return false
  if body[0] in {'\'', '"'}:
    let quote = body[0]
    if body.len < 2 or body[^1] != quote: return false
    quoted = true
    body = body[1 ..< body.len - 1]
  elif '\'' in body or '"' in body:
    return false
  body.len > 0

proc validQuotedBody(body: string; quote: char; platform: PastedPathPlatform): bool =
  if body.len == 0 or body[0] in Whitespace or body[^1] in Whitespace:
    return false
  var escaped = false
  for c in body:
    if escaped:
      escaped = false
    elif c == '\\' and platform == pppPosix:
      escaped = true
    elif c == quote:
      return false
  not escaped

proc candidatePath(candidate: string; platform: PastedPathPlatform;
                   path: var string): bool =
  if candidate.len == 0 or candidate.len > MaxPastedPathBytes or
      not validUtf8(candidate): return false
  var body = ""
  var quoted = false
  if not unquoted(candidate, body, quoted): return false
  if quoted and not validQuotedBody(body, candidate[0], platform): return false
  if body.len >= 7 and cmpIgnoreCase(body[0 ..< 7], "file://") == 0:
    return decodeFileUri(body, platform, path)
  if hasUriScheme(body) and not (platform == pppWindows and
      body.len > 1 and body[1] == ':'): return false
  if body.len == 0 or hasForbiddenControl(body): return false

  if platform == pppWindows:
    if not validWindowsPath(body, quoted): return false
    path = body
    true
  else:
    var unescaped = ""
    var i = 0
    while i < body.len:
      if body[i] == '\\':
        if i + 1 >= body.len or body[i + 1] notin {' ', '\\', '\'', '"'}:
          return false
        unescaped.add body[i + 1]
        inc i, 2
      else:
        if body[i] in Whitespace and not quoted: return false
        unescaped.add body[i]
        inc i
    path = unescaped
    path.len > 0 and not hasForbiddenControl(path) and validUtf8(path)

proc recognizePastedPath*(payload: string; probe: PastedPathProbe;
                          platform = pppNative): PastedPathResult =
  ## Recognize exactly one local regular file. All failure paths return the
  ## original payload and never call the probe for an ambiguous candidate.
  result = textResult(payload)
  if probe == nil or payload.len > MaxPastedPathBytes: return
  let actualPlatform = if platform == pppNative: nativePlatform() else: platform
  let candidate = payload.strip()
  if candidate.len == 0 or '\n' in candidate or '\r' in candidate: return

  var path = ""
  if not candidatePath(candidate, actualPlatform, path): return
  if path.len == 0 or path.len > MaxPastedPathBytes or
      not validUtf8(path) or hasForbiddenControl(path): return
  let kind = try: probe(path) except CatchableError: ppfMissing
  if kind == ppfRegularFile:
    result = PastedPathResult(originalText: payload, kind: pprLocalFile, path: path)

proc recognizeStructuredPath*(path: string; probe: PastedPathProbe;
    platform = pppNative): PastedPathResult =
  ## Validate an already-normalized path supplied as structured backend data.
  ## Unlike pasted payloads, spaces, quotes, and POSIX backslashes are literal
  ## path bytes and need no shell-like quoting or unescaping.
  result = textResult(path)
  if probe == nil or path.len == 0 or path.len > MaxPastedPathBytes or
      not validUtf8(path) or hasForbiddenControl(path): return
  let actualPlatform = if platform == pppNative: nativePlatform() else: platform
  if actualPlatform == pppWindows and not validWindowsPath(path, quoted = true):
    return
  let kind = try: probe(path) except CatchableError: ppfMissing
  if kind == ppfRegularFile:
    result = PastedPathResult(originalText: path, kind: pprLocalFile, path: path)

proc recognizePastedPath*(payload: string): PastedPathResult =
  recognizePastedPath(payload, nativeProbe, pppNative)
