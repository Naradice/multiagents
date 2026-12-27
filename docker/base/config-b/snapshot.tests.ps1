<#
.SYNOPSIS
  Config B snapshot check (design §3.2 4b) tests. No Docker needed: they build temporary git repositories and
  snapshots, then check that the checker accepts the exact approved tree and rejects every kind of bad snapshot
  or bad approved tree.
    pwsh -NoProfile -File docker/base/config-b/snapshot.tests.ps1
  Writes only under the work folder (a temp folder by default). Exit 0 only if every case passes.
#>
param(
  [string]$WorkDir = (Join-Path ([System.IO.Path]::GetTempPath()) ("cfgb-snap-" + [guid]::NewGuid().ToString("N")))
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "snapshot.ps1")

$script:failures = 0
$script:skipped = 0
function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name :: $($_.Exception.Message)" }
}
function Assert-True($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }
function Expect-Throw([scriptblock]$Body, [string]$Pattern) {
  try { & $Body } catch {
    if ($_.Exception.Message -notmatch $Pattern) { throw "threw '$($_.Exception.Message)', expected /$Pattern/" }
    return
  }
  throw "did not throw (expected /$Pattern/)"
}
function Git-T([string]$Dir, [string[]]$GitArgs) {
  $o = & git -C $Dir -c core.autocrlf=false -c user.name=t -c user.email=t@example.invalid @GitArgs 2>&1
  if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') failed: $o" }
  return ($o | ForEach-Object { "$_" }) -join "`n"
}

New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null
$repo = Join-Path $WorkDir "repo"
New-Item -ItemType Directory -Path $repo -Force | Out-Null
Git-T $repo @("init", "-q") | Out-Null

# Base content: a folder with hidden, nested, binary and CRLF files, plus a file outside the folder.
New-Item -ItemType Directory -Path (Join-Path $repo "pkg/sub") -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $repo "pkg/a.txt"), "alpha`n")
[System.IO.File]::WriteAllText((Join-Path $repo "pkg/.hidden"), "hidden`n")
[System.IO.File]::WriteAllBytes((Join-Path $repo "pkg/sub/b.bin"), [byte[]](0..255))
[System.IO.File]::WriteAllText((Join-Path $repo "pkg/crlf.txt"), "line1`r`nline2`r`n")
[System.IO.File]::WriteAllText((Join-Path $repo "outside.txt"), "outside`n")
Git-T $repo @("add", "-A") | Out-Null
Git-T $repo @("commit", "-q", "-m", "base") | Out-Null
$base = (Git-T $repo @("rev-parse", "HEAD")).Trim()

# Builds a snapshot of a commit's folder with git archive (exact bytes, autocrlf off). Returns the folder with the files.
function New-Snap([string]$Commit, [string]$Name, [string]$Folder = "pkg") {
  $dest = Join-Path $WorkDir "snap-$Name"
  if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
  New-Item -ItemType Directory -Path $dest -Force | Out-Null
  $tar = Join-Path $WorkDir "snap-$Name.tar"
  Git-T $repo @("archive", "--format=tar", "-o", $tar, $Commit, $Folder) | Out-Null
  # Windows' own tar.exe (the GNU tar on PATH reads "C:" as a host name).
  & (Join-Path $env:SystemRoot "System32\tar.exe") -xf $tar -C $dest
  if ($LASTEXITCODE -ne 0) { throw "tar extract failed" }
  return (Join-Path $dest $Folder)
}
function Test-Snap([string]$Snap, [string]$Commit, [string]$Folder = "pkg") {
  return Test-ConfigBSnapshot -SnapshotDir $Snap -RepoDir $repo -Commit $Commit -AllowedFolder $Folder
}

# ── Accept ──
Check "good: an exact snapshot of the approved folder passes (hidden, nested, binary, CRLF)" {
  $snap = New-Snap $base "good"
  $msg = Test-Snap $snap $base
  Assert-True ($msg -match '4 file\(s\)') "message: $msg"
}

# ── Rejections of the snapshot's content ──
Check "reject: an extra file in the snapshot" {
  $snap = New-Snap $base "extra"; [System.IO.File]::WriteAllText((Join-Path $snap "extra.txt"), "x")
  Expect-Throw { Test-Snap $snap $base } 'extra file: extra\.txt'
}
Check "reject: a hidden file missing" {
  $snap = New-Snap $base "hidmiss"; Remove-Item -LiteralPath (Join-Path $snap ".hidden") -Force
  Expect-Throw { Test-Snap $snap $base } 'missing file: \.hidden'
}
Check "reject: one byte changed in a file" {
  $snap = New-Snap $base "byte"; [System.IO.File]::WriteAllText((Join-Path $snap "a.txt"), "alphA`n")
  Expect-Throw { Test-Snap $snap $base } 'content differs: a\.txt'
}
Check "reject: CRLF turned into LF (raw bytes, no conversion)" {
  $snap = New-Snap $base "eol"; [System.IO.File]::WriteAllText((Join-Path $snap "crlf.txt"), "line1`nline2`n")
  Expect-Throw { Test-Snap $snap $base } 'content differs: crlf\.txt'
}
Check "reject: a file renamed by case (a.txt -> A.txt)" {
  $snap = New-Snap $base "case"; Rename-Item -LiteralPath (Join-Path $snap "a.txt") -NewName "A.txt"
  Expect-Throw { Test-Snap $snap $base } 'missing file: a\.txt.*extra file: A\.txt'
}
Check "reject: a folder missing (its files are missing)" {
  $snap = New-Snap $base "subgone"; Remove-Item -LiteralPath (Join-Path $snap "sub") -Recurse -Force
  Expect-Throw { Test-Snap $snap $base } 'missing file: sub/b\.bin'
}
Check "reject: an extra empty folder" {
  $snap = New-Snap $base "emptydir"; New-Item -ItemType Directory -Path (Join-Path $snap "emptydir") | Out-Null
  Expect-Throw { Test-Snap $snap $base } 'extra folder: emptydir'
}
Check "reject: an extra nested file deep in the allowed folder" {
  $snap = New-Snap $base "deep"; New-Item -ItemType Directory -Path (Join-Path $snap "sub/deeper") -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $snap "sub/deeper/x.txt"), "x")
  Expect-Throw { Test-Snap $snap $base } 'extra file: sub/deeper/x\.txt'
}
Check "reject: an excluded name in the snapshot (credential)" {
  $snap = New-Snap $base "credname"; [System.IO.File]::WriteAllText((Join-Path $snap "credentials.json"), "{}")
  Expect-Throw { Test-Snap $snap $base } "excluded name 'credential'"
}
Check "reject: a junction (reparse point) inside the snapshot" {
  $snap = New-Snap $base "junction"; $target = Join-Path $WorkDir "junction-target"
  New-Item -ItemType Directory -Path $target -Force | Out-Null
  & cmd /c mklink /J "$(Join-Path $snap 'jlink')" "$target" | Out-Null
  Assert-True (Test-Path -LiteralPath (Join-Path $snap 'jlink')) "could not create the junction"
  Expect-Throw { Test-Snap $snap $base } 'reparse point'
}
Check "reject: a file symlink inside the snapshot (SKIP if this host cannot create symlinks)" {
  $snap = New-Snap $base "symlink"
  try { New-Item -ItemType SymbolicLink -Path (Join-Path $snap "sl.txt") -Target (Join-Path $snap "a.txt") -ErrorAction Stop | Out-Null }
  catch { $script:skipped++; Write-Host "     skipped: cannot create a symlink on this host ($($_.Exception.Message))"; return }
  Expect-Throw { Test-Snap $snap $base } 'reparse point'
}
Check "reject: the snapshot root is a file, not a folder" {
  $f = Join-Path $WorkDir "notadir.txt"; [System.IO.File]::WriteAllText($f, "x")
  Expect-Throw { Test-Snap $f $base } 'is not a folder'
}
Check "reject: the snapshot folder does not exist" {
  Expect-Throw { Test-Snap (Join-Path $WorkDir "no-such-dir") $base } 'is not a folder'
}
Check "good snapshot still passes after the rejections (no state carried over)" {
  $snap = New-Snap $base "good2"; Test-Snap $snap $base | Out-Null
}

# ── Rejections of the approved tree (the commit) ──
# Each case adds one bad entry in a new commit on top of base, then checks the checker refuses it. The good
# snapshot of base is the snapshot in every case (the tree check runs before the snapshot is read).
$goodSnap = New-Snap $base "forTree"
function New-BadCommit([string]$Name, [scriptblock]$Add) {
  Git-T $repo @("checkout", "-q", "-B", "case-$Name", $base) | Out-Null
  & $Add   # each case stages what it needs (add -A would drop index-only entries such as a symlink)
  Git-T $repo @("commit", "-q", "--allow-empty", "-m", $Name) | Out-Null
  return (Git-T $repo @("rev-parse", "HEAD")).Trim()
}
Check "reject: the approved tree holds a symlink (mode 120000)" {
  $c = New-BadCommit "symlink-entry" {
    $oid = ("a.txt" | & git -C $repo hash-object -w --stdin).Trim()
    Git-T $repo @("update-index", "--add", "--cacheinfo", "120000,$oid,pkg/link") | Out-Null
  }
  Expect-Throw { Test-Snap $goodSnap $c } "mode 120000"
}
Check "reject: the approved tree holds a submodule (mode 160000)" {
  $c = New-BadCommit "gitlink-entry" {
    Git-T $repo @("update-index", "--add", "--cacheinfo", "160000,$base,pkg/subm") | Out-Null
  }
  Expect-Throw { Test-Snap $goodSnap $c } "mode 160000"
}
Check "reject: the approved tree holds an excluded name (holdout)" {
  $c = New-BadCommit "holdout-name" {
    New-Item -ItemType Directory -Path (Join-Path $repo "pkg/holdout") -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $repo "pkg/holdout/h.csv"), "1`n")
    Git-T $repo @("add", "-A") | Out-Null
  }
  Expect-Throw { Test-Snap $goodSnap $c } "excluded name 'holdout'"
}
Check "reject: the commit is not a full 40-digit lowercase SHA (HEAD, short, uppercase)" {
  Expect-Throw { Test-Snap $goodSnap "HEAD" } "full 40-digit"
  Expect-Throw { Test-Snap $goodSnap $base.Substring(0, 12) } "full 40-digit"
  Expect-Throw { Test-Snap $goodSnap $base.ToUpperInvariant() } "full 40-digit"
}
Check "reject: a well-formed SHA that is not in the repo" {
  Expect-Throw { Test-Snap $goodSnap ("0" * 40) } "is not a commit"
}
Check "reject: the folder is missing from the approved commit" {
  Expect-Throw { Test-Snap $goodSnap $base "nope" } "has no files"
}
Check "reject: a sibling prefix does not leak in (folder 'pk' is not 'pkg')" {
  Expect-Throw { Test-Snap $goodSnap $base "pk" } "has no files"
}
Check "reject: unsafe AllowedFolder values (empty, absolute, trailing slash, '..', glob, drive, backslash)" {
  foreach ($f in @("", "/pkg", "pkg/", "../pkg", "pkg/../pkg", "./pkg", "pkg//sub", "pkg*", "C:pkg", "pkg\sub")) {
    Expect-Throw { Test-Snap $goodSnap $base $f } "AllowedFolder"
  }
}
Check "reject: RepoDir is not a folder" {
  Expect-Throw { Test-ConfigBSnapshot -SnapshotDir $goodSnap -RepoDir (Join-Path $WorkDir "no-repo") -Commit $base -AllowedFolder "pkg" } "is not a folder"
}

# ── The separate checker process (snapshot-check.ps1): exit codes and that it writes nothing ──
Check "checker process: exit 0 and PASS on the good snapshot; exit 1 and FAIL on a bad one; nothing written" {
  $before = (Get-ChildItem -LiteralPath $repo -Force -Recurse | ForEach-Object { $_.FullName }) -join "`n"
  $statusBefore = Git-T $repo @("status", "--porcelain")
  $script = Join-Path $PSScriptRoot "snapshot-check.ps1"
  $good = & pwsh -NoProfile -File $script -RepoDir $repo -Commit $base -AllowedFolder "pkg" -SnapshotDir $goodSnap 2>&1
  Assert-True ($LASTEXITCODE -eq 0) "good snapshot: exit $LASTEXITCODE ($good)"
  Assert-True ((@($good) -join "`n") -match '^PASS ') "good snapshot: no PASS line ($good)"
  $badSnap = New-Snap $base "proc-bad"; [System.IO.File]::WriteAllText((Join-Path $badSnap "extra.txt"), "x")
  $bad = & pwsh -NoProfile -File $script -RepoDir $repo -Commit $base -AllowedFolder "pkg" -SnapshotDir $badSnap 2>&1
  Assert-True ($LASTEXITCODE -eq 1) "bad snapshot: exit $LASTEXITCODE (expected 1)"
  Assert-True ((@($bad) -join "`n") -match 'extra file: extra\.txt') "bad snapshot: reason missing ($bad)"
  $after = (Get-ChildItem -LiteralPath $repo -Force -Recurse | ForEach-Object { $_.FullName }) -join "`n"
  Assert-True ($before -ceq $after) "checker changed the repo folder"
  Assert-True ((Git-T $repo @("status", "--porcelain")) -ceq $statusBefore) "checker changed git status"
}

Write-Host ""
Write-Host "snapshot tests: $($script:failures) failure(s), $($script:skipped) skipped (see SKIP lines above)"
if ($script:failures -eq 0) { Write-Host "snapshot tests: PASS"; exit 0 }
Write-Host "snapshot tests: FAIL" -ForegroundColor Red
exit 1
