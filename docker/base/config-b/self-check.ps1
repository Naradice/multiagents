<#
.SYNOPSIS
  Config B pre-run self-check (design §3.1-3.2). Run before every config B command, on the real container.
.DESCRIPTION
  Host checks come from docker inspect (H rows); container checks from probe.sh via docker exec (C rows);
  6a / 6c / 7a from the watchdog's and output watcher's state files. 6b and 7b are acceptance tests
  (acceptance.tests.ps1), not run here. 4b (snapshot) is a TODO and always fails until it is written.
  Verdict: exit 0 only if every expected check is present and passes. Any failure means: do not run.
#>
param(
  [Parameter(Mandatory)][string]$Container,
  [Parameter(Mandatory)][string]$Workspace,
  [Parameter(Mandatory)][string]$OutDir,
  [Parameter(Mandatory)][int]$BudgetSeconds,
  [string]$WatchdogStatePath,
  [string]$OutputWatchStatePath,
  [string]$ResultPath
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

$expectedIds = @("1a", "1b", "1c", "1d", "2a", "2b", "2c", "3a", "3b", "3c", "4a", "4b", "5a", "5b", "5c", "5d",
                 "6a", "6c", "7a", "8a", "8b", "9a", "9b", "10a", "10b")
$checks = @()

Assert-DockerRunning

# H rows: docker inspect
$inspectRaw = & docker inspect $Container 2>$null
if ($LASTEXITCODE -ne 0 -or -not $inspectRaw) {
  $checks += New-ConfigBCheck "H" "container exists" $false "docker inspect failed for '$Container'"
} else {
  $inspect = @(ConvertFrom-Json ($inspectRaw -join "`n"))[0]
  $checks += Get-ConfigBHostChecks -Inspect $inspect -Workspace $Workspace -OutDir $OutDir
}

# C rows: the in-container probe
$probeText = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "probe.sh")).Replace("`r", "")
$probeLines = @($probeText | & docker exec -i $Container sh -s 2>$null)
$checks += Get-ConfigBProbeChecks -P (ConvertFrom-ConfigBProbe $probeLines)

# 6a / 6c / 7a: state files of the watchdog and the output watcher
$wdState = Read-ConfigBState $WatchdogStatePath
$owState = Read-ConfigBState $OutputWatchStatePath
$wdSha = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1")
$owSha = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
$checks += Get-ConfigBWatchdogCheck -State $wdState -Container $Container -ScriptSha256 $wdSha `
  -ProcessAlive (Test-ProcessAlive (Get-Prop $wdState 'pid'))
$checks += Get-ConfigBBudgetCheck -BudgetSeconds $BudgetSeconds -State $wdState
$checks += Get-ConfigBOutputCheck -State $owState -OutDir $OutDir -ExpectedCapBytes $script:ConfigBOutputCapBytes `
  -ProcessAlive (Test-ProcessAlive (Get-Prop $owState 'pid')) -ScriptSha256 $owSha

# 4b: snapshot (TODO: not implemented; fails closed)
try {
  Test-ConfigBSnapshot -SnapshotDir $Workspace -ApprovedListPath ""
  $checks += New-ConfigBCheck "4b" "snapshot matches the approved list" $true "checked"
} catch {
  $checks += New-ConfigBCheck "4b" "snapshot matches the approved list" $false $_.Exception.Message
}

# Verdict
$present = @($checks | ForEach-Object { $_.Id })
$missing = @($expectedIds | Where-Object { $present -notcontains $_ })
$failed = @($checks | Where-Object { -not $_.Pass })
foreach ($c in $checks) {
  $mark = if ($c.Pass) { "ok  " } else { "FAIL" }
  Write-Host "$mark $($c.Id) $($c.Title) :: $($c.Evidence)"
}
$ok = ($missing.Count -eq 0) -and ($failed.Count -eq 0)
if ($ResultPath) {
  $report = [pscustomobject]@{ container = $Container; checked_utc = (Get-ConfigBNowUtc).ToString("o"); pass = $ok
    missing = $missing; checks = $checks }
  Set-Content -LiteralPath $ResultPath -Value ($report | ConvertTo-Json -Depth 6) -Encoding UTF8
}
if ($ok) { Write-Host "self-check: PASS (run allowed)" -ForegroundColor Green; exit 0 }
Write-Host "self-check: FAIL (do not run). failed=$(@($failed | ForEach-Object { $_.Id }) -join ',') missing=$($missing -join ',')" -ForegroundColor Red
exit 1
