<#
.SYNOPSIS
  Launch or manage the multiagents Docker sandbox (profile 2), built on the base layer (docker/base).

.DESCRIPTION
  Stage 1: -ProjectDir only (the project at /workspace).
  Stage 2: add -OutRoot (and -Data name=path@<manifest sha256>,... with -PolicyRepo): /data/<name>
  read-only, /out = <OutRoot>\<run ID>, which must not exist yet. Same mounts and the same input
  checks as profile 1 (docker/base/run.ps1): every declared version is checked against the policy
  on main of -PolicyRepo and its manifest before anything starts.
  -PrevRun name=<earlier run folder>,... mounts each earlier run's output read-only at /in/<name>.
  -TeamSpec <spec.json> runs a team non-interactively inside the container (docker/run-team.ts),
  waits until every agent is approved/released, then writes RUN.md into /out. A spec inside
  -ProjectDir is read where it is; a spec anywhere else on the host is copied to
  /out/team-spec.json first, so a launcher never has to put files into the project.

.EXAMPLE
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu 1 -MemLimit 8g
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\research\sandbox\ds -Data mnist=D:\Data\ds\datasets\mnist\v1@<sha256> `
      -PolicyRepo https://github.com/<owner>/ds.git `
      -OutRoot D:\Data\ds\runs -RunName ds-e0 -TeamSpec C:\AIWS\research\sandbox\ds\work\spec_e0.json
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\research\sandbox\ds -OutRoot D:\Data\ds\runs -RunName ds-review `
      -PrevRun compute=D:\Data\ds\runs\20261207-1100_ds-compute -TeamSpec $env:LOCALAPPDATA\runner\spec.json
  .\docker\sandbox.ps1 -ListGpus
  .\docker\sandbox.ps1 -Down
  .\docker\sandbox.ps1 -Reset
#>
param(
  [string]$ProjectDir,
  [int]$WebPort = 7990,
  [string]$Gpu = "none",
  [string]$MemLimit = "",
  [string[]]$Data = @(),
  [string]$PolicyRepo,
  [string]$PolicyBranch = "main",
  [string]$PolicyFile = "policy/data.yaml",
  [string[]]$PrevRun = @(),
  [string]$OutRoot,
  [string]$RunId = "auto",
  [string]$RunName,
  [string]$TeamSpec,
  [int]$TimeoutMinutes = 120,
  [switch]$ListGpus,
  [switch]$Rebuild,
  [switch]$Down,
  [switch]$Reset,
  [switch]$AllowConcurrent,
  [switch]$AllowBroadMount
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "base\sandbox-lib.ps1")

$composeFile = Join-Path $PSScriptRoot "docker-compose.yml"
$overrideFile = Join-Path $PSScriptRoot ".mount-override.yml"
$legacyGpuOverride = Join-Path $PSScriptRoot ".gpu-override.yml"
$container = if ($env:SANDBOX_NAME) { $env:SANDBOX_NAME } else { "multiagents-sandbox" }

if ($ListGpus) {
  if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    nvidia-smi -L
  } else {
    Write-Warning "nvidia-smi not found on PATH."
  }
  exit 0
}

Assert-DockerRunning

if ($Reset) {
  $env:SANDBOX_PROJECT_DIR = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
  docker compose -f $composeFile down -v --remove-orphans
  Remove-Item -LiteralPath $overrideFile, $legacyGpuOverride -Force -ErrorAction SilentlyContinue
  Write-Host "Sandbox container and all volumes (including auth & state) wiped." -ForegroundColor Green
  exit 0
}

if ($Down) {
  $env:SANDBOX_PROJECT_DIR = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
  docker compose -f $composeFile down
  Remove-Item -LiteralPath $overrideFile, $legacyGpuOverride -Force -ErrorAction SilentlyContinue
  Write-Host "Sandbox stopped (auth & state volumes preserved)." -ForegroundColor Green
  exit 0
}

if (-not $ProjectDir) {
  Write-Error "Specify -ProjectDir <path-to-single-project> (e.g. .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project)."
  exit 1
}

$resolved = Resolve-MountDir $ProjectDir "-ProjectDir" -AllowBroad:$AllowBroadMount
$dataMounts = ConvertTo-DataMounts $Data
if ($dataMounts.Count -gt 0 -and -not $OutRoot) { throw "-Data needs -OutRoot (stage 2 mounts /data and /out together)." }
if ($TeamSpec -and -not $OutRoot) { throw "-TeamSpec needs -OutRoot: the team's logs and RUN.md go to the run's /out." }
$prevRuns = ConvertTo-PrevRunMounts $PrevRun $OutRoot
if ($prevRuns.Count -gt 0 -and -not $OutRoot) { throw "-PrevRun needs -OutRoot (stage 2)." }
Assert-PrevRunPlacement -PrevRuns $prevRuns -Workspace $resolved -DataMounts $dataMounts
# Same input checks as profile 1, before anything is created or mounted (data rules S7 4.1).
$policy = $null
$inputs = @()
if ($dataMounts.Count -gt 0) {
  $policy = Get-DataPolicy -Repo $PolicyRepo -Branch $PolicyBranch -File $PolicyFile `
    -ForbiddenRoots (@($resolved) + @($dataMounts | ForEach-Object { $_.Path }))
  Write-Host "Data policy: $($policy.File) at $($policy.Branch) $($policy.Commit)" -ForegroundColor Cyan
  $inputs = Assert-DataInputs -DataMounts $dataMounts -Policy $policy -Mode "full"
}
Assert-NoOtherSandbox -Self $container -Others @($(if ($env:SANDBOX_BASE_NAME) { $env:SANDBOX_BASE_NAME } else { "sandbox-base" })) -AllowConcurrent:$AllowConcurrent

# Resolve the team spec to a container path before anything starts.
$specInContainer = $null
$specFull = $null
$specCopy = $false
if ($TeamSpec) {
  if (-not (Test-Path -LiteralPath $TeamSpec -PathType Leaf)) { throw "-TeamSpec '$TeamSpec' is not an existing file." }
  $specFull = Get-NormalizedPath (Resolve-Path -LiteralPath $TeamSpec).Path
  if (Test-PathInside $specFull $resolved) {
    $specInContainer = "/workspace/" + ($specFull.Substring($resolved.Length).TrimStart('\') -replace '\\', '/')
  } else {
    # Outside the project: copied into the new run folder below and read from /out.
    $null = Get-Content -LiteralPath $specFull -Raw -Encoding UTF8 | ConvertFrom-Json
    $specCopy = $true
    $specInContainer = "/out/team-spec.json"
  }
}

$outDir = $null
if ($OutRoot) {
  if ($RunId -eq "auto") { $RunId = New-RunId $RunName }
  $outDir = New-RunOutDir -OutRoot $OutRoot -RunId $RunId -Workspace $resolved -DataMounts $dataMounts
  Assert-PrevRunPlacement -PrevRuns $prevRuns -OutDir $outDir
  Write-Host "Run $RunId -> $outDir" -ForegroundColor Cyan
  if ($specCopy) { Copy-Item -LiteralPath $specFull -Destination (Join-Path $outDir "team-spec.json") }
}

$env:SANDBOX_PROJECT_DIR = $resolved
$env:SANDBOX_WEB_PORT = [string]$WebPort
# Explicit or 4g: never inherit a limit another launch left in this session's environment.
$memEffective = if ($MemLimit) { $MemLimit } else { "4g" }
$env:SANDBOX_MEM_LIMIT = $memEffective

# Resolve optional GCP/Gemini env vars from process -> Windows User/Machine env -> docker/.env -> ~/.gemini/.env
# (Docker Compose value-less `- VAR` only reads process env, not .env files.)
function Import-EnvFallback([string]$VarName) {
  $cur = [Environment]::GetEnvironmentVariable($VarName, "Process")
  if ($cur) { return $cur }
  foreach ($scope in @("User", "Machine")) {
    $val = [Environment]::GetEnvironmentVariable($VarName, $scope)
    if ($val) {
      [Environment]::SetEnvironmentVariable($VarName, $val, "Process")
      return $val
    }
  }
  $envFiles = @(
    (Join-Path $PSScriptRoot ".env"),
    (Join-Path $env:USERPROFILE ".gemini\.env")
  )
  foreach ($f in $envFiles) {
    if (-not (Test-Path -LiteralPath $f)) { continue }
    foreach ($line in (Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)) {
      if ($line -match "^\s*(?:export\s+)?$([regex]::Escape($VarName))\s*=\s*(.+?)\s*$") {
        $val = $Matches[1].Trim().Trim('"').Trim("'")
        if ($val) {
          [Environment]::SetEnvironmentVariable($VarName, $val, "Process")
          return $val
        }
      }
    }
  }
  return $null
}

$gcpProject = Import-EnvFallback "GOOGLE_CLOUD_PROJECT"
if (-not $gcpProject) {
  $gcpProject = Import-EnvFallback "GOOGLE_CLOUD_PROJECT_ID"
  if ($gcpProject) {
    [Environment]::SetEnvironmentVariable("GOOGLE_CLOUD_PROJECT", $gcpProject, "Process")
  }
}
$null = Import-EnvFallback "GOOGLE_CLOUD_LOCATION"
if ($gcpProject) {
  Write-Host "Forwarding GOOGLE_CLOUD_PROJECT=$gcpProject" -ForegroundColor DarkCyan
}

# Generate a per-launch random token for the Web Dashboard API/WebSocket unless already provided.
if (-not $env:MULTIAGENTS_DASHBOARD_TOKEN) {
  $bytes = New-Object byte[] 24
  [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
  $env:MULTIAGENTS_DASHBOARD_TOKEN = ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}
$dashToken = $env:MULTIAGENTS_DASHBOARD_TOKEN

$composeArgs = @("compose", "-f", $composeFile)
Remove-Item -LiteralPath $legacyGpuOverride -Force -ErrorAction SilentlyContinue
$override = New-MountOverride -Service "sandbox" -Path $overrideFile -DataMounts $dataMounts -OutDir $outDir -Gpu $Gpu -PrevRuns $prevRuns
if ($override) { $composeArgs += @("-f", $override) }
if ($Gpu -and $Gpu.Trim().ToLower() -ne "none") { Write-Host "GPU passthrough enabled: $Gpu" -ForegroundColor Yellow }

# Builds (base layer first: the multiagents image is FROM it), starts the container, then either
# opens a shell or runs the team. Every run with -OutRoot gets RUN.md, also when a step fails.
# -1 means "aborted before the shell/team finished" (build, start or an exception).
$exitCode = -1
$failure = $null
$before = Get-GitSnapshot $resolved
$start = Get-Date
try {
  $baseMissing = -not (docker image ls -q $SandboxBaseImage)
  if ($Rebuild -or $baseMissing) {
    Write-Host "Building base layer $SandboxBaseImage ..." -ForegroundColor Cyan
    & docker compose -f $SandboxBaseCompose build
    if ($LASTEXITCODE -ne 0) { throw "Base image build failed (exit $LASTEXITCODE)." }
  }

  $upArgs = $composeArgs + @("up", "-d")
  if ($Rebuild -or $baseMissing) { $upArgs += "--build" }
  if ($outDir) { $upArgs += "--force-recreate" }   # per-run container: the memory peak is per run
  Write-Host "Starting multiagents sandbox for $resolved ..." -ForegroundColor Cyan
  & docker @upArgs
  if ($LASTEXITCODE -ne 0) { throw "docker compose up failed (exit $LASTEXITCODE)." }

  if (-not $TeamSpec) {
    Write-Host "Dashboard: http://127.0.0.1:$WebPort/?token=$dashToken" -ForegroundColor Green
    Write-Host "Opening shell inside /workspace (type 'exit' to leave; sandbox keeps running until -Down)..." -ForegroundColor Gray
    & docker @($composeArgs + @("exec", "-e", "MULTIAGENTS_DASHBOARD_TOKEN=", "sandbox", "bash"))
    $exitCode = $LASTEXITCODE
  } else {
    # run-team.ts waits for the broker the entrypoint starts. The spec path goes through an env var,
    # so no quoting of the path inside the bash command is needed.
    Write-Host "Running team $specInContainer (timeout $TimeoutMinutes min); logs in $outDir\team ..." -ForegroundColor Cyan
    & docker exec -e "RUN_TEAM_SPEC=$specInContainer" -e "RUN_TEAM_TIMEOUT_MIN=$TimeoutMinutes" -w /workspace $container bash -lc 'git config --global --add safe.directory /workspace && bun /opt/multiagents/docker/run-team.ts "$RUN_TEAM_SPEC" /out/team --timeout-min "$RUN_TEAM_TIMEOUT_MIN"'
    $exitCode = $LASTEXITCODE
  }
} catch {
  $failure = $_.Exception.Message
  throw
} finally {
  if ($outDir) {
    $end = Get-Date
    $memPeak = Get-ContainerMemoryPeak $container
    $after = Get-GitSnapshot $resolved
    $extra = @()
    if ($TeamSpec) {
      $specNote = if ($specCopy) { " (copied from ``$specFull``, sha256 ``$(Get-FileSha256 (Join-Path $outDir 'team-spec.json'))``)" } else { "" }
      $extra += @("## Team", "- spec: ``$specInContainer``$specNote", "- logs: ``/out/team`` (events.log, messages.jsonl, session.json)",
                  "- run-team exit: $exitCode (0 = all approved/released, 2 = STOP file, 3 = time limit, 69 = broker not reachable, -1 = not run)")
    } else {
      $extra += @("## Interactive shell", "- the run was an interactive shell; exit code is the shell's (-1 = not started)")
    }
    if ($failure) { $extra += @("", "**Aborted:** $failure") }
    Write-RunRecord -OutDir $outDir -RunId $RunId -Profile "multiagents (profile 2)" -Cli $(if ($TeamSpec) { "team" } else { "shell" }) `
      -Workspace $resolved -DataMounts $dataMounts -Before $before -After $after -Start $start -End $end `
      -MemPeak $memPeak -MemLimit $memEffective -ExitCode $exitCode -Extra $extra `
      -Inputs $inputs -Policy $policy -PrevRuns $prevRuns
    Write-Host "RUN.md: $(Join-Path $outDir 'RUN.md') (exit $exitCode). The sandbox keeps running until -Down." -ForegroundColor Green
  }
}
exit $exitCode
