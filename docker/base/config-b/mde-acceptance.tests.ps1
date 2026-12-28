<#
.SYNOPSIS
  Refusal tests of mde-acceptance.ps1 (no Docker): nothing but the reviewed commit and scripts gets as far as running.
    pwsh -NoProfile -File docker/base/config-b/mde-acceptance.tests.ps1 -MdeRepo <MDE checkout> -WorkDir <new folder>
.DESCRIPTION
  Works on a clone of -MdeRepo. A script is altered and allowlist.json is updated to match it, then:
    A1  the altered commit is passed as -MdeCommit                                  refused: not the reviewed commit
    A2  the reviewed commit is made to show the altered files (git replace)         refused: not the reviewed file
  "Refused" means: nonzero exit, the reason stated, no work folder, and the reference Python never started.
#>
param([Parameter(Mandatory)][string]$MdeRepo, [Parameter(Mandatory)][string]$WorkDir)
$ErrorActionPreference = "Stop"
$work = (New-Item -ItemType Directory -Path $WorkDir -ErrorAction Stop).FullName
$reviewed = "7ca6829fe4cfe8911161282639c4a28e333434d7"
$clone = Join-Path $work "mde"
& git clone -q $MdeRepo $clone
& git -C $clone checkout -q $reviewed
$script = Join-Path $clone "scripts\sum_identity.py"
[System.IO.File]::AppendAllText($script, "# altered`n")
$allowPath = Join-Path $clone "allowlist.json"
$allow = Get-Content -LiteralPath $allowPath -Raw | ConvertFrom-Json
($allow.entries | Where-Object name -ceq "sum_identity").sha256 = (Get-FileHash -LiteralPath $script -Algorithm SHA256).Hash.ToLowerInvariant()
$allow | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $allowPath
& git -C $clone -c core.autocrlf=false -c user.email=t@t.invalid -c user.name=test commit -q -a -m altered
$altered = (& git -C $clone rev-parse HEAD).Trim()

# Stands in for the reference Python and for nothing else: it only leaves a mark if it is ever started.
$marker = Join-Path $work "host-executed"
$fake = Join-Path $work "fake-python.ps1"
Set-Content -LiteralPath $fake -Value "Set-Content -LiteralPath '$marker' -Value x"

$failed = 0
function Test-Refused([string]$Id, [string]$Commit, [string]$Reason) {
  $w = Join-Path $work "run-$Id"
  $text = (& pwsh -NoProfile -File (Join-Path $PSScriptRoot "mde-acceptance.ps1") -ImageId ("sha256:" + "0" * 64) -GatePath (Join-Path $work "none.json") `
    -MdeRepo $clone -ReferencePython $fake -WorkDir $w -MdeCommit $Commit 2>&1 | Out-String)
  $ok = ($LASTEXITCODE -ne 0) -and ($text -match $Reason) -and -not (Test-Path $w) -and -not (Test-Path $marker)
  Write-Host "$(if ($ok) { 'ok  ' } else { 'FAIL' }) $Id :: exit $LASTEXITCODE, host executed=$(Test-Path $marker), work folder=$(Test-Path $w)"
  if (-not $ok) { $script:failed++; Write-Host $text }
}
Test-Refused "A1" $altered "not the reviewed MDE commit"
& git -C $clone replace $reviewed $altered
Test-Refused "A2" $reviewed "not the reviewed file"
Write-Host "mde-acceptance tests: $(2 - $failed) passed, $failed failed"
if ($failed) { exit 1 }
