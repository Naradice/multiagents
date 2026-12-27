<#
.SYNOPSIS
  Config B watchdog (design §1): stops one container at its deadline, StartedAt + BudgetSeconds + GraceSeconds.
.DESCRIPTION
  Writes its state to -StatePath and polls the container every -PollSeconds.
    - The container exists and has exited on its own before the deadline -> status "exited", exit 0.
    - The deadline passes while it still runs -> docker stop -t 3, docker rm, status "timeout", exit 124.
    - docker itself fails (not "No such object") -> nothing is decided: retry on the next poll. Never exit 0.
  The budget is an argument: its source (the scheduler's approved budget) is decided elsewhere.
  It is required and must be positive; no default is used (design §1.1).
#>
param(
  [Parameter(Mandatory)][string]$Container,
  [Parameter(Mandatory)][string]$StatePath,
  [Parameter(Mandatory)][int]$BudgetSeconds,
  [int]$GraceSeconds = 60,
  [string]$StartedAt = "",
  [int]$PollSeconds = 1
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

if ($BudgetSeconds -le 0) { throw "No budget: config B refuses to run without a positive budget (design §1.1, 6c)." }
$started = if ($StartedAt) { ConvertTo-ConfigBTime $StartedAt } else { Get-ConfigBNowUtc }
$deadline = Get-ConfigBDeadline -StartedAt $started -BudgetSeconds $BudgetSeconds -GraceSeconds $GraceSeconds
$self = Get-Process -Id $PID

$state = @{
  container           = $Container
  started_utc         = $started.ToString("o")
  budget_sec          = $BudgetSeconds
  grace_sec           = $GraceSeconds
  deadline_utc        = $deadline.ToString("o")
  pid                 = $PID
  pid_start_utc       = $self.StartTime.ToUniversalTime().ToString("o")
  script_sha256       = Get-FileSha256 $PSCommandPath
  lib_sha256          = Get-FileSha256 $script:ConfigBLibPath
  sandbox_lib_sha256  = Get-FileSha256 $script:ConfigBSandboxLibPath
  status              = "watching"
}
Write-ConfigBState $StatePath $state

while ($true) {
  $running = Get-ConfigBContainerState $Container
  if ($running -ceq "error") {
    # docker is unreachable or failing: no decision is made on this poll.
    $state.last_docker_error_utc = (Get-ConfigBNowUtc).ToString("o")
    Write-ConfigBState $StatePath $state
    Start-Sleep -Seconds $PollSeconds
    continue
  }
  if ($running -cne "true") {
    $state.status = "exited"
    $state.ended_utc = (Get-ConfigBNowUtc).ToString("o")
    Write-ConfigBState $StatePath $state
    exit 0
  }
  if ((Get-ConfigBNowUtc) -ge $deadline) {
    $state.status = "timeout"
    $stopCode = Stop-ConfigBContainer $Container  # CONTROL:watchdog-stop
    $stopped = Get-ConfigBNowUtc
    $state.stopped_utc = $stopped.ToString("o")
    $state.stop_exit_code = $stopCode
    $state.stop_latency_sec = [Math]::Round(($stopped - $deadline).TotalSeconds, 2)
    $state.container_after = Get-ConfigBContainerState $Container
    Write-ConfigBState $StatePath $state
    exit 124
  }
  # Nothing changes between polls, so the state is not rewritten here (it is written on exit and on error).
  Start-Sleep -Seconds $PollSeconds
}
