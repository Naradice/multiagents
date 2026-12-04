<#
.SYNOPSIS
  Launch or manage an isolated Docker sandbox for multiagents.

.EXAMPLE
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu 1 -MemLimit 8g
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Gpu all -Rebuild
  .\docker\sandbox.ps1 -ListGpus
  .\docker\sandbox.ps1 -Down
  .\docker\sandbox.ps1 -Reset
#>
param(
  [string]$ProjectDir,
  [int]$WebPort = 7990,
  [string]$Gpu = "none",
  [string]$MemLimit = "",
  [switch]$ListGpus,
  [switch]$Rebuild,
  [switch]$Down,
  [switch]$Reset,
  [switch]$AllowBroadMount
)

$ErrorActionPreference = "Stop"
$composeFile = Join-Path $PSScriptRoot "docker-compose.yml"
$gpuOverrideFile = Join-Path $PSScriptRoot ".gpu-override.yml"

if ($ListGpus) {
  if (Get-Command nvidia-smi -ErrorAction SilentlyContinue) {
    nvidia-smi -L
  } else {
    Write-Warning "nvidia-smi not found on PATH."
  }
  exit 0
}

function Assert-DockerRunning {
  $null = docker info --format '{{.ServerVersion}}' 2>$null
  if ($LASTEXITCODE -ne 0) {
    Write-Error "Docker daemon is not running. Start Docker Desktop first, then re-run this script."
    exit 1
  }
}

Assert-DockerRunning

if ($Reset) {
  $env:SANDBOX_PROJECT_DIR = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
  docker compose -f $composeFile down -v --remove-orphans
  Remove-Item -LiteralPath $gpuOverrideFile -Force -ErrorAction SilentlyContinue
  Write-Host "Sandbox container and all volumes (including auth & state) wiped." -ForegroundColor Green
  exit 0
}

if ($Down) {
  $env:SANDBOX_PROJECT_DIR = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
  docker compose -f $composeFile down
  Remove-Item -LiteralPath $gpuOverrideFile -Force -ErrorAction SilentlyContinue
  Write-Host "Sandbox stopped (auth & state volumes preserved)." -ForegroundColor Green
  exit 0
}

if (-not $ProjectDir) {
  Write-Error "Specify -ProjectDir <path-to-single-project> (e.g. .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project)."
  exit 1
}

$resolved = (Resolve-Path -LiteralPath $ProjectDir).Path.TrimEnd('\')
$blockedRoots = @(
  "C:",
  $env:USERPROFILE.TrimEnd('\'),
  "C:\Users",
  "C:\AIWS",
  "C:\AIWS\tools"
)
if (-not $AllowBroadMount -and ($blockedRoots -contains $resolved)) {
  Write-Error "Refusing to mount broad directory '$resolved'. Pass a specific project subfolder (or -AllowBroadMount to override)."
  exit 1
}

$env:SANDBOX_PROJECT_DIR = $resolved
$env:SANDBOX_WEB_PORT = [string]$WebPort
if ($MemLimit) {
  $env:SANDBOX_MEM_LIMIT = $MemLimit
}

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
$gpuSpec = $Gpu.Trim()
if ($gpuSpec -and $gpuSpec.ToLower() -ne "none") {
  $envLines = @(
    '      CUDA_DEVICE_ORDER: "PCI_BUS_ID"'
  )
  if ($gpuSpec.ToLower() -eq "all") {
    $deviceBlock = "            count: all"
  } else {
    $ids = $gpuSpec.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($ids.Count -eq 0) {
      Write-Error "Invalid -Gpu value '$Gpu'. Use 'none', 'all', or GPU index/UUID list such as '0', '1', or '0,1'."
      exit 1
    }
    $idYaml = ($ids | ForEach-Object { "'$_'" }) -join ", "
    $deviceBlock = "            device_ids: [$idYaml]"
    # On Windows Docker Desktop (WSL2 /dev/dxg), nvidia-smi lists all host GPUs;
    # CUDA_VISIBLE_DEVICES ensures CUDA/PyTorch/Ollama workloads only see the chosen GPU(s).
    $envLines += "      CUDA_VISIBLE_DEVICES: `"$($ids -join ',')`""
  }

  $overrideContent = @(
    "services:",
    "  sandbox:",
    "    environment:",
    ($envLines -join "`n"),
    "    deploy:",
    "      resources:",
    "        reservations:",
    "          devices:",
    "            - driver: nvidia",
    $deviceBlock,
    "              capabilities: [gpu]"
  ) -join "`n"
  Set-Content -LiteralPath $gpuOverrideFile -Value ($overrideContent + "`n") -Encoding UTF8
  $composeArgs += @("-f", $gpuOverrideFile)
  Write-Host "GPU passthrough enabled: $gpuSpec" -ForegroundColor Yellow
} else {
  Remove-Item -LiteralPath $gpuOverrideFile -Force -ErrorAction SilentlyContinue
}

$upArgs = $composeArgs + @("up", "-d")
if ($Rebuild) { $upArgs += "--build" }

Write-Host "Starting multiagents sandbox for $resolved ..." -ForegroundColor Cyan
& docker @upArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "Dashboard: http://127.0.0.1:$WebPort/?token=$dashToken" -ForegroundColor Green
Write-Host "Opening shell inside /workspace (type 'exit' to leave; sandbox keeps running until -Down)..." -ForegroundColor Gray
& docker @($composeArgs + @("exec", "-e", "MULTIAGENTS_DASHBOARD_TOKEN=", "sandbox", "bash"))
