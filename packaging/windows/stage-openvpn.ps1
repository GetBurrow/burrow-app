<#
.SYNOPSIS
  Stages the OpenVPN 2.6 components the Burrow installer bundles.

.DESCRIPTION
  Extracts the official OpenVPN community MSI (reads its tables with the
  Windows Installer API and unpacks the embedded cabinet with 7-Zip; nothing
  is installed and no custom action runs) and copies what burrow.iss
  expects into packaging\windows\openvpn\:

    openvpn\bin\openvpn.exe, openvpnserv.exe, tapctl.exe
    openvpn\bin\*.dll                      OpenSSL, pkcs11-helper, vcruntime140,
                                           openvpnservmsg (service event messages)
    openvpn\drivers\tap-windows6\         OemVista.inf/tap0901.sys/.cat (from -TapZip)
    openvpn\drivers\ovpn-dco\win10\        ovpn-dco.inf/.sys/.cat (NetAdapterCx 2.0)
    openvpn\drivers\ovpn-dco\win11\        ovpn-dco.inf/.sys/.cat (NetAdapterCx 2.1,
                                           Windows 11 / Server 2022, build 20348+)
    openvpn\LICENSE-openvpn.txt

  The 2.6 MSI carries both ovpn-dco builds (from its ovpn-dco merge module, in
  "...\Common Files\ovpn-dco\Win10" and "...\Win11") and picks one at install
  time; burrow.iss makes the same choice.

  Download (verify the GPG signature / Authenticode signature):
    OpenVPN MSI:  https://openvpn.net/community-downloads/
                  e.g. OpenVPN-2.6.22-I001-amd64.msi
    TAP-Windows6: https://github.com/OpenVPN/tap-windows6/releases
                  dist.win10.zip (9.27.0), Microsoft-signed. Burrow uses it for
                  profiles ovpn-dco cannot run (compression, dev tap, ...).

  With -Sha256 the MSI must also match that checksum (CI pins it).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File packaging\windows\stage-openvpn.ps1 `
    -Msi $HOME\Downloads\OpenVPN-2.6.22-I001-amd64.msi -TapZip $HOME\Downloads\dist.win10.zip
#>
param(
  [Parameter(Mandatory = $true)][string]$Msi,
  [string]$Sha256,
  [Parameter(Mandatory = $true)][string]$TapZip,
  [string]$TapSha256
)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$stage = Join-Path $here 'openvpn'
$extract = Join-Path ([IO.Path]::GetTempPath()) ("ovpn-msi-" + [Guid]::NewGuid())
$Msi = (Resolve-Path $Msi).Path

if ($Sha256) {
  $actual = (Get-FileHash -Algorithm SHA256 -Path $Msi).Hash
  if ($actual -ne $Sha256.ToUpperInvariant()) { throw "MSI SHA-256 mismatch: expected $Sha256, got $actual" }
}

$sig = Get-AuthenticodeSignature -FilePath $Msi
if ($sig.Status -ne 'Valid') { throw "MSI signature is not valid: $($sig.Status)" }
if ($sig.SignerCertificate.Subject -notmatch 'OpenVPN') { throw "MSI is not signed by OpenVPN: $($sig.SignerCertificate.Subject)" }
Write-Host "MSI signed by: $($sig.SignerCertificate.Subject)"

# --- Extraction ---------------------------------------------------------------
# Not `msiexec /a`: the ovpn-dco merge module runs a type-51 custom action in
# AdminExecuteSequence that points its directory at the real
# [ProgramFiles64Folder], so an administrative install writes the driver files
# to C:\Program Files\Common Files\ovpn-dco on the build machine instead of
# TARGETDIR (that is why CI found no ovpn-dco.inf). Instead we read the File /
# Component / Directory tables with the Windows Installer API, unpack the
# embedded cabinet(s) with 7-Zip and lay the files out ourselves. No custom
# actions run and nothing is written outside $extract.

function Invoke-Com($Object, [string]$Name, [string]$Kind, [object[]]$Arguments = @()) {
  $flags = [Reflection.BindingFlags]::$Kind
  return $Object.GetType().InvokeMember($Name, $flags, $null, $Object, $Arguments)
}

# Returns the rows of an MSI SQL query as string arrays.
function Get-MsiRows($Database, [string]$Sql, [int]$Columns) {
  $view = Invoke-Com $Database 'OpenView' 'InvokeMethod' @($Sql)
  Invoke-Com $view 'Execute' 'InvokeMethod' | Out-Null
  $rows = [Collections.Generic.List[object]]::new()
  while ($true) {
    $rec = Invoke-Com $view 'Fetch' 'InvokeMethod'
    if ($null -eq $rec) { break }
    $row = [string[]]::new($Columns)
    for ($i = 1; $i -le $Columns; $i++) { $row[$i - 1] = Invoke-Com $rec 'StringData' 'GetProperty' @($i) }
    $rows.Add($row)
  }
  Invoke-Com $view 'Close' 'InvokeMethod' | Out-Null
  return , $rows
}

# Long target name from an MSI "short|long" (optionally "target:source") value.
function Get-MsiLongName([string]$Value) {
  $target = ($Value -split ':', 2)[0]
  return ($target -split '\|', 2)[-1]
}

# Maps every File row to its path relative to TARGETDIR, from the Directory
# table alone (custom actions that redirect directories are ignored). Pure,
# so it can be tested off Windows.
#   $Directories: rows (Directory, Directory_Parent, DefaultDir)
#   $Components:  rows (Component, Directory_)
#   $Files:       rows (File, Component_, FileName)
# Returns a hashtable File key -> relative path.
function Resolve-MsiLayout($Directories, $Components, $Files) {
  $dirs = @{}
  foreach ($d in $Directories) { $dirs[$d[0]] = $d }
  $cache = @{}
  $resolve = $null
  $resolve = {
    param([string]$Id, [int]$Depth)
    if ($cache.ContainsKey($Id)) { return $cache[$Id] }
    if ($Depth -gt 64) { throw "Directory table loop at $Id" }
    $row = $dirs[$Id]
    if (-not $row) { throw "Directory $Id missing from the Directory table" }
    $name = Get-MsiLongName $row[2]
    $parent = $row[1]
    $path = if ([string]::IsNullOrEmpty($parent) -or $parent -eq $Id) {
      ''  # root (TARGETDIR / SourceDir)
    } else {
      $base = & $resolve $parent ($Depth + 1)
      if ($name -eq '.') { $base } elseif ($base) { Join-Path $base $name } else { $name }
    }
    $cache[$Id] = $path
    return $path
  }
  $compDir = @{}
  foreach ($c in $Components) { $compDir[$c[0]] = $c[1] }
  $layout = @{}
  foreach ($f in $Files) {
    $dir = & $resolve $compDir[$f[1]] 0
    $layout[$f[0]] = if ($dir) { Join-Path $dir (Get-MsiLongName $f[2]) } else { Get-MsiLongName $f[2] }
  }
  return $layout
}

function Find-SevenZip {
  $cmd = Get-Command 7z.exe, 7z, 7zz -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($cmd) { return $cmd.Source }
  foreach ($c in "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe") {
    if ($c -and (Test-Path $c)) { return $c }
  }
  throw '7-Zip not found (needed to unpack the MSI cabinet). Install it, e.g. "choco install 7zip".'
}

function Show-Tree([string]$Path) {
  Write-Host "---- contents of $Path ----"
  if (Test-Path $Path) {
    Get-ChildItem -Recurse -Force $Path | ForEach-Object {
      '{0,10}  {1}' -f $(if ($_.PSIsContainer) { '<dir>' } else { $_.Length }), $_.FullName.Substring($Path.Length)
    } | Write-Host
  }
  Write-Host '---- end ----'
}

function Expand-Msi([string]$MsiPath, [string]$Destination) {
  $installer = New-Object -ComObject WindowsInstaller.Installer
  $db = Invoke-Com $installer 'OpenDatabase' 'InvokeMethod' @($MsiPath, 0)
  $directories = Get-MsiRows $db 'SELECT `Directory`, `Directory_Parent`, `DefaultDir` FROM `Directory`' 3
  $components = Get-MsiRows $db 'SELECT `Component`, `Directory_` FROM `Component`' 2
  $files = Get-MsiRows $db 'SELECT `File`, `Component_`, `FileName` FROM `File`' 3
  $media = Get-MsiRows $db 'SELECT `DiskId`, `Cabinet` FROM `Media`' 2
  Write-Host "MSI tables: $($files.Count) files, $($components.Count) components, $($directories.Count) directories, media: $(($media | ForEach-Object { $_[1] }) -join ', ')"
  foreach ($o in $db, $installer) {
    try { [Runtime.InteropServices.Marshal]::ReleaseComObject($o) | Out-Null } catch { }
  }

  $layout = Resolve-MsiLayout $directories $components $files

  # Embedded cabinets are "#name" in the Media table. Recent 7-Zip opens an
  # MSI with a single cabinet straight through to the cabinet's files; older
  # versions (or several cabinets) give the raw streams, in which case each
  # cabinet stream is unpacked in a second step. Either way the files end up
  # named by their File table key.
  $sevenZip = Find-SevenZip
  Write-Host "Using $sevenZip"
  $streams = Join-Path $Destination '.streams'
  $flat = Join-Path $Destination '.cab'
  New-Item -ItemType Directory -Force -Path $streams, $flat | Out-Null
  & $sevenZip x -y "-o$streams" $MsiPath | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "7-Zip could not open $MsiPath (exit $LASTEXITCODE)" }
  $unpackedCab = $false
  foreach ($m in $media) {
    $cab = $m[1]
    if ([string]::IsNullOrEmpty($cab)) { continue }
    if (-not $cab.StartsWith('#')) { throw "External cabinet $cab is not supported" }
    $name = $cab.Substring(1)
    $cabFile = Get-ChildItem -Recurse -File $streams | Where-Object { $_.Name -eq $name -or $_.Name -like "*$name" } | Select-Object -First 1
    if ($cabFile) {
      Write-Host "Unpacking cabinet $($cabFile.Name) ($($cabFile.Length) bytes)"
      & $sevenZip x -y "-o$flat" $cabFile.FullName | Out-Null
      if ($LASTEXITCODE -ne 0) { throw "7-Zip could not unpack $name (exit $LASTEXITCODE)" }
      $unpackedCab = $true
    }
  }
  if (-not $unpackedCab) {
    Write-Host '7-Zip unpacked the cabinet directly'
    Remove-Item -Recurse -Force $flat
    $flat = $streams
  }

  # Cabinet entries are named by File key.
  $placed = 0
  foreach ($key in $layout.Keys) {
    $src = Join-Path $flat $key
    if (-not (Test-Path -LiteralPath $src)) { continue }  # e.g. uncompressed/absent
    $dst = Join-Path $Destination $layout[$key]
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dst) | Out-Null
    Move-Item -LiteralPath $src -Destination $dst -Force
    $placed++
  }
  Write-Host "Extracted $placed of $($layout.Count) files to $Destination"
  Remove-Item -Recurse -Force $streams
  if (Test-Path $flat) { Remove-Item -Recurse -Force $flat }
  if ($placed -eq 0) { Show-Tree $Destination; throw 'No files extracted from the MSI' }
}

New-Item -ItemType Directory -Force -Path $extract | Out-Null
try {
  Expand-Msi $Msi $extract
} catch {
  Show-Tree $extract
  throw
}

if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path "$stage\bin", "$stage\drivers\ovpn-dco\win10", "$stage\drivers\ovpn-dco\win11" | Out-Null

function Find-One([string]$name) {
  # Prefer amd64 copies when the MSI carries several architectures.
  $f = Get-ChildItem -Path $extract -Recurse -Filter $name |
    Sort-Object { $_.FullName -notmatch 'amd64|x64' } | Select-Object -First 1
  if (-not $f) { Show-Tree $extract; throw "$name not found in MSI" }
  return $f
}

$openvpnExe = Find-One 'openvpn.exe'
$binDir = $openvpnExe.DirectoryName
Copy-Item "$binDir\openvpn.exe", "$binDir\openvpnserv.exe", "$binDir\tapctl.exe" "$stage\bin\"
# Runtime DLLs only: not the OpenVPN GUI's PLAP (pre-logon) provider.
Get-ChildItem "$binDir\*.dll" | Where-Object { $_.Name -notlike 'libopenvpn_plap*' } |
  Copy-Item -Destination "$stage\bin\"
foreach ($dll in 'libcrypto-3-x64.dll', 'libssl-3-x64.dll', 'openvpnservmsg.dll') {
  if (-not (Test-Path "$stage\bin\$dll")) { throw "$dll missing next to openvpn.exe in the MSI" }
}

# Both ovpn-dco builds: ...\ovpn-dco\Win10\ and ...\ovpn-dco\Win11\.
$infs = @(Get-ChildItem -Path $extract -Recurse -Filter 'ovpn-dco.inf')
foreach ($os in 'win10', 'win11') {
  $inf = $infs | Where-Object { $_.Directory.Name -ieq $os } | Select-Object -First 1
  if (-not $inf) {
    Show-Tree $extract
    throw "ovpn-dco.inf for $os not found in MSI (found: $(($infs | ForEach-Object FullName) -join ', '))"
  }
  Copy-Item "$($inf.DirectoryName)\*" "$stage\drivers\ovpn-dco\$os\" -Recurse
  foreach ($ext in 'inf', 'sys', 'cat') {
    if (-not (Test-Path "$stage\drivers\ovpn-dco\$os\ovpn-dco.$ext")) { throw "ovpn-dco.$ext missing for $os" }
  }
}

# The OpenVPN programs and the driver catalogs keep their own signatures
# (OpenVPN Inc. / Microsoft); refuse anything unsigned. (.sys files may be
# signed only through their .cat, so they are not checked one by one.)
Get-ChildItem "$stage\bin\*.exe" | ForEach-Object {
  $s = Get-AuthenticodeSignature -FilePath $_.FullName
  if ($s.Status -ne 'Valid') { throw "$($_.FullName) is not validly signed: $($s.Status)" }
}
Get-ChildItem -Recurse -Path "$stage\drivers" -Filter '*.cat' | ForEach-Object {
  $s = Get-AuthenticodeSignature -FilePath $_.FullName
  if ($s.Status -ne 'Valid') { Write-Warning "$($_.FullName): catalog signature $($s.Status)" }
  else { Write-Host "$($_.Name) ($($_.Directory.Name)) signed by $($s.SignerCertificate.Subject)" }
}

$license = Get-ChildItem -Path $extract -Recurse -Include 'license.txt', 'COPYING*' | Select-Object -First 1
if ($license) { Copy-Item $license.FullName "$stage\LICENSE-openvpn.txt" }

# tap-windows6 (separate signed release; the OpenVPN MSI only carries it
# inside a custom-action DLL).
if ($TapSha256) {
  $actual = (Get-FileHash -Algorithm SHA256 -Path $TapZip).Hash
  if ($actual -ne $TapSha256.ToUpperInvariant()) { throw "TAP zip SHA-256 mismatch: expected $TapSha256, got $actual" }
}
$tz = Join-Path $extract 'tap'
Expand-Archive -Path $TapZip -DestinationPath $tz -Force
$tapInf = Get-ChildItem -Recurse -Path $tz -Filter 'OemVista.inf' | Where-Object { $_.Directory.Name -ieq 'amd64' } | Select-Object -First 1
if (-not $tapInf) { Show-Tree $tz; throw 'amd64\OemVista.inf not found in the TAP zip' }
New-Item -ItemType Directory -Force -Path "$stage\drivers\tap-windows6" | Out-Null
foreach ($f in 'OemVista.inf', 'tap0901.sys', 'tap0901.cat') {
  Copy-Item (Join-Path $tapInf.DirectoryName $f) "$stage\drivers\tap-windows6\"
}
$s = Get-AuthenticodeSignature -FilePath "$stage\drivers\tap-windows6\tap0901.cat"
if ($s.Status -ne 'Valid') { throw "tap0901.cat is not validly signed: $($s.Status)" }
Write-Host "tap0901.cat signed by $($s.SignerCertificate.Subject)"

Remove-Item -Recurse -Force $extract
Write-Host "Staged OpenVPN components in $stage"
Get-ChildItem -Recurse $stage | Select-Object FullName, Length | Format-Table -AutoSize
