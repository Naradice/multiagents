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
    # device_ids / count belong to the list item '- driver: nvidia' (same indent as its other keys);
    # one level less made compose refuse the file ("did not find expected '-' indicator").
    Assert-True ($y -match "(?m)^            - driver: nvidia\r?\n              device_ids: \['1'\]\r?\n              capabilities: \[gpu\]") "gpu device list item"
    $ya = Get-Content -LiteralPath (New-MountOverride -Service "base" -Path (Join-Path $tmp "all.yml") -Gpu "all") -Raw
    Assert-True ($ya -match "(?m)^            - driver: nvidia\r?\n              count: all\r?\n              capabilities: \[gpu\]") "gpu all list item"
    Assert-True ($y -match "device_ids: \['1'\]") "gpu device"
  }
  # ── Earlier runs read-only at /in/<name> (launcher plan part 2, R2) ──
  $prev = Join-Path $tmp "runs-prev\20261207-1000_prep"
  New-Item -ItemType Directory -Path $prev -Force | Out-Null
  Set-Content -LiteralPath (Join-Path $prev "RUN.md") -Value "# RUN"
  Check "prev run: name=folder parsed; bad names, duplicates and unfinished folders refused" {
    $p = ConvertTo-PrevRunMounts @("prep=$prev")
    Assert-True ($p.Count -eq 1 -and $p[0].Name -eq "prep" -and $p[0].Path -eq (Get-NormalizedPath $prev)) "parse"
    Assert-True ((ConvertTo-PrevRunMounts @()).Count -eq 0) "empty"
    Assert-Throws { ConvertTo-PrevRunMounts @("prep=$prev", "prep=$prev") } "given twice"
    Assert-Throws { ConvertTo-PrevRunMounts @("Prep=$prev") } "Invalid -PrevRun name"
    Assert-Throws { ConvertTo-PrevRunMounts @("prep") } "Invalid -PrevRun entry"
    Assert-Throws { ConvertTo-PrevRunMounts @("prep=$ws") } "no RUN.md"
    Assert-Throws { ConvertTo-PrevRunMounts @("prep=$(Join-Path $tmp 'nope')") } "not an existing directory"
  }
  Check "prev run: overlapping the workspace, a dataset or the new output folder is refused" {
    $p = ConvertTo-PrevRunMounts @("prep=$prev")
    Assert-PrevRunPlacement -PrevRuns $p -Workspace $ws -DataMounts (ConvertTo-DataMounts @("tiny=$d1")) -OutDir (Join-Path $runs "new")
    Assert-Throws { Assert-PrevRunPlacement -PrevRuns $p -Workspace (Split-Path -Parent $prev) } "overlaps the workspace"
    Assert-Throws { Assert-PrevRunPlacement -PrevRuns $p -OutDir $prev } "overlaps the new output folder"
    Assert-Throws { Assert-PrevRunPlacement -PrevRuns $p -DataMounts @([pscustomobject]@{ Name = "x"; Path = (Join-Path $prev "sub") }) } "overlaps dataset 'x'"
  }
  if ($IsWindows) { Check "prev run: a junction inside the folder is refused" {
    $pj = Join-Path $tmp "runs-prev\20261207-1001_j"
    New-Item -ItemType Directory -Path $pj | Out-Null
    Set-Content -LiteralPath (Join-Path $pj "RUN.md") -Value "# RUN"
    New-Item -ItemType Junction -Path (Join-Path $pj "link") -Target $ws | Out-Null
    Assert-Throws { ConvertTo-PrevRunMounts @("j=$pj") } "junction or symbolic link"
  } }
  # Production shape: D:\Data is a volume mount point and -OutRoot is below it. A real mount point is not made
  # here (removing the temp folder could reach a whole volume): a junction stands in, and only the answer
  # "is this a volume mount point" is replaced.
  if ($IsWindows) {
    $disk = Join-Path $tmp "disk"; $mnt = Join-Path $tmp "mnt"; $root = Join-Path $mnt "_out\study"
    $diskRun = Join-Path $disk "_out\study\20261230-1200_a"
    New-Item -ItemType Directory -Path $diskRun -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $diskRun "RUN.md") -Value "# RUN"
    New-Item -ItemType Junction -Path $mnt -Target $disk | Out-Null
    $run = Join-Path $root "20261230-1200_a"
    $refused = "junction or symbolic link"
    Check "prev run: a volume mount point above -OutRoot is let through, and only there" {
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $root } $refused                    # a plain junction above the root
      function Test-VolumeMountPoint([string]$Folder) { return $Folder -ieq $mnt }
      $p = ConvertTo-PrevRunMounts @("prev=$run") $root
      Assert-True ($p.Count -eq 1 -and $p[0].Path -eq (Get-NormalizedPath $run)) "let through"
      $null = ConvertTo-PrevRunMounts @("prev=$run") (Join-Path $root "x\..")                    # '..' in -OutRoot is resolved
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") } $refused                           # no root
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $mnt } $refused                      # the mount point is the root itself
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $tmp } $refused                      # the mount point is below the root
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $run } $refused                      # the run folder is the root
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") (Join-Path $mnt "_out\stud") } $refused   # not under the root (same start of the name)
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") (Join-Path $mnt "_out\other") } $refused  # not under the root
    }
    Check "prev run: with a mount point above -OutRoot, every other link is still refused" {
      function Test-VolumeMountPoint([string]$Folder) { return $Folder -ieq $mnt }
      New-Item -ItemType Junction -Path (Join-Path $disk "_link") -Target (Join-Path $disk "_out") | Out-Null
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$(Join-Path $mnt '_link\study\20261230-1200_a')") (Join-Path $mnt "_link\study") } $refused   # another link above the root
      New-Item -ItemType Junction -Path (Join-Path $disk "_out\link") -Target (Join-Path $disk "_out\study") | Out-Null
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$(Join-Path $mnt '_out\link\20261230-1200_a')") (Join-Path $mnt "_out\link") } $refused        # the root is a link
      New-Item -ItemType Junction -Path (Join-Path $disk "_out\study\b") -Target $diskRun | Out-Null
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$(Join-Path $root 'b')") $root } $refused                                                        # the run folder is a link
      New-Item -ItemType Junction -Path (Join-Path $diskRun "inner") -Target $ws | Out-Null
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $root } $refused                                                                          # a link inside the run folder
      function Test-VolumeMountPoint([string]$Folder) { return $true }
      Assert-Throws { ConvertTo-PrevRunMounts @("prev=$run") $root } $refused                                                                          # even if it were a mount point
    }
    Check "data: no exception for a mount point above a dataset" {
      function Test-VolumeMountPoint([string]$Folder) { return $true }
      Assert-Throws { Assert-NoReparsePoint $run } $refused
    }
    Check "volume mount point: Windows' own answer" {
      foreach ($no in "", "x", "C:", "C:\", $tmp, $disk, $mnt, (Join-Path $tmp "nope")) { Assert-True (-not (Test-VolumeMountPoint $no)) "'$no' is not a mount point" }
      # The mount points this computer already has (only looked at; none on most computers; mountvol lists the folders too).
      $real = @(mountvol.exe | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '\A[A-Za-z]:\\.+\\\z' } | ForEach-Object { $_.TrimEnd('\') } |
        Where-Object { (Get-Item -LiteralPath $_ -Force -ErrorAction SilentlyContinue).Attributes -band [System.IO.FileAttributes]::ReparsePoint })
      foreach ($m in $real) { Assert-True (Test-VolumeMountPoint $m) "'$m' is a mount point" }
      # Junctions to a drive root and to those mount points. Each link itself is removed at once, before the temp folder is.
      foreach ($t in @("$($env:SystemDrive)\") + $real) {
        $j = Join-Path $tmp ("to-" + [guid]::NewGuid().ToString("N")); New-Item -ItemType Junction -Path $j -Target $t | Out-Null
        try { Assert-True (-not (Test-VolumeMountPoint $j)) "a junction to '$t' is not a mount point" } finally { [System.IO.Directory]::Delete($j, $false) }
      }
      Write-Host "     (mount points on this computer: $($real.Count))"
    }
  }
  Check "both launchers pass -OutRoot to the previous-run check" {
    foreach ($f in (Join-Path $PSScriptRoot "run.ps1"), (Join-Path (Split-Path -Parent $PSScriptRoot) "sandbox.ps1")) {
      Assert-True ((Get-Content -LiteralPath $f -Raw) -match '(?m)^\$prevRuns = ConvertTo-PrevRunMounts \$PrevRun \$OutRoot\r?$') $f
    }
  }
  Check "override: earlier runs at /in/<name> read-only" {
    $p = ConvertTo-PrevRunMounts @("prep=$prev")
    $r = New-MountOverride -Service "base" -Path (Join-Path $tmp "in.yml") -OutDir (Join-Path $runs "y") -PrevRuns $p
    $y = Get-Content -LiteralPath $r -Raw
    Assert-True ($y -match "target: /in/prep\s+read_only: true") "in ro"
    Assert-True ($y -match "target: /out") "out"
  }
  Check "RUN.md: earlier runs listed; data mounted without the policy check is flagged" {
    $o = Join-Path $tmp "runrec-prev"; New-Item -ItemType Directory -Path $o | Out-Null
    $snap = Get-GitSnapshot $ws
    Write-RunRecord -OutDir $o -RunId "20261207-1100_t" -Profile "base" -Cli "none" -Workspace $ws `
      -DataMounts (ConvertTo-DataMounts @("tiny=$d1")) -Before $snap -After $snap -Start (Get-Date) -End (Get-Date) `
      -MemPeak $null -MemLimit "4g" -ExitCode 0 -PrevRuns (ConvertTo-PrevRunMounts @("prep=$prev"))
    $t = Get-Content -LiteralPath (Join-Path $o "RUN.md") -Raw
    Assert-True ($t -match '## Previous runs \(read-only\)' -and $t -match '/in/prep') "prev runs"
    Assert-True ($t -match 'mounted without the policy check') "unchecked data flagged"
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
  # ── Declared inputs (S7 M1) ──
  # A closed version folder as ops/preservation/preserve.py writes it: "<sha256>  <rel>\n", LF, UTF-8.
  function New-ClosedVersion([string]$Dir, [hashtable]$Files) {
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    foreach ($k in $Files.Keys) {
      $f = Join-Path $Dir $k
      New-Item -ItemType Directory -Path (Split-Path -Parent $f) -Force | Out-Null
      [System.IO.File]::WriteAllText($f, $Files[$k])
    }
    $lines = foreach ($k in ($Files.Keys | ForEach-Object { $_.Replace('\', '/') } | Sort-Object)) {
      "$((Get-FileHash -LiteralPath (Join-Path $Dir $k) -Algorithm SHA256).Hash.ToLowerInvariant())  $k`n"
    }
    [System.IO.File]::WriteAllText((Join-Path $Dir "MANIFEST.sha256"), ($lines -join ""))
    return (Get-FileHash -LiteralPath (Join-Path $Dir "MANIFEST.sha256") -Algorithm SHA256).Hash.ToLowerInvariant()
  }
  $dsRoot = Join-Path $tmp "datasets\tiny"
  $v1 = Join-Path $dsRoot "v1"
  $v1Sha = New-ClosedVersion $v1 @{ "a.csv" = "x,y`n1,2`n"; "sub/b.txt" = "hello" }

  Check "data: name=path@sha256 parsed; bad hash refused" {
    $m = ConvertTo-DataMounts @("tiny=$v1@$($v1Sha.ToUpperInvariant())")
    Assert-True ($m[0].ExpectedSha256 -eq $v1Sha -and $m[0].Path -eq (Get-NormalizedPath $v1)) "parse"
    Assert-True ($null -eq (ConvertTo-DataMounts @("tiny=$v1"))[0].ExpectedSha256) "no hash"
    Assert-Throws { ConvertTo-DataMounts @("tiny=$v1@abc") } "Invalid hash"
  }
  Check "manifest: full check passes on a closed version" {
    $r = Test-DatasetManifest -Dir $v1 -ExpectedSha256 $v1Sha
    Assert-True ($r.Mode -eq "full" -and $r.Files -eq 2 -and $r.Bytes -eq 13) "got $($r.Files) files $($r.Bytes) bytes"
    Assert-Throws { Test-DatasetManifest -Dir $v1 -ExpectedSha256 $v1Sha -Mode "light" } "Unknown data check mode"
  }
  Check "manifest: a different declared hash stops" {
    Assert-Throws { Test-DatasetManifest -Dir $v1 -ExpectedSha256 ("0" * 64) } "Manifest hash differs"
  }
  Check "manifest: a changed, extra or missing file stops" {
    $v = Join-Path $dsRoot "v9"
    $sha = New-ClosedVersion $v @{ "a.csv" = "1"; "b.csv" = "2" }
    [System.IO.File]::WriteAllText((Join-Path $v "a.csv"), "9")
    Assert-Throws { Test-DatasetManifest -Dir $v -ExpectedSha256 $sha } "differs from its manifest"
    [System.IO.File]::WriteAllText((Join-Path $v "a.csv"), "1")
    [System.IO.File]::WriteAllText((Join-Path $v "c.csv"), "3")
    Assert-Throws { Test-DatasetManifest -Dir $v -ExpectedSha256 $sha } "not in its manifest"
    Remove-Item -LiteralPath (Join-Path $v "c.csv"), (Join-Path $v "b.csv")
    Assert-Throws { Test-DatasetManifest -Dir $v -ExpectedSha256 $sha } "missing 'b.csv'"
    Assert-Throws { Test-DatasetManifest -Dir $d1 -ExpectedSha256 $sha } "not closed"
  }
  Check "identity: _staging and non-version folders are refused" {
    $id = Get-DatasetIdentity $v1
    Assert-True ($id.Dataset -eq "tiny" -and $id.Version -eq "v1") "identity"
    Assert-Throws { Get-DatasetIdentity (Join-Path $dsRoot "_staging\v2") } "_staging"
    Assert-Throws { Get-DatasetIdentity (Join-Path $dsRoot "_staging") } "_staging"
    Assert-Throws { Get-DatasetIdentity (Join-Path $dsRoot "V2 final") } "not a version folder"
  }
  Check "policy: datasets list read strictly" {
    $txt = "study: t`ndatasets:   # versions`n  - name: tiny`n    version: v1`n    path: D:\Data\t\datasets\tiny\v1   # here`n    manifest_sha256: `"$v1Sha`"`n    restricted: false`n  - name: 'o''k'`n    path: 'C:\x\y'`nsources:`n  - id: s`n"
    $d = ConvertFrom-PolicyDatasets $txt
    Assert-True ($d.Count -eq 2) "count $($d.Count)"
    Assert-True ($d[0].path -eq 'D:\Data\t\datasets\tiny\v1' -and $d[0].manifest_sha256 -eq $v1Sha) "values"
    Assert-True ($d[1].name -eq "o'k" -and $d[1].path -eq 'C:\x\y') "quoted"
    Assert-True ((ConvertFrom-PolicyDatasets "datasets: []`n").Count -eq 0) "empty"
    Assert-Throws { ConvertFrom-PolicyDatasets "sources: []`n" } "no 'datasets:'"
    Assert-Throws { ConvertFrom-PolicyDatasets "datasets:`n  - path: `"D:\\x`"`n" } "single quotes"
    Assert-Throws { ConvertFrom-PolicyDatasets "datasets:`n  - path: [a, b]`n" } "plain or quoted"
    Assert-Throws { ConvertFrom-PolicyDatasets "datasets:`n  - name: a`n  junk`n" } "not supported"
  }
  Check "url credentials are not recorded" {
    Assert-True ((Hide-UrlCredential "https://u:tok@github.com/o/r.git") -eq "https://github.com/o/r.git") "hidden"
  }

  $hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
  if ($hasGit) {
    $repo = Join-Path $tmp "policy-repo"
    New-Item -ItemType Directory -Path (Join-Path $repo "policy") -Force | Out-Null
    $v2 = Join-Path $dsRoot "v2"
    $v2Sha = New-ClosedVersion $v2 @{ "a.csv" = "v2" }
    $rv = Join-Path $dsRoot "v1-confirmatory"
    $rvSha = New-ClosedVersion $rv @{ "h.csv" = "holdout" }
    $policyText = "sources:`n  - name: src1`n    dataset: tiny`n    script: collectors/c.py`n    url_prefix: 'https://example.org/a/ https://example.org/b/'`n    max_bytes: 1000`ndatasets:`n  - name: tiny`n    version: v1`n    path: '$v1'`n    manifest_sha256: $v1Sha`n  - name: tiny`n    path: '$rv'`n    manifest_sha256: $rvSha`n    restricted: true`n"
    [System.IO.File]::WriteAllText((Join-Path $repo "policy\data.yaml"), $policyText)
    New-Item -ItemType Directory -Path (Join-Path $repo "collectors") -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $repo "collectors\c.py"), "print('main')`nprint('lf')`n")
    & git -C $repo init -q -b main 2>$null
    & git -C $repo -c core.autocrlf=false -c user.name=t -c user.email=t@localhost add -A
    & git -C $repo -c core.autocrlf=false -c user.name=t -c user.email=t@localhost commit -q -m policy
    $head = (& git -C $repo rev-parse HEAD)
    # A work branch that adds v2 is not signed: only main counts.
    & git -C $repo checkout -q -b work
    [System.IO.File]::WriteAllText((Join-Path $repo "policy\data.yaml"), $policyText + "  - name: tiny`n    path: '$v2'`n    manifest_sha256: $v2Sha`n")
    [System.IO.File]::WriteAllText((Join-Path $repo "collectors\c.py"), "print('work')`n")
    & git -C $repo -c core.autocrlf=false -c user.name=t -c user.email=t@localhost commit -q -am "add v2"
    & git -C $repo checkout -q main

    Check "policy: read from main of a throwaway clone, commit recorded" {
      $p = Get-DataPolicy -Repo $repo
      Assert-True ($p.Commit -eq $head -and $p.Branch -eq "main" -and $p.Datasets.Count -eq 2) "commit $($p.Commit)"
      Assert-Throws { Get-DataPolicy -Repo $repo -File "policy/none.yaml" } "has no 'policy/none.yaml'"
      Assert-Throws { Get-DataPolicy -Repo $repo -Branch "nope" } "Could not read branch"
      Assert-Throws { Get-DataPolicy -Repo "" } "-PolicyRepo is required"
      Assert-Throws { Get-DataPolicy -Repo $repo -ForbiddenRoots @($tmp) } "overlaps"
    }
    Check "policy: sources read; the script is exported from main as committed (LF kept)" {
      $p = Get-DataPolicy -Repo $repo
      Assert-True ($p.Sources.Count -eq 1 -and $p.Sources[0].name -eq "src1" -and $p.Sources[0].url_prefix -eq 'https://example.org/a/ https://example.org/b/') "sources"
      $ex = Join-Path $tmp "export"
      New-Item -ItemType Directory -Path $ex | Out-Null
      $p2 = Get-DataPolicy -Repo $repo -ExportFiles @("collectors/c.py") -ExportDir $ex
      $bytes = [System.IO.File]::ReadAllText((Join-Path $ex "collectors\c.py"))
      Assert-True ($p2.Commit -eq $head -and $bytes -eq "print('main')`nprint('lf')`n") "exported '$bytes'"
      Assert-Throws { Get-DataPolicy -Repo $repo -ExportFiles @("collectors/none.py") -ExportDir $ex } "has no 'collectors/none.py'"
      Assert-Throws { Get-DataPolicy -Repo $repo -ExportFiles @("../x.py") -ExportDir $ex } "unsafe path"
      Assert-True ((ConvertFrom-PolicyList "datasets: []`n" "sources" -Optional).Count -eq 0) "optional sources"
    }
    Check "inputs: in-policy version passes; record has version, hash and policy commit" {
      $p = Get-DataPolicy -Repo $repo
      $r = Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$v1@$v1Sha")) -Policy $p
      Assert-True ($r.Count -eq 1 -and $r[0].version -eq "v1" -and $r[0].manifest_sha256 -eq $v1Sha -and $r[0].policy_commit -eq $head -and $r[0].check -match '^full sha256: 2 files') "record"
    }
    Check "inputs: the three refusals (wrong hash, _staging, version outside the policy)" {
      $p = Get-DataPolicy -Repo $repo
      Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$v1@$('0' * 64)")) -Policy $p } "not the one in the policy"
      $st = Join-Path $dsRoot "_staging\v3"; $stSha = New-ClosedVersion $st @{ "a.csv" = "s" }
      Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$st@$stSha")) -Policy $p } "_staging"
      Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$v2@$v2Sha")) -Policy $p } "not in the policy"
    }
    Check "inputs: no declared hash, restricted version, and content drift are refused" {
      $p = Get-DataPolicy -Repo $repo
      Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$v1")) -Policy $p } "no declared manifest hash"
      Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("h=$rv@$rvSha")) -Policy $p } "restricted"
      $f = Join-Path $v1 "a.csv"; $orig = [System.IO.File]::ReadAllText($f)
      [System.IO.File]::WriteAllText($f, "tampered")
      try { Assert-Throws { Assert-DataInputs -DataMounts (ConvertTo-DataMounts @("tiny=$v1@$v1Sha")) -Policy $p } "differs from its manifest" }
      finally { [System.IO.File]::WriteAllText($f, $orig) }
    }
    Check "RUN.md: inputs, image and policy commit are written" {
      $p = Get-DataPolicy -Repo $repo
      $m = ConvertTo-DataMounts @("tiny=$v1@$v1Sha")
      $r = Assert-DataInputs -DataMounts $m -Policy $p
      $o = Join-Path $tmp "runrec"; New-Item -ItemType Directory -Path $o | Out-Null
      $snap = Get-GitSnapshot $ws
      Write-RunRecord -OutDir $o -RunId "20261206-1400_t" -Profile "base" -Cli "claude" -Workspace $ws -DataMounts $m `
        -Before $snap -After $snap -Start (Get-Date) -End (Get-Date) -MemPeak $null -MemLimit "4g" -ExitCode 0 `
        -Inputs $r -Policy $p -ImageId "sha256:abc"
      $t = Get-Content -LiteralPath (Join-Path $o "RUN.md") -Raw
      Assert-True ($t -match 'image: `sha256:abc`') "image"
      Assert-True ($t -match "commit ``$head``") "policy commit"
      Assert-True ($t -match [regex]::Escape($v1Sha) -and $t -match '"version": "v1"') "inputs"
    }
  }
  Check "override: single quotes in paths are escaped" {
    Assert-True ((ConvertTo-YamlString "C:\a'b") -eq "'C:\a''b'") "yaml quoting"
  }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { Write-Host "$script:failures check(s) failed"; exit 1 }
Write-Host "all checks passed"
