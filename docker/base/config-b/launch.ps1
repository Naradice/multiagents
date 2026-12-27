<#
.SYNOPSIS
  Config B launcher (design §3.2 order, §4). Runs ONE command in a config B container, fail closed.
.DESCRIPTION
  Order (each step stops the run unless it passes):
    1. Refuse unless every input is valid and the first-use gate is open (Assert-ConfigBGate, design §3.4).
    2. Copy the approved folder into a new snapshot folder (snapshot-copy.ps1, raw blob bytes).
    3. Create a HELD container (sleep infinity) with the config B arguments. The watchdog cannot start before it.
    4. Start the watchdog (deadline = start + budget + grace) and wait for its first state.
    5. Start the output watcher (10 GB cap) and wait for its first state.
    6. Run self-check.ps1 (host, probe, 4b, 6a/6c/7a). Any failure: do not run the workload.
    7. Run the workload with docker exec. The workload must write its output under /out.
    8. Stop and remove the held container (only the one this script created). Record the outcome.
  The budget, the approved commit, the repo, the folder and the gate path are explicit parameters. No default is
  used to stand in for an approval. -BudgetSource accepts only 'stopgap-test' for now (the scheduler's budget
  record does not exist yet; design §1.1, budget design §2).
  The gate path must not be inside /out, the only writable mount of the container.
  Exit 0 = workload exited 0 and nothing tripped. Any other exit code is a refusal or a recorded failure.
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

function Save-RunRecord($Record) {
  $Record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:RunFull "run.json") -Encoding UTF8
}
# Quotes every argument for Start-Process (PowerShell 7 joins an array with spaces and does not quote).
function Join-ProcessArgs([string[]]$Values) { return (@($Values | ForEach-Object { '"' + $_ + '"' }) -join ' ') }

# ── 1. Inputs and the gate ──
if (-not $Name.StartsWith($script:ConfigBContainerPrefix, [StringComparison]::Ordinal)) {
  throw "Name must start with '$($script:ConfigBContainerPrefix)' (config B containers only)."
}
if ($ApprovedCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw "ApprovedCommit must be a full 40-digit lowercase SHA." }
if ($BudgetSeconds -le 0) { throw "No budget: config B refuses to run without a positive budget (design §1.1, 6c)." }
if ([string]::IsNullOrWhiteSpace($Workload)) { throw "Workload is empty." }
$script:RunFull = Get-ConfigBFullPath $RunDir
if (Test-Path -LiteralPath $script:RunFull) { throw "RunDir '$($script:RunFull)' already exists; use a new one." }
$gateFull = Get-ConfigBFullPath $GatePath
$null = Assert-ConfigBGate -GatePath $gateFull   # throws unless 6b and 7b passed on the current code
Assert-DockerRunning
$null = & docker inspect $Name 2>$null
if ($LASTEXITCODE -eq 0) { throw "A container named '$Name' already exists; refusing to touch it." }

$snap = Join-Path $script:RunFull "snapshot"
$out = Join-Path $script:RunFull "out"
$wdState = Join-Path $script:RunFull "watchdog.json"
$owState = Join-Path $script:RunFull "output-watch.json"
$scResult = Join-Path $script:RunFull "self-check.json"
$gateInOut = (($gateFull + '\').StartsWith((Get-ConfigBFullPath $out).TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))
if ($gateInOut) { throw "The gate path '$gateFull' is inside /out, which the container can write. Refused." }

New-Item -ItemType Directory -Path $script:RunFull | Out-Null
New-Item -ItemType Directory -Path $out | Out-Null
$record = [ordered]@{
  name = $Name; budget_seconds = $BudgetSeconds; budget_source = $BudgetSource; grace_seconds = $script:ConfigBGraceSeconds
  approved_commit = $ApprovedCommit; allowed_folder = $AllowedFolder; gate = $gateFull; level = 2; config = "B"
  started_utc = (Get-ConfigBNowUtc).ToString("o"); outcome = $null; steps = @()
}
Save-RunRecord $record

$created = $false
$wd = $null; $ow = $null; $workloadCode = $null
try {
  # ── 2. Snapshot copy ──
  $copyOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-copy.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
    -AllowedFolder $AllowedFolder -SnapshotDir $snap 2>&1
  $copyCode = $LASTEXITCODE
  $record.steps += "snapshot-copy exit=$copyCode :: $((@($copyOut | ForEach-Object { "$_" })) -join ' | ')"
  if ($copyCode -ne 0) { $record.outcome = "snapshot_failed"; throw "snapshot copy failed" }

  # ── 3. Held container ──
  $runArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $snap -OutDir $out
  $runOut = & docker @runArgs 2>&1
  if ($LASTEXITCODE -ne 0) { $record.outcome = "container_failed"; $record.steps += "docker run failed: $runOut"; throw "docker run failed" }
  $created = $true

  # ── 4. Watchdog: first state must be written before anything else ──
  $wdLog = Join-Path $script:RunFull "watchdog.log"
  $wd = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden -RedirectStandardOutput $wdLog -RedirectStandardError "$wdLog.err" `
    -ArgumentList (Join-ProcessArgs @("-NoProfile", "-File", (Join-Path $PSScriptRoot "watchdog.ps1"), "-Container", $Name,
      "-StatePath", $wdState, "-BudgetSeconds", "$BudgetSeconds", "-GraceSeconds", "$($script:ConfigBGraceSeconds)"))
  $wdReady = $false
  for ($i = 0; $i -lt 150 -and -not $wdReady; $i++) {
    $s = Read-ConfigBState $wdState
    if ((Get-Prop $s 'status') -ceq 'watching') { $wdReady = $true } else { Start-Sleep -Milliseconds 200 }
  }
  if (-not $wdReady) { $record.outcome = "watchdog_not_ready"; throw "watchdog not ready" }

  # ── 5. Output watcher ──
  $owLog = Join-Path $script:RunFull "output-watch.log"
  $ow = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden -RedirectStandardOutput $owLog -RedirectStandardError "$owLog.err" `
    -ArgumentList (Join-ProcessArgs @("-NoProfile", "-File", (Join-Path $PSScriptRoot "output-watch.ps1"), "-Container", $Name,
      "-OutDir", $out, "-CapBytes", "$($script:ConfigBOutputCapBytes)", "-StatePath", $owState))
  $owReady = $false
  for ($i = 0; $i -lt 150 -and -not $owReady; $i++) {
    $s = Read-ConfigBState $owState
    if ((Get-Prop $s 'status') -ceq 'watching') { $owReady = $true } else { Start-Sleep -Milliseconds 200 }
  }
  if (-not $owReady) { $record.outcome = "output_watch_not_ready"; throw "output watcher not ready" }

  # ── 6. Self-check: any failure means the workload does not run ──
  $scOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "self-check.ps1") -Container $Name -Workspace $snap -OutDir $out `
    -BudgetSeconds $BudgetSeconds -WatchdogStatePath $wdState -OutputWatchStatePath $owState `
    -RepoDir $RepoDir -ApprovedCommit $ApprovedCommit -AllowedFolder $AllowedFolder -ResultPath $scResult 2>&1
  $scCode = $LASTEXITCODE
  $record.steps += "self-check exit=$scCode"
  if ($scCode -ne 0) { $record.outcome = "self_check_failed"; throw "self-check failed" }

  # ── 7. Workload (its output goes under /out, which is the only writable mount) ──
  $wlOut = & docker exec $Name /bin/sh -c $Workload 2>&1
  $workloadCode = $LASTEXITCODE
  $record.steps += "workload exit=$workloadCode :: $((@($wlOut | ForEach-Object { "$_" })) -join ' | ')"
} catch {
  # Any stop above is a recorded refusal (outcome set before the throw); anything else is a launcher error.
  if (-not $record.outcome) { $record.outcome = "launcher_error" }
  $record.steps += "stopped: $($_.Exception.Message)"
} finally {
  # ── 8. Teardown: stop the held container only if this script created it; then let the watchers finish ──
  if ($created) {
    $stopCode = Stop-ConfigBContainer $Name
    $record.steps += "teardown stop exit=$stopCode rm exit=$($script:ConfigBLastRmExitCode)"
  }
  foreach ($p in @($wd, $ow)) { if ($p) { [void]$p.WaitForExit(60000) } }
  $wdFinal = Read-ConfigBState $wdState
  $owFinal = Read-ConfigBState $owState
  $record.watchdog_status = Get-Prop $wdFinal 'status'
  $record.output_watch_status = Get-Prop $owFinal 'status'
  $record.ended_utc = (Get-ConfigBNowUtc).ToString("o")
  if (-not $record.outcome) {
    if ($record.watchdog_status -ceq 'timeout') { $record.outcome = "timeout" }
    elseif ($record.output_watch_status -ceq 'output_limit_exceeded') { $record.outcome = "output_limit_exceeded" }
    elseif ($workloadCode -eq 0) { $record.outcome = "ok" }
    else { $record.outcome = "workload_failed" }
  }
  Save-RunRecord $record
}
Write-Host "config B run: outcome=$($record.outcome) record=$(Join-Path $script:RunFull 'run.json')"
if ($record.outcome -ceq "ok") { exit 0 } else { exit 1 }
