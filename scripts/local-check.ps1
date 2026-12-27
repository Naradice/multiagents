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
# Counts must be parsed, not defaulted: an unreadable summary is a failure, never a pass.
$bunText = $bunOut -join "`n"
$passM = [regex]::Match($bunText, '(?m)^\s*(\d+) pass\s*$')
$failM = [regex]::Match($bunText, '(?m)^\s*(\d+) fail\s*$')
$skipM = [regex]::Match($bunText, '(?m)^\s*(\d+) skip\s*$')
$countsParsed = $passM.Success -and $failM.Success
$pass = if ($passM.Success) { [int]$passM.Groups[1].Value } else { $null }
$fail = if ($failM.Success) { [int]$failM.Groups[1].Value } else { $null }
$skip = if ($skipM.Success) { [int]$skipM.Groups[1].Value } else { 0 }
$bunOut | Select-Object -Last 8 | ForEach-Object { Write-Host $_ }

$tscOut = & bunx tsc --noEmit 2>&1 | ForEach-Object { "$_" }
$tscCode = $LASTEXITCODE
$tscErrors = @($tscOut | Where-Object { $_ -match 'error TS\d+' }).Count
$tscOut | Select-Object -Last 8 | ForEach-Object { Write-Host $_ }
Pop-Location

$tscVerdict = if ($tscCode -eq 0) { "ok" } else { "FAILED" }
$bunShown = if ($countsParsed) { "pass=$pass fail=$fail skip=$skip" } else { "counts UNPARSED (pass/fail line missing)" }
# OK needs: bun exit 0, parsed pass and fail counts, at least one passing test, and tsc exit 0.
$ok = ($bunCode -eq 0) -and $countsParsed -and ($pass -gt 0) -and ($fail -eq 0) -and ($tscCode -eq 0)
Write-Host ""
Write-Host "SUMMARY multiagents HEAD=$sha($dirty) bun-test: $bunShown exit=$bunCode | tsc --noEmit: errors=$tscErrors exit=$tscCode ($tscVerdict) => $(if ($ok) { 'OK' } else { 'FAILED' })"
if ($ok) { exit 0 } else { exit 1 }
