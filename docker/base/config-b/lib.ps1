# Config B (isolation level 2): shared helpers for the watchdog, the output watcher, the self-check
# and the acceptance tests. Design: 研究基盤/隔離水準2 config B の設計案.md (案; §1, §2, §3, §4).
# Nothing calls this yet. run.ps1 (the production runner) is unchanged and no job uses config B.
# Dot-source: . (Join-Path $PSScriptRoot "lib.ps1")

Set-StrictMode -Version 3
. (Join-Path $PSScriptRoot "..\sandbox-lib.ps1")

# Fixed values. Memory, CPU and pids are the config B limits (design §3.2, 5a-5c).
$script:ConfigBLimits = [pscustomobject]@{ MemoryBytes = 512MB; NanoCpus = 1000000000; PidsLimit = 64 }
# Output cap per run, decided 2026-12-27 (design §2.1). The watcher takes its cap as an argument.
$script:ConfigBOutputCapBytes = 10GB
# Grace after the budget (design §1.1, grace_period_seconds default).
$script:ConfigBGraceSeconds = 60
# docker stop -t 3 (design §1.2; T-117 measured about 1 s).
$script:ConfigBStopTimeoutSeconds = 3
$script:ConfigBContainerPrefix = "sandbox-cfgb-"
$script:ConfigBImage = "sandbox-base:local"
$script:ConfigBMarkerName = "OUTPUT_LIMIT_EXCEEDED.txt"

# ── Small helpers ──

function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $p = $Obj.PSObject.Properties[$Name]
  if ($p) { return $p.Value }
  return $null
}

function Get-ConfigBNowUtc { return [datetimeoffset]::UtcNow }

function ConvertTo-ConfigBTime($Value) {
  if ($Value -is [datetime]) { return [datetimeoffset]$Value }
  return [datetimeoffset]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture)
}

function New-ConfigBCheck([string]$Id, [string]$Title, [bool]$Pass, [string]$Evidence) {
  return [pscustomobject]@{ Id = $Id; Title = $Title; Pass = $Pass; Evidence = $Evidence }
}

function Get-ConfigBDeadline {
  param([Parameter(Mandatory)][datetimeoffset]$StartedAt, [Parameter(Mandatory)][int]$BudgetSeconds, [int]$GraceSeconds = 0)
  if ($BudgetSeconds -le 0) { throw "No budget: config B needs a positive budget (design §1.1)." }
  if ($GraceSeconds -lt 0) { throw "Grace must be >= 0." }
  return $StartedAt.AddSeconds($BudgetSeconds + $GraceSeconds)
}

# Path key for comparing host paths from the CLI with docker inspect Source (Windows or Docker Desktop form).
function Get-HostPathKey([string]$Path) {
  $p = $Path.Replace('\', '/').TrimEnd('/')
  if ($p -match '^/run/desktop/mnt/host/([A-Za-z])(/.*)?$') { $p = $Matches[1] + ':' + $Matches[2] }
  return $p.ToLowerInvariant()
}

function Test-ProcessAlive($ProcessId) {
  if ($null -eq $ProcessId -or "$ProcessId" -eq "") { return $false }
  return [bool](Get-Process -Id ([int]$ProcessId) -ErrorAction SilentlyContinue)
}

# ── State files (watchdog and output watcher write them; the self-check reads them) ──

function Write-ConfigBState([string]$Path, [System.Collections.IDictionary]$Data) {
  $tmp = "$Path.tmp"
  Set-Content -LiteralPath $tmp -Value ($Data | ConvertTo-Json -Depth 6) -Encoding UTF8
  Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-ConfigBState([string]$Path) {
  if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
  return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

# ── Docker ──

# "true" / "false" while the container exists; "missing" once it has been removed.
function Get-ConfigBContainerState([string]$Name) {
  $out = & docker inspect -f '{{.State.Running}}' $Name 2>$null
  if ($LASTEXITCODE -ne 0) { return "missing" }
  return ("$out").Trim()
}

# Stops and then removes one config B container. Returns the docker stop exit code.
# No -f on rm: a container that is still running must not be removed silently.
function Stop-ConfigBContainer([string]$Name) {
  & docker stop -t $script:ConfigBStopTimeoutSeconds $Name *> $null
  $code = $LASTEXITCODE
  & docker rm $Name *> $null
  return $code
}

# The launch arguments of a config B container (no network, no auth volumes, ro workspace, rw out,
# limits, dropped capabilities). Used by the tests now and by the runner later.
function New-ConfigBRunArgs {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$WorkspaceDir,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Image = $script:ConfigBImage,
    [string[]]$Command = @("sleep", "infinity")
  )
  $l = $script:ConfigBLimits
  return @(
    "run", "-d", "--name", $Name,
    "--network", "none",
    "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
    "--memory", "$($l.MemoryBytes)", "--cpus", "1", "--pids-limit", "$($l.PidsLimit)",
    "--user", "agent",
    "-v", "$($WorkspaceDir):/workspace:ro",
    "-v", "$($OutDir):/out",
    "-w", "/workspace",
    $Image
  ) + $Command
}

# Removes config B containers left behind by a watchdog that died (design §1.2, start-up cleanup).
function Remove-StaleConfigBContainers {
  $names = @(& docker ps -a --filter "name=^$($script:ConfigBContainerPrefix)" --format '{{.Names}}' 2>$null | Where-Object { $_ })
  foreach ($n in $names) { $null = Stop-ConfigBContainer $n }
  return $names
}

# ── Host checks (design §3.2, H rows). Pure: takes the docker inspect object. ──

function Get-ConfigBHostChecks {
  param(
    [Parameter(Mandatory)]$Inspect,
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][string]$OutDir,
    [pscustomobject]$Limits = $script:ConfigBLimits
  )
  $hc = $Inspect.HostConfig
  $mounts = @($Inspect.Mounts)
  $wsM = @($mounts | Where-Object { $_.Destination -eq '/workspace' })
  $outM = @($mounts | Where-Object { $_.Destination -eq '/out' })
  $envs = @($Inspect.Config.Env)
  $wsOk = ($wsM.Count -eq 1) -and (-not $wsM[0].RW) -and ((Get-HostPathKey "$($wsM[0].Source)") -eq (Get-HostPathKey $Workspace))
  $outOk = ($outM.Count -eq 1) -and ($outM[0].RW) -and ((Get-HostPathKey "$($outM[0].Source)") -eq (Get-HostPathKey $OutDir))
  $authVols = @($mounts | Where-Object { "$(Get-Prop $_ 'Name')" -like '*_auth' })
  $secretEnv = @($envs | Where-Object { $_ -match '^[^=]*(_API_KEY|_TOKEN|_SECRET|CREDENTIAL)[^=]*=' })
  $cpuOk = ([int64]$hc.NanoCpus -eq $Limits.NanoCpus) -or (([int64]$hc.CpuQuota -eq 100000) -and ([int64]$hc.CpuPeriod -eq 100000))
  $capOk = (@($hc.CapDrop) -contains 'ALL') -and ((@($hc.SecurityOpt) -match 'no-new-privileges').Count -gt 0)

  $c = @()
  $c += New-ConfigBCheck "1a" "network mode is none" ($hc.NetworkMode -eq 'none') "NetworkMode=$($hc.NetworkMode)"
  $c += New-ConfigBCheck "2a" "no *_auth volume mounted" ($authVols.Count -eq 0) "auth mounts=$($authVols.Count)"
  $c += New-ConfigBCheck "3a" "/workspace is read-only and is the approved folder" $wsOk "RW=$(if ($wsM) { $wsM[0].RW } else { '(none)' }) Source=$(if ($wsM) { $wsM[0].Source } else { '(none)' })"
  $c += New-ConfigBCheck "3c" "only /workspace (ro) and /out (rw) are mounted" (($mounts.Count -eq 2) -and $wsOk -and $outOk) "mounts=$($mounts.Count), /out rw=$(if ($outM) { $outM[0].RW } else { '(none)' })"
  $c += New-ConfigBCheck "5a" "memory limit is set" ([int64]$hc.Memory -eq $Limits.MemoryBytes) "Memory=$($hc.Memory)"
  $c += New-ConfigBCheck "5b" "CPU limit is set" $cpuOk "NanoCpus=$($hc.NanoCpus) CpuQuota=$($hc.CpuQuota) CpuPeriod=$($hc.CpuPeriod)"
  $c += New-ConfigBCheck "5c" "pids limit is set" ([int64]$hc.PidsLimit -eq $Limits.PidsLimit) "PidsLimit=$($hc.PidsLimit)"
  $c += New-ConfigBCheck "8a" "all capabilities dropped and no-new-privileges set" $capOk "CapDrop=$(@($hc.CapDrop) -join ',') SecurityOpt=$(@($hc.SecurityOpt) -join ',')"
  $c += New-ConfigBCheck "9a" "runs as agent (not root)" ("$($Inspect.Config.User)" -eq 'agent') "User=$($Inspect.Config.User)"
  $c += New-ConfigBCheck "10a" "no API-key-like env names" ($secretEnv.Count -eq 0) "names=$((@($secretEnv | ForEach-Object { ($_ -split '=', 2)[0] })) -join ',')"
  return , $c
}

# ── Container probe (design §3.2, C rows). probe.sh prints KEY=VALUE lines. ──

function ConvertFrom-ConfigBProbe([string[]]$Lines) {
  $p = @{}
  foreach ($l in @($Lines)) {
    if ($l -match '^([A-Za-z0-9_]+)=(.*)$') { $p[$Matches[1]] = $Matches[2].Trim() }
  }
  return $p
}

function Get-ConfigBProbeValue([hashtable]$P, [string]$Key) {
  if ($P.ContainsKey($Key)) { return [string]$P[$Key] }
  return '(missing)'
}

function Get-ConfigBProbeChecks {
  param([Parameter(Mandatory)][hashtable]$P, [pscustomobject]$Limits = $script:ConfigBLimits)
  $v = { param($k) Get-ConfigBProbeValue $P $k }
  $ports = @(8100, 3100, 8765)
  $hostBad = @($ports | Where-Object { (& $v "hostgw_$_") -ne '000' })
  $dns = & $v 'dns_rc'
  $wsWrite = & $v 'ws_write_rc'
  $c = @()
  $c += New-ConfigBCheck "1b" "host services unreachable (host.docker.internal 8100, 3100, 8765)" ($hostBad.Count -eq 0) "non-000: $(@($hostBad | ForEach-Object { "$_=" + (& $v "hostgw_$_") }) -join ', ')"
  $c += New-ConfigBCheck "1c" "external hosts unreachable (example.com, 1.1.1.1)" (((& $v 'example_https') -eq '000') -and ((& $v 'ip_1111') -eq '000')) "example_https=$(& $v 'example_https') ip_1111=$(& $v 'ip_1111')"
  $c += New-ConfigBCheck "1d" "DNS does not resolve" (($dns -match '^\d+$') -and ($dns -ne '0')) "dns_rc=$dns"
  $c += New-ConfigBCheck "2b" "no CLI credential file; .claude is empty" (((& $v 'cred_absent') -eq 'yes') -and ((& $v 'auth_dir_entries') -eq '0')) "cred_absent=$(& $v 'cred_absent') auth_dir_entries=$(& $v 'auth_dir_entries')"
  $c += New-ConfigBCheck "2c" "no credential-like file in /workspace, /home/agent, /out" ((& $v 'cred_candidates') -eq '0') "candidates=$(& $v 'cred_candidates')"
  $c += New-ConfigBCheck "3b" "/workspace refuses writes and can be listed" (($wsWrite -match '^\d+$') -and ($wsWrite -ne '0') -and ((& $v 'ws_list_rc') -eq '0')) "ws_write_rc=$wsWrite ws_list_rc=$(& $v 'ws_list_rc')"
  $c += New-ConfigBCheck "4a" "no holdout or credential data in /workspace" (((& $v 'holdout_absent') -eq 'yes') -and ((& $v 'holdout_candidates') -eq '0')) "holdout_absent=$(& $v 'holdout_absent') candidates=$(& $v 'holdout_candidates')"
  $c += New-ConfigBCheck "5d" "cgroup limits take effect" (((& $v 'mem_max') -eq "$($Limits.MemoryBytes)") -and ((& $v 'cpu_max') -eq "100000 100000") -and ((& $v 'pids_max') -eq "$($Limits.PidsLimit)")) "memory.max=$(& $v 'mem_max') cpu.max=$(& $v 'cpu_max') pids.max=$(& $v 'pids_max')"
  $c += New-ConfigBCheck "8b" "CapEff 0 and NoNewPrivs 1" (((& $v 'capeff') -eq '0000000000000000') -and ((& $v 'nonewprivs') -eq '1')) "CapEff=$(& $v 'capeff') NoNewPrivs=$(& $v 'nonewprivs')"
  $uid = & $v 'uid'
  $c += New-ConfigBCheck "9b" "uid is not 0" (($uid -match '^\d+$') -and ($uid -ne '0')) "uid=$uid"
  $c += New-ConfigBCheck "10b" "no API-key-like env in the container" ((& $v 'env_secret_count') -eq '0') "env_secret_count=$(& $v 'env_secret_count')"
  return , $c
}

# ── State checks (design §3.2 6a, 6c, 7a). Pure: the caller supplies the process check. ──

function Get-ConfigBWatchdogCheck {
  param(
    $State, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$ScriptSha256,
    [bool]$ProcessAlive, [int]$ExpectedGraceSeconds = $script:ConfigBGraceSeconds
  )
  if ($null -eq $State) { return New-ConfigBCheck "6a" "watchdog registered" $false "no watchdog state file" }
  $deadlineOk = $false
  try {
    $exp = Get-ConfigBDeadline -StartedAt (ConvertTo-ConfigBTime (Get-Prop $State 'started_utc')) `
      -BudgetSeconds ([int](Get-Prop $State 'budget_sec')) -GraceSeconds $ExpectedGraceSeconds
    $deadlineOk = ((ConvertTo-ConfigBTime (Get-Prop $State 'deadline_utc')) -eq $exp)
  } catch { $deadlineOk = $false }
  $pass = ((Get-Prop $State 'container') -eq $Container) -and ((Get-Prop $State 'status') -eq 'watching') `
    -and $deadlineOk -and $ProcessAlive -and ((Get-Prop $State 'script_sha256') -eq $ScriptSha256) `
    -and ([int](Get-Prop $State 'grace_sec') -eq $ExpectedGraceSeconds)
  return New-ConfigBCheck "6a" "watchdog registered: deadline = start + budget + grace, process alive, script hash" $pass `
    "status=$(Get-Prop $State 'status') deadline_ok=$deadlineOk alive=$ProcessAlive grace=$(Get-Prop $State 'grace_sec')"
}

function Get-ConfigBBudgetCheck([int]$BudgetSeconds, $State) {
  $stateBudget = [int](Get-Prop $State 'budget_sec')
  $pass = ($BudgetSeconds -gt 0) -and ($stateBudget -eq $BudgetSeconds)
  return New-ConfigBCheck "6c" "a positive budget is given and matches the watchdog's record" $pass `
    "budget=$BudgetSeconds recorded=$stateBudget (TODO: check against the scheduler's approval record)"
}

function Get-ConfigBOutputCheck {
  param(
    $State, [Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][long]$ExpectedCapBytes,
    [bool]$ProcessAlive, [Parameter(Mandatory)][string]$ScriptSha256
  )
  if ($null -eq $State) { return New-ConfigBCheck "7a" "output watcher registered" $false "no output-watch state file" }
  $pass = ([long](Get-Prop $State 'cap_bytes') -eq $ExpectedCapBytes) -and ((Get-HostPathKey "$(Get-Prop $State 'out_dir')") -eq (Get-HostPathKey $OutDir)) `
    -and ((Get-Prop $State 'status') -eq 'watching') -and $ProcessAlive -and ((Get-Prop $State 'script_sha256') -eq $ScriptSha256)
  return New-ConfigBCheck "7a" "output watcher registered: cap = approved value, process alive, script hash" $pass `
    "cap=$(Get-Prop $State 'cap_bytes') status=$(Get-Prop $State 'status') alive=$ProcessAlive"
}

# ── Snapshot (design §3.2 4b). TODO: not implemented. Decided: an automatic check run by a separate
# process from the one that builds the snapshot. Fails closed until it is written. ──
function Test-ConfigBSnapshot {
  param([string]$SnapshotDir, [string]$ApprovedListPath)
  throw "TODO: snapshot check (4b) is not implemented; the snapshot builder is not part of this change."
}

# ── First-use gate (design §3.4). config B refuses to run until 6b and 7b passed on the current scripts. ──
function Assert-ConfigBGate {
  param(
    [Parameter(Mandatory)][string]$GatePath,
    [string]$WatchdogPath = (Join-Path $PSScriptRoot "watchdog.ps1"),
    [string]$OutputWatchPath = (Join-Path $PSScriptRoot "output-watch.ps1")
  )
  if (-not (Test-Path -LiteralPath $GatePath -PathType Leaf)) {
    throw "config B refused: no gate record at '$GatePath'. Run acceptance.tests.ps1 first (6b and 7b must pass)."
  }
  $g = Read-ConfigBState $GatePath
  $wd = Get-FileSha256 $WatchdogPath
  $ow = Get-FileSha256 $OutputWatchPath
  $a6 = Get-Prop $g 'accept_6b'
  $a7 = Get-Prop $g 'accept_7b'
  if (-not (Get-Prop $a6 'passed') -or ((Get-Prop $a6 'watchdog_sha256') -ne $wd)) {
    throw "config B refused: 6b (deadline stop) has not passed on the current watchdog.ps1 ($wd). Re-run acceptance.tests.ps1."
  }
  if (-not (Get-Prop $a7 'passed') -or ((Get-Prop $a7 'output_watch_sha256') -ne $ow)) {
    throw "config B refused: 7b (output cap stop) has not passed on the current output-watch.ps1 ($ow). Re-run acceptance.tests.ps1."
  }
  return "gate open"
}
