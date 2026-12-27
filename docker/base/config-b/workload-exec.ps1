<#
.SYNOPSIS
  Runs the workload in an owned config B container and exits with docker exec's code. Called by launch.ps1 as a
  separate process, so the launcher can bound the wait and kill it (a PowerShell job cannot be interrupted while it
  is inside a native call; R1/QA3-c).
  The workload's stdout and stderr are written by the shell to /out/workload.log, not returned here.
#>
param(
  [Parameter(Mandatory)][string]$Container,
  [Parameter(Mandatory)][string]$Workload
)
& docker exec $Container /bin/sh -c 'sh -c "$1" > /out/workload.log 2>&1' sh $Workload *> $null
exit $LASTEXITCODE
