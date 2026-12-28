<#
.SYNOPSIS
  For a person, elevated: puts a gate record into C:\ProgramData\multiagents-config-b, writable by administrators only.
.DESCRIPTION
  1. Run acceptance.tests.ps1 -GatePath <file> and launch.tests.ps1 as the normal user, in the checkout that will run jobs.
  2. Note the sha256 that acceptance.tests.ps1 printed for the gate record.
  3. In PowerShell 7 started with "Run as administrator":
       pwsh -NoProfile -File <checkout>\docker\base\config-b\gate-admin.ps1 -GateFile <file> -Sha256 <hash>
  First use creates the folder (owner Administrators, inheritance cut, SYSTEM and Administrators full, Users read).
  Later uses only replace gate.json. An existing folder with any other owner or permissions is refused, not repaired.
  To undo: delete C:\ProgramData\multiagents-config-b (elevated). Operational launches are then refused again.
#>
param(
  [Parameter(Mandatory)][string]$GateFile,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$Sha256
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")
. (Join-Path $PSScriptRoot "snapshot.ps1")
. (Join-Path $PSScriptRoot "gate-root.ps1")

if (-not (Test-ConfigBElevated)) { throw "Run this in an elevated PowerShell 7 (Run as administrator). Nothing was changed." }
# Read once: the bytes that are checked are the bytes that are written.
$bytes = [System.IO.File]::ReadAllBytes((Get-ConfigBFullPath $GateFile))
if ((Get-Sha256Hex $bytes) -cne $Sha256.ToLowerInvariant()) { throw "The gate file's sha256 is not the given one. Nothing was changed." }

$root = $script:ConfigBGateRoot
$file = Join-Path $root $script:ConfigBGateFileName
Assert-NoReparseChain $file
if (-not (Test-Path -LiteralPath $root)) {
  $sec = [System.Security.AccessControl.DirectorySecurity]::new()
  $sec.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)')
  [System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($root), $sec)
}
$bad = @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $root) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids -RequireProtected)
if ($bad.Count -gt 0) { throw "'$root' already exists with other permissions: $($bad -join '; '). It was not changed; look at it first." }

# A new file each time, so it takes the folder's permissions; the owner is set explicitly.
if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
[System.IO.File]::WriteAllBytes($file, $bytes)
& icacls $file /setowner '*S-1-5-32-544' | Out-Null
if ($LASTEXITCODE -ne 0) { throw "could not set the owner of $file (icacls exit $LASTEXITCODE)" }
Assert-ConfigBGateRoot $root
Write-Host "gate installed: $file"
Write-Host "sha256: $(Get-FileSha256 $file)"
