<#
.SYNOPSIS
  Config B launcher tests (needs Docker and sandbox-base:local). One check per hole and per review item.
    pwsh -NoProfile -File docker/base/config-b/launch.tests.ps1 -GatePath <gate.json> -WorkDir <new folder outside the repo>
  Fault injection: a docker shim (docker.ps1, first on PATH for the launcher only) changes ONE thing.
    rm-fail                 every `docker rm` fails                               (QA3)
    stop-rm-fail            every `docker stop` and `docker rm` fails             (QA3-c)
    stop-rm-fail+kill-wd    the same, and the watchdog is killed before the workload exec
    kill-wd                 the watchdog is killed before the workload exec       (R1: death while pending)
    run-fail                `docker run` creates, then reports failure           (R2-a)
    run-foreign-id          `docker run` creates ours, then reports a FOREIGN id  (R2-c)
    inspect-fail            every `docker inspect` fails                         (R2-c)
    run-fail-ps-fail        `docker run` fails, and the label lookup fails       (R2-c)
    exec-tamper             appends to a snapshot file during the workload        (R3: detection)
    exec-readonly           makes run.json read-only during the workload          (R5)
  Modes that act on the workload only do so for the workload's own exec (its command line contains workload.log).
  Every container the tests start has the name prefix sandbox-cfgb-rev-. The foreign containers are named sandbox-cfgb-rev-foreign*.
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

# A valid gate copy in its own folder: the trusted-root test uses it as the root.
$gateRoot = Join-Path $work "gates"; New-Item -ItemType Directory -Path $gateRoot | Out-Null
Copy-Item -LiteralPath $GatePath -Destination (Join-Path $gateRoot "gate.json")

# The shim: docker.ps1 forwards everything to the real docker and changes one thing per mode.
# (A .cmd wrapper was tried first and dropped the probe's stdin; see the PR notes.)
$shimDir = Join-Path $work "shim"
New-Item -ItemType Directory -Path $shimDir | Out-Null
@"
# Test shim (docker.ps1). Modes come from CFGB_SHIM.
`$real = '$realDocker'
`$mode = [string]`$env:CFGB_SHIM
`$cmd = if (`$args.Count -gt 0) { [string]`$args[0] } else { '' }
`$isWorkload = (`$cmd -eq 'exec') -and ((`$args -join ' ') -match 'workload\.log')
if (`$mode -match 'stop-rm-fail' -and (`$cmd -eq 'stop' -or `$cmd -eq 'rm')) { `$global:LASTEXITCODE = 1; return }
if (`$mode -eq 'rm-fail' -and `$cmd -eq 'rm') { `$global:LASTEXITCODE = 1; return }
if ((`$mode -eq 'run-fail' -or `$mode -eq 'run-fail-ps-fail') -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; `$global:LASTEXITCODE = 1; return }
if (`$mode -eq 'run-fail-ps-fail' -and `$cmd -eq 'ps') { `$global:LASTEXITCODE = 1; return }
if (`$mode -eq 'run-foreign-id' -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; Write-Output `$env:CFGB_FOREIGN_ID; `$global:LASTEXITCODE = 0; return }
if (`$mode -eq 'inspect-fail' -and `$cmd -eq 'inspect') { `$global:LASTEXITCODE = 1; return }
if (`$mode -match 'kill-wd' -and `$isWorkload) {
  `$st = Get-Content -LiteralPath (Join-Path `$env:CFGB_SHIM_RUNDIR 'watchdog.json') -Raw | ConvertFrom-Json
  Stop-Process -Id ([int]`$st.pid) -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 1
}
if (`$mode -eq 'exec-tamper' -and `$isWorkload) { Add-Content -LiteralPath (Join-Path `$env:CFGB_SHIM_SNAP 'README.txt') -Value 'tampered' }
if (`$mode -eq 'exec-readonly' -and `$isWorkload) { (Get-Item -LiteralPath `$env:CFGB_SHIM_RUNJSON).IsReadOnly = `$true }
`$input | & `$real @args
`$global:LASTEXITCODE = `$LASTEXITCODE
"@ | Set-Content -LiteralPath (Join-Path $shimDir "docker.ps1") -Encoding UTF8

function Invoke-Launch {
  param([string]$Name, [string]$RunDir, [string]$Workload, [string]$Mode = "", [string]$Gate = $GatePath,
        [string]$Root = "", [switch]$NoTestOnly, [string]$Repo = $repo, [int]$Budget = 300, [string]$Foreign = "")
  $keys = @("PATH", "CFGB_SHIM", "CFGB_SHIM_SNAP", "CFGB_SHIM_RUNJSON", "CFGB_SHIM_RUNDIR", "CFGB_FOREIGN_ID")
  $saved = @{}; foreach ($k in $keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
  try {
    $env:PATH = "$shimDir;$env:PATH"
    $env:CFGB_SHIM = $Mode
    $env:CFGB_SHIM_SNAP = (Join-Path $RunDir "snapshot")
    $env:CFGB_SHIM_RUNJSON = (Join-Path $RunDir "run.json")
    $env:CFGB_SHIM_RUNDIR = $RunDir
    $env:CFGB_FOREIGN_ID = $Foreign
    if ($Root -and $Gate -ceq $GatePath) { $Gate = Join-Path $Root "gate.json" }
    $argList = @("-NoProfile", "-File", $launch, "-Name", $Name, "-RepoDir", $Repo, "-ApprovedCommit", $commit, "-AllowedFolder", "work",
      "-BudgetSeconds", "$Budget", "-BudgetSource", "stopgap-test", "-GatePath", $Gate, "-RunDir", $RunDir, "-Workload", $Workload)
    if ($Root) { $argList += @("-TrustedGateRoot", $Root) }
    if (-not $NoTestOnly) { $argList += "-TestOnlyGate" }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # With a trusted root, the gate must be the copy inside that root (the gate is looked up there, not in the default place).
    # The launcher runs as a process with its output in files: capturing a pipe would wait for every process that inherited it.
    $base = Join-Path $work ("launch-" + [guid]::NewGuid().ToString("N"))
    $p = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$base.out" -RedirectStandardError "$base.err" `
      -ArgumentList (@($argList | ForEach-Object { if ($_ -match '\s|[|;]') { '"' + $_ + '"' } else { $_ } }) -join ' ')
    # Poll the launcher's own exit (Start-Process -Wait did not return once a watcher was left running).
    $deadline = (Get-Date).AddSeconds(900)
    while (-not $p.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
    if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; Add-Content -LiteralPath "$base.err" -Value "TEST: launcher killed after 900 s" }
    $text = ((Get-Content -LiteralPath "$base.out" -Raw -ErrorAction SilentlyContinue) + "`n" + (Get-Content -LiteralPath "$base.err" -Raw -ErrorAction SilentlyContinue))
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $text; Seconds = $sw.Elapsed.TotalSeconds }
  } finally {
    foreach ($k in $keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
}
function Read-Record([string]$RunDir) {
  $p = Join-Path $RunDir "run.json"
  if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{ outcome = "NO_RUN_RECORD" } }
  return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json)
}
# Returns the status, or $null when no such container exists (docker prints nothing on stdout then, and "" is not $null).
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

# A foreign container that must survive every test untouched: created and started by the test itself.
$foreignName = "${prefix}foreign"
& $realDocker create --name $foreignName sandbox-base:local sleep 3000 | Out-Null
& $realDocker start $foreignName | Out-Null
$foreignId = (& $realDocker inspect -f '{{.Id}}' $foreignName | Out-String).Trim()
function Test-ForeignIntact { return ((Get-ContainerState $foreignName) -ceq "running") -and ((& $realDocker inspect -f '{{.Id}}' $foreignName | Out-String).Trim() -ceq $foreignId) }

# ── R4: gate path provenance and identity. All refused before any run folder exists. ──
$gateCopy = Join-Path $work "gate-copy.json"; Copy-Item -LiteralPath $GatePath -Destination $gateCopy
$target = Join-Path $work "jtarget"; New-Item -ItemType Directory -Path $target | Out-Null
Copy-Item -LiteralPath $gateCopy -Destination (Join-Path $target "gate.json")
$junction = Join-Path $work "jlink"
& cmd /c mklink /J "$junction" "$target" | Out-Null
$run = Get-RunFolder "gate-junction"
$r = Invoke-Launch -Name "${prefix}gj" -RunDir $run -Workload "echo x" -Gate (Join-Path $junction "gate.json") -NoTestOnly:$false
Add-Result "R4a" ($r.Code -ne 0 -and -not (Test-Path $run) -and $r.Text -match 'reparse') "gate reached through a junction is refused, no run folder (exit $($r.Code))"

$run = Get-RunFolder "gate-inrun"
$r = Invoke-Launch -Name "${prefix}gi" -RunDir $run -Workload "echo x" -Gate (Join-Path $run "gate.json")
Add-Result "R4b" ($r.Code -ne 0 -and -not (Test-Path $run)) "gate path inside the run folder is refused before the run folder exists (exit $($r.Code))"

$run = Get-RunFolder "gate-extended"
$r = Invoke-Launch -Name "${prefix}ge" -RunDir $run -Workload "echo x" -Gate ("\\?\" + (Join-Path $run "gate.json"))
Add-Result "R4c" ($r.Code -ne 0 -and -not (Test-Path $run)) "gate given as a \\?\ alias of a path inside the run folder is refused (exit $($r.Code))"

$parentLong = Join-Path $work "AliasParentFolder"; New-Item -ItemType Directory -Path $parentLong | Out-Null
$fso = New-Object -ComObject Scripting.FileSystemObject
$parentShort = $fso.GetFolder($parentLong).ShortPath
if ($parentShort -ieq $parentLong) {
  Add-Result "R4d" $true "SKIPPED: this volume has no 8.3 short name for the test folder, so the short-name alias case was not exercised"
} else {
  $run = Join-Path $parentLong "run"
  $r = Invoke-Launch -Name "${prefix}gs" -RunDir $run -Workload "echo x" -Gate (Join-Path $parentShort "run\gate.json")
  Add-Result "R4d" ($r.Code -ne 0 -and -not (Test-Path $run)) "gate given through the 8.3 short name of a run-folder ancestor is refused (exit $($r.Code))"
}

$run = Get-RunFolder "no-root"
$r = Invoke-Launch -Name "${prefix}nr" -RunDir $run -Workload "echo x" -NoTestOnly
Add-Result "R4e" ($r.Code -ne 0 -and $r.Text -match 'No trusted gate root' -and -not (Test-Path $run)) "no -TrustedGateRoot and no -TestOnlyGate: refused, nothing created (exit $($r.Code))"

$run = Get-RunFolder "outside-root"
$otherRoot = Join-Path $work "other-root"; New-Item -ItemType Directory -Path $otherRoot | Out-Null
$r = Invoke-Launch -Name "${prefix}or" -RunDir $run -Workload "echo x" -Root $otherRoot -Gate $gateCopy -NoTestOnly
Add-Result "R4f" ($r.Code -ne 0 -and $r.Text -match 'not under -TrustedGateRoot' -and -not (Test-Path $run)) "gate outside -TrustedGateRoot is refused (exit $($r.Code))"

# ── R3: exclusive creation; the run folder's parent chain is checked before creation; existing content untouched ──
$existing = Join-Path $work "snap-existing"; New-Item -ItemType Directory -Path $existing | Out-Null
Set-Content -LiteralPath (Join-Path $existing "keep.txt") -Value "not ours" -NoNewline
$o = & pwsh -NoProfile -File $copy -RepoDir $repo -Commit $commit -AllowedFolder work -SnapshotDir $existing 2>&1
$kept = (Get-Content -LiteralPath (Join-Path $existing "keep.txt") -Raw) -eq "not ours"
Add-Result "R3a" (($LASTEXITCODE -ne 0) -and $kept -and @(Get-ChildItem -LiteralPath $existing -Force).Count -eq 1) "copy refuses an existing folder and leaves its content alone (exit $LASTEXITCODE)"

$realDir = Join-Path $work "snap-real"; New-Item -ItemType Directory -Path $realDir | Out-Null
$jsnap = Join-Path $work "snap-junction"; & cmd /c mklink /J "$jsnap" "$realDir" | Out-Null
$o = & pwsh -NoProfile -File $copy -RepoDir $repo -Commit $commit -AllowedFolder work -SnapshotDir (Join-Path $jsnap "s") 2>&1
Add-Result "R3b" (($LASTEXITCODE -ne 0) -and @(Get-ChildItem -LiteralPath $realDir -Force).Count -eq 0) "copy refuses a snapshot path through a junction and writes nothing behind it (exit $LASTEXITCODE)"

$runTarget = Join-Path $work "rd-target"; New-Item -ItemType Directory -Path $runTarget | Out-Null
$rdJunction = Join-Path $work "rd-link"; & cmd /c mklink /J "$rdJunction" "$runTarget" | Out-Null
$r = Invoke-Launch -Name "${prefix}rd" -RunDir (Join-Path $rdJunction "run") -Workload "echo x"
Add-Result "R3d" ($r.Code -ne 0 -and -not (Test-Path (Join-Path $runTarget "run")) -and $r.Text -match 'reparse') `
  "run folder whose parent is a junction is refused before anything is created behind it (exit $($r.Code))"

# ── Happy path, trusted root: 5 MB of workload stdout goes to /out, not into run.json or host RAM ──
$run = Get-RunFolder "ok"; $name = "${prefix}ok"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "head -c 5000000 /dev/zero | tr '\0' a; echo done" -Root $gateRoot
$rec = Read-Record $run
$logSize = if (Test-Path (Join-Path $run "out\workload.log")) { (Get-Item -LiteralPath (Join-Path $run "out\workload.log")).Length } else { 0 }
$recSize = if (Test-Path (Join-Path $run "run.json")) { (Get-Item -LiteralPath (Join-Path $run "run.json")).Length } else { 0 }
Add-Result "QA1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $logSize -ge 5000000 -and $recSize -lt 20000 -and $rec.gate_provenance -ceq "trusted-root") `
  "exit $($r.Code), outcome=$($rec.outcome), provenance=$($rec.gate_provenance), workload.log=$logSize bytes, run.json=$recSize bytes"
Add-Result "QA2-happy" (($rec.watchdog.status -ceq 'exited') -and ($rec.watchdog.exit_code -eq 0) -and ($rec.output_watch.exit_code -eq 0) -and $rec.teardown_confirmed -eq $true) `
  "both watchers exited cleanly (wd=$($rec.watchdog.exit_code) ow=$($rec.output_watch.exit_code)), teardown confirmed=$($rec.teardown_confirmed)"
Add-Result "H-gone" ($null -eq (Get-ContainerState $name)) "the run's container does not exist after the run"

# ── R1 / QA2: a watcher is killed while the workload runs -> not ok, container gone, bounded ──
$run = Get-RunFolder "wd-death"; $name = "${prefix}wd"
$saved = $env:PATH; $env:PATH = "$shimDir;$env:PATH"
$proc = Start-Process -FilePath pwsh -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile", "-File", "`"$launch`"", "-Name", $name, "-RepoDir", "`"$repo`"", `
  "-ApprovedCommit", $commit, "-AllowedFolder", "work", "-BudgetSeconds", "300", "-BudgetSource", "stopgap-test", "-GatePath", "`"$GatePath`"", `
  "-RunDir", "`"$run`"", "-Workload", "`"sleep 120`"", "-TestOnlyGate"
$env:PATH = $saved
$killed = $false
for ($i = 0; $i -lt 600 -and -not $proc.HasExited; $i++) {
  if (-not $killed -and (Test-Path (Join-Path $run "self-check.json")) -and (Test-Path (Join-Path $run "watchdog.json"))) {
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
Add-Result "R1b" ($null -eq (Get-ContainerState $name)) "the container was stopped and removed after the watcher died"
Stop-RecordedWatchers $run

# R1 / QA3-c: the watchdog dies before the workload exec, and stop and rm both fail with a long workload.
# The launcher must not wait on the job without a bound, must report teardown_unconfirmed, and must not claim a stop.
$run = Get-RunFolder "stuck"; $name = "${prefix}stuck"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 200" -Mode "stop-rm-fail+kill-wd" -Root $gateRoot
$rec = Read-Record $run
$stillThere = Get-ContainerState $name
Add-Result "QA3c" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false -and $r.Seconds -lt 150) `
  "stop and rm fail with a long workload: outcome=$($rec.outcome), teardown_confirmed=$($rec.teardown_confirmed), abandoned=$($rec.workload_abandoned), exit $($r.Code), $([int]$r.Seconds) s"
Add-Result "QA3c-id" ($rec.container_id -match '\A[0-9a-f]{64}\z' -and $stillThere -ne $null) `
  "recovery identity kept in run.json and the container is reported still present (state: $stillThere), not claimed stopped"
Remove-TestContainer $name
Stop-RecordedWatchers $run

# R1: the watchdog dies before the workload exec, stop and rm work -> watcher_died, container removed, bounded.
$run = Get-RunFolder "kill-before-exec"; $name = "${prefix}kbe"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 200" -Mode "kill-wd" -Root $gateRoot
$rec = Read-Record $run
Add-Result "R1c" ($r.Code -ne 0 -and $rec.outcome -ceq "watcher_died" -and ($null -eq (Get-ContainerState $name)) -and $r.Seconds -lt 150) `
  "watchdog dies just before the workload exec -> outcome=$($rec.outcome), container removed, exit $($r.Code), $([int]$r.Seconds) s"
Stop-RecordedWatchers $run

# ── QA3: teardown cannot be confirmed (every rm fails), workload ends normally ──
$run = Get-RunFolder "rm-fail"; $name = "${prefix}rm"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "rm-fail" -Root $gateRoot
$rec = Read-Record $run
Add-Result "QA3" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false) `
  "rm always fails -> outcome=$($rec.outcome), teardown_confirmed=$($rec.teardown_confirmed), exit $($r.Code)"
Remove-TestContainer $name
Stop-RecordedWatchers $run

# ── R2-a: docker run creates the container and then reports failure -> removed by its verified label ──
$run = Get-RunFolder "run-fail"; $name = "${prefix}rf"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-fail" -Root $gateRoot
$rec = Read-Record $run
Add-Result "R2a" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and ($null -eq (Get-ContainerState $name))) `
  "partial create removed by its verified label -> outcome=$($rec.outcome), container left=$($null -ne (Get-ContainerState $name))"

# ── R2-b: a foreign container with the same name is refused and left alone ──
$sameName = "${prefix}samename"
& $realDocker create --name $sameName sandbox-base:local sleep 600 | Out-Null
$sameId = (& $realDocker inspect -f '{{.Id}}' $sameName | Out-String).Trim()
$run = Get-RunFolder "same-name"
$r = Invoke-Launch -Name $sameName -RunDir $run -Workload "echo done" -Root $gateRoot
$sameAfter = (& $realDocker inspect -f '{{.Id}}' $sameName 2>$null | Out-String).Trim() -ceq $sameId
Add-Result "R2b" ($r.Code -ne 0 -and $sameAfter -and -not (Test-Path $run)) "a same-name container not created by this run is refused and left untouched (exit $($r.Code))"
Remove-TestContainer $sameName

# ── R2-c: docker run reports a FOREIGN id. Ours is proven by label and removed; the foreign one is never touched. ──
$run = Get-RunFolder "foreign-id"; $name = "${prefix}fi"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-foreign-id" -Root $gateRoot -Foreign $foreignId
$rec = Read-Record $run
Add-Result "R2c-1" ($r.Code -ne 0 -and $rec.outcome -ceq "ownership_unverified" -and ($null -eq (Get-ContainerState $name)) -and (Test-ForeignIntact)) `
  "run reported a foreign id -> outcome=$($rec.outcome), our container removed by label, foreign untouched (exit $($r.Code))"

# ── R2-c: every inspect fails after the run created ours. Nothing is proven, so nothing is stopped or removed. ──
$run = Get-RunFolder "inspect-fail"; $name = "${prefix}if"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "inspect-fail" -Root $gateRoot
$rec = Read-Record $run
$left = Get-ContainerState $name
Add-Result "R2c-2" ($r.Code -ne 0 -and $rec.outcome -ceq "ownership_unverified" -and $rec.container_id -eq $null -and (Test-ForeignIntact)) `
  "inspect fails -> outcome=$($rec.outcome), nothing claimed owned, unverified ids recorded=$(@($rec.unverified_container_ids).Count), foreign untouched"
Add-Result "R2c-2b" ($null -ne $left) "our unverified container is left as it is (state: $left) for the operator to recover; it was not stopped"
Remove-TestContainer $name

# ── R2-c: docker run fails and the label lookup fails. Cleanup is recorded as unknown; nothing else is touched. ──
$run = Get-RunFolder "label-fail"; $name = "${prefix}lf"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-fail-ps-fail" -Root $gateRoot
$rec = Read-Record $run
Add-Result "R2c-3" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and "$($rec.cleanup)" -match 'unknown' -and (Test-ForeignIntact)) `
  "label lookup fails -> outcome=$($rec.outcome), cleanup recorded as: $($rec.cleanup); foreign untouched"
Remove-TestContainer $name

# ── R3-c: the snapshot is changed on the host during the workload -> snapshot_changed (detection) ──
$run = Get-RunFolder "tamper"; $name = "${prefix}tp"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "exec-tamper" -Root $gateRoot
$rec = Read-Record $run
Add-Result "R3c" ($r.Code -ne 0 -and $rec.outcome -ceq "snapshot_changed") "host-side change during the run -> outcome=$($rec.outcome), exit $($r.Code)"

# ── R5: run.json cannot be written after the workload -> launcher exits nonzero and says so ──
$run = Get-RunFolder "readonly"; $name = "${prefix}ro"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "exec-readonly" -Root $gateRoot
Add-Result "R5" ($r.Code -ne 0 -and $r.Text -match 'RUN RECORD NOT WRITTEN' -and ($null -eq (Get-ContainerState $name))) `
  "record write failure -> exit $($r.Code), stated on stderr, container removed"
attrib -r (Join-Path $run "run.json") 2>$null
Stop-RecordedWatchers $run

# ── Cleanup: the foreign container is removed by the test itself; test containers must all be gone ──
Remove-TestContainer $foreignName
$left = @(& $realDocker ps -aq --filter "name=$prefix" 2>$null | Where-Object { $_ })
Add-Result "cleanup" ($left.Count -eq 0) "test containers left: $($left.Count)"
$failed = @($results | Where-Object { -not $_.Pass })
Write-Host "launch tests: $($results.Count - $failed.Count) passed, $($failed.Count) failed"
if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
