<#
.SYNOPSIS
  Config B snapshot check (design §3.2 4b). A separate, read-only process: it reads the approved commit's git tree
  and the snapshot folder, compares them, and writes nothing (no list file, no state file).
.DESCRIPTION
  Exit 0 only if the snapshot is exactly the approved tree restricted to AllowedFolder (raw-byte sha256 per file,
  no extra or missing files or folders, no reparse points, no excluded names). Any other outcome exits 1.
  The builder of the snapshot must not run this script's process; self-check.ps1 starts it as a child process.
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
  $msg = Test-ConfigBSnapshot -SnapshotDir $SnapshotDir -RepoDir $RepoDir -Commit $Commit -AllowedFolder $AllowedFolder
  Write-Host "PASS $msg"
  exit 0
} catch {
  Write-Host "FAIL $($_.Exception.Message)"
  exit 1
}
