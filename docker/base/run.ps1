<#
.SYNOPSIS
  Profile 1 (base only): one hardened container + one coding-agent CLI, run non-interactively.
  No broker, no dashboard, no team.

.DESCRIPTION
  Parameters map one-to-one to the `executor:` keys of a plan's frontmatter:
    profile: base   -> this script
    cli              -> -Cli claude|codex|none
    command          -> -Command "<command line>"  (only with -Cli none: an LLM-free run of a fixed
                        command in /workspace, e.g. the compute step between two team steps)
    (earlier run)    -> -PrevRun name=<earlier run folder>,...  (each read-only at /in/<name>)
    stage: 2         -> /data and /out are mounted (stage 1 = docker/sandbox.ps1 without -OutRoot)
    workspace        -> -Workspace   (a sandbox clone, mounted at /workspace)
    data[].name/path/manifest_sha256
                     -> -Data name=path@sha256,...  (each read-only at /data/<name>; nothing else is mounted)
    (data policy)    -> -PolicyRepo <research repo URL> [-PolicyBranch main] [-PolicyFile policy/data.yaml]
    run_id           -> -RunId <id> | auto (then -RunName <short-name>)
    (output root)    -> -OutRoot D:\Data\<study>\runs  (/out = <OutRoot>\<run ID>, must not exist yet)
    mem              -> -Mem 4g
    gpu              -> -Gpu none|0|1|all
    push: host       -> nothing is pushed from the container; push the work branch from the host.

  Before anything is created or mounted, every declared version is checked (data rules S7 4.1):
  not under _staging; listed in the policy file as merged on the research repo's main (read from a
  throwaway host-side clone of -PolicyRepo, never from the workspace clone); its MANIFEST.sha256
  hashes to the declared value; and every file matches the manifest (full sha256 on every run).
  Any difference stops the run with nothing started.

  Each run recreates the container (so the cgroup memory peak is per run), runs the CLI on
  PROMPT.md (or, with -Cli none, the -Command line with no CLI at all), then writes <OutRoot>\<run ID>\RUN.md (execution rules §9) and stops the container.
  Login volumes are shared with the multiagents sandbox and are never removed here.

.EXAMPLE
  .\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\dual_sampling `
      -Data mnist=D:\Data\dual_sampling\datasets\mnist\v1@<sha256 of its MANIFEST.sha256> `
      -PolicyRepo https://github.com/<owner>/dual_sampling.git `
      -OutRoot D:\Data\dual_sampling\runs -RunName ds-e0 -PromptFile .\task.md
  .\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\dual_sampling -Cli none `
      -Command "python3 scripts/compute.py --seeds 3 --out /out" -OutRoot D:\Data\dual_sampling\runs `
      -RunName ds-compute -PrevRun prep=D:\Data\dual_sampling\runs\20261207-1000_ds-prep
  .\docker\base\run.ps1 -Workspace C:\AIWS\research\sandbox\x -Shell    # interactive shell (e.g. login)
  .\docker\base\run.ps1 -Down
#>
param(
  [string]$Workspace,
  [ValidateSet("claude", "codex", "none")]
  [string]$Cli = "claude",
  [string]$Command,
  [string[]]$PrevRun = @(),
  [string[]]$Data = @(),
  [string]$PolicyRepo,
  [string]$PolicyBranch = "main",
  [string]$PolicyFile = "policy/data.yaml",
  [string]$OutRoot,
  [string]$RunId = "auto",
  [string]$RunName,
  [string]$Prompt,
  [string]$PromptFile,
  [string]$Model,
  [string]$Mem = "4g",
  [string]$Gpu = "none",
  [int]$TimeoutMinutes = 60,
  [string]$GitUser = "sandbox-agent",
  [switch]$Shell,
  [switch]$KeepRunning,
  [switch]$Rebuild,
  [switch]$Down,
  [switch]$AllowConcurrent,
  [switch]$AllowBroadMount
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "sandbox-lib.ps1")

$container = if ($env:SANDBOX_BASE_NAME) { $env:SANDBOX_BASE_NAME } else { "sandbox-base" }
$composeArgs = @("compose", "-f", $SandboxBaseCompose)

Assert-DockerRunning

if ($Down) {
  if (-not $env:SANDBOX_PROJECT_DIR) { $env:SANDBOX_PROJECT_DIR = $PSScriptRoot }
  & docker @($composeArgs + @("down"))
  Write-Host "Base sandbox stopped (login volumes preserved)." -ForegroundColor Green
  exit 0
}

$ws = Resolve-MountDir $Workspace "-Workspace" -AllowBroad:$AllowBroadMount
if ($Cli -eq "none" -and -not $Shell) {
  if (-not $Command -or -not $Command.Trim()) { throw "-Cli none runs -Command instead of a CLI: give -Command." }
  if ($Prompt -or $PromptFile) { throw "-Cli none takes -Command, not -Prompt/-PromptFile (no CLI reads a prompt)." }
} elseif ($Command) {
  throw "-Command is only for -Cli none (an LLM-free run)."
}
$dataMounts = ConvertTo-DataMounts $Data
$prevRuns = ConvertTo-PrevRunMounts $PrevRun $OutRoot
Assert-PrevRunPlacement -PrevRuns $prevRuns -Workspace $ws -DataMounts $dataMounts
$policy = $null
$inputs = @()
if ($dataMounts.Count -gt 0) {
  $policy = Get-DataPolicy -Repo $PolicyRepo -Branch $PolicyBranch -File $PolicyFile `
    -ForbiddenRoots (@($ws) + @($dataMounts | ForEach-Object { $_.Path }))
  Write-Host "Data policy: $($policy.File) at $($policy.Branch) $($policy.Commit)" -ForegroundColor Cyan
  $inputs = Assert-DataInputs -DataMounts $dataMounts -Policy $policy -Mode "full"
}
$otherSandbox = if ($env:SANDBOX_NAME) { $env:SANDBOX_NAME } else { "multiagents-sandbox" }
Assert-NoOtherSandbox -Self $container -Others @($otherSandbox) -AllowConcurrent:$AllowConcurrent

$promptText = $null
if (-not $Shell -and $Cli -ne "none") {
  if ($PromptFile) { $promptText = Get-Content -LiteralPath $PromptFile -Raw -Encoding UTF8 }
  elseif ($Prompt) { $promptText = $Prompt }
  else { throw "Give the task with -Prompt or -PromptFile (or use -Shell for an interactive shell)." }
}

# A plain -Shell (e.g. to log in) needs no run folder; every non-interactive run gets one.
$outDir = $null
if (-not $Shell -or $OutRoot) {
  if ($RunId -eq "auto") { $RunId = New-RunId $(if ($RunName) { $RunName } elseif ($Shell) { "shell" } else { "" }) }
  $outDir = New-RunOutDir -OutRoot $OutRoot -RunId $RunId -Workspace $ws -DataMounts $dataMounts
  Assert-PrevRunPlacement -PrevRuns $prevRuns -OutDir $outDir
  Write-Host "Run $RunId -> $outDir" -ForegroundColor Cyan
} else {
  $RunId = "shell-" + (Get-Date -Format "yyyyMMddHHmmss")
}

$overridePath = Join-Path ([System.IO.Path]::GetTempPath()) "sandbox-base-$RunId.override.yml"
$override = New-MountOverride -Service "base" -Path $overridePath -DataMounts $dataMounts -OutDir $outDir -Gpu $Gpu -PrevRuns $prevRuns
if ($override) { $composeArgs += @("-f", $override) }

$env:SANDBOX_PROJECT_DIR = $ws
$env:SANDBOX_MEM_LIMIT = $Mem

# Everything from the build on is inside try/finally, so a failed build or start still leaves
# RUN.md in the run folder. -1 means "aborted before the CLI finished" (build, start or an exception).
$exitCode = -1
$failure = $null
$imageId = $null
$extra = @()
$before = Get-GitSnapshot $ws
$start = Get-Date
try {
  $imageMissing = -not (docker image ls -q $SandboxBaseImage)
  if ($Rebuild -or $imageMissing) {
    Write-Host "Building $SandboxBaseImage ..." -ForegroundColor Cyan
    & docker @($composeArgs + @("build"))
    if ($LASTEXITCODE -ne 0) { throw "Image build failed (exit $LASTEXITCODE)." }
  }
  & docker @($composeArgs + @("up", "-d", "--force-recreate"))
  if ($LASTEXITCODE -ne 0) { throw "docker compose up failed (exit $LASTEXITCODE)." }
  $imageId = (docker inspect -f '{{.Image}}' $container 2>$null)

  # G1 evidence: nothing but the entrypoint's `sleep` should be running (no broker, no dashboard).
  $procs = @(docker exec $container ps -eo args --no-headers 2>$null | Where-Object { $_ -and $_ -notmatch '^ps ' })
  $hasMa = @($procs | Where-Object { $_ -match 'broker\.ts|dashboard|multiagents' }).Count -gt 0
  $extra += "## Processes in the container before the CLI started"
  $extra += "- broker / dashboard / multiagents processes: $(if ($hasMa) { '**present**' } else { 'none' })"
  $extra += ($procs | ForEach-Object { "- ``$_``" })

  # git refuses a bind-mounted repo owned by another uid; trust it in the container's
  # *global* config (the workspace's .git/config is never touched).
  $prep = "git config --global --add safe.directory /workspace"

  if ($Shell) {
    & docker exec -it -w /workspace $container bash -lc "$prep; exec bash"
    $exitCode = $LASTEXITCODE
  } elseif ($Cli -eq "none") {
    # LLM-free run: no CLI is started. The command line goes through an env var (no quoting inside
    # the bash command) and is recorded in /out/COMMAND.txt and RUN.md.
    Set-Content -LiteralPath (Join-Path $outDir "COMMAND.txt") -Value $Command -Encoding UTF8
    $timeoutSec = [Math]::Max(60, $TimeoutMinutes * 60)
    $gitEnv = @("-e", "GIT_AUTHOR_NAME=$GitUser", "-e", "GIT_COMMITTER_NAME=$GitUser",
                "-e", "GIT_AUTHOR_EMAIL=$GitUser@localhost", "-e", "GIT_COMMITTER_EMAIL=$GitUser@localhost")
    Write-Host "Running the command with no CLI (timeout $TimeoutMinutes min) ..." -ForegroundColor Cyan
    & docker exec @gitEnv -e "RUN_COMMAND=$Command" -e "RUN_TIMEOUT_SEC=$timeoutSec" -w /workspace $container bash -lc `
      ($prep + ' && timeout "$RUN_TIMEOUT_SEC" bash -c "$RUN_COMMAND" > /out/command.log 2>&1')
    $exitCode = $LASTEXITCODE
    $procsAfter = @(docker exec $container ps -eo args --no-headers 2>$null | Where-Object { $_ -and $_ -notmatch '^ps ' })
    $cliLeft = @($procsAfter | Where-Object { $_ -match '(^|/)(claude|codex|agy|gemini)(\s|$)' })
    $extra += ""
    $extra += "## Command (no CLI)"
    $extra += "- command: ``$($Command -replace '`', "'")`` (also in COMMAND.txt; output in command.log)"
    $extra += "- CLI processes in the container after the command: $(if ($cliLeft.Count -gt 0) { '**present**' } else { 'none' })"
    if ($exitCode -eq 124) { $extra += ""; $extra += "**Timed out** after $TimeoutMinutes min." }
  } else {
    Set-Content -LiteralPath (Join-Path $outDir "PROMPT.md") -Value $promptText -Encoding UTF8
    $safeModel = $Model -replace "[^A-Za-z0-9._:\[\]-]", ""
    $modelArg = if ($safeModel) { " --model $safeModel" } else { "" }
    $timeoutSec = [Math]::Max(60, $TimeoutMinutes * 60)
    if ($Cli -eq "claude") {
      $cmd = "timeout $timeoutSec claude -p ""`$(cat /out/PROMPT.md)"" --dangerously-skip-permissions --output-format stream-json --verbose$modelArg > /out/cli.jsonl 2> /out/cli.stderr"
    } else {
      # Unverified until Codex is available again (2026-12-29). The container is the boundary,
      # as for Claude's --dangerously-skip-permissions (bwrap cannot run under cap_drop ALL).
      $cmd = "timeout $timeoutSec codex exec --dangerously-bypass-approvals-and-sandbox --skip-git-repo-check --json$modelArg ""`$(cat /out/PROMPT.md)"" > /out/cli.jsonl 2> /out/cli.stderr"
    }
    $gitEnv = @("-e", "GIT_AUTHOR_NAME=$GitUser", "-e", "GIT_COMMITTER_NAME=$GitUser",
                "-e", "GIT_AUTHOR_EMAIL=$GitUser@localhost", "-e", "GIT_COMMITTER_EMAIL=$GitUser@localhost")
    Write-Host "Running $Cli non-interactively (timeout $TimeoutMinutes min) ..." -ForegroundColor Cyan
    & docker exec @gitEnv -w /workspace $container bash -lc "$prep && $cmd"
    $exitCode = $LASTEXITCODE
    if ($exitCode -eq 124) { $extra += ""; $extra += "**Timed out** after $TimeoutMinutes min." }
  }
} catch {
  $failure = $_.Exception.Message
  throw
} finally {
  if ($failure) { $extra += ""; $extra += "**Aborted:** $failure" }
  $end = Get-Date
  $memPeak = Get-ContainerMemoryPeak $container
  if (-not $imageId) { $imageId = (docker image inspect -f '{{.Id}}' $SandboxBaseImage 2>$null) }
  $after = Get-GitSnapshot $ws
  if ($outDir) {
    Write-RunRecord -OutDir $outDir -RunId $RunId -Profile "base (profile 1)" -Cli $(if ($Cli -eq "none") { "none (LLM-free command)" } else { $Cli }) -Workspace $ws `
      -DataMounts $dataMounts -Before $before -After $after -Start $start -End $end `
      -MemPeak $memPeak -MemLimit $Mem -ExitCode $exitCode -Extra $extra `
      -Inputs $inputs -Policy $policy -ImageId "$imageId" -PrevRuns $prevRuns
  }
  if (-not $KeepRunning) {
    & docker @($composeArgs + @("down")) 2>$null | Out-Null
  }
  Remove-Item -LiteralPath $overridePath -Force -ErrorAction SilentlyContinue
}

if ($outDir) { Write-Host "RUN.md: $(Join-Path $outDir 'RUN.md') (exit $exitCode)" -ForegroundColor Green }
if ($before.ConfigHash -ne $after.ConfigHash) {
  Write-Warning ".git/config of the workspace changed during the run."
}
exit $exitCode
