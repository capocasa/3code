param(
  [Parameter(Mandatory = $true)][string]$Probe,
  [Parameter(Mandatory = $true)][string]$Log,
  [Parameter(Mandatory = $true)][string]$FixtureScript,
  [Parameter(Mandatory = $true)][string]$TinyPng,
  [Parameter(Mandatory = $true)][string]$TinyBmp
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Work = Join-Path ([IO.Path]::GetTempPath()) ('imgpaste-task9-real-' + [Guid]::NewGuid().ToString('N'))
$Backup = Join-Path $Work 'original-clipboard'
$Restored = $false
$Failed = $false
$Cases = 0
$FixtureBlock = [ScriptBlock]::Create((Get-Content -Raw -LiteralPath $FixtureScript))
[IO.Directory]::CreateDirectory($Work) | Out-Null

function Write-Log([string]$Value) {
  $Value | Tee-Object -FilePath $Log -Append
}
function Invoke-Case([string]$Name, [scriptblock]$Action) {
  $script:Cases++
  Write-Log "--- case=$script:Cases name=$Name"
  try {
    & $Action
    Write-Log "case=$script:Cases name=$Name exit=0"
  } catch {
    $script:Failed = $true
    Write-Log "case=$script:Cases name=$Name exit=1 error=$($_.Exception.Message)"
  }
}
function Set-Fixture([string]$Mode, [string]$Path = '', [string]$Text = '') {
  # Execute the trusted fixture as a script block so host execution policy does
  # not alter the test. Mode/path/text remain direct parameters, never source.
  & $FixtureBlock -Mode $Mode -Path $Path -Text $Text
}

try {
  '' | Set-Content -Path $Log -Encoding ascii
  Write-Log "host=$([Environment]::MachineName) $([Environment]::OSVersion) PS=$($PSVersionTable.PSVersion)"
  Write-Log "probe=$Probe workdir=$Work"
  & $FixtureBlock -Mode backup -Path $Backup
  Write-Log 'clipboard-backup=ok'

  Invoke-Case 'initial-empty' { Set-Fixture 'empty' }
  Invoke-Case 'initial-empty-probe' { & $Probe 'empty'; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }

  Invoke-Case 'bitmap-fixture' { Set-Fixture 'bitmap' -Path $TinyPng }
  Invoke-Case 'bitmap-probe' {
    $out = Join-Path $Work 'bitmap.png'
    & $Probe image $TinyPng $out converted
    if ($LASTEXITCODE -ne 0) { throw 'probe failed' }
  }

  Invoke-Case 'dib-fixture' { Set-Fixture 'dib' -Path $TinyBmp }
  Invoke-Case 'dib-probe' {
    $out = Join-Path $Work 'dib.png'
    & $Probe image $TinyBmp $out converted
    if ($LASTEXITCODE -ne 0) { throw 'probe failed' }
  }

  Invoke-Case 'dibv5-fixture' { Set-Fixture 'dibv5' -Path $TinyBmp }
  Invoke-Case 'dibv5-probe' {
    $out = Join-Path $Work 'dibv5.png'
    & $Probe image $TinyBmp $out converted
    if ($LASTEXITCODE -ne 0) { throw 'probe failed' }
  }

  Invoke-Case 'raw-png-fixture' { Set-Fixture 'raw-png' -Path $TinyPng }
  Invoke-Case 'raw-png-probe' {
    $out = Join-Path $Work 'raw.png'
    & $Probe image $TinyPng $out
    if ($LASTEXITCODE -ne 0) { throw 'probe failed' }
  }
  Invoke-Case 'raw-png-byte-compare' {
    $expected = [IO.File]::ReadAllBytes($TinyPng)
    $actual = [IO.File]::ReadAllBytes((Join-Path $Work 'raw.png'))
    if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$expected, [byte[]]$actual)) {
      throw 'raw PNG bytes differ'
    }
  }

  $unicodeFile = Join-Path $Work "✓ image #1 'quoted' `$(not-run).png"
  Copy-Item $TinyPng $unicodeFile
  Invoke-Case 'unicode-file-fixture' { Set-Fixture 'file' -Path $unicodeFile }
  Invoke-Case 'unicode-file-probe' { & $Probe file $unicodeFile; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }
  Invoke-Case 'source-reference-unchanged' {
    $a = (Get-FileHash $TinyPng -Algorithm SHA256).Hash
    $b = (Get-FileHash $unicodeFile -Algorithm SHA256).Hash
    if ($a -ne $b) { throw 'source file changed' }
  }
  Invoke-Case 'file-with-thumbnail-fixture' { Set-Fixture 'file-with-thumbnail' -Path $unicodeFile }
  Invoke-Case 'file-with-thumbnail-probe' { & $Probe file $unicodeFile; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }

  Invoke-Case 'multiple-files-fixture' { Set-Fixture 'multiple-files' -Path $unicodeFile }
  Invoke-Case 'multiple-files-rejected' { & $Probe failure cfRejected; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }

  $text = "first line`r`nsecond ✓ line`nthird √ [Image #1]"
  Invoke-Case 'unicode-multiline-fixture' { Set-Fixture 'text' -Text $text }
  Invoke-Case 'unicode-multiline-probe' { & $Probe text $text; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }
  Invoke-Case 'empty-text-fixture' { Set-Fixture 'text' -Text '' }
  Invoke-Case 'empty-text-probe' { & $Probe text ''; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }
  $legacyText = "first line`r`nsecond ASCII line`nthird [Image #1]"
  Invoke-Case 'legacy-text-fixture' { Set-Fixture 'legacy-text' -Text $legacyText }
  Invoke-Case 'legacy-text-probe' { & $Probe text $legacyText; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }

  Invoke-Case 'final-empty' { Set-Fixture 'empty' }
  Invoke-Case 'final-empty-probe' { & $Probe empty; if ($LASTEXITCODE -ne 0) { throw 'probe failed' } }
  Write-Log "completed-cases=$Cases failures=$Failed"
} catch {
  $Failed = $true
  Write-Log "runner-error=$($_.Exception.Message)"
} finally {
  try {
    & $FixtureBlock -Mode restore -Path $Backup
    $check = Join-Path $Work 'restored-check'
    & $FixtureBlock -Mode backup -Path $check
    $before = Get-ChildItem $Backup -Recurse -File | Sort-Object FullName
    $after = Get-ChildItem $check -Recurse -File | Sort-Object FullName
    $same = $before.Count -eq $after.Count
    if ($same) {
      for ($i = 0; $i -lt $before.Count; $i++) {
        if ($before[$i].Name -ne $after[$i].Name -or
            (Get-FileHash $before[$i].FullName).Hash -ne (Get-FileHash $after[$i].FullName).Hash) {
          $same = $false; break
        }
      }
    }
    if (-not $same) { throw 'restored clipboard differs from backup' }
    $Restored = $true
    Write-Log 'cleanup clipboard-restored-verified=yes'
  } catch {
    $Failed = $true
    Write-Log "cleanup clipboard-restored-verified=no error=$($_.Exception.Message)"
  }
  if ($Restored) {
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
    if (Test-Path $Work) { $Failed = $true; Write-Log 'cleanup workdir-removed=no' }
    else { Write-Log 'cleanup workdir-removed=yes' }
  } else {
    # Preserve the only known-good backup for manual recovery. Never delete it
    # merely because restoration or verification failed.
    Write-Log "cleanup backup-preserved=$Backup"
  }
  $status = if ($Failed -or -not $Restored) { 1 } else { 0 }
  Write-Log "REAL_MATRIX_STATUS=$status"
  exit $status
}
