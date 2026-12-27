<#
.SYNOPSIS
  Config B launcher (design §3.2 order, §4). Runs ONE command in a config B container, fail closed.
.DESCRIPTION
  Order (each step stops the run unless it passes):
    1. Refuse (no folder created) unless every input is valid, the gate is open, and the gate path is provably
       outside the run folder (canonical identity, reparse chain checked). Operational use needs -TrustedGateRoot;
       -TestOnlyGate is for the test suite only and is recorded as such (R4).
    2. Refuse if the run folder's parent chain has a reparse point; create the run folder exclusively; write run.json.
    3. Copy the approved folder into the snapshot folder (snapshot-copy.ps1, raw blob bytes).
    4. Create a HELD container (sleep infinity) with label multiagents.config-b.run=<guid>. The container becomes
       OWNED only after an inspect proves its ID, exact label and exact name (R2-c). Until then it is a candidate;
       a candidate is never stopped or removed. Owned IDs are used for every later docker call.
    5. Start the watchdog with StartedAt = the container's own start time (design §1.2). Wait for its first state.
    6. Start the output watcher (10 GB cap). Wait for its first state.
    7. Self-check (any failure: the workload does not run). Then check both watchers are alive (R1).
    8. Workload as a job; stdout and stderr go to /out/workload.log. Both watchers are checked while the job is
       NotStarted or Running. A death stops the container at once. Every wait is bounded (R1/QA3-c).
    9. Teardown by ID: bounded retries, confirmed by a state query showing missing. If not confirmed, the outcome
       is teardown_unconfirmed and the container is NOT claimed stopped (the watchers keep retrying).
   10. Success only if: teardown confirmed, both watchers exited with code 0 in status exited, snapshot unchanged
       after the run (detection only; see README), workload exit 0.
  run.json is written at every stage. A failed write exits nonzero. Exit 0 = outcome ok.
#>
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$RepoDir,
  [Parameter(Mandatory)][string]$ApprovedCommit,
  [Parameter(Mandatory)][string]$AllowedFolder,
  [Parameter(Mandatory)][int]$BudgetSeconds,
  [Parameter(Mandatory)][ValidateSet('stopgap-test')][string]$BudgetSource,
  [Parameter(Mandatory)][string]$GatePath,
  [string]$TrustedGateRoot,
  [switch]$TestOnlyGate,
  [Parameter(Mandatory)][string]$RunDir,
  [Parameter(Mandatory)][string]$Workload
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")
. (Join-Path $PSScriptRoot "snapshot.ps1")

if (-not ('CfgBLongPath' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class CfgBLongPath {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern uint GetLongPathNameW(string shortPath, StringBuilder longPath, uint length);
  // Expands 8.3 short names for a path that exists (the caller passes the existing part only).
  public static string Get(string path) {
    var sb = new StringBuilder(32768);
    uint n = GetLongPathNameW(path, sb, (uint)sb.Capacity);
    if (n == 0) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    return sb.ToString(0, (int)n);
  }
}
'@
}

$script:RunFull = $null
$script:RecordWritten = $true
$script:Record = $null

# Writes run.json. A failure is never silent: it is reported on stderr and the process exits nonzero (R5).
function Write-RunRecord {
  try {
    $script:Record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunFull "run.json") -Encoding UTF8 -ErrorAction Stop
    return $true
  } catch {
    [Console]::Error.WriteLine("RUN RECORD NOT WRITTEN: $($_.Exception.Message)")
    $script:RecordWritten = $false
    return $false
  }
}

# Canonical identity of a path (lower case, no \\?\ prefix, 8.3 names expanded for the existing part). Missing
# trailing components are appended as written. Used for disjointness checks (R4). Reparse points are checked separately.
function Get-CanonicalPath([string]$Path) {
  $full = Get-ConfigBFullPath $Path
  if ($full.StartsWith('\\?\', [StringComparison]::Ordinal)) { $full = $full.Substring(4) }
  $existing = $full; $tail = @()
  while (-not (Test-Path -LiteralPath $existing)) {
    $parent = [IO.Path]::GetDirectoryName($existing)
    if (-not $parent -or $parent -ceq $existing) { break }
    $tail = @([IO.Path]::GetFileName($existing)) + $tail
    $existing = $parent
  }
  $canon = [CfgBLongPath]::Get($existing)
  foreach ($t in $tail) { $canon = Join-Path $canon $t }
  return $canon.TrimEnd('\').ToLowerInvariant()
}
function Test-PathInside([string]$Child, [string]$Parent) {
  return ($Child -ceq $Parent) -or $Child.StartsWith($Parent + '\', [StringComparison]::Ordinal)
}

# Proves that one container ID is the one this run created: a successful inspect, the exact run label, the exact name.
function Test-RunOwnedContainer([string]$Id, [string]$Guid, [string]$ContainerName) {
  if ($Id -cnotmatch '\A[0-9a-f]{64}\z') { return [pscustomobject]@{ ok = $false; why = "not a full container id" } }
  $raw = & docker inspect $Id 2>$null
  if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ ok = $false; why = "inspect failed (exit $LASTEXITCODE)" } }
  try { $o = @(ConvertFrom-Json ($raw -join "`n"))[0] } catch { return [pscustomobject]@{ ok = $false; why = "inspect output unreadable" } }
  $labels = Get-Prop (Get-Prop $o 'Config') 'Labels'
  if ((Get-Prop $o 'Id') -cne $Id) { return [pscustomobject]@{ ok = $false; why = "id mismatch" } }
  if ((Get-Prop $labels 'multiagents.config-b.run') -cne $Guid) { return [pscustomobject]@{ ok = $false; why = "run label mismatch" } }
  if ((Get-Prop $o 'Name') -cne "/$ContainerName") { return [pscustomobject]@{ ok = $false; why = "name mismatch" } }
  return [pscustomobject]@{ ok = $true; why = "" }
}

# Stops and removes ONE owned container, by its verified ID, with bounded attempts. Success only when a state query
# shows it missing (QA3). Never called with an unverified ID.
function Remove-OwnedContainer([string]$Id) {
  $attempts = 0; $stopCode = $null; $rmCode = $null
  for ($i = 1; $i -le 5; $i++) {
    $attempts = $i
    $stopCode = Stop-ConfigBContainer $Id
    $rmCode = $script:ConfigBLastRmExitCode
    $st = Get-ConfigBContainerState $Id
    if (Test-ConfigBGone $st) {
      return [pscustomobject]@{ gone = $true; attempts = $attempts; stop_exit = $stopCode; rm_exit = $rmCode; last_state = $st }
    }
    Start-Sleep -Seconds 2
  }
  return [pscustomobject]@{ gone = $false; attempts = $attempts; stop_exit = $stopCode; rm_exit = $rmCode
    last_state = (Get-ConfigBContainerState $Id) }
}

# Waits until a watcher has written status "watching" and is still running (R1: readiness is liveness too).
function Wait-WatcherReady($Proc, [string]$StatePath) {
  for ($i = 0; $i -lt 150; $i++) {
    if ($Proc.HasExited) { return $false }
    $s = Read-ConfigBState $StatePath
    if ((Get-Prop $s 'status') -ceq 'watching') { return (-not $Proc.HasExited) }
    Start-Sleep -Milliseconds 200
  }
  return $false
}

function Join-ProcessArgs([string[]]$Values) { return (@($Values | ForEach-Object { '"' + $_ + '"' }) -join ' ') }
function Start-WatcherProcess([string]$Script, [string[]]$ArgList, [string]$LogBase) {
  return Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput "$LogBase.log" -RedirectStandardError "$LogBase.err.log" `
    -ArgumentList (Join-ProcessArgs (@("-NoProfile", "-File", (Join-Path $PSScriptRoot $Script)) + $ArgList))
}

# ── 1. Inputs and the gate: nothing is created before this passes ──
if (-not $Name.StartsWith($script:ConfigBContainerPrefix, [StringComparison]::Ordinal)) {
  throw "Name must start with '$($script:ConfigBContainerPrefix)' (config B containers only)."
}
if ($ApprovedCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw "ApprovedCommit must be a full 40-digit lowercase SHA." }
if ($BudgetSeconds -le 0) { throw "No budget: config B refuses to run without a positive budget (design §1.1, 6c)." }
if ([string]::IsNullOrWhiteSpace($Workload)) { throw "Workload is empty." }
$script:RunFull = Get-ConfigBFullPath $RunDir
if (Test-Path -LiteralPath $script:RunFull) { throw "RunDir '$($script:RunFull)' already exists; use a new one." }
# The run folder's parent chain must hold no reparse point, before anything is created (R3).
Assert-NoReparseChain $script:RunFull
$gateFull = Get-ConfigBFullPath $GatePath
Assert-NoReparseChain $gateFull

$runCanon = Get-CanonicalPath $script:RunFull
$gateCanon = Get-CanonicalPath $gateFull
if (Test-PathInside $gateCanon $runCanon) {
  throw "The gate path resolves inside the run folder (the container can write /out). Refused."
}
if ($TrustedGateRoot) {
  Assert-NoReparseChain $TrustedGateRoot
  $rootCanon = Get-CanonicalPath $TrustedGateRoot
  if (-not (Test-PathInside $gateCanon $rootCanon)) { throw "The gate path is not under -TrustedGateRoot. Refused." }
  $gateProvenance = "trusted-root"
} elseif ($TestOnlyGate) {
  $gateProvenance = "test-only"
} else {
  throw "No trusted gate root given. Operational use is blocked until an owner-approved, ACL-checked gate root exists (-TestOnlyGate is for the tests only)."
}
$null = Assert-ConfigBGate -GatePath $gateFull   # throws unless 6b and 7b passed on the current code
Assert-DockerRunning
$null = & docker inspect $Name 2>$null
if ($LASTEXITCODE -eq 0) { throw "A container named '$Name' already exists; refusing to touch it." }

# ── 2. Run folder (exclusive) and the first record ──
New-Item -ItemType Directory -Path $script:RunFull -ErrorAction Stop | Out-Null
$snap = Join-Path $script:RunFull "snapshot"
$out = Join-Path $script:RunFull "out"
$wdState = Join-Path $script:RunFull "watchdog.json"
$owState = Join-Path $script:RunFull "output-watch.json"
$scResult = Join-Path $script:RunFull "self-check.json"
$script:Record = [ordered]@{
  name = $Name; budget_seconds = $BudgetSeconds; budget_source = $BudgetSource; grace_seconds = $script:ConfigBGraceSeconds
  approved_commit = $ApprovedCommit; allowed_folder = $AllowedFolder; gate = $gateFull; gate_provenance = $gateProvenance
  level = 2; config = "B"; started_utc = (Get-ConfigBNowUtc).ToString("o"); outcome = $null
  container_id = $null; unverified_container_ids = @(); cleanup = $null; steps = @()
}
$null = Write-RunRecord
if (-not $script:RecordWritten) { exit 1 }

$guid = [guid]::NewGuid().ToString("N")
$owned = $null          # set ONLY after Test-RunOwnedContainer proves the ID (R2-c)
$teardown = $null
$wd = $null; $ow = $null
$watcherDied = $false
$workloadCode = $null
$abandoned = $false

function Test-WatchersAlive { return ($null -ne $wd) -and ($null -ne $ow) -and (-not $wd.HasExited) -and (-not $ow.HasExited) }

try {
  # ── 3. Snapshot copy ──
  $copyOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-copy.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
    -AllowedFolder $AllowedFolder -SnapshotDir $snap 2>&1
  $copyCode = $LASTEXITCODE
  $script:Record.steps += "snapshot-copy exit=$copyCode :: $((@($copyOut | ForEach-Object { "$_" })) -join ' | ')"
  if ($copyCode -ne 0) { $script:Record.outcome = "snapshot_failed"; throw "snapshot copy failed" }
  New-Item -ItemType Directory -Path $out -ErrorAction Stop | Out-Null

  # ── 4. Held container. The run's own report of an ID is only a candidate. ──
  $runArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $snap -OutDir $out
  $runArgs = @("run", "--label", "multiagents.config-b.run=$guid") + @($runArgs | Select-Object -Skip 1)
  $runOut = & docker @runArgs 2>&1
  $runCode = $LASTEXITCODE
  $reported = (@($runOut | ForEach-Object { "$_" }) | Select-Object -Last 1)
  $reported = if ($reported) { "$reported".Trim() } else { "" }
  $script:Record.steps += "docker run exit=$runCode"

  # Find every container carrying this run's label (exit status checked), and verify each one.
  $found = @(& docker ps -aq --no-trunc --filter "label=multiagents.config-b.run=$guid" 2>$null)
  $findCode = $LASTEXITCODE
  $verified = @(); $rejected = @()
  if ($findCode -ne 0) {
    $script:Record.cleanup = "unknown: label lookup failed (exit $findCode); no container could be checked or removed"
  } else {
    foreach ($c in @($found | ForEach-Object { "$_".Trim() } | Where-Object { $_ })) {
      $v = Test-RunOwnedContainer $c $guid $Name
      if ($v.ok) { $verified += $c } else { $rejected += $c; $script:Record.unverified_container_ids += $c; $script:Record.steps += "label match not verified: $c ($($v.why))" }
    }
  }
  if ($runCode -ne 0 -or $verified.Count -eq 0 -or $verified.Count -gt 1) {
    if ($verified.Count -eq 1) {
      # docker run failed after the container was created. The label proves it is ours: remove it, confirmed.
      $t = Remove-OwnedContainer $verified[0]
      $script:Record.steps += "partial-create cleanup gone=$($t.gone) attempts=$($t.attempts)"
      if (-not $t.gone) {
        # Recovery identity: the ID stays in the record so an operator can find it. Nothing is claimed stopped.
        $script:Record.container_id = $verified[0]
        $script:Record.outcome = "teardown_unconfirmed"; throw "partial container could not be removed"
      }
    }
    if (-not $script:Record.outcome) { $script:Record.outcome = if ($runCode -ne 0) { "container_run_failed" } else { "ownership_unverified" } }
    throw "container not owned by this run (run exit $runCode, verified $($verified.Count))"
  }
  $owned = $verified[0]
  $script:Record.container_id = $owned
  if ($reported -and $reported -cne $owned) {
    # docker reported an ID that is not the verified container. Fail closed: the proven one is removed, nothing else is touched.
    $script:Record.steps += "docker run reported $reported, not the verified $owned"
    $script:Record.outcome = "ownership_unverified"
    throw "docker run reported an ID that is not this run's container"
  }
  $null = Write-RunRecord
  $startedRaw = (& docker inspect -f '{{.State.StartedAt}}' $owned 2>$null | Select-Object -First 1)

  # ── 5. Watchdog: deadline counts from the container's own start (design §1.2) ──
  $wd = Start-WatcherProcess "watchdog.ps1" @("-Container", $owned, "-StatePath", $wdState, "-BudgetSeconds", "$BudgetSeconds",
    "-GraceSeconds", "$($script:ConfigBGraceSeconds)", "-StartedAt", "$startedRaw") (Join-Path $script:RunFull "watchdog")
  if (-not (Wait-WatcherReady $wd $wdState)) { $script:Record.outcome = "watchdog_not_ready"; throw "watchdog not ready" }

  # ── 6. Output watcher ──
  $ow = Start-WatcherProcess "output-watch.ps1" @("-Container", $owned, "-OutDir", $out, "-CapBytes", "$($script:ConfigBOutputCapBytes)",
    "-StatePath", $owState) (Join-Path $script:RunFull "output-watch")
  if (-not (Wait-WatcherReady $ow $owState)) { $script:Record.outcome = "output_watch_not_ready"; throw "output watcher not ready" }

  # ── 7. Self-check, then liveness again (R1): any failure means the workload does not run ──
  $scOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $owned -Workspace $snap -OutDir $out `
    -BudgetSeconds $BudgetSeconds -WatchdogStatePath $wdState -OutputWatchStatePath $owState `
    -RepoDir $RepoDir -ApprovedCommit $ApprovedCommit -AllowedFolder $AllowedFolder -ResultPath $scResult 2>&1
  $scCode = $LASTEXITCODE
  $script:Record.steps += "self-check exit=$scCode"
  if ($scCode -ne 0) { $script:Record.outcome = "self_check_failed"; throw "self-check failed" }
  if (-not (Test-WatchersAlive)) { $script:Record.outcome = "watcher_died_before_workload"; throw "a watcher is not running before the workload" }

  # ── 8. Workload: stdout and stderr go to /out (QA1). Watchers are checked while the job is NotStarted or Running. ──
  # The workload runs in its own process (workload-exec.ps1). Its state is polled, never waited on without a bound.
  # Its stdio goes to files, never to the launcher's stdout: an inherited pipe would keep a caller waiting after the
  # launcher has exited (the orphaned exec would hold the pipe open).
  $exec = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $script:RunFull "workload-exec.out.log") -RedirectStandardError (Join-Path $script:RunFull "workload-exec.err.log") `
    -ArgumentList (Join-ProcessArgs @("-NoProfile", "-File", (Join-Path $PSScriptRoot "workload-exec.ps1"), "-Container", $owned, "-Workload", $Workload))
  while (-not $exec.HasExited) {
    if (-not (Test-WatchersAlive)) { $watcherDied = $true; break }
    Start-Sleep -Milliseconds 500
  }
  if ($watcherDied) {
    $script:Record.steps += "a watcher exited while the workload was running (wd=$($wd.HasExited) ow=$($ow.HasExited))"
    $teardown = Remove-OwnedContainer $owned
    $script:Record.steps += "teardown after watcher death gone=$($teardown.gone) attempts=$($teardown.attempts)"
  }
  # Bounded wait. If the container is not confirmed gone, the exec may still run: do not wait for it (QA3-c).
  $limit = if ($teardown -and -not $teardown.gone) { 15 } else { $BudgetSeconds + $script:ConfigBGraceSeconds + 120 }
  if (-not $exec.WaitForExit($limit * 1000)) {
    $abandoned = $true
    Stop-Process -Id $exec.Id -Force -ErrorAction SilentlyContinue
    $script:Record.steps += "workload exec not finished after $limit s; its process was killed (container not claimed stopped)"
  } else {
    $workloadCode = $exec.ExitCode
    $script:Record.steps += "workload exit=$workloadCode (output in /out/workload.log, not recorded here)"
  }
} catch {
  if (-not $script:Record.outcome) { $script:Record.outcome = "launcher_error" }
  $script:Record.steps += "stopped: $($_.Exception.Message)"
} finally {
  # ── 9. Teardown by verified ID, once, confirmed. ──
  if ($owned -and -not $teardown) {
    $teardown = Remove-OwnedContainer $owned
    $script:Record.steps += "teardown gone=$($teardown.gone) attempts=$($teardown.attempts) stop_exit=$($teardown.stop_exit) rm_exit=$($teardown.rm_exit)"
  }
  $script:Record.teardown_confirmed = if ($teardown) { [bool]$teardown.gone } else { $null }
  # Watchers exit only after the container is gone. If it is not confirmed gone they keep retrying, and we do not wait.
  if (-not $owned -or ($teardown -and $teardown.gone)) {
    foreach ($p in @($wd, $ow)) { if ($p) { [void]$p.WaitForExit(60000) } }
  }
  $wdFinal = Read-ConfigBState $wdState
  $owFinal = Read-ConfigBState $owState
  $script:Record.watchdog = [ordered]@{ status = (Get-Prop $wdFinal 'status'); exit_code = $(if ($wd -and $wd.HasExited) { $wd.ExitCode } else { $null }) }
  $script:Record.output_watch = [ordered]@{ status = (Get-Prop $owFinal 'status'); exit_code = $(if ($ow -and $ow.HasExited) { $ow.ExitCode } else { $null }) }
  $script:Record.watcher_exited_during_workload = $watcherDied
  $script:Record.workload_abandoned = $abandoned

  # ── 10. Outcome. Specific stops are checked before the generic watcher outcome. ──
  $snapAfterCode = $null
  if ($owned -and $teardown -and $teardown.gone) {
    $null = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-check.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
      -AllowedFolder $AllowedFolder -SnapshotDir $snap 2>&1
    $snapAfterCode = $LASTEXITCODE
    $script:Record.steps += "snapshot after run exit=$snapAfterCode"
  }
  if ($owned -and -not ($teardown -and $teardown.gone)) { $script:Record.outcome = "teardown_unconfirmed" }
  elseif (-not $script:Record.outcome) {
    if ($script:Record.watchdog.status -ceq 'timeout') { $script:Record.outcome = "timeout" }
    elseif ($script:Record.output_watch.status -ceq 'output_limit_exceeded') { $script:Record.outcome = "output_limit_exceeded" }
    elseif ($watcherDied) { $script:Record.outcome = "watcher_died" }
    elseif ($abandoned) { $script:Record.outcome = "workload_abandoned" }
    elseif (-not ($script:Record.watchdog.status -ceq 'exited' -and $script:Record.watchdog.exit_code -eq 0 -and
                  $script:Record.output_watch.status -ceq 'exited' -and $script:Record.output_watch.exit_code -eq 0)) { $script:Record.outcome = "watcher_not_clean" }
    elseif ($snapAfterCode -ne 0) { $script:Record.outcome = "snapshot_changed" }
    elseif ($workloadCode -eq 0) { $script:Record.outcome = "ok" }
    else { $script:Record.outcome = "workload_failed" }
  }
  $script:Record.ended_utc = (Get-ConfigBNowUtc).ToString("o")
  $null = Write-RunRecord
}

if (-not $script:RecordWritten) { Write-Host "config B run: outcome=$($script:Record.outcome) BUT the run record was not written"; exit 1 }
Write-Host "config B run: outcome=$($script:Record.outcome) record=$(Join-Path $script:RunFull 'run.json')"
if ($script:Record.outcome -ceq "ok") { exit 0 } else { exit 1 }
