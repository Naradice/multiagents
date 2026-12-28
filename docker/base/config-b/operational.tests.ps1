<#
.SYNOPSIS
  Tests without Docker for T-120 items 3-5: the gate folder rules, the Study Manager budget, the snapshot lock.
    pwsh -NoProfile -File docker/base/config-b/operational.tests.ps1
  Uses temp folders and a fake Study Manager only. Creates nothing in ProgramData and needs no elevation.
  Not covered here: a real, administrator-owned gate folder (it needs elevation). Its rules are tested on permission
  texts, and on real folders for the refusals.
#>
$ErrorActionPreference = "Stop"
foreach ($f in 'lib', 'snapshot', 'process', 'gate-root', 'budget', 'snapshot-lock', 'fake-sm') { . (Join-Path $PSScriptRoot "$f.ps1") }
$work = Join-Path ([IO.Path]::GetTempPath()) "cfgb-op-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $work | Out-Null
$script:passed = 0; $script:failed = 0
function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; $script:passed++; Write-Host "ok   $Name" } catch { $script:failed++; Write-Host "FAIL $Name :: $($_.Exception.Message)" }
}
function Assert-True($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
function Assert-Throws([scriptblock]$Body, [string]$Pattern) {
  try { $null = & $Body } catch { if ($_.Exception.Message -notmatch $Pattern) { throw "threw '$($_.Exception.Message)', expected /$Pattern/" }; return }
  throw "did not throw (expected /$Pattern/)"
}

# ── Item 4: the gate folder ──
$good = 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
function Get-FolderProblems([string]$Sddl) { return , @(Get-ConfigBAclProblems -Sddl $Sddl -Mask $script:GateWriteMask -TrustedSids $script:GateTrustedSids -RequireProtected) }

Check "G1: the permissions that gate-admin.ps1 sets are accepted, and it sets exactly these" {
  Assert-True ((Get-FolderProblems $good).Count -eq 0) "problems: $((Get-FolderProblems $good) -join '; ')"
  Assert-True ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'gate-admin.ps1')).Contains("'$good'")) "gate-admin.ps1 uses other permissions"
}
Check "G2: each single way to write is refused, whoever it is granted to" {
  foreach ($r in '0x2', '0x4', '0x10', '0x40', '0x100', '0x10000', '0x40000', '0x80000', 'GA', 'GW', 'FA') {
    foreach ($who in $me, 'BU', 'WD', 'AU', 'CO', 'OW') {
      Assert-True ((Get-FolderProblems "$good(A;;$r;;;$who)").Count -eq 1) "$r for $who was accepted"
    }
  }
}
Check "G3: owner = current user, inheritance not cut, no owner, no access list, unknown entry kind: refused" {
  Assert-True ("$(Get-FolderProblems $good.Replace('O:BA', "O:$me"))" -match 'owner is') "owner"
  Assert-True ("$(Get-FolderProblems $good.Replace('D:P', 'D:'))" -match 'inheritance is not cut') "inheritance"
  Assert-True ("$(Get-FolderProblems $good.Replace('O:BA', ''))" -match 'no owner') "no owner"
  Assert-True ("$(Get-FolderProblems 'O:BAG:BA')" -match 'no access list') "no DACL"
  Assert-True ("$(Get-FolderProblems "$good(XA;;0x1;;;BU;(@USER.x==1))")" -match 'unknown kind') "conditional entry"
}
$goodClaims = 'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x1200ab;;;BU)(A;OIIO;0x120089;;;BU)(A;OIIO;0x120089;;;OW)'
Check "G7: the claim folder rule accepts exactly create-once permissions" {
  Assert-True ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'gate-admin.ps1')).Contains("'$goodClaims'")) "gate-admin.ps1 uses other permissions"
  Assert-True (@(Get-ConfigBClaimDirProblems $goodClaims).Count -eq 0) "good: $(@(Get-ConfigBClaimDirProblems $goodClaims) -join '; ')"
  foreach ($bad in $good, $goodClaims.Replace('(A;OIIO;0x120089;;;OW)', ''), "$goodClaims(A;OIIO;0x2;;;BU)", "$goodClaims(A;OIIO;0x40000;;;OW)", "$goodClaims(A;;0x40;;;BU)",
      "$goodClaims(A;;0x10000;;;BU)", "$goodClaims(A;;0x40000;;;WD)", "$goodClaims(A;OICI;FA;;;$me)", $goodClaims.Replace('O:BA', "O:$me"), $goodClaims.Replace('D:P', 'D:')) {
    Assert-True (@(Get-ConfigBClaimDirProblems $bad).Count -gt 0) "accepted: $bad"
  }
}
Check "G8: gate-admin.ps1 loads nothing from its folder, and its copied rules are identical to the launcher's" {
  $parse = { param($f) [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot $f), [ref]$null, [ref]$null) }
  $isFn = { param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }
  $admin = & $parse 'gate-admin.ps1'
  Assert-True (@($admin.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and ("$($a.InvocationOperator)" -ne 'Unknown') }, $true)).Count -eq 0) "it dot-sources or calls something by path"
  $src = @{}; foreach ($f in 'gate-root.ps1', 'snapshot.ps1') { foreach ($x in (& $parse $f).FindAll($isFn, $false)) { $src[$x.Name] = $x.Extent.Text -replace "`r" } }
  $own = @('Get-AdminFolderProblems', 'Get-AdminFileProblems', 'Assert-NothingWrong', 'New-AdminFolder', 'Write-AdminFile', 'Install-StagedCopy', 'Install-ConfigBGate', 'Get-Hash'); $n = 0
  foreach ($x in $admin.FindAll($isFn, $false)) { if ($own -cnotcontains $x.Name) { $n++; Assert-True ($src[$x.Name] -ceq ($x.Extent.Text -replace "`r")) "$($x.Name) differs" } }
  $vars = { param($f) @(Get-Content -LiteralPath (Join-Path $PSScriptRoot $f) | Where-Object { $_ -match '^\$script:(ConfigB|Gate(Trusted|Parent|Write))' }) -join "`n" }
  Assert-True ($n -eq 9 -and (& $vars 'gate-admin.ps1') -ceq (& $vars 'gate-root.ps1')) "$n functions compared; the constants must be equal"
}
# The installer's own steps, for real, on temp folders: its functions are loaded with this account added to the trusted ones.
$adminFns = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'gate-admin.ps1'), [ref]$null, [ref]$null).FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) |
  Where-Object { $_.Name -cin 'Get-AdminFolderProblems', 'Get-AdminFileProblems', 'Assert-NothingWrong', 'New-AdminFolder', 'Write-AdminFile', 'Install-StagedCopy', 'Install-ConfigBGate', 'Get-Hash' } | ForEach-Object { $_.Extent.Text }
$installer = Join-Path $work 'installer.ps1'
[IO.File]::WriteAllText($installer, (@('param($Root, $Claims, $Text, $What)', '$script:StageFileName = "gate-admin.ps1"', '$ErrorActionPreference = "Stop"') + @('snapshot', 'gate-root' | ForEach-Object { ". '$(Join-Path $PSScriptRoot "$_.ps1")'" }) + @(
  "`$script:GateTrustedSids += '$me'; `$script:GateParentTrustedSids += '$me'",
  # The user's Temp folder may name other local accounts (S-1-5-21-...): accepted here as parents only. Groups such as Users are not.
  "`$script:GateParentTrustedSids += @($((@([Security.AccessControl.RawSecurityDescriptor]::new((Get-ConfigBSddl $work)).DiscretionaryAcl | ForEach-Object { $_.SecurityIdentifier.Value } | Where-Object { $_ -like 'S-1-5-21-*' } | Sort-Object -Unique) | ForEach-Object { "'$_'" }) -join ', '))",
  "`$script:GateFolderSddl = '$($good.Replace('O:BA', "O:$me").Replace('(A;OICI;FA;;;BA)', "(A;OICI;FA;;;BA)(A;OICI;FA;;;$me)"))'",
  "`$script:ClaimFolderSddl = '$($goodClaims.Replace('O:BA', "O:$me"))'") + $adminFns +
  @("`$b = [Text.Encoding]::UTF8.GetBytes(`$Text)",
    "if (`$What -ceq 'stage') { Install-StagedCopy -Bytes `$b -Dir `$Root -OwnerSid '$me' } else { Install-ConfigBGate -Bytes `$b -Root `$Root -ClaimDir `$Claims -OwnerSid '$me' }")) -join "`n")
function Invoke-Installer([string]$Root, [string]$Text, [string]$What = 'gate') {
  $r = Invoke-Bounded "pwsh" @("-NoProfile", "-File", $installer, $Root, "$Root\budget-claims", $Text, $What) 60
  return [pscustomobject]@{ Code = $r.ExitCode; Text = "$($r.Out)$($r.Err)" -replace '\e\[[0-9;]*m', '' -replace '\s*\r?\n\s*\|?\s*', ' ' }
}
Check "G9: the install steps create, then replace in one step; claims can be made once and not changed, deleted or re-permitted" {
  $d = Join-Path $work "inst"
  $r = Invoke-Installer $d 'one'; Assert-True ($r.Code -eq 0 -and [IO.File]::ReadAllText("$d\gate.json") -ceq 'one') "first: $($r.Text)"
  $r = Invoke-Installer $d 'two'; Assert-True ($r.Code -eq 0 -and [IO.File]::ReadAllText("$d\gate.json") -ceq 'two') "second: $($r.Text)"
  Assert-True (@(Get-ChildItem -LiteralPath $d -Force).Count -eq 2) "left over: $((Get-ChildItem -LiteralPath $d -Force).Name -join ', ')"
  $c = "$d\budget-claims"; $f = Get-ConfigBClaimPath $c 7
  try {
    New-ConfigBBudgetClaim $c 7 @{ a = 1 }
    Assert-Throws { New-ConfigBBudgetClaim $c 7 @{ a = 2 } } 'already used'
    Assert-Throws { [IO.File]::Delete($f) } 'denied'
    Assert-Throws { [IO.File]::WriteAllText($f, 'x') } 'denied'
    Assert-Throws { [IO.File]::Move($f, "$f.x") } 'denied'
    & icacls $f /grant "*${me}:F" *> $null; Assert-True ($LASTEXITCODE -ne 0) "the creator could change the entry's permissions"
    Assert-True ([IO.File]::ReadAllText($f) -match '"a": 1') "content"
  } finally { & icacls $c /grant "*${me}:(OI)(CI)F" *> $null }   # this account owns the test folder; needed to delete it
}
Check "G10: an unsafe existing folder, file, claim folder, link or parent is refused with nothing changed" {
  $state = { param($d) (@(Get-ChildItem -LiteralPath $d -Recurse -Force | ForEach-Object { "$($_.FullName)|$(Get-ConfigBSddl $_.FullName)|$(if (-not $_.PSIsContainer) { [IO.File]::ReadAllText($_.FullName) })" }) + (Get-ConfigBSddl $d)) -join "`n" }
  $cases = [ordered]@{
    'folder:' = { param($d) New-Item -ItemType Directory -Path $d | Out-Null }
    "g' is not a folder" = { param($d) [IO.File]::WriteAllText($d, 'a file') }
    "budget-claims' is not a folder" = { param($d) $null = Invoke-Installer $d 'old'; & icacls "$d\budget-claims" /grant "*${me}:F" *> $null; [IO.Directory]::Delete("$d\budget-claims"); [IO.File]::WriteAllText("$d\budget-claims", 'a file') }
    'file:' = { param($d) $null = Invoke-Installer $d 'old'; & icacls "$d\gate.json" /grant '*S-1-5-32-545:M' *> $null }
    'is not a file' = { param($d) $null = Invoke-Installer $d 'old'; [IO.File]::Delete("$d\gate.json"); New-Item -ItemType Directory -Path "$d\gate.json" | Out-Null }
    'budget-claims:' = { param($d) $null = Invoke-Installer $d 'old'; & icacls "$d\budget-claims" /grant '*S-1-5-32-545:(DC)' *> $null }
    'parent folder' = { param($d) New-Item -ItemType Directory -Path (Split-Path -Parent $d) -Force | Out-Null; & icacls (Split-Path -Parent $d) /grant '*S-1-5-32-545:(DC)' *> $null }
  }
  $i = 0
  foreach ($k in $cases.Keys) {
    $p = Join-Path $work "bad-$((++$i))"; New-Item -ItemType Directory -Path $p | Out-Null; $d = "$p\g"
    & $cases[$k] $d; $before = & $state $p
    $r = Invoke-Installer $d 'new'
    Assert-True ($r.Code -ne 0 -and $r.Text -match 'nothing was changed' -and $r.Text -match [regex]::Escape($k)) "$k exit $($r.Code): $($r.Text)"
    Assert-True ((& $state $p) -ceq $before) "$k something changed"
  }
  Assert-True ($i -eq 7) "$i cases"
  $t = Join-Path $work 'link-target'; New-Item -ItemType Directory -Path $t | Out-Null
  & cmd /c mklink /J "$work\link-root" "$t" | Out-Null
  $r = Invoke-Installer "$work\link-root" 'new'
  Assert-True ($r.Code -ne 0 -and $r.Text -match 'reparse point' -and @(Get-ChildItem -LiteralPath $t -Force).Count -eq 0) "link: $($r.Text)"
}
Check "G11: the protected copy is created, then replaced; every unsafe or unexpected thing already there is refused with nothing changed" {
  $d = Join-Path $work "stage"
  $r = Invoke-Installer $d 'one' 'stage'; Assert-True ($r.Code -eq 0 -and [IO.File]::ReadAllText("$d\gate-admin.ps1") -ceq 'one') "first: $($r.Text)"
  $r = Invoke-Installer $d 'two' 'stage'; Assert-True ($r.Code -eq 0 -and [IO.File]::ReadAllText("$d\gate-admin.ps1") -ceq 'two') "second: $($r.Text)"
  $state = { param($d) (@(Get-ChildItem -LiteralPath $d -Recurse -Force | ForEach-Object { "$($_.FullName)|$(Get-ConfigBSddl $_.FullName)|$(if (-not $_.PSIsContainer) { [IO.File]::ReadAllText($_.FullName) })" }) + (Get-ConfigBSddl $d)) -join "`n" }
  $cases = [ordered]@{
    'folder: permissions are inherited' = { param($d) New-Item -ItemType Directory -Path $d | Out-Null }
    'folder: S-1-5-32-545 may write' = { param($d) $null = Invoke-Installer $d 'old' 'stage'; & icacls $d /grant '*S-1-5-32-545:(WD)' *> $null }
    'file: S-1-5-32-545 may write' = { param($d) $null = Invoke-Installer $d 'old' 'stage'; & icacls "$d\gate-admin.ps1" /grant '*S-1-5-32-545:M' *> $null }
    'is not a folder' = { param($d) [IO.File]::WriteAllText($d, 'a file') }
    'is not a file' = { param($d) $null = Invoke-Installer $d 'old' 'stage'; [IO.File]::Delete("$d\gate-admin.ps1"); New-Item -ItemType Directory -Path "$d\gate-admin.ps1" | Out-Null }
    'unexpected: ' = { param($d) $null = Invoke-Installer $d 'old' 'stage'; [IO.File]::WriteAllText("$d\profile.ps1", 'x') }
    'parent folder' = { param($d) & icacls (Split-Path -Parent $d) /grant '*S-1-5-32-545:(DC)' *> $null }
    'reparse point' = { param($d) New-Item -ItemType Directory -Path "$d-real" | Out-Null; & cmd /c mklink /J "$d" "$d-real" | Out-Null }
    'reparse point (symlink, junction or mount point) in path' = { param($d) $null = Invoke-Installer $d 'old' 'stage'; [IO.File]::Delete("$d\gate-admin.ps1"); New-Item -ItemType Directory -Path "$d-real" | Out-Null; & cmd /c mklink /J "$d\gate-admin.ps1" "$d-real" | Out-Null }
  }
  $i = 0
  foreach ($k in $cases.Keys) {
    $p = Join-Path $work "stage-bad-$((++$i))"; New-Item -ItemType Directory -Path $p | Out-Null
    & $cases[$k] "$p\s"; $before = & $state $p
    $r = Invoke-Installer "$p\s" 'new' 'stage'
    Assert-True ($r.Code -ne 0 -and $r.Text -match [regex]::Escape($k)) "$k exit $($r.Code): $($r.Text)"
    Assert-True ((& $state $p) -ceq $before) "$k something changed"
  }
  Assert-True ($i -eq 9) "$i cases"
}
Check "G12: the block in README.md stops on a wrong hash, and with the right hash runs the bytes it checked, from memory" {
  $readme = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'README.md')) -replace "`r"
  $m = [regex]::Match($readme, '(?s)<!-- bootstrap -->\n(.*?)<!-- /bootstrap -->')
  $block = ($m.Groups[1].Value -replace '(?m)^ +', '').Trim()
  Assert-True ($m.Success -and $block.Contains('<checkout>') -and $block.Contains('<installer sha256>')) "no block"
  $sha = Get-FileSha256 (Join-Path $PSScriptRoot 'gate-admin.ps1')
  $was = Test-Path -LiteralPath 'C:\Program Files\multiagents-gate-admin'
  $try = { param($hash) $f = Join-Path $work "boot-$([guid]::NewGuid().ToString('N')).txt"
    [IO.File]::WriteAllText($f, $block.Replace('<checkout>\docker\base\config-b', $PSScriptRoot).Replace('<installer sha256>', $hash))
    # Typed into a window: the block is run as text, not as a script file.
    $r = Invoke-Bounded "pwsh" @("-NoProfile", "-Command", ". ([scriptblock]::Create([IO.File]::ReadAllText('$f')))") 60; "$($r.ExitCode) $($r.Out)$($r.Err)" }
  $bad = & $try ('0' * 64); $ok = & $try $sha
  Assert-True ($bad -match 'not the expected' -and $bad -notmatch 'elevated') "wrong hash: $bad"
  Assert-True ($ok -match 'Run this in an elevated PowerShell 7') "right hash: it should reach the installer's own refusal: $ok"
  Assert-True ((Test-Path -LiteralPath 'C:\Program Files\multiagents-gate-admin') -eq $was) "something was created"
}
Check "G4: the parent rule accepts today's C:\ProgramData and refuses delete-child for Users" {
  $p = { param($s) , @(Get-ConfigBAclProblems -Sddl $s -Mask $script:GateParentMask -TrustedSids $script:GateParentTrustedSids -IgnoreInheritOnly) }
  $real = Get-ConfigBSddl 'C:\ProgramData'
  $all = @(Get-ConfigBAncestorProblems $script:ConfigBGateRoot)
  $all += @(Get-ConfigBAncestorProblems 'C:\Program Files\multiagents-gate-admin')
  Assert-True ($all.Count -eq 0) "ProgramData, Program Files and C:\: $($all -join '; ')"
  Assert-True ((& $p "$real(A;;0x40;;;BU)").Count -eq 1) "delete-child was accepted"
}
Check "G5: real temp folders made by the current user are refused (plain, and with the entries right but the owner wrong)" {
  $d = Join-Path $work "gate"; New-Item -ItemType Directory -Path $d | Out-Null
  Assert-Throws { Assert-ConfigBGateRoot (Join-Path $work 'none') } 'does not exist'
  Assert-Throws { Assert-ConfigBGateRoot $d } 'no gate\.json'
  Set-Content -LiteralPath "$d\gate.json" -Value '{}'
  Assert-Throws { Assert-ConfigBGateRoot $d } 'folder: permissions are inherited'
  $sec = [Security.AccessControl.DirectorySecurity]::new(); $sec.SetSecurityDescriptorSddlForm("D:P(A;OICI;0x1200a9;;;BU)(A;OICI;FA;;;SY)", 'Access')
  [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($d), $sec)
  try { Assert-Throws { Assert-ConfigBGateRoot $d } "folder: owner is $me" }
  finally { & icacls $d /reset /T /Q | Out-Null }
  $j = Join-Path $work "gate-link"; & cmd /c mklink /J "$j" "$d" | Out-Null
  Assert-Throws { Assert-ConfigBGateRoot $j } 'reparse point'
}
Check "G6: gate-admin.ps1 refuses without elevation and creates nothing" {
  if (Test-ConfigBElevated) { throw "run these tests without elevation" }
  $was = Test-Path -LiteralPath $script:ConfigBGateRoot
  $r = Invoke-Bounded "pwsh" @("-NoProfile", "-File", (Join-Path $PSScriptRoot 'gate-admin.ps1'), "-GateFile", "$work\none.json", "-Sha256", ("0" * 64)) 60
  Assert-True ($r.ExitCode -ne 0 -and "$($r.Out)$($r.Err)" -match 'elevated' -and (Test-Path -LiteralPath $script:ConfigBGateRoot) -eq $was) "exit $($r.ExitCode)"
}

# ── Item 3: the budget ──
$answers = @{
  7 = @{ Status = 200; Body = (New-FakeBudgetBody) }
  8 = @{ Status = 200; Body = 'not json' }
  9 = @{ Status = 500; Body = (New-FakeBudgetBody @{ id = 9 }) }
  10 = @{ Status = 200; Body = (New-FakeBudgetBody @{ id = 10 }); DelaySeconds = 6 }
  13 = @{ Status = 200; Body = (New-FakeBudgetBody @{ id = 13 }).Replace('"id":13', '"id":99,"id":13') }
  14 = @{ Status = 200; Body = '{"data":[' + ((New-FakeBudgetBody @{ id = 14 } | ConvertFrom-Json).data | ConvertTo-Json -Depth 6 -Compress) + '],"meta":{}}' }
  12 = @{ Status = 302; Body = (New-FakeBudgetBody @{ id = 12 }) }
}
$n = 100; $variants = [ordered]@{}
foreach ($v in @(@{ id = 1 }, @{ node_id = 12 }, @{ delegation_id = 4 }, @{ output_cap_bytes = 1 }, @{ node_id = "11" }, @{ delegation_id = '(absent)' }, @{ budget_seconds = 0 },
    @{ budget_seconds = -5 }, @{ budget_seconds = "300" }, @{ budget_seconds = 300.5 }, @{ budget_seconds = $true }, @{ budget_seconds = 10000001 }, @{ budget_seconds = '(absent)' })) {
  $n++; $c = @{ id = $n }; foreach ($k in $v.Keys) { $c[$k] = $v[$k] }
  $answers[$n] = @{ Status = 200; Body = (New-FakeBudgetBody $c) }; $variants[[object]$n] = ($v | ConvertTo-Json -Compress)
}
$sm = Start-FakeSm $answers
$read = { param($id, $e = 11, $d = 3) Read-ConfigBRunBudget -BaseUrl $sm.Url -BudgetId $id -ExperimentId $e -DelegationId $d -TimeoutSeconds 3 }
try {
  Check "B1: a matching record gives its seconds" { $b = & $read 7; Assert-True ($b.Seconds -eq 300 -and $b.Seconds -is [int]) "got $($b.Seconds)" }
  Check "B2: another experiment or delegation is refused" {
    Assert-Throws { & $read 7 12 } "node_id is '11', expected 12"; Assert-Throws { & $read 7 11 4 } "delegation_id is '3', expected 4"
  }
  Check "B3: not found, not JSON, HTTP 500, a redirect, no answer in time, nobody listening: refused" {
    Assert-Throws { & $read 99 } 'HTTP 404'; Assert-Throws { & $read 8 } 'not JSON'; Assert-Throws { & $read 9 } 'HTTP 500'; Assert-Throws { & $read 12 } 'HTTP 302'
    Assert-Throws { & $read 10 } 'could not be read'
    Assert-Throws { Read-ConfigBRunBudget -BaseUrl 'http://127.0.0.1:1' -BudgetId 7 -ExperimentId 11 -DelegationId 3 } 'could not be read'
  }
  Check "B8: a field given twice, and a list instead of one record, are refused" {
    Assert-True ($answers[13].Body.Contains('"id":99,"id":13') -and $answers[14].Body.Contains('"data":[{')) "the test bodies are not as intended"
    Assert-Throws { & $read 13 } 'each field once'; Assert-Throws { & $read 14 } 'each field once'
  }
  Check "B4: every record with one wrong, missing or mistyped number is refused ($($variants.Count) records)" {
    foreach ($id in $variants.Keys) { try { Assert-Throws { & $read $id } 'refused' } catch { throw "$($variants[[object]$id]): $($_.Exception.Message)" } }
  }
} finally { Stop-FakeSm $sm }
Check "B5: an address other than loopback is refused" {
  foreach ($u in 'http://example.com:8100', 'http://127.0.0.1:8100@example.com:80', 'https://127.0.0.1:8100', "http://127.0.0.1:8100`n") {
    Assert-Throws { Read-ConfigBRunBudget -BaseUrl $u -BudgetId 7 -ExperimentId 11 -DelegationId 3 } 'must be http'
  }
}
Check "B7: the claim folder is the same for every account: a fixed path, usable by the Users group" {
  Assert-True ((Get-ConfigBBudgetLedgerDir) -ceq 'C:\ProgramData\multiagents-config-b\budget-claims') "$(Get-ConfigBBudgetLedgerDir)"
  Assert-True ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'budget.ps1')) -notmatch '\$env:|GetFolderPath') "it depends on the account"
  Assert-Throws { Assert-ConfigBClaimDir (Join-Path $work 'no-claims') } 'does not exist'
  Assert-Throws { Assert-ConfigBClaimDir $work } 'refused.*inheritance is not cut'
}
Check "B6: a budget number can be claimed once; of 8 at the same time exactly one succeeds; an unusable folder is refused" {
  $l = Join-Path $work "claims"
  New-ConfigBBudgetClaim $l 7 @{ a = 1 }
  Assert-Throws { New-ConfigBBudgetClaim $l 7 @{ a = 2 } } 'already used'
  New-ConfigBBudgetClaim $l 8 @{ a = 1 }
  $ok = @(1..8 | ForEach-Object -ThrottleLimit 8 -Parallel {
    . (Join-Path $using:PSScriptRoot 'lib.ps1'); . (Join-Path $using:PSScriptRoot 'budget.ps1')
    try { New-ConfigBBudgetClaim $using:l 9 @{ a = $_ }; 1 } catch { } }).Count
  Assert-True ($ok -eq 1) "$ok of 8 claimed it"
  Set-Content -LiteralPath "$work\afile" -Value x
  Assert-Throws { New-ConfigBBudgetClaim "$work\afile" 7 @{} } 'could not be claimed'
}

# ── launch.ps1's own refusals (it runs as a process; nothing is created) ──
function Invoke-Refused([string[]]$More, [string]$Pattern) {
  $run = Join-Path $work "run-$([guid]::NewGuid().ToString('N'))"
  $r = Invoke-Bounded "pwsh" (@("-NoProfile", "-File", (Join-Path $PSScriptRoot 'launch.ps1'), "-Name", "sandbox-cfgb-test-op", "-RepoDir", $work,
    "-ApprovedCommit", ("a" * 40), "-AllowedFolder", "work", "-RunDir", $run, "-Workload", "echo x") + $More) 90
  $text = "$($r.Out)$($r.Err)" -replace '\e\[[0-9;]*m', '' -replace '\s*\r?\n\s*\|?\s*', ' '
  Assert-True ($r.ExitCode -ne 0 -and -not (Test-Path -LiteralPath $run) -and $text -match $Pattern) "exit $($r.ExitCode), run folder=$(Test-Path -LiteralPath $run), expected /$Pattern/: $text"
}
$ids = @("-BudgetSource", "study-manager", "-BudgetId", "7", "-ExperimentId", "11", "-DelegationId", "3")
Check "L1: an operational launch refuses every test-only input" {
  Invoke-Refused @("-BudgetSource", "stopgap-test", "-BudgetSeconds", "60") 'Only for tests.*BudgetSeconds, BudgetSource stopgap-test'
  Invoke-Refused ($ids + @("-GatePath", "$work\gate.json")) 'Only for tests.*GatePath'
  Invoke-Refused ($ids + @("-StudyManagerUrl", "http://127.0.0.1:1")) 'Only for tests.*StudyManagerUrl'
  Invoke-Refused ($ids + @("-BudgetLedgerDir", $work)) 'Only for tests.*BudgetLedgerDir'
}
Check "L2: a Study Manager budget needs all three numbers, takes no seconds, and a test must name its own server and claim folder" {
  Invoke-Refused @("-BudgetSource", "study-manager", "-BudgetId", "7", "-ExperimentId", "11") 'needs -BudgetId, -ExperimentId and -DelegationId'
  Invoke-Refused ($ids + @("-TestOnlyGate", "-GatePath", "$work\g.json", "-BudgetSeconds", "5")) 'BudgetSeconds is not accepted'
  Invoke-Refused ($ids + @("-TestOnlyGate", "-GatePath", "$work\g.json")) 'needs -StudyManagerUrl and -BudgetLedgerDir'
  Invoke-Refused ($ids + @("-TestOnlyGate", "-GatePath", "$work\g.json", "-BudgetLedgerDir", $work, "-StudyManagerUrl", "http://127.0.0.1:8100")) 'must not use the real Study Manager'
}
$img = @("-ImageId", "sha256:$('0' * 64)")
Check "L4: an operational launch needs an image ID: none, an empty one, a tag and a malformed ID are refused" {
  Invoke-Refused $ids 'operational run needs -ImageId'
  foreach ($v in '', 'sandbox-base:local', "sha256:$('A' * 64)", ('0' * 64)) { Invoke-Refused ($ids + @("-ImageId", $v)) "ImageId must be 'sha256:'" }
}
if (Test-Path -LiteralPath $script:ConfigBGateRoot) { Write-Host "SKIP L3: the real gate folder exists on this PC; not launched against it" }
else { Check "L3: an operational launch without the gate folder is refused" { Invoke-Refused ($ids + $img) 'Gate folder refused.*does not exist' } }

# ── Item 5: the snapshot lock ──
function New-Snap([string]$Tag) {
  $s = Join-Path $work "snap-$Tag"; New-Item -ItemType Directory -Path "$s\pkg\deep" | Out-Null
  Set-Content -LiteralPath "$s\main.py" -Value 'print(1)' -NoNewline; Set-Content -LiteralPath "$s\pkg\mod.py" -Value 'V = 42' -NoNewline
  Set-Content -LiteralPath "$s\pkg\deep\d.py" -Value '' -NoNewline
  return $s
}
function Get-Listing([string]$S) { return (@(Get-ChildItem -LiteralPath $S -Recurse -Force | Sort-Object FullName | ForEach-Object { "$($_.FullName)|$(if (-not $_.PSIsContainer) { Get-FileSha256 $_.FullName })" }) -join "`n") }
# Script-scope variables: the attempts run after this function has returned.
function Get-Attempts([string]$S) {
  $script:target = $S
  $script:srcFile = Join-Path $work "outside.py"; Set-Content -LiteralPath $script:srcFile -Value 'X = 1'
  $script:srcDir = Join-Path $work "outside-dir"; New-Item -ItemType Directory -Path $script:srcDir -Force | Out-Null
  return [ordered]@{
    "rewrite" = { [IO.File]::WriteAllText("$script:target\pkg\mod.py", 'V = 0') }
    "append" = { [IO.File]::AppendAllText("$script:target\main.py", '#') }
    "truncate, sharing everything" = { [IO.File]::Open("$script:target\main.py", 'Truncate', 'Write', 'ReadWrite, Delete').Dispose() }
    "delete" = { [IO.File]::Delete("$script:target\pkg\mod.py") }
    "rename" = { [IO.File]::Move("$script:target\main.py", "$script:target\main2.py") }
    "rename out" = { [IO.File]::Move("$script:target\main.py", "$work\taken.py") }
    "replace by move" = { [IO.File]::Move($script:srcFile, "$script:target\main.py", $true) }
    "rename folder" = { [IO.Directory]::Move("$script:target\pkg\deep", "$script:target\pkg\deep2") }
    "rename snapshot" = { [IO.Directory]::Move($script:target, "$($script:target)-moved") }
    "delete snapshot" = { [IO.Directory]::Delete($script:target, $true) }
    "add file" = { [IO.File]::WriteAllText("$script:target\sympy.py", 'x') }
    "add file in subfolder" = { [IO.File]::WriteAllText("$script:target\pkg\deep\numpy.py", 'x') }
    "copy in" = { [IO.File]::Copy($script:srcFile, "$script:target\new.py") }
    "move in" = { [IO.File]::Move($script:srcFile, "$script:target\new.py") }
    "add folder" = { [IO.Directory]::CreateDirectory("$script:target\scipy") }
    "move folder in" = { [IO.Directory]::Move($script:srcDir, "$script:target\d") }
    "junction in" = { New-Item -ItemType Junction -Path "$script:target\j" -Target $script:srcDir -ErrorAction Stop }
    "hard link in" = { New-Item -ItemType HardLink -Path "$script:target\h.py" -Target $script:srcFile -ErrorAction Stop }
    "alternate stream" = { [IO.File]::WriteAllText("$script:target\main.py:evil", 'x') }
  }
}
Check "S1: while locked, every rewrite, delete, rename and add fails and the content is unchanged; reading works" {
  $s = New-Snap "locked"; $before = Get-Listing $s; $parentAcl = Get-ConfigBSddl $work
  $lock = Lock-ConfigBSnapshot $s
  try {
    $files = @(Get-ChildItem -LiteralPath $s -Recurse -File -Force | ForEach-Object { "\\?\$($_.FullName)" } | Sort-Object)
    Assert-True ($files.Count -eq 3 -and (@($lock.Handles | ForEach-Object Name | Sort-Object) -join '|') -ceq ($files -join '|')) "held: $($lock.Handles.Name -join ', ')"
    foreach ($e in @(Get-Item -LiteralPath $s) + @(Get-ChildItem -LiteralPath $s -Recurse -Force)) {
      $sd = [Security.AccessControl.RawSecurityDescriptor]::new((Get-ConfigBSddl $e.FullName))
      $deny = @($sd.DiscretionaryAcl | Where-Object { "$($_.AceQualifier)" -eq 'AccessDenied' -and $_.SecurityIdentifier.Value -ceq 'S-1-1-0' -and ($_.AccessMask -band 0x10046) -eq 0x10046 })
      Assert-True ($deny.Count -eq 1) "no deny entry on $($e.FullName)"
    }
    $a = Get-Attempts $s
    $through = @(foreach ($k in $a.Keys) { try { $null = & $a[$k]; $k } catch { if ($_.Exception.Message -notmatch 'denied|being used by another process|拒否') { "$k (other error: $($_.Exception.Message))" } } })
    Assert-True ($through.Count -eq 0) "succeeded: $($through -join ', ')"
    Assert-True ($a.Count -eq 19 -and (Get-Listing $s) -ceq $before) "content or listing changed"
  } finally { Unlock-ConfigBSnapshot $lock }
  Assert-True ((Get-ConfigBSddl $work) -ceq $parentAcl) "the parent folder's permissions were not restored"
}
Check "S2 (control): without the lock each of these attempts succeeds, so S1 is not passing for another reason" {
  $names = @((Get-Attempts (New-Snap "names")).Keys); $i = 0
  $blocked = @(foreach ($k in $names) { $s = New-Snap "free-$((++$i))"; try { $null = & (Get-Attempts $s)[$k] } catch { "$k ($($_.Exception.Message))" } })
  Assert-True ($blocked.Count -eq 0) "blocked without a lock: $($blocked -join ', ')"
}
Check "S3: after unlock the folder is as before (no deny entry left) and can be changed" {
  $s = New-Snap "unlock"; $acl = Get-ConfigBSddl $s
  Unlock-ConfigBSnapshot (Lock-ConfigBSnapshot $s)
  Assert-True ((Get-ConfigBSddl $s) -ceq $acl) "permissions differ"
  [IO.File]::WriteAllText("$s\pkg\deep\x.py", 'x'); Remove-Item -LiteralPath $s -Recurse -Force
}
Check "S4: a file that someone already has open for writing makes the lock fail, with nothing held" {
  $s = New-Snap "writer"; $w = [IO.File]::Open("$s\pkg\mod.py", 'Open', 'Write', 'ReadWrite')
  try { Assert-Throws { Lock-ConfigBSnapshot $s } 'snapshot lock failed' } finally { $w.Dispose() }
  [IO.File]::WriteAllText("$s\main.py", 'free again'); [IO.File]::WriteAllText("$s\added.py", 'x')
}
Check "S5: with no handle left (-KeepDeny, or the launcher is gone) all 19 attempts still fail; the README commands undo it" {
  $s = New-Snap "keep"; $before = Get-Listing $s
  Unlock-ConfigBSnapshot (Lock-ConfigBSnapshot $s) -KeepDeny
  try {
    $a = Get-Attempts $s
    $through = @(foreach ($k in $a.Keys) { try { $null = & $a[$k]; $k } catch { } })
    Assert-True ($through.Count -eq 0 -and $a.Count -eq 19 -and (Get-Listing $s) -ceq $before) "succeeded: $($through -join ', ')"
  } finally { & icacls $work /remove:d '*S-1-1-0' *> $null; & icacls $s /remove:d '*S-1-1-0' *> $null }
  Remove-Item -LiteralPath $s -Recurse -Force
  Assert-True (-not (Test-Path -LiteralPath $s)) "still there"
}

# Not Remove-Item: it refuses the claim folders, whose own permissions give this account no delete right.
try { [IO.Directory]::Delete($work, $true) } catch { Write-Host $_.Exception.Message }
if (Test-Path -LiteralPath $work) { Write-Host "left behind: $work" }
Write-Host "operational tests: $script:passed passed, $script:failed failed"
if ($script:failed -gt 0) { exit 1 } else { exit 0 }
