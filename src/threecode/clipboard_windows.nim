## Windows clipboard acquisition through Windows PowerShell in STA mode.
## Included by clipboard.nim on Windows and directly by deterministic tests.
##
## One PowerShell process reads one IDataObject snapshot. A file drop is
## returned before inspecting any accompanying thumbnail. Otherwise bitmap/DIB
## data is returned before lower-priority representations and Unicode text.
## Bitmap and DIB representations are decoded with GDI+ and encoded as PNG;
## other encoded image formats retain their bytes. The response uses a small
## length-prefixed binary frame written directly to stdout, so NULs, invalid
## UTF-8 image bytes, CRLF text, and Unicode paths are not console-encoded or
## shell-interpolated. No temporary file or mandatory external helper is used.

import std/base64

const
  WindowsClipboardTimeoutMs* = 10_000
    ## Cold Windows PowerShell and GDI+ initialization takes 2–3 seconds on
    ## beck and approached the original five-second deadline under load. Keep
    ## a firm per-read bound with forced cleanup, but do not report normal cold
    ## startup as a clipboard failure. This is per process invocation.
  MaxWindowsClipboardFrameBytes* = MaxClipboardImageBytes +
    MaxClipboardTextBytes + MaxPastedPathBytes + 64 * 1024
    ## Only one representation is emitted. This allows the largest image plus
    ## framing and diagnostic fields without permitting unbounded allocation.
  MaxWindowsClipboardTransportBytes* = MaxWindowsClipboardFrameBytes + 4096
  MaxWindowsClipboardDibBytes* = 161_048_576
    ## CF_DIB is uncompressed. Bound it before constructing a BMP header;
    ## 40,000,000 32-bit pixels plus headers/palette is the absolute ceiling.
  WindowsClipboardMagic* = "3CWP"
    ## Binary protocol magic: 3code Windows PowerShell, version 1 framing.

## The script contains no clipboard-derived interpolation. Clipboard values
## are written as bytes, never evaluated as PowerShell. File drops deliberately
## precede GetImage()/ContainsImage(), because Explorer also exposes thumbnails
## and basename text for copied files. The frontend's acquireClipboard still
## applies raw-image > file > text priority to the returned snapshot.
const WindowsClipboardScript* = """
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$script:utf8 = [Text.UTF8Encoding]::new($false, $true)
function Write-Field([byte[]]$Value) {
  if ($null -eq $Value) { $Value = [byte[]]::new(0) }
  $length = [BitConverter]::GetBytes([int32]$Value.Length)
  $script:output.Write($length, 0, 4)
  if ($Value.Length -gt 0) { $script:output.Write($Value, 0, $Value.Length) }
}
function Write-TextField([string]$Value, [int]$MaximumBytes) {
  if ($null -eq $Value) { $Value = '' }
  # GetByteCount checks the exact limit without allocating an oversized byte
  # array. Strict encoding rejects invalid UTF-16 instead of replacing it.
  $byteCount = $script:utf8.GetByteCount($Value)
  if ($byteCount -gt $MaximumBytes) { throw 'clipboard text field exceeds the input limit' }
  Write-Field ($script:utf8.GetBytes($Value))
}
try {
  $data = [System.Windows.Forms.Clipboard]::GetDataObject()
  if ($null -eq $data) { throw 'clipboard data object unavailable' }
  $script:output = [Console]::OpenStandardOutput()
  $magic = [Text.Encoding]::ASCII.GetBytes('3CWP')
  $script:output.Write($magic, 0, $magic.Length)

  $files = $null
  $hasFiles = $data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)
  if ($hasFiles) {
    $files = $data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
    # A file drop is a StringCollection. Reject ambiguity before using items.
    if ($null -ne $files -and $files.Count -gt 1) {
      throw 'multiple clipboard file references'
    }
  }

  $formats = [System.Windows.Forms.DataFormats]::GetFormat('DeviceIndependentBitmap')
  $formatsV5 = [System.Windows.Forms.DataFormats]::GetFormat('DIBV5')
  $hasDib = $data.GetDataPresent($formats.Name)
  $hasDibV5 = $data.GetDataPresent($formatsV5.Name)
  $hasAnyDib = $hasDib -or $hasDibV5
  $hasBitmap = $data.GetDataPresent([System.Windows.Forms.DataFormats]::Bitmap)
  # A copied file can also expose a thumbnail. In that specific case return the
  # file before consuming the image. A genuine screenshot/bitmap without a file
  # remains the raw-image representation and wins in acquireClipboard.
  if ($hasFiles -and ($hasAnyDib -or $hasBitmap)) {
    if ($null -eq $files -or $files.Count -ne 1) {
      throw 'multiple clipboard file references'
    }
    $script:output.WriteByte(3)
    Write-TextField ([string]$files[0]) 32768
    Write-TextField '' 0
    $script:output.WriteByte(0)
    $script:output.Flush()
    return
  }
  if ($hasAnyDib -or $hasBitmap) {
    $image = $null
    $memory = $null
    try {
      if ($hasAnyDib) {
        $dibFormat = $formatsV5
        if ($hasDib) { $dibFormat = $formats }
        $dib = $data.GetData($dibFormat.Name)
        if ($dib -is [IO.MemoryStream]) {
          $memory = $dib
        } elseif ($dib -is [byte[]]) {
          $memory = [IO.MemoryStream]::new($dib, $false)
        } else {
          throw 'unsupported DIB representation'
        }
        # CF_DIB omits BITMAPFILEHEADER. GDI+ needs that 14-byte header to
        # decode the DIB; Image.FromStream alone rejects raw clipboard DIBs.
        if ($memory.Length -lt 40 -or $memory.Length -gt 161048576) {
          throw 'DIB size is outside the input limit'
        }
        $dibBytes = $memory.ToArray()
        $headerSize = [BitConverter]::ToInt32($dibBytes, 0)
        if ($headerSize -lt 40 -or $headerSize -gt $dibBytes.Length) {
          throw 'DIB header is invalid'
        }
        $bitsPerPixel = [BitConverter]::ToInt16($dibBytes, 14)
        if ($bitsPerPixel -ne 1 -and $bitsPerPixel -ne 4 -and $bitsPerPixel -ne 8 -and
            $bitsPerPixel -ne 16 -and $bitsPerPixel -ne 24 -and $bitsPerPixel -ne 32) {
          throw 'DIB pixel format is invalid'
        }
        $compression = [BitConverter]::ToInt32($dibBytes, 16)
        $colorsUsed = [BitConverter]::ToInt32($dibBytes, 32)
        $paletteBytes = 0
        if ($headerSize -eq 40 -and $compression -eq 3) { $paletteBytes += 12 }
        if ($bitsPerPixel -le 8) {
          $colors = $colorsUsed
          if ($colors -eq 0) { $colors = 1 -shl $bitsPerPixel }
          if ($colors -lt 0 -or $colors -gt 256) { throw 'DIB palette is invalid' }
          $paletteBytes += $colors * 4
        }
        $pixelOffset = 14 + $headerSize + $paletteBytes
        if ($pixelOffset -gt $dibBytes.Length + 14) { throw 'DIB palette is truncated' }
        $width = [BitConverter]::ToInt32($dibBytes, 4)
        $signedHeight = [BitConverter]::ToInt32($dibBytes, 8)
        if ($signedHeight -eq [int32]::MinValue) { throw 'DIB height is invalid' }
        $height = [Math]::Abs($signedHeight)
        if ($width -le 0 -or $height -le 0 -or
            $width -gt [math]::Floor(40000000 / $height)) {
          throw 'clipboard image dimensions exceed the input limit'
        }
        $length = $dibBytes.Length + 14
        $fileBytes = [byte[]]::new($length)
        $fileBytes[0] = 0x42
        $fileBytes[1] = 0x4d
        $offsetBytes = [BitConverter]::GetBytes([int32]$pixelOffset)
        $sizeBytes = [BitConverter]::GetBytes([int32]$length)
        [Array]::Copy($sizeBytes, 0, $fileBytes, 2, 4)
        [Array]::Copy($offsetBytes, 0, $fileBytes, 10, 4)
        [Array]::Copy($dibBytes, 0, $fileBytes, 14, $dibBytes.Length)
        $memory.Dispose()
        $memory = [IO.MemoryStream]::new($fileBytes, $false)
        $image = [Drawing.Image]::FromStream($memory, $false, $false)
      } else {
        $value = $data.GetData([System.Windows.Forms.DataFormats]::Bitmap)
        if ($value -is [Drawing.Image]) { $image = $value }
        else { throw 'unsupported bitmap representation' }
      }
      if ($null -eq $image) { throw 'clipboard bitmap offer disappeared' }
      if ($image.Width -le 0 -or $image.Height -le 0 -or
          $image.Width -gt [math]::Floor(40000000 / $image.Height)) {
        throw 'clipboard image dimensions exceed the input limit'
      }
      $png = [IO.MemoryStream]::new()
      try {
        $image.Save($png, [Drawing.Imaging.ImageFormat]::Png)
        if ($png.Length -le 0 -or $png.Length -gt 16777216) {
          throw 'PNG output exceeds the input limit'
        }
        $script:output.WriteByte(2)
        Write-TextField 'image/png' 64
        Write-Field $png.ToArray()
      } finally { $png.Dispose() }
    } finally {
      if ($null -ne $image) { $image.Dispose() }
      if ($null -ne $memory) { $memory.Dispose() }
    }
    $script:output.Flush()
    return
  }

  if ($hasFiles) {
    if ($null -eq $files -or $files.Count -ne 1) {
      throw 'multiple clipboard file references'
    }
    $script:output.WriteByte(3)
    Write-TextField ([string]$files[0]) 32768
    Write-TextField '' 0
    $script:output.WriteByte(0)
    $script:output.Flush()
    return
  }

  $imageFormats = @(
    @('PNG', 'image/png'),
    @('JPEG', 'image/jpeg'),
    @('JPG', 'image/jpeg'),
    @('GIF', 'image/gif'),
    @('WEBP', 'image/webp'),
    @('BMP', 'image/bmp')
  )
  foreach ($candidate in $imageFormats) {
    $format = [System.Windows.Forms.DataFormats]::GetFormat($candidate[0])
    if ($data.GetDataPresent($format.Name)) {
      $value = $data.GetData($format.Name)
      $bytes = $null
      if ($value -is [IO.MemoryStream]) {
        if ($value.Length -le 0 -or $value.Length -gt 16777216) {
          throw 'encoded image exceeds the input limit'
        }
        $bytes = $value.ToArray()
      } elseif ($value -is [byte[]]) { $bytes = $value }
      if ($null -eq $bytes -or $bytes.Length -le 0 -or $bytes.Length -gt 16777216) {
        throw 'unsupported or oversized encoded image representation'
      }
      $script:output.WriteByte(2)
      Write-TextField $candidate[1] 64
      Write-Field $bytes
      $script:output.Flush()
      return
    }
  }

  $textFormat = [System.Windows.Forms.DataFormats]::UnicodeText
  if (-not $data.GetDataPresent($textFormat)) {
    $textFormat = [System.Windows.Forms.DataFormats]::Text
  }
  if ($data.GetDataPresent($textFormat)) {
    $text = $data.GetData($textFormat)
    if ($null -eq $text) { throw 'clipboard text offer disappeared' }
    $script:output.WriteByte(4)
    Write-TextField ([string]$text) 524288
    $script:output.Flush()
    return
  }
  $script:output.WriteByte(1)
  $script:output.Flush()
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
} finally {
  if ($null -ne $script:output) { $script:output.Dispose() }
}
"""

type
  WindowsFrameReader = object
    data: string
    position: int

proc readBytes(reader: var WindowsFrameReader; count: int): string =
  if count < 0 or count > reader.data.len - reader.position:
    raise newException(ValueError, "truncated clipboard frame")
  result = reader.data[reader.position ..< reader.position + count]
  inc reader.position, count

proc readByte(reader: var WindowsFrameReader): char =
  readBytes(reader, 1)[0]

proc readLength(reader: var WindowsFrameReader): int =
  let bytes = readBytes(reader, 4)
  var value = 0'u32
  for i in 0 ..< 4:
    value = value or (uint32(uint8(bytes[i])) shl (i * 8))
  if value > uint32(high(int)):
    raise newException(ValueError, "clipboard field is too large")
  int(value)

proc readField(reader: var WindowsFrameReader; maxBytes: int): string =
  let length = readLength(reader)
  if length > maxBytes:
    raise newException(ValueError, "clipboard field exceeds the input limit")
  readBytes(reader, length)

proc validClipboardUtf8(s: string): bool =
  ## Structured paths and text must be valid UTF-8. Recognition repeats strict
  ## path validation; this check also protects ordinary text before insertion.
  var i = 0
  while i < s.len:
    let b0 = uint8(s[i])
    if b0 <= 0x7f:
      inc i
    elif b0 >= 0xc2 and b0 <= 0xdf:
      if i + 1 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 2
    elif b0 == 0xe0:
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0xa0'u8 .. 0xbf'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 3
    elif (b0 >= 0xe1 and b0 <= 0xec) or (b0 >= 0xee and b0 <= 0xef):
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xbf'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 3
    elif b0 == 0xed:
      if i + 2 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0x9f'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 3
    elif b0 == 0xf0:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x90'u8 .. 0xbf'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 4
    elif b0 >= 0xf1 and b0 <= 0xf3:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0xbf'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 4
    elif b0 == 0xf4:
      if i + 3 >= s.len or uint8(s[i + 1]) notin 0x80'u8 .. 0x8f'u8 or
          uint8(s[i + 2]) notin 0x80'u8 .. 0xbf'u8 or
          uint8(s[i + 3]) notin 0x80'u8 .. 0xbf'u8: return false
      inc i, 4
    else:
      return false
  true

proc parseWindowsClipboardFrame(data: string): ClipboardSnapshot =
  if data.len < WindowsClipboardMagic.len + 1 or
      not data.startsWith(WindowsClipboardMagic):
    return failedSnapshot(cfMalformed, "Windows clipboard returned an invalid frame")
  var reader = WindowsFrameReader(data: data,
    position: WindowsClipboardMagic.len)
  try:
    let kind = reader.readByte()
    case kind
    of '\x01':
      if reader.position != data.len:
        raise newException(ValueError, "trailing empty-frame data")
      ClipboardSnapshot()
    of '\x02':
      let mime = reader.readField(64)
      let image = reader.readField(MaxClipboardImageBytes)
      if reader.position != data.len or image.len == 0 or mime.len == 0:
        raise newException(ValueError, "invalid image frame")
      ClipboardSnapshot(image: some(ClipboardOutcome(kind: ckImage,
        image: ClipboardImage(data: image, mimeType: mime))))
    of '\x03':
      let path = reader.readField(MaxPastedPathBytes)
      let uri = reader.readField(MaxPastedPathBytes)
      let normalized = reader.readByte()
      if reader.position != data.len or path.len == 0 or
          normalized notin {'\x00', '\x01'} or
          not validClipboardUtf8(path) or not validClipboardUtf8(uri):
        raise newException(ValueError, "invalid file frame")
      ClipboardSnapshot(file: some(ClipboardOutcome(kind: ckImageFile,
        file: ClipboardFileReference(path: path, uri: uri,
          nativeNormalized: normalized == '\x01'))))
    of '\x04':
      let text = reader.readField(MaxClipboardTextBytes)
      if reader.position != data.len or not validClipboardUtf8(text):
        raise newException(ValueError, "invalid text frame")
      ClipboardSnapshot(text: some(ClipboardOutcome(kind: ckText, text: text)))
    else:
      raise newException(ValueError, "unknown clipboard frame")
  except CatchableError:
    failedSnapshot(cfMalformed, "Windows clipboard returned an invalid frame")

proc windowsClipboardSnapshot*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder;
    started: var bool): ClipboardSnapshot {.raises: [].} =
  started = false
  try:
    let executable = finder("powershell.exe")
    let powershell = if executable.len > 0: executable else: finder("powershell")
    if powershell.len == 0:
      return failedSnapshot(cfUnavailable, "Windows PowerShell is unavailable")
    # EncodedCommand transports our fixed UTF-16LE script without a shell and
    # without placing clipboard values or untrusted paths in process arguments.
    var wide = newStringOfCap(WindowsClipboardScript.len * 2)
    for rune in WindowsClipboardScript.runes:
      let value = rune.int
      if value <= 0xffff:
        wide.add chr(value and 0xff)
        wide.add chr((value shr 8) and 0xff)
      else:
        let supplementary = value - 0x10000
        for unit in [0xd800 + (supplementary shr 10),
            0xdc00 + (supplementary and 0x3ff)]:
          wide.add chr(unit and 0xff)
          wide.add chr((unit shr 8) and 0xff)
    let encoded = base64.encode(wide)
    let processResult = run(powershell,
      @["-NoLogo", "-NoProfile", "-NonInteractive", "-STA",
        "-EncodedCommand", encoded],
      MaxWindowsClipboardTransportBytes, WindowsClipboardTimeoutMs)
    started = processResult.started or processResult.kind != hprUnavailable
    if processResult.kind != hprCompleted:
      return failedSnapshot(processFailure(processResult),
        "Windows clipboard helper did not complete")
    if processResult.exitCode != 0:
      var detail = processResult.error.strip().replace('\r', ' ').replace('\n', ' ')
      if detail.len > 256:
        detail.setLen(256)
      return failedSnapshot(cfRejected, "Windows clipboard read failed" &
        (if detail.len > 0: ": " & detail else: ""))
    parseWindowsClipboardFrame(processResult.output)
  except CatchableError:
    failedSnapshot(cfRejected, "Windows clipboard read failed")

proc windowsClipboardSnapshot*(run: ClipboardProcessRunner;
    finder: ClipboardExecutableFinder): ClipboardSnapshot {.raises: [].} =
  var started = false
  windowsClipboardSnapshot(run, finder, started)

proc nativeWindowsClipboardBackend*(): ClipboardBackend =
  result = proc(): ClipboardSnapshot {.closure, gcsafe, raises: [].} =
    windowsClipboardSnapshot(runClipboardProcess, findClipboardExecutable)

proc windowsClipboardAvailable*(): bool =
  findExe("powershell.exe").len > 0 or findExe("powershell").len > 0
