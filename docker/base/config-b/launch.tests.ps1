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
    ps-fail                 only the label lookup fails                          (T-120 QA F1)
    old-fail, old-hang      the check for containers of earlier runs fails, or never answers  (T-120 F2)
    old-all                 that check is not filtered (see below)               (T-120 F2)
    run-refuse              `docker run` fails and creates nothing               (T-120 QA F1, control)
    hang-info               `docker info` never answers                          (R1/QA3-d)
    hang-run                `docker run` creates ours, then never answers        (R1/QA3-d)
    hang-run-ps             the same, and the label lookup never answers         (R1/QA3-d)
    hang-after-exec         from the workload exec on, stop, rm and state queries never answer (watchers alive but stuck)
    slow-self-check         self-check is delayed past the launcher's deadline, watchers stuck meanwhile (R1/QA3-f)
    exec-tamper             tries to rewrite, delete, rename and add in the snapshot during the workload (T-120 item 5)
    exec-unlock-add         removes the deny entry (same account), then adds a file  (R3: detection after the run)
    exec-readonly           makes run.json read-only during the workload          (R5)
  Modes that act on the workload only do so for the workload's own exec (its command line contains workload.log).
  Every container the tests start has the name prefix sandbox-cfgb-rev-<group>-<6 hex, new each time>-. The foreign container is named <prefix>foreign.
  -Group runs one independent part. Groups can run at the same time, each with its own -WorkDir: the launcher refuses while any
  config B run container exists on the PC, so the shim hides those of other groups and of real runs (names without this group's
  prefix) from that one check. launch.ps1 has no switch for this. Mode old-all shows the launcher everything.
    image-mismatch          the inspect of the created container's image reports another image (T-120)
    image-inspect-fail      that inspect fails
    pyver-fail              the in-container Python version query fails
    pyver-hang              that query never answers
  The two queries that -ImageId adds are also logged to <RunDir>.queries, whatever the mode.
#>
param(
  [Parameter(Mandatory)][string]$GatePath,
  [Parameter(Mandatory)][string]$WorkDir,
  [ValidateSet('all', 'gate', 'image', 'run', 'lock', 'budget', 'operational', 'watcher', 'owner', 'hang-run', 'hang-exec', 'hang-check', 'leftover')][string]$Group = 'all'
)
$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
. (Join-Path $here "lib.ps1")
. (Join-Path $here "process.ps1")
. (Join-Path $here "fake-sm.ps1")
$launch = Join-Path $here "launch.ps1"
$copy = Join-Path $here "snapshot-copy.ps1"
$realDocker = @((Get-Command docker -CommandType Application).Source)[0]   # first match only (docker.exe)
$prefix = "sandbox-cfgb-rev-$Group-$([guid]::NewGuid().ToString("N").Substring(0, 6))-"   # own names per run: another test run on the PC is never touched
function Test-Group([string]$G) { return ($Group -ceq 'all') -or ($Group -ceq $G) }
$work = Get-ConfigBFullPath $WorkDir
New-Item -ItemType Directory -Path $work -ErrorAction Stop | Out-Null
$results = @()
$skipped = @()

function Add-Result([string]$Id, [bool]$Pass, [string]$Detail) {
  $script:results += [pscustomobject]@{ Id = $Id; Pass = $Pass; Detail = $Detail }
  $mark = if ($Pass) { "ok  " } else { "FAIL" }
  Write-Host "$mark $Id :: $Detail"
}

# A check that could not run here is reported and counted as skipped, never as passed.
function Add-Skip([string]$Id, [string]$Why) { $script:skipped += $Id; Write-Host "SKIP $Id :: $Why" }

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
if (`$mode -match 'stop-rm-fail' -and (`$cmd -eq 'stop' -or `$cmd -eq 'rm')) { exit 1 }
if (`$mode -eq 'rm-fail' -and `$cmd -eq 'rm') { exit 1 }
if ((`$mode -eq 'run-fail' -or `$mode -eq 'run-fail-ps-fail') -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; exit 1 }
# Two different lookups: containers of any earlier run (label key only), and this run's own container (label=<guid>).
`$isOld = `$cmd -eq 'ps' -and `$args -ccontains 'label=multiagents.config-b.run'
if (`$mode -eq 'old-fail' -and `$isOld) { exit 1 }
if (`$mode -eq 'old-hang' -and `$isOld) { Start-Sleep -Seconds 3600 }
if (`$isOld -and `$mode -ne 'old-all') {
  `$rows = @(& `$real @args); `$code = `$LASTEXITCODE
  `$rows | Where-Object { `$_ -clike '* $prefix*' }
  exit `$code
}
if (`$mode -in @('run-fail-ps-fail', 'ps-fail') -and `$cmd -eq 'ps') { exit 1 }
if (`$mode -eq 'run-refuse' -and `$cmd -eq 'run') { exit 125 }
if (`$mode -eq 'run-foreign-id' -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; Write-Output `$env:CFGB_FOREIGN_ID; exit 0 }
if (`$mode -eq 'inspect-fail' -and `$cmd -eq 'inspect') { exit 1 }
if (`$env:CFGB_SHIM_RUNDIR -and (`$cmd -eq 'inspect' -or `$cmd -eq 'exec') -and (`$args -join ' ') -match 'python_version|\{\{\.Image\}\}') {
  Add-Content -LiteralPath (`$env:CFGB_SHIM_RUNDIR + '.queries') -Value (`$args -join ' ')
}
if (`$mode -eq 'pyver-hang' -and `$cmd -eq 'exec' -and (`$args -join ' ') -match 'python_version') { Start-Sleep -Seconds 3600 }
if (`$mode -like 'image-*' -and `$cmd -eq 'inspect' -and (`$args -join ' ') -match '\{\{\.Image\}\}') {
  if (`$mode -eq 'image-mismatch') { Write-Output ('sha256:' + ('0' * 64)); exit 0 }
  exit 1
}
if (`$mode -eq 'pyver-fail' -and `$cmd -eq 'exec' -and (`$args -join ' ') -match 'python_version') { exit 1 }
if (`$mode -eq 'hang-info' -and `$cmd -eq 'info') { Start-Sleep -Seconds 3600 }
if (`$mode -like 'hang-run*' -and `$cmd -eq 'run') { `$null = & `$real @args 2>&1; Start-Sleep -Seconds 3600 }
if (`$mode -eq 'hang-run-ps' -and `$cmd -eq 'ps') { Start-Sleep -Seconds 3600 }
if (`$mode -eq 'hang-after-exec') {
  `$flag = Join-Path `$env:CFGB_SHIM_RUNDIR 'exec-started.flag'
  if (`$isWorkload) { Set-Content -LiteralPath `$flag -Value 'x' }
  elseif ((Test-Path -LiteralPath `$flag) -and `$cmd -in @('stop', 'rm', 'inspect')) { Start-Sleep -Seconds 3600 }
}
if (`$mode -eq 'slow-self-check') {
  # The watchers run this shim in their own process, so their command line tells them apart from the launcher's calls.
  if ([Environment]::CommandLine -match '(watchdog|output-watch)\.ps1') { Start-Sleep -Seconds 165 }
  elseif ([Environment]::CommandLine -match 'self-check\.ps1' -and `$cmd -eq 'info') { Start-Sleep -Seconds 140 }
}
if (`$mode -match 'kill-wd' -and `$isWorkload) {
  `$st = Get-Content -LiteralPath (Join-Path `$env:CFGB_SHIM_RUNDIR 'watchdog.json') -Raw | ConvertFrom-Json
  Stop-Process -Id ([int]`$st.pid) -Force -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 1
}
if (`$mode -eq 'exec-tamper' -and `$isWorkload) {
  `$s = `$env:CFGB_SHIM_SNAP; `$log = `$env:CFGB_SHIM_RUNDIR + '.tamper'
  `$ops = [ordered]@{
    rewrite = { [IO.File]::WriteAllText("`$s\README.txt", 'tampered') }; delete = { [IO.File]::Delete("`$s\data\input.csv") }
    rename = { [IO.File]::Move("`$s\data\notes.txt", "`$s\data\n2.txt") }; add = { [IO.File]::WriteAllText("`$s\sympy.py", 'x') }
    addsub = { [IO.File]::WriteAllText("`$s\data\numpy.py", 'x') }
  }
  foreach (`$k in `$ops.Keys) { try { `$null = & `$ops[`$k]; Add-Content -LiteralPath `$log -Value "`$k DONE" } catch { Add-Content -LiteralPath `$log -Value "`$k failed" } }
}
if (`$mode -eq 'exec-unlock-add' -and `$isWorkload) {
  `$null = & icacls `$env:CFGB_SHIM_SNAP /remove:d '*S-1-1-0'
  [IO.File]::WriteAllText((Join-Path `$env:CFGB_SHIM_SNAP 'sympy.py'), 'x')
}
if (`$mode -eq 'exec-readonly' -and `$isWorkload) { (Get-Item -LiteralPath `$env:CFGB_SHIM_RUNJSON).IsReadOnly = `$true }
`$input | & `$real @args
exit `$LASTEXITCODE
"@ | Set-Content -LiteralPath (Join-Path $shimDir "docker.ps1") -Encoding UTF8

function Invoke-Launch {
  param([string]$Name, [string]$RunDir, [string]$Workload, [string]$Mode = "", [string]$Gate = $GatePath,
        [string[]]$Extra = @(), [switch]$NoTestOnly, [string]$Repo = $repo, [int]$Budget = 300, [string]$Foreign = "",
        [string[]]$BudgetArgs = @(), [string]$Launcher = $launch)
  $keys = @("PATH", "CFGB_SHIM", "CFGB_SHIM_SNAP", "CFGB_SHIM_RUNJSON", "CFGB_SHIM_RUNDIR", "CFGB_FOREIGN_ID")
  $saved = @{}; foreach ($k in $keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
  try {
    $env:PATH = "$shimDir;$env:PATH"
    $env:CFGB_SHIM = $Mode
    $env:CFGB_SHIM_SNAP = (Join-Path $RunDir "snapshot")
    $env:CFGB_SHIM_RUNJSON = (Join-Path $RunDir "run.json")
    $env:CFGB_SHIM_RUNDIR = $RunDir
    $env:CFGB_FOREIGN_ID = $Foreign
    if ($BudgetArgs.Count -eq 0) { $BudgetArgs = @("-BudgetSeconds", "$Budget", "-BudgetSource", "stopgap-test") }
    $argList = @("-NoProfile", "-File", $Launcher, "-Name", $Name, "-RepoDir", $Repo, "-ApprovedCommit", $commit, "-AllowedFolder", "work",
      "-RunDir", $RunDir, "-Workload", $Workload)
    $argList += $BudgetArgs + $Extra
    if ($Gate) { $argList += @("-GatePath", $Gate) }
    if (-not $NoTestOnly) { $argList += "-TestOnlyGate" }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # The launcher runs as a process with its output in files: capturing a pipe would wait for every process that inherited it.
    $base = Join-Path $work ("launch-" + [guid]::NewGuid().ToString("N"))
    $p = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden -RedirectStandardOutput "$base.out" -RedirectStandardError "$base.err" `
      -ArgumentList (Join-ProcessArgs $argList)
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
# T-120: the launcher has ended but its container still runs on the snapshot. Tries to change the snapshot from the host, and
# reads it from the container. Ok only if every change fails and the container still reads the original.
function Test-SnapshotStillProtected([string]$RunDir, [string]$Name) {
  $s = Join-Path $RunDir "snapshot"; $through = @()
  foreach ($op in @(@("rewrite", { [IO.File]::WriteAllText("$s\README.txt", 'x') }), @("delete", { [IO.File]::Delete("$s\README.txt") }), @("rename", { [IO.File]::Move("$s\README.txt", "$s\r2.txt") }),
      @("add", { [IO.File]::WriteAllText("$s\sympy.py", 'x') }), @("rename folder", { [IO.Directory]::Move("$s\data", "$s\d2") }), @("rename snapshot", { [IO.Directory]::Move($s, "$s-2") }))) {
    try { $null = & $op[1]; $through += $op[0] } catch { }
  }
  $state = Get-ContainerState $Name
  $seen = (& $realDocker exec $Name cat /workspace/README.txt 2>&1 | Out-String).Trim() -ceq "harmless test input"
  return [pscustomobject]@{ Ok = ($state -ceq "running" -and $through.Count -eq 0 -and $seen); Text = "container $state, host changes that succeeded: $($through.Count) $($through -join ', '), the container reads the original=$seen" }
}
# The README's commands, after the container is gone.
function Remove-DenyEntries([string]$RunDir) { & icacls $RunDir /remove:d '*S-1-1-0' *> $null; & icacls (Join-Path $RunDir "snapshot") /remove:d '*S-1-1-0' *> $null }
function Get-DenyCount([string]$RunDir) { return @(@(& icacls $RunDir) + @(& icacls (Join-Path $RunDir "snapshot")) | Where-Object { $_ -match 'DENY' }).Count }
function Get-RunFolder([string]$Tag) { return (Join-Path $work "run-$Tag") }

# A foreign container that must survive every test untouched: created and started by the test itself.
$foreignName = "${prefix}foreign"
& $realDocker create --name $foreignName sandbox-base:local sleep 3000 | Out-Null
& $realDocker start $foreignName | Out-Null
$foreignId = (& $realDocker inspect -f '{{.Id}}' $foreignName | Out-String).Trim()
function Test-ForeignIntact { return ((Get-ContainerState $foreignName) -ceq "running") -and ((& $realDocker inspect -f '{{.Id}}' $foreignName | Out-String).Trim() -ceq $foreignId) }

# T-120 F2: a stand-in for the container of an earlier run (the run label, no config B limits), in the given state.
function New-Leftover([string]$Tag, [string]$State) {
  $n = "$prefix$Tag"
  & $realDocker create --name $n --label "multiagents.config-b.run=$([guid]::NewGuid().ToString())" sandbox-base:local sleep 3000 | Out-Null
  if ($State -cne 'created') { & $realDocker start $n | Out-Null }
  if ($State -ceq 'exited') { & $realDocker kill $n | Out-Null }
  if ($State -ceq 'paused') { & $realDocker pause $n | Out-Null }
  if ((Get-ContainerState $n) -cne $State) { throw "test container '$n' is not $State" }
  return [pscustomobject]@{ Name = $n; State = $State; Id = (& $realDocker inspect -f '{{.Id}}' $n | Out-String).Trim() }
}
# The console wraps long error lines, so the text is compared without white space and wrap marks.
function Test-RefusedByLeftover($R, [string]$RunDir, $Old) {
  $same = (Get-ContainerState $Old.Name) -ceq $Old.State -and (& $realDocker inspect -f '{{.Id}}' $Old.Name | Out-String).Trim() -ceq $Old.Id
  $flat = $R.Text -replace '\x1b\[[0-9;]*m', '' -replace '[\s|]', ''
  return $R.Code -ne 0 -and -not (Test-Path $RunDir) -and $same -and $flat.Contains('AcontainerofanearlierconfigBrunstillexists') -and $flat.Contains($Old.Name)
}

if (Test-Group 'leftover') {
# ── T-120 F2, the owner's condition: while a container of an earlier run exists, or docker cannot tell, no new run starts. ──
$sm = Start-FakeSm @{ 7 = @{ Status = 200; Body = (New-FakeBudgetBody) } }
try {
  $ledger = Join-Path $work "claims"; New-Item -ItemType Directory -Path $ledger | Out-Null
  $claim = Join-Path $ledger "budget-7.json"
  $b7 = @("-BudgetSource", "study-manager", "-BudgetId", "7", "-ExperimentId", "11", "-DelegationId", "3", "-StudyManagerUrl", $sm.Url, "-BudgetLedgerDir", $ledger)
  $bad = @()
  foreach ($state in @("running", "paused", "exited", "created")) {
    $old = New-Leftover "old-$state" $state; $run = Get-RunFolder "old-$state"
    $r = Invoke-Launch -Name "${prefix}n-$state" -RunDir $run -Workload "echo x" -BudgetArgs $b7 -Mode "old-all"
    if (-not (Test-RefusedByLeftover $r $run $old) -or (Test-Path $claim)) { $bad += "$state (exit $($r.Code))" }
    Remove-TestContainer $old.Name
  }
  Add-Result "LO1" ($bad.Count -eq 0) "a container of an earlier run, running, paused, exited or only created: refused and named, no run folder, budget not claimed, container untouched $($bad -join '; ')"
  foreach ($c in @(@("LO2", "old-fail", "exit1"), @("LO3", "old-hang", "timeout"))) {
    $run = Get-RunFolder $c[1]
    $r = Invoke-Launch -Name "${prefix}$($c[1])" -RunDir $run -Workload "echo x" -BudgetArgs $b7 -Mode $c[1]
    Add-Result $c[0] ($r.Code -ne 0 -and -not (Test-Path $run) -and -not (Test-Path $claim) -and $r.Text -match 'Could not check for containers' -and $r.Seconds -lt 90) `
      "$($c[1]): refused, no run folder, budget not claimed (exit $($r.Code), $([int]$r.Seconds) s)"
  }
  # Control: the same launch works once nothing is left.
  $run = Get-RunFolder "after-removal"
  $r = Invoke-Launch -Name "${prefix}after" -RunDir $run -Workload "echo done" -BudgetArgs $b7
  $rec = Read-Record $run
  Add-Result "LO4" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and (Test-Path $claim)) "after the containers were removed by hand, the same launch runs: outcome=$($rec.outcome)"
} finally { Stop-FakeSm $sm }

# The accepted state itself: a real run whose container outlives the launcher and both watchers.
$run = Get-RunFolder "outlived"; $name = "${prefix}outlived"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 60" -Mode "stop-rm-fail+kill-wd"
$rec = Read-Record $run
Stop-RecordedWatchers $run
$old = [pscustomobject]@{ Name = $name; State = "running"; Id = $rec.container_id }
# F2 itself: the run folder can be renamed once the killed watchers and the abandoned docker exec (60 s, it holds log files in there) are gone. Put back.
$moved = $false; $why = ""
for ($i = 0; $i -lt 60 -and -not $moved; $i++) { try { [IO.Directory]::Move($run, "$run-moved"); $moved = $true } catch { $why = " ($($_.Exception.InnerException.Message))"; Start-Sleep -Seconds 1 } }
if ($moved) { $why = " after $i s"; [IO.Directory]::Move("$run-moved", $run) }
$next = Get-RunFolder "next"
$r2 = Invoke-Launch -Name "${prefix}next" -RunDir $next -Workload "echo x" -Mode "old-all"
Add-Result "LO5" ($r.Code -ne 0 -and $rec.outcome -cne "ok" -and (Test-RefusedByLeftover $r2 $next $old)) `
  "container outlives launcher and watchers: that run is not ok (outcome=$($rec.outcome)), the next launch is refused, container untouched. Known limit, not asserted: its run folder could be renamed=$moved$why"
Remove-TestContainer $name
Remove-DenyEntries $run
}

if (Test-Group 'gate') {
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
  Add-Skip "R4d" "this volume has no 8.3 short name for the test folder, so the short-name alias case was not exercised"
} else {
  $run = Join-Path $parentLong "run"
  $r = Invoke-Launch -Name "${prefix}gs" -RunDir $run -Workload "echo x" -Gate (Join-Path $parentShort "run\gate.json")
  Add-Result "R4d" ($r.Code -ne 0 -and -not (Test-Path $run)) "gate given through the 8.3 short name of a run-folder ancestor is refused (exit $($r.Code))"
}

$run = Get-RunFolder "no-test-only"
$r = Invoke-Launch -Name "${prefix}nr" -RunDir $run -Workload "echo x" -NoTestOnly
Add-Result "R4e" ($r.Code -ne 0 -and $r.Text -match 'Only for tests' -and -not (Test-Path $run)) "without -TestOnlyGate a given gate path and a stopgap budget are refused, nothing created (exit $($r.Code))"

# R4-d: no root is approved, so a caller must not be able to claim one, with or without -TestOnlyGate.
$claimed = Join-Path $work "claimed-root"; New-Item -ItemType Directory -Path $claimed | Out-Null
Copy-Item -LiteralPath $gateCopy -Destination (Join-Path $claimed "gate.json")
$bad = @()
foreach ($noTest in @($true, $false)) {
  $run = Get-RunFolder "claimed-root-$noTest"
  $r = Invoke-Launch -Name "${prefix}cr" -RunDir $run -Workload "echo x" -Gate (Join-Path $claimed "gate.json") -Extra @("-TrustedGateRoot", $claimed) -NoTestOnly:$noTest
  if ($r.Code -eq 0 -or (Test-Path $run) -or $r.Text -notmatch 'TrustedGateRoot') { $bad += "NoTestOnly=$noTest exit=$($r.Code)" }
}
Add-Result "R4g" ($bad.Count -eq 0) "a caller-supplied trusted gate root is refused with and without -TestOnlyGate, nothing created $($bad -join '; ')"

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
}

if (Test-Group 'run') {
# ── Happy path: 5 MB of workload stdout goes to /out, not into run.json or host RAM ──
$run = Get-RunFolder "ok"; $name = "${prefix}ok"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "head -c 5000000 /dev/zero | tr '\0' a; echo done"
$rec = Read-Record $run
$logSize = if (Test-Path (Join-Path $run "out\workload.log")) { (Get-Item -LiteralPath (Join-Path $run "out\workload.log")).Length } else { 0 }
$recSize = if (Test-Path (Join-Path $run "run.json")) { (Get-Item -LiteralPath (Join-Path $run "run.json")).Length } else { 0 }
Add-Result "QA1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $logSize -ge 5000000 -and $recSize -lt 20000 -and $rec.gate_provenance -ceq "test-only") `
  "exit $($r.Code), outcome=$($rec.outcome), provenance=$($rec.gate_provenance), workload.log=$logSize bytes, run.json=$recSize bytes"
Add-Result "QA2-happy" (($rec.watchdog.status -ceq 'exited') -and ($rec.watchdog.exit_code -eq 0) -and ($rec.output_watch.exit_code -eq 0) -and $rec.teardown_confirmed -eq $true) `
  "both watchers exited cleanly (wd=$($rec.watchdog.exit_code) ow=$($rec.output_watch.exit_code)), teardown confirmed=$($rec.teardown_confirmed)"
Add-Result "H-gone" ($null -eq (Get-ContainerState $name)) "the run's container does not exist after the run"

# ── Quoting: a workload with double quotes, backslashes and shell characters reaches the container unchanged ──
$run = Get-RunFolder "quoted"; $name = "${prefix}qt"
$r = Invoke-Launch -Name $name -RunDir $run -Workload 'printf "%s\n" "two  words" "in \"quotes\"" ''back\slash\'' "a;b|c&d" && echo "end"'
$rec = Read-Record $run
$log = if (Test-Path (Join-Path $run "out\workload.log")) { (Get-Content -LiteralPath (Join-Path $run "out\workload.log") -Raw) } else { "" }
$want = "two  words`nin `"quotes`"`nback\slash\`na;b|c&d`nend`n"
Add-Result "QT" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $log -ceq $want) "quoted workload: exit $($r.Code), outcome=$($rec.outcome), output exact=$($log -ceq $want)"

$echo = Join-Path $work "echo-args.ps1"
Set-Content -LiteralPath $echo -Value 'ConvertTo-Json -Compress @($args | ForEach-Object { "$_" })' -Encoding UTF8
$values = @('a b', 'ends\', 'dir with space\', 'q"q', 'b\"q', '\\"', 'two\\', "line1`nline2", '')
Start-Process -FilePath pwsh -Wait -WindowStyle Hidden -RedirectStandardOutput "$echo.out" -ArgumentList (Join-ProcessArgs (@("-NoProfile", "-File", $echo) + $values))
$back = @(Get-Content -LiteralPath "$echo.out" -Raw | ConvertFrom-Json)
Add-Result "QT-args" ((ConvertTo-Json -Compress $back) -ceq (ConvertTo-Json -Compress $values)) "quotes, trailing backslashes, newline and empty values survive Start-Process: $($back.Count) of $($values.Count) values"
}

if (Test-Group 'watcher') {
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
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 200" -Mode "stop-rm-fail+kill-wd"
$rec = Read-Record $run
$stillThere = Get-ContainerState $name
Add-Result "QA3c" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false -and $r.Seconds -lt 150) `
  "stop and rm fail with a long workload: outcome=$($rec.outcome), teardown_confirmed=$($rec.teardown_confirmed), abandoned=$($rec.workload_abandoned), exit $($r.Code), $([int]$r.Seconds) s"
Add-Result "QA3c-id" ($rec.container_id -match '\A[0-9a-f]{64}\z' -and $stillThere -ne $null) `
  "recovery identity kept in run.json and the container is reported still present (state: $stillThere), not claimed stopped"
# T-120 R3: the launcher has ended, the container still runs on the snapshot.
$p = Test-SnapshotStillProtected $run $name
Add-Result "LK3" ($p.Ok -and $rec.snapshot_deny_kept -eq $true) "teardown unconfirmed, launcher gone: $($p.Text)"
Remove-TestContainer $name
Stop-RecordedWatchers $run
Remove-DenyEntries $run

# R1: the watchdog dies before the workload exec, stop and rm work -> watcher_died, container removed, bounded.
$run = Get-RunFolder "kill-before-exec"; $name = "${prefix}kbe"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 200" -Mode "kill-wd"
$rec = Read-Record $run
Add-Result "R1c" ($r.Code -ne 0 -and $rec.outcome -ceq "watcher_died" -and ($null -eq (Get-ContainerState $name)) -and $r.Seconds -lt 150) `
  "watchdog dies just before the workload exec -> outcome=$($rec.outcome), container removed, exit $($r.Code), $([int]$r.Seconds) s"
Stop-RecordedWatchers $run
}

if (Test-Group 'owner') {
# ── QA3: teardown cannot be confirmed (every rm fails), workload ends normally ──
$run = Get-RunFolder "rm-fail"; $name = "${prefix}rm"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "rm-fail"
$rec = Read-Record $run
Add-Result "QA3" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false) `
  "rm always fails -> outcome=$($rec.outcome), teardown_confirmed=$($rec.teardown_confirmed), exit $($r.Code)"
Remove-TestContainer $name
Stop-RecordedWatchers $run

# ── R2-a: docker run creates the container and then reports failure -> removed by its verified label ──
$run = Get-RunFolder "run-fail"; $name = "${prefix}rf"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-fail"
$rec = Read-Record $run
Add-Result "R2a" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and ($null -eq (Get-ContainerState $name))) `
  "partial create removed by its verified label -> outcome=$($rec.outcome), container left=$($null -ne (Get-ContainerState $name))"
$partialDeny = Get-DenyCount $run
# Control for LK4-LK6: when docker confirms that nothing is left, the deny entries go.
$run = Get-RunFolder "run-refuse"; $name = "${prefix}rr"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-refuse"
$rec = Read-Record $run
Add-Result "LK7" ($partialDeny -eq 0 -and $rec.outcome -ceq "container_run_failed" -and $rec.snapshot_deny_kept -eq $false -and (Get-DenyCount $run) -eq 0) `
  "partial container removed, or none created: deny entries left $partialDeny and $(Get-DenyCount $run) (outcome=$($rec.outcome))"
}

if (Test-Group 'hang-run') {
# ── R1/QA3-d: docker calls that never answer (not only exit 1). Every run must end by itself with a record. ──
$run = Get-RunFolder "hang-info"
$r = Invoke-Launch -Name "${prefix}hi" -RunDir $run -Workload "echo x" -Mode "hang-info"
Add-Result "HG1" ($r.Code -ne 0 -and -not (Test-Path $run) -and $r.Text -match 'timeout' -and $r.Seconds -lt 90) `
  "docker never answers before the run: refused, nothing created, exit $($r.Code), $([int]$r.Seconds) s"

$run = Get-RunFolder "hang-run"; $name = "${prefix}hr"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo x" -Mode "hang-run"
$rec = Read-Record $run
Add-Result "HG2" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and ($null -eq (Get-ContainerState $name)) -and $r.Seconds -lt 240) `
  "docker run creates the container and never answers: found by label, verified, removed; outcome=$($rec.outcome), $([int]$r.Seconds) s"

$run = Get-RunFolder "hang-run-ps"; $name = "${prefix}hp"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo x" -Mode "hang-run-ps"
$rec = Read-Record $run
$byLabel = @(& $realDocker ps -aq --filter "label=$($rec.run_label)" --filter "name=$name" | Where-Object { $_ })
Add-Result "HG3" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and "$($rec.cleanup)" -match 'unknown.*timeout' -and $rec.run_label -and $byLabel.Count -eq 1 -and $r.Seconds -lt 270) `
  "docker run and the label lookup never answer: outcome=$($rec.outcome), the recorded run label finds the container ($($byLabel.Count)), $([int]$r.Seconds) s"
Remove-TestContainer $name
}

if (Test-Group 'hang-exec') {
# Both watchers stay alive but stuck in a hung state query: only the launcher's own deadline can end the run.
# Bound: budget 45 + grace 60 + slack 60 from the container start, then the teardown limit 120, then 15 for the exec.
$run = Get-RunFolder "hang-after-exec"; $name = "${prefix}hx"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "sleep 900" -Mode "hang-after-exec" -Budget 45
$rec = Read-Record $run
$state = Get-ContainerState $name
Add-Result "HG4" ($r.Code -ne 0 -and $rec.outcome -ceq "teardown_unconfirmed" -and $rec.teardown_confirmed -eq $false -and $rec.watcher_exited_during_workload -eq $false -and $r.Seconds -lt 480) `
  "stop, rm and state queries never answer, watchers alive but stuck: outcome=$($rec.outcome), exit $($r.Code), $([int]$r.Seconds) s"
Add-Result "HG4-id" ($rec.container_id -match '\A[0-9a-f]{64}\z' -and $state -ceq "running" -and "$($rec.steps)" -match 'own deadline passed' -and "$($rec.steps)" -match 'stop=\(timeout\)') `
  "container ID kept in run.json, timeouts recorded as timeouts, no stop claimed (real state: $state)"
# R1/QA3-e: the measured teardown time, not only the whole run. 5 s of tolerance is for starting and killing processes.
$tdSec = if ("$($rec.steps)" -match 'teardown during the workload .*?seconds=([0-9.]+)') { [double]$Matches[1] } else { -1 }
Add-Result "HG4-td" ($tdSec -gt 0 -and $tdSec -le 125) "with every call hanging, one teardown keeps its 120 s limit: $tdSec s"
Remove-TestContainer $name
Stop-RecordedWatchers $run
}

if (Test-Group 'hang-check') {
# ── R1/QA3-f: the self-check would succeed only after the launcher's deadline (budget 1 + grace 60 + slack 60) while both
# watchers are stuck. The fast workload must not be started. ──
$run = Get-RunFolder "slow-self-check"; $name = "${prefix}sc"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "slow-self-check" -Budget 1
$rec = Read-Record $run
$started = Test-Path (Join-Path $run "workload-exec.out.log")   # created when the launcher starts the workload process
Add-Result "HG5" ($r.Code -ne 0 -and $rec.outcome -ceq "launcher_deadline" -and -not $started -and $rec.teardown_confirmed -eq $true -and ($null -eq (Get-ContainerState $name))) `
  "self-check delayed past the deadline, watchers stuck, fast workload: outcome=$($rec.outcome), workload process started=$started, container removed, exit $($r.Code), $([int]$r.Seconds) s"
Stop-RecordedWatchers $run
}

if (Test-Group 'owner') {
# ── R2-b: a foreign container with the same name is refused and left alone ──
$sameName = "${prefix}samename"
& $realDocker create --name $sameName sandbox-base:local sleep 600 | Out-Null
$sameId = (& $realDocker inspect -f '{{.Id}}' $sameName | Out-String).Trim()
$run = Get-RunFolder "same-name"
$r = Invoke-Launch -Name $sameName -RunDir $run -Workload "echo done"
$sameAfter = (& $realDocker inspect -f '{{.Id}}' $sameName 2>$null | Out-String).Trim() -ceq $sameId
Add-Result "R2b" ($r.Code -ne 0 -and $sameAfter -and -not (Test-Path $run)) "a same-name container not created by this run is refused and left untouched (exit $($r.Code))"
Remove-TestContainer $sameName

# ── R2-c: docker run reports a FOREIGN id. Ours is proven by label and removed; the foreign one is never touched. ──
$run = Get-RunFolder "foreign-id"; $name = "${prefix}fi"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-foreign-id" -Foreign $foreignId
$rec = Read-Record $run
Add-Result "R2c-1" ($r.Code -ne 0 -and $rec.outcome -ceq "ownership_unverified" -and ($null -eq (Get-ContainerState $name)) -and (Test-ForeignIntact)) `
  "run reported a foreign id -> outcome=$($rec.outcome), our container removed by label, foreign untouched (exit $($r.Code))"

# ── R2-c: every inspect fails after the run created ours. Nothing is proven, so nothing is stopped or removed. ──
$run = Get-RunFolder "inspect-fail"; $name = "${prefix}if"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "inspect-fail"
$rec = Read-Record $run
$left = Get-ContainerState $name
Add-Result "R2c-2" ($r.Code -ne 0 -and $rec.outcome -ceq "ownership_unverified" -and $rec.container_id -eq $null -and (Test-ForeignIntact)) `
  "inspect fails -> outcome=$($rec.outcome), nothing claimed owned, unverified ids recorded=$(@($rec.unverified_container_ids).Count), foreign untouched"
Add-Result "R2c-2b" ($null -ne $left) "our unverified container is left as it is (state: $left) for the operator to recover; it was not stopped"
$p = Test-SnapshotStillProtected $run $name
Add-Result "LK4" ($p.Ok -and $rec.snapshot_deny_kept -eq $true) "every inspect fails: $($p.Text)"
Remove-TestContainer $name; Remove-DenyEntries $run

$run = Get-RunFolder "ps-fail"; $name = "${prefix}pf"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "ps-fail"
$rec = Read-Record $run
$p = Test-SnapshotStillProtected $run $name
Add-Result "LK5" ($r.Code -ne 0 -and $rec.outcome -ceq "ownership_unverified" -and $p.Ok -and $rec.snapshot_deny_kept -eq $true) "the label lookup fails (outcome=$($rec.outcome)): $($p.Text)"
Remove-TestContainer $name; Remove-DenyEntries $run

# ── R2-c: docker run fails and the label lookup fails. Cleanup is recorded as unknown; nothing else is touched. ──
$run = Get-RunFolder "label-fail"; $name = "${prefix}lf"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "run-fail-ps-fail"
$rec = Read-Record $run
Add-Result "R2c-3" ($r.Code -ne 0 -and $rec.outcome -ceq "container_run_failed" -and "$($rec.cleanup)" -match 'unknown' -and (Test-ForeignIntact)) `
  "label lookup fails -> outcome=$($rec.outcome), cleanup recorded as: $($rec.cleanup); foreign untouched"
$p = Test-SnapshotStillProtected $run $name
Add-Result "LK6" ($p.Ok -and $rec.snapshot_deny_kept -eq $true) "docker run and the label lookup fail: $($p.Text)"
Remove-TestContainer $name; Remove-DenyEntries $run
}

if (Test-Group 'lock') {
# ── T-120 item 5: attempts to change the snapshot on the host during the workload fail, and the run is unaffected ──
$run = Get-RunFolder "tamper"; $name = "${prefix}tp"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "cat README.txt data/input.csv data/notes.txt; ls -R" -Mode "exec-tamper"
$rec = Read-Record $run
$tries = @(Get-Content -LiteralPath ($run + ".tamper") -ErrorAction SilentlyContinue)
$log = "$(Get-Content -LiteralPath (Join-Path $run "out\workload.log") -Raw -ErrorAction SilentlyContinue)"
Add-Result "LK1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $rec.snapshot_files_locked -eq 3 -and $tries.Count -eq 5 -and @($tries -like '* failed').Count -eq 5 -and
    $log.StartsWith("harmless test input1,2,3notes") -and $log -notmatch 'sympy|numpy|tampered') `
  "host-side rewrite, delete, rename and adds during the run: $($tries -join ', '); outcome=$($rec.outcome), files held=$($rec.snapshot_files_locked), exit $($r.Code)"
$snapDir = Join-Path $run "snapshot"
$deny = @(& icacls $snapDir | Where-Object { $_ -match 'DENY' })
Add-Result "LK2" ($deny.Count -eq 0) "the deny entry is removed after the run"

# ── R3-c: the same account removes the control and adds a file -> found by the check after the run ──
$run = Get-RunFolder "unlock-add"; $name = "${prefix}ua"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "exec-unlock-add"
$rec = Read-Record $run
Add-Result "R3c" ($r.Code -ne 0 -and $rec.outcome -ceq "snapshot_changed") "control removed and a file added during the run -> outcome=$($rec.outcome), exit $($r.Code)"
}

if (Test-Group 'budget') {
# ── T-120 item 3: the budget comes from a (fake) Study Manager ──
$sm = Start-FakeSm @{ 7 = @{ Status = 200; Body = (New-FakeBudgetBody) }; 8 = @{ Status = 200; Body = (New-FakeBudgetBody @{ id = 8; budget_seconds = 5 }) }
  9 = @{ Status = 200; Body = (New-FakeBudgetBody @{ id = 9 }) }; 10 = @{ Status = 500; Body = '{}' } }
$ledger = Join-Path $work "claims"
function Get-BudgetArgs([int]$Id, [int]$Exp = 11, [int]$Del = 3) {
  return @("-BudgetSource", "study-manager", "-BudgetId", "$Id", "-ExperimentId", "$Exp", "-DelegationId", "$Del", "-StudyManagerUrl", $sm.Url, "-BudgetLedgerDir", $ledger)
}
try {
  $run = Get-RunFolder "budget-ok"
  $r = Invoke-Launch -Name "${prefix}ok" -RunDir $run -Workload "echo done" -BudgetArgs (Get-BudgetArgs 7)
  $rec = Read-Record $run
  $wdBudget = if (Test-Path "$run\watchdog.json") { (Get-Content "$run\watchdog.json" -Raw | ConvertFrom-Json).budget_sec }
  Add-Result "BU1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $rec.budget_seconds -eq 300 -and $wdBudget -eq 300 -and $rec.budget_source -ceq "study-manager" -and
      $rec.budget_id -eq 7 -and $rec.experiment_id -eq 11 -and $rec.delegation_id -eq 3 -and (Test-Path "$ledger\budget-7.json")) `
    "budget 7 read: outcome=$($rec.outcome), seconds in run.json=$($rec.budget_seconds), in the watchdog=$wdBudget, claimed=$(Test-Path "$ledger\budget-7.json")"

  $bad = @(); $i = 0
  foreach ($case in @(@{ A = (Get-BudgetArgs 7); P = 'already used' }, @{ A = (Get-BudgetArgs 9 12); P = 'node_id' }, @{ A = (Get-BudgetArgs 9 11 4); P = 'delegation_id' },
      @{ A = (Get-BudgetArgs 10); P = 'HTTP 500' }, @{ A = (Get-BudgetArgs 99); P = 'HTTP 404' })) {
    $run = Get-RunFolder "budget-bad-$((++$i))"
    $r = Invoke-Launch -Name "${prefix}bad" -RunDir $run -Workload "echo x" -BudgetArgs $case.A
    if ($r.Code -eq 0 -or (Test-Path $run) -or $r.Text -notmatch $case.P) { $bad += "case $i exit=$($r.Code)" }
  }
  Add-Result "BU2" ($bad.Count -eq 0 -and -not (Test-Path "$ledger\budget-9.json")) "used, other experiment, other delegation, unreadable, unknown: refused, nothing created or claimed $($bad -join '; ')"

  $run = Get-RunFolder "budget-timeout"
  $r = Invoke-Launch -Name "${prefix}to" -RunDir $run -Workload "sleep 300" -BudgetArgs (Get-BudgetArgs 8)
  $rec = Read-Record $run
  $wd = if (Test-Path "$run\watchdog.json") { Get-Content "$run\watchdog.json" -Raw | ConvertFrom-Json }
  Add-Result "BU3" ($r.Code -ne 0 -and $rec.outcome -ceq "timeout" -and $wd.budget_sec -eq 5 -and ($null -eq (Get-ContainerState "${prefix}to"))) `
    "a 5 s budget from the record stops the run (after the 60 s grace): outcome=$($rec.outcome), stop $($wd.stop_latency_sec) s after the deadline, container removed"
  Add-Result "BU4" (@($sm.Requests | Where-Object { $_ -cnotmatch '\AGET /api/v1/runner/run-budgets/[0-9]+ ' }).Count -eq 0) "the launcher only made GET requests for budgets ($($sm.Requests.Count))"
} finally { Stop-FakeSm $sm }
}

if (Test-Group 'operational') {
# ── T-120 item 4: the operational path as a whole. A real administrator-owned gate folder needs elevation, so this runs a COPY
# of the scripts with three things replaced: the fixed gate root, the Study Manager address, and the folder check (a stub).
# It shows the wiring (gate from the root, provenance, budget, claim), NOT that a real folder passes the check. ──
$sm = Start-FakeSm @{ 7 = @{ Status = 200; Body = (New-FakeBudgetBody) } }
try {
  $copyDir = Join-Path $work "copy\config-b"; New-Item -ItemType Directory -Path $copyDir | Out-Null
  foreach ($n in $script:ConfigBGatedScripts) { Copy-Item -LiteralPath (Join-Path $here $n) -Destination (Join-Path $copyDir $n) }
  $opRoot = Join-Path $work "op-root"; New-Item -ItemType Directory -Path $opRoot | Out-Null
  $opLedger = Join-Path $work "op-claims"
  $gr = [IO.File]::ReadAllText("$copyDir\gate-root.ps1"); $bu = [IO.File]::ReadAllText("$copyDir\budget.ps1")
  $gr2 = $gr.Replace("'C:\ProgramData\multiagents-config-b'", "'$opRoot'") + "`nfunction Assert-ConfigBGateRoot([string]`$Root) { }`nfunction Assert-ConfigBClaimDir([string]`$Dir) { }`n"
  $bu2 = $bu.Replace("'http://127.0.0.1:8100'", "'$($sm.Url)'") + "`nfunction Get-ConfigBBudgetLedgerDir { return '$opLedger' }`n"
  if ($gr2 -notmatch [regex]::Escape($opRoot) -or $bu2 -match ':8100' -or $bu2 -notmatch [regex]::Escape($sm.Url)) { throw "the test copy was not changed as intended" }
  [IO.File]::WriteAllText("$copyDir\gate-root.ps1", $gr2); [IO.File]::WriteAllText("$copyDir\budget.ps1", $bu2)
  $g = Get-Content -LiteralPath $GatePath -Raw | ConvertFrom-Json -AsHashtable
  $g.scripts = Get-ConfigBScriptHashes $copyDir
  Write-ConfigBState (Join-Path $opRoot "gate.json") $g
  $opImage = (& $realDocker images --no-trunc -q sandbox-base:local | Out-String).Trim()
  $opNoImage = @("-BudgetSource", "study-manager", "-BudgetId", "7", "-ExperimentId", "11", "-DelegationId", "3")
  $opArgs = $opNoImage + @("-ImageId", $opImage)
  # Before OP1, with the budget still unused: only the missing image ID can be the reason.
  $run = Get-RunFolder "operational-no-image"
  $r = Invoke-Launch -Name "${prefix}ni" -RunDir $run -Workload "echo x" -Launcher "$copyDir\launch.ps1" -Gate "" -NoTestOnly -BudgetArgs $opNoImage
  Add-Result "OP3" ($r.Code -ne 0 -and -not (Test-Path $run) -and $r.Text -match 'needs -ImageId' -and -not (Test-Path "$opLedger\budget-7.json")) "without -ImageId: refused, nothing created, budget not claimed (exit $($r.Code))"
  # T-120 F2: a leftover container refuses an operational launch too, with the budget still unused. OP1 is the control.
  $old = New-Leftover "op-old" "running"
  $run = Get-RunFolder "operational-leftover"
  $r = Invoke-Launch -Name "${prefix}ol" -RunDir $run -Workload "echo x" -Launcher "$copyDir\launch.ps1" -Gate "" -NoTestOnly -BudgetArgs $opArgs -Mode "old-all"
  Add-Result "OP4" ((Test-RefusedByLeftover $r $run $old) -and -not (Test-Path "$opLedger\budget-7.json")) "a container of an earlier run: refused, nothing created, budget not claimed, container untouched (exit $($r.Code))"
  Remove-TestContainer $old.Name
  $run = Get-RunFolder "operational"
  $r = Invoke-Launch -Name "${prefix}op" -RunDir $run -Workload "echo done" -Launcher "$copyDir\launch.ps1" -Gate "" -NoTestOnly -BudgetArgs $opArgs
  $rec = Read-Record $run
  Add-Result "OP1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $rec.gate_provenance -ceq "operational" -and $rec.gate -ceq (Join-Path $opRoot "gate.json") -and $rec.budget_id -eq 7 -and $rec.image_id -ceq $opImage -and (Test-Path "$opLedger\budget-7.json")) `
    "copy with a stubbed folder check: outcome=$($rec.outcome), provenance=$($rec.gate_provenance), budget=$($rec.budget_id)"
  # The unstubbed check on the same folder (owned by this account) refuses.
  [IO.File]::WriteAllText("$copyDir\gate-root.ps1", $gr.Replace("'C:\ProgramData\multiagents-config-b'", "'$opRoot'"))
  $g.scripts = Get-ConfigBScriptHashes $copyDir; Write-ConfigBState (Join-Path $opRoot "gate.json") $g
  $run = Get-RunFolder "operational-real-check"
  $r = Invoke-Launch -Name "${prefix}oc" -RunDir $run -Workload "echo x" -Launcher "$copyDir\launch.ps1" -Gate "" -NoTestOnly -BudgetArgs $opArgs
  Add-Result "OP2" ($r.Code -ne 0 -and -not (Test-Path $run) -and $r.Text -match 'Gate folder refused') "with the real check, a gate folder owned by this account is refused, nothing created (exit $($r.Code))"
} finally { Stop-FakeSm $sm }
}

if (Test-Group 'run') {
# ── R5: run.json cannot be written after the workload -> launcher exits nonzero and says so ──
$run = Get-RunFolder "readonly"; $name = "${prefix}ro"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "exec-readonly"
Add-Result "R5" ($r.Code -ne 0 -and $r.Text -match 'RUN RECORD NOT WRITTEN' -and ($null -eq (Get-ContainerState $name))) `
  "record write failure -> exit $($r.Code), stated on stderr, container removed"
attrib -r (Join-Path $run "run.json") 2>$null
Stop-RecordedWatchers $run
}

if (Test-Group 'image') {
# ── T-120 item 9: the image is taken by ID and recorded. -ImageId here is the local ID of sandbox-base:local. ──
$baseId = (& $realDocker image inspect -f '{{.Id}}' sandbox-base:local | Out-String).Trim()
$run = Get-RunFolder "image-id"
$r = Invoke-Launch -Name "${prefix}id" -RunDir $run -Workload "echo done" -Extra @("-ImageId", $baseId)
$rec = Read-Record $run
Add-Result "IM1" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and $rec.image_ref -ceq $baseId -and $rec.image_id -ceq $baseId) `
  "run by image ID: outcome=$($rec.outcome), recorded image_id matches=$($rec.image_id -ceq $baseId)"

$bad = @(); $n = 0
foreach ($v in @("sandbox-base:local", $baseId.ToUpperInvariant(), ("sha256:" + ("0" * 64)))) {
  $run = Get-RunFolder "image-bad-$((++$n))"
  $r = Invoke-Launch -Name "${prefix}ib" -RunDir $run -Workload "echo x" -Extra @("-ImageId", $v)
  if ($r.Code -eq 0 -or (Test-Path $run)) { $bad += $v }
}
Add-Result "IM2" ($bad.Count -eq 0) "a tag, a malformed ID and an unknown ID are refused before anything is created $($bad -join ' ')"
$run = Get-RunFolder "image-id"
Add-Result "IM3" ((Read-Record $run).python_version -cmatch '\A3\.[0-9]+\.[0-9]+\z') "the in-container CPython version is recorded: $((Read-Record $run).python_version)"

# A failure after the container exists: the workload is never started, the owned container is removed, not ok.
foreach ($case in @(
    @{ Id = "IM4"; Mode = "image-mismatch"; Outcome = "image_mismatch" },
    @{ Id = "IM5"; Mode = "image-inspect-fail"; Outcome = "image_mismatch" },
    @{ Id = "IM6"; Mode = "pyver-fail"; Outcome = "python_version_unavailable" })) {
  $run = Get-RunFolder $case.Id; $name = "${prefix}$($case.Id.ToLowerInvariant())"
  $r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode $case.Mode -Extra @("-ImageId", $baseId)
  $rec = Read-Record $run
  $started = (Test-Path (Join-Path $run "workload-exec.out.log")) -or (Test-Path (Join-Path $run "out\workload.log"))
  Add-Result $case.Id ($r.Code -ne 0 -and $rec.outcome -ceq $case.Outcome -and -not $started -and $rec.teardown_confirmed -eq $true -and ($null -eq (Get-ContainerState $name))) `
    "$($case.Mode): outcome=$($rec.outcome), workload started=$started, container removed=$($null -eq (Get-ContainerState $name)), exit $($r.Code)"
  Stop-RecordedWatchers $run
}

# Without -ImageId neither query is made at all (the log is empty), so a hanging one cannot cost the run anything.
# The -ImageId run of IM1 is the control: the same log holds both queries.
$q = @(Get-Content -LiteralPath ((Get-RunFolder "image-id") + ".queries") -ErrorAction SilentlyContinue)
$run = Get-RunFolder "default-noquery"
$r = Invoke-Launch -Name "${prefix}d1" -RunDir $run -Workload "echo done" -Mode "pyver-hang"
$rec = Read-Record $run
Add-Result "IM7" ($r.Code -eq 0 -and $rec.outcome -ceq "ok" -and -not (Test-Path ($run + ".queries")) -and $null -eq $rec.image_id -and $null -eq $rec.python_version -and
    @($q -match 'python_version').Count -eq 1 -and @($q -match '\.Image').Count -eq 1) `
  "default image: outcome=$($rec.outcome), extra queries made=$(Test-Path ($run + '.queries')); -ImageId control made $($q.Count)"

# With -ImageId a query that never answers is bounded: no workload, container removed, not ok.
$run = Get-RunFolder "pyver-hang"; $name = "${prefix}ph"
$r = Invoke-Launch -Name $name -RunDir $run -Workload "echo done" -Mode "pyver-hang" -Extra @("-ImageId", $baseId)
$rec = Read-Record $run
$started = (Test-Path (Join-Path $run "workload-exec.out.log")) -or (Test-Path (Join-Path $run "out\workload.log"))
Add-Result "IM9" ($r.Code -ne 0 -and $rec.outcome -ceq "python_version_unavailable" -and -not $started -and $rec.teardown_confirmed -eq $true -and ($null -eq (Get-ContainerState $name)) -and $r.Seconds -lt 200) `
  "version query hangs: outcome=$($rec.outcome), workload started=$started, $([int]$r.Seconds) s"
Stop-RecordedWatchers $run

# An explicit -ImageId does not get past the gate: missing, or not passed, is refused with nothing created.
$badGate = Join-Path $work "gate-failed.json"
$g = Get-Content -LiteralPath $GatePath -Raw | ConvertFrom-Json; $g.accept_6b.passed = "true"
$g | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $badGate -Encoding UTF8
$bad = @(); $n = 0
foreach ($gp in @((Join-Path $work "no-such-gate.json"), $badGate)) {
  $run = Get-RunFolder "image-gate-$((++$n))"
  $r = Invoke-Launch -Name "${prefix}ig" -RunDir $run -Workload "echo x" -Gate $gp -Extra @("-ImageId", $baseId)
  if ($r.Code -eq 0 -or (Test-Path $run) -or $r.Text -notmatch 'config B refused') { $bad += "$n exit=$($r.Code)" }
}
Add-Result "IM8" ($bad.Count -eq 0) "-ImageId with a missing or invalid gate is refused, nothing created $($bad -join '; ')"
}

# ── Cleanup: the foreign container is removed by the test itself; test containers must all be gone ──
Remove-TestContainer $foreignName
$left = @(& $realDocker ps -aq --filter "name=$prefix" 2>$null | Where-Object { $_ })
Add-Result "cleanup" ($left.Count -eq 0) "test containers left: $($left.Count)"
$failed = @($results | Where-Object { -not $_.Pass })
Write-Host "launch tests ($Group): $($results.Count - $failed.Count) passed, $($failed.Count) failed, $($skipped.Count) skipped$(if ($skipped.Count) { " ($($skipped -join ', '))" })"
if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
