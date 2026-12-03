<#
.SYNOPSIS
  Launch or manage an isolated Docker sandbox for multiagents.

.EXAMPLE
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project
  .\docker\sandbox.ps1 -ProjectDir C:\AIWS\tools\my-project -Rebuild
  .\docker\sandbox.ps1 -Down
  .\docker\sandbox.ps1 -Reset
#>
param(
  [string]$ProjectDir,
  [int]$WebPort = 7990,
  [switch]$Rebuild,
  [switch]$Down,
  [switch]$Reset,
  [switch]$AllowBroadMount
)

$ErrorActionPreference = "Stop"
$composeFile = Join-Path $PSScriptRoot "docker-compose.yml"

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
  Write-Host "Sandbox container and state volume wiped." -ForegroundColor Green
  exit 0
}

if ($Down) {
  $env:SANDBOX_PROJECT_DIR = if ($ProjectDir) { $ProjectDir } else { $PSScriptRoot }
  docker compose -f $composeFile down
  Write-Host "Sandbox stopped." -ForegroundColor Green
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

$upArgs = @("compose", "-f", $composeFile, "up", "-d")
if ($Rebuild) { $upArgs += "--build" }

Write-Host "Starting multiagents sandbox for $resolved ..." -ForegroundColor Cyan
& docker @upArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

Write-Host "Dashboard: http://127.0.0.1:$WebPort" -ForegroundColor Green
Write-Host "Opening shell inside /workspace (type 'exit' to leave; sandbox keeps running until -Down)..." -ForegroundColor Gray
docker compose -f $composeFile exec sandbox bash
