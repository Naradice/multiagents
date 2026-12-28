# Config B: where an operational gate may live, and the proof that the launcher's account cannot write it (T-120 item 4).
# Dot-source after lib.ps1 and snapshot.ps1. Read only: nothing here creates a folder or changes an ACL.
# A person creates the folder once, elevated, with gate-admin.ps1.

# The one approved place. Fixed here on purpose: no parameter and no environment variable can name another one.
$script:ConfigBGateRoot = 'C:\ProgramData\multiagents-config-b'
$script:ConfigBGateFileName = 'gate.json'
# The used budget numbers, one place for every account on this PC: users can create an entry, but not change or delete one.
$script:ConfigBClaimDir = 'C:\ProgramData\multiagents-config-b\budget-claims'

# Only these may own or write the gate: SYSTEM and Administrators. (TrustedInstaller may also own the parent folder.)
$script:GateTrustedSids = @('S-1-5-18', 'S-1-5-32-544')
$script:GateParentTrustedSids = $script:GateTrustedSids + @('S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
# Every right that changes content, attributes, permissions or owner, or deletes; also the generic and MAXIMUM_ALLOWED bits.
$script:GateWriteMask = 0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x02000000 -bor 0x10000000 -bor 0x40000000
# On the parent, only rights that could rename, delete or take over what is already in it. Users may add files to ProgramData.
$script:GateParentMask = 0x40 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x02000000 -bor 0x10000000

# Every reason why a security descriptor (SDDL) lets someone other than the trusted accounts write. Pure. An empty list = good.
# Allow entries are judged one by one, whoever they name, so the answer does not depend on group membership.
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

# The folders above Path, up to the drive root: nobody else may rename, delete or take over what is in them.
function Get-ConfigBAncestorProblems([string]$Path) {
  $p = [System.IO.Path]::GetDirectoryName($Path)
  while ($p) {
    foreach ($x in @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $p) -Mask $script:GateParentMask -TrustedSids $script:GateParentTrustedSids -IgnoreInheritOnly)) { "parent folder ${p}: $x" }
    $p = [System.IO.Path]::GetDirectoryName($p)
  }
}

# Throws unless Root is a real folder holding the gate file and only administrators can change the folder, the file, or
# (by renaming) the folder's place in its parent. The launcher calls it with the fixed root only; tests use temp folders.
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

# Every reason why the claim folder's permissions (SDDL) are not "create once, never change". Pure.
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

# An elevated process could write the gate it is about to trust.
function Test-ConfigBElevated {
  return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
