param(
  [Parameter(Mandatory = $true)][string]$Mode,
  [string]$Path = '',
  [string]$Text = ''
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function Save-Clipboard($Directory) {
  $data = [Windows.Forms.Clipboard]::GetDataObject()
  if ($null -eq $data) {
    [IO.Directory]::CreateDirectory($Directory) | Out-Null
    [IO.File]::WriteAllText((Join-Path $Directory 'empty'), '1')
    return
  }
  $formats = @($data.GetFormats() | Sort-Object)
  $entries = @()
  foreach ($format in $formats) {
    $safe = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($format))
    $safe = $safe.TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $value = $data.GetData($format)
    $bytes = $null
    if ($value -is [byte[]]) { $bytes = $value }
    elseif ($value -is [IO.MemoryStream]) { $bytes = $value.ToArray() }
    elseif ($value -is [string]) { $bytes = [Text.Encoding]::UTF8.GetBytes($value) }
    elseif ($value -is [string[]]) {
      $bytes = [Text.Encoding]::UTF8.GetBytes(($value -join "`n"))
    } elseif ($value -is [Drawing.Image]) {
      $stream = [IO.MemoryStream]::new()
      $value.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
      $bytes = $stream.ToArray()
      $stream.Dispose()
    }
    if ($null -eq $value) {
      throw "cannot back up null format $format"
    }
    if ($null -ne $bytes) {
      $entries += [PSCustomObject]@{ Format = $format; Safe = $safe; Bytes = $bytes }
    } else {
      throw "cannot back up object format $format ($($value.GetType().FullName)); refusing to risk clipboard loss"
    }
  }
  # Publish only a complete backup. A failed read must not leave a partial
  # directory that cleanup could mistake for a restorable clipboard.
  if (Test-Path $Directory) { throw "backup directory already exists: $Directory" }
  [IO.Directory]::CreateDirectory($Directory) | Out-Null
  [IO.File]::WriteAllLines((Join-Path $Directory 'formats.txt'), $formats,
    [Text.UTF8Encoding]::new($false))
  foreach ($entry in $entries) {
    [IO.File]::WriteAllBytes((Join-Path $Directory ($entry.Safe + '.bin')), $entry.Bytes)
  }
}

if ($Mode -eq 'backup') {
  Save-Clipboard $Path
  return
}
if ($Mode -eq 'restore') {
  # Build one DataObject before clearing the live clipboard. Any incomplete or
  # unsupported backup aborts before destruction of the current contents.
  $formatFile = Join-Path $Path 'formats.txt'
  if (-not (Test-Path $formatFile)) {
    if (Test-Path (Join-Path $Path 'empty')) {
      [Windows.Forms.Clipboard]::Clear()
      return
    }
    throw 'clipboard backup is incomplete'
  }
  $formats = [IO.File]::ReadAllLines($formatFile)
  $restored = [Windows.Forms.DataObject]::new()
  foreach ($format in $formats) {
    $safe = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($format))
    $safe = $safe.TrimEnd('=').Replace('+', '-').Replace('/', '_')
    $file = Join-Path $Path ($safe + '.bin')
    $typeFile = Join-Path $Path ($safe + '.type')
    if (Test-Path $typeFile) { throw "cannot restore object format $format" }
    if (-not (Test-Path $file)) { throw "missing backup for $format" }
    $bytes = [IO.File]::ReadAllBytes($file)
    if ($format -eq [Windows.Forms.DataFormats]::FileDrop) {
      $paths = [Text.Encoding]::UTF8.GetString($bytes).Split("`n")
      $files = [Collections.Specialized.StringCollection]::new()
      foreach ($item in $paths) { [void]$files.Add($item) }
      $restored.SetFileDropList($files)
    } elseif ($format -eq [Windows.Forms.DataFormats]::UnicodeText -or
        $format -eq [Windows.Forms.DataFormats]::Text) {
      $restored.SetData($format, $false, [Text.Encoding]::UTF8.GetString($bytes))
    } elseif ($format -eq [Windows.Forms.DataFormats]::Bitmap) {
      $stream = [IO.MemoryStream]::new($bytes, $false)
      $image = [Drawing.Image]::FromStream($stream)
      $restored.SetData($format, $false, $image)
    } else {
      $restored.SetData($format, $false, [IO.MemoryStream]::new($bytes, $false))
    }
  }
  [Windows.Forms.Clipboard]::Clear()
  [Windows.Forms.Clipboard]::SetDataObject($restored, $true)
  return
}

[Windows.Forms.Clipboard]::Clear()
switch ($Mode) {
  'empty' { return }
  'text' {
    $data = [Windows.Forms.DataObject]::new()
    $data.SetData([Windows.Forms.DataFormats]::UnicodeText, $false, [string]$Text)
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    return
  }
  'file' {
    $drop = [Windows.Forms.DataObject]::new()
    $files = [Collections.Specialized.StringCollection]::new()
    [void]$files.Add($Path)
    $drop.SetFileDropList($files)
    [Windows.Forms.Clipboard]::SetDataObject($drop, $true)
    return
  }
  'bitmap' {
    $image = [Drawing.Image]::FromFile($Path)
    try { [Windows.Forms.Clipboard]::SetImage($image) } finally { $image.Dispose() }
    return
  }
  'dib' {
    $bmpBytes = [IO.File]::ReadAllBytes($Path)
    if ($bmpBytes.Length -lt 54 -or $bmpBytes[0] -ne 0x42 -or $bmpBytes[1] -ne 0x4d) {
      throw 'DIB fixture must be a BMP file'
    }
    # CF_DIB contains BITMAPINFOHEADER, palette/masks, then pixels. It omits
    # only the 14-byte BITMAPFILEHEADER; bfOffBits is a file offset, not the
    # location of the DIB header.
    $offset = 14
    $dib = [byte[]]::new($bmpBytes.Length - $offset)
    [Array]::Copy($bmpBytes, $offset, $dib, 0, $dib.Length)
    $data = [Windows.Forms.DataObject]::new()
    $format = [Windows.Forms.DataFormats]::GetFormat('DeviceIndependentBitmap')
    $data.SetData($format.Name, $false, [IO.MemoryStream]::new($dib, $false))
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    return
  }
  'dibv5' {
    $bmpBytes = [IO.File]::ReadAllBytes($Path)
    $dib = [byte[]]::new($bmpBytes.Length - 14)
    [Array]::Copy($bmpBytes, 14, $dib, 0, $dib.Length)
    $data = [Windows.Forms.DataObject]::new()
    $format = [Windows.Forms.DataFormats]::GetFormat('DIBV5')
    $data.SetData($format.Name, $false, [IO.MemoryStream]::new($dib, $false))
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    return
  }
  'legacy-text' {
    $data = [Windows.Forms.DataObject]::new()
    $data.SetData([Windows.Forms.DataFormats]::Text, $false, [string]$Text)
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    return
  }
  'raw-png' {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $data = [Windows.Forms.DataObject]::new()
    $format = [Windows.Forms.DataFormats]::GetFormat('PNG')
    $data.SetData($format.Name, $false, [IO.MemoryStream]::new($bytes, $false))
    [Windows.Forms.Clipboard]::SetDataObject($data, $true)
    return
  }
  'file-with-thumbnail' {
    $drop = [Windows.Forms.DataObject]::new()
    $files = [Collections.Specialized.StringCollection]::new()
    [void]$files.Add($Path)
    $drop.SetFileDropList($files)
    $image = [Drawing.Image]::FromFile($Path)
    $drop.SetData([Windows.Forms.DataFormats]::Bitmap, $false, $image)
    [Windows.Forms.Clipboard]::SetDataObject($drop, $true)
    $image.Dispose()
    return
  }
  'multiple-files' {
    $drop = [Windows.Forms.DataObject]::new()
    $files = [Collections.Specialized.StringCollection]::new()
    [void]$files.Add($Path)
    [void]$files.Add($Path)
    $drop.SetFileDropList($files)
    [Windows.Forms.Clipboard]::SetDataObject($drop, $true)
    return
  }
  default { throw "unknown fixture mode $Mode" }
}
