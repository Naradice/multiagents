# Shared helpers for the sandbox launchers (base layer). Dot-source this file:
#   . (Join-Path $PSScriptRoot "sandbox-lib.ps1")
# Used by docker/base/run.ps1 (profile 1) and docker/sandbox.ps1 (profile 2, multiagents).
# Nothing here knows about multiagents.

Set-StrictMode -Version 3

$script:SandboxBaseDir = $PSScriptRoot
$script:SandboxBaseCompose = Join-Path $PSScriptRoot "docker-compose.yml"
$script:SandboxBaseImage = "sandbox-base:local"

function Assert-DockerRunning {
  $null = docker info --format '{{.ServerVersion}}' 2>$null
  if ($LASTEXITCODE -ne 0) {
    throw "Docker daemon is not running. Start Docker Desktop first, then re-run this script."
  }
}

# Relative paths are taken from PowerShell's current location ($PWD), not the .NET process
# directory, which Set-Location does not change.
function Get-NormalizedPath([string]$Path) {
  if (-not [System.IO.Path]::IsPathRooted($Path)) {
    $Path = Join-Path (Get-Location -PSProvider FileSystem).ProviderPath $Path
  }
  return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

# Folders that must never be mounted whole (execution rules §8). Drive roots are always refused.
function Get-BroadRoots {
  $roots = @("C:\Users", "C:\AIWS", "C:\AIWS\tools", "C:\AIWS\research", "D:\Data")
  if ($env:USERPROFILE) { $roots += $env:USERPROFILE }
  if ($env:SANDBOX_DATA_ROOT) { $roots += $env:SANDBOX_DATA_ROOT }
  return $roots | ForEach-Object { Get-NormalizedPath $_ }
}

function Test-BroadPath([string]$FullPath) {
  if ($FullPath -match '^[A-Za-z]:$') { return $true }
  return (Get-BroadRoots) -contains $FullPath
}

function Test-PathInside([string]$Child, [string]$Parent) {
  $c = (Get-NormalizedPath $Child) + '\'
  $p = (Get-NormalizedPath $Parent) + '\'
  return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

# Resolves an existing directory and refuses broad folders unless explicitly allowed.
function Resolve-MountDir([string]$Path, [string]$What, [switch]$AllowBroad) {
  if (-not $Path) { throw "$What is required." }
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "$What '$Path' is not an existing directory." }
  $full = Get-NormalizedPath (Resolve-Path -LiteralPath $Path).Path
  if (-not $AllowBroad -and (Test-BroadPath $full)) {
    throw "Refusing to mount broad directory '$full' as $What. Pass a specific subfolder."
  }
  return $full
}

# Parses -Data entries "name=path" into ordered [pscustomobject]@{Name; Path}.
# Only declared datasets are mounted, each read-only at /data/<name>.
function ConvertTo-DataMounts([string[]]$Data) {
  $mounts = @()
  $seen = @{}
  foreach ($entry in @($Data | Where-Object { $_ })) {
    $parts = $entry -split '=', 2
    if ($parts.Count -ne 2 -or -not $parts[0] -or -not $parts[1]) {
      throw "Invalid -Data entry '$entry'. Use name=path (e.g. mnist=D:\Data\ds\datasets\mnist\v1)."
    }
    $name = $parts[0].Trim()
    if ($name -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
      throw "Invalid dataset name '$name'. Use lowercase letters, digits, '-' and '_'."
    }
    if ($seen.ContainsKey($name)) { throw "Dataset name '$name' is declared twice." }
    $seen[$name] = $true
    $path = Resolve-MountDir $parts[1].Trim() "dataset '$name'"
    $mounts += [pscustomobject]@{ Name = $name; Path = $path }
  }
  return , $mounts
}

# Run ID: <YYYYMMDD-HHMM>_<short-name>[_sm<id>] (execution rules §3), host local time.
function New-RunId([string]$RunName) {
  if (-not $RunName) { throw "-RunName is required when -RunId is auto (e.g. -RunName ds-e0)." }
  if ($RunName -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
    throw "Invalid -RunName '$RunName'. Use lowercase letters, digits, '-' and '_'."
  }
  return "{0}_{1}" -f (Get-Date -Format "yyyyMMdd-HHmm"), $RunName
}

function Assert-RunId([string]$RunId) {
  if ($RunId -cnotmatch '^\d{8}-\d{4}_[a-z0-9][a-z0-9_-]*$') {
    throw "Invalid run ID '$RunId'. Expected <YYYYMMDD-HHMM>_<short-name>[_sm<id>] (lowercase, digits, '-', '_')."
  }
}

# Creates <OutRoot>\<RunId> as a NEW folder. Stops before anything starts if it already exists,
# so a previous run's output is never overwritten.
function New-RunOutDir([string]$OutRoot, [string]$RunId, [string]$Workspace, [object[]]$DataMounts) {
  if (-not $OutRoot) { throw "-OutRoot is required (e.g. D:\Data\<study>\runs)." }
  Assert-RunId $RunId
  $rootFull = Get-NormalizedPath $OutRoot
  if (Test-BroadPath $rootFull) { throw "Refusing broad -OutRoot '$rootFull'. Use e.g. D:\Data\<study>\runs." }
  $outDir = Join-Path $rootFull $RunId
  if (Test-Path -LiteralPath $outDir) {
    throw "Output folder '$outDir' already exists. Each run needs a new run ID; nothing was started."
  }
  if ($Workspace -and (Test-PathInside $outDir $Workspace)) {
    throw "Output folder '$outDir' is inside the workspace '$Workspace'. Put runs outside the code."
  }
  foreach ($m in @($DataMounts)) {
    if ((Test-PathInside $outDir $m.Path) -or (Test-PathInside $m.Path $outDir)) {
      throw "Output folder '$outDir' overlaps dataset '$($m.Name)' ($($m.Path))."
    }
  }
  if (-not (Test-Path -LiteralPath $rootFull)) { New-Item -ItemType Directory -Path $rootFull | Out-Null }
  New-Item -ItemType Directory -Path $outDir | Out-Null
  return $outDir
}

function ConvertTo-YamlString([string]$s) { return "'" + ($s -replace "'", "''") + "'" }

# Writes a compose override that adds /data/<name> (read-only) and /out to the given service,
# plus optional GPU passthrough. Returns the file path, or $null when nothing is needed.
function New-MountOverride {
  param(
    [string]$Service,
    [string]$Path,
    [object[]]$DataMounts = @(),
    [string]$OutDir,
    [string]$Gpu = "none"
  )
  $lines = @("services:", "  ${Service}:")
  $vol = @()
  foreach ($m in @($DataMounts)) {
    $vol += "      - type: bind"
    $vol += "        source: $(ConvertTo-YamlString $m.Path)"
    $vol += "        target: /data/$($m.Name)"
    $vol += "        read_only: true"
  }
  if ($OutDir) {
    $vol += "      - type: bind"
    $vol += "        source: $(ConvertTo-YamlString $OutDir)"
    $vol += "        target: /out"
  }
  if ($vol.Count -gt 0) { $lines += "    volumes:"; $lines += $vol }

  $gpuSpec = if ($Gpu) { $Gpu.Trim() } else { "none" }
  if ($gpuSpec -and $gpuSpec.ToLower() -ne "none") {
    $env = @('      CUDA_DEVICE_ORDER: "PCI_BUS_ID"')
    if ($gpuSpec.ToLower() -eq "all") {
      $deviceLine = "            count: all"
    } else {
      $ids = @($gpuSpec.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
      if ($ids.Count -eq 0) { throw "Invalid -Gpu value '$Gpu'. Use 'none', 'all', or a list such as '0', '1', '0,1'." }
      $deviceLine = "            device_ids: [" + (($ids | ForEach-Object { "'$_'" }) -join ", ") + "]"
      # On Windows Docker Desktop (WSL2 /dev/dxg), nvidia-smi lists all host GPUs;
      # CUDA_VISIBLE_DEVICES ensures CUDA/PyTorch workloads only see the chosen GPU(s).
      $env += "      CUDA_VISIBLE_DEVICES: `"$($ids -join ',')`""
    }
    $lines += "    environment:"
    $lines += $env
    $lines += @(
      "    deploy:",
      "      resources:",
      "        reservations:",
      "          devices:",
      "            - driver: nvidia",
      $deviceLine,
      "              capabilities: [gpu]"
    )
  }

  if ($lines.Count -eq 2) {
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return $null
  }
  Set-Content -LiteralPath $Path -Value (($lines -join "`n") + "`n") -Encoding UTF8
  return $Path
}

# Only one sandbox container at a time while host memory is tight (execution rules §6).
function Assert-NoOtherSandbox([string]$Self, [string[]]$Others, [switch]$AllowConcurrent) {
  if ($AllowConcurrent) { return }
  foreach ($name in $Others) {
    if ($name -eq $Self) { continue }
    $state = docker inspect -f '{{.State.Running}}' $name 2>$null
    if ($LASTEXITCODE -eq 0 -and $state -eq "true") {
      throw "Sandbox container '$name' is running. Stop it first (one sandbox at a time), or pass -AllowConcurrent."
    }
  }
}

function Get-FileSha256([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return "(missing)" }
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Host-side snapshot of the workspace repo (no git inside the container is needed for this).
function Get-GitSnapshot([string]$Workspace) {
  $gitDir = Join-Path $Workspace ".git"
  $isRepo = Test-Path -LiteralPath $gitDir
  $head = $null; $branch = $null
  if ($isRepo) {
    $head = (git -C $Workspace rev-parse HEAD 2>$null)
    $branch = (git -C $Workspace branch --show-current 2>$null)
  }
  $configPath = Join-Path $gitDir "config"
  return [pscustomobject]@{
    IsRepo     = $isRepo
    Head       = $head
    Branch     = $branch
    ConfigHash = if ($isRepo) { Get-FileSha256 $configPath } else { "(no .git)" }
  }
}

function Get-ContainerMemoryPeak([string]$Container) {
  $raw = docker exec $Container sh -c 'cat /sys/fs/cgroup/memory.peak 2>/dev/null || cat /sys/fs/cgroup/memory/memory.max_usage_in_bytes 2>/dev/null' 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
  return [int64]($raw | Select-Object -First 1)
}

function Format-Bytes([Nullable[int64]]$Bytes) {
  if ($null -eq $Bytes) { return "(unknown)" }
  if ($Bytes -ge 1GB) { return "{0:N2} GB ({1} bytes)" -f ($Bytes / 1GB), $Bytes }
  return "{0:N1} MB ({1} bytes)" -f ($Bytes / 1MB), $Bytes
}

function Get-DirSize([string]$Dir) {
  $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction SilentlyContinue)
  # An empty folder (e.g. a run aborted before the CLI started) gives no Sum property under StrictMode.
  $bytes = [int64]0
  foreach ($f in $files) { $bytes += $f.Length }
  return [pscustomobject]@{ Files = $files.Count; Bytes = $bytes }
}

# Writes <OutDir>\RUN.md with the items of execution rules §9 (common across profiles).
function Write-RunRecord {
  param(
    [string]$OutDir,
    [string]$RunId,
    [string]$Profile,
    [string]$Cli,
    [string]$Workspace,
    [object[]]$DataMounts = @(),
    [pscustomobject]$Before,
    [pscustomobject]$After,
    [datetime]$Start,
    [datetime]$End,
    [Nullable[int64]]$MemPeak,
    [string]$MemLimit,
    [int]$ExitCode,
    [string[]]$Extra = @()
  )
  $commits = @()
  if ($Before.IsRepo -and $Before.Head -and $After.Head -and $Before.Head -ne $After.Head) {
    $commits = @(git -C $Workspace log --oneline "$($Before.Head)..$($After.Head)" 2>$null)
  }
  $status = @()
  if ($After.IsRepo) { $status = @(git -C $Workspace status --short 2>$null) }
  $duration = $End - $Start
  $configSame = $Before.ConfigHash -eq $After.ConfigHash

  $md = @(
    "# RUN $RunId",
    "",
    "| item | value |",
    "|---|---|",
    "| run ID | ``$RunId`` |",
    "| profile | $Profile |",
    "| CLI | $Cli |",
    "| workspace | ``$Workspace`` (branch ``$($After.Branch)``) |",
    "| commit before | ``$($Before.Head)`` |",
    "| commit after | ``$($After.Head)`` |",
    "| .git/config unchanged | $(if ($configSame) { 'yes' } else { "**NO** ($($Before.ConfigHash) -> $($After.ConfigHash))" }) |",
    "| start / end | $($Start.ToString('yyyy-MM-dd HH:mm:ss zzz')) / $($End.ToString('yyyy-MM-dd HH:mm:ss zzz')) |",
    "| duration | $([Math]::Floor($duration.TotalMinutes)) min $($duration.Seconds) s |",
    "| exit code | $ExitCode |",
    "| memory peak (cgroup) | $(Format-Bytes $MemPeak) of limit $MemLimit |",
    "| output folder | ``$OutDir`` |",
    ""
  )
  $md += "## Data (read-only)"
  if (@($DataMounts).Count -eq 0) { $md += "- (none declared)" }
  foreach ($m in @($DataMounts)) { $md += "- ``/data/$($m.Name)`` <- ``$($m.Path)``" }
  $md += ""
  $md += "## Commits made in this run"
  if ($commits.Count -eq 0) { $md += "- (none)" } else { $md += ($commits | ForEach-Object { "- $_" }) }
  $md += ""
  $md += "## git status --short after the run"
  if ($status.Count -eq 0) { $md += "- (clean)" } else { $md += '```'; $md += $status; $md += '```' }
  $md += ""
  if ($Extra.Count -gt 0) { $md += $Extra; $md += "" }

  # Size is measured last, with RUN.md itself excluded from the count.
  $size = Get-DirSize $OutDir
  $md += "## Output size"
  $md += "- $($size.Files) files, $(Format-Bytes $size.Bytes) (before RUN.md was written)"
  $md += ""
  $md += "Push: never from inside the container; the host-side owner pushes the work branch."
  Set-Content -LiteralPath (Join-Path $OutDir "RUN.md") -Value ($md -join "`n") -Encoding UTF8
}
