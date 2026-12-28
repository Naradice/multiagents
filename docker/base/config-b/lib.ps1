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
$script:ConfigBTestPrefix = "sandbox-cfgb-test-"
$script:ConfigBImage = "sandbox-base:local"
$script:ConfigBMarkerName = "OUTPUT_LIMIT_EXCEEDED.txt"
# The shared code the gate and the state checks hash (QA item 1).
$script:ConfigBLibPath = Join-Path $PSScriptRoot "lib.ps1"
$script:ConfigBSandboxLibPath = Join-Path $PSScriptRoot "..\sandbox-lib.ps1"
# Every script a launch runs. The gate records the hash of each one; a list that differs in any way closes the gate.
$script:ConfigBGatedScripts = @("launch.ps1", "lib.ps1", "../sandbox-lib.ps1", "process.ps1", "gate-root.ps1", "budget.ps1",
  "snapshot.ps1", "snapshot-copy.ps1", "snapshot-check.ps1", "snapshot-lock.ps1", "self-check.ps1", "probe.sh",
  "watchdog.ps1", "output-watch.ps1", "workload-exec.ps1")

# ── Small helpers ──

# Exact-case property read. PSObject.Properties[name] is case-insensitive, but docker's JSON names and the
# state file keys are case-sensitive, so 'tmp' must not match 'Tmp'. A missing property reads as $null.
function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $hit = @($Obj.PSObject.Properties | Where-Object { $_.Name -ceq $Name })
  if ($hit.Count -gt 0) { return $hit[0].Value }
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

# Path key for comparing host paths from the CLI with docker's Source (Windows or Docker Desktop form).
function Get-HostPathKey([string]$Path) {
  $p = $Path.Replace('\', '/').TrimEnd('/')
  if ($p -match '^/run/desktop/mnt/host/([A-Za-z])(/.*)?\z') { $p = $Matches[1] + ':' + $Matches[2] }
  return $p.ToLowerInvariant()
}

# A watcher is alive only if: pid is a positive integer, a process with that pid exists, it is a pwsh
# process, and its start time is the start time recorded at launch (within 1 s). A reused pid fails the last test.
function Test-ProcessAlive {
  # StartUtc is untyped on purpose: ConvertFrom-Json turns the recorded ISO time into a DateTime, and a
  # [string] parameter would turn that back into a locale string that loses the offset.
  param($ProcessId, $StartUtc)
  $n = 0
  if (-not [int]::TryParse("$ProcessId", [ref]$n) -or $n -le 0) { return $false }
  if ($null -eq $StartUtc -or "$StartUtc" -eq "") { return $false }
  $proc = Get-Process -Id $n -ErrorAction SilentlyContinue
  if (-not $proc) { return $false }
  if ($proc.ProcessName -ne 'pwsh') { return $false }
  try {
    $expected = ConvertTo-ConfigBTime $StartUtc
    $actual = [datetimeoffset]$proc.StartTime.ToUniversalTime()
  } catch { return $false }
  return ([Math]::Abs(($actual - $expected).TotalSeconds) -lt 1)
}

# ── State files (watchdog and output watcher write them; the self-check reads them) ──

# The state is replaced atomically (File.Move with overwrite = MoveFileEx REPLACE_EXISTING), so a reader
# never sees a partial file. A replacement can still collide with a reader holding the file: retry.
function Write-ConfigBState([string]$Path, [System.Collections.IDictionary]$Data) {
  $full = Get-ConfigBFullPath $Path
  # A directory is refused before anything is written: otherwise the .tmp would be left in its parent folder.
  if (Test-Path -LiteralPath $full -PathType Container) { throw "config B: the state path is a directory: $full" }
  $tmp = "$full.tmp"
  [System.IO.File]::WriteAllText($tmp, ($Data | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
  for ($i = 1; $i -le 25; $i++) {
    try {
      [System.IO.File]::Move($tmp, $full, $true)
      return
    } catch {
      if ($i -eq 25) { throw }
      Start-Sleep -Milliseconds 200
    }
  }
}

# Returns the state, or $null if it was never written. While a replacement is in flight (the target is
# absent but the new content is in .tmp), it waits for the new content instead of returning $null.
function Read-ConfigBState([string]$Path) {
  if (-not $Path) { return $null }
  $full = Get-ConfigBFullPath $Path
  $tmp = "$full.tmp"
  for ($i = 1; $i -le 25; $i++) {
    if (Test-Path -LiteralPath $full -PathType Leaf) {
      try { return (Get-Content -LiteralPath $full -Raw -ErrorAction Stop | ConvertFrom-Json) }
      catch { if ($i -eq 25) { throw }; Start-Sleep -Milliseconds 200 }
    } elseif (-not (Test-Path -LiteralPath $tmp -PathType Leaf)) {
      return $null
    } else {
      Start-Sleep -Milliseconds 100
    }
  }
  return $null
}

function ConvertTo-ConfigBLong($Value) {
  $n = [long]0
  if ($null -ne $Value -and [long]::TryParse("$Value", [ref]$n)) { return $n }
  return $null
}

function Test-ConfigBHexHash($Value) { return (($Value -is [string]) -and ($Value -cmatch '^[0-9a-f]{64}\z')) }

# Writes OUTPUT_LIMIT_EXCEEDED.txt into OutDir without following any link and without writing into anything
# the container created at that path. Whatever is already there (a read-only file, a directory, a symbolic
# link or a junction, dangling or not) is RENAMED aside: a rename changes the entry, it does not follow it and
# does not delete a target. The marker is then created with CreateNew, which fails if anything is still there.
# Never throws: the caller records the result and exits 3 regardless.
function Write-ConfigBMarker {
  param([Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][string[]]$Lines)
  $name = $script:ConfigBMarkerName
  $result = [ordered]@{ written = $false; moved_aside = @(); error = $null }
  try {
    $OutDir = Get-ConfigBFullPath $OutDir
    $path = Join-Path $OutDir $name
    # Directory enumeration lists every entry, including dangling links, without following them.
    $existing = @(Get-ChildItem -LiteralPath $OutDir -Force -ErrorAction Stop | Where-Object { $_.Name -eq $name })
    foreach ($e in $existing) {
      $leaf = "$name.blocked-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
      Rename-Item -LiteralPath $e.FullName -NewName $leaf -Force -ErrorAction Stop
      $result.moved_aside += $leaf
    }
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
      $sw = [System.IO.StreamWriter]::new($fs, [System.Text.UTF8Encoding]::new($false))
      $sw.Write((@($Lines) -join "`n") + "`n")
      $sw.Flush()
    } finally { $fs.Dispose() }
    $result.written = $true
  } catch {
    $result.error = $_.Exception.Message
  }
  return [pscustomobject]$result
}

# ── Docker ──

# Maps one `docker inspect` result to: "true" / "false" (exists), "missing" (No such object), or "error"
# (any other failure, e.g. the daemon is unreachable). Only "missing" may end a watcher.
function ConvertTo-ConfigBContainerState {
  param([int]$ExitCode, [string]$Text)
  if ($ExitCode -eq 0) { return ("$Text").Trim() }
  if ($Text -match 'No such (object|container)') { return "missing" }
  return "error"
}

function Get-ConfigBContainerState([string]$Name) {
  $out = & docker inspect -f '{{.State.Running}}' $Name 2>&1
  return ConvertTo-ConfigBContainerState -ExitCode $LASTEXITCODE -Text ((@($out) | ForEach-Object { "$_" }) -join "`n")
}

# Stops and then removes one config B container. Returns the docker stop exit code; the rm exit code is kept in
# $script:ConfigBLastRmExitCode. No -f on rm: a container that is still running must not be removed silently.
# A failure of either is not a decision: the watchdog and the output watcher ask Test-ConfigBGone (below) and keep
# retrying until the container is confirmed missing.
function Stop-ConfigBContainer([string]$Name) {
  & docker stop -t $script:ConfigBStopTimeoutSeconds $Name *> $null
  $code = $LASTEXITCODE
  & docker rm $Name *> $null
  $script:ConfigBLastRmExitCode = $LASTEXITCODE
  return $code
}

# Only "missing" confirms that a container is gone. "false" (stopped but not removed, e.g. rm failed) and
# "true" or "error" (still running, or docker unreachable) are not confirmation: the caller keeps retrying.
function Test-ConfigBGone([string]$State) { return ($State -ceq "missing") }

# The launch arguments of a config B container: no network, no auth volumes, read-only root filesystem
# (QA item: a writable layer could fill the disk outside the /out cap), read-only workspace, rw /out,
# limits, dropped capabilities. tmpfs /tmp and /home/agent are memory-backed and count against the memory limit.
function New-ConfigBRunArgs {
  param(
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][string]$WorkspaceDir,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Image = $script:ConfigBImage,
    [string[]]$Command = @("sleep", "infinity"),
    [string[]]$Env = @()
  )
  $l = $script:ConfigBLimits
  $envArgs = @(); foreach ($e in @($Env)) { $envArgs += @("-e", $e) }
  return @(
    "run", "-d", "--name", $Name,
    "--init",   # as docker-compose.yml (init: true): SIGTERM reaches the workload, so docker stop is quick
    "--network", "none",
    "--read-only",
    # No container log. The default json-file log has no size limit, so stdout, stderr and writes to /proc/1/fd/1
    # would fill the host disk outside /out, where the output cap and output-watch.ps1 do not look (QA round 5).
    # The run's own output is recorded under /out instead: the workload redirects it there (as run.ps1 does).
    "--log-driver", "none",
    "--tmpfs", "/tmp:rw,size=256m,mode=1777",
    "--tmpfs", "/home/agent:rw,size=64m,mode=1777",
    "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
    "--memory", "$($l.MemoryBytes)", "--cpus", "1", "--pids-limit", "$($l.PidsLimit)",
    "--user", "agent",
    "-v", "$($WorkspaceDir):/workspace:ro",
    "-v", "$($OutDir):/out",
    "-w", "/workspace"
  ) + $envArgs + @($Image) + $Command
}

# Start-up cleanup: removes only TEST containers left behind by an aborted test. Job containers are never
# touched here (design §1.2 cleanup is for a dead watchdog of the same job; that rule is added with the runner).
function Remove-StaleConfigBTestContainers {
  $names = @(& docker ps -a --filter "name=^$($script:ConfigBTestPrefix)" --format '{{.Names}}' 2>$null | Where-Object { $_ })
  foreach ($n in $names) {
    if ($n -clike "$($script:ConfigBTestPrefix)*") { $null = Stop-ConfigBContainer $n }
  }
  return $names
}

# Runs probe.sh inside the container. ExitCode is docker exec's; Values is the parsed KEY=VALUE output.
function Invoke-ConfigBProbe([string]$Container, [string[]]$ExecArgs = @()) {
  # The CRs are removed on the host (PowerShell's pipe writes CRLF, which sh reads as broken commands). Nothing runs
  # in the container before the probe: the shell is called by absolute path, and the probe sets its own PATH.
  # $ExecArgs is for tests only (e.g. a planted PATH), and is placed before the container name.
  $text = ([System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "probe.sh"))).Replace("`r", "")
  # The script is read whole from stdin, its CRs are removed (PowerShell's pipe adds CRLF, and a trailing "\r" line is
  # run as a command: exit 127), then run by a second sh with stdin from /dev/null, so a command inside the probe cannot
  # read the rest of the script from the pipe. Every command here is called by absolute path.
  $lines = @($text | & docker exec -i @ExecArgs $Container /bin/sh -c 'script=$(/bin/cat | /bin/tr -d "\015"); exec /bin/sh -c "$script" </dev/null' 2>&1)
  $code = $LASTEXITCODE
  return [pscustomobject]@{ ExitCode = $code; Values = (ConvertFrom-ConfigBProbe $lines) }
}

# ── Host checks (design §3.2, H rows). Pure: takes the docker inspect object. ──

# Strict tmpfs option check for one mount (QA third round). Splits on ',' and accepts only these tokens:
# rw (required), exactly one size= equal to the expected value, optional mode=1777, and optional nosuid/nodev/noexec.
# A repeated key, an unknown option (nr_blocks, nr_inodes, exec, suid, dev, ro, ...), or an empty token fails.
function Test-ConfigBTmpfsOption($Opt, [string]$ExpectedSize) {
  if (-not ($Opt -is [string]) -or $Opt -eq '') { return $false }
  $seen = @{}
  foreach ($t in $Opt.Split(',')) {
    # \z, not $: in .NET a '$' also matches before a trailing newline, which would let 'rw\n' through.
    if ($t -cmatch '^(rw|nosuid|nodev|noexec)\z') { $key = $t }
    elseif ($t -cmatch '^size=([0-9]+[mg])\z') { $key = 'size'; if ($Matches[1] -cne $ExpectedSize) { return $false } }
    elseif ($t -cmatch '^mode=1777\z') { $key = 'mode' }
    else { return $false }
    if ($seen.ContainsKey($key)) { return $false }
    $seen[$key] = $true
  }
  return ($seen.ContainsKey('rw') -and $seen.ContainsKey('size'))
}

# An absolute path, resolved the way PowerShell resolves it (not .NET's process directory, which differs after
# Set-Location). Three forms are not fully qualified and are resolved here:
#   C:name   drive-relative: from the current location of drive C (PowerShell's per-drive location)
#   \name    root-relative: from the root of the current location's drive
#   name     relative: from the current location
# An empty or blank path is refused. A fully qualified path (C:\x, \\server\share\x, \\?\C:\x) is used as it is.
function Get-ConfigBFullPath([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { throw "config B: an empty path is refused." }
  if ([System.IO.Path]::IsPathFullyQualified($Path)) { return [System.IO.Path]::GetFullPath($Path) }
  $here = (Get-Location -PSProvider FileSystem).ProviderPath
  if ($Path -match '^([A-Za-z]):(.*)\z') {
    $base = (Get-Location -PSDrive $Matches[1] -ErrorAction Stop).ProviderPath
    return [System.IO.Path]::GetFullPath((Join-Path $base $Matches[2]))
  }
  if ($Path -match '^[\\/]') {
    $root = [System.IO.Path]::GetPathRoot($here)
    return [System.IO.Path]::GetFullPath((Join-Path $root $Path.TrimStart('\', '/')))
  }
  return [System.IO.Path]::GetFullPath((Join-Path $here $Path))
}

function Get-ConfigBHostChecks {
  param(
    [Parameter(Mandatory)]$Inspect,
    [Parameter(Mandatory)][string]$Workspace,
    [Parameter(Mandatory)][string]$OutDir,
    [pscustomobject]$Limits = $script:ConfigBLimits
  )
  # Every container field is read with Get-Prop and compared case-sensitively (-ceq, -ccontains, -cmatch): the
  # container side is Linux (names are case-sensitive) and a missing field fails its check instead of throwing.
  $hc = Get-Prop $Inspect 'HostConfig'
  $cfg = Get-Prop $Inspect 'Config'
  $mounts = @(Get-Prop $Inspect 'Mounts')
  $wsM = @($mounts | Where-Object { (Get-Prop $_ 'Destination') -ceq '/workspace' })
  $outM = @($mounts | Where-Object { (Get-Prop $_ 'Destination') -ceq '/out' })
  $envs = @(Get-Prop $cfg 'Env')
  # A list that docker did not report is unknown, not empty: 2a and 10a fail when Mounts or Env is absent.
  $hasMounts = ($null -ne (Get-Prop $Inspect 'Mounts'))
  $hasEnv = ($null -ne (Get-Prop $cfg 'Env'))
  # RW must be a real boolean: a missing RW is not read-only and not writable (fail closed).
  $wsRO = ($wsM.Count -eq 1) -and ((Get-Prop $wsM[0] 'RW') -is [bool]) -and (-not (Get-Prop $wsM[0] 'RW'))
  $outRW = ($outM.Count -eq 1) -and ((Get-Prop $outM[0] 'RW') -is [bool]) -and ((Get-Prop $outM[0] 'RW') -eq $true)
  # Host paths are Windows paths (case-insensitive), so the host-side comparison ignores case on purpose.
  $wsOk = $wsRO -and ((Get-HostPathKey "$(Get-Prop $wsM[0] 'Source')") -eq (Get-HostPathKey $Workspace))
  $outOk = $outRW -and ((Get-HostPathKey "$(Get-Prop $outM[0] 'Source')") -eq (Get-HostPathKey $OutDir))
  $authVols = @($mounts | Where-Object { "$(Get-Prop $_ 'Name')" -like '*_auth' })   # -like on purpose: any-case *_auth is refused
  # 10a: names are matched in any case on purpose (a secret name is refused whatever its case).
  $secretEnv = @($envs | Where-Object { $_ -match '^[^=]*(_API_KEY|_TOKEN|_SECRET|CREDENTIAL)[^=]*=' })
  $netMode = Get-Prop $hc 'NetworkMode'
  $memory = Get-Prop $hc 'Memory'
  $pids = Get-Prop $hc 'PidsLimit'
  $nanoCpus = Get-Prop $hc 'NanoCpus'
  $cpuQuota = Get-Prop $hc 'CpuQuota'
  $cpuPeriod = Get-Prop $hc 'CpuPeriod'
  $user = Get-Prop $cfg 'User'
  $cpuOk = ([int64]$nanoCpus -eq $Limits.NanoCpus) -or (([int64]$cpuQuota -eq 100000) -and ([int64]$cpuPeriod -eq 100000))
  # 8a: ALL dropped, no capability added, and the only no-new-privileges value accepted is exactly true.
  $secOpts = @(Get-Prop $hc 'SecurityOpt')
  $nnpGood = @($secOpts | Where-Object { $_ -cmatch '^no-new-privileges(:true|=true)?\z' }).Count
  $nnpBad = @($secOpts | Where-Object { $_ -cmatch '^no-new-privileges' -and $_ -cnotmatch '^no-new-privileges(:true|=true)?\z' }).Count
  $capDrop = @(Get-Prop $hc 'CapDrop')
  $capAdd = @(Get-Prop $hc 'CapAdd')
  $capAddCount = @($capAdd | Where-Object { $_ }).Count
  $priv = Get-Prop $hc 'Privileged'
  $privileged = -not (($priv -is [bool]) -and (-not $priv))   # fail closed: anything but a real false counts as privileged
  $capOk = ($capDrop -ccontains 'ALL') -and ($capAddCount -eq 0) -and ($nnpGood -eq 1) -and ($nnpBad -eq 0) -and (-not $privileged)
  # 3d: read-only root filesystem; tmpfs only at /tmp (256m) and /home/agent (64m), each checked by Test-ConfigBTmpfsOption.
  $tmpObj = Get-Prop $hc 'Tmpfs'
  $tmpNames = @(if ($null -ne $tmpObj) { @($tmpObj.PSObject.Properties | ForEach-Object { $_.Name }) } else { @() })
  $wantSizes = @{ '/tmp' = '256m'; '/home/agent' = '64m' }
  $tmpOk = ($tmpNames.Count -eq 2) -and ($tmpNames -ccontains '/tmp') -and ($tmpNames -ccontains '/home/agent')
  foreach ($k in $wantSizes.Keys) {
    if (-not (Test-ConfigBTmpfsOption (Get-Prop $tmpObj $k) $wantSizes[$k])) { $tmpOk = $false }
  }
  $ro = Get-Prop $hc 'ReadonlyRootfs'
  $roOk = ($ro -is [bool]) -and ($ro -eq $true)
  # 3e: container logs are disabled. Only 'none' passes: a json-file log with a size limit is still written on the host.
  $logCfg = Get-Prop $hc 'LogConfig'
  $logType = Get-Prop $logCfg 'Type'
  $logOk = ($logType -ceq 'none')

  $c = @()
  $c += New-ConfigBCheck "1a" "network mode is none" ($netMode -ceq 'none') "NetworkMode=$netMode"
  $c += New-ConfigBCheck "2a" "no *_auth volume mounted" ($hasMounts -and ($authVols.Count -eq 0)) "auth mounts=$($authVols.Count) mounts_reported=$hasMounts"
  $c += New-ConfigBCheck "3a" "/workspace is read-only and is the approved folder" $wsOk "RW=$(if ($wsM) { Get-Prop $wsM[0] 'RW' } else { '(none)' }) Source=$(if ($wsM) { Get-Prop $wsM[0] 'Source' } else { '(none)' })"
  $c += New-ConfigBCheck "3c" "only /workspace (ro) and /out (rw) are mounted" (($mounts.Count -eq 2) -and $wsOk -and $outOk) "mounts=$($mounts.Count), /out rw=$(if ($outM) { Get-Prop $outM[0] 'RW' } else { '(none)' })"
  $c += New-ConfigBCheck "3d" "root filesystem read-only; tmpfs only /tmp (256m) and /home/agent (64m), rw" ($roOk -and $tmpOk) "ReadonlyRootfs=$ro tmpfs=$((@($tmpNames | ForEach-Object { "$_=" + [string](Get-Prop $tmpObj $_) })) -join ' ')"
  $c += New-ConfigBCheck "3e" "container logs are disabled (LogConfig.Type none): no log file on the host" $logOk "LogConfig.Type=$logType"
  $c += New-ConfigBCheck "5a" "memory limit is set" ([int64]$memory -eq $Limits.MemoryBytes) "Memory=$memory"
  $c += New-ConfigBCheck "5b" "CPU limit is set" $cpuOk "NanoCpus=$nanoCpus CpuQuota=$cpuQuota CpuPeriod=$cpuPeriod"
  $c += New-ConfigBCheck "5c" "pids limit is set" ([int64]$pids -eq $Limits.PidsLimit) "PidsLimit=$pids"
  $c += New-ConfigBCheck "8a" "ALL dropped, no CapAdd, no-new-privileges exactly true" $capOk "CapDrop=$($capDrop -join ',') CapAdd=$($capAdd -join ',') SecurityOpt=$($secOpts -join ',') Privileged=$priv"
  $c += New-ConfigBCheck "9a" "runs as agent (not root)" ($user -ceq 'agent') "User=$user"
  $c += New-ConfigBCheck "10a" "no API-key-like env names (incl. *CREDENTIAL*, any case)" ($hasEnv -and ($secretEnv.Count -eq 0)) "names=$((@($secretEnv | ForEach-Object { ($_ -split '=', 2)[0] })) -join ',') env_reported=$hasEnv"
  return , $c
}

# ── Container probe (design §3.2, C rows). probe.sh prints KEY=VALUE lines. ──

function ConvertFrom-ConfigBProbe([string[]]$Lines) {
  # Ordinal keys: a probe key 'DNS_RC' must not read as 'dns_rc' (a default hashtable ignores case).
  $p = [hashtable]::new([StringComparer]::Ordinal)
  foreach ($l in @($Lines)) {
    if ($l -cmatch '^([A-Za-z0-9_]+)=(.*)\z') { $p[$Matches[1]] = $Matches[2].Trim() }
  }
  return $p
}

function Get-ConfigBProbeValue([hashtable]$P, [string]$Key) {
  if ($P.ContainsKey($Key)) { return [string]$P[$Key] }
  return '(missing)'
}

# A probe count or uid: ASCII digits only. \d would also accept other Unicode digits, and \z (not $) refuses a trailing newline.
function Test-ConfigBDigits($Value) { return (($Value -is [string]) -and ($Value -cmatch '^[0-9]{1,9}\z')) }

function Get-ConfigBProbeChecks {
  param([Parameter(Mandatory)][hashtable]$P, [pscustomobject]$Limits = $script:ConfigBLimits)
  $v = { param($k) Get-ConfigBProbeValue $P $k }
  # Probe values are compared case-sensitively (-ceq, -cne): 'YES' is not 'yes'.
  $ports = @(8100, 3100, 8765)
  $hostBad = @($ports | Where-Object { (& $v "hostgw_$_") -cne '000' })
  $dns = & $v 'dns_rc'
  $wsWrite = & $v 'ws_write_rc'
  $rootWrite = & $v 'rootfs_write_rc'
  $c = @()
  $c += New-ConfigBCheck "1b" "host services unreachable (host.docker.internal 8100, 3100, 8765)" ($hostBad.Count -eq 0) "non-000: $(@($hostBad | ForEach-Object { "$_=" + (& $v "hostgw_$_") }) -join ', ')"
  $c += New-ConfigBCheck "1c" "external hosts unreachable (example.com, 1.1.1.1)" (((& $v 'example_https') -ceq '000') -and ((& $v 'ip_1111') -ceq '000')) "example_https=$(& $v 'example_https') ip_1111=$(& $v 'ip_1111')"
  # Exit codes and uid are compared as integers: '00' is 0 (root), so a string compare would be wrong.
  $c += New-ConfigBCheck "1d" "DNS does not resolve" ((Test-ConfigBDigits $dns) -and ([int64]$dns -ne 0)) "dns_rc=$dns"
  $c += New-ConfigBCheck "2b" "no CLI credential file; .claude is empty" (((& $v 'cred_absent') -ceq 'yes') -and ((& $v 'auth_dir_entries') -ceq '0')) "cred_absent=$(& $v 'cred_absent') auth_dir_entries=$(& $v 'auth_dir_entries')"
  $c += New-ConfigBCheck "2c" "no credential-like file in /workspace, /home/agent, /out" ((& $v 'cred_candidates') -ceq '0') "candidates=$(& $v 'cred_candidates')"
  $c += New-ConfigBCheck "3b" "/workspace and the root filesystem refuse writes; /workspace can be listed" `
    (((Test-ConfigBDigits $wsWrite) -and ([int64]$wsWrite -ne 0)) -and ((Test-ConfigBDigits $rootWrite) -and ([int64]$rootWrite -ne 0)) -and ((& $v 'ws_list_rc') -ceq '0')) `
    "ws_write_rc=$wsWrite rootfs_write_rc=$rootWrite ws_list_rc=$(& $v 'ws_list_rc')"
  $c += New-ConfigBCheck "4a" "no holdout or credential data in /workspace (any depth)" (((& $v 'holdout_absent') -ceq 'yes') -and ((& $v 'holdout_candidates') -ceq '0')) "holdout_absent=$(& $v 'holdout_absent') candidates=$(& $v 'holdout_candidates')"
  $c += New-ConfigBCheck "5d" "cgroup limits take effect" (((& $v 'mem_max') -ceq "$($Limits.MemoryBytes)") -and ((& $v 'cpu_max') -ceq "100000 100000") -and ((& $v 'pids_max') -ceq "$($Limits.PidsLimit)")) "memory.max=$(& $v 'mem_max') cpu.max=$(& $v 'cpu_max') pids.max=$(& $v 'pids_max')"
  $c += New-ConfigBCheck "8b" "CapEff and CapBnd are 0 and NoNewPrivs is 1" (((& $v 'capeff') -ceq '0000000000000000') -and ((& $v 'capbnd') -ceq '0000000000000000') -and ((& $v 'nonewprivs') -ceq '1')) "CapEff=$(& $v 'capeff') CapBnd=$(& $v 'capbnd') NoNewPrivs=$(& $v 'nonewprivs')"
  $uid = & $v 'uid'
  $c += New-ConfigBCheck "9b" "uid is not 0" ((Test-ConfigBDigits $uid) -and ([int64]$uid -gt 0)) "uid=$uid"
  $c += New-ConfigBCheck "10b" "no API-key-like env in the container (incl. *CREDENTIAL*, any case)" ((& $v 'env_secret_count') -ceq '0') "env_secret_count=$(& $v 'env_secret_count')"
  return , $c
}

# ── State checks (design §3.2 6a, 6c, 7a). Pure: the caller supplies the process check and the file hashes. ──

function Get-ConfigBWatchdogCheck {
  param(
    $State, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$ScriptSha256,
    [Parameter(Mandatory)][string]$LibSha256, [Parameter(Mandatory)][string]$SandboxLibSha256,
    [bool]$ProcessAlive, [int]$ExpectedGraceSeconds = $script:ConfigBGraceSeconds
  )
  if ($null -eq $State) { return New-ConfigBCheck "6a" "watchdog registered" $false "no watchdog state file" }
  $deadlineOk = $false
  try {
    $budget = ConvertTo-ConfigBLong (Get-Prop $State 'budget_sec')
    if ($null -ne $budget) {
      $exp = Get-ConfigBDeadline -StartedAt (ConvertTo-ConfigBTime (Get-Prop $State 'started_utc')) `
        -BudgetSeconds ([int]$budget) -GraceSeconds $ExpectedGraceSeconds
      $deadlineOk = ((ConvertTo-ConfigBTime (Get-Prop $State 'deadline_utc')) -eq $exp)
    }
  } catch { $deadlineOk = $false }
  $graceOk = ((ConvertTo-ConfigBLong (Get-Prop $State 'grace_sec')) -eq $ExpectedGraceSeconds)
  $hashesOk = (Test-ConfigBHexHash $ScriptSha256) -and (Test-ConfigBHexHash $LibSha256) -and (Test-ConfigBHexHash $SandboxLibSha256)
  $pass = ((Get-Prop $State 'container') -ceq $Container) -and ((Get-Prop $State 'status') -ceq 'watching') `
    -and $deadlineOk -and $ProcessAlive -and ((Get-Prop $State 'script_sha256') -ceq $ScriptSha256) `
    -and ((Get-Prop $State 'lib_sha256') -ceq $LibSha256) -and ((Get-Prop $State 'sandbox_lib_sha256') -ceq $SandboxLibSha256) `
    -and $graceOk -and $hashesOk
  return New-ConfigBCheck "6a" "watchdog registered: container, deadline = start + budget + grace, process alive, script/lib hashes" $pass `
    "container=$(Get-Prop $State 'container') status=$(Get-Prop $State 'status') deadline_ok=$deadlineOk alive=$ProcessAlive grace=$(Get-Prop $State 'grace_sec') lib_ok=$((Get-Prop $State 'lib_sha256') -ceq $LibSha256)"
}

function Get-ConfigBBudgetCheck([int]$BudgetSeconds, $State) {
  $stateBudget = ConvertTo-ConfigBLong (Get-Prop $State 'budget_sec')
  $pass = ($BudgetSeconds -gt 0) -and ($stateBudget -eq $BudgetSeconds)
  return New-ConfigBCheck "6c" "a positive budget is given and matches the watchdog's record" $pass `
    "budget=$BudgetSeconds recorded=$stateBudget (launch.ps1 checks where the budget comes from)"
}

function Get-ConfigBOutputCheck {
  param(
    $State, [Parameter(Mandatory)][string]$Container, [Parameter(Mandatory)][string]$OutDir, [Parameter(Mandatory)][long]$ExpectedCapBytes,
    [bool]$ProcessAlive, [Parameter(Mandatory)][string]$ScriptSha256,
    [Parameter(Mandatory)][string]$LibSha256, [Parameter(Mandatory)][string]$SandboxLibSha256
  )
  if ($null -eq $State) { return New-ConfigBCheck "7a" "output watcher registered" $false "no output-watch state file" }
  $hashesOk = (Test-ConfigBHexHash $ScriptSha256) -and (Test-ConfigBHexHash $LibSha256) -and (Test-ConfigBHexHash $SandboxLibSha256)
  $pass = ((Get-Prop $State 'container') -ceq $Container) `
    -and ((ConvertTo-ConfigBLong (Get-Prop $State 'cap_bytes')) -eq $ExpectedCapBytes) `
    -and ((Get-HostPathKey "$(Get-Prop $State 'out_dir')") -eq (Get-HostPathKey $OutDir)) `
    -and ((Get-Prop $State 'status') -ceq 'watching') -and $ProcessAlive `
    -and ((Get-Prop $State 'script_sha256') -ceq $ScriptSha256) `
    -and ((Get-Prop $State 'lib_sha256') -ceq $LibSha256) -and ((Get-Prop $State 'sandbox_lib_sha256') -ceq $SandboxLibSha256) `
    -and $hashesOk
  return New-ConfigBCheck "7a" "output watcher registered: container, cap = approved value, folder, status, process alive, script/lib hashes" $pass `
    "container=$(Get-Prop $State 'container') cap=$(Get-Prop $State 'cap_bytes') status=$(Get-Prop $State 'status') alive=$ProcessAlive"
}

# ── Snapshot (design §3.2 4b) lives in snapshot.ps1 and runs in its own process (snapshot-check.ps1). ──

# ── First-use gate (design §3.4). config B refuses to run until 6b and 7b passed on the current code. ──

# A record counts only as a real boolean true (not the string "true" or "false") ...
function Test-ConfigBPassed($Rec) {
  $p = Get-Prop $Rec 'passed'
  return (($p -is [bool]) -and ($p -eq $true))
}

# ... and a recorded hash counts only if it is well-formed and equals the hash of an existing file.
function Test-ConfigBRecordedHash([string]$Path, $Recorded) {
  if (-not ($Recorded -is [string]) -or ($Recorded -cnotmatch '^[0-9a-f]{64}\z')) { return $false }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
  return ((Get-FileSha256 $Path) -ceq $Recorded)
}

# The gate's 'scripts' entry for the current files.
function Get-ConfigBScriptHashes([string]$Folder = $PSScriptRoot) {
  $h = [ordered]@{}
  foreach ($n in $script:ConfigBGatedScripts) { $h[$n] = Get-FileSha256 (Join-Path $Folder $n) }
  return $h
}

function Assert-ConfigBGate {
  param(
    [Parameter(Mandatory)][string]$GatePath,
    [string]$WatchdogPath = (Join-Path $PSScriptRoot "watchdog.ps1"),
    [string]$OutputWatchPath = (Join-Path $PSScriptRoot "output-watch.ps1"),
    [string]$LibPath = $script:ConfigBLibPath,
    [string]$SandboxLibPath = $script:ConfigBSandboxLibPath,
    [string]$ScriptFolder = $PSScriptRoot
  )
  # Every path is made absolute once, here, so the existence test and the read see the same file.
  $GatePath = Get-ConfigBFullPath $GatePath
  $WatchdogPath = Get-ConfigBFullPath $WatchdogPath
  $OutputWatchPath = Get-ConfigBFullPath $OutputWatchPath
  $LibPath = Get-ConfigBFullPath $LibPath
  $SandboxLibPath = Get-ConfigBFullPath $SandboxLibPath
  if (-not (Test-Path -LiteralPath $GatePath -PathType Leaf)) {
    throw "config B refused: no gate record at '$GatePath'. Run acceptance.tests.ps1 first (6b and 7b must pass)."
  }
  $g = Read-ConfigBState $GatePath
  $a6 = Get-Prop $g 'accept_6b'
  $a7 = Get-Prop $g 'accept_7b'
  if (-not (Test-ConfigBPassed $a6)) { throw "config B refused: 6b (deadline stop) has not passed. Re-run acceptance.tests.ps1." }
  if (-not (Test-ConfigBPassed $a7)) { throw "config B refused: 7b (output cap stop) has not passed. Re-run acceptance.tests.ps1." }
  $checks6 = @(
    @{ Name = "watchdog.ps1"; Path = $WatchdogPath; Rec = (Get-Prop $a6 'watchdog_sha256') },
    @{ Name = "lib.ps1"; Path = $LibPath; Rec = (Get-Prop $a6 'lib_sha256') },
    @{ Name = "sandbox-lib.ps1"; Path = $SandboxLibPath; Rec = (Get-Prop $a6 'sandbox_lib_sha256') }
  )
  $checks7 = @(
    @{ Name = "output-watch.ps1"; Path = $OutputWatchPath; Rec = (Get-Prop $a7 'output_watch_sha256') },
    @{ Name = "lib.ps1"; Path = $LibPath; Rec = (Get-Prop $a7 'lib_sha256') },
    @{ Name = "sandbox-lib.ps1"; Path = $SandboxLibPath; Rec = (Get-Prop $a7 'sandbox_lib_sha256') }
  )
  foreach ($c in $checks6) {
    if (-not (Test-ConfigBRecordedHash $c.Path $c.Rec)) {
      throw "config B refused: 6b does not hold for the current $($c.Name). Re-run acceptance.tests.ps1."
    }
  }
  foreach ($c in $checks7) {
    if (-not (Test-ConfigBRecordedHash $c.Path $c.Rec)) {
      throw "config B refused: 7b does not hold for the current $($c.Name). Re-run acceptance.tests.ps1."
    }
  }
  # All launch scripts: the recorded names must be exactly the current list, and every hash must hold.
  $rec = Get-Prop $g 'scripts'
  $names = @(if ($null -ne $rec) { $rec.PSObject.Properties | ForEach-Object { $_.Name } })
  $diff = @(@($script:ConfigBGatedScripts | Where-Object { $names -cnotcontains $_ }) + @($names | Where-Object { $script:ConfigBGatedScripts -cnotcontains $_ }))
  if ($diff.Count -gt 0) { throw "config B refused: the gate does not list exactly the launch scripts ($($diff -join ', ')). Re-run acceptance.tests.ps1." }
  $folder = Get-ConfigBFullPath $ScriptFolder
  foreach ($n in $script:ConfigBGatedScripts) {
    if (-not (Test-ConfigBRecordedHash (Join-Path $folder $n) (Get-Prop $rec $n))) {
      throw "config B refused: the gate does not hold for the current $n. Re-run acceptance.tests.ps1."
    }
  }
  return "gate open"
}
