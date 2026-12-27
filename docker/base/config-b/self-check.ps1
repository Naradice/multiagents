<#
.SYNOPSIS
  Config B pre-run self-check (design §3.1-3.2). Run before every config B command, on the real container.
.DESCRIPTION
  Host checks come from the container's configuration (H rows); container checks from probe.sh via docker exec
  (C rows, plus a check that docker exec itself succeeded); 6a / 6c / 7a from the watchdog's and output
  watcher's state files. 6b and 7b are acceptance tests (acceptance.tests.ps1), not run here. 4b (snapshot) runs
  snapshot-check.ps1 as a separate process; it fails closed unless the approved commit, repo and folder are given.
  Verdict: exit 0 only if every expected check is present and passes. Any failure means: do not run.
#>
param(
  [Parameter(Mandatory)][string]$Container,
  [Parameter(Mandatory)][string]$Workspace,
  [Parameter(Mandatory)][string]$OutDir,
  [Parameter(Mandatory)][int]$BudgetSeconds,
  [string]$WatchdogStatePath,
  [string]$OutputWatchStatePath,
  # 4b inputs, supplied by the trusted caller until the approval-record wiring exists (design §3.2 4b PM note).
  [string]$RepoDir,
  [string]$ApprovedCommit,
  [string]$AllowedFolder,
  [string]$ResultPath
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")

$expectedIds = @("1a", "1b", "1c", "1d", "2a", "2b", "2c", "3a", "3b", "3c", "3d", "3e", "4a", "4b", "5a", "5b", "5c", "5d",
                 "6a", "6c", "7a", "8a", "8b", "9a", "9b", "10a", "10b")
$checks = @()

Assert-DockerRunning

# H rows: the container's configuration
$inspectRaw = & docker inspect $Container 2>$null
if ($LASTEXITCODE -ne 0 -or -not $inspectRaw) {
  $checks += New-ConfigBCheck "H" "container exists" $false "docker inspect failed for '$Container'"
} else {
  $inspect = @(ConvertFrom-Json ($inspectRaw -join "`n"))[0]
  $checks += Get-ConfigBHostChecks -Inspect $inspect -Workspace $Workspace -OutDir $OutDir
}

# C rows: the in-container probe. A failed docker exec is a failed check, not an empty probe.
$probe = Invoke-ConfigBProbe -Container $Container
$checks += New-ConfigBCheck "C" "probe ran in the container (docker exec exit 0)" ($probe.ExitCode -eq 0) "docker exec exit=$($probe.ExitCode)"
$checks += Get-ConfigBProbeChecks -P $probe.Values

# 6a / 6c / 7a: state files of the watchdog and the output watcher
$wdState = Read-ConfigBState $WatchdogStatePath
$owState = Read-ConfigBState $OutputWatchStatePath
$wdSha = Get-FileSha256 (Join-Path $PSScriptRoot "watchdog.ps1")
$owSha = Get-FileSha256 (Join-Path $PSScriptRoot "output-watch.ps1")
$libSha = Get-FileSha256 $script:ConfigBLibPath
$sblSha = Get-FileSha256 $script:ConfigBSandboxLibPath
$checks += Get-ConfigBWatchdogCheck -State $wdState -Container $Container -ScriptSha256 $wdSha `
  -LibSha256 $libSha -SandboxLibSha256 $sblSha `
  -ProcessAlive (Test-ProcessAlive -ProcessId (Get-Prop $wdState 'pid') -StartUtc (Get-Prop $wdState 'pid_start_utc'))
$checks += Get-ConfigBBudgetCheck -BudgetSeconds $BudgetSeconds -State $wdState
$checks += Get-ConfigBOutputCheck -State $owState -Container $Container -OutDir $OutDir -ExpectedCapBytes $script:ConfigBOutputCapBytes `
  -ProcessAlive (Test-ProcessAlive -ProcessId (Get-Prop $owState 'pid') -StartUtc (Get-Prop $owState 'pid_start_utc')) `
  -ScriptSha256 $owSha -LibSha256 $libSha -SandboxLibSha256 $sblSha

# 4b: snapshot equals the approved commit's tree (restricted to the allowed folder). Run as a separate read-only
# process (snapshot-check.ps1). Without the trusted inputs it fails closed.
$title4b = "snapshot matches the approved commit's tree"
if (-not ($ApprovedCommit -and $RepoDir -and $AllowedFolder)) {
  $checks += New-ConfigBCheck "4b" $title4b $false "no approved commit / repo / folder given (fails closed until the approval-record wiring exists)"
} else {
  $checkerOut = & pwsh -NoProfile -File (Join-Path $PSScriptRoot "snapshot-check.ps1") -RepoDir $RepoDir -Commit $ApprovedCommit `
    -AllowedFolder $AllowedFolder -SnapshotDir $Workspace 2>&1
  $checkerCode = $LASTEXITCODE
  $checkerLast = (@($checkerOut | ForEach-Object { "$_" }) | Select-Object -Last 1)
  $checks += New-ConfigBCheck "4b" $title4b ($checkerCode -eq 0) "snapshot-check exit=$checkerCode :: $checkerLast"
}

# Verdict
$present = @($checks | ForEach-Object { $_.Id })
$missing = @($expectedIds | Where-Object { $present -cnotcontains $_ })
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
