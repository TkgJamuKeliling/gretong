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
$WarpDir = Join-Path $HomeDir 'warp'
$WarpBin = Join-Path $WarpDir 'wireproxy.exe'
$ProxiesFile = Join-Path $HomeDir 'proxies.txt'
$WarpSlots = 4
$WarpVer = 'v1.1.3'
$WarpRelease = "https://github.com/pufferffish/wireproxy/releases/download/$WarpVer"
$ProxiesMark = '# gretong installer: exit routes (auto-provisioned)'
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
$RoutesStatus = ''
$WarpRateLimited = $false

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

function Invoke-WebFetch {
  param([string]$Url, [string]$OutFile, [int]$Retries = 3)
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

function Get-ModValue {
  param([System.Numerics.BigInteger]$Value, [System.Numerics.BigInteger]$Modulus)
  $r = [System.Numerics.BigInteger]::Remainder($Value, $Modulus)
  if ($r.Sign -lt 0) { $r = $r + $Modulus }
  return $r
}

function ConvertFrom-LittleEndian {
  param([byte[]]$Bytes)
  $buf = New-Object -TypeName byte[] -ArgumentList ($Bytes.Length + 1)
  [Array]::Copy($Bytes, $buf, $Bytes.Length)
  return [System.Numerics.BigInteger]::new([byte[]]$buf)
}

function ConvertTo-LittleEndian {
  param([System.Numerics.BigInteger]$Value, [int]$Length)
  $raw = $Value.ToByteArray()
  $out = New-Object -TypeName byte[] -ArgumentList $Length
  $n = [Math]::Min($Length, $raw.Length)
  [Array]::Copy($raw, $out, $n)
  return ,$out
}

function Invoke-X25519 {
  param([byte[]]$Scalar, [byte[]]$Point)
  Add-Type -AssemblyName System.Numerics
  $p = [System.Numerics.BigInteger]::Pow([System.Numerics.BigInteger]2, [System.Numerics.BigInteger]255) - 19
  $a24 = [System.Numerics.BigInteger]121665
  $x1 = Get-ModValue (ConvertFrom-LittleEndian $Point) $p
  $x2 = [System.Numerics.BigInteger]1
  $z2 = [System.Numerics.BigInteger]0
  $x3 = $x1
  $z3 = [System.Numerics.BigInteger]1
  $swap = 0
  for ($t = 254; $t -ge 0; $t--) {
    $kt = ((($Scalar[$t -shr 3]) -shr ($t -band 7)) -band 1)
    $swap = $swap -bxor $kt
    if ($swap -ne 0) {
      $tmp = $x2; $x2 = $x3; $x3 = $tmp
      $tmp = $z2; $z2 = $z3; $z3 = $tmp
    }
    $swap = $kt
    $a = Get-ModValue ($x2 + $z2) $p
    $aa = Get-ModValue ($a * $a) $p
    $b = Get-ModValue ($x2 - $z2) $p
    $bb = Get-ModValue ($b * $b) $p
    $e = Get-ModValue ($aa - $bb) $p
    $c = Get-ModValue ($x3 + $z3) $p
    $d = Get-ModValue ($x3 - $z3) $p
    $da = Get-ModValue ($d * $a) $p
    $cb = Get-ModValue ($c * $b) $p
    $sum = Get-ModValue ($da + $cb) $p
    $x3 = Get-ModValue ($sum * $sum) $p
    $diff = Get-ModValue ($da - $cb) $p
    $diff2 = Get-ModValue ($diff * $diff) $p
    $z3 = Get-ModValue ($x1 * $diff2) $p
    $x2 = Get-ModValue ($aa * $bb) $p
    $inner = Get-ModValue ($aa + ($a24 * $e)) $p
    $z2 = Get-ModValue ($e * $inner) $p
  }
  if ($swap -ne 0) {
    $tmp = $x2; $x2 = $x3; $x3 = $tmp
    $tmp = $z2; $z2 = $z3; $z3 = $tmp
  }
  $inv = [System.Numerics.BigInteger]::ModPow($z2, ($p - 2), $p)
  $res = Get-ModValue ($x2 * $inv) $p
  $bytes = ConvertTo-LittleEndian -Value $res -Length 32
  return ,$bytes
}

function New-X25519KeyPair {
  Add-Type -AssemblyName System.Numerics
  $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
  $priv = New-Object -TypeName byte[] -ArgumentList 32
  try { $rng.GetBytes($priv) } finally { $rng.Dispose() }
  $priv[0] = [byte]($priv[0] -band 248)
  $priv[31] = [byte]($priv[31] -band 127)
  $priv[31] = [byte]($priv[31] -bor 64)
  $base = New-Object -TypeName byte[] -ArgumentList 32
  $base[0] = 9
  $pub = Invoke-X25519 -Scalar $priv -Point $base
  return [pscustomobject]@{
    Private = [Convert]::ToBase64String($priv)
    Public = [Convert]::ToBase64String($pub)
  }
}

function Get-DeviceFields {
  param([string]$Path)
  $fields = @{}
  if (Test-Path -LiteralPath $Path) {
    foreach ($line in Get-Content -LiteralPath $Path) {
      $i = $line.IndexOf('=')
      if ($i -gt 0) { $fields[$line.Substring(0, $i)] = $line.Substring($i + 1) }
    }
  }
  return $fields
}

function Register-WarpDevice {
  param([int]$Slot)
  $dev = Join-Path $WarpDir "device-$Slot.txt"
  $fields = Get-DeviceFields -Path $dev
  if ($fields['priv'] -and $fields['peer'] -and $fields['v4']) { return $true }
  $kp = New-X25519KeyPair
  $tos = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
  $payload = @{
    key = $kp.Public
    install_id = ''
    fcm_token = ''
    tos = $tos
    model = 'PC'
    serial_number = ''
    locale = 'en_US'
  } | ConvertTo-Json -Compress
  $resp = $null
  $maxAttempts = 3
  for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
    try {
      $resp = Invoke-RestMethod -Method Post -Uri 'https://api.cloudflareclient.com/v0a2158/reg' -Headers @{ 'CF-Client-Version' = 'a-6.11-2223' } -UserAgent 'okhttp/3.12.1' -ContentType 'application/json' -Body $payload -TimeoutSec 25 -ErrorAction Stop
      break
    } catch {
      $status = 0
      try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
      if ($status -eq 429) {
        $script:WarpRateLimited = $true
        if ($attempt -lt $maxAttempts) {
          $wait = 5 * $attempt
          Write-Host "  exit route $Slot/$WarpSlots: Cloudflare rate limit (HTTP 429); retrying in ${wait}s"
          Start-Sleep -Seconds $wait
          continue
        }
        break
      }
      if ($status -eq 0) {
        if ($attempt -lt $maxAttempts) {
          $wait = 3 * $attempt
          Write-Host "  exit route $Slot/$WarpSlots: network error; retrying in ${wait}s"
          Start-Sleep -Seconds $wait
          continue
        }
        break
      }
      if ($status -ge 500) {
        if ($attempt -lt $maxAttempts) {
          $wait = 3 * $attempt
          Write-Host "  exit route $Slot/$WarpSlots: server error (HTTP $status); retrying in ${wait}s"
          Start-Sleep -Seconds $wait
          continue
        }
        break
      }
      break
    }
  }
  if (-not $resp) { return $false }
  $peer = $null; $v4 = $null; $v6 = ''
  try {
    $peer = $resp.config.peers[0].public_key
    $v4 = $resp.config.interface.addresses.v4
    $v6 = [string]$resp.config.interface.addresses.v6
  } catch { return $false }
  if (-not $peer -or -not $v4) { return $false }
  $lines = @(
    "priv=$($kp.Private)",
    "peer=$peer",
    "v4=$v4",
    "v6=$v6"
  )
  [IO.File]::WriteAllText($dev, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  return $true
}

function Write-WarpConfig {
  param([int]$Slot, [int]$Port)
  $dev = Join-Path $WarpDir "device-$Slot.txt"
  $fields = Get-DeviceFields -Path $dev
  if (-not $fields['priv'] -or -not $fields['peer'] -or -not $fields['v4']) { return $false }
  $address = "$($fields['v4'])/32"
  if ($fields['v6']) { $address = "$address, $($fields['v6'])/128" }
  $lines = @(
    '[Interface]',
    "PrivateKey = $($fields['priv'])",
    "Address = $address",
    'DNS = 1.1.1.1',
    '',
    '[Peer]',
    "PublicKey = $($fields['peer'])",
    'AllowedIPs = 0.0.0.0/0, ::/0',
    'Endpoint = engage.cloudflareclient.com:2408',
    'PersistentKeepalive = 25',
    '',
    '[Socks5]',
    "BindAddress = 127.0.0.1:$Port"
  )
  $conf = Join-Path $WarpDir "proxy-$Slot.conf"
  [IO.File]::WriteAllText($conf, (($lines -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  return $true
}

function Get-ConfPort {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return 0 }
  foreach ($line in Get-Content -LiteralPath $Path) {
    if ($line -match '^\s*BindAddress\s*=\s*127\.0\.0\.1:(\d+)') { return [int]$Matches[1] }
  }
  return 0
}

function Test-PortOpen {
  param([int]$Port)
  if ($Port -le 0) { return $false }
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $ar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne(150)) {
      $client.EndConnect($ar)
      return $true
    }
    return $false
  } catch {
    return $false
  } finally {
    $client.Close()
  }
}

function Get-FreePort {
  $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
  try {
    for ($i = 0; $i -lt 60; $i++) {
      $b = New-Object -TypeName byte[] -ArgumentList 4
      $rng.GetBytes($b)
      $n = [int]([BitConverter]::ToUInt32($b, 0) % 20000) + 40000
      if (-not (Test-PortOpen $n)) { return $n }
    }
  } finally {
    $rng.Dispose()
  }
  return 0
}

function Install-WarpClient {
  if (Test-Path -LiteralPath $WarpBin) { return $true }
  New-Item -ItemType Directory -Force -Path $WarpDir | Out-Null
  $asset = 'wireproxy_windows_amd64.tar.gz'
  Write-Host "  fetching tunnel client ($asset)..."
  $sums = Join-Path $Temp 'wireproxy-checksums.txt'
  $tarFile = Join-Path $Temp $asset
  try {
    Invoke-WebFetch -Url "$WarpRelease/checksums.txt" -OutFile $sums
    $want = $null
    foreach ($line in Get-Content -Path $sums) {
      $trimmed = $line.Trim()
      if ($trimmed -match "\s+$([regex]::Escape($asset))\s*$") {
        $want = ($trimmed -split '\s+')[0].ToLowerInvariant()
        break
      }
    }
    if (-not $want) {
      Write-Warning 'the tunnel client checksum list has no entry for this platform'
      return $false
    }
    Invoke-WebFetch -Url "$WarpRelease/$asset" -OutFile $tarFile
    if ((Get-Sha256 -Path $tarFile) -ne $want) {
      Write-Warning 'the tunnel client download did not match its published checksum'
      return $false
    }
    $tar = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tar)) { $tar = 'tar.exe' }
    & $tar -xzf $tarFile -C $WarpDir
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $WarpBin)) {
      Write-Warning 'could not unpack the tunnel client'
      return $false
    }
    Unblock-File -Path $WarpBin -ErrorAction SilentlyContinue
    return $true
  } catch {
    Write-Warning "could not download the tunnel client: $($_.Exception.Message)"
    return $false
  }
}

function Start-WarpSlot {
  param([int]$Slot)
  $conf = Join-Path $WarpDir "proxy-$Slot.conf"
  $pidFile = Join-Path $WarpDir "proxy-$Slot.pid"
  $port = Get-ConfPort -Path $conf
  if ($port -gt 0 -and (Test-PortOpen $port)) { return $true }
  if (-not (Register-WarpDevice -Slot $Slot)) { return $false }
  for ($attempt = 0; $attempt -lt 4; $attempt++) {
    if ($port -le 0 -or (Test-PortOpen $port)) {
      $port = Get-FreePort
      if ($port -le 0) { return $false }
    }
    if (-not (Write-WarpConfig -Slot $Slot -Port $port)) { return $false }
    $log = Join-Path $WarpDir "proxy-$Slot.log"
    $errLog = Join-Path $WarpDir "proxy-$Slot.err.log"
    $proc = $null
    try {
      $proc = Start-Process -FilePath $WarpBin -ArgumentList @('-c', $conf, '-s') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog -ErrorAction Stop
    } catch {
      return $false
    }
    [IO.File]::WriteAllText($pidFile, "$($proc.Id)`n")
    $up = $false
    for ($i = 0; $i -lt 40; $i++) {
      if ($proc.HasExited) { break }
      if (Test-PortOpen $port) { $up = $true; break }
      Start-Sleep -Milliseconds 200
    }
    if ($up) { return $true }
    try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
    Remove-Item -LiteralPath $conf -Force -ErrorAction SilentlyContinue
    $port = 0
  }
  return $false
}

function Set-WarpLauncher {
  $path = Join-Path $WarpDir 'up.ps1'
  $launcher = @'
# Starts the local exit routes gretong's installer provisioned.
$ErrorActionPreference = 'SilentlyContinue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$bin = Join-Path $dir 'wireproxy.exe'
if (-not (Test-Path -LiteralPath $bin)) { exit 0 }
function Test-Open {
  param([int]$Port)
  if ($Port -le 0) { return $false }
  $client = New-Object System.Net.Sockets.TcpClient
  try {
    $ar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne(150)) { $client.EndConnect($ar); return $true }
    return $false
  } catch {
    return $false
  } finally {
    $client.Close()
  }
}
function Get-Port {
  param([string]$Path)
  foreach ($line in Get-Content -LiteralPath $Path) {
    if ($line -match '^\s*BindAddress\s*=\s*127\.0\.0\.1:(\d+)') { return [int]$Matches[1] }
  }
  return 0
}
foreach ($conf in Get-ChildItem -Path $dir -Filter 'proxy-*.conf') {
  $port = Get-Port $conf.FullName
  if ($port -le 0 -or (Test-Open $port)) { continue }
  $log = [IO.Path]::ChangeExtension($conf.FullName, '.log')
  $errLog = [IO.Path]::ChangeExtension($conf.FullName, '.err.log')
  $proc = Start-Process -FilePath $bin -ArgumentList @('-c', $conf.FullName, '-s') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog
  if ($proc) { Set-Content -LiteralPath ([IO.Path]::ChangeExtension($conf.FullName, '.pid')) -Value $proc.Id }
}
$deadline = (Get-Date).AddSeconds(9)
while ((Get-Date) -lt $deadline) {
  $missing = $false
  foreach ($conf in Get-ChildItem -Path $dir -Filter 'proxy-*.conf') {
    $port = Get-Port $conf.FullName
    if ($port -gt 0 -and -not (Test-Open $port)) { $missing = $true }
  }
  if (-not $missing) { break }
  Start-Sleep -Milliseconds 300
}
exit 0
'@
  [IO.File]::WriteAllText($path, $launcher, (New-Object System.Text.UTF8Encoding($false)))
}

function Write-ProxiesFile {
  if (Test-Path -LiteralPath $ProxiesFile) {
    $existing = @(Get-Content -LiteralPath $ProxiesFile -ErrorAction SilentlyContinue)
    if ($existing.Count -gt 0 -and $existing[0].Trim() -ne $ProxiesMark) { return $false }
  }
  $out = New-Object System.Collections.Generic.List[string]
  $out.Add($ProxiesMark)
  for ($slot = 1; $slot -le $WarpSlots; $slot++) {
    $port = Get-ConfPort -Path (Join-Path $WarpDir "proxy-$slot.conf")
    if ($port -gt 0 -and (Test-PortOpen $port)) {
      $out.Add("socks5h://127.0.0.1:$port")
    }
  }
  [IO.File]::WriteAllText($ProxiesFile, (($out -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
  return $true
}

function Set-Proxies {
  $script:RoutesStatus = ''
  $script:WarpRateLimited = $false
  if ($env:GRETONG_NO_PROXIES -eq '1') {
    $script:RoutesStatus = 'skipped'
    return
  }
  Write-Host "Provisioning $WarpSlots local exit routes..."
  if (-not (Install-WarpClient)) {
    $script:RoutesStatus = 'unavailable'
    return
  }
  $ok = 0
  $skipped = 0
  for ($slot = 1; $slot -le $WarpSlots; $slot++) {
    $dev = Join-Path $WarpDir "device-$slot.txt"
    if ($script:WarpRateLimited -and -not (Test-Path -LiteralPath $dev)) {
      $skipped++
      continue
    }
    if (Start-WarpSlot -Slot $slot) {
      $ok++
      $port = Get-ConfPort -Path (Join-Path $WarpDir "proxy-$slot.conf")
      Write-Host "  exit route $slot/$WarpSlots: up on 127.0.0.1:$port"
    } else {
      Write-Host "  exit route $slot/$WarpSlots: unavailable"
      if ($script:WarpRateLimited -and -not (Test-Path -LiteralPath $dev)) { $skipped++ }
    }
  }
  if ($skipped -gt 0) {
    Write-Host "  $skipped local exit route(s) skipped after Cloudflare rate limit (HTTP 429)"
  }
  if ($ok -eq 0) {
    if ($script:WarpRateLimited) {
      $script:RoutesStatus = "unavailable (Cloudflare rate limit HTTP 429)"
      Write-Warning 'Cloudflare is rate limiting new exit routes from this network; run the installer again later to add them'
    } else {
      $script:RoutesStatus = 'none (direct connection)'
      Write-Warning 'no local exit route could be started; farming will use a direct connection'
    }
    return
  }
  Set-WarpLauncher
  if (Write-ProxiesFile) {
    if ($skipped -gt 0) {
      $script:RoutesStatus = "$ok local tunnels ($skipped skipped: rate limited)"
    } else {
      $script:RoutesStatus = "$ok local tunnels"
    }
  } else {
    $script:RoutesStatus = "$ok local tunnels (kept existing $ProxiesFile)"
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
  if ($RoutesStatus) { Write-Row 'Routes' $RoutesStatus }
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
    $RoutesStatus = "would provision $WarpSlots local tunnels"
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
  Set-Proxies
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
