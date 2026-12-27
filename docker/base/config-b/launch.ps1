<#
.SYNOPSIS
  Config B launcher (design §3.2 order, §4). Runs ONE command in a config B container, fail closed.
.DESCRIPTION
  Order (each step stops the run unless it passes):
    1. Refuse (no folder is created) unless every input is valid and the first-use gate is open (design §3.4).
       The gate path must not be a reparse point chain and must not be inside the run folder (R4).
    2. Create the run folder exclusively (New-Item; fails if it exists) and write run.json (R5).
    3. Copy the approved folder into the snapshot folder (snapshot-copy.ps1, raw blob bytes).
    4. Create a HELD container (sleep infinity) with label multiagents.config-b.run=<guid>. Every later docker
       command uses its container ID, never the name (R2). Ownership is proven by that ID and label.
    5. Start the watchdog with StartedAt = the container's own start time (design §1.2). Wait for its first state.
    6. Start the output watcher (10 GB cap). Wait for its first state.
    7. Run self-check.ps1 (host, probe, 4b, 6a/6c/7a). Any failure: the workload does not run.
    8. Run the workload (docker exec, as a job). Its stdout and stderr go to /out/workload.log, not to the host (QA1).
       While it runs, both watchers must stay alive; if one exits, the container is stopped (R1, QA2).
    9. Teardown: stop and remove the container by ID, bounded retries, confirmed by docker inspect = missing (QA3).
   10. Success only if: teardown confirmed, both watchers exited with code 0 in status "exited", the snapshot still
       matches the approved tree after the run (R3, host-side change), and the workload exited 0.
  Any failure after the run folder exists is recorded in run.json. A failure to write run.json exits nonzero (R5).
  Exit 0 = outcome ok. Any other exit code = not ok.
#>
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$RepoDir,
  [Parameter(Mandatory)][string]$ApprovedCommit,
  [Parameter(Mandatory)][string]$AllowedFolder,
  [Parameter(Mandatory)][int]$BudgetSeconds,
  [Parameter(Mandatory)][ValidateSet('stopgap-test')][string]$BudgetSource,
  [Parameter(Mandatory)][string]$GatePath,
  [Parameter(Mandatory)][string]$RunDir,
  [Parameter(Mandatory)][string]$Workload
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")
. (Join-Path $PSScriptRoot "snapshot.ps1")

$script:RunFull = $null
$script:RecordWritten = $true

# Writes run.json. A failure is never silent: it is reported on stderr and the process exits nonzero (R5).
function Write-RunRecord($Record) {
  try {
    $Record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunFull "run.json") -Encoding UTF8 -ErrorAction Stop
    return $true
  } catch {
    [Console]::Error.WriteLine("RUN RECORD NOT WRITTEN: $($_.Exception.Message)")
    $script:RecordWritten = $false
    return $false
  }
}

# Stops and removes ONE container, by its ID, with a bounded number of attempts. Success only when docker inspect
# reports it missing (QA3). A container that stays is reported as not gone; nothing else is touched.
function Remove-OwnedContainer([string]$Id) {
  $attempts = 0
  $stopCode = $null; $rmCode = $null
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

function Start-WatcherProcess([string]$Script, [string[]]$ArgList, [string]$LogBase) {
  return Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput "$LogBase.log" -RedirectStandardError "$LogBase.err.log" `
    -ArgumentList (Join-ProcessArgs (@("-NoProfile", "-File", (Join-Path $PSScriptRoot $Script)) + $ArgList))
}
function Join-ProcessArgs([string[]]$Values) { return (@($Values | ForEach-Object { '"' + $_ + '"' }) -join ' ') }

# ── 1. Inputs and the gate: nothing is created before this passes ──
if (-not $Name.StartsWith($script:ConfigBContainerPrefix, [StringComparison]::Ordinal)) {
  throw "Name must start with '$($script:ConfigBContainerPrefix)' (config B containers only)."
}
if ($ApprovedCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw "ApprovedCommit must be a full 40-digit lowercase SHA." }
if ($BudgetSeconds -le 0) { throw "No budget: config B refuses to run without a positive budget (design §1.1, 6c)." }
if ([string]::IsNullOrWhiteSpace($Workload)) { throw "Workload is empty." }
$script:RunFull = Get-ConfigBFullPath $RunDir
if (Test-Path -LiteralPath $script:RunFull) { throw "RunDir '$($script:RunFull)' already exists; use a new one." }
$gateFull = Get-ConfigBFullPath $GatePath
Assert-NoReparseChain $gateFull
$gateNorm = $gateFull.TrimEnd('\').ToLowerInvariant()
$runNorm = $script:RunFull.TrimEnd('\').ToLowerInvariant()
if ($gateNorm -ceq $runNorm -or $gateNorm.StartsWith($runNorm + '\', [StringComparison]::Ordinal)) {
  throw "The gate path '$gateFull' is inside the run folder (the container can write /out). Refused."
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
$record = [ordered]@{
  name = $Name; budget_seconds = $BudgetSeconds; budget_source = $BudgetSource; grace_seconds = $script:ConfigBGraceSeconds
  approved_commit = $ApprovedCommit; allowed_folder = $AllowedFolder; gate = $gateFull; level = 2; config = "B"
  started_utc = (Get-ConfigBNowUtc).ToString("o"); outcome = $null; container_id = $null; steps = @()
}
$null = Write-RunRecord $record
if (-not $script:RecordWritten) { exit 1 }

$owned = $null          # the ID of the container this run created; set only after docker run proves it
$teardown = $null
$wd = $null; $ow = $null
$watcherDied = $false
$workloadCode = $null

try {
  # ── 3. Snapshot copy ──
  $copyOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-copy.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
    -AllowedFolder $AllowedFolder -SnapshotDir $snap 2>&1
  $copyCode = $LASTEXITCODE
  $record.steps += "snapshot-copy exit=$copyCode :: $((@($copyOut | ForEach-Object { "$_" })) -join ' | ')"
  if ($copyCode -ne 0) { $record.outcome = "snapshot_failed"; throw "snapshot copy failed" }
  New-Item -ItemType Directory -Path $out -ErrorAction Stop | Out-Null

  # ── 4. Held container, with a per-run label, created by name (exclusive: docker refuses a taken name) ──
  $guid = [guid]::NewGuid().ToString("N")
  $runArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $snap -OutDir $out
  $runArgs = @("run", "--label", "multiagents.config-b.run=$guid") + @($runArgs | Select-Object -Skip 1)
  $runOut = & docker @runArgs 2>&1
  $runCode = $LASTEXITCODE
  $idLine = (@($runOut | ForEach-Object { "$_" }) | Select-Object -Last 1)
  if ($runCode -ne 0 -or $idLine -cnotmatch '\A[0-9a-f]{64}\z') {
    # docker run may have created the container and then failed (R2). Remove only what carries OUR label.
    $ours = @(& docker ps -aq --no-trunc --filter "label=multiagents.config-b.run=$guid" 2>$null | Where-Object { $_ })
    foreach ($x in $ours) { $t = Remove-OwnedContainer $x; $record.steps += "partial-create cleanup $x gone=$($t.gone)"; if (-not $t.gone) { $teardown = $t } }
    $record.outcome = "container_run_failed"
    throw "docker run did not return a container id (exit $runCode)"
  }
  $owned = $idLine
  $record.container_id = $owned
  $null = Write-RunRecord $record
  # Prove ownership of this ID before anything else touches it.
  # The labels are read as a whole map (no quotes in the template: PowerShell would drop them) and matched on the run GUID.
  $labels = (& docker inspect -f '{{.Config.Labels}}' $owned 2>$null | Out-String)
  $nameNow = (& docker inspect -f '{{.Name}}' $owned 2>$null | Out-String)
  if (-not $labels.Contains("multiagents.config-b.run:$guid") -or $nameNow.Trim() -cne "/$Name") {
    $record.outcome = "ownership_mismatch"; throw "container $owned is not the one this run created"
  }
  $startedRaw = (& docker inspect -f '{{.State.StartedAt}}' $owned 2>$null | Select-Object -First 1)

  # ── 5. Watchdog: deadline counts from the container's own start (design §1.2) ──
  $wd = Start-WatcherProcess "watchdog.ps1" @("-Container", $owned, "-StatePath", $wdState, "-BudgetSeconds", "$BudgetSeconds",
    "-GraceSeconds", "$($script:ConfigBGraceSeconds)", "-StartedAt", "$startedRaw") (Join-Path $script:RunFull "watchdog")
  if (-not (Wait-WatcherReady $wd $wdState)) { $record.outcome = "watchdog_not_ready"; throw "watchdog not ready" }

  # ── 6. Output watcher ──
  $ow = Start-WatcherProcess "output-watch.ps1" @("-Container", $owned, "-OutDir", $out, "-CapBytes", "$($script:ConfigBOutputCapBytes)",
    "-StatePath", $owState) (Join-Path $script:RunFull "output-watch")
  if (-not (Wait-WatcherReady $ow $owState)) { $record.outcome = "output_watch_not_ready"; throw "output watcher not ready" }

  # ── 7. Self-check: any failure means the workload does not run ──
  $scOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $owned -Workspace $snap -OutDir $out `
    -BudgetSeconds $BudgetSeconds -WatchdogStatePath $wdState -OutputWatchStatePath $owState `
    -RepoDir $RepoDir -ApprovedCommit $ApprovedCommit -AllowedFolder $AllowedFolder -ResultPath $scResult 2>&1
  $scCode = $LASTEXITCODE
  $record.steps += "self-check exit=$scCode"
  if ($scCode -ne 0) { $record.outcome = "self_check_failed"; throw "self-check failed" }

  # ── 8. Workload: stdout and stderr go to /out (QA1). Watchers must stay alive while it runs (R1, QA2). ──
  $job = Start-Job -ArgumentList $owned, $Workload -ScriptBlock {
    param($id, $wl)
    & docker exec $id /bin/sh -c 'sh -c "$1" > /out/workload.log 2>&1' sh $wl *> $null
    $LASTEXITCODE
  }
  while ($job.State -eq 'Running') {
    if ($wd.HasExited -or $ow.HasExited) { $watcherDied = $true; break }
    Start-Sleep -Milliseconds 500
  }
  if ($watcherDied) {
    # A watcher is gone while the workload runs: stop the container now (the exec ends with it), then record it.
    $record.steps += "a watcher exited during the workload (wd=$($wd.HasExited) ow=$($ow.HasExited))"
    $teardown = Remove-OwnedContainer $owned
    $record.steps += "teardown after watcher death gone=$($teardown.gone) attempts=$($teardown.attempts)"
  }
  $jobOut = @(Receive-Job -Job $job -Wait -AutoRemoveJob -ErrorAction SilentlyContinue)
  $workloadCode = if ($jobOut.Count -gt 0) { [int]($jobOut | Select-Object -Last 1) } else { $null }
  $record.steps += "workload exit=$workloadCode (output in /out/workload.log, not recorded here)"
} catch {
  if (-not $record.outcome) { $record.outcome = "launcher_error" }
  $record.steps += "stopped: $($_.Exception.Message)"
} finally {
  # ── 9. Teardown by ID, confirmed. Runs on every path after the container exists (once; see the watcher-death path). ──
  if ($owned -and -not $teardown) {
    $teardown = Remove-OwnedContainer $owned
    $record.steps += "teardown gone=$($teardown.gone) attempts=$($teardown.attempts) stop_exit=$($teardown.stop_exit) rm_exit=$($teardown.rm_exit)"
  }
  $record.teardown_confirmed = if ($teardown) { [bool]$teardown.gone } else { $null }
  foreach ($p in @($wd, $ow)) { if ($p) { [void]$p.WaitForExit(60000) } }
  $wdFinal = Read-ConfigBState $wdState
  $owFinal = Read-ConfigBState $owState
  $record.watchdog = [ordered]@{ status = (Get-Prop $wdFinal 'status'); exit_code = $(if ($wd -and $wd.HasExited) { $wd.ExitCode } else { $null }) }
  $record.output_watch = [ordered]@{ status = (Get-Prop $owFinal 'status'); exit_code = $(if ($ow -and $ow.HasExited) { $ow.ExitCode } else { $null }) }
  $record.watcher_exited_during_workload = $watcherDied

  # ── 10. Decide the outcome. Success needs every condition below. ──
  $snapAfterCode = $null
  if ($owned -and $teardown -and $teardown.gone) {
    $null = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-check.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
      -AllowedFolder $AllowedFolder -SnapshotDir $snap 2>&1
    $snapAfterCode = $LASTEXITCODE
    $record.steps += "snapshot after run exit=$snapAfterCode"
  }
  if (-not $record.outcome) {
    # Specific stops first (a legitimate stop makes its watcher exit, which the loop would otherwise see as a death).
    if ($owned -and -not ($teardown -and $teardown.gone)) { $record.outcome = "teardown_unconfirmed" }
    elseif ($record.watchdog.status -ceq 'timeout') { $record.outcome = "timeout" }
    elseif ($record.output_watch.status -ceq 'output_limit_exceeded') { $record.outcome = "output_limit_exceeded" }
    elseif ($watcherDied) { $record.outcome = "watcher_died" }
    elseif (-not ($record.watchdog.status -ceq 'exited' -and $record.watchdog.exit_code -eq 0 -and
                  $record.output_watch.status -ceq 'exited' -and $record.output_watch.exit_code -eq 0)) { $record.outcome = "watcher_not_clean" }
    elseif ($snapAfterCode -ne 0) { $record.outcome = "snapshot_changed" }
    elseif ($workloadCode -eq 0) { $record.outcome = "ok" }
    else { $record.outcome = "workload_failed" }
  } elseif ($owned -and -not ($teardown -and $teardown.gone)) {
    $record.outcome = "teardown_unconfirmed"   # an unconfirmed teardown always wins
  }
  $record.ended_utc = (Get-ConfigBNowUtc).ToString("o")
  $null = Write-RunRecord $record
}

if (-not $script:RecordWritten) { Write-Host "config B run: outcome=$($record.outcome) BUT the run record was not written"; exit 1 }
Write-Host "config B run: outcome=$($record.outcome) record=$(Join-Path $script:RunFull 'run.json')"
if ($record.outcome -ceq "ok") { exit 0 } else { exit 1 }
