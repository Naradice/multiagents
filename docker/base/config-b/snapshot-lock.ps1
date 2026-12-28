# Config B: keeps the snapshot unchanged on the host while a run uses it (T-120 item 5).
# Dot-source after snapshot.ps1. Two controls together:
#   1. a deny entry for Everyone on the snapshot folder, inherited: no file or folder can be added, no file opened for writing;
#   2. every file held open for reading, sharing reads only: no write, delete or rename while the handle lives. A folder that
#      holds an open file cannot be renamed or deleted either (git has no empty folders, so that is every folder).
# Limit: the same Windows account can remove the entry, or end the launcher. Then the run does not end as "ok", or the check
# after the run finds the change; a change that is undone before that check is not seen.

$script:SnapshotDenyRights = [System.Security.AccessControl.FileSystemRights]'CreateFiles, CreateDirectories'

function New-SnapshotDenyRule {
  return [System.Security.AccessControl.FileSystemAccessRule]::new([System.Security.Principal.SecurityIdentifier]::new('S-1-1-0'),
    $script:SnapshotDenyRights, [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit',
    [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Deny)
}

function Set-SnapshotDeny([string]$FullPath, [bool]$On) {
  $dir = [System.IO.DirectoryInfo]::new($FullPath)
  $sec = [System.IO.FileSystemAclExtensions]::GetAccessControl($dir, [System.Security.AccessControl.AccessControlSections]::Access)
  if ($On) { $sec.AddAccessRule((New-SnapshotDenyRule)) } else { $sec.RemoveAccessRuleSpecific((New-SnapshotDenyRule)) }
  [System.IO.FileSystemAclExtensions]::SetAccessControl($dir, $sec)
}

# Locks the folder and returns the lock, or throws with nothing held. The caller must check the content AFTER this
# (self-check 4b): what was changed before the lock is found there, and nothing can change after it.
function Lock-ConfigBSnapshot([string]$SnapshotDir) {
  $full = Get-SnapshotFullPath $SnapshotDir
  $lock = [pscustomobject]@{ Root = $full; Handles = [System.Collections.Generic.List[System.IO.FileStream]]::new() }
  try {
    # The deny entry first: then no file can appear between listing the files and opening them.
    Set-SnapshotDeny $full $true
    $opt = [System.IO.EnumerationOptions]::new()
    $opt.RecurseSubdirectories = $true; $opt.IgnoreInaccessible = $false
    $opt.AttributesToSkip = [System.IO.FileAttributes]::ReparsePoint   # never followed; 4b refuses them
    foreach ($f in [System.IO.Directory]::EnumerateFiles((Get-SnapshotExtendedPath $full), '*', $opt)) {
      # A scanner may hold a new file for a moment; anything longer is a failure.
      for ($i = 1; ; $i++) {
        try { $lock.Handles.Add([System.IO.File]::Open($f, 'Open', 'Read', 'Read')); break }
        catch { if ($i -ge 10) { throw }; Start-Sleep -Milliseconds 200 }
      }
    }
    if ($lock.Handles.Count -eq 0) { throw "no files to hold" }
    return $lock
  } catch {
    $why = $_.Exception.Message
    try { Unlock-ConfigBSnapshot $lock } catch { $why += "; unlock: $($_.Exception.Message)" }
    throw "snapshot lock failed: $why"
  }
}

# -KeepDeny leaves the deny entry in place (used when the container may still be running).
function Unlock-ConfigBSnapshot($Lock, [switch]$KeepDeny) {
  foreach ($h in $Lock.Handles) { $h.Dispose() }
  if (-not $KeepDeny) { Set-SnapshotDeny $Lock.Root $false }
}
