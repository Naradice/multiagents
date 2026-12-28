<#
.SYNOPSIS
  For a person, elevated: creates C:\ProgramData\multiagents-config-b (once) and installs a gate record in it.
.DESCRIPTION
  This file runs with administrator rights, so it must not come from a folder that a normal account can write.
  Follow "Installing the gate" in README.md: copy it to C:\Program Files, compare the copy's sha256, run the copy.
  It is one file on purpose: it loads nothing else, runs no other program, and takes modules only from PowerShell itself.
  Order: every check first (this process, the gate's hash, all parent folders, whatever is already there), then the changes.
  Anything unexpected that already exists is refused, never repaired. The gate is replaced in one step.
  Folder:         owner Administrators, inheritance cut, SYSTEM and Administrators full, Users read.
  budget-claims:  the same, and Users may create an entry; nobody but administrators can change or delete one.
#>
param(
  [Parameter(Mandatory)][string]$GateFile,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$Sha256
)
$ErrorActionPreference = "Stop"
$env:PSModulePath = [System.IO.Path]::Combine($PSHOME, 'Modules')   # never a module from the user's own folder
Set-StrictMode -Version 3

# ── Copies of the launcher's own rules (gate-root.ps1, snapshot.ps1). operational.tests.ps1 checks that they are identical. ──
$script:ConfigBGateRoot = 'C:\ProgramData\multiagents-config-b'
$script:ConfigBGateFileName = 'gate.json'
$script:ConfigBClaimDir = 'C:\ProgramData\multiagents-config-b\budget-claims'
$script:GateTrustedSids = @('S-1-5-18', 'S-1-5-32-544')
$script:GateParentTrustedSids = $script:GateTrustedSids + @('S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$script:GateWriteMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x02000000 -bor 0x10000000 -bor 0x40000000
$script:GateParentMask = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x02000000 -bor 0x10000000

function Get-SnapshotFullPath([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { throw "Path is empty." }
  if ($Path -cmatch '\A[A-Za-z]:[^\\/]') { throw "Path '$Path' is drive-relative; give an absolute path." }
  $base = (Get-Location -PSProvider FileSystem).ProviderPath
  return [IO.Path]::GetFullPath($Path, $base)
}

function Assert-NoReparseChain([string]$Path) {
  $cur = Get-SnapshotFullPath $Path
  while ($cur) {
    if (Test-Path -LiteralPath $cur) {
      if ([IO.File]::GetAttributes($cur) -band [IO.FileAttributes]::ReparsePoint) {
        throw "reparse point (symlink, junction or mount point) in path: '$cur'"
      }
    }
    $parent = [IO.Path]::GetDirectoryName($cur)
    if (-not $parent -or $parent -ceq $cur) { break }
    $cur = $parent
  }
}

function Get-ConfigBAclProblems {
  param([Parameter(Mandatory)][string]$Sddl, [Parameter(Mandatory)][int]$Mask, [Parameter(Mandatory)][string[]]$TrustedSids,
        [switch]$RequireProtected, [switch]$IgnoreInheritOnly)
  $sd = [System.Security.AccessControl.RawSecurityDescriptor]::new($Sddl)
  $problems = @()
  if ($null -eq $sd.Owner) { $problems += "no owner" }
  elseif ($TrustedSids -cnotcontains $sd.Owner.Value) { $problems += "owner is $($sd.Owner.Value), not an administrator account" }
  if ($null -eq $sd.DiscretionaryAcl) { return @($problems + "no access list (everyone has full access)") }
  if ($RequireProtected -and -not ($sd.ControlFlags -band [System.Security.AccessControl.ControlFlags]::DiscretionaryAclProtected)) {
    $problems += "permissions are inherited from the parent folder (inheritance is not cut)"
  }
  foreach ($ace in $sd.DiscretionaryAcl) {
    if ($ace -isnot [System.Security.AccessControl.CommonAce]) { $problems += "an entry of an unknown kind ($($ace.AceType))"; continue }
    if ($ace.AceQualifier -eq [System.Security.AccessControl.AceQualifier]::AccessDenied) { continue }
    if ($ace.AceQualifier -ne [System.Security.AccessControl.AceQualifier]::AccessAllowed -or $ace.IsCallback) { $problems += "an entry of an unknown kind ($($ace.AceType))"; continue }
    if ($IgnoreInheritOnly -and ($ace.AceFlags -band [System.Security.AccessControl.AceFlags]::InheritOnly)) { continue }
    if ($TrustedSids -ccontains $ace.SecurityIdentifier.Value) { continue }
    if ($ace.AccessMask -band $Mask) { $problems += "$($ace.SecurityIdentifier.Value) may write (0x$('{0:x}' -f $ace.AccessMask))" }
  }
  return $problems
}

function Get-ConfigBSddl([string]$Path) {
  $sections = [System.Security.AccessControl.AccessControlSections]'Access, Owner'
  $sec = if (Test-Path -LiteralPath $Path -PathType Container) { [System.Security.AccessControl.DirectorySecurity]::new($Path, $sections) }
    else { [System.Security.AccessControl.FileSecurity]::new($Path, $sections) }
  return $sec.GetSecurityDescriptorSddlForm($sections)
}

function Get-ConfigBAncestorProblems([string]$Path) {
  $p = [System.IO.Path]::GetDirectoryName($Path)
  while ($p) {
    foreach ($x in @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $p) -Mask $script:GateParentMask -TrustedSids $script:GateParentTrustedSids -IgnoreInheritOnly)) { "parent folder ${p}: $x" }
    $p = [System.IO.Path]::GetDirectoryName($p)
  }
}

function Assert-ConfigBGateRoot([string]$Root) {
  $file = Join-Path $Root $script:ConfigBGateFileName
  if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Gate folder refused: '$Root' does not exist. A person creates it with gate-admin.ps1 (elevated)." }
  Assert-NoReparseChain $file
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Gate folder refused: no $($script:ConfigBGateFileName) in '$Root'." }
  $problems = @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $Root) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids -RequireProtected | ForEach-Object { "folder: $_" })
  $problems += @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $file) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids | ForEach-Object { "file: $_" })
  $problems += @(Get-ConfigBAncestorProblems $Root)
  if ($problems.Count -gt 0) { throw "Gate folder refused: '$Root': $($problems -join '; ')" }
}

function Get-ConfigBClaimDirProblems([string]$Sddl) {
  # On the folder itself, others may add files (0x2) and nothing else that writes.
  Get-ConfigBAclProblems -Sddl $Sddl -Mask ($script:GateWriteMask -band -bnot 0x2) -TrustedSids $script:GateTrustedSids -RequireProtected
  # What a new entry inherits must not write at all, and the creator must not keep the owner's right to change permissions.
  $ownerLimited = $false
  $dacl = [System.Security.AccessControl.RawSecurityDescriptor]::new($Sddl).DiscretionaryAcl
  foreach ($ace in @($dacl | Where-Object { $_ -is [System.Security.AccessControl.CommonAce] })) {
    if (-not ($ace.AceFlags -band [System.Security.AccessControl.AceFlags]::ObjectInherit) -or $ace.AceQualifier -ne [System.Security.AccessControl.AceQualifier]::AccessAllowed) { continue }
    if ($ace.SecurityIdentifier.Value -ceq 'S-1-3-4') { $ownerLimited = $true }
    if ($script:GateTrustedSids -cnotcontains $ace.SecurityIdentifier.Value -and ($ace.AccessMask -band 0x2)) { "$($ace.SecurityIdentifier.Value) may write existing entries" }
  }
  if (-not $ownerLimited) { "an entry's creator could change its permissions (no OWNER RIGHTS entry)" }
}

function Assert-ConfigBClaimDir([string]$Dir) {
  if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { throw "Budget claim folder refused: '$Dir' does not exist. A person creates it with gate-admin.ps1 (elevated)." }
  Assert-NoReparseChain $Dir
  $problems = @(Get-ConfigBClaimDirProblems (Get-ConfigBSddl $Dir)) + @(Get-ConfigBAncestorProblems $Dir)
  if ($problems.Count -gt 0) { throw "Budget claim folder refused: '$Dir': $($problems -join '; ')" }
}

function Test-ConfigBElevated {
  return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ── The installer ──
$script:GateFolderSddl = 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
$script:ClaimFolderSddl = 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200ab;;;BU)(A;OIIO;0x120089;;;BU)(A;OIIO;0x120089;;;OW)'

function New-AdminFolder([string]$Path, [string]$Sddl) {
  $sec = [System.Security.AccessControl.DirectorySecurity]::new()
  $sec.SetSecurityDescriptorSddlForm($Sddl)
  [System.IO.FileSystemAclExtensions]::Create([System.IO.DirectoryInfo]::new($Path), $sec)
}

function Install-ConfigBGate([byte[]]$Bytes, [string]$Root, [string]$ClaimDir, [string]$OwnerSid) {
  $file = [System.IO.Path]::Combine($Root, $script:ConfigBGateFileName)
  # 1. Checks. Nothing is created, removed or written before all of them pass.
  Assert-NoReparseChain $file
  Assert-NoReparseChain $ClaimDir
  $bad = @(Get-ConfigBAncestorProblems $Root)
  $hasRoot = Test-Path -LiteralPath $Root; $hasFile = Test-Path -LiteralPath $file; $hasClaims = Test-Path -LiteralPath $ClaimDir
  if ($hasRoot) { $bad += @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $Root) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids -RequireProtected | ForEach-Object { "folder: $_" }) }
  if ($hasFile) {
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { $bad += "$($script:ConfigBGateFileName) is not a file" }
    $bad += @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $file) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids | ForEach-Object { "file: $_" })
  }
  if ($hasClaims) { $bad += @(Get-ConfigBClaimDirProblems (Get-ConfigBSddl $ClaimDir) | ForEach-Object { "budget-claims: $_" }) }
  if ($bad.Count -gt 0) { throw "Refused, nothing was changed: '$Root': $($bad -join '; ')" }

  # 2. Changes.
  if (-not $hasRoot) { New-AdminFolder $Root $script:GateFolderSddl }
  if (-not $hasClaims) { New-AdminFolder $ClaimDir $script:ClaimFolderSddl }
  $new = "$file.new-$([guid]::NewGuid().ToString('N'))"
  try {
    $fs = [System.IO.File]::Open($new, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($Bytes, 0, $Bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
    $info = [System.IO.FileInfo]::new($new)
    $sec = [System.IO.FileSystemAclExtensions]::GetAccessControl($info, [System.Security.AccessControl.AccessControlSections]::Owner)
    $sec.SetOwner([System.Security.Principal.SecurityIdentifier]::new($OwnerSid))
    [System.IO.FileSystemAclExtensions]::SetAccessControl($info, $sec)
    [System.IO.File]::Move($new, $file, $true)
  } finally { if ([System.IO.File]::Exists($new)) { [System.IO.File]::Delete($new) } }

  # 3. The launcher's own checks on the result.
  Assert-ConfigBGateRoot $Root
  Assert-ConfigBClaimDir $ClaimDir
}
function Get-Hash([byte[]]$Bytes) { return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant() }

if (-not (Test-ConfigBElevated)) { throw "Run this in an elevated PowerShell 7 (see README.md). Nothing was changed." }
# The script's own folder must be one that only administrators can write.
$selfBad = @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $PSCommandPath) -Mask $script:GateWriteMask -TrustedSids $script:GateParentTrustedSids) +
  @(Get-ConfigBAncestorProblems $PSCommandPath)
if ($selfBad.Count -gt 0) { throw "This copy of the script can be changed by a normal account: $($selfBad -join '; '). Run a copy in C:\Program Files (see README.md). Nothing was changed." }
if (-not [System.IO.Path]::IsPathFullyQualified($GateFile)) { throw "Give the full path of the gate file. Nothing was changed." }
# Read once: the bytes that are checked are the bytes that are written.
$bytes = [System.IO.File]::ReadAllBytes($GateFile)
if ((Get-Hash $bytes) -cne $Sha256.ToLowerInvariant()) { throw "The gate file's sha256 is not the given one. Nothing was changed." }
Install-ConfigBGate -Bytes $bytes -Root $script:ConfigBGateRoot -ClaimDir $script:ConfigBClaimDir -OwnerSid 'S-1-5-32-544'
Write-Host "gate installed: $([System.IO.Path]::Combine($script:ConfigBGateRoot, $script:ConfigBGateFileName))"
Write-Host "sha256: $(Get-Hash ([System.IO.File]::ReadAllBytes([System.IO.Path]::Combine($script:ConfigBGateRoot, $script:ConfigBGateFileName))))"
