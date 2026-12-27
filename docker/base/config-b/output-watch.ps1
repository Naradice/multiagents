<#
.SYNOPSIS
  Config B output watcher (design §2): stops the container when /out (host side) grows past the cap.
.DESCRIPTION
  Every -PollSeconds (2 s by design) it sums the size of -OutDir (the folder bound to /out).
  The size is measured BEFORE the container state is read, and once more after the container is gone, so a
  container that writes past the cap and exits within one poll still fails (QA item 6).
    - Over -CapBytes -> docker stop -t 3, docker rm. The decision is written to the state file FIRST. Then
      OUTPUT_LIMIT_EXCEEDED.txt is written by Write-ConfigBMarker, which never follows a link and never writes
      into what the container created at that path (it renames that entry aside). status
      "output_limit_exceeded", exit 3, always, even if the marker could not be written (marker_error is recorded).
    - Gone and under the cap -> status "exited", exit 0.
    - docker itself fails -> no decision on this poll; the size is still measured. Never exit 0 on an error.
  Detection lags by up to one poll plus the write rate, so the cap is "stops when exceeded", not exact.
  The cap is an argument (the decided value is 10 GB per run; see lib.ps1). There is no overage approval
  yet (TODO, design §2.3): an approved run is not handled here, so this stops every run over the cap.
#>
param(
  [Parameter(Mandatory)][string]$Container,
  [Parameter(Mandatory)][string]$OutDir,
  [Parameter(Mandatory)][long]$CapBytes,
  [Parameter(Mandatory)][string]$StatePath,
  [int]$PollSeconds = 2
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

# One absolute form of each path for every later use (PowerShell's location, not .NET's process directory).
$OutDir = Get-ConfigBFullPath $OutDir
$StatePath = Get-ConfigBFullPath $StatePath
if ($CapBytes -le 0) { throw "No output cap: refusing to watch without a positive cap (design §2)." }
if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) { throw "Output folder '$OutDir' does not exist." }

function Measure-OutBytes { return [int64](Get-DirSize $OutDir).Bytes }

# The state is written on change and at least every 10 s; a failed write must not stop the watcher.
function Save-OutWatchState {
  try { Write-ConfigBState $StatePath $state }
  catch { Write-Warning "state write failed: $($_.Exception.Message)" }
}

$self = Get-Process -Id $PID
$state = @{
  container          = $Container
  out_dir            = $OutDir
  cap_bytes          = $CapBytes
  poll_sec           = $PollSeconds
  pid                = $PID
  pid_start_utc      = $self.StartTime.ToUniversalTime().ToString("o")
  script_sha256      = Get-FileSha256 $PSCommandPath
  lib_sha256         = Get-FileSha256 $script:ConfigBLibPath
  sandbox_lib_sha256 = Get-FileSha256 $script:ConfigBSandboxLibPath
  status             = "watching"
  started_utc        = (Get-ConfigBNowUtc).ToString("o")
  max_bytes_seen     = [int64]0
  stop_attempts      = 0
  stop_exit_code     = $null
}
Save-OutWatchState
$lastSave = Get-ConfigBNowUtc

# Over the cap, the watcher stops the container and keeps retrying until it is confirmed missing (Test-ConfigBGone).
# A failed stop or rm does not end the watch and does not stop the size checks. The marker is written and exit 3
# is returned only after that confirmation.
$limitHit = $false
while ($true) {
  $bytes = Measure-OutBytes
  $cstate = Get-ConfigBContainerState $Container
  if ($cstate -cne "true" -and $cstate -cne "error") {
    # The container is gone: measure once more, after it stopped, before deciding it exited normally.
    $bytes = [Math]::Max($bytes, (Measure-OutBytes))
  }
  if ($bytes -gt $state.max_bytes_seen) { $state.max_bytes_seen = $bytes }

  if ($bytes -gt $CapBytes -and -not $limitHit) {
    # The decision is recorded before anything is written into OutDir.
    $limitHit = $true
    $state.status = "output_limit_exceeded"
    $state.bytes_at_detection = $bytes
    Save-OutWatchState
  }

  if ($limitHit) {
    if (Test-ConfigBGone $cstate) {
      $state.container_after = $cstate
      $state.bytes_after_stop = Measure-OutBytes
      $state.stopped_utc = (Get-ConfigBNowUtc).ToString("o")
      Save-OutWatchState
      $marker = Write-ConfigBMarker -OutDir $OutDir -Lines @(
        "OUTPUT LIMIT EXCEEDED (config B, design §2.3)",
        "cap_bytes=$CapBytes",
        "bytes_at_detection=$($state.bytes_at_detection)",
        "bytes_after_stop=$($state.bytes_after_stop)",
        "stop_exit_code=$($state.stop_exit_code)",
        "stopped_utc=$($state.stopped_utc)"
      )
      $state.marker_written = $marker.written
      $state.marker_error = $marker.error
      $state.marker_moved_aside = @($marker.moved_aside)
      Save-OutWatchState
      exit 3
    }
    $stopCode = Stop-ConfigBContainer $Container  # CONTROL:output-stop
    $state.stop_attempts = [int]$state.stop_attempts + 1
    $state.stop_exit_code = $stopCode
    $state.rm_exit_code = $script:ConfigBLastRmExitCode
    $state.bytes_after_stop = Measure-OutBytes
    $state.stopped_utc = (Get-ConfigBNowUtc).ToString("o")
    $state.container_after = Get-ConfigBContainerState $Container
    Save-OutWatchState
    Start-Sleep -Seconds $PollSeconds
    continue
  }

  if ($cstate -ceq "true" -or $cstate -ceq "error") {
    if (((Get-ConfigBNowUtc) - $lastSave).TotalSeconds -ge 10) {
      Save-OutWatchState
      $lastSave = Get-ConfigBNowUtc
    }
    Start-Sleep -Seconds $PollSeconds
    continue
  }
  $state.status = "exited"
  $state.ended_utc = (Get-ConfigBNowUtc).ToString("o")
  Save-OutWatchState
  exit 0
}
