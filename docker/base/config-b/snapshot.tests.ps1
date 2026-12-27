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
  $o = & git -C $Dir -c core.autocrlf=false -c core.protectNTFS=false -c user.name=t -c user.email=t@example.invalid @GitArgs 2>&1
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
  Git-T $repo @("checkout", "-q", "-f", "-B", "case-$Name", $base) | Out-Null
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

# ── QA revision 2026-12-27 (on 66f5165). Each case below must FAIL on 66f5165 and PASS on the fix. ──

function Set-RawFile([string]$Path, [string]$Text) {
  # The \\?\ form writes the name exactly as given (a trailing dot, a space, a device name). Own helper, so this
  # file runs the same against an older snapshot.ps1.
  # Paths passed here are already absolute (no GetFullPath: it would rewrite a name such as NUL).
  [System.IO.File]::WriteAllText('\\?\' + $Path, $Text)
}
function Get-BlobOid([string]$Text) {
  $f = Join-Path $WorkDir ("blob-" + [guid]::NewGuid().ToString("N") + ".bin")
  [System.IO.File]::WriteAllBytes($f, [Text.Encoding]::UTF8.GetBytes($Text))
  return (Git-T $repo @("hash-object", "-w", $f)).Trim()
}
function Copy-PkgSnap([string]$Name) {
  $dest = Join-Path $WorkDir "pkgsnap-$Name"
  if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
  Copy-Item -LiteralPath $goodSnap -Destination $dest -Recurse
  return $dest
}

# Setup: an evil commit that differs from base only in pkg/a.txt, and its exact snapshot.
$script:evil = $null
$script:snapEvil = $null
Check "setup: evil commit (pkg/a.txt changed) and its snapshot" {
  Git-T $repo @("checkout", "-q", "-f", "-B", "qa-evil", $base) | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $repo "pkg/a.txt"), "EVIL`n")
  Git-T $repo @("commit", "-q", "-am", "evil") | Out-Null
  $script:evil = (Git-T $repo @("rev-parse", "HEAD")).Trim()
  $script:snapEvil = New-Snap $script:evil "evil"
  Git-T $repo @("checkout", "-q", "-f", "-B", "qa-base", $base) | Out-Null
}

# ── QA1: replace refs and GIT_* environment must not change what is read ──
Check "QA1a: a replace ref on the approved commit is ignored (evil snapshot rejected)" {
  Git-T $repo @("replace", $base, $script:evil) | Out-Null
  try { Expect-Throw { Test-Snap $script:snapEvil $base } 'content differs: a\.txt' }
  finally { Git-T $repo @("replace", "-d", $base) | Out-Null }
}
Check "QA1b: a replace ref on the approved tree is ignored" {
  $tBase = (Git-T $repo @("rev-parse", "$base`:pkg")).Trim(); $tEvil = (Git-T $repo @("rev-parse", "$($script:evil)`:pkg")).Trim()
  Git-T $repo @("replace", $tBase, $tEvil) | Out-Null
  try { Expect-Throw { Test-Snap $script:snapEvil $base } 'content differs: a\.txt' }
  finally { Git-T $repo @("replace", "-d", $tBase) | Out-Null }
}
Check "QA1c: a replace ref on an approved blob is ignored" {
  $bBase = (Git-T $repo @("rev-parse", "$base`:pkg/a.txt")).Trim(); $bEvil = (Git-T $repo @("rev-parse", "$($script:evil)`:pkg/a.txt")).Trim()
  Git-T $repo @("replace", $bBase, $bEvil) | Out-Null
  try { Expect-Throw { Test-Snap $script:snapEvil $base } 'content differs: a\.txt' }
  finally { Git-T $repo @("replace", "-d", $bBase) | Out-Null }
}
Check "QA1d: a custom replace ref (GIT_REPLACE_REF_BASE) is ignored" {
  Git-T $repo @("update-ref", "refs/custom-rep/$base", $script:evil) | Out-Null
  $saved = $env:GIT_REPLACE_REF_BASE
  try {
    $env:GIT_REPLACE_REF_BASE = 'refs/custom-rep/'
    Expect-Throw { Test-Snap $script:snapEvil $base } 'content differs: a\.txt'
  } finally {
    $env:GIT_REPLACE_REF_BASE = $saved
    if ($null -eq $saved) { Remove-Item Env:GIT_REPLACE_REF_BASE -ErrorAction SilentlyContinue }
    Git-T $repo @("update-ref", "-d", "refs/custom-rep/$base") | Out-Null
  }
}
Check "QA1e: GIT_DIR pointing at another repo cannot supply the approved commit" {
  $evilRepo = Join-Path $WorkDir "evil-repo"
  if (Test-Path -LiteralPath $evilRepo) { Remove-Item -LiteralPath $evilRepo -Recurse -Force }   # a re-run starts clean
  New-Item -ItemType Directory -Path (Join-Path $evilRepo "pkg") -Force | Out-Null
  Git-T $evilRepo @("init", "-q") | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $evilRepo "pkg/a.txt"), "EVIL2`n")
  Git-T $evilRepo @("add", "-A") | Out-Null
  Git-T $evilRepo @("commit", "-q", "-m", "e") | Out-Null
  $e = (Git-T $evilRepo @("rev-parse", "HEAD")).Trim()
  $snapE = Join-Path $WorkDir "snap-genv\pkg"
  New-Item -ItemType Directory -Path $snapE -Force | Out-Null
  [System.IO.File]::WriteAllText((Join-Path $snapE "a.txt"), "EVIL2`n")
  $env:GIT_DIR = (Join-Path $evilRepo ".git")
  try { Expect-Throw { Test-ConfigBSnapshot -SnapshotDir $snapE -RepoDir $repo -Commit $e -AllowedFolder "pkg" } 'is not a commit' }
  finally { Remove-Item Env:GIT_DIR -ErrorAction SilentlyContinue }
}
Check "QA1f: GIT_OBJECT_DIRECTORY / GIT_ALTERNATE_OBJECT_DIRECTORIES cannot supply the commit" {
  $evilRepo = Join-Path $WorkDir "evil-repo"
  $e = (Git-T $evilRepo @("rev-parse", "HEAD")).Trim()
  $snapE = Join-Path $WorkDir "snap-genv\pkg"
  $env:GIT_ALTERNATE_OBJECT_DIRECTORIES = (Join-Path $evilRepo ".git\objects")
  try { Expect-Throw { Test-ConfigBSnapshot -SnapshotDir $snapE -RepoDir $repo -Commit $e -AllowedFolder "pkg" } 'is not a commit' }
  finally { Remove-Item Env:GIT_ALTERNATE_OBJECT_DIRECTORIES -ErrorAction SilentlyContinue }
  $env:GIT_OBJECT_DIRECTORY = (Join-Path $evilRepo ".git\objects")
  try { Expect-Throw { Test-ConfigBSnapshot -SnapshotDir $snapE -RepoDir $repo -Commit $e -AllowedFolder "pkg" } 'is not a commit' }
  finally { Remove-Item Env:GIT_OBJECT_DIRECTORY -ErrorAction SilentlyContinue }
}

# ── QA1g: an annotated tag object is not a commit (cat-file ^{commit} used to peel it) ──
Check "QA1g: an annotated tag id is refused as the approved commit" {
  Git-T $repo @("tag", "-a", "qa-tag", "-m", "qa", $base) | Out-Null
  try {
    $tagSha = (Git-T $repo @("rev-parse", "refs/tags/qa-tag")).Trim()
    Expect-Throw { Test-Snap $goodSnap $tagSha } 'is not a commit'
  } finally { Git-T $repo @("tag", "-d", "qa-tag") | Out-Null }
}

# ── QA2: names Windows would rewrite (trailing dot, device name) must be refused, not hashed as another file ──
$script:oidGood = $null
$script:oidEmpty = $null
Check "QA2 setup: blobs for 'good' and empty content" {
  $script:oidGood = Get-BlobOid "good`n"
  $script:oidEmpty = Get-BlobOid ""
}
Check "QA2a: approved tree holds 'foo' and 'foo.'; snapshot's 'foo.' differs: refused (trailing dot)" {
  Git-T $repo @("checkout", "-q", "-f", "-B", "qa-dot", $base) | Out-Null
  Git-T $repo @("update-index", "--add", "--cacheinfo", "100644,$($script:oidGood),pkg/foo") | Out-Null
  Git-T $repo @("update-index", "--add", "--cacheinfo", "100644,$($script:oidGood),pkg/foo.") | Out-Null
  Git-T $repo @("commit", "-q", "--allow-empty", "-m", "dot") | Out-Null
  $c = (Git-T $repo @("rev-parse", "HEAD")).Trim()
  $snap = Copy-PkgSnap "dot"
  [System.IO.File]::WriteAllText((Join-Path $snap "foo"), "good`n")
  Set-RawFile (Join-Path $snap "foo.") "EVIL_VISIBLE`n"
  Expect-Throw { Test-Snap $snap $c } 'Windows would rewrite'
}
Check "QA2b: approved tree holds a device name 'NUL'; snapshot's NUL differs: refused (reserved name)" {
  Git-T $repo @("checkout", "-q", "-f", "-B", "qa-nul", $base) | Out-Null
  Git-T $repo @("update-index", "--add", "--cacheinfo", "100644,$($script:oidEmpty),pkg/NUL") | Out-Null
  Git-T $repo @("commit", "-q", "--allow-empty", "-m", "nul") | Out-Null
  $c = (Git-T $repo @("rev-parse", "HEAD")).Trim()
  $snap = Copy-PkgSnap "nul"
  Set-RawFile (Join-Path $snap "NUL") "EVIL_IN_NUL_FILE`n"
  Expect-Throw { Test-Snap $snap $c } 'reserved device name'
}
Check "QA2c: a snapshot file with a trailing space is refused (not read as the name without the space)" {
  $snap = Copy-PkgSnap "space"
  Set-RawFile (Join-Path $snap "a.txt ") "EVIL`n"
  Expect-Throw { Test-Snap $snap $base } 'Windows would rewrite'
}

# ── QA3: hard links ──
Check "QA3: a snapshot file that is a hard link to a file outside the snapshot is refused" {
  $snap = Copy-PkgSnap "hardlink"
  $ext = Join-Path $WorkDir "external-hl.txt"
  [System.IO.File]::WriteAllText($ext, "alpha`n")
  Remove-Item -LiteralPath (Join-Path $snap "a.txt") -Force
  New-Item -ItemType HardLink -Path (Join-Path $snap "a.txt") -Target $ext | Out-Null
  Expect-Throw { Test-Snap $snap $base } 'hard links'
}

# ── QA4: alternate data streams (file, folder, snapshot root) ──
Check "QA4a: an alternate data stream on a file is refused" {
  $snap = Copy-PkgSnap "ads-file"
  Set-RawFile (Join-Path $snap "a.txt:secret") "hidden payload"
  Expect-Throw { Test-Snap $snap $base } "alternate data stream '[^']*secret"
}
Check "QA4b: an alternate data stream on a folder is refused" {
  $snap = Copy-PkgSnap "ads-dir"
  Set-RawFile (Join-Path $snap "sub:secret") "hidden payload"
  Expect-Throw { Test-Snap $snap $base } "alternate data stream '[^']*secret"
}
Check "QA4c: an alternate data stream on the snapshot root is refused" {
  $snap = Copy-PkgSnap "ads-root"
  Set-RawFile "$snap`:secret" "hidden payload"
  Expect-Throw { Test-Snap $snap $base } "alternate data stream '[^']*secret"
}

# ── QA5: invalid UTF-8 in the tree must be refused, not replaced by U+FFFD ──
Check "QA5: a tree path that is not valid UTF-8 is refused (not replaced)" {
  Git-T $repo @("checkout", "-q", "-f", "-B", "qa-utf8", $base) | Out-Null
  $prefix = [Text.Encoding]::ASCII.GetBytes("100644 $($script:oidGood)`tpkg/bad")
  $line = [byte[]]($prefix + [byte]0x80 + [Text.Encoding]::ASCII.GetBytes(".txt`n"))
  $info = Join-Path $WorkDir "index-info.txt"
  [System.IO.File]::WriteAllBytes($info, $line)
  $o = & cmd /c "git -C ""$repo"" update-index --index-info < ""$info""" 2>&1
  if ($LASTEXITCODE -ne 0) { throw "update-index --index-info failed: $o" }
  Git-T $repo @("commit", "-q", "--allow-empty", "-m", "utf8") | Out-Null
  $c = (Git-T $repo @("rev-parse", "HEAD")).Trim()
  $snap = Copy-PkgSnap "utf8"
  [System.IO.File]::WriteAllText((Join-Path $snap ("bad" + [char]0xFFFD + ".txt")), "good`n")
  Expect-Throw { Test-Snap $snap $c } 'not valid UTF-8'
}

# ── QA6: relative paths and drive roots ──
Check "QA6a: relative RepoDir and SnapshotDir resolve from PowerShell's location (process directory differs)" {
  $dirA = Join-Path $WorkDir "cwd-a"; $dirB = Join-Path $WorkDir "cwd-b"
  foreach ($d in @($dirA, $dirB)) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
  New-Item -ItemType Directory -Path $dirA, $dirB -Force | Out-Null
  New-Item -ItemType Directory -Path (Join-Path $dirA "r") -Force | Out-Null
  Git-T (Join-Path $dirA "r") @("init", "-q") | Out-Null       # dirA\r is a repo without the approved commit
  & git clone -q $repo (Join-Path $dirB "r") 2>&1 | Out-Null
  $snapB = Join-Path $dirB "snap"
  Copy-Item -LiteralPath $goodSnap -Destination $snapB -Recurse
  $savedDir = [Environment]::CurrentDirectory; $savedLoc = (Get-Location).Path
  try {
    [Environment]::CurrentDirectory = (Join-Path $dirA "r")
    Set-Location $dirB
    $msg = Test-ConfigBSnapshot -SnapshotDir ".\snap" -RepoDir ".\r" -Commit $base -AllowedFolder "pkg"
    Assert-True ($msg -match '4 file\(s\)') "message: $msg"
  } finally { Set-Location $savedLoc; [Environment]::CurrentDirectory = $savedDir }
}
Check "QA6b: SnapshotDir 'X:\' (a drive root) lists the root, not the drive's current folder" {
  $used = [IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name[0] }
  $letter = @('X','W','V','U','T','S','R','Q') | Where-Object { $used -notcontains [char]$_ } | Select-Object -First 1
  if (-not $letter) { $script:skipped++; Write-Host "     skipped: no free drive letter for subst"; return }
  $srRoot = Copy-PkgSnap "root"          # the snapshot's root holds exactly the approved folder's files
  [System.IO.File]::WriteAllText((Join-Path $srRoot "extra_root.txt"), "x`n")
  & subst "$letter`:" $srRoot | Out-Null
  $savedLoc = (Get-Location).Path
  try {
    Set-Location "$letter`:\sub"
    Expect-Throw { Test-ConfigBSnapshot -SnapshotDir "$letter`:\" -RepoDir $repo -Commit $base -AllowedFolder "pkg" } 'extra file: extra_root\.txt'
  } finally { Set-Location $savedLoc; & subst "$letter`:" /d | Out-Null }
}

Write-Host ""
Write-Host "snapshot tests: $($script:failures) failure(s), $($script:skipped) skipped (see SKIP lines above)"
if ($script:failures -eq 0) { Write-Host "snapshot tests: PASS"; exit 0 }
Write-Host "snapshot tests: FAIL" -ForegroundColor Red
exit 1
