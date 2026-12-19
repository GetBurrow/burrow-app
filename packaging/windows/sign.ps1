<#
.SYNOPSIS
  Signs one file with Azure Trusted Signing (Artifact Signing). Used by Inno
  Setup as the "burrowsign" sign tool so the uninstaller and the installer are
  signed while ISCC builds them (see burrow.iss).

.DESCRIPTION
  Needs the ArtifactSigning PowerShell module (the azure/artifact-signing-action
  step in .github/workflows/desktop.yml installs it) and these environment
  variables:
    AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET   (service principal)
    TRUSTED_SIGNING_ENDPOINT   e.g. https://weu.codesigning.azure.net/
    TRUSTED_SIGNING_ACCOUNT    the signing account name
    TRUSTED_SIGNING_PROFILE    the certificate profile name

.EXAMPLE
  ISCC /DSIGN "/Sburrowsign=pwsh -NoProfile -File C:\src\packaging\windows\sign.ps1 $f" burrow.iss
#>
param([Parameter(Mandatory = $true)][string]$File)
$ErrorActionPreference = 'Stop'

foreach ($name in 'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_CLIENT_SECRET',
  'TRUSTED_SIGNING_ENDPOINT', 'TRUSTED_SIGNING_ACCOUNT', 'TRUSTED_SIGNING_PROFILE') {
  if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
    throw "sign.ps1: $name is not set"
  }
}

Import-Module ArtifactSigning
$params = @{
  Endpoint                       = $env:TRUSTED_SIGNING_ENDPOINT
  CodeSigningAccountName         = $env:TRUSTED_SIGNING_ACCOUNT
  CertificateProfileName         = $env:TRUSTED_SIGNING_PROFILE
  Files                          = $File
  FileDigest                     = 'SHA256'
  TimestampRfc3161               = 'http://timestamp.acs.microsoft.com'
  TimestampDigest                = 'SHA256'
  # Only the service principal from the environment, like the action.
  ExcludeEnvironmentCredential   = $false
  ExcludeWorkloadIdentityCredential = $true
  ExcludeManagedIdentityCredential  = $true
  ExcludeSharedTokenCacheCredential = $true
  ExcludeVisualStudioCredential     = $true
  ExcludeVisualStudioCodeCredential = $true
  ExcludeAzureCliCredential         = $true
  ExcludeAzurePowerShellCredential  = $true
  ExcludeAzureDeveloperCliCredential = $true
  ExcludeInteractiveBrowserCredential = $true
}
Invoke-ArtifactSigning @params

$sig = Get-AuthenticodeSignature -FilePath $File
if ($sig.Status -ne 'Valid') { throw "sign.ps1: $File is not validly signed after signing: $($sig.Status)" }
Write-Host "Signed $File ($($sig.SignerCertificate.Subject))"
