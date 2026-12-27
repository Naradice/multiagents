<#
.SYNOPSIS
  Config B snapshot copy (design §3.2 4b, the builder step). Writes the allowed folder of the approved commit
  into a NEW -SnapshotDir, using the raw blob bytes (git cat-file blob, no text conversion).
.DESCRIPTION
  This process only writes the snapshot. It is not the checker: self-check.ps1 runs snapshot-check.ps1 as a
  separate process on the result. As a final step this script also runs the full check (Test-ConfigBSnapshot)
  and removes the new folder if anything is wrong.
  Fail closed: the approved tree is validated before anything is written (odd entries, symlinks, submodules,
  excluded names throw there); an existing -SnapshotDir is refused, never written into.
  Exit 0 = copied and verified. Any other exit = nothing is left behind.
#>
param(
  [Parameter(Mandatory)][string]$RepoDir,
  [Parameter(Mandatory)][string]$Commit,
  [Parameter(Mandatory)][string]$AllowedFolder,
  [Parameter(Mandatory)][string]$SnapshotDir
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "snapshot.ps1")

try {
  $full = Get-SnapshotFullPath $SnapshotDir
  if (Test-Path -LiteralPath $full) { throw "SnapshotDir '$full' already exists; refusing to write into it." }
  $repo = Get-SnapshotFullPath $RepoDir

  # 1. Validate the approved tree first (throws on anything that is not a plain regular file, or an excluded name).
  $null = Get-ConfigBTreeManifest -RepoDir $repo -Commit $Commit -AllowedFolder $AllowedFolder

  # 2. List the same records again, this time with the blob ids, and write each blob's exact bytes.
  $ls = Invoke-ConfigBGit $repo @("ls-tree", "-r", "-z", "--full-tree", $Commit, "--", $AllowedFolder)
  if ($ls.ExitCode -ne 0) { throw "git ls-tree failed: $($ls.Err)" }
  $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($ls.Bytes)
  $prefix = "$AllowedFolder/"
  $records = @($text.Split([char]0) | Where-Object { $_ -ne "" })

  $created = $false
  try {
    [System.IO.Directory]::CreateDirectory($full) | Out-Null
    $created = $true
    $count = 0
    foreach ($r in $records) {
      if ($r -cnotmatch '\A(\d{6}) (\w+) ([0-9a-f]{40})\t([\s\S]+)\z') { throw "Unreadable git tree record: '$r'." }
      $oid = $Matches[3]
      $rel = $Matches[4].Substring($prefix.Length)
      $blob = Invoke-ConfigBGit $repo @("cat-file", "blob", $oid)
      if ($blob.ExitCode -ne 0) { throw "git cat-file failed for '$rel': $($blob.Err)" }
      $dest = Join-Path $full ($rel.Replace('/', '\'))
      [System.IO.Directory]::CreateDirectory((Split-Path -Parent $dest)) | Out-Null
      [System.IO.File]::WriteAllBytes($dest, $blob.Bytes)
      $count++
    }
    # 3. The full check, in this process too: nothing is kept unless it passes.
    $msg = Test-ConfigBSnapshot -SnapshotDir $full -RepoDir $repo -Commit $Commit -AllowedFolder $AllowedFolder
    Write-Host "copied $count file(s); $msg"
    exit 0
  } catch {
    if ($created) { Remove-Item -LiteralPath $full -Recurse -Force }
    throw
  }
} catch {
  Write-Host "FAIL snapshot copy: $($_.Exception.Message)"
  exit 1
}
