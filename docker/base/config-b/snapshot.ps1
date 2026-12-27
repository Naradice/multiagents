# Config B snapshot check (design 隔離水準2 config B の設計案 §3.2 4b, PM note 2026-12-27; QA fixes 2026-12-27).
# Dot-source: . (Join-Path $PSScriptRoot "snapshot.ps1")
#
# The check is run by a separate, read-only process (snapshot-check.ps1), not by the process that builds the
# snapshot. It derives the approved list itself: the files and their raw-byte sha256 come from the approved
# commit's git tree, restricted to the allowed folder. No list file is read. It writes nothing.
#
# Fail closed: every mismatch, every unexpected entry kind and every input it does not understand is a
# failure (the function throws). Nothing here is a warning. Odd inputs are refused, not normalised:
# replace refs and GIT_* environment are ignored by git, non-full commit ids are refused, names that Windows
# would rewrite (trailing dot or space, device names) are refused, hard links and alternate data streams are
# refused, invalid UTF-8 in the tree is refused, and relative or drive-relative paths are refused.
#
# Trusted inputs (for now): RepoDir, Commit and AllowedFolder are supplied by the trusted caller. Fetching them
# from the approval record comes with the wiring (design §6.3, open).

Set-StrictMode -Version 3

# Names refused anywhere in the approved tree or in the snapshot (design §3.2 4a, §3.2 4b PM note).
$script:SnapshotExcludedNames = @('holdout', 'credential')
# Upper bound on how many problems are listed in the failure message (the count is always exact).
$script:SnapshotMaxListedProblems = 20
# DOS device names Windows maps to devices, with or without an extension (base name before the first dot).
$script:WinReservedBaseNames = @('CON', 'PRN', 'AUX', 'NUL', 'CONIN$', 'CONOUT$') +
  @(1..9 | ForEach-Object { "COM$_" }) + @(1..9 | ForEach-Object { "LPT$_" }) +
  @('COM' + [char]0x00B9, 'COM' + [char]0x00B2, 'COM' + [char]0x00B3, 'LPT' + [char]0x00B9, 'LPT' + [char]0x00B2, 'LPT' + [char]0x00B3)

if (-not ('CfgBSnapWin32' -as [type])) {
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class CfgBSnapWin32 {
  const uint FILE_SHARE_ALL = 7;
  const uint OPEN_EXISTING = 3;
  const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
  const int ERROR_HANDLE_EOF = 38;
  static readonly IntPtr INVALID = new IntPtr(-1);

  [StructLayout(LayoutKind.Sequential)]
  public struct BY_HANDLE_FILE_INFORMATION {
    public uint dwFileAttributes;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftCreationTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftLastAccessTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftLastWriteTime;
    public uint dwVolumeSerialNumber;
    public uint nFileSizeHigh;
    public uint nFileSizeLow;
    public uint nNumberOfLinks;
    public uint nFileIndexHigh;
    public uint nFileIndexLow;
  }

  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct WIN32_FIND_STREAM_DATA {
    public long StreamSize;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)]
    public string cStreamName;
  }

  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sa, uint disp, uint flags, IntPtr tmpl);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool GetFileInformationByHandle(IntPtr h, out BY_HANDLE_FILE_INFORMATION info);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool CloseHandle(IntPtr h);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern IntPtr FindFirstStreamW(string name, int infoLevel, out WIN32_FIND_STREAM_DATA data, uint flags);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  static extern bool FindNextStreamW(IntPtr h, out WIN32_FIND_STREAM_DATA data);
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool FindClose(IntPtr h);

  // Number of hard links of an existing path (query only: no read access needed).
  public static uint LinkCount(string path) {
    IntPtr h = CreateFileW(path, 0, FILE_SHARE_ALL, IntPtr.Zero, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, IntPtr.Zero);
    if (h == INVALID) throw new Win32Exception(Marshal.GetLastWin32Error(), "open " + path);
    try {
      BY_HANDLE_FILE_INFORMATION info;
      if (!GetFileInformationByHandle(h, out info)) throw new Win32Exception(Marshal.GetLastWin32Error(), "file information " + path);
      return info.nNumberOfLinks;
    } finally { CloseHandle(h); }
  }

  // Every stream of a path, including the default stream (named ::$DATA or ::$INDEX_ALLOCATION).
  public static string[] StreamNames(string path) {
    WIN32_FIND_STREAM_DATA d;
    IntPtr h = FindFirstStreamW(path, 0, out d, 0);
    if (h == INVALID) {
      // A folder with no named streams reports end-of-enumeration on the first call: that is "no streams".
      int first = Marshal.GetLastWin32Error();
      if (first == ERROR_HANDLE_EOF) return new string[0];
      throw new Win32Exception(first, "list streams " + path);
    }
    var names = new List<string>();
    try {
      names.Add(d.cStreamName);
      while (FindNextStreamW(h, out d)) names.Add(d.cStreamName);
      int err = Marshal.GetLastWin32Error();
      if (err != ERROR_HANDLE_EOF) throw new Win32Exception(err, "next stream " + path);
    } finally { FindClose(h); }
    return names.ToArray();
  }
}
'@
}

# Absolute, fully qualified path from a caller's path. Relative paths resolve against PowerShell's location (the
# same place Test-Path and Get-Item look), not the process directory. Drive-relative ("X:foo") is refused.
function Get-SnapshotFullPath([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { throw "Path is empty." }
  if ($Path -cmatch '\A[A-Za-z]:[^\\/]') { throw "Path '$Path' is drive-relative; give an absolute path." }
  $base = (Get-Location -PSProvider FileSystem).ProviderPath
  return [IO.Path]::GetFullPath($Path, $base)
}

# The \\?\ form disables Win32's name rewriting (trailing dots and spaces, device names), so the path we open is
# the name on disk.
function Get-SnapshotExtendedPath([string]$FullPath) {
  if ($FullPath.StartsWith('\\?\', [StringComparison]::Ordinal)) { return $FullPath }
  if ($FullPath.StartsWith('\\', [StringComparison]::Ordinal)) { return '\\?\UNC\' + $FullPath.Substring(2) }
  return '\\?\' + $FullPath
}

# Refuses a path if it or any ancestor up to the drive root is a reparse point (symlink, junction, mount point).
# Used before writing or trusting a folder: a junction can point the write outside the folder we own (R3, R4).
function Assert-NoReparseChain([string]$Path) {
  $cur = Get-SnapshotFullPath $Path
  while ($cur) {
    if (Test-Path -LiteralPath $cur) {
      if ([IO.File]::GetAttributes($cur) -band [IO.FileAttributes]::ReparsePoint) {
        throw "reparse point (symlink, junction or mount point) in path: '$cur'"
      }
    }
    $parent = [IO.Path]::GetDirectoryName($cur)
    if (-not $parent -or $parent -ceq $cur) { break }
    $cur = $parent
  }
}

# Runs git with the read-only flags and returns the raw stdout bytes (no text conversion, so the blob bytes
# are exact). Replace objects are off, every GIT_* variable is removed from the environment (GIT_DIR,
# GIT_OBJECT_DIRECTORY, GIT_REPLACE_REF_BASE, GIT_CONFIG_* and the rest), and git never prompts.
function Invoke-ConfigBGit {
  param([Parameter(Mandatory)][string]$RepoDir, [Parameter(Mandatory)][string[]]$GitArgs)
  $psi = [System.Diagnostics.ProcessStartInfo]::new()
  $psi.FileName = "git"
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  foreach ($k in @($psi.Environment.Keys | Where-Object { "$_" -like 'GIT_*' })) { [void]$psi.Environment.Remove("$k") }
  $psi.Environment['GIT_TERMINAL_PROMPT'] = '0'
  $psi.Environment['GIT_CONFIG_NOSYSTEM'] = '1'
  $allArgs = @("--no-replace-objects", "--no-optional-locks", "--literal-pathspecs", "-C", $RepoDir) + $GitArgs
  foreach ($a in $allArgs) { $psi.ArgumentList.Add($a) }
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
  Assert-SnapshotNameSegments $Folder "AllowedFolder"
}

# Names Windows cannot hold as they are: a trailing dot or space (Win32 strips it), a DOS device name, or a
# character Windows does not allow. The approved tree and the snapshot must both be free of them.
function Assert-SnapshotNameSegments([string]$Rel, [string]$Where) {
  foreach ($seg in $Rel.Split('/')) {
    if ($seg -cmatch '[\x00-\x1f"*:<>?|\\]') { throw "$Where '$Rel' has a character Windows cannot hold." }
    if ($seg.EndsWith('.') -or $seg.EndsWith(' ')) { throw "$Where '$Rel' has a name ending in '.' or space (Windows would rewrite it)." }
    $base = $seg.Split('.')[0].TrimEnd(' ').ToUpperInvariant()
    if ($script:WinReservedBaseNames -contains $base) { throw "$Where '$Rel' uses the reserved device name '$base'." }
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
# plain regular file (symlink 120000, submodule 160000, other types), on an excluded name, on a name Windows
# would rewrite, and on a path that is not valid UTF-8.
function Get-ConfigBTreeManifest {
  param([Parameter(Mandatory)][string]$RepoDir, [Parameter(Mandatory)][string]$Commit, [Parameter(Mandatory)][string]$AllowedFolder)
  if ($Commit -cnotmatch '\A[0-9a-f]{40}\z') { throw "Commit must be a full 40-digit lowercase SHA, got '$Commit'." }
  Assert-SnapshotFolder $AllowedFolder
  $repo = Get-SnapshotFullPath $RepoDir
  if (-not (Test-Path -LiteralPath $repo -PathType Container)) { throw "RepoDir '$RepoDir' is not a folder." }

  # The object itself must be a commit. No ^{commit}: that would peel an annotated tag to its commit.
  $kind = Invoke-ConfigBGit $repo @("cat-file", "-t", $Commit)
  $type = ([Text.Encoding]::ASCII.GetString($kind.Bytes)).Trim()
  if ($kind.ExitCode -ne 0 -or $type -cne "commit") {
    throw "Commit $Commit is not a commit in '$repo' (object type: '$type')."
  }

  $ls = Invoke-ConfigBGit $repo @("ls-tree", "-r", "-z", "--full-tree", $Commit, "--", $AllowedFolder)
  if ($ls.ExitCode -ne 0) { throw "git ls-tree failed: $($ls.Err)" }
  $prefix = "$AllowedFolder/"
  # Strict decoding: an invalid byte sequence throws instead of becoming U+FFFD.
  $strict = [System.Text.UTF8Encoding]::new($false, $true)
  try { $text = $strict.GetString($ls.Bytes) }
  catch { throw "The approved tree has a path that is not valid UTF-8 (refused, not replaced)." }
  $records = @($text.Split([char]0) | Where-Object { $_ -ne "" })
  if ($records.Count -eq 0) { throw "AllowedFolder '$AllowedFolder' has no files in commit $Commit." }

  $entries = [System.Collections.Generic.List[object]]::new()
  foreach ($r in $records) {
    if ($r -cnotmatch '\A(\d{6}) (\w+) ([0-9a-f]{40})\t([\s\S]+)\z') { throw "Unreadable git tree record: '$r'." }
    $mode = $Matches[1]; $type = $Matches[2]; $oid = $Matches[3]; $path = $Matches[4]
    if (-not $path.StartsWith($prefix, [StringComparison]::Ordinal)) { throw "Tree path '$path' is outside AllowedFolder." }
    if ($mode -cne "100644" -and $mode -cne "100755") { throw "Tree entry '$path' has mode $mode (only regular files 100644/100755 are allowed; symlinks and submodules are refused)." }
    if ($type -cne "blob") { throw "Tree entry '$path' has type '$type' (only blobs are allowed)." }
    Assert-SnapshotNameSegments $path "Tree path"
    $excluded = Find-SnapshotExcludedName $path
    if ($excluded) { throw "Tree path '$path' contains the excluded name '$excluded'." }
    $blob = Invoke-ConfigBGit $repo @("cat-file", "blob", $oid)
    if ($blob.ExitCode -ne 0) { throw "git cat-file failed for '$path': $($blob.Err)" }
    $entries.Add([pscustomobject]@{ Rel = $path.Substring($prefix.Length); Sha256 = (Get-Sha256Hex $blob.Bytes) })
  }
  return , $entries.ToArray()
}

# The snapshot as it is on disk: every file (hidden ones included) with its raw-byte sha256, and every folder.
# Throws on a reparse point (symlink, junction), a hard link, an alternate data stream, a name Windows would
# rewrite, an excluded name, or anything that is not a file or folder.
function Get-ConfigBSnapshotManifest {
  param([Parameter(Mandatory)][string]$SnapshotDir)
  $full = Get-SnapshotFullPath $SnapshotDir
  if (-not (Test-Path -LiteralPath $full -PathType Container)) { throw "SnapshotDir '$SnapshotDir' is not a folder." }
  # Every path below is the \\?\ form: the names are read exactly as on disk (no trailing-dot or device rewriting).
  $rootExt = Get-SnapshotExtendedPath $full
  if ([IO.File]::GetAttributes($rootExt) -band [IO.FileAttributes]::ReparsePoint) { throw "SnapshotDir is a reparse point (symlink or junction)." }
  Assert-SnapshotStreams $rootExt "SnapshotDir" $true
  # The root's own trailing separator is kept for a drive root ("X:\"), so the relative names are cut correctly.
  $prefix = if ($rootExt.EndsWith('\')) { $rootExt } else { $rootExt + '\' }

  $files = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  $dirs = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  # Walk folder by folder. A reparse point is refused before anything inside it is read, so a junction is never followed.
  $pending = [System.Collections.Generic.Stack[string]]::new()
  $pending.Push($rootExt)
  while ($pending.Count -gt 0) {
    $dirExt = $pending.Pop()
    foreach ($childExt in [System.IO.Directory]::EnumerateFileSystemEntries($dirExt)) {
      $rel = $childExt.Substring($prefix.Length).Replace('\', '/')
      $attr = [System.IO.File]::GetAttributes($childExt)
      if ($attr -band [IO.FileAttributes]::ReparsePoint) { throw "Snapshot entry '$rel' is a reparse point (symlink or junction)." }
      Assert-SnapshotNameSegments $rel "Snapshot path"
      $excluded = Find-SnapshotExcludedName $rel
      if ($excluded) { throw "Snapshot path '$rel' contains the excluded name '$excluded'." }
      if ($attr -band [IO.FileAttributes]::Directory) {
        Assert-SnapshotStreams $childExt $rel $true
        [void]$dirs.Add($rel)
        $pending.Push($childExt)
        continue
      }
      Assert-SnapshotStreams $childExt $rel $false
      $links = [CfgBSnapWin32]::LinkCount($childExt)
      if ($links -ne 1) { throw "Snapshot file '$rel' has $links hard links (exactly 1 is allowed)." }
      $files[$rel] = Get-Sha256Hex ([System.IO.File]::ReadAllBytes($childExt))
    }
  }
  return [pscustomobject]@{ Files = $files; Dirs = $dirs }
}

# Refuses any stream other than the default one (a file's ::$DATA, a folder's ::$INDEX_ALLOCATION).
function Assert-SnapshotStreams([string]$FullPath, [string]$Rel, [bool]$IsFolder) {
  $allowed = if ($IsFolder) { '::$INDEX_ALLOCATION' } else { '::$DATA' }
  $names = [CfgBSnapWin32]::StreamNames((Get-SnapshotExtendedPath $FullPath))
  foreach ($n in $names) {
    if ($n -cne $allowed) { throw "Snapshot entry '$Rel' has an alternate data stream '$n' (only the default stream is allowed)." }
  }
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
