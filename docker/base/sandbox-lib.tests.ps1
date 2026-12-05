# Checks for the pure helpers in sandbox-lib.ps1 (no Docker needed).
#   pwsh -NoProfile -File docker/base/sandbox-lib.tests.ps1
# Exits non-zero on the first failure. Run by tests/docker-sandbox-lib.test.ts when pwsh exists.
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "sandbox-lib.ps1")

$script:failures = 0
function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name :: $($_.Exception.Message)" }
}
function Assert-True($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
function Assert-Throws([scriptblock]$Body, [string]$Pattern) {
  try { & $Body } catch {
    if ($_.Exception.Message -notmatch $Pattern) { throw "threw '$($_.Exception.Message)', expected /$Pattern/" }
    return
  }
  throw "did not throw (expected /$Pattern/)"
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("sandbox-lib-test-" + [guid]::NewGuid().ToString("N"))
$ws = Join-Path $tmp "ws"; $d1 = Join-Path $tmp "data1"; $runs = Join-Path $tmp "runs"
New-Item -ItemType Directory -Path $ws, $d1 | Out-Null

try {
  Check "run ID: auto form" {
    $id = New-RunId "ds-e0"
    Assert-True ($id -cmatch '^\d{8}-\d{4}_ds-e0$') "got $id"
    Assert-RunId $id
  }
  Check "run ID: rejects bad names" {
    Assert-Throws { New-RunId "DS E0" } "Invalid -RunName"
    Assert-Throws { New-RunId "" } "required"
    Assert-Throws { Assert-RunId "20261206_x" } "Invalid run ID"
    Assert-RunId "20261210-2200_ds-exp294_sm1182"
  }
  if ($IsWindows) { Check "broad paths: drive roots and listed roots are refused" {
    Assert-True (Test-BroadPath "C:") "C: should be broad"
    Assert-True (Test-BroadPath (Get-NormalizedPath "C:\AIWS\")) "C:\AIWS should be broad"
    Assert-True (Test-BroadPath (Get-NormalizedPath "D:\Data")) "D:\Data should be broad"
    Assert-True (-not (Test-BroadPath (Get-NormalizedPath "C:\AIWS\research\sandbox\ds"))) "a project folder is not broad"
  } }
  Check "data: name=path parsed, duplicates and bad names refused" {
    $m = ConvertTo-DataMounts @("tiny=$d1")
    Assert-True ($m.Count -eq 1 -and $m[0].Name -eq "tiny" -and $m[0].Path -eq (Get-NormalizedPath $d1)) "parse"
    Assert-True ((ConvertTo-DataMounts @()).Count -eq 0) "empty"
    Assert-Throws { ConvertTo-DataMounts @("tiny=$d1", "tiny=$d1") } "declared twice"
    Assert-Throws { ConvertTo-DataMounts @("Tiny=$d1") } "Invalid dataset name"
    Assert-Throws { ConvertTo-DataMounts @("tiny") } "Invalid -Data entry"
    Assert-Throws { ConvertTo-DataMounts @("tiny=$(Join-Path $tmp 'nope')") } "not an existing directory"
  }
  Check "out: new folder created, existing one stops the run" {
    $m = ConvertTo-DataMounts @("tiny=$d1")
    $out = New-RunOutDir -OutRoot $runs -RunId "20261206-1200_t" -Workspace $ws -DataMounts $m
    Assert-True (Test-Path -LiteralPath $out) "created"
    Assert-Throws { New-RunOutDir -OutRoot $runs -RunId "20261206-1200_t" -Workspace $ws -DataMounts $m } "already exists"
  }
  Check "out: refused inside the workspace or overlapping a dataset" {
    Assert-Throws { New-RunOutDir -OutRoot $ws -RunId "20261206-1200_t" -Workspace $ws -DataMounts @() } "inside the workspace"
    $m = ConvertTo-DataMounts @("tiny=$d1")
    Assert-Throws { New-RunOutDir -OutRoot $d1 -RunId "20261206-1200_t" -Workspace $ws -DataMounts $m } "overlaps dataset"
  }
  Check "override: /data read-only, /out writable, GPU env" {
    $m = ConvertTo-DataMounts @("tiny=$d1")
    $p = Join-Path $tmp "o.yml"
    $r = New-MountOverride -Service "base" -Path $p -DataMounts $m -OutDir (Join-Path $runs "x") -Gpu "1"
    $y = Get-Content -LiteralPath $r -Raw
    Assert-True ($y -match "target: /data/tiny\s+read_only: true") "data ro"
    Assert-True ($y -match "target: /out") "out"
    Assert-True ($y -match 'CUDA_VISIBLE_DEVICES: "1"') "gpu env"
    Assert-True ($y -match "device_ids: \['1'\]") "gpu device"
  }
  Check "override: nothing to add -> no file" {
    $p = Join-Path $tmp "none.yml"
    Set-Content -LiteralPath $p -Value "stale"
    Assert-True ($null -eq (New-MountOverride -Service "base" -Path $p)) "returns null"
    Assert-True (-not (Test-Path -LiteralPath $p)) "stale file removed"
  }
  Check "out: a relative -OutRoot is taken from `$PWD, not the .NET process directory" {
    Push-Location $tmp
    try {
      $out = New-RunOutDir -OutRoot "rel-runs" -RunId "20261206-1300_rel" -Workspace $ws -DataMounts @()
      Assert-True ($out -eq (Get-NormalizedPath (Join-Path $tmp "rel-runs\20261206-1300_rel"))) "got $out"
    } finally { Pop-Location }
  }
  Check "size: an empty run folder counts as 0 files, 0 bytes" {
    $empty = Join-Path $tmp "empty"; New-Item -ItemType Directory -Path $empty | Out-Null
    $s = Get-DirSize $empty
    Assert-True ($s.Files -eq 0 -and $s.Bytes -eq 0) "got $($s.Files) files, $($s.Bytes) bytes"
  }
  Check "override: single quotes in paths are escaped" {
    Assert-True ((ConvertTo-YamlString "C:\a'b") -eq "'C:\a''b'") "yaml quoting"
  }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { Write-Host "$script:failures check(s) failed"; exit 1 }
Write-Host "all checks passed"
