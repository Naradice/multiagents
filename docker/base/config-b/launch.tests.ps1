<#
.SYNOPSIS
  Config B launcher tests (needs Docker and sandbox-base:local). One check per hole and per review item.
    pwsh -NoProfile -File docker/base/config-b/launch.tests.ps1 -GatePath <gate.json> -WorkDir <new folder outside the repo>
  Fault injection: a docker shim (docker.cmd, first on PATH for the launcher only) changes ONE thing, and only for the
  workload's own exec (its command line contains workload.log), so the self-check and the watchers are not affected:
    rm-fail        every `docker rm` fails          (QA3: teardown must be confirmed or the run fails)
    run-fail       `docker run` creates, then reports failure   (R2: partial creation is removed by label)
    exec-tamper    appends to a file in the snapshot during the workload   (R3: host-side change is caught after the run)
    exec-readonly  makes run.json read-only during the workload           (R5: a failed record is never silent)
  Every container the tests start has the name prefix sandbox-cfgb-rev-. Cleanup removes only those names.
#>
param(
  [Parameter(Mandatory)][string]$GatePath,
  [Parameter(Mandatory)][string]$WorkDir
)
$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
. (Join-Path $here "lib.ps1")
$launch = Join-Path $here "launch.ps1"
$copy = Join-Path $here "snapshot-copy.ps1"
$realDocker = @((Get-Command docker -CommandType Application).Source)[0]   # first match only (docker.exe)
$prefix = "sandbox-cfgb-rev-"
$work = Get-ConfigBFullPath $WorkDir
New-Item -ItemType Directory -Path $work -ErrorAction Stop | Out-Null
$results = @()

function Add-Result([string]$Id, [bool]$Pass, [string]$Detail) {
  $script:results += [pscustomobject]@{ Id = $Id; Pass = $Pass; Detail = $Detail }
  $mark = if ($Pass) { "ok  " } else { "FAIL" }
  Write-Host "$mark $Id :: $Detail"
}

# A harmless test repo: one commit, folder 'work' with three small files.
$repo = Join-Path $work "repo"
New-Item -ItemType Directory -Path (Join-Path $repo "work\data") -Force | Out-Null
Push-Location $repo
& git init -q; & git config user.email t@t.invalid; & git config user.name test
Set-Content -LiteralPath "work\README.txt" -Value "harmless test input" -NoNewline
Set-Content -LiteralPath "work\data\input.csv" -Value "1,2,3" -NoNewline
Set-Content -LiteralPath "work\data\notes.txt" -Value "notes" -NoNewline
& git add -A; & git commit -q -m "test workload" 2>$null
$commit = (& git rev-parse HEAD).Trim()
Pop-Location

# The shim folder holds docker.ps1: it forwards everything to the real docker and changes one thing per mode.
# (A .cmd wrapper was tried first and dropped the probe's stdin, so the probe read nothing: see the PR notes.)
$shimDir = Join-Path $work "shim"
New-Item -ItemType Directory -Path $shimDir | Out-Null
@"
# Test shim (docker.ps1). Modes come from CFGB_SHIM. The three workload-only modes act only on the workload exec.
`$real = '$realDocker'
`$mode = `$env:CFGB_SHIM
`$cmd = if (`$args.Count -gt 0) { [string]`$args[0] } else { '' }
`$isWorkload = (`$cmd -eq 'exec') -and ((`$args -join ' ') -match 'workload\.log')
if (`$mode -eq 'rm-fail' -and `$cmd -eq 'rm') { `$global:LASTEXITCODE = 1; return }
if (`$mode -eq 'run-fail' -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; `$global:LASTEXITCODE = 1; return }
if (`$mode -eq 'exec-tamper' -and `$isWorkload) { Add-Content -LiteralPath (Join-Path `$env:CFGB_SHIM_SNAP 'README.txt') -Value 'tampered' }
if (`$mode -eq 'exec-readonly' -and `$isWorkload) { (Get-Item -LiteralPath `$env:CFGB_SHIM_RUNJSON).IsReadOnly = `$true }
`$input | & `$real @args
`$global:LASTEXITCODE = `$LASTEXITCODE
"@ | Set-Content -LiteralPath (Join-Path $shimDir "docker.ps1") -Encoding UTF8

function Invoke-Launch([string]$Name, [string]$RunDir, [string]$Workload, [string]$Mode = "", [string]$GateOverride = $GatePath, [string]$Repo = $repo, [int]$Budget = 300) {
  $saved = @{ PATH = $env:PATH; CFGB_SHIM = $env:CFGB_SHIM; CFGB_SHIM_SNAP = $env:CFGB_SHIM_SNAP; CFGB_SHIM_RUNJSON = $env:CFGB_SHIM_RUNJSON }
  try {
    $env:PATH = "$shimDir;$env:PATH"
    $env:CFGB_SHIM = $Mode
    $env:CFGB_SHIM_SNAP = (Join-Path $RunDir "snapshot")
    $env:CFGB_SHIM_RUNJSON = (Join-Path $RunDir "run.json")
    $o = & pwsh -NoProfile -File $launch -Name $Name -RepoDir $Repo -ApprovedCommit $commit -AllowedFolder work `
      -BudgetSeconds $Budget -BudgetSource stopgap-test -GatePath $GateOverride -RunDir $RunDir -Workload $Workload 2>&1
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($o | ForEach-Object { "$_" }) -join "`n") }
  } finally {
    $env:PATH = $saved.PATH; $env:CFGB_SHIM = $saved.CFGB_SHIM; $env:CFGB_SHIM_SNAP = $saved.CFGB_SHIM_SNAP; $env:CFGB_SHIM_RUNJSON = $saved.CFGB_SHIM_RUNJSON
  }
}
function Read-Record([string]$RunDir) {
  $p = Join-Path $RunDir "run.json"
  if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{ outcome = "NO_RUN_RECORD" } }
  return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json)
}
# Returns the status, or $null when no such container exists. (docker prints nothing on stdout in that case, and the
# call then yields "", which is not $null: every "-eq $null" test below needs this normalisation.)
function Get-ContainerState([string]$Name) {
  $s = (& $realDocker inspect -f '{{.State.Status}}' $Name 2>$null | Out-String).Trim()
  if ([string]::IsNullOrEmpty($s)) { return $null }
  return $s
}
function Remove-TestContainer([string]$Name) { & $realDocker rm -f $Name *> $null }
function Stop-RecordedWatchers([string]$RunDir) {
  foreach ($f in @("watchdog.json", "output-watch.json")) {
    $p = Join-Path $RunDir $f
    if (Test-Path $p) { $s = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json; if ($s.pid) { Stop-Process -Id ([int]$s.pid) -Force -ErrorAction SilentlyContinue } }
  }
}
function Get-RunFolder([string]$Tag) { return (Join-Path $work "run-$Tag") }

# ── R4: gate path checks, no docker needed (refused before any folder is created) ──
$gateCopy = Join-Path $work "gate-copy.json"; Copy-Item -LiteralPath $GatePath -Destination $gateCopy
$target = Join-Path $work "jtarget"; New-Item -ItemType Directory -Path $target | Out-Null
Copy-Item -LiteralPath $gateCopy -Destination (Join-Path $target "gate.json")
$junction = Join-Path $work "jlink"
& cmd /c mklink /J "$junction" "$target" | Out-Null
$run = Get-RunFolder "gate-junction"
$r = Invoke-Launch "${prefix}gj" $run "echo x" "" (Join-Path $junction "gate.json")
Add-Result "R4a" ($r.Code -ne 0 -and -not (Test-Path $run) -and $r.Text -match 'reparse') "gate reached through a junction is refused, no run folder (exit $($r.Code))"
$run = Get-RunFolder "gate-inrun"
$inRun = Join-Path $run "gate.json"
$r = Invoke-Launch "${prefix}gi" $run "echo x" "" $inRun
Add-Result "R4b" ($r.Code -ne 0 -and -not (Test-Path $run)) "gate path inside the run folder is refused before the run folder exists (exit $($r.Code))"

# ── R3: exclusive creation of the snapshot folder; an existing folder is never written to ──
$existing = Join-Path $work "snap-existing"
New-Item -ItemType Directory -Path $existing | Out-Null
Set-Content -LiteralPath (Join-Path $existing "keep.txt") -Value "not ours" -NoNewline
$o = & pwsh -NoProfile -File $copy -RepoDir $repo -Commit $commit -AllowedFolder work -SnapshotDir $existing 2>&1
$kept = (Get-Content -LiteralPath (Join-Path $existing "keep.txt") -Raw) -eq "not ours"
$onlyKept = @(Get-ChildItem -LiteralPath $existing -Force).Count -eq 1
Add-Result "R3a" (($LASTEXITCODE -ne 0) -and $kept -and $onlyKept) "copy refuses an existing folder and leaves its content alone (exit $LASTEXITCODE)"
$realDir = Join-Path $work "snap-real"; New-Item -ItemType Directory -Path $realDir | Out-Null
$jsnap = Join-Path $work "snap-junction"; & cmd /c mklink /J "$jsnap" "$realDir" | Out-Null
$o = & pwsh -NoProfile -File $copy -RepoDir $repo -Commit $commit -AllowedFolder work -SnapshotDir (Join-Path $jsnap "s") 2>&1
Add-Result "R3b" (($LASTEXITCODE -ne 0) -and @(Get-ChildItem -LiteralPath $realDir -Force).Count -eq 0) "copy refuses a snapshot path through a junction and writes nothing behind it (exit $LASTEXITCODE)"

# ── QA1 + happy path: 5 MB of workload stdout goes to /out, not into run.json or host RAM ──
$run = Get-RunFolder "ok"; $name = "${prefix}ok"
$r = Invoke-Launch $name $run "head -c 5000000 /dev/zero | tr '\0' a; echo done"
$rec = Read-Record $run
$logSize = (Get-Item -LiteralPath (Join-Path $run "out\workload.log")).Length
$recSize = (Get-Item -LiteralPath (Join-Path $run "run.json")).Length
Add-Result "QA1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $logSize -ge 5000000 -and $recSize -lt 20000) `
  "exit $($r.Code), outcome=$($rec.outcome), workload.log=$logSize bytes in /out, run.json=$recSize bytes"
Add-Result "QA2-happy" (($rec.watchdog.status -ceq 'exited') -and ($rec.watchdog.exit_code -eq 0) -and ($rec.output_watch.exit_code -eq 0) -and $rec.teardown_confirmed -eq $true) `
  "both watchers exited cleanly (wd=$($rec.watchdog.exit_code) ow=$($rec.output_watch.exit_code)), teardown confirmed=$($rec.teardown_confirmed)"
Add-Result "H-gone" ((Get-ContainerState $name) -eq $null) "the run's container does not exist after the run"

# ── QA2 / R1: a watcher dies while the workload runs -> outcome is not ok, container gone ──
$run = Get-RunFolder "wd-death"; $name = "${prefix}wd"
$saved = $env:PATH; $env:PATH = "$shimDir;$env:PATH"
$proc = Start-Process -FilePath pwsh -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile", "-File", "`"$launch`"", "-Name", $name, "-RepoDir", "`"$repo`"", `
  "-ApprovedCommit", $commit, "-AllowedFolder", "work", "-BudgetSeconds", "300", "-BudgetSource", "stopgap-test", "-GatePath", "`"$GatePath`"", `
  "-RunDir", "`"$run`"", "-Workload", "`"sleep 120`""
$env:PATH = $saved
$killed = $false
for ($i = 0; $i -lt 600 -and -not $proc.HasExited; $i++) {
  $sc = Join-Path $run "self-check.json"
  if (-not $killed -and (Test-Path $sc) -and (Test-Path (Join-Path $run "watchdog.json"))) {
    $wdPid = (Get-Content -LiteralPath (Join-Path $run "watchdog.json") -Raw | ConvertFrom-Json).pid
    Start-Sleep -Seconds 3
    Stop-Process -Id ([int]$wdPid) -Force -ErrorAction SilentlyContinue; $killed = $true
  }
  Start-Sleep -Seconds 2
}
$proc.WaitForExit(120000) | Out-Null
$rec = Read-Record $run
Add-Result "R1a" ($killed -and $proc.ExitCode -ne 0 -and $rec.outcome -ceq "watcher_died" -and $rec.watcher_exited_during_workload -eq $true) `
  "watchdog killed during the workload -> outcome=$($rec.outcome), exit $($proc.ExitCode)"
Add-Result "R1b" ((Get-ContainerState $name) -eq $null) "the container was stopped and removed after the watcher died"
Stop-RecordedWatchers $run

# ── QA3: teardown cannot be confirmed (every docker rm fails) -> outcome is not ok, failure is recorded ──
$run = Get-RunFolder "rm-fail"; $name = "${prefix}rm"
$r = Invoke-Launch $name $run "echo done" "rm-fail"
$rec = Read-Record $run
Add-Result "QA3" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false) `
  "rm always fails -> outcome=$($rec.outcome), teardown_confirmed=$($rec.teardown_confirmed), exit $($r.Code)"
$leftover = Get-ContainerState $name
Add-Result "QA3b" ($leftover -ne $null) "the failed removal is visible (container still listed: $leftover); cleaning it up now"
Stop-RecordedWatchers $run
Remove-TestContainer $name

# ── R2: docker run reports failure after creating the container -> removed by label, nothing else touched ──
$run = Get-RunFolder "run-fail"; $name = "${prefix}rf"
$r = Invoke-Launch $name $run "echo done" "run-fail"
$rec = Read-Record $run
$stillThere = Get-ContainerState $name
Add-Result "R2a" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and $stillThere -eq $null) `
  "partial create removed by its label -> outcome=$($rec.outcome), container left=$($stillThere -ne $null)"

# ── R2: a container with the same name that this run did not create is never touched ──
$foreignName = "${prefix}foreign"
& $realDocker create --name $foreignName sandbox-base:local sleep 600 | Out-Null
$foreignId = (& $realDocker inspect -f '{{.Id}}' $foreignName)
$run = Get-RunFolder "foreign"
$r = Invoke-Launch $foreignName $run "echo done"
$sameAfter = (& $realDocker inspect -f '{{.Id}}' $foreignName 2>$null) -eq $foreignId
Add-Result "R2b" ($r.Code -ne 0 -and $sameAfter -and -not (Test-Path $run)) "a foreign container with the same name is refused and left untouched (exit $($r.Code))"
Remove-TestContainer $foreignName

# ── R3: the snapshot is changed on the host during the workload -> outcome snapshot_changed ──
$run = Get-RunFolder "tamper"; $name = "${prefix}tp"
$r = Invoke-Launch $name $run "echo done" "exec-tamper"
$rec = Read-Record $run
Add-Result "R3c" ($r.Code -ne 0 -and $rec.outcome -ceq "snapshot_changed") "host-side change during the run -> outcome=$($rec.outcome), exit $($r.Code)"

# ── R5: run.json cannot be written after the workload -> launcher exits nonzero and says so ──
$run = Get-RunFolder "readonly"; $name = "${prefix}ro"
$r = Invoke-Launch $name $run "echo done" "exec-readonly"
Add-Result "R5" ($r.Code -ne 0 -and $r.Text -match 'RUN RECORD NOT WRITTEN' -and ((Get-ContainerState $name) -eq $null)) `
  "record write failure -> exit $($r.Code), stated on stderr, container removed"
attrib -r (Join-Path $run "run.json") 2>$null
Stop-RecordedWatchers $run

# ── Cleanup: only containers with this test's prefix; the ones still listed are checked by name ──
$left = @(& $realDocker ps -aq --filter "name=$prefix" 2>$null | Where-Object { $_ })
Add-Result "cleanup" ($left.Count -eq 0) "test containers left: $($left.Count)"
$failed = @($results | Where-Object { -not $_.Pass })
Write-Host "launch tests: $($results.Count - $failed.Count) passed, $($failed.Count) failed"
if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
