<#
.SYNOPSIS
  Config B snapshot copy (design §3.2 4b, the builder step). Writes the allowed folder of the approved commit
  into a NEW -SnapshotDir, using the raw blob bytes (git cat-file blob, no text conversion).
.DESCRIPTION
  This process only writes the snapshot. It is not the checker: self-check.ps1 runs snapshot-check.ps1 as a
  separate process on the result. As a final step this script also runs the full check (Test-ConfigBSnapshot).
  Exclusive creation (R3): the snapshot folder is created with New-Item (fails if it exists), and every file with
  FileMode.CreateNew (fails if it exists). Nothing that already exists is written to, and cleanup removes only the
  folder this run created itself. Before each write the path is checked for reparse points (junctions, symlinks).
  Exit 0 = copied and verified. Any other exit = the new folder is removed if this run created it.
#>
param(
  [Parameter(Mandatory)][string]$RepoDir,
  [Parameter(Mandatory)][string]$Commit,
  [Parameter(Mandatory)][string]$AllowedFolder,
  [Parameter(Mandatory)][string]$SnapshotDir
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "snapshot.ps1")

$created = $false
$full = $null
try {
  $full = Get-SnapshotFullPath $SnapshotDir
  $repo = Get-SnapshotFullPath $RepoDir
  Assert-NoReparseChain $full

  # 1. Validate the approved tree first (throws on anything that is not a plain regular file, or an excluded name).
  $null = Get-ConfigBTreeManifest -RepoDir $repo -Commit $Commit -AllowedFolder $AllowedFolder

  # 2. Create the snapshot folder exclusively. New-Item without -Force fails if anything exists there.
  New-Item -ItemType Directory -Path $full -ErrorAction Stop | Out-Null
  $created = $true

  # 3. List the same records again, with blob ids, and write each blob's exact bytes into new files only.
  $ls = Invoke-ConfigBGit $repo @("ls-tree", "-r", "-z", "--full-tree", $Commit, "--", $AllowedFolder)
  if ($ls.ExitCode -ne 0) { throw "git ls-tree failed: $($ls.Err)" }
  $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($ls.Bytes)
  $prefix = "$AllowedFolder/"
  $records = @($text.Split([char]0) | Where-Object { $_ -ne "" })
  $count = 0
  foreach ($r in $records) {
    if ($r -cnotmatch '\A(\d{6}) (\w+) ([0-9a-f]{40})\t([\s\S]+)\z') { throw "Unreadable git tree record: '$r'." }
    $oid = $Matches[3]
    $rel = $Matches[4].Substring($prefix.Length)
    $blob = Invoke-ConfigBGit $repo @("cat-file", "blob", $oid)
    if ($blob.ExitCode -ne 0) { throw "git cat-file failed for '$rel': $($blob.Err)" }
    $dest = Join-Path $full ($rel.Replace('/', '\'))
    $parent = Split-Path -Parent $dest
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
      New-Item -ItemType Directory -Path $parent -ErrorAction Stop | Out-Null   # exclusive: a race fails here
    }
    Assert-NoReparseChain $dest
    $fs = [System.IO.FileStream]::new($dest, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $fs.Write($blob.Bytes, 0, $blob.Bytes.Length) } finally { $fs.Dispose() }
    $count++
  }

  # 4. The full check, in this process too: nothing is kept unless it passes.
  $msg = Test-ConfigBSnapshot -SnapshotDir $full -RepoDir $repo -Commit $Commit -AllowedFolder $AllowedFolder
  Write-Host "copied $count file(s); $msg"
  exit 0
} catch {
  if ($created -and $full) { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction SilentlyContinue }
  Write-Host "FAIL snapshot copy: $($_.Exception.Message)"
  exit 1
}
