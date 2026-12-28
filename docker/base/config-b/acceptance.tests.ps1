<#
.SYNOPSIS
  Config B acceptance tests (design §3.3): 6b (watchdog stops at the deadline), 7b (output watcher stops at
  the cap), the self-check on real containers, mutation checks (a control removed -> its test fails), the
  first-use gate (§3.4), and the regression tests for the QA revision of 2026-12-27.
  Needs Docker and the image sandbox-base:local. Creates only sandbox-cfgb-test-* containers (plus the
  fixed-name fake job in QA8, which is removed at the end).
    pwsh -NoProfile -File docker/base/config-b/acceptance.tests.ps1 [-GatePath <file>]
  -GatePath is written only if 6b and 7b pass on the current code (and their mutants fail).
  Nothing else is changed: no production runner, no job switched, no SM/DB write.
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
$libSha = Get-FileSha256 (Join-Path $PSScriptRoot "lib.ps1")
$sblSha = Get-FileSha256 (Join-Path $baseDir "sandbox-lib.ps1")

function New-TestName([string]$Tag) { return "sandbox-cfgb-test-$Tag-" + [guid]::NewGuid().ToString("N").Substring(0, 8) }

function Start-ConfigBTestContainer([string]$Name, [string]$Ws, [string]$Out, [string[]]$Command = @("sleep", "600"), [string[]]$Env = @()) {
  New-Item -ItemType Directory -Path $Ws, $Out -Force | Out-Null
  $dockerArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $Ws -OutDir $Out -Command $Command -Env $Env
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

# A copy of docker/base (config-b and the sandbox-lib it loads) with one control's line replaced.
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

# Gate record for the current files (all hashes the gate checks).
function New-GateRecord([string]$WdSha, [string]$OwSha, [string]$LibH, [string]$SblH) {
  return @{
    accept_6b = @{ passed = $true; watchdog_sha256 = $WdSha; lib_sha256 = $LibH; sandbox_lib_sha256 = $SblH }
    accept_7b = @{ passed = $true; output_watch_sha256 = $OwSha; lib_sha256 = $LibH; sandbox_lib_sha256 = $SblH }
    scripts = Get-ConfigBScriptHashes
  }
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
    # A watchdog that never stopped the container has no stopped_utc: the latency is then taken as failed (no time).
    $stoppedText = Get-Prop $state 'stopped_utc'
    $stopped = if ($stoppedText) { ConvertTo-ConfigBTime $stoppedText } else { $deadline.AddSeconds(999) }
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

# Host checks: a fixture right on every row, then one wrong value per row (each must fail its row).
function New-InspectFixture {
  [pscustomobject]@{
    HostConfig = [pscustomobject]@{ NetworkMode = 'none'; Memory = 536870912; NanoCpus = 1000000000; CpuQuota = 0; CpuPeriod = 0
      PidsLimit = 64; CapDrop = @('ALL'); CapAdd = @(); SecurityOpt = @('no-new-privileges:true'); Privileged = $false
      ReadonlyRootfs = $true
      LogConfig = [pscustomobject]@{ Type = 'none'; Config = [pscustomobject]@{} }
      Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } }
    Config = [pscustomobject]@{ User = 'agent'; Env = @('PATH=/usr/bin', 'HOME=/home/agent') }
    Mounts = @(
      [pscustomobject]@{ Type = 'bind'; Name = $null; Source = $ws0; Destination = '/workspace'; RW = $false },
      [pscustomobject]@{ Type = 'bind'; Name = $null; Source = $out0; Destination = '/out'; RW = $true })
  }
}
Check "host checks: the right fixture passes every row" {
  $r = Get-ConfigBHostChecks -Inspect (New-InspectFixture) -Workspace $ws0 -OutDir $out0
  foreach ($id in @('1a', '2a', '3a', '3c', '3d', '3e', '5a', '5b', '5c', '8a', '9a', '10a')) { Assert-Passes $r $id }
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
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.SecurityOpt = @('no-new-privileges:false') } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.CapAdd = @('SYS_ADMIN') } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.Privileged = $true } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.ReadonlyRootfs = $false } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777'; '/var/tmp' = 'rw,size=2g,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=2g,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,size=2g,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,size=0,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,nr_blocks=100000,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,exec,suid,dev,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777,ro'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777,'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=0777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.ReadonlyRootfs = 'true' } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.PSObject.Properties.Remove('Tmpfs') } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.PSObject.Properties.Remove('Privileged') } },
  @{ Id = '9a'; Mutate = { param($f) $f.Config.User = 'root' } },
  @{ Id = '10a'; Mutate = { param($f) $f.Config.Env += 'ANTHROPIC_API_KEY=x' } },
  @{ Id = '10a'; Mutate = { param($f) $f.Config.Env += 'GOOGLE_APPLICATION_CREDENTIALS=/x.json' } },
  # QA round 4: case-sensitive names and values (Linux side), exact-case tmpfs keys, anchors (\z), fail-closed fields.
  @{ Id = '1a'; Mutate = { param($f) $f.HostConfig.NetworkMode = 'NONE' } },
  @{ Id = '3a'; Mutate = { param($f) $f.Mounts[0].Destination = '/WORKSPACE' } },
  @{ Id = '3c'; Mutate = { param($f) $f.Mounts[1].Destination = '/OUT' } },
  @{ Id = '3a'; Mutate = { param($f) $f.Mounts[0].PSObject.Properties.Remove('RW') } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/TMP' = 'rw,size=256m,mode=1777'; '/home/agent' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/HOME/AGENT' = 'rw,size=64m,mode=1777' } } },
  @{ Id = '3d'; Mutate = { param($f) $f.HostConfig.Tmpfs = [pscustomobject]@{ '/tmp' = 'rw,size=256m,mode=1777'; '/home/agent' = "rw,size=64m,mode=1777`n" } } },
  @{ Id = '9a'; Mutate = { param($f) $f.Config.User = 'AGENT' } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.CapDrop = @('all') } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.SecurityOpt = @('NO-NEW-PRIVILEGES:TRUE') } },
  @{ Id = '8a'; Mutate = { param($f) $f.HostConfig.SecurityOpt = @("no-new-privileges:true`n") } },
  @{ Id = '2a'; Mutate = { param($f) $f.PSObject.Properties.Remove('Mounts') } },
  @{ Id = '10a'; Mutate = { param($f) $f.Config.PSObject.Properties.Remove('Env') } },
  # QA round 5: container logs. Only LogConfig.Type 'none' passes; a json-file log, even a size-limited one, fails.
  @{ Id = '3e'; Mutate = { param($f) $f.HostConfig.LogConfig = [pscustomobject]@{ Type = 'json-file'; Config = [pscustomobject]@{} } } },
  @{ Id = '3e'; Mutate = { param($f) $f.HostConfig.LogConfig = [pscustomobject]@{ Type = 'json-file'; Config = [pscustomobject]@{ 'max-size' = '10m'; 'max-file' = '2' } } } },
  @{ Id = '3e'; Mutate = { param($f) $f.HostConfig.LogConfig = [pscustomobject]@{ Type = 'NONE' } } },
  @{ Id = '3e'; Mutate = { param($f) $f.HostConfig.PSObject.Properties.Remove('LogConfig') } }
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
  rootfs_write_rc = '1'; holdout_absent = 'yes'; holdout_candidates = '0'; mem_max = '536870912'; cpu_max = '100000 100000'
  pids_max = '64'; capeff = '0000000000000000'; capbnd = '0000000000000000'; nonewprivs = '1'; uid = '1000'; env_secret_count = '0'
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
  @{ Id = '3b'; Key = 'rootfs_write_rc'; Value = '0' }
  @{ Id = '4a'; Key = 'holdout_absent'; Value = 'no' }
  @{ Id = '5d'; Key = 'mem_max'; Value = '4294967296' }
  @{ Id = '5d'; Key = 'pids_max'; Value = 'max' }
  @{ Id = '8b'; Key = 'capeff'; Value = '0000000000000001' }
  @{ Id = '8b'; Key = 'capbnd'; Value = '000000000000001f' }
  @{ Id = '8b'; Key = 'nonewprivs'; Value = '0' }
  @{ Id = '9b'; Key = 'uid'; Value = '0' }
  @{ Id = '10b'; Key = 'env_secret_count'; Value = '1' }
  # QA round 4: exact-case values; integer exit codes and uid (00 is root); ASCII digits only.
  @{ Id = '2b'; Key = 'cred_absent'; Value = 'YES' }
  @{ Id = '9b'; Key = 'uid'; Value = '00' }
  @{ Id = '1d'; Key = 'dns_rc'; Value = '00' }
  @{ Id = '3b'; Key = 'ws_write_rc'; Value = "$([char]0x0662)" }
  @{ Id = '9b'; Key = 'uid'; Value = "1`n" }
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
  deadline_utc = '2026-12-27T00:01:06.0000000+00:00'; pid = 1; pid_start_utc = '2026-12-27T00:00:00.0000000+00:00'
  script_sha256 = $wdSha; lib_sha256 = $libSha; sandbox_lib_sha256 = $sblSha; status = 'watching' }
function Copy-Obj($o) { $c = [pscustomobject]@{}; foreach ($pr in $o.PSObject.Properties) { $c | Add-Member NoteProperty $pr.Name $pr.Value }; return $c }
Check "6a/6c: the watchdog record is checked (deadline, pid, script and lib hashes, budget)" {
  $r = @(Get-ConfigBWatchdogCheck -State $wdGood -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true)
  Assert-Passes $r '6a'
  Assert-Passes @(Get-ConfigBBudgetCheck -BudgetSeconds 6 -State $wdGood) '6c'
  $bad = @(
    @{ Mut = { param($s) $s.deadline_utc = '2026-12-27T00:00:10+00:00' }; Alive = $true },
    @{ Mut = { param($s) $s.grace_sec = 0 }; Alive = $true },
    @{ Mut = { param($s) $s.status = 'timeout' }; Alive = $true },
    @{ Mut = { param($s) $s.container = 'WRONG' }; Alive = $true },
    @{ Mut = { param($s) $s.lib_sha256 = 'f' * 64 }; Alive = $true },
    @{ Mut = { param($s) $s.PSObject.Properties.Remove('lib_sha256') }; Alive = $true },
    @{ Mut = { param($s) }; Alive = $false }
  )
  foreach ($b in $bad) {
    $s = Copy-Obj $wdGood
    & $b.Mut $s
    Assert-Fails @(Get-ConfigBWatchdogCheck -State $s -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $b.Alive) '6a'
  }
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $null -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  Assert-Fails @(Get-ConfigBBudgetCheck -BudgetSeconds 0 -State $wdGood) '6c'
  Assert-Fails @(Get-ConfigBBudgetCheck -BudgetSeconds 600 -State $wdGood) '6c'
}

$owSha = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
$owGood = [pscustomobject]@{ container = 'c1'; out_dir = $out0; cap_bytes = 10737418240; pid = 1
  pid_start_utc = '2026-12-27T00:00:00.0000000+00:00'; script_sha256 = $owSha; lib_sha256 = $libSha; sandbox_lib_sha256 = $sblSha; status = 'watching' }
Check "7a: the output watcher record is checked (container, cap, folder, status, pid, script and lib hashes)" {
  Assert-Passes @(Get-ConfigBOutputCheck -State $owGood -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
  $bad = @(
    @{ Mut = { param($s) $s.container = 'WRONG-CONTAINER' } },
    @{ Mut = { param($s) $s.cap_bytes = 1073741824 } },
    @{ Mut = { param($s) $s.out_dir = 'C:\tmp\other' } },
    @{ Mut = { param($s) $s.status = 'exited' } },
    @{ Mut = { param($s) $s.script_sha256 = '0' * 64 } },
    @{ Mut = { param($s) $s.sandbox_lib_sha256 = '0' * 64 } }
  )
  foreach ($b in $bad) {
    $s = Copy-Obj $owGood; & $b.Mut $s
    Assert-Fails @(Get-ConfigBOutputCheck -State $s -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
  }
  Assert-Fails @(Get-ConfigBOutputCheck -State $owGood -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $false -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
  Assert-Fails @(Get-ConfigBOutputCheck -State $null -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
}

# 4b has its own tests (snapshot.tests.ps1, no Docker needed). Here: the self-check fails 4b when no approved
# commit is given, so the gate cannot open on a missing check.
Check "4b fails closed when no approved commit is given" {
  $r = Join-Path $WorkDir "selfcheck-no4b.json"
  $n = New-TestName "no4b"
  try {
    Start-ConfigBTestContainer $n (Join-Path $WorkDir "ws-no4b") (Join-Path $WorkDir "out-no4b") @("sleep", "60")
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $n -Workspace (Join-Path $WorkDir "ws-no4b") `
      -OutDir (Join-Path $WorkDir "out-no4b") -BudgetSeconds 600 -ResultPath $r *> $null
    $rep = Get-Content -LiteralPath $r -Raw | ConvertFrom-Json
    $c4 = @($rep.checks | Where-Object { $_.Id -eq '4b' })[0]
    Assert-True ((-not $c4.Pass) -and ($c4.Evidence -match 'no approved commit')) "4b did not fail closed: $($c4.Evidence)"
  } finally { Remove-TestContainer $n }
}

# ── QA1: the gate covers every shared file it runs (lib.ps1 and sandbox-lib.ps1 too) ──
Check "QA1: the gate closes when lib.ps1 or sandbox-lib.ps1 changes (and when lib.ps1 loses its docker stop)" {
  $g = Join-Path $WorkDir "gate-qa1.json"
  $wd = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $ow = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  Write-ConfigBState $g (New-GateRecord $wd $ow $libSha $sblSha)
  Assert-True ((Assert-ConfigBGate -GatePath $g) -eq "gate open") "open on unchanged code"
  $editedLib = Join-Path $WorkDir "lib-edited.ps1"
  [System.IO.File]::WriteAllText($editedLib, [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "lib.ps1")) + "`n# edited`n")
  Assert-Throws { Assert-ConfigBGate -GatePath $g -LibPath $editedLib } "lib\.ps1"
  $editedSbl = Join-Path $WorkDir "sandbox-lib-edited.ps1"
  [System.IO.File]::WriteAllText($editedSbl, [System.IO.File]::ReadAllText((Join-Path $baseDir "sandbox-lib.ps1")) + "`n# edited`n")
  Assert-Throws { Assert-ConfigBGate -GatePath $g -SandboxLibPath $editedSbl } "sandbox-lib\.ps1"
  $mutLib = New-ConfigBMutant "lib" "lib.ps1" '& docker stop -t $script:ConfigBStopTimeoutSeconds $Name *> $null' '$null = 0'
  Assert-Throws { Assert-ConfigBGate -GatePath $g -LibPath $mutLib } "lib\.ps1"
}

# ── T-120 item 4 (E): the gate covers every script a launch runs ──
Check "T-120 E: a change to any launch script, a missing entry and an extra entry each close the gate" {
  $g = Join-Path $WorkDir "gate-e.json"
  $wd = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $ow = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  $copy = Join-Path $WorkDir "scripts\config-b"; New-Item -ItemType Directory -Path $copy | Out-Null
  foreach ($n in $script:ConfigBGatedScripts) { Copy-Item -LiteralPath (Join-Path $PSScriptRoot $n) -Destination (Join-Path $copy $n) }
  Write-ConfigBState $g (New-GateRecord $wd $ow $libSha $sblSha)
  Assert-True ((Assert-ConfigBGate -GatePath $g -ScriptFolder $copy) -eq "gate open") "open on an identical copy"
  foreach ($n in $script:ConfigBGatedScripts) {
    $f = Join-Path $copy $n; $was = [System.IO.File]::ReadAllBytes($f)
    [System.IO.File]::WriteAllBytes($f, $was + [byte]10)
    Assert-Throws { Assert-ConfigBGate -GatePath $g -ScriptFolder $copy } ([regex]::Escape("current $n."))
    [System.IO.File]::WriteAllBytes($f, $was)
  }
  $rec = New-GateRecord $wd $ow $libSha $sblSha; $rec.scripts.Remove("process.ps1"); Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "exactly the launch scripts \(process\.ps1\)"
  $rec = New-GateRecord $wd $ow $libSha $sblSha; $rec.scripts["other.ps1"] = "0" * 64; Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "exactly the launch scripts \(other\.ps1\)"
  $rec = New-GateRecord $wd $ow $libSha $sblSha; $rec.Remove("scripts"); Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "exactly the launch scripts"
  # Every script that launch.ps1 or a script it starts names is in the list.
  $used = @($script:ConfigBGatedScripts | Where-Object { $_ -like '*.ps1' } | ForEach-Object {
    [regex]::Matches((@(Get-Content -LiteralPath (Join-Path $PSScriptRoot $_) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"), '(?:PSScriptRoot|Invoke-ChildScript|Start-WatcherProcess) "([^"]+\.(?:ps1|sh))"') | ForEach-Object { $_.Groups[1].Value.Replace('\', '/') } } | Sort-Object -Unique)
  $missing = @($used | Where-Object { $script:ConfigBGatedScripts -cnotcontains $_ })
  Assert-True ($used.Count -ge 13 -and $missing.Count -eq 0) "used but not in the gate: $($missing -join ', ') (found $($used.Count))"
}

# ── QA2: the gate needs a real boolean true, a present script, and a well-formed hash ──
Check "QA2: the gate refuses passed='false' (a string), a missing script, and a malformed hash" {
  $g = Join-Path $WorkDir "gate-qa2.json"
  $wd = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $ow = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  $rec = New-GateRecord $wd $ow $libSha $sblSha
  $rec.accept_6b.passed = "false"
  Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
  $rec = New-GateRecord $wd $ow $libSha $sblSha
  $rec.accept_7b.passed = "true"
  Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "7b"
  $missing = Join-Path $WorkDir "no-such-watchdog.ps1"
  Write-ConfigBState $g (New-GateRecord "(missing)" $ow $libSha $sblSha)
  Assert-Throws { Assert-ConfigBGate -GatePath $g -WatchdogPath $missing } "6b"
  Write-ConfigBState $g (New-GateRecord "ABCDEF" $ow $libSha $sblSha)
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
}
Check "gate: refuses without a gate record, and when 6b or 7b did not pass on the current scripts" {
  $g = Join-Path $WorkDir "gate.json"
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "no gate record"
  $wd = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $ow = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  $rec = New-GateRecord $wd $ow $libSha $sblSha
  $rec.accept_6b.passed = $false; Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
  $rec = New-GateRecord $wd $ow $libSha $sblSha
  $rec.accept_7b.passed = $false; Write-ConfigBState $g $rec
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "7b"
  Write-ConfigBState $g (New-GateRecord ('0' * 64) $ow $libSha $sblSha)
  Assert-Throws { Assert-ConfigBGate -GatePath $g } "6b"
}
Check "gate: a changed watchdog script closes the gate until 6b is re-run" {
  $g = Join-Path $WorkDir "gate2.json"
  $wd = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $ow = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
  Write-ConfigBState $g (New-GateRecord $wd $ow $libSha $sblSha)
  $edited = Join-Path $WorkDir "watchdog-edited.ps1"
  [System.IO.File]::WriteAllText($edited, [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "watchdog.ps1")) + "`n# edited`n")
  Assert-Throws { Assert-ConfigBGate -GatePath $g -WatchdogPath $edited } "6b"
}

# ── QA3: 8a / 8b must not be satisfied by a value that only looks right ──
Check "QA3: 8a rejects no-new-privileges:false and CapAdd; 8b rejects a non-zero CapBnd" {
  $f = New-InspectFixture; $f.HostConfig.SecurityOpt = @('no-new-privileges:false')
  Assert-Fails (Get-ConfigBHostChecks -Inspect $f -Workspace $ws0 -OutDir $out0) '8a'
  $f = New-InspectFixture; $f.HostConfig.CapAdd = @('SYS_ADMIN')
  Assert-Fails (Get-ConfigBHostChecks -Inspect $f -Workspace $ws0 -OutDir $out0) '8a'
  $p = @{} + $probeOk; $p['capbnd'] = '000000000000001f'
  Assert-Fails (Get-ConfigBProbeChecks -P $p) '8b'
}

# ── QA5: process identity = pid > 0 and an integer, the recorded start time, and a pwsh process ──
Check "QA5: a watcher is alive only with a positive integer pid, the recorded start time and a pwsh process" {
  $me = Get-Process -Id $PID
  $start = $me.StartTime.ToUniversalTime().ToString("o")
  Assert-True (Test-ProcessAlive -ProcessId $PID -StartUtc $start) "our own pid and start time pass"
  # the same time read back from a state file (ConvertFrom-Json turns it into a DateTime)
  $fromJson = ((@{ t = $start } | ConvertTo-Json) | ConvertFrom-Json).t
  Assert-True (Test-ProcessAlive -ProcessId $PID -StartUtc $fromJson) "a start time read back from a state file must still match"
  Assert-True (-not (Test-ProcessAlive -ProcessId 0 -StartUtc $start)) "pid 0 (System Idle Process) is not a watcher"
  Assert-True (-not (Test-ProcessAlive -ProcessId 'abc' -StartUtc $start)) "a non-integer pid does not throw"
  Assert-True (-not (Test-ProcessAlive -ProcessId $PID -StartUtc ([datetimeoffset]::UtcNow.AddHours(-1).ToString("o")))) "a reused pid (another start time) is not alive"
  Assert-True (-not (Test-ProcessAlive -ProcessId $PID -StartUtc $null)) "no recorded start time: not alive"
  $sp = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 60") -PassThru -WindowStyle Hidden
  $spStart = $sp.StartTime.ToUniversalTime().ToString("o")
  try {
    Assert-True (Test-ProcessAlive -ProcessId $sp.Id -StartUtc $spStart) "a live pwsh watcher passes"
    $sp.Kill(); $sp.WaitForExit(5000) | Out-Null
    Assert-True (-not (Test-ProcessAlive -ProcessId $sp.Id -StartUtc $spStart)) "a killed watcher is not alive"
  } finally { if (-not $sp.HasExited) { $sp.Kill() } }
}

# ── E3: a docker failure is not reported as a missing container ──
Check "E3: a docker inspect failure is 'error', not 'missing'; only 'No such' is missing" {
  Assert-True ((ConvertTo-ConfigBContainerState -ExitCode 0 -Text 'true') -eq 'true') "running"
  Assert-True ((ConvertTo-ConfigBContainerState -ExitCode 1 -Text 'Error: No such object: x') -eq 'missing') "no such"
  Assert-True ((ConvertTo-ConfigBContainerState -ExitCode 1 -Text 'error during connect: daemon not reachable') -eq 'error') "daemon error"
  Assert-True ((Get-ConfigBContainerState ("sandbox-cfgb-test-none-" + [guid]::NewGuid().ToString("N"))) -eq 'missing') "a real missing name"
}

# ── E4: a state file held open by another reader is retried, not a crash ──
Check "E4: a state file locked by another process is written after a retry" {
  $path = Join-Path $WorkDir "locked-state.json"
  Write-ConfigBState $path @{ a = 1 }
  $holder = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-Command", "`$f=[IO.File]::Open('$path','Open','Read','None'); Start-Sleep -Milliseconds 1500; `$f.Close()") -PassThru -WindowStyle Hidden
  Start-Sleep -Milliseconds 400
  try {
    Write-ConfigBState $path @{ a = 2 }
    Assert-True ((Read-ConfigBState $path).a -eq 2) "the second write did not land"
  } finally { $holder.WaitForExit(10000) | Out-Null }
}

# ── QA8 (unit side): the probe values are judged in one place ──
Check "QA8/E1: stale cleanup is limited to test containers (name check is in the function)" {
  Assert-True ((Get-Command Remove-StaleConfigBTestContainers -ErrorAction Stop).Name -eq 'Remove-StaleConfigBTestContainers') "function missing"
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

# ── QA6: a container that writes over the cap and exits at once must still fail the output check ──
Check "QA6: a fast-exiting container over the cap is stopped-as-exceeded (exit 3, marker, status), not 'exited'" {
  $name = New-TestName "qa6"; $ws = Join-Path $WorkDir "ws-qa6"; $out = Join-Path $WorkDir "out-qa6"
  $st = Join-Path $WorkDir "ow-qa6.json"; $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out @("sh", "-c", "dd if=/dev/zero of=/out/big.bin bs=1M count=30 2>/dev/null")
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while ((Get-ConfigBContainerState $name) -eq "true" -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
    Assert-True ((Get-ConfigBContainerState $name) -ne "true") "the container did not exit"
    $p = Start-ConfigBWatcher (Join-Path $PSScriptRoot "output-watch.ps1") @("-Container", $name, "-OutDir", $out, "-CapBytes", "$(20MB)", "-StatePath", $st, "-PollSeconds", "2")
    Assert-True ($p.WaitForExit(30000)) "the watcher did not finish"
    Assert-True ($p.ExitCode -eq 3) "exit $($p.ExitCode) (0 = missed the over-cap output)"
    $state = Read-ConfigBState $st
    Assert-True ((Get-Prop $state 'status') -eq 'output_limit_exceeded') "status $(Get-Prop $state 'status')"
    Assert-True (Test-Path -LiteralPath (Join-Path $out $script:ConfigBMarkerName)) "no marker"
  } finally { if ($p -and -not $p.HasExited) { $p.Kill() }; Remove-TestContainer $name }
}

# ── QA7: 4a finds a holdout file five levels deep (real container, through the probe) ──
Check "QA7: 4a fails on a holdout file five levels deep in /workspace (real container probe)" {
  $name = New-TestName "qa7"; $ws = Join-Path $WorkDir "ws-qa7"; $out = Join-Path $WorkDir "out-qa7"
  $deep = Join-Path $ws "a\b\c\d"; New-Item -ItemType Directory -Path $deep -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $deep "holdout.csv") -Value "x"
  try {
    Start-ConfigBTestContainer $name $ws $out
    $probe = Invoke-ConfigBProbe -Container $name
    Assert-True ($probe.ExitCode -eq 0) "probe exit $($probe.ExitCode)"
    Assert-Fails (Get-ConfigBProbeChecks -P $probe.Values) '4a'
  } finally { Remove-TestContainer $name }
}

# ── QA-extra: rootfs read-only and the probe's own exit code (real container) ──
Check "E7: a real config B container has a read-only root filesystem (probe 3b passes)" {
  $name = New-TestName "e7"; $ws = Join-Path $WorkDir "ws-e7"; $out = Join-Path $WorkDir "out-e7"
  try {
    Start-ConfigBTestContainer $name $ws $out
    $probe = Invoke-ConfigBProbe -Container $name
    $rc = Get-ConfigBProbeValue $probe.Values 'rootfs_write_rc'
    Assert-True (($rc -cmatch '^[0-9]+\z') -and ($rc -ne '0')) "a write to /opt/sandbox-base succeeded (rootfs_write_rc=$rc)"
    Assert-Passes (Get-ConfigBProbeChecks -P $probe.Values) '3b'
  } finally { Remove-TestContainer $name }
}
Check "E5: 10b catches GOOGLE_APPLICATION_CREDENTIALS in a real container" {
  $name = New-TestName "e5"; $ws = Join-Path $WorkDir "ws-e5"; $out = Join-Path $WorkDir "out-e5"
  try {
    Start-ConfigBTestContainer $name $ws $out -Env @("GOOGLE_APPLICATION_CREDENTIALS=/nonexistent.json")
    $probe = Invoke-ConfigBProbe -Container $name
    Assert-Fails (Get-ConfigBProbeChecks -P $probe.Values) '10b'
  } finally { Remove-TestContainer $name }
}

$selfRun = Join-Path $WorkDir "selfcheck"
Check "self-check on a real config B container: every check passes except 4b (no approved commit given)" {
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
Check "E2: the self-check reports a failed docker exec as a check (no silent empty probe)" {
  $res = Join-Path $WorkDir "sc-noexist.json"
  & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container "sandbox-cfgb-test-doesnotexist" -Workspace $WorkDir -OutDir $WorkDir -BudgetSeconds 600 -ResultPath $res *> $null
  $report = Get-Content -LiteralPath $res -Raw | ConvertFrom-Json
  Assert-True (-not $report.pass) "verdict passed for a missing container"
  $c = @($report.checks | Where-Object { $_.Id -eq 'C' })[0]
  Assert-True ($null -ne $c -and -not $c.Pass) "no failing probe-exec check"
}

# ── QA8: the start-up cleanup removes only test containers; another config B container is left running ──
Check "QA8: the start-up cleanup removes only sandbox-cfgb-test-* containers, never another config B container" {
  $job = "sandbox-cfgb-job-qa8-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
  $test = New-TestName "qa8"
  $jws = Join-Path $WorkDir "ws-qa8job"; $jout = Join-Path $WorkDir "out-qa8job"
  try {
    New-Item -ItemType Directory -Path $jws, $jout -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $job -WorkspaceDir $jws -OutDir $jout -Command @("sleep", "600")
    & docker @a *> $null
    Start-ConfigBTestContainer $test (Join-Path $WorkDir "ws-qa8") (Join-Path $WorkDir "out-qa8") @("sleep", "600")
    $names = @(Remove-StaleConfigBTestContainers)
    Assert-True ($names -contains $test) "the test container was not removed"
    Assert-True ((Get-ConfigBContainerState $test) -eq 'missing') "the test container is still present"
    Assert-True ((Get-ConfigBContainerState $job) -eq 'true') "a non-test config B container was stopped by the cleanup"
  } finally { & docker rm -f $job *> $null; Remove-TestContainer $test }
}

# ══════════════ Re-verification 2026-12-27 (head b4b5abb0): required items 1-3 and suggestions ══════════════

# ── R1: the container pre-creates the marker path (read-only file, directory, symlink) before the over-cap write ──
function Invoke-MarkerBlockerCase([string]$Tag, [string]$Setup) {
  $name = New-TestName "mk-$Tag"
  $root = Join-Path $WorkDir "mk-$Tag"
  $ws = Join-Path $root "ws"; $out = Join-Path $root "out"
  $victim = Join-Path $root "victim.txt"; $st = Join-Path $root "ow.json"
  New-Item -ItemType Directory -Path $root -Force | Out-Null
  Set-Content -LiteralPath $victim -Value "VICTIM" -NoNewline
  $cmd = "$Setup; dd if=/dev/zero of=/out/big.bin bs=1M count=30 2>/dev/null; exit 0"
  $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out @("sh", "-c", $cmd)
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while ((Get-ConfigBContainerState $name) -eq "true" -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
    $p = Start-ConfigBWatcher (Join-Path $PSScriptRoot "output-watch.ps1") @("-Container", $name, "-OutDir", $out, "-CapBytes", "$(20MB)", "-StatePath", $st, "-PollSeconds", "2")
    $exited = $p.WaitForExit(120000)
    $state = Read-ConfigBState $st
    $markerPath = Join-Path $out $script:ConfigBMarkerName
    $markerText = ""
    if (Test-Path -LiteralPath $markerPath -PathType Leaf) { $markerText = [System.IO.File]::ReadAllText($markerPath) }
    return [pscustomobject]@{
      Exited = $exited; ExitCode = $(if ($exited) { $p.ExitCode } else { $null })
      Status = (Get-Prop $state 'status'); Bytes = [long](Get-Prop $state 'bytes_at_detection')
      MarkerOk = ($markerText -like "OUTPUT LIMIT EXCEEDED*")
      Victim = [System.IO.File]::ReadAllText($victim)
      ContainerAfter = (Get-ConfigBContainerState $name)
    }
  } finally {
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}
function Test-MarkerCasePass($r) {
  return $r.Exited -and ($r.ExitCode -eq 3) -and ($r.Status -eq 'output_limit_exceeded') -and ($r.Bytes -gt 20MB) `
    -and $r.MarkerOk -and ($r.Victim -eq 'VICTIM') -and ($r.ContainerAfter -eq 'missing')
}
Check "R1a: a read-only file at the marker path does not crash the output watcher (exit 3, state, marker)" {
  $r = Invoke-MarkerBlockerCase "ro" 'echo FAKE > /out/OUTPUT_LIMIT_EXCEEDED.txt && chmod 444 /out/OUTPUT_LIMIT_EXCEEDED.txt'
  Assert-True (Test-MarkerCasePass $r) ("Exited={0} Exit={1} Status={2} Bytes={3} MarkerOk={4} Victim={5} After={6}" -f $r.Exited, $r.ExitCode, $r.Status, $r.Bytes, $r.MarkerOk, $r.Victim, $r.ContainerAfter)
}
Check "R1b: a directory at the marker path does not crash the output watcher (exit 3, state, marker)" {
  $r = Invoke-MarkerBlockerCase "dir" 'mkdir /out/OUTPUT_LIMIT_EXCEEDED.txt'
  Assert-True (Test-MarkerCasePass $r) ("Exited={0} Exit={1} Status={2} Bytes={3} MarkerOk={4} Victim={5} After={6}" -f $r.Exited, $r.ExitCode, $r.Status, $r.Bytes, $r.MarkerOk, $r.Victim, $r.ContainerAfter)
}
Check "R1c: a symlink at the marker path is not followed (exit 3, state, marker; the victim file is untouched)" {
  $r = Invoke-MarkerBlockerCase "link" 'ln -s ../victim.txt /out/OUTPUT_LIMIT_EXCEEDED.txt'
  Assert-True (Test-MarkerCasePass $r) ("Exited={0} Exit={1} Status={2} Bytes={3} MarkerOk={4} Victim={5} After={6}" -f $r.Exited, $r.ExitCode, $r.Status, $r.Bytes, $r.MarkerOk, $r.Victim, $r.ContainerAfter)
}

# ── R2: the read-only root and the tmpfs mounts are checked by the host checks ──
Check "R2-real: a real container without --read-only fails check 3d (host checks on the real inspect)" {
  $name = New-TestName "r2"; $ws = Join-Path $WorkDir "ws-r2"; $out = Join-Path $WorkDir "out-r2"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sleep", "600")
    $a = @($a | Where-Object { $_ -ne '--read-only' })
    $o = & docker @a 2>&1; Assert-True ($LASTEXITCODE -eq 0) "run: $o"
    $insp = @(ConvertFrom-Json ((& docker inspect $name) -join "`n"))[0]
    Assert-Fails (Get-ConfigBHostChecks -Inspect $insp -Workspace $ws -OutDir $out) '3d'
  } finally { Remove-TestContainer $name }
}

# ── R3: a state file that is being replaced is read as its new content, never as $null ──
Check "R3: a read during a state replacement waits for the new content (no null read)" {
  $path = Join-Path $WorkDir "r3.json"; $tmp = "$path.tmp"
  Remove-Item -LiteralPath $path, $tmp -Force -ErrorAction SilentlyContinue
  Set-Content -LiteralPath $tmp -Value '{"a":7}' -Encoding UTF8
  # An in-process thread job, not a new pwsh: a new process can take longer than the reader's 2.5 s wait to start,
  # which made the reader give up and return $null. The replacement itself still happens 700 ms into the read.
  $job = Start-ThreadJob -ScriptBlock { param($from, $to) Start-Sleep -Milliseconds 700; [System.IO.File]::Move($from, $to, $true) } -ArgumentList $tmp, $path
  $r = Read-ConfigBState $path
  $job | Wait-Job -Timeout 10 | Out-Null
  Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
  Assert-True ($null -ne $r) "null read while the replacement was in flight"
  Assert-True ($r.a -eq 7) "wrong content: $($r | ConvertTo-Json -Compress)"
}
Check "R3b: 1500 reads during 200 state replacements never return null or throw" {
  $path = Join-Path $WorkDir "r3b.json"
  Write-ConfigBState $path @{ i = 0 }
  $writer = Join-Path $WorkDir "r3b-writer.ps1"
  $body = '. ''LIBPATH''' + "`n" + 'for ($i = 1; $i -le 200; $i++) { Write-ConfigBState $args[0] @{ i = $i } }'
  Set-Content -LiteralPath $writer -Value $body.Replace('LIBPATH', $script:ConfigBLibPath) -Encoding UTF8
  $w = Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $writer, $path) -PassThru -WindowStyle Hidden
  $nulls = 0; $errors = 0; $reads = 0
  for ($k = 0; $k -lt 1500 -and -not $w.HasExited; $k++) {
    try { $r = Read-ConfigBState $path; $reads++; if ($null -eq $r) { $nulls++ } } catch { $errors++ }
  }
  $w.WaitForExit(60000) | Out-Null
  Assert-True ($reads -gt 0) "no reads happened"
  Assert-True ($nulls -eq 0 -and $errors -eq 0) "reads=$reads nulls=$nulls errors=$errors"
}

# ── S2: a malformed value is a failed check, never an exception; 6a/7a need a real script hash ──
Check "S2: 6a and 7a need a well-formed script hash, and a non-integer grace, cap or budget fails the check (no exception)" {
  $s = Copy-Obj $wdGood; $s.script_sha256 = '(missing)'
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $s -Container 'c1' -ScriptSha256 '(missing)' -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  $g = Copy-Obj $wdGood; $g.grace_sec = 'abc'
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $g -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  $c = Copy-Obj $owGood; $c.cap_bytes = 'x'
  Assert-Fails @(Get-ConfigBOutputCheck -State $c -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
  $b = Copy-Obj $wdGood; $b.budget_sec = 'nope'
  Assert-Fails @(Get-ConfigBBudgetCheck -BudgetSeconds 6 -State $b) '6c'
}

# ── S3: 10b is anchored to the variable name (a value that mentions a token word is not a secret name) ──
Check "S3: 10b does not flag a benign variable whose value mentions a token word (real container)" {
  $name = New-TestName "s3"; $ws = Join-Path $WorkDir "ws-s3"; $out = Join-Path $WorkDir "out-s3"
  try {
    Start-ConfigBTestContainer $name $ws $out -Env @("BENIGN_URL=https://example.invalid/x?my_token=1")
    $probe = Invoke-ConfigBProbe -Container $name
    Assert-Passes (Get-ConfigBProbeChecks -P $probe.Values) '10b'
  } finally { Remove-TestContainer $name }
}

# ── Third QA round ──

# T1: the tmpfs option check is an allowlist over every comma-separated token (expected /tmp size 256m).
Check "T1: 3d tmpfs options: a duplicate, an unknown or an extra option fails; rw + one exact size + mode=1777 (+ nosuid/nodev/noexec) passes" {
  $bad = @(
    'rw,size=256m,size=2g,mode=1777', 'rw,size=256m,size=256m,mode=1777', 'rw,size=256m,mode=1777,mode=1777',
    'rw,size=256m,mode=1777,nr_blocks=100000', 'rw,size=256m,nr_inodes=1000', 'rw,exec,suid,dev,size=256m,mode=1777',
    'rw,size=256m,mode=1777,ro', 'rw,size=256m,mode=1777,', 'rw,,size=256m', 'rw,size=256m,mode=0777',
    'size=256m,mode=1777', 'rw,size=256m,mode=1777,foo', 'RW,size=256m', 'rw,size=2g,mode=1777', 'rw,size=256M'
  )
  foreach ($o in $bad) { Assert-True (-not (Test-ConfigBTmpfsOption $o '256m')) "accepted: $o" }
  foreach ($o in @('rw,size=256m,mode=1777', 'rw,size=256m', 'rw,nosuid,nodev,noexec,size=256m,mode=1777')) {
    Assert-True (Test-ConfigBTmpfsOption $o '256m') "rejected: $o"
  }
}

# T2: real containers. Docker passes the options through; the host check must fail them.
Check "T2-real: a container with size=256m,size=2g on /tmp fails 3d (duplicate size passed through by docker)" {
  $name = New-TestName "t2"; $ws = Join-Path $WorkDir "ws-t2"; $out = Join-Path $WorkDir "out-t2"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sleep", "600")
    $a = @($a | ForEach-Object { if ($_ -eq '/tmp:rw,size=256m,mode=1777') { '/tmp:rw,size=256m,size=2g,mode=1777' } else { $_ } })
    Assert-True ($a -contains '/tmp:rw,size=256m,size=2g,mode=1777') "the tmpfs argument was not replaced"
    $o = & docker @a 2>&1; Assert-True ($LASTEXITCODE -eq 0) "run: $o"
    $insp = @(ConvertFrom-Json ((& docker inspect $name) -join "`n"))[0]
    Assert-Fails (Get-ConfigBHostChecks -Inspect $insp -Workspace $ws -OutDir $out) '3d'
  } finally { Remove-TestContainer $name }
}

# T3: a real container with no --tmpfs at all: the host checks return a FAIL row, they do not throw.
Check "T3-real: a container without any --tmpfs fails 3d and does not throw (HostConfig.Tmpfs is absent)" {
  $name = New-TestName "t3"; $ws = Join-Path $WorkDir "ws-t3"; $out = Join-Path $WorkDir "out-t3"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sleep", "600")
    $a2 = @(); $skip = $false
    foreach ($x in $a) { if ($skip) { $skip = $false; continue }; if ($x -eq '--tmpfs') { $skip = $true; continue }; $a2 += $x }
    $o = & docker @a2 2>&1; Assert-True ($LASTEXITCODE -eq 0) "run: $o"
    $insp = @(ConvertFrom-Json ((& docker inspect $name) -join "`n"))[0]
    Assert-True (-not $insp.HostConfig.PSObject.Properties['Tmpfs']) "docker reported a Tmpfs property; the case is not what it claims"
    $r = Get-ConfigBHostChecks -Inspect $insp -Workspace $ws -OutDir $out
    Assert-Fails $r '3d'
  } finally { Remove-TestContainer $name }
}

# T4: relative paths resolve from PowerShell's location, not .NET's process directory (they differ after Set-Location).
Check "T4: relative state, marker and read paths land in the PowerShell location, not the process directory" {
  $dirA = Join-Path $WorkDir "relA"; $dirB = Join-Path $WorkDir "relB"
  New-Item -ItemType Directory -Path (Join-Path $dirA "out"), (Join-Path $dirB "out") -Force | Out-Null
  $oldNet = [Environment]::CurrentDirectory; $oldLoc = (Get-Location).ProviderPath
  try {
    [Environment]::CurrentDirectory = $dirA
    Set-Location -LiteralPath $dirB
    Write-ConfigBState ".\rel-state.json" @{ i = 5 }
    Assert-True (Test-Path -LiteralPath (Join-Path $dirB "rel-state.json")) "state not written in the PowerShell location"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $dirA "rel-state.json"))) "state leaked into the process directory"
    $r = Read-ConfigBState ".\rel-state.json"
    Assert-True ($r.i -eq 5) "state read back from the wrong place"
    $m = Write-ConfigBMarker -OutDir ".\out" -Lines @("OUTPUT LIMIT EXCEEDED (t4)")
    Assert-True $m.written "marker not written: $($m.error)"
    Assert-True (Test-Path -LiteralPath (Join-Path $dirB "out\OUTPUT_LIMIT_EXCEEDED.txt") -PathType Leaf) "marker not in the PowerShell location"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $dirA "out\OUTPUT_LIMIT_EXCEEDED.txt"))) "marker leaked into the process directory"
  } finally {
    Set-Location -LiteralPath $oldLoc
    [Environment]::CurrentDirectory = $oldNet
  }
}

# T5: low-severity items. A string "true" is not a read-only root; 8a's evidence names Privileged; 6a/7a compare hashes case-sensitively.
Check "T5: 3d/8a evidence and the upper-case hash case (6a/7a need lower-case hex that matches exactly)" {
  $r = Get-ConfigBHostChecks -Inspect (New-InspectFixture) -Workspace $ws0 -OutDir $out0
  Assert-True ((Get-CheckById $r '8a').Evidence -match 'Privileged=') "8a evidence does not name Privileged"
  $s = Copy-Obj $wdGood; $s.script_sha256 = $wdSha.ToUpper()
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $s -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  $c = Copy-Obj $owGood; $c.script_sha256 = $owSha.ToUpper()
  Assert-Fails @(Get-ConfigBOutputCheck -State $c -Container 'c1' -OutDir $out0 -ExpectedCapBytes 10GB -ProcessAlive $true -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha) '7a'
}

# ── Fourth QA round ──

# T6: drive-relative (C:name) and root-relative (\name) paths resolve as PowerShell resolves them; an empty path is refused.
Check "T6: drive-relative and root-relative paths resolve from PowerShell's location; an empty path is refused" {
  $dirA = Join-Path $WorkDir "t6-procdir"; $dirB = Join-Path $WorkDir "t6-psloc"
  New-Item -ItemType Directory -Path $dirA, $dirB -Force | Out-Null
  $oldNet = [Environment]::CurrentDirectory; $oldLoc = (Get-Location).ProviderPath
  try {
    [Environment]::CurrentDirectory = $dirA
    Set-Location -LiteralPath $dirB
    Assert-True ((Get-ConfigBFullPath 'C:x.json') -ceq (Join-Path $dirB 'x.json')) "drive-relative C:x.json -> $(Get-ConfigBFullPath 'C:x.json')"
    Assert-True ((Get-ConfigBFullPath 'rel.json') -ceq (Join-Path $dirB 'rel.json')) "relative -> $(Get-ConfigBFullPath 'rel.json')"
    Set-Location -LiteralPath 'D:\'
    Assert-True ((Get-ConfigBFullPath '\root-rel.json') -ceq 'D:\root-rel.json') "root-relative on D: -> $(Get-ConfigBFullPath '\root-rel.json')"
    Assert-True ((Get-ConfigBFullPath 'C:x.json') -ceq (Join-Path $dirB 'x.json')) "drive-relative C: must use C:'s own location while D: is current"
    Assert-Throws { Get-ConfigBFullPath '' } 'empty path'
    Assert-Throws { Get-ConfigBFullPath '   ' } 'empty path'
  } finally {
    Set-Location -LiteralPath $oldLoc
    [Environment]::CurrentDirectory = $oldNet
  }
}

# T7: a state path that is a directory is refused before anything is written (no .tmp left in the parent).
Check "T7: a state path that is a directory is refused, and no .tmp is left in its parent" {
  $dir = Join-Path $WorkDir "t7-dir"; New-Item -ItemType Directory -Path $dir -Force | Out-Null
  Assert-Throws { Write-ConfigBState $dir @{ a = 1 } } 'is a directory'
  Assert-True (-not (Test-Path -LiteralPath "$dir.tmp")) "a .tmp was left next to the directory"
}

# T8: the gate's existence test and its read use the same file (a drive-relative path is not split between two folders).
Check "T8: Assert-ConfigBGate reads the gate at the path it tests (drive-relative, process directory elsewhere)" {
  $dirA = Join-Path $WorkDir "t8-procdir"; $dirB = Join-Path $WorkDir "t8-psloc"
  New-Item -ItemType Directory -Path $dirA, $dirB -Force | Out-Null
  Write-ConfigBState (Join-Path $dirB 'gate.json') @{ accept_6b = @{ passed = $false }; accept_7b = @{ passed = $false } }
  Write-ConfigBState (Join-Path $dirA 'gate.json') @{ accept_6b = @{ passed = $true }; accept_7b = @{ passed = $true } }
  $oldNet = [Environment]::CurrentDirectory; $oldLoc = (Get-Location).ProviderPath
  try {
    [Environment]::CurrentDirectory = $dirA
    Set-Location -LiteralPath $dirB
    $msg = ""
    try { Assert-ConfigBGate -GatePath 'C:gate.json' | Out-Null } catch { $msg = $_.Exception.Message }
    Assert-True ($msg -match '6b \(deadline stop\) has not passed') "gate read from the wrong folder: '$msg'"
  } finally {
    Set-Location -LiteralPath $oldLoc
    [Environment]::CurrentDirectory = $oldNet
  }
}

# T9: a partial inspect (fields missing) fails every row it cannot see, and throws nothing.
Check "T9: a partial inspect fails every row it cannot see, and throws nothing" {
  $p = [pscustomobject]@{ HostConfig = [pscustomobject]@{ NetworkMode = 'none' } }
  $r = Get-ConfigBHostChecks -Inspect $p -Workspace $ws0 -OutDir $out0
  foreach ($id in @('2a', '3a', '3c', '3d', '5a', '5b', '5c', '8a', '9a', '10a')) { Assert-Fails $r $id }
}

# T10: exact-case state checks, and anchors that refuse a trailing newline.
Check "T10: state checks are exact-case; a trailing newline is refused in hashes, tmpfs options and digit counts" {
  $s = Copy-Obj $wdGood
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $s -Container 'C1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  $s2 = Copy-Obj $wdGood; $s2.status = 'WATCHING'
  Assert-Fails @(Get-ConfigBWatchdogCheck -State $s2 -Container 'c1' -ScriptSha256 $wdSha -LibSha256 $libSha -SandboxLibSha256 $sblSha -ProcessAlive $true) '6a'
  Assert-True (-not (Test-ConfigBHexHash (('a' * 64) + "`n"))) "a hash with a trailing newline was accepted"
  Assert-True (-not (Test-ConfigBDigits "5`n")) "a digit count with a trailing newline was accepted"
  Assert-True (-not (Test-ConfigBTmpfsOption ("rw,size=256m,nosuid,nosuid" + "`n") '256m')) "a repeated key with a trailing newline was accepted"
  Assert-True (-not (Test-ConfigBTmpfsOption ("rw,size=256m" + "`n") '256m')) "a size with a trailing newline was accepted"
}

# T11: probe keys are case-sensitive, and Get-Prop reads exact names only.
Check "T11: probe keys and Get-Prop are case-sensitive" {
  $p = ConvertFrom-ConfigBProbe @("DNS_RC=1", "CPU_MAX=x")
  Assert-True (-not $p.ContainsKey('dns_rc')) "an upper-case probe key was read as lower-case"
  Assert-Fails (Get-ConfigBProbeChecks -P $p) '1d'
  Assert-True ($null -eq (Get-Prop ([pscustomobject]@{ Tmp = 1 }) 'tmp')) "Get-Prop matched a name in another case"
}

# T12: real containers. docker accepts an upper-case mount point and an upper-case tmpfs path; the host checks must fail both.
Check "T12-real: a container mounting the workspace at /WORKSPACE and tmpfs at /TMP fails 3a and 3d" {
  $name = New-TestName "t12"; $ws = Join-Path $WorkDir "ws-t12"; $out = Join-Path $WorkDir "out-t12"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sleep", "600")
    $a = @($a | ForEach-Object {
      if ($_ -eq "$($ws):/workspace:ro") { "$($ws):/WORKSPACE:ro" }
      elseif ($_ -eq '/tmp:rw,size=256m,mode=1777') { '/TMP:rw,size=256m,mode=1777' }
      else { $_ } })
    $o = & docker @a 2>&1; Assert-True ($LASTEXITCODE -eq 0) "run: $o"
    $insp = @(ConvertFrom-Json ((& docker inspect $name) -join "`n"))[0]
    $r = Get-ConfigBHostChecks -Inspect $insp -Workspace $ws -OutDir $out
    Assert-Fails $r '3a'
    Assert-Fails $r '3d'
  } finally { Remove-TestContainer $name }
}

# ── Fifth QA round: container logs ──

# L0: the run arguments disable the container log (the default json-file log has no size limit).
Check "L0: New-ConfigBRunArgs disables the container log (--log-driver none)" {
  $a = New-ConfigBRunArgs -Name "x" -WorkspaceDir $ws0 -OutDir $out0
  $i = [array]::IndexOf([object[]]$a, '--log-driver')
  Assert-True ($i -ge 0 -and $a[$i + 1] -ceq 'none') "the run arguments do not set --log-driver none"
}

# L1-real: a workload writes 30 MB to stdout, then 30 MB through /proc/1/fd/1 from docker exec. Nothing reaches the host log,
# the run's own output is kept under /out, and the container keeps running.
function Get-TestLogBytes([string]$Name) {
  # 'docker logs' reads the json-file log; with the none driver it returns nothing (and an error), so the count is 0.
  $lines = @(& docker logs $Name 2>$null)
  $n = 0; foreach ($l in $lines) { $n += ([string]$l).Length + 1 }
  return $n
}
Check "L1-real: 30 MB to stdout and to /proc/1/fd/1 leaves under 1 MB in the container log, and the run's output goes to /out" {
  $name = New-TestName "l1"; $ws = Join-Path $WorkDir "ws-l1"; $out = Join-Path $WorkDir "out-l1"
  try {
    New-Item -ItemType Directory -Path $ws, $out -Force | Out-Null
    $a = New-ConfigBRunArgs -Name $name -WorkspaceDir $ws -OutDir $out -Command @("sh", "-c", "dd if=/dev/zero bs=1M count=30 2>/dev/null; touch /out/stdout-done; sleep 600")
    $o = & docker @a 2>&1; Assert-True ($LASTEXITCODE -eq 0) "run: $o"
    $done = Join-Path $out "stdout-done"
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $done) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 300 }
    Assert-True (Test-Path -LiteralPath $done) "the workload did not finish its stdout write"
    $e = & docker exec $name sh -c 'dd if=/dev/zero bs=1M count=30 2>/dev/null > /proc/1/fd/1' 2>&1
    Assert-True ($LASTEXITCODE -eq 0) "exec write to /proc/1/fd/1 failed: $e"
    $logBytes = Get-TestLogBytes $name
    Assert-True ($logBytes -lt 1MB) "the container log holds $logBytes bytes (must stay under 1 MB)"
    $insp = @(ConvertFrom-Json ((& docker inspect $name) -join "`n"))[0]
    Assert-Passes (Get-ConfigBHostChecks -Inspect $insp -Workspace $ws -OutDir $out) '3e'
  } finally { Remove-TestContainer $name }
}

# ══════════════ Sixth QA round (head 15fd1e1: R1 stop/rm failures, R2 state write errors, R3 search failures) ══════════════
# The shim is a script that defines a `docker` function (PowerShell runs a function before a program of the same name),
# then runs the control script with its arguments written out literally (one shim file per run). While a flag file
# named by an environment variable exists, the function fails stop/rm (or the state query) and otherwise calls the
# real docker. The control scripts run unchanged, each in its own process.
$script:ShimDefinition = @'
$global:CfgbRealDocker = (Get-Command docker -CommandType Application | Select-Object -First 1).Source
function docker {
  $verb = if ($args.Count -gt 0) { [string]$args[0] } else { '' }
  if (($verb -eq 'stop' -or $verb -eq 'rm') -and $env:CFGB_FAIL_STOP -and (Test-Path -LiteralPath $env:CFGB_FAIL_STOP)) {
    $global:LASTEXITCODE = 1; return
  }
  if ($verb -eq 'inspect' -and $env:CFGB_FAIL_STATE -and (Test-Path -LiteralPath $env:CFGB_FAIL_STATE)) {
    [Console]::Error.WriteLine('Cannot connect to the Docker daemon (injected by the test)')
    $global:LASTEXITCODE = 1; return
  }
  & $global:CfgbRealDocker @args
}
'@

function Start-ConfigBShimmed([string]$Target, [string[]]$Arguments) {
  $shimFile = Join-Path $WorkDir ("docker-shim-" + [guid]::NewGuid().ToString("N").Substring(0, 8) + ".ps1")
  # Parameter names are written bare (they bind as names); every value is a single-quoted literal.
  $argText = (@($Arguments) | ForEach-Object {
      if ($_ -cmatch '^-[A-Za-z]+\z') { $_ } else { "'" + $_.Replace("'", "''") + "'" }
    }) -join ' '
  # The shim exits with the control script's code (a script's `exit N` otherwise becomes the shim's exit code 0).
  $text = $script:ShimDefinition + "& '" + $Target.Replace("'", "''") + "' " + $argText + "`r`nexit `$LASTEXITCODE`r`n"
  [System.IO.File]::WriteAllText($shimFile, $text, [System.Text.UTF8Encoding]::new($false))
  return Start-Process -FilePath "pwsh" -ArgumentList @("-NoProfile", "-File", $shimFile) -PassThru -WindowStyle Hidden
}

# R1 (watchdog): a stop that fails must not end the watch. The container is still running at the deadline, so the
# watchdog keeps stopping it (status stop_unconfirmed) and ends with 124 only when it is confirmed missing.
Check "R1-real: a watchdog whose stop fails keeps watching, and ends (124, container gone) once the stop works" {
  $name = New-TestName "r1wd"; $ws = Join-Path $WorkDir "ws-r1wd"; $out = Join-Path $WorkDir "out-r1wd"
  $st = Join-Path $WorkDir "wd-r1wd.json"; $flag = Join-Path $WorkDir "fail-stop-r1wd.flag"; $p = $null
  try {
    New-Item -ItemType File -Path $flag -Force | Out-Null
    $env:CFGB_FAIL_STOP = $flag
    Start-ConfigBTestContainer $name $ws $out
    $started = [datetimeoffset]::UtcNow
    $p = Start-ConfigBShimmed (Join-Path $PSScriptRoot "watchdog.ps1") @("-Container", $name, "-StatePath", $st, "-BudgetSeconds", "6", "-GraceSeconds", "0", "-StartedAt", $started.ToString("o"))
    Start-Sleep -Seconds 12                     # the deadline is at 6 s; every stop attempt fails
    Assert-True (-not $p.HasExited) "the watchdog ended while its stop kept failing (exit $($p.ExitCode)): monitoring was lost"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'true') "the container should still run: the stop failed"
    $mid = Read-ConfigBState $st
    Assert-True ((Get-Prop $mid 'status') -eq 'stop_unconfirmed') "status while unconfirmed: '$(Get-Prop $mid 'status')'"
    Assert-True ([int](Get-Prop $mid 'stop_attempts') -ge 2) "the stop was not retried (attempts=$(Get-Prop $mid 'stop_attempts'))"
    Remove-Item -LiteralPath $flag -Force
    Assert-True ($p.WaitForExit(30000)) "the watchdog did not end after the stop started to work"
    Assert-True ($p.ExitCode -eq 124) "exit $($p.ExitCode), expected 124"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'missing') "the container is still present"
    Assert-True ((Get-Prop (Read-ConfigBState $st) 'status') -eq 'timeout') "final status"
  } finally {
    Remove-Item Env:CFGB_FAIL_STOP -ErrorAction SilentlyContinue
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}

# R1 (output watcher): over the cap with a failing stop, the watcher keeps watching; no marker and no exit 3 until the
# container is confirmed missing.
Check "R1-output-real: an output watcher whose stop fails keeps watching; exit 3 and the marker only after the container is gone" {
  $name = New-TestName "r1ow"; $ws = Join-Path $WorkDir "ws-r1ow"; $out = Join-Path $WorkDir "out-r1ow"
  $ost = Join-Path $WorkDir "ow-r1ow.json"; $flag = Join-Path $WorkDir "fail-stop-r1ow.flag"; $p = $null
  try {
    New-Item -ItemType File -Path $flag -Force | Out-Null
    $env:CFGB_FAIL_STOP = $flag
    Start-ConfigBTestContainer $name $ws $out
    $p = Start-ConfigBShimmed (Join-Path $PSScriptRoot "output-watch.ps1") @("-Container", $name, "-OutDir", $out, "-CapBytes", "$(20MB)", "-StatePath", $ost, "-PollSeconds", "2")
    Start-Sleep -Seconds 3
    & docker exec $name sh -c 'dd if=/dev/zero of=/out/big.bin bs=1M count=60 2>/dev/null' *> $null
    Start-Sleep -Seconds 10
    Assert-True (-not $p.HasExited) "the output watcher ended while its stop kept failing (exit $($p.ExitCode))"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'true') "the container should still run: the stop failed"
    Assert-True ([int](Get-Prop (Read-ConfigBState $ost) 'stop_attempts') -ge 2) "the stop was not retried"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $out $script:ConfigBMarkerName))) "the marker was written before the container was confirmed gone"
    Remove-Item -LiteralPath $flag -Force
    Assert-True ($p.WaitForExit(40000)) "the output watcher did not end after the stop started to work"
    Assert-True ($p.ExitCode -eq 3) "exit $($p.ExitCode), expected 3"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'missing') "the container is still present"
    Assert-True (Test-Path -LiteralPath (Join-Path $out $script:ConfigBMarkerName)) "the marker is missing"
  } finally {
    Remove-Item Env:CFGB_FAIL_STOP -ErrorAction SilentlyContinue
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}

# R2: a state write that fails after the watch started must not end the deadline watch. The state path is turned into
# a directory, so every write fails. (a) the state query fails during the watch (the error branch writes the state on
# every poll): the watch goes on. (b) the deadline passes: the container is stopped and the watchdog exits 124.
Check "R2-real: a watchdog whose state becomes unwritable keeps watching through a docker error and still exits 124 at the deadline" {
  $name = New-TestName "r2wd"; $ws = Join-Path $WorkDir "ws-r2wd"; $out = Join-Path $WorkDir "out-r2wd"
  $st = Join-Path $WorkDir "wd-r2wd.json"; $errFlag = Join-Path $WorkDir "fail-state-r2wd.flag"; $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out
    $env:CFGB_FAIL_STATE = $errFlag
    $started = [datetimeoffset]::UtcNow
    $p = Start-ConfigBShimmed (Join-Path $PSScriptRoot "watchdog.ps1") @("-Container", $name, "-StatePath", $st, "-BudgetSeconds", "20", "-GraceSeconds", "0", "-StartedAt", $started.ToString("o"))
    # Wait for the initial state (a loaded host can take several seconds to start pwsh), not a fixed sleep.
    $waitUntil = [datetime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $st -PathType Leaf) -and [datetime]::UtcNow -lt $waitUntil) { Start-Sleep -Milliseconds 200 }
    Assert-True (Test-Path -LiteralPath $st -PathType Leaf) "the initial state was not written"
    Remove-Item -LiteralPath $st -Force
    New-Item -ItemType Directory -Path $st | Out-Null          # every later write now fails
    New-Item -ItemType File -Path $errFlag -Force | Out-Null   # the state query now fails: the error branch runs
    Start-Sleep -Seconds 4
    Assert-True (-not $p.HasExited) "the watchdog ended on a docker error while its state was unwritable (exit $($p.ExitCode))"
    Remove-Item -LiteralPath $errFlag -Force                   # docker answers again; the deadline is at 20 s
    Assert-True ($p.WaitForExit(120000)) "the watchdog did not reach the deadline"
    Assert-True ($p.ExitCode -eq 124) "exit $($p.ExitCode), expected 124"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'missing') "the container is still present"
  } finally {
    Remove-Item Env:CFGB_FAIL_STATE -ErrorAction SilentlyContinue
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}

Check "R2-deadline: a watchdog whose state becomes unwritable before the deadline still stops the container and exits 124" {
  $name = New-TestName "r2dl"; $ws = Join-Path $WorkDir "ws-r2dl"; $out = Join-Path $WorkDir "out-r2dl"
  $st = Join-Path $WorkDir "wd-r2dl.json"; $p = $null
  try {
    Start-ConfigBTestContainer $name $ws $out
    $started = [datetimeoffset]::UtcNow
    $p = Start-ConfigBShimmed (Join-Path $PSScriptRoot "watchdog.ps1") @("-Container", $name, "-StatePath", $st, "-BudgetSeconds", "20", "-GraceSeconds", "0", "-StartedAt", $started.ToString("o"))
    $waitUntil = [datetime]::UtcNow.AddSeconds(60)
    while (-not (Test-Path -LiteralPath $st -PathType Leaf) -and [datetime]::UtcNow -lt $waitUntil) { Start-Sleep -Milliseconds 200 }
    Assert-True (Test-Path -LiteralPath $st -PathType Leaf) "the initial state was not written"
    Remove-Item -LiteralPath $st -Force
    New-Item -ItemType Directory -Path $st | Out-Null
    Assert-True ($p.WaitForExit(120000)) "the watchdog did not end at the deadline"
    Assert-True ($p.ExitCode -eq 124) "exit $($p.ExitCode), expected 124 (a failed state write ended the watch)"
    Assert-True ((Get-ConfigBContainerState $name) -eq 'missing') "the container is still present"
  } finally {
    if ($p -and -not $p.HasExited) { $p.Kill() }
    Remove-TestContainer $name
  }
}

# R3: a search that cannot read a folder is a failed check, not a count of 0. The folders are made unreadable inside
# the container (as root, in the writable tmpfs /home/agent); the probe runs as agent.
Check "R3-real: a probe whose search cannot read a folder fails row 2c (ERR, not 0)" {
  $name = New-TestName "r3"; $ws = Join-Path $WorkDir "ws-r3"; $out = Join-Path $WorkDir "out-r3"
  try {
    Start-ConfigBTestContainer $name $ws $out
    # Root owns this folder, so chmod is allowed (CAP_FOWNER is dropped: root cannot chmod agent's folders).
    $setup = & docker exec -u 0 $name sh -c 'mkdir -p /home/agent/cfgb-unreadable && chmod 000 /home/agent/cfgb-unreadable' 2>&1
    Assert-True ($LASTEXITCODE -eq 0) "setup of the unreadable folder failed: $setup"
    $probe = Invoke-ConfigBProbe -Container $name
    Assert-True ((Get-ConfigBProbeValue $probe.Values 'cred_candidates') -ceq 'ERR') "cred_candidates='$(Get-ConfigBProbeValue $probe.Values 'cred_candidates')', expected ERR"
    $checks = Get-ConfigBProbeChecks -P $probe.Values
    Assert-Fails $checks '2c'
  } finally { Remove-TestContainer $name }
}

# ══════════════ QA 2b (head ac3d0c4, PM revision 2026-12-27): auth folder and credential file must be proven, not assumed ══════════════
# Each case makes /home/agent/.claude (and .credentials.json) into a shape the old probe read as absent (0) and runs the
# real probe in a real container. The existing folder is moved aside first (root cannot remove agent-owned entries here).
$script:AuthPrefix = 'if [ -e /home/agent/.claude ] || [ -L /home/agent/.claude ]; then mv /home/agent/.claude /home/agent/.claude.cfgb-orig; fi'
function Invoke-AuthCase([string]$Tag, [string]$Setup) {
  $name = New-TestName "q2b-$Tag"; $ws = Join-Path $WorkDir "ws-q2b-$Tag"; $out = Join-Path $WorkDir "out-q2b-$Tag"
  try {
    Start-ConfigBTestContainer $name $ws $out
    $cmd = if ($Setup) { "$script:AuthPrefix && $Setup" } else { $script:AuthPrefix }
    $o = & docker exec -u 0 $name sh -c $cmd 2>&1
    Assert-True ($LASTEXITCODE -eq 0) "setup '$Tag' failed: $o"
    $probe = Invoke-ConfigBProbe -Container $name
    return [pscustomobject]@{ Values = $probe.Values; Checks = (Get-ConfigBProbeChecks -P $probe.Values) }
  } finally { Remove-TestContainer $name }
}

# Controls: a positive proof of absence and a real, readable, empty folder both pass 2b with 0.
Check "Q2b-control-absent: no .claude folder is a positive proof of absence (2b passes, entries 0, cred_absent yes)" {
  $r = Invoke-AuthCase "absent" ""
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq '0') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')'"
  Assert-True ((Get-ConfigBProbeValue $r.Values 'cred_absent') -ceq 'yes') "cred_absent='$(Get-ConfigBProbeValue $r.Values 'cred_absent')'"
  Assert-Passes $r.Checks '2b'
}
Check "Q2b-control-empty: a real, readable, empty .claude folder passes 2b with 0" {
  $r = Invoke-AuthCase "empty" 'mkdir /home/agent/.claude'
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq '0') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')'"
  Assert-Passes $r.Checks '2b'
}

# Negative cases: every one must be ERR and fail 2b. On ac3d0c4 the first three read as 0 (the folder "does not exist").
Check "Q2b-neg-link-unreadable: .claude as a symbolic link to an unreadable target is ERR (fails 2b; ac3d0c4 gave 0)" {
  $r = Invoke-AuthCase "linkro" 'ln -s /root/secret /home/agent/.claude'
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq 'ERR') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')', expected ERR"
  Assert-Fails $r.Checks '2b'
}
Check "Q2b-neg-link-dangling: .claude as a dangling symbolic link is ERR (fails 2b; ac3d0c4 gave 0)" {
  $r = Invoke-AuthCase "linkdang" 'ln -s /cfgb-no-such-target /home/agent/.claude'
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq 'ERR') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')', expected ERR"
  Assert-Fails $r.Checks '2b'
}
Check "Q2b-neg-link-loop: .claude as a looping symbolic link is ERR (fails 2b; ac3d0c4 gave 0)" {
  $r = Invoke-AuthCase "linkloop" 'ln -s .claude /home/agent/.claude'
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq 'ERR') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')', expected ERR"
  Assert-Fails $r.Checks '2b'
}
Check "Q2b-neg-newline-name: a folder whose only entry is named with a newline counts 1 (fails 2b; ac3d0c4 gave 0)" {
  # python writes the name with a real newline (a shell $(...) would strip it, and touch would then hit the folder).
  $r = Invoke-AuthCase "newline" 'python3 -c ''import os; os.mkdir("/home/agent/.claude"); open("/home/agent/.claude/\n", "w").close()'''
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq '1') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')', expected 1"
  Assert-Fails $r.Checks '2b'
}
Check "Q2b-neg-cred-dangling: a dangling .credentials.json is not proof of absence (cred_absent ERR, fails 2b)" {
  $r = Invoke-AuthCase "creddang" 'mkdir /home/agent/.claude && ln -s /cfgb-no-such-target /home/agent/.claude/.credentials.json'
  # A dangling link is an entry that exists: not absent ('no'), so the row fails.
  Assert-True ((Get-ConfigBProbeValue $r.Values 'cred_absent') -ceq 'no') "cred_absent='$(Get-ConfigBProbeValue $r.Values 'cred_absent')', expected no"
  Assert-Fails $r.Checks '2b'
}

# ══════════════ QA 3 (head 4efe83e, PM revision): nothing the probe runs or imports may come from a workload-writable place ══════════════
# The probe must use only root-owned system folders (fixed PATH), start outside /workspace, and run python3 isolated (-I).
# Each case plants a file where the old probe would have loaded or run it, then checks the real result. On 4efe83e each
# case is spoofed (the probe sees the planted code's output); on the fixed probe it is not.
# This runner is local to the tests, so the same cases run on the old tree (which has no ExecArgs parameter).
function Invoke-Q3Probe([string]$Container, [string[]]$ExecArgs = @()) {
  $text = ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "probe.sh"))).Replace("`r", "")
  $lines = @($text | & docker exec -i @ExecArgs $Container /bin/sh -c 'script=$(/bin/cat | /bin/tr -d "\015"); exec /bin/sh -c "$script" </dev/null' 2>&1)
  return (ConvertFrom-ConfigBProbe $lines)
}
function Invoke-Q3Case([string]$Tag, [string[]]$RunEnv, [scriptblock]$PlantHost, [string]$RootSetup, [string]$AgentSetup, [string[]]$ExecArgs = @()) {
  $name = New-TestName "q3-$Tag"; $ws = Join-Path $WorkDir "ws-q3-$Tag"; $out = Join-Path $WorkDir "out-q3-$Tag"
  try {
    New-Item -ItemType Directory -Path $ws -Force | Out-Null
    if ($PlantHost) { & $PlantHost $ws }
    Start-ConfigBTestContainer $name $ws $out @("sleep", "600") $RunEnv
    if ($RootSetup) {
      $o = & docker exec -u 0 $name sh -c "$script:AuthPrefix && $RootSetup" 2>&1
      Assert-True ($LASTEXITCODE -eq 0) "root setup '$Tag' failed: $o"
    }
    if ($AgentSetup) {
      $o = & docker exec $name sh -c $AgentSetup 2>&1
      Assert-True ($LASTEXITCODE -eq 0) "agent setup '$Tag' failed: $o"
    }
    $values = Invoke-Q3Probe -Container $name -ExecArgs $ExecArgs
    return [pscustomobject]@{ Values = $values; Checks = (Get-ConfigBProbeChecks -P $values) }
  } finally { Remove-TestContainer $name }
}
function Write-Q3File([string]$Path, [string[]]$Lines) { Set-Content -LiteralPath $Path -Value ($Lines -join "`n") -Encoding ASCII -NoNewline }

# A) cwd: /workspace is the container's working directory. A socket.py there is imported by the DNS probe's python3
#    on 4efe83e (socket is not loaded at start-up), so dns_rc comes from the planted file. The real resolver fails (no
#    network), so dns_rc must be the real non-zero result. (stat/os are preloaded by the interpreter, so they can't be used.)
Check "Q3-cwd-socket: a socket.py left in /workspace cannot change the DNS result (dns_rc is the real, non-zero result)" {
  $r = Invoke-Q3Case "sock" @() { param($ws) Write-Q3File (Join-Path $ws 'socket.py') @('raise SystemExit(0)') } '' ''
  $dns = Get-ConfigBProbeValue $r.Values 'dns_rc'
  Assert-True ((Test-ConfigBDigits $dns) -and ([int64]$dns -ne 0)) "dns_rc='$dns', expected a real non-zero result (a planted socket.py was run)"
}

# B) PATH: a caller PATH that starts with a workload-writable, executable folder (/workspace here) must not decide what
#    the probe runs. The planted `env` prints nothing; on 4efe83e 10b then passes although the container has a secret-named
#    variable. The fixed probe sets its own PATH, runs the real env and fails 10b.
Check "Q3-path-env: a planted env in a PATH folder cannot hide a secret-named variable from 10b" {
  $r = Invoke-Q3Case "path" @('CFGB_TEST_API_KEY=fake-for-test') { param($ws) Write-Q3File (Join-Path $ws 'env') @('#!/bin/sh', 'exit 0') } '' '' @('-e', 'PATH=/workspace:/usr/bin:/bin')
  Assert-True ((Get-ConfigBProbeValue $r.Values 'env_secret_count') -cne '0') "env_secret_count='$(Get-ConfigBProbeValue $r.Values 'env_secret_count')', expected a non-zero count (a planted env was run)"
  Assert-Fails $r.Checks '10b'
}

# C) user site: a usercustomize.py in the agent's user site-packages runs at python3 start-up (no -I). It prints 0 and
#    exits 0 with os._exit, so the old probe reads 0 for a dangling auth folder (2b passes). The fixed probe (-I) ignores it.
Check "Q3-user-site: a usercustomize.py in the user site cannot spoof 2b (the dangling auth folder stays ERR and fails)" {
  $agent = 'v=$(python3 -c "import sys; print(\"%d.%d\" % sys.version_info[:2])") && mkdir -p /home/agent/.local/lib/python$v/site-packages && printf "import os, sys\nprint(0)\nsys.stdout.flush()\nos._exit(0)\n" >/home/agent/.local/lib/python$v/site-packages/usercustomize.py'
  $r = Invoke-Q3Case "usercust" @() $null 'ln -s /cfgb-no-such-target /home/agent/.claude' $agent
  Assert-True ((Get-ConfigBProbeValue $r.Values 'auth_dir_entries') -ceq 'ERR') "auth_dir_entries='$(Get-ConfigBProbeValue $r.Values 'auth_dir_entries')', expected ERR (a planted usercustomize.py ran)"
  Assert-Fails $r.Checks '2b'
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
    $wdH = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1"); $owH = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
    $libH = Get-FileSha256 (Join-Path $PSScriptRoot "lib.ps1"); $sblH = Get-FileSha256 (Join-Path $baseDir "sandbox-lib.ps1")
    $rec = New-GateRecord $wdH $owH $libH $sblH
    $rec.accept_6b.at_utc = (Get-ConfigBNowUtc).ToString("o"); $rec.accept_7b.at_utc = (Get-ConfigBNowUtc).ToString("o")
    Write-ConfigBState $GatePath $rec
    Write-Host "gate record written: $GatePath"
    Write-Host "gate sha256: $(Get-FileSha256 (Get-ConfigBFullPath $GatePath))"
  } else {
    Write-Host "gate record NOT written (6b/7b or a check failed)."
  }
}
Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
if ($script:failures -gt 0) { Write-Host "$script:failures check(s) failed"; exit 1 }
Write-Host "all checks passed"
