# Config B snapshot check (design 隔離水準2 config B の設計案 §3.2 4b, PM note 2026-12-27).
# Dot-source: . (Join-Path $PSScriptRoot "snapshot.ps1")
#
# The check is run by a separate, read-only process (snapshot-check.ps1), not by the process that builds the
# snapshot. It derives the approved list itself: the files and their raw-byte sha256 come from the approved
# commit's git tree, restricted to the allowed folder. No list file is read. It writes nothing.
#
# Fail closed: every mismatch, every unexpected entry kind and every input it does not understand is a
# failure (the function throws). Nothing here is a warning.
#
# Trusted inputs (for now): RepoDir, Commit and AllowedFolder are supplied by the trusted caller. Fetching them
# from the approval record comes with the wiring (design §6.3, open).

Set-StrictMode -Version 3

# Names refused anywhere in the approved tree or in the snapshot (design §3.2 4a, §3.2 4b PM note).
$script:SnapshotExcludedNames = @('holdout', 'credential')
# Upper bound on how many problems are listed in the failure message (the count is always exact).
$script:SnapshotMaxListedProblems = 20

# Runs git with the read-only flags and returns the raw stdout bytes (no text conversion, so the blob bytes
# are exact). --literal-pathspecs stops the folder name from being read as a glob.
function Invoke-ConfigBGit {
  param([Parameter(Mandatory)][string]$RepoDir, [Parameter(Mandatory)][string[]]$GitArgs)
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "git"
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  foreach ($a in (@("--no-optional-locks", "--literal-pathspecs", "-C", $RepoDir) + $GitArgs)) { $psi.ArgumentList.Add($a) }
  $p = [System.Diagnostics.Process]::new()
  $p.StartInfo = $psi
  [void]$p.Start()
  $errTask = $p.StandardError.ReadToEndAsync()
  $ms = [System.IO.MemoryStream]::new()
  $p.StandardOutput.BaseStream.CopyTo($ms)
  $p.WaitForExit()
  return [pscustomobject]@{ ExitCode = $p.ExitCode; Bytes = $ms.ToArray(); Err = $errTask.Result }
}

# A plain relative folder: no absolute or drive form, no backslash, no pathspec magic, no empty / '.' / '..' segment.
function Assert-SnapshotFolder([string]$Folder) {
  if ([string]::IsNullOrEmpty($Folder)) { throw "AllowedFolder is empty." }
  if ($Folder -cmatch '[\\:*?\[\]\x00-\x1f]') { throw "AllowedFolder '$Folder' contains a forbidden character." }
  if ($Folder.StartsWith("/") -or $Folder.EndsWith("/")) { throw "AllowedFolder '$Folder' must be a relative path without leading or trailing '/'." }
  foreach ($seg in $Folder.Split('/')) {
    if ($seg -eq "" -or $seg -eq "." -or $seg -eq "..") { throw "AllowedFolder '$Folder' has an empty, '.' or '..' segment." }
  }
}

# Returns the excluded word found in a relative path (case-insensitive), or $null.
function Find-SnapshotExcludedName([string]$RelPath) {
  foreach ($bad in $script:SnapshotExcludedNames) {
    if ($RelPath.IndexOf($bad, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $bad }
  }
  return $null
}

function Get-Sha256Hex([byte[]]$Bytes) {
  return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

# The approved list, derived from the git tree of the approved commit, restricted to AllowedFolder.
# Returns entries { Rel; Sha256 } where Rel is relative to AllowedFolder. Throws on anything that is not a
# plain regular file (symlink 120000, submodule 160000, other types) or that carries an excluded name.
function Get-ConfigBTreeManifest {
  param([Parameter(Mandatory)][string]$RepoDir, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$AllowedFolder)
  if ($Commit -cnotmatch '\A[0-9a-f]{40}\z') { throw "Commit must be a full 40-digit lowercase SHA, got '$Commit'." }
  Assert-SnapshotFolder $AllowedFolder
  if (-not (Test-Path -LiteralPath $RepoDir -PathType Container)) { throw "RepoDir '$RepoDir' is not a folder." }

  $kind = Invoke-ConfigBGit $RepoDir @("cat-file", "-t", "$Commit^{commit}")
  if ($kind.ExitCode -ne 0 -or ([Text.Encoding]::ASCII.GetString($kind.Bytes)).Trim() -cne "commit") {
    throw "Commit $Commit is not a commit in '$RepoDir'."
  }

  $ls = Invoke-ConfigBGit $RepoDir @("ls-tree", "-r", "-z", "--full-tree", $Commit, "--", $AllowedFolder)
  if ($ls.ExitCode -ne 0) { throw "git ls-tree failed: $($ls.Err)" }
  $prefix = "$AllowedFolder/"
  $records = @([Text.Encoding]::UTF8.GetString($ls.Bytes).Split([char]0) | Where-Object { $_ -ne "" })
  if ($records.Count -eq 0) { throw "AllowedFolder '$AllowedFolder' has no files in commit $Commit." }

  $entries = [System.Collections.Generic.List[object]]::new()
  foreach ($r in $records) {
    if ($r -cnotmatch '\A(\d{6}) (\w+) ([0-9a-f]{40})\t([\s\S]+)\z') { throw "Unreadable git tree record: '$r'." }
    $mode = $Matches[1]; $type = $Matches[2]; $oid = $Matches[3]; $path = $Matches[4]
    if (-not $path.StartsWith($prefix, [StringComparison]::Ordinal)) { throw "Tree path '$path' is outside AllowedFolder." }
    if ($mode -cne "100644" -and $mode -cne "100755") { throw "Tree entry '$path' has mode $mode (only regular files 100644/100755 are allowed; symlinks and submodules are refused)." }
    if ($type -cne "blob") { throw "Tree entry '$path' has type '$type' (only blobs are allowed)." }
    $excluded = Find-SnapshotExcludedName $path
    if ($excluded) { throw "Tree path '$path' contains the excluded name '$excluded'." }
    $blob = Invoke-ConfigBGit $RepoDir @("cat-file", "blob", $oid)
    if ($blob.ExitCode -ne 0) { throw "git cat-file failed for '$path': $($blob.Err)" }
    $entries.Add([pscustomobject]@{ Rel = $path.Substring($prefix.Length); Sha256 = (Get-Sha256Hex $blob.Bytes) })
  }
  return , $entries.ToArray()
}

# The snapshot as it is on disk: every file (hidden ones included) with its raw-byte sha256, and every folder.
# Throws on a reparse point (symlink, junction), on an excluded name, or on anything that is not a file or folder.
function Get-ConfigBSnapshotManifest {
  param([Parameter(Mandatory)][string]$SnapshotDir)
  if (-not (Test-Path -LiteralPath $SnapshotDir -PathType Container)) { throw "SnapshotDir '$SnapshotDir' is not a folder." }
  $rootItem = Get-Item -LiteralPath $SnapshotDir -Force -ErrorAction Stop
  if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "SnapshotDir is a reparse point (symlink or junction)." }
  $root = $rootItem.FullName.TrimEnd('\', '/')

  $files = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $dirs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $items = Get-ChildItem -LiteralPath $root -Force -Recurse -ErrorAction Stop
  foreach ($it in $items) {
    $rel = $it.FullName.Substring($root.Length + 1).Replace('\', '/')
    if ($it.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Snapshot entry '$rel' is a reparse point (symlink or junction)." }
    $excluded = Find-SnapshotExcludedName $rel
    if ($excluded) { throw "Snapshot path '$rel' contains the excluded name '$excluded'." }
    if ($it -is [System.IO.DirectoryInfo]) { [void]$dirs.Add($rel); continue }
    if ($it -isnot [System.IO.FileInfo]) { throw "Snapshot entry '$rel' is neither a file nor a folder." }
    $files[$rel] = Get-Sha256Hex ([System.IO.File]::ReadAllBytes($it.FullName))
  }
  return [pscustomobject]@{ Files = $files; Dirs = $dirs }
}

# The check itself. Throws with every problem (up to a limit) if the snapshot is not exactly the approved tree
# restricted to AllowedFolder. Returns a one-line success message.
function Test-ConfigBSnapshot {
  param(
    [Parameter(Mandatory)][string]$SnapshotDir,
    [Parameter(Mandatory)][string]$RepoDir,
    [Parameter(Mandatory)][string]$Commit,
    [Parameter(Mandatory)][string]$AllowedFolder
  )
  $expected = Get-ConfigBTreeManifest -RepoDir $RepoDir -Commit $Commit -AllowedFolder $AllowedFolder
  $actual = Get-ConfigBSnapshotManifest -SnapshotDir $SnapshotDir

  $expFiles = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $expDirs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($e in $expected) {
    if ($expFiles.ContainsKey($e.Rel)) { throw "Approved tree has a duplicate path '$($e.Rel)'." }
    $expFiles[$e.Rel] = $e.Sha256
    $parts = $e.Rel.Split('/')
    for ($i = 1; $i -lt $parts.Count; $i++) { [void]$expDirs.Add(($parts[0..($i - 1)] -join '/')) }
  }

  $problems = [System.Collections.Generic.List[string]]::new()
  foreach ($k in $expFiles.Keys) {
    if (-not $actual.Files.ContainsKey($k)) { $problems.Add("missing file: $k") }
    elseif ($actual.Files[$k] -cne $expFiles[$k]) { $problems.Add("content differs: $k") }
  }
  foreach ($k in $actual.Files.Keys) { if (-not $expFiles.ContainsKey($k)) { $problems.Add("extra file: $k") } }
  foreach ($d in $expDirs) { if (-not $actual.Dirs.Contains($d)) { $problems.Add("missing folder: $d") } }
  foreach ($d in $actual.Dirs) { if (-not $expDirs.Contains($d)) { $problems.Add("extra folder: $d") } }

  if ($problems.Count -gt 0) {
    $shown = @($problems | Select-Object -First $script:SnapshotMaxListedProblems)
    $more = $problems.Count - $shown.Count
    $tail = if ($more -gt 0) { "; and $more more" } else { "" }
    throw "snapshot check failed ($($problems.Count) problem(s)): $($shown -join '; ')$tail"
  }
  return "snapshot matches commit $Commit, folder '$AllowedFolder': $($expFiles.Count) file(s), sha256 equal"
}
