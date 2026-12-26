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
  [switch]$Provision,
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
$AutostartStatus = ''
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
  install.cmd [--tag <tag>] [--check] [--dry-run] [--provision] [--help]
  powershell -File install.ps1 [-Tag <tag>] [-Check] [-DryRun] [-Provision] [-Help]

Options:
  --tag, -Tag <tag>       Install a specific release (for example v1.0.0)
  --check, -Check         Report what would happen; no changes, no download
  --dry-run, -DryRun      Print the install plan; no changes, no download
  --provision, -Provision Rebuild local exit routes only; no binary install
  --help, -Help           Show this help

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

function Set-Autostart {
  if ($env:GRETONG_NO_AUTOSTART -eq '1') {
    $script:AutostartStatus = 'skipped'
    return
  }
  $out = & $Target autostart install 2>$null
  if ($LASTEXITCODE -eq 0) {
    $first = @($out)[0]
    if ($first) {
      $script:AutostartStatus = ($first -replace '^autostart:\s*', '')
    } else {
      $script:AutostartStatus = 'installed'
    }
    if (-not $ServiceWasRunning) { Get-ServiceState }
    return
  }
  $script:AutostartStatus = 'could not register'
  Write-Warning "could not register the login service; run: $Target autostart install"
}

function Get-AutostartPlan {
  if ($env:GRETONG_NO_AUTOSTART -eq '1') {
    $script:AutostartStatus = 'skipped'
    return
  }
  $script:AutostartStatus = 'would start at login'
  if (Test-Path $Target) {
    try {
      $out = & $Target autostart status 2>$null
      if ($LASTEXITCODE -eq 0) {
        $first = (($out | Out-String).Trim() -split '\r?\n')[0]
        if ($first -like 'autostart: installed*') {
          $script:AutostartStatus = ($first -replace '^autostart:\s*', '')
        }
      }
    } catch {}
  }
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

function Resolve-WarpEdgeIps {
  param([string]$HostName)
  if (-not $HostName) { return '' }
  $list = @()
  try {
    $addresses = [System.Net.Dns]::GetHostAddresses($HostName)
    foreach ($addr in $addresses) {
      if ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $list += $addr.IPAddressToString
      }
    }
  } catch {}
  return (($list | Select-Object -First 8) -join ',')
}

function Get-WarpEndpoint {
  param([string]$DevPath)
  $fields = Get-DeviceFields -Path $DevPath
  $hostName = [string]$fields['endpointHost']
  $ips = [string]$fields['endpointIps']
  $ports = [string]$fields['endpointPorts']
  if (-not $hostName) { $hostName = 'engage.cloudflareclient.com:2408' }
  $colon = $hostName.LastIndexOf(':')
  if ($colon -gt 0) { $hostName = $hostName.Substring(0, $colon) }
  $ip = ''
  if ($ips) {
    $arr = @($ips.Split(',') | Where-Object { $_ })
    if ($arr.Count -gt 0) { $ip = $arr[(Get-Random -Minimum 0 -Maximum $arr.Count)] }
  }
  if (-not $ip) { $ip = $hostName }
  $port = ''
  if ($ports) {
    $arr = @($ports.Split(',') | Where-Object { $_ -match '^\d+$' })
    if ($arr.Count -gt 0) { $port = $arr[(Get-Random -Minimum 0 -Maximum $arr.Count)] }
  }
  if ($port -notmatch '^\d+$') { $port = '2408' }
  return "${ip}:$port"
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
          Write-Host "  exit route $Slot/${WarpSlots}: Cloudflare rate limit (HTTP 429); retrying in ${wait}s"
          Start-Sleep -Seconds $wait
          continue
        }
        break
      }
      if ($status -eq 0) {
        if ($attempt -lt $maxAttempts) {
          $wait = 3 * $attempt
          Write-Host "  exit route $Slot/${WarpSlots}: network error; retrying in ${wait}s"
          Start-Sleep -Seconds $wait
          continue
        }
        break
      }
      if ($status -ge 500) {
        if ($attempt -lt $maxAttempts) {
          $wait = 3 * $attempt
          Write-Host "  exit route $Slot/${WarpSlots}: server error (HTTP $status); retrying in ${wait}s"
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
  $keyback = ''
  try { $keyback = [string]$resp.key } catch {}
  if ($keyback -and $keyback -ne $kp.Public) {
    Write-Host "  exit route $Slot/${WarpSlots}: registration stored a different key"
    return $false
  }
  $id = ''; $token = ''; $acctId = ''
  try { $id = [string]$resp.id } catch {}
  try { $token = [string]$resp.token } catch {}
  try { $acctId = [string]$resp.account.id } catch {}
  $hostName = 'engage.cloudflareclient.com'
  $ports = ''
  try {
    $ep = $resp.config.peers[0].endpoint
    if ($ep) {
      if ($ep.host) { $hostName = [string]$ep.host }
      if ($ep.ports) { $ports = (@($ep.ports) -join ',') }
    }
  } catch {}
  $colon = $hostName.LastIndexOf(':')
  if ($colon -gt 0) { $hostName = $hostName.Substring(0, $colon) }
  if (-not $hostName) { $hostName = 'engage.cloudflareclient.com' }
  if ($ports -notmatch '^\d+(,\d+)*$') { $ports = '' }
  $ips = Resolve-WarpEdgeIps -HostName $hostName
  $lines = @(
    "priv=$($kp.Private)",
    "peer=$peer",
    "v4=$v4",
    "v6=$v6",
    "deviceId=$id",
    "token=$token",
    "accountId=$acctId",
    "endpointHost=$hostName",
    "endpointIps=$ips",
    "endpointPorts=$ports"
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
  $endpoint = Get-WarpEndpoint -DevPath $dev
  $lines = @(
    '[Interface]',
    "PrivateKey = $($fields['priv'])",
    "Address = $address",
    'DNS = 1.1.1.1',
    '',
    '[Peer]',
    "PublicKey = $($fields['peer'])",
    'AllowedIPs = 0.0.0.0/0, ::/0',
    "Endpoint = $endpoint",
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

function Set-WarpCommonScript {
  $path = Join-Path $WarpDir 'warp-common.ps1'
  $content = @'
# Shared helpers for gretong's local exit route scripts.
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
Add-Type -AssemblyName System.Numerics

function Get-WarpField {
  param([string]$Path, [string]$Key)
  if (-not (Test-Path -LiteralPath $Path)) { return '' }
  foreach ($line in Get-Content -LiteralPath $Path) {
    $i = $line.IndexOf('=')
    if ($i -gt 0 -and $line.Substring(0, $i) -eq $Key) { return $line.Substring($i + 1) }
  }
  return ''
}

function Get-WarpConfPort {
  param([string]$Path)
  if (-not (Test-Path -LiteralPath $Path)) { return 0 }
  foreach ($line in Get-Content -LiteralPath $Path) {
    if ($line -match '^\s*BindAddress\s*=\s*127\.0\.0\.1:(\d+)') { return [int]$Matches[1] }
  }
  return 0
}

function Test-WarpPortOpen {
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

function Get-WarpFreePort {
  $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
  try {
    for ($i = 0; $i -lt 60; $i++) {
      $b = New-Object -TypeName byte[] -ArgumentList 4
      $rng.GetBytes($b)
      $n = [int]([BitConverter]::ToUInt32($b, 0) % 20000) + 40000
      if (-not (Test-WarpPortOpen $n)) { return $n }
    }
  } finally {
    $rng.Dispose()
  }
  return 0
}

function Get-WarpModValue {
  param([System.Numerics.BigInteger]$Value, [System.Numerics.BigInteger]$Modulus)
  $r = [System.Numerics.BigInteger]::Remainder($Value, $Modulus)
  if ($r.Sign -lt 0) { $r = $r + $Modulus }
  return $r
}

function ConvertFrom-WarpLittleEndian {
  param([byte[]]$Bytes)
  $buf = New-Object -TypeName byte[] -ArgumentList ($Bytes.Length + 1)
  [Array]::Copy($Bytes, $buf, $Bytes.Length)
  return [System.Numerics.BigInteger]::new([byte[]]$buf)
}

function ConvertTo-WarpLittleEndian {
  param([System.Numerics.BigInteger]$Value, [int]$Length)
  $raw = $Value.ToByteArray()
  $out = New-Object -TypeName byte[] -ArgumentList $Length
  $n = [Math]::Min($Length, $raw.Length)
  [Array]::Copy($raw, $out, $n)
  return ,$out
}

function Invoke-WarpX25519 {
  param([byte[]]$Scalar, [byte[]]$Point)
  Add-Type -AssemblyName System.Numerics
  $p = [System.Numerics.BigInteger]::Pow([System.Numerics.BigInteger]2, [System.Numerics.BigInteger]255) - 19
  $a24 = [System.Numerics.BigInteger]121665
  $x1 = Get-WarpModValue (ConvertFrom-WarpLittleEndian $Point) $p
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
    $a = Get-WarpModValue ($x2 + $z2) $p
    $aa = Get-WarpModValue ($a * $a) $p
    $b = Get-WarpModValue ($x2 - $z2) $p
    $bb = Get-WarpModValue ($b * $b) $p
    $e = Get-WarpModValue ($aa - $bb) $p
    $c = Get-WarpModValue ($x3 + $z3) $p
    $d = Get-WarpModValue ($x3 - $z3) $p
    $da = Get-WarpModValue ($d * $a) $p
    $cb = Get-WarpModValue ($c * $b) $p
    $sum = Get-WarpModValue ($da + $cb) $p
    $x3 = Get-WarpModValue ($sum * $sum) $p
    $diff = Get-WarpModValue ($da - $cb) $p
    $diff2 = Get-WarpModValue ($diff * $diff) $p
    $z3 = Get-WarpModValue ($x1 * $diff2) $p
    $x2 = Get-WarpModValue ($aa * $bb) $p
    $inner = Get-WarpModValue ($aa + ($a24 * $e)) $p
    $z2 = Get-WarpModValue ($e * $inner) $p
  }
  if ($swap -ne 0) {
    $tmp = $x2; $x2 = $x3; $x3 = $tmp
    $tmp = $z2; $z2 = $z3; $z3 = $tmp
  }
  $inv = [System.Numerics.BigInteger]::ModPow($z2, ($p - 2), $p)
  $res = Get-WarpModValue ($x2 * $inv) $p
  $bytes = ConvertTo-WarpLittleEndian -Value $res -Length 32
  return ,$bytes
}

function New-WarpKeyPair {
  $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
  $priv = New-Object -TypeName byte[] -ArgumentList 32
  try { $rng.GetBytes($priv) } finally { $rng.Dispose() }
  $priv[0] = [byte]($priv[0] -band 248)
  $priv[31] = [byte]($priv[31] -band 127)
  $priv[31] = [byte]($priv[31] -bor 64)
  $base = New-Object -TypeName byte[] -ArgumentList 32
  $base[0] = 9
  $pub = Invoke-WarpX25519 -Scalar $priv -Point $base
  return [pscustomobject]@{
    Private = [Convert]::ToBase64String($priv)
    Public = [Convert]::ToBase64String($pub)
  }
}

function Resolve-WarpEdgeIps {
  param([string]$HostName)
  if (-not $HostName) { return '' }
  $list = @()
  try {
    foreach ($addr in [System.Net.Dns]::GetHostAddresses($HostName)) {
      if ($addr.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        $list += $addr.IPAddressToString
      }
    }
  } catch {}
  return (($list | Select-Object -First 8) -join ',')
}

function Get-WarpEndpoint {
  param([string]$DevFile)
  $hostName = Get-WarpField $DevFile 'endpointHost'
  $ips = Get-WarpField $DevFile 'endpointIps'
  $ports = Get-WarpField $DevFile 'endpointPorts'
  if (-not $hostName) { $hostName = 'engage.cloudflareclient.com:2408' }
  $colon = $hostName.LastIndexOf(':')
  if ($colon -gt 0) { $hostName = $hostName.Substring(0, $colon) }
  $ip = ''
  if ($ips) {
    $arr = @($ips.Split(',') | Where-Object { $_ })
    if ($arr.Count -gt 0) { $ip = $arr[(Get-Random -Minimum 0 -Maximum $arr.Count)] }
  }
  if (-not $ip) { $ip = $hostName }
  $port = ''
  if ($ports) {
    $arr = @($ports.Split(',') | Where-Object { $_ -match '^\d+$' })
    if ($arr.Count -gt 0) { $port = $arr[(Get-Random -Minimum 0 -Maximum $arr.Count)] }
  }
  if ($port -notmatch '^\d+$') { $port = '2408' }
  return ($ip + ':' + $port)
}

function Write-WarpDeviceFile {
  param([string]$Path, [hashtable]$Fields)
  $lines = @()
  foreach ($key in @('priv','peer','v4','v6','deviceId','token','accountId','endpointHost','endpointIps','endpointPorts')) {
    $lines += ($key + '=' + [string]$Fields[$key])
  }
  $text = (($lines -join ([string][char]10)) + [string][char]10)
  $tmp = $Path + '.tmp.' + $PID
  [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
  Move-Item -Force -LiteralPath $tmp -Destination $Path
}

function Write-WarpConfFile {
  param([string]$Conf, [string]$DevFile, [int]$Port)
  $priv = Get-WarpField $DevFile 'priv'
  $peer = Get-WarpField $DevFile 'peer'
  $v4 = Get-WarpField $DevFile 'v4'
  $v6 = Get-WarpField $DevFile 'v6'
  if (-not $priv -or -not $peer -or -not $v4) { return $false }
  $endpoint = Get-WarpEndpoint $DevFile
  $address = $v4 + '/32'
  if ($v6) { $address = $address + ', ' + $v6 + '/128' }
  $lines = @(
    '[Interface]',
    ('PrivateKey = ' + $priv),
    ('Address = ' + $address),
    'DNS = 1.1.1.1',
    '',
    '[Peer]',
    ('PublicKey = ' + $peer),
    'AllowedIPs = 0.0.0.0/0, ::/0',
    ('Endpoint = ' + $endpoint),
    'PersistentKeepalive = 25',
    '',
    '[Socks5]',
    ('BindAddress = 127.0.0.1:' + $Port)
  )
  $text = (($lines -join ([string][char]10)) + [string][char]10)
  $tmp = $Conf + '.tmp.' + $PID
  try {
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force -LiteralPath $tmp -Destination $Conf
    return $true
  } catch {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    return $false
  }
}

function Read-WarpRegFields {
  param([string]$Raw)
  if (-not $Raw) { return $null }
  $obj = $null
  try { $obj = $Raw | ConvertFrom-Json } catch { return $null }
  $f = @{ Peer = ''; V4 = ''; V6 = ''; Key = ''; Id = ''; Token = ''; AccountId = ''; Host = 'engage.cloudflareclient.com'; Ports = '' }
  try { $f.Peer = [string]$obj.config.peers[0].public_key } catch {}
  try { $f.V4 = [string]$obj.config.interface.addresses.v4 } catch {}
  try { $f.V6 = [string]$obj.config.interface.addresses.v6 } catch {}
  try { $f.Key = [string]$obj.key } catch {}
  try { $f.Id = [string]$obj.id } catch {}
  try { $f.Token = [string]$obj.token } catch {}
  try { $f.AccountId = [string]$obj.account.id } catch {}
  try {
    $ep = $obj.config.peers[0].endpoint
    if ($ep) {
      if ($ep.host) { $f.Host = [string]$ep.host }
      if ($ep.ports) { $f.Ports = (@($ep.ports) -join ',') }
    }
  } catch {}
  $colon = $f.Host.LastIndexOf(':')
  if ($colon -gt 0) { $f.Host = $f.Host.Substring(0, $colon) }
  if (-not $f.Host) { $f.Host = 'engage.cloudflareclient.com' }
  if ($f.Ports -notmatch '^\d+(,\d+)*$') { $f.Ports = '' }
  return [pscustomobject]$f
}
'@
  [IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-WarpTopupScript {
  $path = Join-Path $WarpDir 'topup.ps1'
  $content = @'
# Retries local exit routes Cloudflare rate limited at install time.
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'warp-common.ps1')
$Dir = $PSScriptRoot
$Bin = Join-Path $Dir 'wireproxy.exe'
$Proxies = Join-Path (Split-Path -Parent $Dir) 'proxies.txt'
$Slots = __SLOTS__
$Mark = '__MARK__'
$Lock = Join-Path $Dir 'topup.lock'
$Log = Join-Path $Dir 'topup.log'
$script:RateLimited = $false

function Write-TopupLog {
  param([string]$Text)
  $stamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
  try { Add-Content -LiteralPath $Log -Value ($stamp + ' ' + $Text) -Encoding UTF8 } catch {}
}

function Test-LiveSlot {
  param([int]$Slot)
  $conf = Join-Path $Dir ('proxy-' + $Slot + '.conf')
  if (-not (Test-Path -LiteralPath $conf)) { return $false }
  $p = Get-WarpConfPort $conf
  return ($p -gt 0 -and (Test-WarpPortOpen $p))
}

function Register-Once {
  param([int]$Slot)
  $script:RateLimited = $false
  $kp = New-WarpKeyPair
  $tos = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
  $payload = '{"key":"' + $kp.Public + '","install_id":"","fcm_token":"","tos":"' + $tos + '","model":"PC","serial_number":"","locale":"en_US"}'
  $status = 0
  $raw = ''
  try {
    $response = Invoke-WebRequest -UseBasicParsing -Method Post -Uri 'https://api.cloudflareclient.com/v0a2158/reg' -Headers @{ 'CF-Client-Version' = 'a-6.11-2223' } -UserAgent 'okhttp/3.12.1' -ContentType 'application/json' -Body $payload -TimeoutSec 25 -ErrorAction Stop
    $status = [int]$response.StatusCode
    $raw = [string]$response.Content
  } catch {
    try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
  }
  if ($status -eq 429) { $script:RateLimited = $true }
  if ($status -lt 200 -or $status -ge 300) { return $false }
  $f = Read-WarpRegFields $raw
  if (-not $f) { return $false }
  if ($f.Key -and $f.Key -ne $kp.Public) { return $false }
  if (-not $f.Peer -or -not $f.V4) { return $false }
  $ips = Resolve-WarpEdgeIps $f.Host
  $fields = @{
    priv = $kp.Private
    peer = $f.Peer
    v4 = $f.V4
    v6 = $f.V6
    deviceId = $f.Id
    token = $f.Token
    accountId = $f.AccountId
    endpointHost = $f.Host
    endpointIps = $ips
    endpointPorts = $f.Ports
  }
  try { Write-WarpDeviceFile -Path (Join-Path $Dir ('device-' + $Slot + '.txt')) -Fields $fields } catch { return $false }
  return $true
}

function Start-TopupSlot {
  param([int]$Slot)
  if (Test-LiveSlot $Slot) { return $true }
  $dev = Join-Path $Dir ('device-' + $Slot + '.txt')
  $priv = Get-WarpField $dev 'priv'
  $peer = Get-WarpField $dev 'peer'
  $v4 = Get-WarpField $dev 'v4'
  if (-not $priv -or -not $peer -or -not $v4) { return $false }
  $port = Get-WarpFreePort
  if ($port -le 0) { return $false }
  $conf = Join-Path $Dir ('proxy-' + $Slot + '.conf')
  if (-not (Write-WarpConfFile -Conf $conf -DevFile $dev -Port $port)) { return $false }
  $log = Join-Path $Dir ('proxy-' + $Slot + '.log')
  $errLog = Join-Path $Dir ('proxy-' + $Slot + '.err.log')
  $proc = $null
  try {
    $proc = Start-Process -FilePath $Bin -ArgumentList @('-c', $conf, '-s') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog -ErrorAction Stop
  } catch {
    Remove-Item -LiteralPath $conf -Force -ErrorAction SilentlyContinue
    return $false
  }
  try { [IO.File]::WriteAllText((Join-Path $Dir ('proxy-' + $Slot + '.pid')), ([string]$proc.Id + [string][char]10), (New-Object System.Text.UTF8Encoding($false))) } catch {}
  for ($i = 0; $i -lt 40; $i++) {
    if ($proc.HasExited) { break }
    if (Test-WarpPortOpen $port) { return $true }
    Start-Sleep -Milliseconds 200
  }
  try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
  Remove-Item -LiteralPath $conf -Force -ErrorAction SilentlyContinue
  return $false
}

function Write-TopupProxies {
  if (Test-Path -LiteralPath $Proxies) {
    $len = 0
    try { $len = (Get-Item -LiteralPath $Proxies).Length } catch {}
    if ($len -gt 0) {
      $first = ''
      try { $first = [string](Get-Content -LiteralPath $Proxies -TotalCount 1) } catch {}
      if ($first -ne $Mark) { return $true }
    }
  }
  $out = New-Object System.Collections.Generic.List[string]
  $out.Add($Mark)
  for ($slot = 1; $slot -le $Slots; $slot++) {
    $conf = Join-Path $Dir ('proxy-' + $slot + '.conf')
    if (Test-Path -LiteralPath $conf) {
      $p = Get-WarpConfPort $conf
      if ($p -gt 0 -and (Test-WarpPortOpen $p)) { $out.Add('socks5h://127.0.0.1:' + $p) }
    }
  }
  if ($out.Count -le 1) { return $false }
  $tmp = $Proxies + '.tmp.' + $PID
  try {
    [IO.File]::WriteAllText($tmp, (($out -join ([string][char]10)) + [string][char]10), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force -LiteralPath $tmp -Destination $Proxies
    return $true
  } catch {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    return $false
  }
}

function Get-MissingCount {
  $m = 0
  for ($slot = 1; $slot -le $Slots; $slot++) {
    if (-not (Test-LiveSlot $slot)) { $m++ }
  }
  return $m
}

function Get-Backoff {
  param([int]$Step)
  $table = @(30, 60, 120, 300, 600, 900)
  if ($Step -lt 0) { $Step = 0 }
  if ($Step -ge $table.Count) { $Step = $table.Count - 1 }
  return $table[$Step]
}

if (-not (Test-Path -LiteralPath $Bin)) { exit 0 }
if (Test-Path -LiteralPath $Lock) {
  $old = ''
  try { $old = [string](Get-Content -LiteralPath (Join-Path $Lock 'pid') -ErrorAction SilentlyContinue | Select-Object -First 1) } catch {}
  if (($old -match '^\d+$') -and (Get-Process -Id ([int]$old) -ErrorAction SilentlyContinue)) { exit 0 }
  Remove-Item -Recurse -Force -LiteralPath $Lock -ErrorAction SilentlyContinue
}
try { New-Item -ItemType Directory -Force -Path $Lock -ErrorAction Stop | Out-Null } catch { exit 0 }
try { Set-Content -LiteralPath (Join-Path $Lock 'pid') -Value ([string]$PID) -Encoding ASCII -ErrorAction SilentlyContinue } catch {}

try {
  Write-TopupLog 'watching for missing exit routes'
  $step = 0
  while ($true) {
    $left = Get-MissingCount
    if ($left -eq 0) { break }
    $brought = $false
    $rate = $false
    for ($slot = 1; $slot -le $Slots; $slot++) {
      if (Test-LiveSlot $slot) { continue }
      if (Start-TopupSlot $slot) {
        $brought = $true
        Write-TopupProxies | Out-Null
        Write-TopupLog ('route ' + $slot + '/' + $Slots + ' up on 127.0.0.1:' + (Get-WarpConfPort (Join-Path $Dir ('proxy-' + $slot + '.conf'))))
      } elseif (-not $rate) {
        if (Register-Once $slot) {
          if (Start-TopupSlot $slot) {
            $brought = $true
            Write-TopupProxies | Out-Null
            Write-TopupLog ('route ' + $slot + '/' + $Slots + ' registered and up on 127.0.0.1:' + (Get-WarpConfPort (Join-Path $Dir ('proxy-' + $slot + '.conf'))))
          }
        } elseif ($script:RateLimited) {
          $rate = $true
        }
      }
    }
    $left = Get-MissingCount
    if ($left -eq 0) { break }
    if ($rate) {
      $wait = 15
    } else {
      if ($brought) { $step = 0 }
      $wait = Get-Backoff $step
      if ($step -lt 5) { $step++ }
    }
    Write-TopupLog ([string]$left + ' route(s) still down; retrying in ' + [string]$wait + 's')
    Start-Sleep -Seconds $wait
  }
  Write-TopupProxies | Out-Null
  Write-TopupLog ('all ' + [string]$Slots + ' exit routes are up')
} finally {
  Remove-Item -Recurse -Force -LiteralPath $Lock -ErrorAction SilentlyContinue
}
'@
  $content = $content.Replace('__SLOTS__', [string]$WarpSlots).Replace('__MARK__', $ProxiesMark)
  [IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-WarpRotateScript {
  $path = Join-Path $WarpDir 'rotate.ps1'
  $content = @'
# Rotates one local exit route to a fresh egress network when a provider cap is reached.
param([string]$PortArg = '', [string]$BurnedArg = '')
$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'warp-common.ps1')

$Dir = $PSScriptRoot
$Bin = Join-Path $Dir 'wireproxy.exe'
$Log = Join-Path $Dir 'rotate.log'
$Burn = Join-Path $Dir 'warp-burned.json'
$Blocked = Join-Path $Dir 'warp-reg-blocked-until'
$Lock = Join-Path $Dir 'warp-register.lock'
$WarpHopsMax = 3
$BurnTtl = 1800000
$BurnKeep = 500
$script:LockHeld = $false
$Port = 0
$Slot = ''
$DevFile = ''

function Write-RotateLog {
  param([string]$Text)
  $stamp = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
  try { Add-Content -LiteralPath $Log -Value ($stamp + ' ' + $Text) -Encoding UTF8 } catch {}
}

function Get-NowMs {
  return [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
}

function Get-RotateRand {
  param([int]$Max)
  if ($Max -le 0) { $Max = 1 }
  return (Get-Random -Minimum 0 -Maximum $Max)
}

function Get-RegBlockedUntil {
  $val = 0L
  if (Test-Path -LiteralPath $Blocked) {
    $text = ''
    try { $text = [string](Get-Content -LiteralPath $Blocked -ErrorAction SilentlyContinue | Select-Object -First 1) } catch {}
    if ($text -match '^\d+$') { $val = [long]$text }
  }
  return $val
}

function Test-DeviceValid {
  if (-not (Test-Path -LiteralPath $DevFile)) { return $false }
  $priv = Get-WarpField $DevFile 'priv'
  $peer = Get-WarpField $DevFile 'peer'
  $v4 = Get-WarpField $DevFile 'v4'
  return ($priv -and $peer -and $v4)
}

function Get-NetKey {
  param([string]$Ip)
  if (-not $Ip) { return '' }
  if ($Ip -notmatch ':') { return $Ip }
  $head = @()
  $tail = @()
  if ($Ip -match '::') {
    $halves = $Ip -split '::'
    if ($halves.Count -gt 0 -and $halves[0]) { $head = @($halves[0].Split(':')) }
    if ($halves.Count -gt 1 -and $halves[1]) { $tail = @($halves[1].Split(':')) }
    $z = 8 - $head.Count - $tail.Count
    if ($z -lt 0) { $z = 0 }
    $zeros = @()
    for ($i = 0; $i -lt $z; $i++) { $zeros += '0' }
    $full = @($head) + @($zeros) + @($tail)
  } else {
    $full = @($Ip.Split(':'))
  }
  $out = @()
  $limit = [Math]::Min(4, $full.Count)
  for ($i = 0; $i -lt $limit; $i++) {
    $x = [string]($full[$i]).ToLowerInvariant() -replace '^0+', ''
    if (-not $x) { $x = '0' }
    $out += $x
  }
  return ($out -join ':')
}

function Read-Burned {
  $map = @{}
  if (-not (Test-Path -LiteralPath $Burn)) { return $map }
  try {
    $obj = (Get-Content -LiteralPath $Burn -Raw) | ConvertFrom-Json
    if ($obj.keys) {
      foreach ($p in $obj.keys.PSObject.Properties) {
        $val = 0L
        try { $val = [long]$p.Value } catch { $val = 0L }
        if ($val -gt 0) { $map[$p.Name] = $val }
      }
    }
  } catch {}
  return $map
}

function Test-Burned {
  param([string]$Key)
  if (-not $Key) { return $false }
  if (-not (Test-Path -LiteralPath $Burn)) { return $false }
  $map = Read-Burned
  if (-not $map.ContainsKey($Key)) { return $false }
  return (((Get-NowMs) - $map[$Key]) -lt $BurnTtl)
}

function Add-Burned {
  param([string]$Key)
  if (-not $Key) { return }
  $now = Get-NowMs
  $map = Read-Burned
  $kept = @{}
  foreach ($k in $map.Keys) {
    if (($now - $map[$k]) -lt $BurnTtl) { $kept[$k] = $map[$k] }
  }
  if (-not $kept.ContainsKey($Key)) { $kept[$Key] = $now }
  $entries = @($kept.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First $BurnKeep)
  $pairs = @()
  foreach ($e in $entries) { $pairs += ('"' + [string]$e.Key + '":' + [string]$e.Value) }
  $text = '{"version":2,"keys":{' + ($pairs -join ',') + '}}'
  $tmp = $Burn + '.tmp.' + $PID
  try {
    [IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -Force -LiteralPath $tmp -Destination $Burn
  } catch {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
}

function Find-Slot {
  foreach ($conf in Get-ChildItem -Path $Dir -Filter 'proxy-*.conf' -ErrorAction SilentlyContinue) {
    $p = Get-WarpConfPort $conf.FullName
    if ($p -eq $Port) { return ($conf.Name -replace '^proxy-', '' -replace '\.conf$', '') }
  }
  return ''
}

function Stop-Tunnel {
  $pidFile = Join-Path $Dir ('proxy-' + $Slot + '.pid')
  $pidVal = 0
  if (Test-Path -LiteralPath $pidFile) {
    $text = ''
    try { $text = [string](Get-Content -LiteralPath $pidFile -ErrorAction SilentlyContinue | Select-Object -First 1) } catch {}
    if ($text -match '^\d+$') { $pidVal = [int]$text }
  }
  if ($pidVal -gt 0) {
    $proc = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
    if ($proc) {
      $matchesConf = $false
      try {
        $cim = Get-CimInstance Win32_Process -Filter ('ProcessId = ' + $pidVal) -ErrorAction SilentlyContinue
        if ($cim -and $cim.CommandLine -like ('*proxy-' + $Slot + '.conf*')) { $matchesConf = $true }
      } catch {}
      if ($matchesConf) { try { Stop-Process -Id $pidVal -Force -ErrorAction SilentlyContinue } catch {} }
    }
  }
  try {
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'wireproxy*' -and $_.CommandLine -like ('*proxy-' + $Slot + '.conf*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
  for ($i = 0; $i -lt 20; $i++) {
    if (-not (Test-WarpPortOpen $Port)) { return }
    Start-Sleep -Milliseconds 250
  }
  try {
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'wireproxy*' -and $_.CommandLine -like ('*proxy-' + $Slot + '.conf*') } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  } catch {}
  for ($i = 0; $i -lt 10; $i++) {
    if (-not (Test-WarpPortOpen $Port)) { return }
    Start-Sleep -Milliseconds 250
  }
}

function Start-Tunnel {
  if (-not (Test-Path -LiteralPath $Bin)) { Write-RotateLog ('tunnel client missing: ' + $Bin); return $false }
  $conf = Join-Path $Dir ('proxy-' + $Slot + '.conf')
  $pidf = Join-Path $Dir ('proxy-' + $Slot + '.pid')
  if (-not (Write-WarpConfFile -Conf $conf -DevFile $DevFile -Port $Port)) { Write-RotateLog 'saved device is incomplete'; return $false }
  $log = Join-Path $Dir 'tunnel.log'
  $errLog = Join-Path $Dir 'tunnel.err.log'
  $proc = $null
  try {
    $proc = Start-Process -FilePath $Bin -ArgumentList @('-c', $conf, '-s') -WindowStyle Hidden -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog -ErrorAction Stop
  } catch {
    Write-RotateLog 'could not start the tunnel client'
    return $false
  }
  try { [IO.File]::WriteAllText($pidf, ([string]$proc.Id + [string][char]10), (New-Object System.Text.UTF8Encoding($false))) } catch {}
  for ($i = 0; $i -lt 40; $i++) {
    if ($proc.HasExited) { break }
    if (Test-WarpPortOpen $Port) { Write-RotateLog ('tunnel up on 127.0.0.1:' + [string]$Port); return $true }
    Start-Sleep -Milliseconds 250
  }
  Stop-Tunnel
  Write-RotateLog 'the tunnel did not come up (see tunnel.log)'
  return $false
}

function Invoke-RegisterNetwork {
  $kp = New-WarpKeyPair
  $tos = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
  $payload = '{"key":"' + $kp.Public + '","install_id":"","fcm_token":"","tos":"' + $tos + '","model":"PC","serial_number":"","locale":"en_US"}'
  $ok = $false
  $status = 0
  $lastFields = $null
  for ($attempt = 0; $attempt -lt 6 -and -not $ok; $attempt++) {
    $status = 0
    $raw = ''
    try {
      $response = Invoke-WebRequest -UseBasicParsing -Method Post -Uri 'https://api.cloudflareclient.com/v0a2158/reg' -Headers @{ 'CF-Client-Version' = 'a-6.11-2223' } -UserAgent 'okhttp/3.12.1' -ContentType 'application/json' -Body $payload -TimeoutSec 20 -ErrorAction Stop
      $status = [int]$response.StatusCode
      $raw = [string]$response.Content
    } catch {
      try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
    }
    if ($status -eq 429) {
      try { [IO.File]::WriteAllText($Blocked, [string]((Get-NowMs) + 60000), (New-Object System.Text.UTF8Encoding($false))) } catch {}
    }
    if ($status -ge 200 -and $status -lt 300) {
      $f = Read-WarpRegFields $raw
      if ($f) {
        if (-not $f.Key -or $f.Key -eq $kp.Public) {
          $ok = $true
          $lastFields = $f
          break
        } else {
          Write-RotateLog 'registration stored a different key'
        }
      }
    }
    if ($status -ne 0 -and $status -lt 500 -and $status -ne 429) { break }
    if ($status -eq 429) {
      $wait = 2000 -shl $attempt
      if ($wait -gt 30000) { $wait = 30000 }
    } else {
      $wait = 1200 * ($attempt + 1)
    }
    $wait += (Get-RotateRand 700)
    Start-Sleep -Milliseconds $wait
  }
  if (-not $ok -or -not $lastFields) {
    Write-RotateLog ('registration failed: HTTP ' + [string]$status)
    return $false
  }
  $hostName = $lastFields.Host
  $ports = $lastFields.Ports
  if (-not $ports) { $ports = '2408' }
  $ips = Resolve-WarpEdgeIps $hostName
  $fields = @{
    priv = $kp.Private
    peer = $lastFields.Peer
    v4 = $lastFields.V4
    v6 = $lastFields.V6
    deviceId = $lastFields.Id
    token = $lastFields.Token
    accountId = $lastFields.AccountId
    endpointHost = $hostName
    endpointIps = $ips
    endpointPorts = $ports
  }
  if (-not (Test-Path -LiteralPath (Split-Path -Parent $DevFile))) { return $false }
  try { Write-WarpDeviceFile -Path $DevFile -Fields $fields } catch { Write-RotateLog 'could not save the device'; return $false }
  Write-RotateLog ('registered ' + $lastFields.V4 + ' via ' + $hostName)
  return $true
}

function Invoke-RefreshKey {
  $id = Get-WarpField $DevFile 'deviceId'
  $token = Get-WarpField $DevFile 'token'
  if (-not $id -or -not $token) { return $false }
  $kp = New-WarpKeyPair
  $status = 0
  $raw = ''
  try {
    $response = Invoke-WebRequest -UseBasicParsing -Method Patch -Uri ('https://api.cloudflareclient.com/v0a2158/reg/' + $id) -Headers @{ 'CF-Client-Version' = 'a-6.11-2223'; 'Authorization' = ('Bearer ' + $token) } -UserAgent 'okhttp/3.12.1' -ContentType 'application/json' -Body ('{"key":"' + $kp.Public + '"}') -TimeoutSec 20 -ErrorAction Stop
    $status = [int]$response.StatusCode
    $raw = [string]$response.Content
  } catch {
    try { if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode } } catch {}
  }
  if ($status -lt 200 -or $status -ge 300) {
    Write-RotateLog ('key rotation refused: HTTP ' + [string]$status)
    return $false
  }
  $f = Read-WarpRegFields $raw
  if (-not $f) { Write-RotateLog 'key rotation failed: incomplete response'; return $false }
  if ($f.Key -and $f.Key -ne $kp.Public) { Write-RotateLog 'key rotation stored a different key'; return $false }
  $newId = $f.Id
  if (-not $newId) { $newId = $id }
  $newToken = $f.Token
  if (-not $newToken) { $newToken = $token }
  $oldAcct = Get-WarpField $DevFile 'accountId'
  $newAcct = $f.AccountId
  if (-not $newAcct) { $newAcct = $oldAcct }
  $hostName = $f.Host
  $ports = $f.Ports
  if (-not $ports) { $ports = '2408' }
  $ips = Resolve-WarpEdgeIps $hostName
  $fields = @{
    priv = $kp.Private
    peer = $f.Peer
    v4 = $f.V4
    v6 = $f.V6
    deviceId = $newId
    token = $newToken
    accountId = $newAcct
    endpointHost = $hostName
    endpointIps = $ips
    endpointPorts = $ports
  }
  try { Write-WarpDeviceFile -Path $DevFile -Fields $fields } catch { Write-RotateLog 'could not save the device'; return $false }
  Write-RotateLog ('keys rotated ' + $f.V4 + ' via ' + $hostName)
  return $true
}

function Release-Lock {
  if ($script:LockHeld) {
    Remove-Item -LiteralPath $Lock -Force -ErrorAction SilentlyContinue
    $script:LockHeld = $false
  }
}

function Wait-RegisterTurn {
  $deadline = (Get-NowMs) + 45000
  while ($true) {
    if ((Get-NowMs) -ge $deadline) { return }
    try {
      $fs = [IO.File]::Open($Lock, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
      $bytes = [Text.Encoding]::ASCII.GetBytes(([string]$PID + [string][char]10))
      $fs.Write($bytes, 0, $bytes.Length)
      $fs.Close()
      $script:LockHeld = $true
      return
    } catch {}
    $holder = ''
    if (Test-Path -LiteralPath $Lock) {
      try { $holder = [string](Get-Content -LiteralPath $Lock -ErrorAction SilentlyContinue | Select-Object -First 1) } catch {}
    }
    if ($holder -notmatch '^\d+$') {
      Remove-Item -LiteralPath $Lock -Force -ErrorAction SilentlyContinue
      Start-Sleep -Milliseconds 100
      continue
    }
    if ([int]$holder -ne $PID) {
      if (-not (Get-Process -Id ([int]$holder) -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $Lock -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 100
        continue
      }
    }
    Start-Sleep -Milliseconds (1000 + (Get-RotateRand 500))
  }
}

function Register-With-Lock {
  if (Test-DeviceValid) { return $true }
  Wait-RegisterTurn
  if (Test-DeviceValid) { Release-Lock; return $true }
  $ok = Invoke-RegisterNetwork
  Release-Lock
  return $ok
}

function Replace-Device {
  $backup = $null
  if (Test-Path -LiteralPath $DevFile) {
    try { $backup = [IO.File]::ReadAllText($DevFile) } catch {}
  }
  Remove-Item -LiteralPath $DevFile -Force -ErrorAction SilentlyContinue
  if (Register-With-Lock) { return $true }
  if ($backup) {
    try { [IO.File]::WriteAllText($DevFile, $backup, (New-Object System.Text.UTF8Encoding($false))) } catch {}
  }
  return $false
}

function Invoke-EgressOnce {
  $cmd = Get-Command curl.exe -ErrorAction SilentlyContinue
  if (-not $cmd) { return '' }
  foreach ($url in @('https://icanhazip.com', 'https://ifconfig.me/ip', 'https://checkip.amazonaws.com')) {
    $out = ''
    try { $out = [string](& curl.exe -s --max-time 8 --socks5-hostname ('127.0.0.1:' + [string]$Port) $url 2>$null) } catch {}
    $ip = ($out -replace '\s', '').ToLowerInvariant()
    if ($ip -and ($ip -match '^[0-9a-f:.]+$')) { return $ip }
  }
  return ''
}

function Invoke-Egress {
  $until = (Get-NowMs) + 20000
  while ($true) {
    $ip = Invoke-EgressOnce
    if ($ip) { return $ip }
    if ((Get-NowMs) -ge $until) { return '' }
    Start-Sleep -Milliseconds 1500
  }
}

function Invoke-Hop {
  param([int]$Attempt, [int]$Reached)
  Stop-Tunnel
  $have = Test-DeviceValid
  $done = $false
  if ($Attempt -eq 2 -and $have) {
    $token = Get-WarpField $DevFile 'token'
    $devId = Get-WarpField $DevFile 'deviceId'
    if ($token -and $devId) {
      if (Invoke-RefreshKey) { $done = $true }
    }
    if (-not $done -and -not $token) {
      if ((Get-NowMs) -ge (Get-RegBlockedUntil)) {
        if (Replace-Device) { $done = $true } else { Write-RotateLog 'could not gain a device token; keeping the saved device' }
      }
    }
  }
  if (-not $done -and $Attempt -ge 3 -and $Reached -eq 0 -and $have) {
    if ((Get-NowMs) -lt (Get-RegBlockedUntil)) {
      Write-RotateLog 'registration is rate limited; keeping the saved device'
      return $false
    }
    if (Replace-Device) { $done = $true } else { Write-RotateLog 'could not replace the device; keeping the saved device' }
  }
  if (-not $done) {
    if (-not (Test-DeviceValid)) {
      if (-not (Register-With-Lock)) { return $false }
    }
  }
  return (Start-Tunnel)
}

if ($PortArg -notmatch '^\d+$') {
  Write-RotateLog ('invalid port: ' + $PortArg)
  exit 1
}
$Port = [int]$PortArg
if (-not (Test-Path -LiteralPath $Bin)) {
  Write-RotateLog ('tunnel client missing: ' + $Bin)
  exit 1
}
$Slot = Find-Slot
if (-not $Slot) {
  Write-RotateLog ('no tunnel slot listens on 127.0.0.1:' + [string]$Port)
  exit 1
}
if ($Slot -notmatch '^\d+$') {
  Write-RotateLog ('invalid slot for 127.0.0.1:' + [string]$Port)
  exit 1
}
$DevFile = Join-Path $Dir ('device-' + $Slot + '.txt')

$exitCode = 1
try {
  $before = Invoke-EgressOnce
  if (-not $before) { $before = $BurnedArg }
  if ($BurnedArg) { Add-Burned (Get-NetKey $BurnedArg) }
  $reached = 0
  $broken = 0
  $attempt = 1
  while ($attempt -le $WarpHopsMax) {
    if ($attempt -eq 1) { $how = 'new session' }
    elseif ($attempt -eq 2) { $how = 'rotated keys' }
    else { $how = 'restart/reg' }
    $beforeText = 'unknown'
    if ($before) { $beforeText = $before }
    Write-RotateLog ('hopping (' + $how + ', try ' + [string]$attempt + '/' + [string]$WarpHopsMax + ', egress was ' + $beforeText + ')')
    if (-not (Invoke-Hop -Attempt $attempt -Reached $reached)) { break }
    $after = Invoke-Egress
    if (-not $after) {
      $broken = 1
      Write-RotateLog 'the new connection did not come up'
      $attempt++
      continue
    }
    $reached = 1
    $broken = 0
    if ($after -eq $before) {
      Write-RotateLog 'the egress did not move'
      $attempt++
      continue
    }
    if ($attempt -lt $WarpHopsMax) {
      if ($BurnedArg -and $after -eq $BurnedArg) {
        Write-RotateLog 'landed on the burned network'
        $attempt++
        continue
      }
      $key = Get-NetKey $after
      if ($key -and (Test-Burned $key)) {
        Write-RotateLog ('landed on a network that is already out of quota (' + $key + '); hopping again')
        $attempt++
        continue
      }
    }
    Write-RotateLog ('rotated: ' + $beforeText + ' -> ' + $after)
    $exitCode = 0
    break
  }
  if ($exitCode -ne 0 -and $broken -eq 1) {
    Stop-Tunnel
    Write-RotateLog 'the tunnel was closed again because it was not passing any traffic'
  }
} finally {
  Release-Lock
}
exit $exitCode
'@
  [IO.File]::WriteAllText($path, $content, (New-Object System.Text.UTF8Encoding($false)))
}

function Set-WarpLauncher {
  $path = Join-Path $WarpDir 'up.ps1'
  $launcher = @'
# Starts the local exit routes gretong's installer provisioned.
$ErrorActionPreference = 'SilentlyContinue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$bin = Join-Path $dir 'wireproxy.exe'
if (-not (Test-Path -LiteralPath $bin)) { exit 0 }
$topup = Join-Path $dir 'topup.ps1'
if (Test-Path -LiteralPath $topup) {
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }
  try { Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$topup) -WindowStyle Hidden -RedirectStandardOutput (Join-Path $dir 'topup.out.log') -RedirectStandardError (Join-Path $dir 'topup.err.log') | Out-Null } catch {}
}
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

function Start-WarpTopup {
  $path = Join-Path $WarpDir 'topup.ps1'
  if (-not (Test-Path -LiteralPath $path)) { return }
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }
  $log = Join-Path $WarpDir 'topup.out.log'
  $errLog = Join-Path $WarpDir 'topup.err.log'
  try {
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',$path) -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError $errLog -ErrorAction Stop | Out-Null
  } catch {}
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
      Write-Host "  exit route $slot/${WarpSlots}: up on 127.0.0.1:$port"
    } else {
      Write-Host "  exit route $slot/${WarpSlots}: unavailable"
      if ($script:WarpRateLimited -and -not (Test-Path -LiteralPath $dev)) { $skipped++ }
    }
  }
  if ($skipped -gt 0) {
    Write-Host "  $skipped local exit route(s) skipped after Cloudflare rate limit (HTTP 429)"
  }
  Set-WarpCommonScript
  Set-WarpTopupScript
  Set-WarpRotateScript
  Set-WarpLauncher
  if ($ok -eq 0) {
    if ($script:WarpRateLimited) {
      $script:RoutesStatus = "unavailable (Cloudflare rate limit HTTP 429; adding routes automatically)"
      Write-Warning 'Cloudflare is rate limiting new exit routes from this network; gretong adds them automatically in the background'
    } else {
      $script:RoutesStatus = 'none (direct connection)'
      Write-Warning 'no local exit route could be started; farming will use a direct connection'
    }
    Start-WarpTopup
    return
  }
  if (Write-ProxiesFile) {
    if ($skipped -gt 0) {
      $script:RoutesStatus = "$ok local tunnels ($skipped pending, added automatically)"
    } else {
      $script:RoutesStatus = "$ok local tunnels"
    }
  } else {
    $script:RoutesStatus = "$ok local tunnels (kept existing $ProxiesFile)"
  }
  if ($ok -lt $WarpSlots) {
    Start-WarpTopup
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
  if ($AutostartStatus) { Write-Row 'Autostart' $AutostartStatus }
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
    Get-AutostartPlan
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
  if ($Provision) {
    New-Item -ItemType Directory -Force -Path $HomeDir | Out-Null
    Set-Proxies
    Write-Host "Routes: $($RoutesStatus)"
    exit 0
  }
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
  Set-Autostart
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
