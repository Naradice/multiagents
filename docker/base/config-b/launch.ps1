<#
.SYNOPSIS
  Config B launcher (design §3.2 order, §4). Runs ONE command in a config B container, fail closed.
.DESCRIPTION
  Order (each step stops the run unless it passes):
    1. Refuse (no folder created) unless every input is valid, the gate is open, and the gate path is provably
       outside the run folder (canonical identity, reparse chain checked).
         operational (no -TestOnlyGate): the gate is the one in the fixed root (gate-root.ps1), which only administrators
           can write; the budget comes from Study Manager. The gate path, the Study Manager address and the claim folder
           cannot be given, and -ImageId must be. Recorded as gate_provenance "operational". Refused when elevated.
         test (-TestOnlyGate): -GatePath is given; the budget is -BudgetSeconds (stopgap-test) or a Study Manager that the
           test names. Recorded as "test-only".
       Both: refuse while any container of an earlier config B run exists on this PC, in any state, or if docker cannot
       tell. It is never removed here (README, "A container left over from an earlier run").
    2. Refuse if the run folder's parent chain has a reparse point; create the run folder exclusively; write run.json.
    3. Copy the approved folder into the snapshot folder (snapshot-copy.ps1, raw blob bytes), then lock it until the
       check after the run (snapshot-lock.ps1). The self-check compares the locked content with the commit. Then claim
       the budget: its number cannot be used again, whatever happens to this run.
    4. Record the run label, then create a HELD container (sleep infinity) with label multiagents.config-b.run=<guid>. The container becomes
       OWNED only after an inspect proves its ID, exact label and exact name (R2-c). Until then it is a candidate;
       a candidate is never stopped or removed. Owned IDs are used for every later docker call.
    5. Start the watchdog with StartedAt = the container's own start time (design §1.2). Wait for its first state.
    6. Start the output watcher (10 GB cap). Wait for its first state.
    7. Self-check (any failure: the workload does not run). Then check both watchers are alive (R1).
    8. Workload in its own process; stdout and stderr go to /out/workload.log. Both watchers are checked while it runs.
       A death stops the container at once. The launcher also has its own deadline (the watchdog's plus
       $OverallSlackSeconds), for a watcher that is alive but stuck.
    9. Teardown by ID: bounded retries, confirmed by a state query showing missing. If not confirmed, the outcome
       is teardown_unconfirmed and the container is NOT claimed stopped (the watchers keep retrying).
   10. Success only if: teardown confirmed, both watchers exited with code 0 in status exited, snapshot unchanged
       after the run, workload exit 0.
  Every docker call and child process has a time limit (process.ps1). A timeout is recorded as unknown, never as stopped.
  run.json is written at every stage. A failed write exits nonzero. Exit 0 = outcome ok.
#>
param(
  [Parameter(Mandatory)][string]$Name,
  [Parameter(Mandatory)][string]$RepoDir,
  [Parameter(Mandatory)][string]$ApprovedCommit,
  [Parameter(Mandatory)][string]$AllowedFolder,
  [Parameter(Mandatory)][ValidateSet('study-manager', 'stopgap-test')][string]$BudgetSource,
  # study-manager: the run_budgets row, and the experiment and delegation it must belong to.
  [long]$BudgetId,
  [long]$ExperimentId,
  [long]$DelegationId,
  # Tests only (each one is refused without -TestOnlyGate).
  [switch]$TestOnlyGate,
  [string]$GatePath,
  [int]$BudgetSeconds,          # stopgap-test only
  [string]$StudyManagerUrl,
  [string]$BudgetLedgerDir,
  [Parameter(Mandatory)][string]$RunDir,
  [Parameter(Mandatory)][string]$Workload,
  # A local image ID (build-image.ps1). Required for an operational run. In a test, without it the image is lib.ps1's $ConfigBImage.
  [string]$ImageId
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")
. (Join-Path $PSScriptRoot "snapshot.ps1")
. (Join-Path $PSScriptRoot "process.ps1")
. (Join-Path $PSScriptRoot "gate-root.ps1")
. (Join-Path $PSScriptRoot "budget.ps1")
. (Join-Path $PSScriptRoot "snapshot-lock.ps1")

# Time limits of the launcher's own steps (not of the workload: that is the budget).
$RunTimeoutSeconds = 120        # docker run
$TeardownTimeoutSeconds = 120   # all stop / rm / state-query attempts of one teardown together (each call gets what is left)
$StepTimeoutSeconds = 1800      # snapshot copy, self-check, snapshot re-check (each reads the whole snapshot)
$OverallSlackSeconds = 60       # after the watchdog's own deadline, before the launcher takes over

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
  $raw = Invoke-BoundedDocker @("inspect", $Id)
  if ($raw.ExitCode -ne 0) { return [pscustomobject]@{ ok = $false; why = "inspect failed ($(Get-ExitText $raw))" } }
  try { $o = @(ConvertFrom-Json $raw.Out)[0] } catch { return [pscustomobject]@{ ok = $false; why = "inspect output unreadable" } }
  $labels = Get-Prop (Get-Prop $o 'Config') 'Labels'
  if ((Get-Prop $o 'Id') -cne $Id) { return [pscustomobject]@{ ok = $false; why = "id mismatch" } }
  if ((Get-Prop $labels 'multiagents.config-b.run') -cne $Guid) { return [pscustomobject]@{ ok = $false; why = "run label mismatch" } }
  if ((Get-Prop $o 'Name') -cne "/$ContainerName") { return [pscustomobject]@{ ok = $false; why = "name mismatch" } }
  return [pscustomobject]@{ ok = $true; why = "" }
}

function Get-ExitText($Result) {
  if ($Result.TimedOut) { return "timeout" }
  if ($null -eq $Result.ExitCode) { return "not started" }
  return "exit $($Result.ExitCode)"
}

# Stops and removes ONE owned container, by its verified ID, with bounded attempts and one time limit for all of them.
# Success only when a state query shows it missing (QA3); a call that timed out proves nothing. Never called with an
# unverified ID. The caller writes the ID to run.json first, so it survives whatever happens here.
function Remove-OwnedContainer([string]$Id) {
  $r = [pscustomobject]@{ gone = $false; attempts = 0; stop = $null; rm = $null; last_state = $null; seconds = 0 }
  # [double] below: with an int argument PowerShell picks the int overload and rounds the seconds.
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $left = { [Math]::Max([double]0, $TeardownTimeoutSeconds - $clock.Elapsed.TotalSeconds) }
  $call = { param($a) Invoke-BoundedDocker $a ([Math]::Min([double]30, (& $left))) }
  while ($r.attempts -lt 5 -and (& $left) -gt 0) {
    $r.attempts++
    $r.stop = Get-ExitText (& $call @("stop", "-t", "$($script:ConfigBStopTimeoutSeconds)", $Id))
    $r.rm = Get-ExitText (& $call @("rm", $Id))
    $q = & $call @("inspect", "-f", "{{.State.Running}}", $Id)
    $r.last_state = if ($null -eq $q.ExitCode) { "unknown ($(Get-ExitText $q))" }
      else { ConvertTo-ConfigBContainerState -ExitCode $q.ExitCode -Text "$($q.Out)$($q.Err)" }
    $r.seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
    if (Test-ConfigBGone $r.last_state) { $r.gone = $true; return $r }
    Start-Sleep -Milliseconds ([int](1000 * [Math]::Min([double]2, (& $left))))
  }
  return $r
}
function Format-Teardown($T) { return "gone=$($T.gone) attempts=$($T.attempts) stop=($($T.stop)) rm=($($T.rm)) last_state=$($T.last_state) seconds=$($T.seconds)" }

# Runs one of this folder's scripts as a child process, bounded.
function Invoke-ChildScript([string]$Script, [string[]]$ArgList, [double]$TimeoutSeconds = $StepTimeoutSeconds) {
  return Invoke-Bounded "pwsh" (@("-NoProfile", "-File", (Join-Path $PSScriptRoot $Script)) + $ArgList) $TimeoutSeconds
}

# The launcher's own deadline, once the container exists. Past it the run stops here and the workload is not started.
function Get-DeadlineSeconds { return ($deadline - (Get-ConfigBNowUtc)).TotalSeconds }
function Assert-BeforeDeadline([string]$Step, [bool]$Reached = $false) {
  if ($Reached -or (Get-DeadlineSeconds) -le 0) {
    $script:Record.outcome = "launcher_deadline"
    throw "the launcher's own deadline passed during: $Step; the workload was not started"
  }
}

# A watcher's last state for the record. An unreadable file must not prevent the final record.
function Read-FinalState([string]$Path) { try { return Read-ConfigBState $Path } catch { return $null } }

# Waits until a watcher has written status "watching" and is still running (R1: readiness is liveness too).
function Wait-WatcherReady($Proc, [string]$StatePath) {
  for ($i = 0; $i -lt 150 -and (Get-DeadlineSeconds) -gt 0; $i++) {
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

# ── 1. Inputs and the gate: nothing is created before this passes ──
if (-not $Name.StartsWith($script:ConfigBContainerPrefix, [StringComparison]::Ordinal)) {
  throw "Name must start with '$($script:ConfigBContainerPrefix)' (config B containers only)."
}
if ($ApprovedCommit -cnotmatch '\A[0-9a-f]{40}\z') { throw "ApprovedCommit must be a full 40-digit lowercase SHA." }
$boundNames = @($PSBoundParameters.Keys)
if ($TestOnlyGate) {
  if (-not $GatePath) { throw "-TestOnlyGate needs -GatePath." }
} else {
  $testOnly = @('GatePath', 'BudgetSeconds', 'StudyManagerUrl', 'BudgetLedgerDir' | Where-Object { $boundNames -ccontains $_ })
  if ($BudgetSource -cne 'study-manager') { $testOnly += "BudgetSource $BudgetSource" }
  if ($testOnly.Count -gt 0) { throw "Only for tests (with -TestOnlyGate): $($testOnly -join ', '). An operational run uses the fixed gate folder and a Study Manager budget." }
  if (Test-ConfigBElevated) { throw "Operational use is refused in an elevated process: it could write the gate it relies on." }
}
$useStudyManager = $BudgetSource -ceq 'study-manager'
if ($useStudyManager) {
  if ($boundNames -ccontains 'BudgetSeconds') { throw "-BudgetSeconds is not accepted with a Study Manager budget: the seconds come from the record." }
  if ($BudgetId -le 0 -or $ExperimentId -le 0 -or $DelegationId -le 0) { throw "No budget: a Study Manager budget needs -BudgetId, -ExperimentId and -DelegationId." }
  if ($TestOnlyGate -and -not ($StudyManagerUrl -and $BudgetLedgerDir)) { throw "A test with a Study Manager budget needs -StudyManagerUrl and -BudgetLedgerDir (never the real ones)." }
  if ($TestOnlyGate -and $StudyManagerUrl -match ':0*8100/?\s*\z') { throw "A test must not use the real Study Manager (port 8100): its budgets are for operational runs." }
} else {
  if ($BudgetSeconds -le 0) { throw "No budget: config B refuses to run without a positive budget (design §1.1, 6c)." }
  if ($BudgetId -or $ExperimentId -or $DelegationId -or $StudyManagerUrl -or $BudgetLedgerDir) { throw "A stopgap-test budget takes only -BudgetSeconds." }
}
if ([string]::IsNullOrWhiteSpace($Workload)) { throw "Workload is empty." }
# An image given by the caller is named by content only: a tag or a repository name is refused, an empty value too.
$useImageId = $PSBoundParameters.ContainsKey('ImageId')
if (-not $TestOnlyGate -and -not $useImageId) { throw "An operational run needs -ImageId (sha256:<64 hex>): a tag can point to another image after a rebuild." }
if ($useImageId -and $ImageId -cnotmatch '\Asha256:[0-9a-f]{64}\z') { throw "ImageId must be 'sha256:' and 64 lowercase hex digits." }
$image = if ($useImageId) { $ImageId } else { $script:ConfigBImage }
$script:RunFull = Get-ConfigBFullPath $RunDir
if (Test-Path -LiteralPath $script:RunFull) { throw "RunDir '$($script:RunFull)' already exists; use a new one." }
# The run folder's parent chain must hold no reparse point, before anything is created (R3).
Assert-NoReparseChain $script:RunFull
$gateFull = if ($TestOnlyGate) { Get-ConfigBFullPath $GatePath } else { Join-Path $script:ConfigBGateRoot $script:ConfigBGateFileName }
Assert-NoReparseChain $gateFull

$runCanon = Get-CanonicalPath $script:RunFull
$gateCanon = Get-CanonicalPath $gateFull
if (Test-PathInside $gateCanon $runCanon) {
  throw "The gate path resolves inside the run folder (the container can write /out). Refused."
}
# Gate hashes prove that the code matches, not who controls the folder: that is what the root check is for (R4-d).
if (-not $TestOnlyGate) { Assert-ConfigBGateRoot $script:ConfigBGateRoot }
$gateProvenance = if ($TestOnlyGate) { "test-only" } else { "operational" }
$null = Assert-ConfigBGate -GatePath $gateFull   # throws unless 6b and 7b passed on the current code
$info = Invoke-BoundedDocker @("info", "--format", "{{.ServerVersion}}")
if ($info.ExitCode -ne 0) { throw "Docker does not answer ($(Get-ExitText $info)). Nothing was created." }
# A container of an earlier run, in any state, refuses this one (the owner's condition for F2, 2026-12-29). Never removed here.
$old = Invoke-BoundedDocker @("ps", "-a", "--no-trunc", "--filter", "label=multiagents.config-b.run", "--format", "{{.ID}} {{.Names}} ({{.Status}})")
if ($old.ExitCode -ne 0) { throw "Could not check for containers of earlier config B runs ($(Get-ExitText $old)). Nothing was created." }
if ($old.Out.Trim()) { throw "A container of an earlier config B run still exists: $(@($old.Out.Trim() -split '\r?\n') -join '; '). Nothing was created and it was not touched. See README, 'A container left over from an earlier run'." }
if ($useImageId) {
  $img = Invoke-BoundedDocker @("image", "inspect", "-f", "{{.Id}}", $ImageId)
  if ($img.ExitCode -ne 0 -or $img.Out.Trim() -cne $ImageId) { throw "No local image with ID $ImageId ($(Get-ExitText $img)). Nothing was created." }
}
$same = Invoke-BoundedDocker @("inspect", $Name)
if ($same.ExitCode -eq 0) { throw "A container named '$Name' already exists; refusing to touch it." }
if ($null -eq $same.ExitCode) { throw "Could not check the container name ($(Get-ExitText $same)). Nothing was created." }

# The budget: read here, claimed just before the container is created. A used number is refused before anything is created.
if ($useStudyManager) {
  $smUrl = if ($TestOnlyGate) { $StudyManagerUrl } else { $script:ConfigBStudyManagerUrl }
  $ledger = if ($TestOnlyGate) { Get-ConfigBFullPath $BudgetLedgerDir } else { Get-ConfigBBudgetLedgerDir }
  Assert-NoReparseChain $ledger
  if (-not $TestOnlyGate) { Assert-ConfigBClaimDir $ledger }
  $claimPath = Get-ConfigBClaimPath $ledger $BudgetId
  if (Test-Path -LiteralPath $claimPath) { throw "Run budget $BudgetId was already used ($claimPath). Nothing was created." }
  $BudgetSeconds = (Read-ConfigBRunBudget -BaseUrl $smUrl -BudgetId $BudgetId -ExperimentId $ExperimentId -DelegationId $DelegationId).Seconds
}

# ── 2. Run folder (exclusive) and the first record ──
New-Item -ItemType Directory -Path $script:RunFull -ErrorAction Stop | Out-Null
$snap = Join-Path $script:RunFull "snapshot"
$out = Join-Path $script:RunFull "out"
$wdState = Join-Path $script:RunFull "watchdog.json"
$owState = Join-Path $script:RunFull "output-watch.json"
$scResult = Join-Path $script:RunFull "self-check.json"
$script:Record = [ordered]@{
  name = $Name; budget_seconds = $BudgetSeconds; budget_source = $BudgetSource; grace_seconds = $script:ConfigBGraceSeconds
  budget_id = $(if ($useStudyManager) { $BudgetId }); experiment_id = $(if ($useStudyManager) { $ExperimentId }); delegation_id = $(if ($useStudyManager) { $DelegationId })
  approved_commit = $ApprovedCommit; allowed_folder = $AllowedFolder; gate = $gateFull; gate_provenance = $gateProvenance
  image_ref = $image; image_id = $null; python_version = $null
  level = 2; config = "B"; started_utc = (Get-ConfigBNowUtc).ToString("o"); outcome = $null
  run_label = $null; container_id = $null; unverified_container_ids = @(); cleanup = $null; steps = @()
  snapshot_files_locked = $null; snapshot_deny_kept = $null
}
$null = Write-RunRecord
if (-not $script:RecordWritten) { exit 1 }

$guid = [guid]::NewGuid().ToString("N")
$deadline = $null       # the launcher's own deadline, set from the container's start time
$deadlineHit = $false
$owned = $null          # set ONLY after Test-RunOwnedContainer proves the ID (R2-c)
$teardown = $null
$wd = $null; $ow = $null; $exec = $null
$watcherDied = $false
$workloadCode = $null
$abandoned = $false
$lock = $null           # the snapshot lock, held until the check after the run
$containerAbsent = $true   # false from the docker run request until docker has confirmed that no container of this run is left

function Test-WatchersAlive { return ($null -ne $wd) -and ($null -ne $ow) -and (-not $wd.HasExited) -and (-not $ow.HasExited) }

try {
  # ── 3. Snapshot copy ──
  $copy = Invoke-ChildScript "snapshot-copy.ps1" @("-RepoDir", $RepoDir, "-Commit", $ApprovedCommit, "-AllowedFolder", $AllowedFolder, "-SnapshotDir", $snap)
  $script:Record.steps += "snapshot-copy $(Get-ExitText $copy) :: $("$($copy.Out) $($copy.Err)".Trim())"
  if ($copy.ExitCode -ne 0) { $script:Record.outcome = "snapshot_failed"; throw "snapshot copy failed" }
  try { $lock = Lock-ConfigBSnapshot $snap } catch { $script:Record.outcome = "snapshot_lock_failed"; throw }
  $script:Record.snapshot_files_locked = $lock.Handles.Count
  New-Item -ItemType Directory -Path $out -ErrorAction Stop | Out-Null
  if ($useStudyManager) {
    try {
      New-ConfigBBudgetClaim $ledger $BudgetId ([ordered]@{ budget_id = $BudgetId; experiment_id = $ExperimentId; delegation_id = $DelegationId
        run_dir = $script:RunFull; name = $Name; claimed_utc = (Get-ConfigBNowUtc).ToString("o") })
    } catch { $script:Record.outcome = "budget_not_claimed"; throw }
  }

  # ── 4. Held container. The run's own report of an ID is only a candidate. ──
  $runArgs = New-ConfigBRunArgs -Name $Name -WorkspaceDir $snap -OutDir $out -Image $image
  $runArgs = @("run", "--label", "multiagents.config-b.run=$guid") + @($runArgs | Select-Object -Skip 1)
  # The label is on disk before the container can exist: it finds the container even if docker run never answers.
  $script:Record.run_label = "multiagents.config-b.run=$guid"
  if (-not (Write-RunRecord)) { $script:Record.outcome = "run_record_failed"; throw "run record not written; no container was requested" }
  $containerAbsent = $false
  $run = Invoke-BoundedDocker $runArgs $RunTimeoutSeconds
  $reported = @($run.Out.Trim() -split '\r?\n')[-1].Trim()
  $script:Record.steps += "docker run $(Get-ExitText $run) $(if ($run.ExitCode -ne 0) { $run.Err.Trim() })".Trim()

  # Find every container carrying this run's label (exit status checked), and verify each one.
  $find = Invoke-BoundedDocker @("ps", "-aq", "--no-trunc", "--filter", "label=multiagents.config-b.run=$guid")
  $verified = @()
  if ($find.ExitCode -ne 0) {
    $script:Record.cleanup = "unknown: label lookup failed ($(Get-ExitText $find)); no container could be checked or removed"
  } else {
    foreach ($c in @($find.Out -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
      $v = Test-RunOwnedContainer $c $guid $Name
      if ($v.ok) { $verified += $c } else { $script:Record.unverified_container_ids += $c; $script:Record.steps += "label match not verified: $c ($($v.why))" }
    }
    if ($verified.Count -eq 0 -and ($run.TimedOut -or $script:Record.unverified_container_ids.Count -gt 0)) {
      $script:Record.cleanup = "unknown: no container could be verified, so none was removed; look for the run label"
    }
    # docker run answered with a failure and the lookup answered with an empty list: nothing was created.
    if ($null -ne $run.ExitCode -and $run.ExitCode -ne 0 -and $verified.Count -eq 0 -and $script:Record.unverified_container_ids.Count -eq 0) { $containerAbsent = $true }
  }
  if ($run.ExitCode -ne 0 -or $verified.Count -eq 0 -or $verified.Count -gt 1) {
    if ($verified.Count -eq 1) {
      # docker run failed after the container was created. The label proves it is ours: remove it, confirmed.
      # Recovery identity: the ID is in the record before the removal is tried. Nothing is claimed stopped.
      $script:Record.container_id = $verified[0]
      $null = Write-RunRecord
      $t = Remove-OwnedContainer $verified[0]
      $script:Record.steps += "partial-create cleanup $(Format-Teardown $t)"
      if (-not $t.gone) {
        $script:Record.outcome = "teardown_unconfirmed"; throw "partial container could not be removed"
      }
      $containerAbsent = $script:Record.unverified_container_ids.Count -eq 0
    }
    if (-not $script:Record.outcome) {
      # A docker run that never answered may still have created a container: without a confirmed removal that stays unknown.
      $script:Record.outcome = if ($run.TimedOut -and $verified.Count -ne 1) { "teardown_unconfirmed" }
        elseif ($run.ExitCode -ne 0) { "container_run_failed" } else { "ownership_unverified" }
    }
    throw "container not owned by this run (docker run $(Get-ExitText $run), verified $($verified.Count))"
  }
  $owned = $verified[0]
  $script:Record.container_id = $owned
  if (-not (Write-RunRecord)) { $script:Record.outcome = "run_record_failed"; throw "run record not written" }
  if ($reported -and $reported -cne $owned) {
    # docker reported an ID that is not the verified container. Fail closed: the proven one is removed, nothing else is touched.
    $script:Record.steps += "docker run reported $reported, not the verified $owned"
    $script:Record.outcome = "ownership_unverified"
    throw "docker run reported an ID that is not this run's container"
  }
  # With -ImageId only (the default path makes no extra docker call): the record names the image the container was
  # created from, as docker reports it, and it must be the requested one.
  if ($useImageId) {
    $im = Invoke-BoundedDocker @("inspect", "-f", "{{.Image}}", $owned)
    if ($im.ExitCode -eq 0 -and $im.Out.Trim() -cmatch '\Asha256:[0-9a-f]{64}\z') { $script:Record.image_id = $im.Out.Trim() }
    if ($script:Record.image_id -cne $ImageId) {
      $script:Record.outcome = "image_mismatch"; throw "the container's image is not the requested one"
    }
  }
  $st = Invoke-BoundedDocker @("inspect", "-f", "{{.State.StartedAt}}", $owned)
  $startedRaw = $st.Out.Trim()
  # Without the start time there is no deadline: the run stops here instead of counting from a later moment.
  if ($st.ExitCode -ne 0 -or -not $startedRaw) { throw "the container's start time could not be read ($(Get-ExitText $st))" }
  $deadline = (Get-ConfigBDeadline -StartedAt (ConvertTo-ConfigBTime $startedRaw) -BudgetSeconds $BudgetSeconds `
    -GraceSeconds $script:ConfigBGraceSeconds).AddSeconds($OverallSlackSeconds)

  # ── 5. Watchdog: deadline counts from the container's own start (design §1.2) ──
  $wd = Start-WatcherProcess "watchdog.ps1" @("-Container", $owned, "-StatePath", $wdState, "-BudgetSeconds", "$BudgetSeconds",
    "-GraceSeconds", "$($script:ConfigBGraceSeconds)", "-StartedAt", "$startedRaw") (Join-Path $script:RunFull "watchdog")
  $ready = Wait-WatcherReady $wd $wdState
  Assert-BeforeDeadline "watchdog start"
  if (-not $ready) { $script:Record.outcome = "watchdog_not_ready"; throw "watchdog not ready" }

  # ── 6. Output watcher ──
  $ow = Start-WatcherProcess "output-watch.ps1" @("-Container", $owned, "-OutDir", $out, "-CapBytes", "$($script:ConfigBOutputCapBytes)",
    "-StatePath", $owState) (Join-Path $script:RunFull "output-watch")
  $ready = Wait-WatcherReady $ow $owState
  Assert-BeforeDeadline "output watcher start"
  if (-not $ready) { $script:Record.outcome = "output_watch_not_ready"; throw "output watcher not ready" }

  # ── 7. Self-check, then liveness again (R1): any failure means the workload does not run ──
  $scLimit = [Math]::Min([double]$StepTimeoutSeconds, (Get-DeadlineSeconds))
  $sc = Invoke-ChildScript "self-check.ps1" @("-Container", $owned, "-Workspace", $snap, "-OutDir", $out,
    "-BudgetSeconds", "$BudgetSeconds", "-WatchdogStatePath", $wdState, "-OutputWatchStatePath", $owState,
    "-RepoDir", $RepoDir, "-ApprovedCommit", $ApprovedCommit, "-AllowedFolder", $AllowedFolder, "-ResultPath", $scResult) $scLimit
  $script:Record.steps += "self-check $(Get-ExitText $sc)"
  Assert-BeforeDeadline "self-check" ($sc.TimedOut -and $scLimit -lt $StepTimeoutSeconds)
  if ($sc.ExitCode -ne 0) { $script:Record.outcome = "self_check_failed"; throw "self-check failed" }
  if (-not (Test-WatchersAlive)) { $script:Record.outcome = "watcher_died_before_workload"; throw "a watcher is not running before the workload" }

  # With -ImageId only: the CPython version in this container, asked before the workload runs (nothing has written to it
  # yet). The record must hold it, or the workload does not run. The call counts against the launcher's own deadline.
  if ($useImageId) {
    $pv = Invoke-BoundedDocker @("exec", $owned, "python3", "-I", "-c", 'import platform; print(platform.python_implementation(), platform.python_version())') ([Math]::Min([double]30, (Get-DeadlineSeconds)))
    if ($pv.ExitCode -eq 0 -and $pv.Out.Trim() -cmatch '\ACPython ([0-9]+\.[0-9]+\.[0-9]+)\z') { $script:Record.python_version = $Matches[1] }
    Assert-BeforeDeadline "python version"
    if (-not $script:Record.python_version) {
      $script:Record.outcome = "python_version_unavailable"; throw "the CPython version in the container could not be read ($(Get-ExitText $pv))"
    }
    if (-not (Test-WatchersAlive)) { $script:Record.outcome = "watcher_died_before_workload"; throw "a watcher is not running before the workload" }
  }

  # ── 8. Workload: stdout and stderr go to /out (QA1). Watchers and the launcher's own deadline are checked while it runs. ──
  # The workload runs in its own process (workload-exec.ps1). Its state is polled, never waited on without a bound.
  # Its stdio goes to files, never to the launcher's stdout: an inherited pipe would keep a caller waiting after the
  # launcher has exited (the orphaned exec would hold the pipe open).
  $exec = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $script:RunFull "workload-exec.out.log") -RedirectStandardError (Join-Path $script:RunFull "workload-exec.err.log") `
    -ArgumentList (Join-ProcessArgs @("-NoProfile", "-File", (Join-Path $PSScriptRoot "workload-exec.ps1"), "-Container", $owned, "-Workload", $Workload))
  while (-not $exec.HasExited) {
    if (-not (Test-WatchersAlive)) { $watcherDied = $true; break }
    if ((Get-ConfigBNowUtc) -ge $deadline) { $deadlineHit = $true; break }
    Start-Sleep -Milliseconds 500
  }
  # Also at completion: a workload that ended after the deadline is not an ok run.
  if (-not $watcherDied -and (Get-DeadlineSeconds) -le 0) { $deadlineHit = $true }
  if ($watcherDied -or $deadlineHit) {
    $script:Record.steps += if ($watcherDied) { "a watcher exited while the workload was running (wd=$($wd.HasExited) ow=$($ow.HasExited))" }
      else { "the launcher's own deadline passed before the workload was seen to finish" }
    $teardown = Remove-OwnedContainer $owned
    $script:Record.steps += "teardown during the workload $(Format-Teardown $teardown)"
  }
  # Bounded wait. If the container is not confirmed gone, the exec may still run: do not wait long for it (QA3-c).
  $limit = if ($teardown -and -not $teardown.gone) { 15 } else { 60 }
  if (-not $exec.WaitForExit($limit * 1000)) {
    $abandoned = $true
    try { $exec.Kill($true) } catch { }   # the tree: the docker exec client is a child of this process
    $script:Record.steps += "workload exec not finished after $limit s; its process was killed (container not claimed stopped)"
  } else {
    $workloadCode = $exec.ExitCode
    $script:Record.steps += "workload exit=$workloadCode (output in /out/workload.log, not recorded here)"
  }
} catch {
  if (-not $script:Record.outcome) { $script:Record.outcome = "launcher_error" }
  $script:Record.steps += "stopped: $($_.Exception.Message)"
} finally {
  # An error after the workload was started must not leave its process behind.
  if ($exec -and -not $exec.HasExited) { try { $exec.Kill($true) } catch { } }
  # ── 9. Teardown by verified ID, once, confirmed. ──
  if ($owned -and -not $teardown) {
    $teardown = Remove-OwnedContainer $owned
    $script:Record.steps += "teardown $(Format-Teardown $teardown)"
  }
  $script:Record.teardown_confirmed = if ($teardown) { [bool]$teardown.gone } else { $null }
  # Watchers exit only after the container is gone. If it is not confirmed gone they keep retrying, and we do not wait.
  if (-not $owned -or ($teardown -and $teardown.gone)) {
    # One that is still running after that is stuck: it has nothing left to watch and is ended here (never an ok run).
    foreach ($p in @($wd, $ow)) {
      if ($p -and -not $p.WaitForExit(60000)) {
        try { $p.Kill($true); [void]$p.WaitForExit(5000) } catch { }
        $script:Record.steps += "watcher process $($p.Id) did not end after the container was gone; it was killed"
      }
    }
  }
  $wdFinal = Read-FinalState $wdState
  $owFinal = Read-FinalState $owState
  $script:Record.watchdog = [ordered]@{ status = (Get-Prop $wdFinal 'status'); exit_code = $(if ($wd -and $wd.HasExited) { $wd.ExitCode } else { $null }) }
  $script:Record.output_watch = [ordered]@{ status = (Get-Prop $owFinal 'status'); exit_code = $(if ($ow -and $ow.HasExited) { $ow.ExitCode } else { $null }) }
  $script:Record.watcher_exited_during_workload = $watcherDied
  $script:Record.workload_abandoned = $abandoned

  # ── 10. Outcome. Specific stops are checked before the generic watcher outcome. ──
  $snapAfterCode = $null
  if ($owned -and $teardown -and $teardown.gone) {
    $after = Invoke-ChildScript "snapshot-check.ps1" @("-RepoDir", $RepoDir, "-Commit", $ApprovedCommit, "-AllowedFolder", $AllowedFolder, "-SnapshotDir", $snap)
    $snapAfterCode = $after.ExitCode
    $script:Record.steps += "snapshot after run $(Get-ExitText $after)"
  }
  if ($lock) {
    # Held through the check above. The deny entries are removed only when no container of this run is left for certain.
    if ($owned -and $teardown -and $teardown.gone -and $script:Record.unverified_container_ids.Count -eq 0) { $containerAbsent = $true }
    $script:Record.snapshot_deny_kept = -not $containerAbsent
    try { Unlock-ConfigBSnapshot $lock -KeepDeny:(-not $containerAbsent) } catch { $script:Record.steps += "snapshot unlock: $($_.Exception.Message)" }
  }
  if ($owned -and -not ($teardown -and $teardown.gone)) { $script:Record.outcome = "teardown_unconfirmed" }
  elseif (-not $script:Record.outcome) {
    if ($script:Record.watchdog.status -ceq 'timeout') { $script:Record.outcome = "timeout" }
    elseif ($script:Record.output_watch.status -ceq 'output_limit_exceeded') { $script:Record.outcome = "output_limit_exceeded" }
    elseif ($deadlineHit) { $script:Record.outcome = "launcher_deadline" }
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
