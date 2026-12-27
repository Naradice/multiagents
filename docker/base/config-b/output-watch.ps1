<#
.SYNOPSIS
  Config B output watcher (design §2): stops the container when /out (host side) grows past the cap.
.DESCRIPTION
  Every -PollSeconds (2 s by design) it sums the size of -OutDir (the folder bound to /out).
  The size is measured BEFORE the container state is read, and once more after the container is gone, so a
  container that writes past the cap and exits within one poll still fails (QA item 6).
    - Over -CapBytes -> docker stop -t 3, docker rm, writes OUTPUT_LIMIT_EXCEEDED.txt into -OutDir,
      status "output_limit_exceeded", exit 3. The output stays. No automatic retry.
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

if ($CapBytes -le 0) { throw "No output cap: refusing to watch without a positive cap (design §2)." }
if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) { throw "Output folder '$OutDir' does not exist." }

function Measure-OutBytes { return [int64](Get-DirSize $OutDir).Bytes }

$self = Get-Process -Id $PID
$state = @{
  container      = $Container
  out_dir        = $OutDir
  cap_bytes      = $CapBytes
  poll_sec       = $PollSeconds
  pid            = $PID
  pid_start_utc  = $self.StartTime.ToUniversalTime().ToString("o")
  script_sha256  = Get-FileSha256 $PSCommandPath
  lib_sha256     = Get-FileSha256 $script:ConfigBLibPath
  sandbox_lib_sha256 = Get-FileSha256 $script:ConfigBSandboxLibPath
  status         = "watching"
  started_utc    = (Get-ConfigBNowUtc).ToString("o")
  max_bytes_seen = [int64]0
}
Write-ConfigBState $StatePath $state

while ($true) {
  $bytes = Measure-OutBytes
  $cstate = Get-ConfigBContainerState $Container
  if ($cstate -ne "true" -and $cstate -ne "error") {
    # The container is gone: measure once more, after it stopped, before deciding it exited normally.
    $bytes = [Math]::Max($bytes, (Measure-OutBytes))
  }
  if ($bytes -gt $state.max_bytes_seen) { $state.max_bytes_seen = $bytes }

  if ($bytes -gt $CapBytes) {
    $state.status = "output_limit_exceeded"
    $state.bytes_at_detection = $bytes
    $stopCode = Stop-ConfigBContainer $Container  # CONTROL:output-stop
    $state.stop_exit_code = $stopCode
    $state.bytes_after_stop = Measure-OutBytes
    $state.stopped_utc = (Get-ConfigBNowUtc).ToString("o")
    $state.container_after = Get-ConfigBContainerState $Container
    $marker = @(
      "OUTPUT LIMIT EXCEEDED (config B, design §2.3)",
      "cap_bytes=$CapBytes",
      "bytes_at_detection=$bytes",
      "bytes_after_stop=$($state.bytes_after_stop)",
      "stop_exit_code=$stopCode",
      "stopped_utc=$($state.stopped_utc)"
    )
    Set-Content -LiteralPath (Join-Path $OutDir $script:ConfigBMarkerName) -Value $marker -Encoding UTF8
    Write-ConfigBState $StatePath $state
    exit 3
  }

  if ($cstate -eq "true" -or $cstate -eq "error") {
    Write-ConfigBState $StatePath $state
    Start-Sleep -Seconds $PollSeconds
    continue
  }
  $state.status = "exited"
  $state.ended_utc = (Get-ConfigBNowUtc).ToString("o")
  Write-ConfigBState $StatePath $state
  exit 0
}
