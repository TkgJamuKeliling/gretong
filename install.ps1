#Requires -Version 5.1
<#
.SYNOPSIS
  gretong installer for Windows.

.DESCRIPTION
  Downloads the archive for this machine, verifies it against SHA256SUMS,
  installs gretong to %LOCALAPPDATA%\Programs\gretong, adds that directory
  to the user PATH, keeps the store private to the owner, and prints the
  installed version.

  Run install.cmd for the user-facing entry point. This file is also attached
  to each release.
#>
[CmdletBinding()]
param(
  [string]$Tag = '',
  [switch]$Check,
  [switch]$DryRun,
  [switch]$Help
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$Repo = 'TkgJamuKeliling/gretong'
$Prog = 'gretong'
$BinDir = if ($env:GRETONG_BIN_DIR) { $env:GRETONG_BIN_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\gretong' }
$Target = Join-Path $BinDir "$Prog.exe"
$HomeDir = if ($env:GRETONG_HOME) { $env:GRETONG_HOME } else { Join-Path $env:USERPROFILE '.gretong' }
$Store = Join-Path $HomeDir 'store'
$Asset = "$Prog-x86_64-pc-windows-gnu.tar.gz"
$ArchiveDir = "$Prog-x86_64-pc-windows-gnu"

$Temp = $null
$LocalBase = ''
$Release = ''
$Base = ''
$Machine = ''
$Format = ''
$Checksum = ''
$VersionLine = ''
$PathStatus = ''
$ServiceStatus = 'not running'
$ServiceWasRunning = $false
$DownloadStatus = ''
$DownloadOk = $false
$ReadOnly = $false

function Write-Row {
  param([string]$Label, [string]$Value)
  Write-Host ('{0,-9} {1}' -f $Label, $Value)
}

function Show-Usage {
  @"
gretong installer

Usage:
  install.cmd [--tag <tag>] [--check] [--dry-run] [--help]
  powershell -File install.ps1 [-Tag <tag>] [-Check] [-DryRun] [-Help]

Options:
  --tag, -Tag <tag>   Install a specific release (for example v1.0.0)
  --check, -Check     Report what would happen; no changes, no download
  --dry-run, -DryRun  Print the install plan; no changes, no download
  --help, -Help       Show this help

Downloads from:
  https://github.com/$Repo/releases
"@ | Write-Host
}

function Invoke-Download {
  param([string]$Url, [string]$OutFile, [int]$Retries = 3)
  if ($script:LocalBase) {
    $name = Split-Path -Leaf $Url
    $source = Join-Path $script:LocalBase $name
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "not found: $source" }
    Copy-Item -LiteralPath $source -Destination $OutFile -Force
    return
  }
  for ($i = 1; $i -le $Retries; $i++) {
    try {
      Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile -ErrorAction Stop
      return
    } catch {
      if ($i -eq $Retries) { throw }
      Start-Sleep -Seconds (2 * $i)
    }
  }
}

function Get-Sha256 {
  param([string]$Path)
  (Get-FileHash -Algorithm SHA256 -Path $Path).Hash.ToLowerInvariant()
}

function Get-MachineArch {
  $osArch = ''
  try {
    $osArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
  } catch {}
  switch ($osArch) {
    'X64' { return 'x64' }
    'Arm64' { throw 'Windows on ARM64 does not have a release asset; only x86_64 Windows is supported.' }
    'X86' { throw '32-bit Windows is not supported; use 64-bit Windows.' }
    'Arm' { throw '32-bit ARM Windows is not supported.' }
  }

  $arch = $env:PROCESSOR_ARCHITEW6432
  if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
  if (-not $arch) { throw 'could not determine the CPU architecture' }
  if ($arch.ToUpperInvariant() -eq 'AMD64') { return 'x64' }
  throw "unsupported CPU: $arch (only x86_64 Windows is supported)"
}

function Get-PeMachine {
  param([string]$Path)
  $stream = [IO.File]::OpenRead($Path)
  $reader = New-Object -TypeName IO.BinaryReader -ArgumentList $stream
  try {
    if ($stream.Length -lt 64) { return 'too-small' }
    $stream.Position = 0
    if ($reader.ReadUInt16() -ne 0x5A4D) { return 'not-pe' }
    $stream.Position = 0x3C
    $peOffset = $reader.ReadInt32()
    if ($peOffset -lt 0 -or $peOffset -gt ($stream.Length - 24)) { return 'truncated' }
    $stream.Position = $peOffset
    if ($reader.ReadUInt32() -ne 0x00004550) { return 'not-pe' }
    $machine = $reader.ReadUInt16()
    switch ($machine) {
      0x8664 { return 'x64' }
      0xAA64 { return 'arm64' }
      0x014C { return 'x86' }
      default { return ('other-0x{0:X4}' -f $machine) }
    }
  } finally {
    $reader.Dispose()
  }
}

function Get-UserPathValue {
  $key = $null
  try {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
    if (-not $key) { return $null }
    $raw = $key.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $raw) { return $null }
    $kind = $key.GetValueKind('Path')
    return [pscustomobject]@{ Value = [string]$raw; Kind = $kind }
  } catch {
    return $null
  } finally {
    if ($key) { $key.Dispose() }
  }
}

function Test-UserPathContainsBin {
  $current = Get-UserPathValue
  if (-not $current -or -not $current.Value) { return $false }
  $expanded = [Environment]::ExpandEnvironmentVariables($current.Value)
  foreach ($part in $expanded.Split(';')) {
    if ($part -and ($part.TrimEnd('\') -ieq $BinDir.TrimEnd('\'))) { return $true }
  }
  return $false
}

function Add-UserPath {
  try {
    if (Test-UserPathContainsBin) {
      $script:PathStatus = 'already on user PATH'
    } else {
      $current = Get-UserPathValue
      $userPath = ''
      if ($current) { $userPath = $current.Value.TrimEnd(';') }
      if ($userPath) { $newPath = "$BinDir;$userPath" } else { $newPath = $BinDir }
      $kind = [Microsoft.Win32.RegistryValueKind]::String
      if ($current -and $current.Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString) {
        $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
      }
      $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
      if (-not $key) { $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment') }
      try {
        $key.SetValue('Path', $newPath, $kind)
      } finally {
        $key.Dispose()
      }
      $script:PathStatus = 'added to user PATH'
      try {
        Add-Type -Namespace Win32 -Name NativeMethods -MemberDefinition @'
[DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Auto)]
public static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint Msg, UIntPtr wParam, string lParam, uint fuFlags, uint uTimeout, out UIntPtr lpdwResult);
'@
        $result = [UIntPtr]::Zero
        [Win32.NativeMethods]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result) | Out-Null
      } catch {}
    }
  } catch {
    $script:PathStatus = "could not update user PATH: $($_.Exception.Message)"
    Write-Warning "could not update the user PATH. Add $BinDir manually."
  }

  $has = $false
  foreach ($part in $env:Path.Split(';')) {
    if ($part -and ($part.TrimEnd('\') -ieq $BinDir.TrimEnd('\'))) { $has = $true; break }
  }
  if (-not $has) { $env:Path = "$BinDir;$env:Path" }
}

function Get-ServiceState {
  $script:ServiceWasRunning = $false
  $script:ServiceStatus = 'not running'
  if (Test-Path $Target) {
    try {
      $out = & $Target status 2>$null
      if ($LASTEXITCODE -eq 0) {
        $first = (($out | Out-String).Trim() -split '\r?\n')[0]
        if ($first -like 'gretong: running*') {
          $script:ServiceWasRunning = $true
          $script:ServiceStatus = $first
        } elseif ($first -like 'gretong: stopped*') {
          $script:ServiceStatus = 'not running'
        } else {
          $script:ServiceStatus = 'unknown'
        }
        return
      }
    } catch {}
    $script:ServiceStatus = 'unknown (installed binary did not run)'
  }
}

function Stop-ServiceIfRunning {
  if (-not $ServiceWasRunning) { return }
  & $Target stop 2>$null | Out-Null
  if ($LASTEXITCODE -ne 0) {
    throw "could not stop the running service. Run '$Target stop' and try again."
  }
  $script:ServiceStatus = 'stopped for upgrade'
}

function Start-ServiceIfWasRunning {
  if (-not $ServiceWasRunning) { return }
  $out = & $Target start 2>$null
  if ($LASTEXITCODE -eq 0) {
    $first = @($out)[0]
    if ($first) { $script:ServiceStatus = "restarted ($first)" } else { $script:ServiceStatus = 'restarted' }
    return
  }
  $script:ServiceStatus = 'stopped (start failed)'
  Write-Warning "could not restart the service; run: $Target start"
}

function Install-Binary {
  param([string]$File)
  if (-not (Test-Path $BinDir)) {
    New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
  }
  $backup = Join-Path $BinDir ".$Prog.previous.exe"
  $hadOld = $false
  if (Test-Path $Target) {
    if (Test-Path $backup) { Remove-Item $backup -Force -ErrorAction SilentlyContinue }
    for ($i = 0; $i -lt 10; $i++) {
      try {
        Move-Item -Force -Path $Target -Destination $backup -ErrorAction Stop
        break
      } catch {
        if ($i -eq 9) { throw "could not move the old binary out of the way: $Target" }
        Start-Sleep -Milliseconds 300
      }
    }
    $hadOld = $true
  } elseif (Test-Path $backup) {
    $hadOld = $true
  }

  try {
    Copy-Item -Force -Path $File -Destination $Target -ErrorAction Stop
    Unblock-File -Path $Target -ErrorAction SilentlyContinue
    $version = & $Target --version 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0) {
      $text = (($version | Out-String).Trim())
      if (-not $text) { $text = '(no output)' }
      throw "the new binary did not run (exit $code):`n$text"
    }
    $text = (($version | Out-String).Trim())
    if (-not $text -or -not $text.StartsWith("$Prog ")) {
      throw 'the new binary ran but printed no version.'
    }
    $script:VersionLine = ($text -split '\r?\n')[0]
  } catch {
    if (Test-Path $Target) { Remove-Item $Target -Force -ErrorAction SilentlyContinue }
    if ($hadOld -and (Test-Path $backup)) {
      Move-Item -Force -Path $backup -Destination $Target -ErrorAction SilentlyContinue
      if ($ServiceWasRunning) { try { & $Target start 2>$null | Out-Null } catch {} }
    }
    throw "install failed: $($_.Exception.Message)`nRolled back to the previous binary."
  }
  if (Test-Path $backup) { Remove-Item $backup -Force -ErrorAction SilentlyContinue }
}

function Set-Store {
  New-Item -ItemType Directory -Force -Path $HomeDir | Out-Null
  New-Item -ItemType Directory -Force -Path $Store | Out-Null
  $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
  icacls $HomeDir /inheritance:r /grant:r "${me}:(OI)(CI)F" | Out-Null
  icacls $Store /inheritance:r /grant:r "${me}:(OI)(CI)F" | Out-Null
  $key = Join-Path $Store 'key.bin'
  if (Test-Path $key) {
    icacls $key /inheritance:r /grant:r "${me}:F" | Out-Null
  }
}

function Test-Download {
  $script:DownloadOk = $false
  if ($script:LocalBase) {
    $local = Join-Path $script:LocalBase $Asset
    if (Test-Path -LiteralPath $local -PathType Leaf) {
      $script:DownloadOk = $true
      $script:DownloadStatus = 'available (local)'
    } else {
      $script:DownloadStatus = 'not available (local)'
    }
    return
  }
  try {
    $response = Invoke-WebRequest -UseBasicParsing -Method Head -Uri "$Base/$Asset" -ErrorAction Stop
    if ($response.StatusCode -eq 200) {
      $script:DownloadOk = $true
      $script:DownloadStatus = 'available (200)'
    } else {
      $script:DownloadStatus = "not available (HTTP $($response.StatusCode))"
    }
  } catch {
    $status = $null
    if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    if ($status) { $script:DownloadStatus = "not available (HTTP $status)" }
    else { $script:DownloadStatus = 'unreachable' }
  }
}

function Show-Summary {
  Write-Host ''
  Write-Host 'gretong installer'
  Write-Host ''
  Write-Row 'Machine' $Machine
  Write-Row 'Asset' $Asset
  Write-Row 'Release' $Release
  if ($Checksum) { Write-Row 'Checksum' $Checksum }
  if ($Format) { Write-Row 'Format' $Format }
  if ($DownloadStatus) { Write-Row 'Download' $DownloadStatus }
  Write-Row 'Install' $Target
  Write-Row 'PATH' $PathStatus
  Write-Row 'Service' $ServiceStatus
  if ($VersionLine) { Write-Row 'Version' $VersionLine }
  Write-Host ''
}

function Show-Done {
  if ($PathStatus -like 'added*') {
    Write-Host 'Done. Open a new terminal.'
  } else {
    Write-Host 'Done.'
  }
}

try {
  if ($Help) {
    Show-Usage
    exit 0
  }

  if (-not $env:OS -or $env:OS -ne 'Windows_NT') {
    throw 'this installer is for Windows. On macOS or Linux, run install.sh.'
  }

  if ($Tag) {
    if ($Tag -notmatch '^[A-Za-z0-9._-]+$' -or $Tag -match '^-') { throw "invalid tag: $Tag" }
    if ($Tag -match '^[0-9]') { $Tag = "v$Tag" }
  }

  if ($env:GRETONG_BASE) {
    $script:LocalBase = $env:GRETONG_BASE
    $Base = $script:LocalBase
    $Release = if ($Tag) { $Tag } else { 'local' }
  } elseif ($Tag) {
    $Base = "https://github.com/$Repo/releases/download/$Tag"
    $Release = $Tag
  } else {
    $Base = "https://github.com/$Repo/releases/latest/download"
    $Release = 'latest'
  }

  $arch = Get-MachineArch
  $Machine = "Windows $arch"

  if ($Check -or $DryRun) {
    $script:ReadOnly = $true
    Get-ServiceState
    if (Test-UserPathContainsBin) {
      $PathStatus = 'already on user PATH'
    } else {
      $PathStatus = 'would add to user PATH'
    }
    if ($Check) {
      Test-Download
    } else {
      $DownloadStatus = "would download $Base/$Asset"
    }
    Show-Summary
    Write-Host 'No changes made.'
    if ($Check -and -not $DownloadOk) { exit 1 }
    exit 0
  }

  $Temp = Join-Path ([IO.Path]::GetTempPath()) ("gretong-" + [Guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Force -Path $Temp | Out-Null
  $file = Join-Path $Temp $Asset
  $sums = Join-Path $Temp 'SHA256SUMS'

  Write-Host "Downloading $Asset ($Release)..."
  try {
    Invoke-Download -Url "$Base/$Asset" -OutFile $file
    Invoke-Download -Url "$Base/SHA256SUMS" -OutFile $sums
  } catch {
    throw "could not download $Asset.`nManual download: https://github.com/$Repo/releases/latest`nAsset: $Asset`n$($_.Exception.Message)"
  }

  $expected = $null
  foreach ($line in Get-Content -Path $sums) {
    $trimmed = $line.Trim()
    if ($trimmed -match "\s+$([regex]::Escape($Asset))\s*$") {
      $expected = ($trimmed -split '\s+')[0].ToLowerInvariant()
      break
    }
  }
  if (-not $expected) { throw "SHA256SUMS has no entry for $Asset" }
  $actual = Get-Sha256 -Path $file
  if ($actual -ne $expected) {
    throw "checksum mismatch for $Asset.`n  expected: $expected`n  actual:   $actual`nThe download is incomplete or the release is broken. Try again."
  }
  $Checksum = 'OK'

  $extract = Join-Path $Temp 'extract'
  New-Item -ItemType Directory -Force -Path $extract | Out-Null
  $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
  if (-not (Test-Path -LiteralPath $tar)) { $tar = 'tar.exe' }
  & $tar -xzf $file -C $extract
  if ($LASTEXITCODE -ne 0) { throw "could not extract $Asset" }
  $binary = Join-Path (Join-Path $extract $ArchiveDir) "$Prog.exe"
  if (-not (Test-Path -LiteralPath $binary)) {
    throw "the archive does not contain $ArchiveDir\$Prog.exe"
  }

  $pe = Get-PeMachine -Path $binary
  if ($pe -ne $arch) {
    throw "the downloaded file does not match this machine.`n  file:     $Asset ($pe)`n  machine:  $Machine`nThis release asset is mislabeled or corrupt; please report it."
  }
  $Format = "PE $pe"

  Get-ServiceState
  Stop-ServiceIfRunning
  Install-Binary -File $binary
  Set-Store
  Start-ServiceIfWasRunning
  Add-UserPath

  Show-Summary
  Show-Done
  exit 0
} catch {
  Write-Host ''
  Write-Host "error: $($_.Exception.Message)" -ForegroundColor Red
  if ($Asset) {
    Write-Host ''
    Write-Host "Manual download: https://github.com/$Repo/releases/latest"
    Write-Host "Asset: $Asset"
  }
  exit 1
} finally {
  if ($Temp -and (Test-Path $Temp)) {
    Remove-Item -Recurse -Force -Path $Temp -ErrorAction SilentlyContinue
  }
}
