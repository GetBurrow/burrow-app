<#
.SYNOPSIS
  Stages the WireGuard components the Burrow installer bundles.

.DESCRIPTION
  Puts into packaging\windows\wireguard\ what burrow.iss installs to
  {app}\wireguard\:

    burrow-helper.exe   Burrow helper service + WireGuard tunnel
                            service (built here from packaging\windows\helper
                            with Go; wireguard-windows' tunnel package linked in)
    wireguard.dll           official WireGuardNT driver library (amd64), from
                            the pinned wireguard-nt SDK zip; signed by
                            WireGuard LLC — the signature is checked
    LICENSE-wireguard-nt.txt

  The wireguard-nt zip must match -Sha256 (CI pins version and hash).

.EXAMPLE
  powershell -File packaging\windows\stage-wireguard.ps1 `
    -WireGuardNtZip $HOME\Downloads\wireguard-nt-1.1.zip -Sha256 <sha256>
#>
param(
  [Parameter(Mandatory = $true)][string]$WireGuardNtZip,
  [Parameter(Mandatory = $true)][string]$Sha256,
  # Skip building the helper (when it was built and signed separately).
  [string]$HelperExe
)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$stage = Join-Path $here 'wireguard'
$WireGuardNtZip = (Resolve-Path $WireGuardNtZip).Path

$actual = (Get-FileHash -Algorithm SHA256 -Path $WireGuardNtZip).Hash
if ($actual -ne $Sha256.ToUpperInvariant()) { throw "wireguard-nt SHA-256 mismatch: expected $Sha256, got $actual" }

if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
$extract = Join-Path ([IO.Path]::GetTempPath()) ("wgnt-" + [Guid]::NewGuid())
Expand-Archive -Path $WireGuardNtZip -DestinationPath $extract
$dll = Join-Path $extract 'wireguard-nt\bin\amd64\wireguard.dll'
if (-not (Test-Path $dll)) {
  Get-ChildItem -Recurse $extract | ForEach-Object FullName | Write-Host
  throw 'wireguard-nt\bin\amd64\wireguard.dll not found in the zip'
}
$sig = Get-AuthenticodeSignature -FilePath $dll
if ($sig.Status -ne 'Valid') { throw "wireguard.dll signature is not valid: $($sig.Status)" }
if ($sig.SignerCertificate.Subject -notmatch 'WireGuard') { throw "wireguard.dll is not signed by WireGuard: $($sig.SignerCertificate.Subject)" }
Write-Host "wireguard.dll signed by: $($sig.SignerCertificate.Subject)"
Copy-Item $dll $stage
Copy-Item (Join-Path $extract 'wireguard-nt\LICENSE.txt') (Join-Path $stage 'LICENSE-wireguard-nt.txt')
Remove-Item -Recurse -Force $extract

if ($HelperExe) {
  Copy-Item $HelperExe (Join-Path $stage 'burrow-helper.exe')
} else {
  Push-Location (Join-Path $here 'helper')
  try {
    $env:GOOS = 'windows'; $env:GOARCH = 'amd64'; $env:CGO_ENABLED = '0'
    go version
    go test ./...
    if ($LASTEXITCODE -ne 0) { throw 'helper tests failed' }
    go build -trimpath -ldflags '-s -w' -o (Join-Path $stage 'burrow-helper.exe') .
    if ($LASTEXITCODE -ne 0) { throw 'helper build failed' }
  } finally { Pop-Location }
}
Get-ChildItem $stage | Select-Object Name, Length | Format-Table -AutoSize
