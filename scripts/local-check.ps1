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

# Last "N <word>" line of bun's output: bun prints its summary block last.
function Get-LastBunCount([string]$text, [string]$word) {
  $all = [regex]::Matches($text, "(?m)^\s*(\d+) $word\s*$")
  if ($all.Count -eq 0) { return $null }
  return [int]$all[$all.Count - 1].Groups[1].Value
}

# A command that is not found leaves $LASTEXITCODE unchanged; reset it so a stale 0 cannot pass.
$LASTEXITCODE = $null
$bunOut = & bun test 2>&1 | ForEach-Object { "$_" }
$bunCode = if ($null -eq $LASTEXITCODE) { 1 } else { $LASTEXITCODE }
# FORCE_COLOR adds ANSI escape codes around the counts; strip them before parsing.
$bunText = [regex]::Replace(($bunOut -join "`n"), '\x1b\[[0-9;]*[A-Za-z]', '')
# Counts must be parsed, not defaulted: an unreadable summary is a failure, never a pass.
$pass = Get-LastBunCount $bunText 'pass'
$fail = Get-LastBunCount $bunText 'fail'
$skip = Get-LastBunCount $bunText 'skip'
$countsParsed = ($null -ne $pass) -and ($null -ne $fail)
if ($null -eq $skip) { $skip = 0 }
$bunOut | Select-Object -Last 8 | ForEach-Object { Write-Host $_ }

$LASTEXITCODE = $null
$tscOut = & bunx tsc --noEmit 2>&1 | ForEach-Object { "$_" }
$tscCode = if ($null -eq $LASTEXITCODE) { 1 } else { $LASTEXITCODE }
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
