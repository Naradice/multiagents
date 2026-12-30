# Shared helpers for the sandbox launchers (base layer). Dot-source this file:
#   . (Join-Path $PSScriptRoot "sandbox-lib.ps1")
# Used by docker/base/run.ps1 (profile 1) and docker/sandbox.ps1 (profile 2, multiagents).
# Nothing here knows about multiagents.

Set-StrictMode -Version 3

$script:SandboxBaseDir = $PSScriptRoot
$script:SandboxBaseCompose = Join-Path $PSScriptRoot "docker-compose.yml"
$script:SandboxBaseImage = "sandbox-base:local"

function Assert-DockerRunning {
  $null = docker info --format '{{.ServerVersion}}' 2>$null
  if ($LASTEXITCODE -ne 0) {
    throw "Docker daemon is not running. Start Docker Desktop first, then re-run this script."
  }
}

# Relative paths are taken from PowerShell's current location ($PWD), not the .NET process
# directory, which Set-Location does not change.
function Get-NormalizedPath([string]$Path) {
  if (-not [System.IO.Path]::IsPathRooted($Path)) {
    $Path = Join-Path (Get-Location -PSProvider FileSystem).ProviderPath $Path
  }
  return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

# Folders that must never be mounted whole (execution rules §8). Drive roots are always refused.
function Get-BroadRoots {
  $roots = @("C:\Users", "C:\AIWS", "C:\AIWS\tools", "C:\AIWS\research", "D:\Data")
  if ($env:USERPROFILE) { $roots += $env:USERPROFILE }
  if ($env:SANDBOX_DATA_ROOT) { $roots += $env:SANDBOX_DATA_ROOT }
  return $roots | ForEach-Object { Get-NormalizedPath $_ }
}

function Test-BroadPath([string]$FullPath) {
  if ($FullPath -match '^[A-Za-z]:$') { return $true }
  return (Get-BroadRoots) -contains $FullPath
}

function Test-PathInside([string]$Child, [string]$Parent) {
  $c = (Get-NormalizedPath $Child) + '\'
  $p = (Get-NormalizedPath $Parent) + '\'
  return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

# Resolves an existing directory and refuses broad folders unless explicitly allowed.
function Resolve-MountDir([string]$Path, [string]$What, [switch]$AllowBroad) {
  if (-not $Path) { throw "$What is required." }
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "$What '$Path' is not an existing directory." }
  $full = Get-NormalizedPath (Resolve-Path -LiteralPath $Path).Path
  if (-not $AllowBroad -and (Test-BroadPath $full)) {
    throw "Refusing to mount broad directory '$full' as $What. Pass a specific subfolder."
  }
  return $full
}

# Parses -Data entries "name=path[@<manifest sha256>]" into ordered
# [pscustomobject]@{Name; Path; ExpectedSha256}. Only declared datasets are mounted, each
# read-only at /data/<name>. The @<64 hex> suffix is the declared hash of the version's
# MANIFEST.sha256 (executor.data[].manifest_sha256); Assert-DataInputs checks it before mounting.
function ConvertTo-DataMounts([string[]]$Data) {
  $mounts = @()
  $seen = @{}
  foreach ($entry in @($Data | Where-Object { $_ })) {
    $parts = $entry -split '=', 2
    if ($parts.Count -ne 2 -or -not $parts[0] -or -not $parts[1]) {
      throw "Invalid -Data entry '$entry'. Use name=path[@sha256] (e.g. mnist=D:\Data\ds\datasets\mnist\v1@<64 hex>)."
    }
    $name = $parts[0].Trim()
    if ($name -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
      throw "Invalid dataset name '$name'. Use lowercase letters, digits, '-' and '_'."
    }
    if ($seen.ContainsKey($name)) { throw "Dataset name '$name' is declared twice." }
    $seen[$name] = $true
    $rawPath = $parts[1].Trim()
    $expected = $null
    if ($rawPath -match '^(.*)@([0-9A-Fa-f]{64})$') {
      $rawPath = $Matches[1].Trim()
      $expected = $Matches[2].ToLowerInvariant()
    } elseif ($rawPath -match '@[0-9A-Fa-f]*$' -and -not (Test-Path -LiteralPath $rawPath)) {
      throw "Invalid hash in -Data entry '$entry'. The manifest hash is 64 hex digits after '@'."
    }
    $path = Resolve-MountDir $rawPath "dataset '$name'"
    $mounts += [pscustomobject]@{ Name = $name; Path = $path; ExpectedSha256 = $expected }
  }
  return , $mounts
}

# ── Declared inputs: policy and manifest checks before mounting (data rules S7 §4.1) ──
# Every declared version is checked on every run, whatever its size (human decision 2026-12-06:
# "every file, every run, for now"). The check mode is a parameter so a size threshold with a lighter check can
# be added later; today only "full" exists.
$script:ManifestName = "MANIFEST.sha256"
$script:ManifestOwnFiles = @("MANIFEST.sha256", "MANIFEST.tsv")   # never listed in the manifest
$script:DataCheckModes = @("full")

# Version folder <...>\<dataset>\<version>. Work in progress lives in <dataset>\_staging\<version>
# and is never mountable, whatever the policy says.
function Get-DatasetIdentity([string]$Path) {
  $full = Get-NormalizedPath $Path
  $parts = @($full -split '[\\/]' | Where-Object { $_ })
  if (@($parts | Where-Object { $_ -ieq "_staging" }).Count -gt 0) {
    throw "Refusing '$full': it is under _staging (work in progress). Publish the version first, then declare it."
  }
  $version = $parts[-1]
  if ($version -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
    throw "Refusing '$full': '$version' is not a version folder name (lowercase letters, digits, '-', '_')."
  }
  $dataset = if ($parts.Count -ge 2) { $parts[-2] } else { "" }
  return [pscustomobject]@{ Dataset = $dataset; Version = $version }
}

# Is this folder the place where a whole volume is mounted (as D:\Data can be)? Windows itself is asked: the
# call answers with the volume's name only for a volume mount point, and fails for a plain folder and for a
# junction to a folder, to another mount point or to a drive root. A junction and a mount point have the same
# reparse tag, so the tag cannot tell them apart. Any failure = no.
function Test-VolumeMountPoint([string]$Folder) {
  if ($Folder -notmatch '\A[A-Za-z]:\\[^\\]') { return $false }   # a full path below a drive root only
  try {
    if (-not ('SandboxBase.VolumeMount' -as [type])) {
      Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
using System.Text;
namespace SandboxBase {
  public static class VolumeMount {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool GetVolumeNameForVolumeMountPointW(string mountPoint, StringBuilder volumeName, uint length);
    public static string Get(string folder) {
      var b = new StringBuilder(64);
      return GetVolumeNameForVolumeMountPointW(folder.TrimEnd('\\') + "\\", b, 64) ? b.ToString() : null;
    }
  }
}
'@
    }
    return [SandboxBase.VolumeMount]::Get($Folder) -cmatch '\A\\\\\?\\Volume\{[0-9A-Fa-f-]{36}\}\\\z'
  } catch { return $false }
}

# A junction or symlink could point the mount (or a file in it) somewhere the checks never read.
# -MountsAbove <root> (only -PrevRun, with the launcher's -OutRoot): when $Dir is under <root>, a folder
# strictly above <root> may be a volume mount point. <root> is what the caller of the launcher chose; a
# container writes only into a run folder below it, so it cannot make or change what is above. <root> itself,
# everything below it, and every other link above it are refused as before; so is everything when $Dir is not
# under <root>.
function Assert-NoReparsePoint([string]$Dir, [string]$MountsAbove) {
  $p = Get-NormalizedPath $Dir
  $top = if ($MountsAbove) { Get-NormalizedPath $MountsAbove } else { "" }
  if ($top -and ($p -ieq $top -or -not (Test-PathInside $p $top))) { $top = "" }
  while ($p -and $p -notmatch '^[A-Za-z]:$') {
    $item = Get-Item -LiteralPath $p -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and
        -not ($top -and $p -ine $top -and (Test-PathInside $top $p) -and (Test-VolumeMountPoint $p))) {
      throw "Refusing '$Dir': '$p' is a junction or symbolic link. Declare the real folder."
    }
    $p = Split-Path -Parent $p
  }
  $links = @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -Attributes ReparsePoint -ErrorAction Stop)
  if ($links.Count -gt 0) {
    throw "Refusing '$Dir': it contains a junction or symbolic link ('$($links[0].FullName)')."
  }
}

function Get-RelativePosixPath([string]$Root, [string]$Full) {
  return [System.IO.Path]::GetRelativePath($Root, $Full).Replace('\', '/')
}

# Same text as ops/preservation/preserve.py writes: "<sha256>  <relative posix path>\n" per file.
function ConvertFrom-ManifestText([string]$Text, [string]$Where) {
  $entries = [ordered]@{}
  foreach ($line in ($Text -split "`n")) {
    $l = $line.TrimEnd("`r")
    if (-not $l.Trim()) { continue }
    if ($l -notmatch '^([0-9a-f]{64})  (.+)$') { throw "$Where is not a manifest line: '$l'." }
    $rel = $Matches[2]
    if ($rel -match '(^|/)\.\.(/|$)' -or $rel.StartsWith('/') -or $rel -match '\\|^[A-Za-z]:') {
      throw "$Where lists an unsafe path '$rel'."
    }
    if ($entries.Contains($rel)) { throw "$Where lists '$rel' twice." }
    $entries[$rel] = $Matches[1]
  }
  return $entries
}

# Checks one version folder against its MANIFEST.sha256: the manifest file's own sha256 must be
# the declared one, and (mode full) every file must be listed with the right sha256 and no file
# may be missing or extra. Throws on the first difference; returns what was checked.
function Test-DatasetManifest([string]$Dir, [string]$ExpectedSha256, [string]$Mode = "full") {
  if ($script:DataCheckModes -notcontains $Mode) { throw "Unknown data check mode '$Mode'." }
  $manifestPath = Join-Path $Dir $script:ManifestName
  if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "'$Dir' has no $($script:ManifestName): the version is not closed. Close it before declaring it."
  }
  $actual = Get-FileSha256 $manifestPath
  if ($actual -ne $ExpectedSha256) {
    throw "Manifest hash differs for '$Dir': declared $ExpectedSha256, found $actual. Nothing was mounted."
  }
  $text = [System.IO.File]::ReadAllText($manifestPath, [System.Text.UTF8Encoding]::new($false))
  $entries = ConvertFrom-ManifestText $text "$manifestPath"

  $watch = [System.Diagnostics.Stopwatch]::StartNew()
  $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction Stop)
  $onDisk = @{}
  foreach ($f in $files) {
    $rel = Get-RelativePosixPath $Dir $f.FullName
    if ($script:ManifestOwnFiles -contains $rel) { continue }
    $onDisk[$rel] = $f
  }
  $extra = @($onDisk.Keys | Where-Object { -not $entries.Contains($_) } | Sort-Object)
  if ($extra.Count -gt 0) { throw "'$Dir' has files not in its manifest: $($extra[0..([Math]::Min(4, $extra.Count - 1))] -join ', ')." }
  $bytes = [int64]0
  foreach ($rel in $entries.Keys) {
    if (-not $onDisk.ContainsKey($rel)) { throw "'$Dir' is missing '$rel' listed in its manifest." }
    $sha = (Get-FileHash -LiteralPath $onDisk[$rel].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne $entries[$rel]) {
      throw "'$Dir': '$rel' differs from its manifest (expected $($entries[$rel]), found $sha). Nothing was mounted."
    }
    $bytes += $onDisk[$rel].Length
  }
  $watch.Stop()
  return [pscustomobject]@{ Mode = $Mode; Files = $entries.Count; Bytes = $bytes; Seconds = $watch.Elapsed.TotalSeconds }
}

# Strict reader for one top-level list of policy/data.yaml (block list of `key: scalar` maps):
# `datasets:` (what the launchers may mount) or `sources:` (what the collection container may fetch).
# Anything else inside that list stops the run rather than being guessed at; other top-level keys
# are skipped. -Optional returns an empty list when the key is absent.
function ConvertFrom-PolicyList([string]$Text, [string]$Key, [switch]$Optional) {
  $lines = @($Text -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
  $start = -1
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match ('^' + [regex]::Escape($Key) + ':\s*(\[\s*\])?\s*(#.*)?$')) {
      if ($start -ge 0) { throw "Policy: '${Key}:' appears twice." }
      $start = $i
      if ($Matches[1]) { return , @() }
    }
  }
  if ($start -lt 0) {
    if ($Optional) { return , @() }
    throw "Policy has no '${Key}:' list."
  }

  $items = @(); $cur = $null; $dashIndent = -1
  for ($i = $start + 1; $i -lt $lines.Count; $i++) {
    $l = $lines[$i]
    if ($l -match '^\s*(#.*)?$') { continue }
    if ($l -match '^\S') { break }   # next top-level key
    if ($l -match '^(\s*)-\s+([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$') {
      if ($dashIndent -ge 0 -and $Matches[1].Length -ne $dashIndent) { throw "Policy line $($i + 1): unexpected indentation." }
      $dashIndent = $Matches[1].Length
      if ($cur) { $items += [pscustomobject]$cur }
      $cur = [ordered]@{}
      $k = $Matches[2]; $raw = $Matches[3]
    } elseif ($cur -and $l -match '^(\s+)([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$' -and $Matches[1].Length -gt $dashIndent) {
      $k = $Matches[2]; $raw = $Matches[3]
    } else {
      throw "Policy line $($i + 1) is not supported in '${Key}:': '$l'."
    }
    if ($cur.Contains($k)) { throw "Policy line $($i + 1): '$k' given twice in one entry." }
    $cur[$k] = ConvertFrom-PolicyScalar $raw ($i + 1) $Key
  }
  if ($cur) { $items += [pscustomobject]$cur }
  return , $items
}

function ConvertFrom-PolicyDatasets([string]$Text) { return , (ConvertFrom-PolicyList $Text "datasets") }

function ConvertFrom-PolicyScalar([string]$Raw, [int]$LineNo, [string]$Key = "datasets") {
  $r = $Raw.Trim()
  if ($r -match "^'((?:[^']|'')*)'\s*(#.*)?$") { return $Matches[1] -replace "''", "'" }
  if ($r -match '^"([^"\\]*)"\s*(#.*)?$') { return $Matches[1] }
  if ($r.StartsWith('"')) { throw "Policy line ${LineNo}: use single quotes or no quotes for values with backslashes." }
  if ($r -match '^[\[\{|>&*!]') { throw "Policy line ${LineNo}: only plain or quoted scalars are supported in '${Key}:'." }
  return ($r -replace '\s+#.*$', '').Trim()
}

# Drops user:password@ from a URL before it is written anywhere.
function Hide-UrlCredential([string]$Url) { return ($Url -replace '^([a-z][a-z0-9+.-]*://)[^/@]+@', '$1') }

# Reads the data policy as signed on the research repo's branch (default main): a throwaway bare
# clone on the host, never the workspace clone, whose origin/main and .git/config the container
# can rewrite. $Repo is the repo's URL (or a host-only path) from the launcher's arguments.
function Get-DataPolicy {
  param(
    [string]$Repo,
    [string]$Branch = "main",
    [string]$File = "policy/data.yaml",
    [string[]]$ForbiddenRoots = @(),
    # Files to copy out of the same signed commit (e.g. a collection script), into -ExportDir.
    [string[]]$ExportFiles = @(),
    [string]$ExportDir
  )
  if (-not $Repo) { throw "-PolicyRepo is required when data is declared (the research repo whose $Branch holds $File)." }
  $isUrl = $Repo -match '^[a-z][a-z0-9+.-]*://' -or $Repo -match '^[^\\/:]+@[^:]+:'
  if (-not $isUrl) {
    $local = Get-NormalizedPath $Repo
    foreach ($root in @($ForbiddenRoots | Where-Object { $_ })) {
      if ((Test-PathInside $local $root) -or (Test-PathInside $root $local)) {
        throw "Refusing -PolicyRepo '$local': it overlaps '$root', which the container can write or see. Use the repo's URL or a host-only clone."
      }
    }
  }
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("sandbox-policy-" + [guid]::NewGuid().ToString("N"))
  $oldEnc = [Console]::OutputEncoding
  $oldPrompt = $env:GIT_TERMINAL_PROMPT
  $env:GIT_TERMINAL_PROMPT = "0"   # a missing credential fails instead of waiting for input
  try {
    $out = & git clone --quiet --bare --no-local --depth 1 --single-branch --branch $Branch -- $Repo $tmp 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Could not read branch '$Branch' of the policy repo '$(Hide-UrlCredential $Repo)': $($out -join ' ')" }
    $commit = (& git --git-dir $tmp rev-parse HEAD 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $commit) { throw "Policy repo '$(Hide-UrlCredential $Repo)': no commit on '$Branch'." }
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $text = (& git --git-dir $tmp show "HEAD:$File" 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "Policy repo '$(Hide-UrlCredential $Repo)' has no '$File' on '$Branch' ($commit). Nothing is declarable until it is merged." }
    foreach ($rel in @($ExportFiles | Where-Object { $_ })) {
      if ($rel -match '(^|/)\.\.(/|$)' -or $rel.StartsWith('/') -or $rel -match '\\|^[A-Za-z]:') {
        throw "Policy repo: unsafe path '$rel'."
      }
      if (-not $ExportDir) { throw "-ExportDir is required with -ExportFiles." }
      $null = & git --git-dir $tmp cat-file -e "HEAD:$rel" 2>$null
      if ($LASTEXITCODE -ne 0) { throw "Policy repo '$(Hide-UrlCredential $Repo)' has no '$rel' on '$Branch' ($commit). It counts once merged." }
      # The bytes as committed: checkout into the export folder, no line-ending conversion.
      $out = & git -c core.autocrlf=false -c core.eol=lf --git-dir $tmp --work-tree $ExportDir checkout HEAD -- $rel 2>&1
      if ($LASTEXITCODE -ne 0) { throw "Could not export '$rel' from the policy repo: $($out -join ' ')" }
    }
  } finally {
    [Console]::OutputEncoding = $oldEnc
    $env:GIT_TERMINAL_PROMPT = $oldPrompt
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
  return [pscustomobject]@{
    Repo = Hide-UrlCredential $Repo; Branch = $Branch; File = $File; Commit = "$commit".Trim()
    Datasets = ConvertFrom-PolicyDatasets $text
    Sources = ConvertFrom-PolicyList $text "sources" -Optional
  }
}

# The policy must list this exact version folder, with the same manifest hash, and not restricted.
function Find-PolicyEntry([pscustomobject]$Policy, [pscustomobject]$Mount, [pscustomobject]$Identity) {
  $where = "the policy ($($Policy.File) at $($Policy.Branch) $($Policy.Commit))"
  $hits = @($Policy.Datasets | Where-Object {
    $_.PSObject.Properties['path'] -and $_.path -and (Get-NormalizedPath $_.path) -ieq $Mount.Path })
  if ($hits.Count -eq 0) {
    throw "Refusing dataset '$($Mount.Name)': version '$($Mount.Path)' is not in $where. Propose it in the policy; it counts once merged."
  }
  if ($hits.Count -gt 1) { throw "Refusing dataset '$($Mount.Name)': '$($Mount.Path)' is listed twice in $where." }
  $e = $hits[0]
  $sha = if ($e.PSObject.Properties['manifest_sha256']) { "$($e.manifest_sha256)".ToLowerInvariant() } else { "" }
  if ($sha -notmatch '^[0-9a-f]{64}$') {
    throw "Refusing dataset '$($Mount.Name)': the entry for '$($Mount.Path)' in $where has no manifest_sha256."
  }
  if ($sha -ne $Mount.ExpectedSha256) {
    throw "Refusing dataset '$($Mount.Name)': declared manifest hash $($Mount.ExpectedSha256) is not the one in $where ($sha)."
  }
  if ($e.PSObject.Properties['version'] -and $e.version -and $e.version -cne $Identity.Version) {
    throw "Refusing dataset '$($Mount.Name)': $where says version '$($e.version)' for '$($Mount.Path)'."
  }
  if ($e.PSObject.Properties['restricted'] -and "$($e.restricted)" -match '^(?i:true|yes)$') {
    throw "Refusing dataset '$($Mount.Name)': the version is restricted (holdout). Mounting it needs the holdout approval check, which this launcher does not have yet."
  }
  return $e
}

# Every check, in order, before anything is mounted. Returns one record per input (RUN.md and the
# preservation ledger's `inputs`). Throws on the first refusal; nothing has been created by then.
function Assert-DataInputs {
  param(
    [object[]]$DataMounts = @(),
    [pscustomobject]$Policy,
    [string]$Mode = "full"
  )
  $records = @()
  foreach ($m in @($DataMounts)) {
    if (-not $m.ExpectedSha256) {
      throw "Dataset '$($m.Name)' has no declared manifest hash. Use -Data $($m.Name)=<path>@<sha256 of its MANIFEST.sha256>."
    }
    $id = Get-DatasetIdentity $m.Path
    Assert-NoReparsePoint $m.Path
    $entry = Find-PolicyEntry $Policy $m $id
    Write-Host "Checking /data/$($m.Name) ($Mode sha256) ..." -ForegroundColor Cyan
    $check = Test-DatasetManifest -Dir $m.Path -ExpectedSha256 $m.ExpectedSha256 -Mode $Mode
    $records += [pscustomobject][ordered]@{
      name            = $m.Name
      dataset         = if ($entry.PSObject.Properties['name'] -and $entry.name) { "$($entry.name)" } else { $id.Dataset }
      version         = $id.Version
      path            = $m.Path
      manifest_sha256 = $m.ExpectedSha256
      check           = "$($check.Mode) sha256: $($check.Files) files, $($check.Bytes) bytes, $([Math]::Round($check.Seconds, 2)) s"
      result          = "ok"
      checked_at      = (Get-Date).ToString("yyyy-MM-ddTHH:mm:sszzz")
      splits          = "all (folder)"
      policy_commit   = $Policy.Commit
    }
  }
  return , $records
}

# Run ID: <YYYYMMDD-HHMM>_<short-name>[_sm<id>] (execution rules §3), host local time.
function New-RunId([string]$RunName) {
  if (-not $RunName) { throw "-RunName is required when -RunId is auto (e.g. -RunName ds-e0)." }
  if ($RunName -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
    throw "Invalid -RunName '$RunName'. Use lowercase letters, digits, '-' and '_'."
  }
  return "{0}_{1}" -f (Get-Date -Format "yyyyMMdd-HHmm"), $RunName
}

function Assert-RunId([string]$RunId) {
  if ($RunId -cnotmatch '^\d{8}-\d{4}_[a-z0-9][a-z0-9_-]*$') {
    throw "Invalid run ID '$RunId'. Expected <YYYYMMDD-HHMM>_<short-name>[_sm<id>] (lowercase, digits, '-', '_')."
  }
}

# Creates <OutRoot>\<RunId> as a NEW folder. Stops before anything starts if it already exists,
# so a previous run's output is never overwritten.
function New-RunOutDir([string]$OutRoot, [string]$RunId, [string]$Workspace, [object[]]$DataMounts) {
  if (-not $OutRoot) { throw "-OutRoot is required (e.g. D:\Data\<study>\runs)." }
  Assert-RunId $RunId
  $rootFull = Get-NormalizedPath $OutRoot
  if (Test-BroadPath $rootFull) { throw "Refusing broad -OutRoot '$rootFull'. Use e.g. D:\Data\<study>\runs." }
  $outDir = Join-Path $rootFull $RunId
  if (Test-Path -LiteralPath $outDir) {
    throw "Output folder '$outDir' already exists. Each run needs a new run ID; nothing was started."
  }
  if ($Workspace -and (Test-PathInside $outDir $Workspace)) {
    throw "Output folder '$outDir' is inside the workspace '$Workspace'. Put runs outside the code."
  }
  foreach ($m in @($DataMounts)) {
    if ((Test-PathInside $outDir $m.Path) -or (Test-PathInside $m.Path $outDir)) {
      throw "Output folder '$outDir' overlaps dataset '$($m.Name)' ($($m.Path))."
    }
  }
  if (-not (Test-Path -LiteralPath $rootFull)) { New-Item -ItemType Directory -Path $rootFull | Out-Null }
  New-Item -ItemType Directory -Path $outDir | Out-Null
  return $outDir
}

# Parses -PrevRun entries "name=<run folder>" into [pscustomobject]@{Name; Path}. Each earlier run's
# output folder is mounted read-only at /in/<name>, so a later step (e.g. a review team after an
# LLM-free compute run) reads what the earlier one wrote but can never change it. Only a finished
# run folder (it has RUN.md) without junctions or symbolic links is accepted. $OutRoot is the launcher's
# -OutRoot: for a run folder under it, a volume mount point above it is not a link (Assert-NoReparsePoint).
function ConvertTo-PrevRunMounts([string[]]$PrevRun, [string]$OutRoot) {
  $mounts = @()
  $seen = @{}
  foreach ($entry in @($PrevRun | Where-Object { $_ })) {
    $parts = $entry -split '=', 2
    if ($parts.Count -ne 2 -or -not $parts[0] -or -not $parts[1]) {
      throw "Invalid -PrevRun entry '$entry'. Use name=<run folder> (e.g. compute=D:\Data\ds\runs\20261207-1000_ds-compute)."
    }
    $name = $parts[0].Trim()
    if ($name -cnotmatch '^[a-z0-9][a-z0-9_-]*$') {
      throw "Invalid -PrevRun name '$name'. Use lowercase letters, digits, '-' and '_'."
    }
    if ($seen.ContainsKey($name)) { throw "-PrevRun name '$name' is given twice." }
    $seen[$name] = $true
    $path = Resolve-MountDir $parts[1].Trim() "-PrevRun '$name'"
    if (-not (Test-Path -LiteralPath (Join-Path $path "RUN.md") -PathType Leaf)) {
      throw "Refusing -PrevRun '$name': '$path' has no RUN.md (not a finished run folder)."
    }
    Assert-NoReparsePoint $path -MountsAbove $OutRoot
    $mounts += [pscustomobject]@{ Name = $name; Path = $path }
  }
  return , $mounts
}

# A previous run must not overlap the workspace, a dataset or the new output folder.
function Assert-PrevRunPlacement([object[]]$PrevRuns = @(), [string]$Workspace, [object[]]$DataMounts = @(), [string]$OutDir) {
  foreach ($p in @($PrevRuns)) {
    $others = @()
    if ($Workspace) { $others += [pscustomobject]@{ What = "the workspace"; Path = $Workspace } }
    foreach ($m in @($DataMounts)) { $others += [pscustomobject]@{ What = "dataset '$($m.Name)'"; Path = $m.Path } }
    if ($OutDir) { $others += [pscustomobject]@{ What = "the new output folder"; Path = $OutDir } }
    foreach ($o in $others) {
      if ((Test-PathInside $p.Path $o.Path) -or (Test-PathInside $o.Path $p.Path)) {
        throw "Refusing -PrevRun '$($p.Name)' ($($p.Path)): it overlaps $($o.What) ($($o.Path))."
      }
    }
  }
}

function ConvertTo-YamlString([string]$s) { return "'" + ($s -replace "'", "''") + "'" }

# Writes a compose override that adds /data/<name> (read-only) and /out to the given service,
# plus optional GPU passthrough. Returns the file path, or $null when nothing is needed.
function New-MountOverride {
  param(
    [string]$Service,
    [string]$Path,
    [object[]]$DataMounts = @(),
    [string]$OutDir,
    [string]$Gpu = "none",
    [object[]]$PrevRuns = @()
  )
  $lines = @("services:", "  ${Service}:")
  $vol = @()
  foreach ($m in @($DataMounts)) {
    $vol += "      - type: bind"
    $vol += "        source: $(ConvertTo-YamlString $m.Path)"
    $vol += "        target: /data/$($m.Name)"
    $vol += "        read_only: true"
  }
  foreach ($p in @($PrevRuns)) {
    $vol += "      - type: bind"
    $vol += "        source: $(ConvertTo-YamlString $p.Path)"
    $vol += "        target: /in/$($p.Name)"
    $vol += "        read_only: true"
  }
  if ($OutDir) {
    $vol += "      - type: bind"
    $vol += "        source: $(ConvertTo-YamlString $OutDir)"
    $vol += "        target: /out"
  }
  if ($vol.Count -gt 0) { $lines += "    volumes:"; $lines += $vol }

  $gpuSpec = if ($Gpu) { $Gpu.Trim() } else { "none" }
  if ($gpuSpec -and $gpuSpec.ToLower() -ne "none") {
    $env = @('      CUDA_DEVICE_ORDER: "PCI_BUS_ID"')
    if ($gpuSpec.ToLower() -eq "all") {
      $deviceLine = "              count: all"
    } else {
      $ids = @($gpuSpec.Split(",") | ForEach-Object { $_.Trim() } | Where-Object { $_ })
      if ($ids.Count -eq 0) { throw "Invalid -Gpu value '$Gpu'. Use 'none', 'all', or a list such as '0', '1', '0,1'." }
      $deviceLine = "              device_ids: [" + (($ids | ForEach-Object { "'$_'" }) -join ", ") + "]"
      # On Windows Docker Desktop (WSL2 /dev/dxg), nvidia-smi lists all host GPUs;
      # CUDA_VISIBLE_DEVICES ensures CUDA/PyTorch workloads only see the chosen GPU(s).
      $env += "      CUDA_VISIBLE_DEVICES: `"$($ids -join ',')`""
    }
    $lines += "    environment:"
    $lines += $env
    $lines += @(
      "    deploy:",
      "      resources:",
      "        reservations:",
      "          devices:",
      "            - driver: nvidia",
      $deviceLine,
      "              capabilities: [gpu]"
    )
  }

  if ($lines.Count -eq 2) {
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return $null
  }
  Set-Content -LiteralPath $Path -Value (($lines -join "`n") + "`n") -Encoding UTF8
  return $Path
}

# Only one sandbox container at a time while host memory is tight (execution rules §6).
function Assert-NoOtherSandbox([string]$Self, [string[]]$Others, [switch]$AllowConcurrent) {
  if ($AllowConcurrent) { return }
  foreach ($name in $Others) {
    if ($name -eq $Self) { continue }
    $state = docker inspect -f '{{.State.Running}}' $name 2>$null
    if ($LASTEXITCODE -eq 0 -and $state -eq "true") {
      throw "Sandbox container '$name' is running. Stop it first (one sandbox at a time), or pass -AllowConcurrent."
    }
  }
}

function Get-FileSha256([string]$Path) {
  if (-not (Test-Path -LiteralPath $Path)) { return "(missing)" }
  return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Host-side snapshot of the workspace repo (no git inside the container is needed for this).
function Get-GitSnapshot([string]$Workspace) {
  $gitDir = Join-Path $Workspace ".git"
  $isRepo = Test-Path -LiteralPath $gitDir
  $head = $null; $branch = $null
  if ($isRepo) {
    $head = (git -C $Workspace rev-parse HEAD 2>$null)
    $branch = (git -C $Workspace branch --show-current 2>$null)
  }
  $configPath = Join-Path $gitDir "config"
  return [pscustomobject]@{
    IsRepo     = $isRepo
    Head       = $head
    Branch     = $branch
    ConfigHash = if ($isRepo) { Get-FileSha256 $configPath } else { "(no .git)" }
  }
}

function Get-ContainerMemoryPeak([string]$Container) {
  $raw = docker exec $Container sh -c 'cat /sys/fs/cgroup/memory.peak 2>/dev/null || cat /sys/fs/cgroup/memory/memory.max_usage_in_bytes 2>/dev/null' 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
  return [int64]($raw | Select-Object -First 1)
}

function Format-Bytes([Nullable[int64]]$Bytes) {
  if ($null -eq $Bytes) { return "(unknown)" }
  if ($Bytes -ge 1GB) { return "{0:N2} GB ({1} bytes)" -f ($Bytes / 1GB), $Bytes }
  return "{0:N1} MB ({1} bytes)" -f ($Bytes / 1MB), $Bytes
}

function Get-DirSize([string]$Dir) {
  $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -Force -ErrorAction SilentlyContinue)
  # An empty folder (e.g. a run aborted before the CLI started) gives no Sum property under StrictMode.
  $bytes = [int64]0
  foreach ($f in $files) { $bytes += $f.Length }
  return [pscustomobject]@{ Files = $files.Count; Bytes = $bytes }
}

# Writes <OutDir>\RUN.md with the items of execution rules §9 (common across profiles).
function Write-RunRecord {
  param(
    [string]$OutDir,
    [string]$RunId,
    [string]$Profile,
    [string]$Cli,
    [string]$Workspace,
    [object[]]$DataMounts = @(),
    [pscustomobject]$Before,
    [pscustomobject]$After,
    [datetime]$Start,
    [datetime]$End,
    [Nullable[int64]]$MemPeak,
    [string]$MemLimit,
    [int]$ExitCode,
    [string[]]$Extra = @(),
    [object[]]$Inputs = @(),
    [pscustomobject]$Policy,
    [string]$ImageId,
    [object[]]$PrevRuns = @()
  )
  $commits = @()
  if ($Before.IsRepo -and $Before.Head -and $After.Head -and $Before.Head -ne $After.Head) {
    $commits = @(git -C $Workspace log --oneline "$($Before.Head)..$($After.Head)" 2>$null)
  }
  $status = @()
  if ($After.IsRepo) { $status = @(git -C $Workspace status --short 2>$null) }
  $duration = $End - $Start
  $configSame = $Before.ConfigHash -eq $After.ConfigHash

  $md = @(
    "# RUN $RunId",
    "",
    "| item | value |",
    "|---|---|",
    "| run ID | ``$RunId`` |",
    "| profile | $Profile |",
    "| CLI | $Cli |",
    "| workspace | ``$Workspace`` (branch ``$($After.Branch)``) |",
    "| commit before | ``$($Before.Head)`` |",
    "| commit after | ``$($After.Head)`` |",
    "| .git/config unchanged | $(if ($configSame) { 'yes' } else { "**NO** ($($Before.ConfigHash) -> $($After.ConfigHash))" }) |",
    "| start / end | $($Start.ToString('yyyy-MM-dd HH:mm:ss zzz')) / $($End.ToString('yyyy-MM-dd HH:mm:ss zzz')) |",
    "| duration | $([Math]::Floor($duration.TotalMinutes)) min $($duration.Seconds) s |",
    "| exit code | $ExitCode |",
    "| memory peak (cgroup) | $(Format-Bytes $MemPeak) of limit $MemLimit |",
    "| output folder | ``$OutDir`` |",
    ""
  )
  $md += "## Environment"
  $imageText = if ($ImageId) { '`' + $ImageId + '`' } else { "(unknown)" }
  $md += "- image: $imageText"
  if ($Policy) {
    $md += "- data policy: ``$($Policy.File)`` at ``$($Policy.Branch)`` commit ``$($Policy.Commit)`` of ``$($Policy.Repo)``"
  } elseif (@($DataMounts).Count -gt 0) {
    $md += "- data policy: **(not read: data was mounted without the policy check)**"
  } else {
    $md += "- data policy: (not read: no data declared)"
  }
  $md += ""
  $md += "## Data (read-only)"
  if (@($DataMounts).Count -eq 0) { $md += "- (none declared)" }
  $byName = @{}
  foreach ($r in @($Inputs)) { $byName[$r.name] = $r }
  if (@($Inputs).Count -gt 0) {
    $md += "| mount | dataset | version | manifest sha256 | check before mount | result |"
    $md += "|---|---|---|---|---|---|"
  }
  foreach ($m in @($DataMounts)) {
    $r = $byName[$m.Name]
    if ($r) {
      $md += "| ``/data/$($r.name)`` <- ``$($r.path)`` | $($r.dataset) | $($r.version) | ``$($r.manifest_sha256)`` | $($r.check) | $($r.result) |"
    } else {
      $md += "- ``/data/$($m.Name)`` <- ``$($m.Path)`` (not checked)"
    }
  }
  if (@($Inputs).Count -gt 0) {
    $md += ""
    $md += "Inputs for the preservation ledger (``inputs``):"
    $md += '```json'
    $md += (ConvertTo-Json -InputObject @($Inputs) -Depth 4)
    $md += '```'
  }
  if (@($PrevRuns).Count -gt 0) {
    $md += ""
    $md += "## Previous runs (read-only)"
    foreach ($p in @($PrevRuns)) {
      $md += "- ``/in/$($p.Name)`` <- ``$($p.Path)`` (RUN.md sha256 ``$(Get-FileSha256 (Join-Path $p.Path 'RUN.md'))``)"
    }
  }
  $md += ""
  $md += "## Commits made in this run"
  if ($commits.Count -eq 0) { $md += "- (none)" } else { $md += ($commits | ForEach-Object { "- $_" }) }
  $md += ""
  $md += "## git status --short after the run"
  if ($status.Count -eq 0) { $md += "- (clean)" } else { $md += '```'; $md += $status; $md += '```' }
  $md += ""
  if ($Extra.Count -gt 0) { $md += $Extra; $md += "" }

  # Size is measured last, with RUN.md itself excluded from the count.
  $size = Get-DirSize $OutDir
  $md += "## Output size"
  $md += "- $($size.Files) files, $(Format-Bytes $size.Bytes) (before RUN.md was written)"
  $md += ""
  $md += "Push: never from inside the container; the host-side owner pushes the work branch."
  Set-Content -LiteralPath (Join-Path $OutDir "RUN.md") -Value ($md -join "`n") -Encoding UTF8
}
