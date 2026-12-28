# Config B: where an operational gate may live, and the proof that the launcher's account cannot write it (T-120 item 4).
# Dot-source after lib.ps1 and snapshot.ps1. Read only: nothing here creates a folder or changes an ACL.
# A person creates the folder once, elevated, with gate-admin.ps1.

# The one approved place. Fixed here on purpose: no parameter and no environment variable can name another one.
$script:ConfigBGateRoot = 'C:\ProgramData\multiagents-config-b'
$script:ConfigBGateFileName = 'gate.json'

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

# Throws unless Root is a real folder holding the gate file and only administrators can change the folder, the file, or
# (by renaming) the folder's place in its parent. The launcher calls it with the fixed root only; tests use temp folders.
function Assert-ConfigBGateRoot([string]$Root) {
  $file = Join-Path $Root $script:ConfigBGateFileName
  if (-not (Test-Path -LiteralPath $Root -PathType Container)) { throw "Gate folder refused: '$Root' does not exist. A person creates it with gate-admin.ps1 (elevated)." }
  Assert-NoReparseChain $file
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "Gate folder refused: no $($script:ConfigBGateFileName) in '$Root'." }
  $problems = @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $Root) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids -RequireProtected | ForEach-Object { "folder: $_" })
  $problems += @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl $file) -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids | ForEach-Object { "file: $_" })
  $problems += @(Get-ConfigBAclProblems -Sddl (Get-ConfigBSddl (Split-Path -Parent $Root)) -Mask $script:GateParentMask -TrustedSids $script:GateParentTrustedSids -IgnoreInheritOnly |
    ForEach-Object { "parent folder: $_" })
  if ($problems.Count -gt 0) { throw "Gate folder refused: '$Root': $($problems -join '; ')" }
}

# An elevated process could write the gate it is about to trust.
function Test-ConfigBElevated {
  return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
