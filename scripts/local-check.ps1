# Local checks for multiagents (no CI needed): bun test + bunx tsc --noEmit.
#   pwsh -NoProfile -File scripts\local-check.ps1
# Prints HEAD SHA (with a dirty marker), bun test counts (pass/fail/skip), and the tsc result.
# Exits non-zero if the install, bun test, or tsc fails.
$ErrorActionPreference = "Continue"
$root = Split-Path -Parent $PSScriptRoot
$sha = (git -C $root rev-parse --short HEAD).Trim()
$dirty = if (@(git -C $root status --porcelain).Count -gt 0) { "dirty" } else { "clean" }
Push-Location $root
# First run in a fresh checkout: install the locked dependencies (no node_modules yet).
if (-not (Test-Path (Join-Path $root "node_modules"))) {
  & bun install --frozen-lockfile | Out-Null
  if ($LASTEXITCODE -ne 0) {
    Pop-Location
    Write-Host "SUMMARY multiagents HEAD=$sha($dirty) => FAILED (bun install --frozen-lockfile exit=$LASTEXITCODE; checks not run)"
    exit 1
  }
}

$bunOut = & bun test 2>&1 | ForEach-Object { "$_" }
$bunCode = $LASTEXITCODE
$pass = [int]([regex]::Match(($bunOut -join "`n"), '(?m)^\s*(\d+) pass').Groups[1].Value)
$fail = [int]([regex]::Match(($bunOut -join "`n"), '(?m)^\s*(\d+) fail').Groups[1].Value)
$skip = [int]([regex]::Match(($bunOut -join "`n"), '(?m)^\s*(\d+) skip').Groups[1].Value)
$bunOut | Select-Object -Last 8 | ForEach-Object { Write-Host $_ }

$tscOut = & bunx tsc --noEmit 2>&1 | ForEach-Object { "$_" }
$tscCode = $LASTEXITCODE
$tscErrors = @($tscOut | Where-Object { $_ -match 'error TS\d+' }).Count
$tscOut | Select-Object -Last 8 | ForEach-Object { Write-Host $_ }
Pop-Location

$tscVerdict = if ($tscCode -eq 0) { "ok" } else { "FAILED" }
$ok = ($bunCode -eq 0) -and ($tscCode -eq 0)
Write-Host ""
Write-Host "SUMMARY multiagents HEAD=$sha($dirty) bun-test: pass=$pass fail=$fail skip=$skip exit=$bunCode | tsc --noEmit: errors=$tscErrors exit=$tscCode ($tscVerdict) => $(if ($ok) { 'OK' } else { 'FAILED' })"
if ($ok) { exit 0 } else { exit 1 }
