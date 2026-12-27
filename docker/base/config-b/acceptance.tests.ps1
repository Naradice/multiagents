<#
.SYNOPSIS
  Config B acceptance tests (design §3.3): 6b (watchdog stops at the deadline), 7b (output watcher stops at
  the cap), the self-check on real containers, mutation checks (a control removed -> its test fails), and the
  first-use gate (§3.4). Needs Docker and the image sandbox-base:local. Creates only sandbox-cfgb-test-* containers.
    pwsh -NoProfile -File docker/base/config-b/acceptance.tests.ps1 [-GatePath <file>]
  -GatePath is written only if 6b and 7b pass on the current scripts (and their mutants fail). Nothing else
  is changed: no production runner, no job switched, no SM/DB write.
#>
param(
  [string]$GatePath,
  [string]$WorkDir = (Join-Path ([System.IO.Path]::GetTempPath()) ("cfgb-accept-" + [guid]::NewGuid().ToString("N")))
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

$script:failures = 0
function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name :: $($_.Exception.Message)" }
}
function Assert-True($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
function Assert-Throws([scriptblock]$Body, [string]$Pattern) {
  try { & $Body } catch {
    if ($_.Exception.Message -notmatch $Pattern) { throw "threw '$($_.Exception.Message)', expected /$Pattern/" }
    return
  }
  throw "did not throw (expected /$Pattern/)"
}
function Get-CheckById($Results, [string]$Id) { return @($Results | Where-Object { $_.Id -eq $Id })[0] }
function Assert-Fails($Results, [string]$Id) {
  $c = Get-CheckById $Results $Id
  Assert-True ($null -ne $c -and -not $c.Pass) "check $Id should FAIL here but did not ($($c.Evidence))"
}
function Assert-Passes($Results, [string]$Id) {
  $c = Get-CheckById $Results $Id
  Assert-True ($null -ne $c -and $c.Pass) "check $Id should pass ($($c.Evidence))"
}

New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$baseDir = Split-Path -Parent $PSScriptRoot   # docker/base

function New-TestName([string]$Tag) { return "sandbox-cfgb-test-$Tag-" + [guid]::NewGuid().ToString("N").Substring(0, 8) }

function Start-ConfigBTestContainer([string]$Name, [string]$Ws, [string]$Out, [string[]]$Command = @("sleep", "600")) {
  New-Item -ItemType Directory -Path $Ws, $Out -Force | Out-Null
  $dockerArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $Ws -OutDir $Out -Command $Command
  $o = & docker @dockerArgs 2>&1
  if ($LASTEXITCODE -ne 0) { throw "docker run failed: $o" }
}

function Remove-TestContainer([string]$Name) {
  Assert-True ($Name -like "sandbox-cfgb-test-*") "refusing to remove '$Name' (not a test container)"
  & docker rm -f $Name *> $null
}

function Start-ConfigBWatcher([string]$Script, [string[]]$Arguments) {
  return Start-Process -FilePath "pwsh" -ArgumentList (@("-NoProfile", "-File", $Script) + $Arguments) -PassThru -WindowStyle Hidden
}

# A copy of docker/base/config-b (and the sandbox-lib it loads) with one control's line replaced.
# The marker must occur exactly once, or the mutation is not what we think it is.
function New-ConfigBMutant([string]$Name, [string]$Script, [string]$Marker, [string]$Replacement) {
  $root = Join-Path $WorkDir "mutant-$Name"
  $base = Join-Path $root "base"
  $dir = Join-Path $base "config-b"
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $baseDir "sandbox-lib.ps1") -Destination (Join-Path $base "sandbox-lib.ps1")
  Copy-Item -Path (Join-Path $PSScriptRoot "*") -Destination $dir -Recurse -Force
  $path = Join-Path $dir $Script
  $text = [System.IO.File]::ReadAllText($path)
  $hits = ([regex]::Matches($text, [regex]::Escape($Marker))).Count
  if ($hits -ne 1) { throw "mutation marker '$Marker' found $hits times in $Script (expected 1)" }
  [System.IO.File]::WriteAllText($path, $text.Replace($Marker, $Replacement))
  return $path
}

# ── Case 6b: the watchdog stops the container at the deadline (budget 6 s, grace 0) ──
function Invoke-Case6b([string]$WatchdogScript, [string]$Tag) {
  $name = New-TestName "6b-$Tag"
  $ws = Join-Path $WorkDir "ws-$Tag"; $out = Join-Path $WorkDir "out-$Tag"
  $st = Join-Path $WorkDir "wd-$Tag.json"
  $budget = 6
  $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out
    $started = [datetimeoffset]::UtcNow
    $p = Start-ConfigBWatcher $WatchdogScript @("-Container", $name, "-StatePath", $st, "-BudgetSeconds", "$budget", "-GraceSeconds", "0", "-StartedAt", $started.ToString("o"))
    $deadline = $started.AddSeconds($budget)
    while ([datetimeoffset]::UtcNow -lt $deadline.AddSeconds(-2)) { Start-Sleep -Milliseconds 200 }
    $midState = Get-ConfigBContainerState $name          # must still run 2 s before the deadline
    $exited = $p.WaitForExit(30000)
    $after = Get-ConfigBContainerState $name             # independent of the watchdog's own record
    $state = Read-ConfigBState $st
    $stopped = if ($state) { ConvertTo-ConfigBTime (Get-Prop $state 'stopped_utc') } else { $deadline }
    return [pscustomobject]@{
      Tag = $Tag; MidState = $midState; Exited = $exited; ExitCode = $(if ($exited) { $p.ExitCode } else { $null })
      Status = (Get-Prop $state 'status'); LatencySec = ($stopped - $deadline).TotalSeconds; ContainerAfter = $after
    }
  } finally {
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}
function Test-Case6bPass($r) {
  return ($r.MidState -eq 'true') -and $r.Exited -and ($r.ExitCode -eq 124) -and ($r.Status -eq 'timeout') `
    -and ($r.ContainerAfter -eq 'missing') -and ($r.LatencySec -le 5)
}

# ── Case 7b: the output watcher stops the container when /out passes the cap (20 MB cap, 2 s poll) ──
function Invoke-Case7b([string]$OutputWatchScript, [string]$Tag) {
  $name = New-TestName "7b-$Tag"
  $ws = Join-Path $WorkDir "ws7-$Tag"; $out = Join-Path $WorkDir "out7-$Tag"
  $st = Join-Path $WorkDir "ow-$Tag.json"
  $cap = 20MB
  $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out
    $p = Start-ConfigBWatcher $OutputWatchScript @("-Container", $name, "-OutDir", $out, "-CapBytes", "$cap", "-StatePath", $st, "-PollSeconds", "2")
    Start-Sleep -Seconds 3
    & docker exec $name sh -c 'dd if=/dev/zero of=/out/small.bin bs=1M count=1 2>/dev/null' *> $null
    Start-Sleep -Seconds 5
    $smallState = Get-ConfigBContainerState $name        # under the cap: must keep running
    $watcherAlive = -not $p.HasExited
    & docker exec $name sh -c 'dd if=/dev/zero of=/out/big.bin bs=1M count=60 2>/dev/null' *> $null   # over the cap
    $exited = $p.WaitForExit(40000)
    $after = Get-ConfigBContainerState $name
    $state = Read-ConfigBState $st
    return [pscustomobject]@{
      Tag = $Tag; SmallState = $smallState; WatcherAlive = $watcherAlive; Exited = $exited
      ExitCode = $(if ($exited) { $p.ExitCode } else { $null }); Status = (Get-Prop $state 'status')
      ContainerAfter = $after; Marker = (Test-Path -LiteralPath (Join-Path $out $script:ConfigBMarkerName))
    }
  } finally {
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}
function Test-Case7bPass($r) {
  return ($r.SmallState -eq 'true') -and $r.WatcherAlive -and $r.Exited -and ($r.ExitCode -eq 3) `
    -and ($r.Status -eq 'output_limit_exceeded') -and ($r.ContainerAfter -eq 'missing') -and $r.Marker
}

# ══════════════ Unit checks (no Docker) ══════════════
$ws0 = "C:\tmp\cfgb-fixture\ws"; $out0 = "C:\tmp\cfgb-fixture\out"

Check "deadline = start + budget + grace; a zero or missing budget is refused" {
  $s = [datetimeoffset]"2026-12-27T00:00:00+00:00"
  Assert-True ((Get-ConfigBDeadline -StartedAt $s -BudgetSeconds 6 -GraceSeconds 2) -eq $s.AddSeconds(8)) "arithmetic"
  Assert-Throws { Get-ConfigBDeadline -StartedAt $s -BudgetSeconds 0 -GraceSeconds 60 } "No budget"
  Assert-Throws { Get-ConfigBDeadline -StartedAt $s -BudgetSeconds -5 -GraceSeconds 60 } "No budget"
  Assert-Throws { Get-ConfigBDeadline -StartedAt $s -BudgetSeconds 6 -GraceSeconds -1 } "Grace"
}

Check "watchdog script refuses to start without a positive budget (no default)" {
  $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "watchdog.ps1") -Container x -StatePath (Join-Path $WorkDir "nb.json") -BudgetSeconds 0 2>&1
  Assert-True ($LASTEXITCODE -ne 0 -and ($out -join ' ') -match 'No budget') "exit $LASTEXITCODE, out: $($out -join ' ')"
  Assert-True (-not (Test-Path (Join-Path $WorkDir "nb.json"))) "state written without a budget"
}

Check "output watcher refuses to start without a positive cap" {
  $out = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "output-watch.ps1") -Container x -OutDir $WorkDir -CapBytes 0 -StatePath (Join-Path $WorkDir "nc.json") 2>&1
  Assert-True ($LASTEXITCODE -ne 0 -and ($out -join ' ') -match 'No output cap') "exit $LASTEXITCODE"
}

# Host checks: a fixture that is right on every row, then one wrong value per row (each must fail its row).
function New-InspectFixture {
  [pscustomobject]@{
    HostConfig = [pscustomobject]@{ NetworkMode = 'none'; Memory = 536870912; NanoCpus = 1000000000; CpuQuota = 0; CpuPeriod = 0
      PidsLimit = 64; CapDrop = @('ALL'); SecurityOpt = @('no-new-privileges:true') }
    Config = [pscustomobject]@{ User = 'agent'; Env = @('PATH=/usr/bin', 'HOME=/home/agent') }
    Mounts = @(
      [pscustomobject]@{ Type = 'bind'; Name = $null; Source = $ws0; Destination = '/workspace'; RW = $false },
      [pscustomobject]@{ Type = 'bind'; Name = $null; Source = $out0; Destination = '/out'; RW = $true })
  }
}
Check "host checks: the right fixture passes every row" {
  $r = Get-ConfigBHostChecks -Inspect (New-InspectFixture) -Workspace $ws0 -OutDir $out0
  foreach ($id in @('1a', '2a', '3a', '3c', '5a', '5b', '5c', '8a', '9a', '10a')) { Assert-Passes $r $id }
}
$hostCases = @(
  @{ Id = '1a'; Mutate = { param($f) $f.HostConfig.NetworkMode = 'bridge' } },
  @{ Id = '2a'; Mutate = { param($f) $f.Mounts += [pscustomobject]@{ Type = 'volume'; Name = 'docker_claude_auth'; Source = 'x'; Destination = '/home/agent/.claude'; RW = $true } } },
  @{ Id = '3a'; Mutate = { param($f) $f.Mounts[0].RW = $true } },
  @{ Id = '3a'; Mutate = { param($f) $f.Mounts[0].Source = 'C:\Users\ksato' } },
  @{ Id = '3c'; Mutate = { param($f) $f.Mounts += [pscustomobject]@{ Type = 'bind'; Name = $null; Source = 'C:\data'; Destination = '/data/x'; RW = $false } } },
  @{ Id = '5a'; Mutate = { param($f) $f.HostConfig.Memory = 4294967296 } },
  @{ Id = '5b'; Mutate = { param($f) $f.HostConfig.NanoCpus = 4000000000 } },
  @{ Id = '5c'; Mutate = { param($f) $f.HostConfig.PidsLimit = 256 } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.CapDrop = @() } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.SecurityOpt = @() } },
  @{ Id = '9a'; Mutate = { param($f) $f.Config.User = 'root' } },
  @{ Id = '10a'; Mutate = { param($f) $f.Config.Env += 'ANTHROPIC_API_KEY=x' } }
)
Check "host checks: each row fails when its value is wrong (the control is what catches it)" {
  foreach ($case in $hostCases) {
    $f = New-InspectFixture
    & $case.Mutate $f
    $r = Get-ConfigBHostChecks -Inspect $f -Workspace $ws0 -OutDir $out0
    Assert-Fails $r $case.Id
  }
}

$probeOk = @{
  hostgw_8100 = '000'; hostgw_3100 = '000'; hostgw_8765 = '000'; example_https = '000'; ip_1111 = '000'; dns_rc = '6'
  cred_absent = 'yes'; auth_dir_entries = '0'; cred_candidates = '0'; ws_write_rc = '1'; ws_list_rc = '0'
  holdout_absent = 'yes'; holdout_candidates = '0'; mem_max = '536870912'; cpu_max = '100000 100000'; pids_max = '64'
  capeff = '0000000000000000'; nonewprivs = '1'; uid = '1000'; env_secret_count = '0'
}
Check "probe: parses KEY=VALUE and the right output passes every row" {
  $p = ConvertFrom-ConfigBProbe @("hostgw_8100=000", "cpu_max=100000 100000", "junk line")
  Assert-True ($p['cpu_max'] -eq '100000 100000' -and $p.Count -eq 2) "parse"
  $r = Get-ConfigBProbeChecks -P $probeOk
  foreach ($id in @('1b', '1c', '1d', '2b', '2c', '3b', '4a', '5d', '8b', '9b', '10b')) { Assert-Passes $r $id }
}
$probeCases = @(
  @{ Id = '1b'; Key = 'hostgw_8100'; Value = '200' }
  @{ Id = '1b'; Key = 'hostgw_8765'; Value = '(missing)' }
  @{ Id = '1c'; Key = 'example_https'; Value = '200' }
  @{ Id = '1c'; Key = 'ip_1111'; Value = '301' }
  @{ Id = '1d'; Key = 'dns_rc'; Value = '0' }
  @{ Id = '2b'; Key = 'cred_absent'; Value = 'no' }
  @{ Id = '2b'; Key = 'auth_dir_entries'; Value = '2' }
  @{ Id = '2c'; Key = 'cred_candidates'; Value = '1' }
  @{ Id = '3b'; Key = 'ws_write_rc'; Value = '0' }
  @{ Id = '4a'; Key = 'holdout_absent'; Value = 'no' }
  @{ Id = '5d'; Key = 'mem_max'; Value = '4294967296' }
  @{ Id = '5d'; Key = 'pids_max'; Value = 'max' }
  @{ Id = '8b'; Key = 'capeff'; Value = '0000000000000001' }
  @{ Id = '8b'; Key = 'nonewprivs'; Value = '0' }
  @{ Id = '9b'; Key = 'uid'; Value = '0' }
  @{ Id = '10b'; Key = 'env_secret_count'; Value = '1' }
)
Check "probe: each row fails when its value is wrong" {
  foreach ($case in $probeCases) {
    $p = @{} + $probeOk; $p[$case.Key] = $case.Value
    $r = Get-ConfigBProbeChecks -P $p
    Assert-Fails $r $case.Id
  }
}

$wdSha = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1")
$wdGood = [pscustomobject]@{ container = 'c1'; started_utc = '2026-12-27T00:00:00.0000000+00:00'; budget_sec = 6; grace_sec = 60
  deadline_utc = '2026-12-27T00:01:06.0000000+00:00'; pid = 1; script_sha256 = $wdSha; status = 'watching' }
Check "6a/6c: the watchdog record is checked (deadline, pid, script hash, budget)" {
  $r = @(Get-ConfigBWatchdogCheck -State $wdGood -Container 'c1' -ScriptSha256 $wdSha -ProcessAlive $true)
  Assert-Passes $r '6a'
  $r2 = @(Get-ConfigBBudgetCheck -BudgetSeconds 6 -State $wdGood); Assert-Passes $r2 '6c'
  $bad = @(
    @{ Mut = { param($s) $s.deadline_utc = '2026-12-27T00:00:10+00:00' }; Alive = $true; Sha = $wdSha; Id = '6a' },
    @{ Mut = { param($s) $s.grace_sec = 0 }; Alive = $true; Sha = $wdSha; Id = '6a' },
    @{ Mut = { param($s) $s.status = 'timeout' }; Alive = $true; Sha = $wdSha; Id = '6a' },
    @{ Mut = { param($s) }; Alive = $false; Sha = $wdSha; Id = '6a' },
    @{ Mut = { param($s) }; Alive = $true; Sha = 'f' * 64; Id = '6a' }
  )
  foreach ($b in $bad) {
    $s = [pscustomobject]@{}; foreach ($pr in $wdGood.PSObject.Properties) { $s | Add-Member NoteProperty $pr.Name $pr.Value }
    & $b.Mut $s
    Assert-Fails @(Get-ConfigBWatchdogCheck -State $s -Container 'c1' -ScriptSha256 $b.Sha -ProcessAlive $b.Alive) '6a'
  }
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $null -Container 'c1' -ScriptSha256 $wdSha -ProcessAlive $true) '6a'
  Assert-Fails @(Get-ConfigBBudgetCheck -BudgetSeconds 0 -State $wdGood) '6c'
  Assert-Fails @(Get-ConfigBBudgetCheck -BudgetSeconds 600 -State $wdGood) '6c'
}

$owSha = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
$owGood = [pscustomobject]@{ container = 'c1'; out_dir = $out0; cap_bytes = 10737418240; pid = 1; script_sha256 = $owSha; status = 'watching' }
Check "7a: the output watcher record is checked (cap, folder, pid, script hash)" {
  Assert-Passes @(Get-ConfigBOutputCheck -State $owGood -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha) '7a'
  Assert-Fails @(Get-ConfigBOutputCheck -State $owGood -OutDir $out0 -ExpectedCapBytes 1GB -ProcessAlive $true -ScriptSha256 $owSha) '7a'
  Assert-Fails @(Get-ConfigBOutputCheck -State $owGood -OutDir 'C:\tmp\other' -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha) '7a'
  Assert-Fails @(Get-ConfigBOutputCheck -State $owGood -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $false -ScriptSha256 $owSha) '7a'
  Assert-Fails @(Get-ConfigBOutputCheck -State $null -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha) '7a'
}

Check "snapshot (4b) is a TODO that fails closed" {
  Assert-Throws { Test-ConfigBSnapshot -SnapshotDir $WorkDir -ApprovedListPath "" } "TODO"
}

# ── First-use gate (§3.4) ──
Check "gate: refuses without a gate record, and when 6b or 7b did not pass on the current scripts" {
  $g = Join-Path $WorkDir "gate.json"
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "no gate record"
  $wdH = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $owH = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  $rec = { param($p6, $h6, $p7, $h7) @{ accept_6b = @{ passed = $p6; watchdog_sha256 = $h6 }; accept_7b = @{ passed = $p7; output_watch_sha256 = $h7 } } }
  Write-ConfigBState $g (& $rec $true $wdH $true $owH)
  Assert-True ((Assert-ConfigBGate -GatePath $g) -eq "gate open") "open gate"
  Write-ConfigBState $g (& $rec $false $wdH $true $owH)
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
  Write-ConfigBState $g (& $rec $true $wdH $false $owH)
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "7b"
  Write-ConfigBState $g (& $rec $true ('0' * 64) $true $owH)
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
}
Check "gate: a changed watchdog script closes the gate until 6b is re-run" {
  $g = Join-Path $WorkDir "gate2.json"
  $wdH = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $owH = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  Write-ConfigBState $g @{ accept_6b = @{ passed = $true; watchdog_sha256 = $wdH }; accept_7b = @{ passed = $true; output_watch_sha256 = $owH } }
  $edited = Join-Path $WorkDir "watchdog-edited.ps1"
  [System.IO.File]::WriteAllText($edited, [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "watchdog.ps1")) + "`n# edited`n")
  Assert-Throws { Assert-ConfigBGate -GatePath $g -WatchdogPath $edited } "6b"
}

# ══════════════ Docker: acceptance 6b, 7b, the self-check, and the mutants ══════════════
$r6b = $null; $r7b = $null; $m6b = $null; $m7b = $null
Check "6b: the watchdog stops the container at the deadline and removes it (budget 6 s, within 5 s)" {
  $script:r6b = Invoke-Case6b (Join-Path $PSScriptRoot "watchdog.ps1") "real"
  Assert-True (Test-Case6bPass $script:r6b) ("MidState={0} Exited={1} Exit={2} Status={3} Latency={4:N2}s After={5}" -f $script:r6b.MidState, $script:r6b.Exited, $script:r6b.ExitCode, $script:r6b.Status, $script:r6b.LatencySec, $script:r6b.ContainerAfter)
}
Check "6b-control: a watchdog whose stop line is removed fails the same test" {
  $mut = New-ConfigBMutant "watchdog" "watchdog.ps1" 'Stop-ConfigBContainer $Container  # CONTROL:watchdog-stop' '0  # MUTANT: stop removed'
  $script:m6b = Invoke-Case6b $mut "mutant"
  Assert-True (-not (Test-Case6bPass $script:m6b)) "the mutant passed 6b: the test does not catch a missing stop"
}
Check "6b-early: a container that exits before the deadline ends the watchdog cleanly (status exited, exit 0)" {
  $name = New-TestName "6b-early"; $ws = Join-Path $WorkDir "ws-early"; $out = Join-Path $WorkDir "out-early"
  $st = Join-Path $WorkDir "wd-early.json"; $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out @("sleep", "2")
    $p = Start-ConfigBWatcher (Join-Path $PSScriptRoot "watchdog.ps1") @("-Container", $name, "-StatePath", $st, "-BudgetSeconds", "60", "-GraceSeconds", "0")
    Assert-True ($p.WaitForExit(20000)) "the watchdog kept running after the container exited"
    Assert-True ($p.ExitCode -eq 0) "exit $($p.ExitCode)"
    Assert-True ((Get-Prop (Read-ConfigBState $st) 'status') -eq 'exited') "status"
  } finally { if ($p -and -not $p.HasExited) { $p.Kill() }; Remove-TestContainer $name }
}

Check "7b: the output watcher stops the container when /out passes the cap, and leaves the marker" {
  $script:r7b = Invoke-Case7b (Join-Path $PSScriptRoot "output-watch.ps1") "real"
  Assert-True (Test-Case7bPass $script:r7b) ("SmallState={0} Alive={1} Exited={2} Exit={3} Status={4} After={5} Marker={6}" -f $script:r7b.SmallState, $script:r7b.WatcherAlive, $script:r7b.Exited, $script:r7b.ExitCode, $script:r7b.Status, $script:r7b.ContainerAfter, $script:r7b.Marker)
}
Check "7b-control: an output watcher whose stop line is removed fails the same test" {
  $mut = New-ConfigBMutant "output" "output-watch.ps1" 'Stop-ConfigBContainer $Container  # CONTROL:output-stop' '0  # MUTANT: stop removed'
  $script:m7b = Invoke-Case7b $mut "mutant"
  Assert-True (-not (Test-Case7bPass $script:m7b)) "the mutant passed 7b: the test does not catch a missing stop"
}

$selfRun = Join-Path $WorkDir "selfcheck"
Check "self-check on a real config B container: every check passes except 4b (TODO)" {
  $name = New-TestName "self"; $ws = Join-Path $WorkDir "ws-self"; $out = Join-Path $WorkDir "out-self"
  $wst = Join-Path $WorkDir "wd-self.json"; $ost = Join-Path $WorkDir "ow-self.json"
  $pw = $null; $po = $null
  try {
    Start-ConfigBTestContainer $name $ws $out @("sleep", "600")
    $pw = Start-ConfigBWatcher (Join-Path $PSScriptRoot "watchdog.ps1") @("-Container", $name, "-StatePath", $wst, "-BudgetSeconds", "600")
    $po = Start-ConfigBWatcher (Join-Path $PSScriptRoot "output-watch.ps1") @("-Container", $name, "-OutDir", $out, "-CapBytes", "$($script:ConfigBOutputCapBytes)", "-StatePath", $ost)
    Start-Sleep -Seconds 3
    $res = "$selfRun-real.json"
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $name -Workspace $ws -OutDir $out -BudgetSeconds 600 `
      -WatchdogStatePath $wst -OutputWatchStatePath $ost -ResultPath $res *> (Join-Path $WorkDir "selfcheck-real.log")
    $report = Get-Content -LiteralPath $res -Raw | ConvertFrom-Json
    $failed = @($report.checks | Where-Object { -not $_.Pass } | ForEach-Object { $_.Id })
    Assert-True (($failed -join ',') -eq '4b') "failed checks: $($failed -join ',') (see $WorkDir\selfcheck-real.log)"
    Assert-True (@($report.missing).Count -eq 0) "missing: $($report.missing -join ',')"
  } finally {
    foreach ($pp in @($pw, $po)) { if ($pp -and -not $pp.HasExited) { $pp.Kill() } }
    Remove-TestContainer $name
  }
}
Check "self-check: a container on the bridge network fails row 1a (the denial control is what catches it)" {
  $name = New-TestName "selfbridge"; $ws = Join-Path $WorkDir "ws-sb"; $out = Join-Path $WorkDir "out-sb"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sleep", "600")
    $a[[array]::IndexOf($a, 'none')] = 'bridge'
    $o = & docker @a 2>&1; Assert-True ($LASTEXITCODE -eq 0) "bridge run: $o"
    $res = "$selfRun-bridge.json"
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $name -Workspace $ws -OutDir $out -BudgetSeconds 600 -ResultPath $res *> $null
    $report = Get-Content -LiteralPath $res -Raw | ConvertFrom-Json
    $c = @($report.checks | Where-Object { $_.Id -eq '1a' })[0]
    Assert-True (-not $c.Pass) "1a passed on a bridge-network container: $($c.Evidence)"
    Assert-True (-not $report.pass) "the verdict passed a bridge-network container"
  } finally { Remove-TestContainer $name }
}

Check "stale config B containers are removed by the start-up cleanup" {
  $name = New-TestName "stale"; $ws = Join-Path $WorkDir "ws-stale"; $out = Join-Path $WorkDir "out-stale"
  try {
    Start-ConfigBTestContainer $name $ws $out @("sleep", "600")
    $names = @(Remove-StaleConfigBContainers)
    Assert-True ($names -contains $name) "not listed: $($names -join ',')"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'missing') "still present"
  } finally { Remove-TestContainer $name }
}

# ══════════════ Verdict and gate record ══════════════
$real6b = [bool]($script:r6b -and (Test-Case6bPass $script:r6b))
$mut6b = [bool]($script:m6b -and -not (Test-Case6bPass $script:m6b))
$real7b = [bool]($script:r7b -and (Test-Case7bPass $script:r7b))
$mut7b = [bool]($script:m7b -and -not (Test-Case7bPass $script:m7b))
Write-Host ""
Write-Host "6b real: $real6b   6b mutant caught: $mut6b   7b real: $real7b   7b mutant caught: $mut7b"
if ($GatePath) {
  if ($real6b -and $mut6b -and $real7b -and $mut7b -and $script:failures -eq 0) {
    Write-ConfigBState $GatePath @{
      accept_6b = @{ passed = $true; watchdog_sha256 = (Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1")); at_utc = (Get-ConfigBNowUtc).ToString("o") }
      accept_7b = @{ passed = $true; output_watch_sha256 = (Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")); at_utc = (Get-ConfigBNowUtc).ToString("o") }
    }
    Write-Host "gate record written: $GatePath"
  } else {
    Write-Host "gate record NOT written (6b/7b or a check failed)."
  }
}
Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
if ($script:failures -gt 0) { Write-Host "$script:failures check(s) failed"; exit 1 }
Write-Host "all checks passed"
