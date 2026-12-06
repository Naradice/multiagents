<#
.SYNOPSIS
  Collection container (data rules S7 4.2, 3-1): fetch one source, listed in the signed data policy,
  into <datasets>\<dataset>\_staging\<version>. No LLM, no keys, nothing else writable.

.DESCRIPTION
  The host-side owner runs this; an experiment team never does (it writes DATA_REQUEST.md instead).
    1. Reads the data policy from main of -PolicyRepo in a throwaway host-side clone (as run.ps1) and
       looks up -Source in its `sources:` list. The collection script is exported from that same
       signed commit, so only a merged (reviewed) script ever runs.
    2. Refuses when <dataset>\<version> or <dataset>\_staging\<version> already exists, or when the
       other sandboxes are running (one container at a time, execution rules §6).
    3. Runs sandbox-collect:local once: read-only root, cap_drop ALL, no-new-privileges, non-root,
       memory/CPU/PID limits. Mounts: the exported script folder read-only at /collector, and the new
       _staging\<version> read-write at /staging. Nothing else from the host; no environment is
       forwarded (only the COLLECT_* values written below, none of them secret).
    4. The container writes the data, SOURCE.md and MANIFEST.sha256 / MANIFEST.tsv. The host then
       checks every file against the manifest, and writes <OutRoot>\<run ID>\COLLECT.md (image ID and
       size, cgroup memory peak, URLs read, where the container could write, the next commands).
  Publishing (`_staging\<version>` -> `<version>`) and the catalog/ledger registration are separate
  host steps with ops/preservation/preserve.py of Study Manager (publish, register, catalog).

  Policy entry (`sources:` in policy/data.yaml; plain or single-quoted scalars, as for datasets):
    sources:
      - name: ecb_eurofxref
        dataset: ecb_eurofxref                  # the only dataset this source may fill
        script: finance/collectors/ecb_eurofxref.py   # path in the research repo, on the same main
        url_prefix: 'https://www.ecb.europa.eu/stats/eurofxref/'   # several: space-separated
        max_bytes: 20000000
        license: 'ECB: free reuse, cite the ECB as source'
        terms: 'https://www.ecb.europa.eu/services/using-our-site/disclaimer/html/index.en.html'

.EXAMPLE
  .\docker\collect\collect.ps1 -Source ecb_eurofxref -Version 20261206 `
      -DatasetsRoot D:\Data\finance\datasets -PolicyRepo https://github.com/<owner>/research.git `
      -PolicyFile finance/policy/data.yaml -OutRoot D:\Data\finance\runs -RunName collect-ecb
#>
param(
  [Parameter(Mandatory)] [string]$Source,
  [Parameter(Mandatory)] [string]$Version,
  [Parameter(Mandatory)] [string]$DatasetsRoot,
  [Parameter(Mandatory)] [string]$PolicyRepo,
  [string]$PolicyFile = "policy/data.yaml",
  [Parameter(Mandatory)] [string]$OutRoot,
  [string]$RunId = "auto",
  [string]$RunName,
  [string[]]$ScriptArgs = @(),
  [string]$Mem = "512m",
  [string]$Cpus = "1",
  [int]$TimeoutMinutes = 30,
  [switch]$Rebuild,
  [switch]$AllowConcurrent
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "..\base\sandbox-lib.ps1")

$CollectImage = "sandbox-collect:local"
# Fixed, not a parameter: the signature is a merge into main, so the policy and the collection script
# are read from main only. Any other branch would run code nobody has reviewed (PR #5 review).
$PolicyBranch = "main"
$NameRe = '^[a-z0-9][a-z0-9_-]{0,127}$'

function Get-SourceEntry([pscustomobject]$Policy, [string]$Name) {
  $where = "the policy ($($Policy.File) at $($Policy.Branch) $($Policy.Commit))"
  $hits = @($Policy.Sources | Where-Object { $_.PSObject.Properties['name'] -and $_.name -ceq $Name })
  if ($hits.Count -eq 0) { throw "Refusing source '$Name': it is not in the sources of $where. Propose it there; it counts once merged." }
  if ($hits.Count -gt 1) { throw "Refusing source '$Name': it is listed twice in $where." }
  $e = $hits[0]
  foreach ($k in @("dataset", "script", "url_prefix", "max_bytes")) {
    if (-not ($e.PSObject.Properties[$k] -and "$($e.$k)".Trim())) { throw "Refusing source '$Name': its entry in $where has no '$k'." }
  }
  if ("$($e.dataset)" -cnotmatch $NameRe) { throw "Refusing source '$Name': dataset '$($e.dataset)' is not a dataset name." }
  if ("$($e.max_bytes)" -notmatch '^[1-9][0-9]*$') { throw "Refusing source '$Name': max_bytes must be a positive whole number." }
  foreach ($p in ("$($e.url_prefix)" -split '\s+' | Where-Object { $_ })) {
    if ($p -notmatch '^https://[^/\s]+/') { throw "Refusing source '$Name': url_prefix '$p' must be https://<host>/..." }
  }
  if ("$($e.script)" -notmatch '^[A-Za-z0-9_./-]+\.py$' -or "$($e.script)" -match '(^|/)\.\.(/|$)|^/') {
    throw "Refusing source '$Name': script '$($e.script)' must be a relative .py path in the research repo."
  }
  return $e
}

function Get-Field([pscustomobject]$Entry, [string]$Key) {
  if ($Entry.PSObject.Properties[$Key]) { return "$($Entry.$Key)" } else { return "" }
}

if ($Version -cnotmatch $NameRe) { throw "Invalid -Version '$Version'. Use lowercase letters, digits, '-' and '_' (e.g. v1 or 20261206)." }
$root = Resolve-MountDir $DatasetsRoot "-DatasetsRoot"
if ((Split-Path -Leaf $root) -ne "datasets") { throw "-DatasetsRoot must be a ...\datasets folder (got '$root')." }
Assert-NoReparsePoint $root

if ($RunId -eq "auto") { $RunId = New-RunId $RunName }
Assert-RunId $RunId
$outRootFull = Get-NormalizedPath $OutRoot
if ((Test-PathInside $outRootFull $root) -or (Test-PathInside $root $outRootFull)) {
  throw "-OutRoot must not overlap -DatasetsRoot (the record of a collection is not part of the dataset)."
}
$runDir = Join-Path $outRootFull $RunId
if (Test-Path -LiteralPath $runDir) { throw "Run folder '$runDir' already exists. Use a new run ID." }

$exportDir = Join-Path ([System.IO.Path]::GetTempPath()) ("sandbox-collect-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $exportDir | Out-Null
$staging = $null; $src = $null; $policy = $null; $check = $null
$exitCode = -1
$failure = $null
$summary = $null
$imageId = $null; $imageSize = $null
$start = Get-Date
try {
  # 1. Policy and script from the same signed commit of main.
  $probe = Get-DataPolicy -Repo $PolicyRepo -Branch $PolicyBranch -File $PolicyFile -ForbiddenRoots @($root)
  $src = Get-SourceEntry $probe $Source
  $policy = Get-DataPolicy -Repo $PolicyRepo -Branch $PolicyBranch -File $PolicyFile -ForbiddenRoots @($root) `
    -ExportFiles @("$($src.script)") -ExportDir $exportDir
  if ($policy.Commit -ne $probe.Commit) { throw "main of the policy repo moved while it was read ($($probe.Commit) -> $($policy.Commit)). Run again." }
  $src = Get-SourceEntry $policy $Source
  $dataset = "$($src.dataset)"
  Write-Host "Source $Source -> $dataset@$Version (policy $($policy.File) at $($policy.Branch) $($policy.Commit))" -ForegroundColor Cyan

  # 2. Nothing is overwritten: neither the closed version nor a staging folder may exist.
  $target = Join-Path (Join-Path $root $dataset) $Version
  $staging = Join-Path (Join-Path (Join-Path $root $dataset) "_staging") $Version
  if (Test-Path -LiteralPath $target) { throw "'$target' already exists (a changed dataset is a new version)." }
  if (Test-Path -LiteralPath $staging) { throw "'$staging' already exists; look at it (or have a person remove it) first." }
  foreach ($p in @($staging, $exportDir)) {
    if ($p -match ',') { throw "Path '$p' contains a comma, which docker --mount cannot take." }
  }

  # 3. Docker, one sandbox at a time, and the image (built from docker/collect only). Checked after the
  #    policy, so every refusal above happens without Docker and before anything is created.
  Assert-DockerRunning
  Assert-NoOtherSandbox -Self "" -Others @(
    $(if ($env:SANDBOX_BASE_NAME) { $env:SANDBOX_BASE_NAME } else { "sandbox-base" }),
    $(if ($env:SANDBOX_NAME) { $env:SANDBOX_NAME } else { "multiagents-sandbox" })) -AllowConcurrent:$AllowConcurrent
  $imageMissing = -not (docker image ls -q $CollectImage)
  if ($Rebuild -or $imageMissing) {
    Write-Host "Building $CollectImage ..." -ForegroundColor Cyan
    & docker build -t $CollectImage $PSScriptRoot
    if ($LASTEXITCODE -ne 0) { throw "Image build failed (exit $LASTEXITCODE)." }
  }
  # `image ls`, not `image inspect` (inspect prints the image's environment too).
  $row = @(docker image ls --no-trunc --format '{{.ID}}|{{.Size}}' $CollectImage) | Select-Object -First 1
  if (-not $row) { throw "Image $CollectImage not found after the build." }
  $imageId, $imageSize = "$row".Trim() -split '\|', 2

  New-Item -ItemType Directory -Path $runDir | Out-Null
  New-Item -ItemType Directory -Path $staging | Out-Null
  Write-Host "Collection $RunId -> $staging" -ForegroundColor Cyan

  # Values for the container: none secret. An env file keeps JSON and spaces intact.
  $envFile = Join-Path $exportDir "collect.env"
  $vals = [ordered]@{
    COLLECT_SOURCE = $Source; COLLECT_DATASET = $dataset; COLLECT_VERSION = $Version
    COLLECT_SCRIPT = "$($src.script)"; COLLECT_ARGS = (ConvertTo-Json -InputObject @($ScriptArgs) -Compress)
    COLLECT_ALLOWED_PREFIXES = "$($src.url_prefix)"; COLLECT_MAX_BYTES = "$($src.max_bytes)"
    COLLECT_LICENSE = (Get-Field $src "license"); COLLECT_TERMS = (Get-Field $src "terms")
    COLLECT_RUN_ID = $RunId; COLLECT_POLICY_COMMIT = $policy.Commit; COLLECT_POLICY_REPO = $policy.Repo
    COLLECT_POLICY_BRANCH = $policy.Branch; COLLECT_POLICY_FILE = $policy.File
    COLLECT_IMAGE = $imageId; COLLECT_TIMEOUT_SEC = "$([Math]::Max(60, $TimeoutMinutes * 60))"
  }
  $envLines = foreach ($k in $vals.Keys) {
    $v = "$($vals[$k])"
    if ($v -match "[`r`n]") { throw "Value of $k has a line break." }
    "$k=$v"
  }
  [System.IO.File]::WriteAllText($envFile, (($envLines -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))

  $collectorDir = $exportDir
  $runArgs = @(
    "run", "--rm", "--name", "sandbox-collect-$RunId",
    "--read-only", "--tmpfs", "/tmp:rw,size=64m,mode=1777",
    "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
    "--pids-limit", "64", "--memory", $Mem, "--memory-swap", $Mem, "--cpus", $Cpus,
    "--user", "10001:10001", "--env-file", $envFile,
    "--mount", "type=bind,source=$collectorDir,target=/collector,readonly",
    "--mount", "type=bind,source=$staging,target=/staging",
    $CollectImage
  )
  Write-Host "Running the collection (timeout $TimeoutMinutes min, memory limit $Mem) ..." -ForegroundColor Cyan
  $log = Join-Path $runDir "collect.log"
  & docker @runArgs 2>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $log | Out-Host
  $exitCode = $LASTEXITCODE
  $line = @(Get-Content -LiteralPath $log -Encoding UTF8 | Where-Object { $_ -like "COLLECT_SUMMARY *" }) | Select-Object -Last 1
  if ($line) {
    # Every key the record reads, present even when the container failed early (StrictMode).
    $raw = $line.Substring(16) | ConvertFrom-Json
    $summary = [pscustomobject]@{}
    foreach ($k in @("ok", "error", "manifest_sha256", "memory_peak_bytes", "writable", "requests")) {
      $summary | Add-Member -NotePropertyName $k -NotePropertyValue $(if ($raw.PSObject.Properties[$k]) { $raw.$k } else { $null })
    }
  }
  if ($exitCode -ne 0) { throw "The collection failed (exit $exitCode): $(if ($summary) { $summary.error } else { 'no summary' }). _staging is left as it is." }

  # 4. Host-side check of what the container wrote.
  $manifestSha = Get-FileSha256 (Join-Path $staging "MANIFEST.sha256")
  if (-not $summary -or $summary.manifest_sha256 -ne $manifestSha) { throw "The manifest on the host ($manifestSha) is not the one the container reported." }
  $check = Test-DatasetManifest -Dir $staging -ExpectedSha256 $manifestSha -Mode "full"
  if (-not (Test-Path -LiteralPath (Join-Path $staging "SOURCE.md"))) { throw "No SOURCE.md in '$staging'." }
} catch {
  $failure = $_.Exception.Message
  throw
} finally {
  $end = Get-Date
  Remove-Item -LiteralPath $exportDir -Recurse -Force -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $runDir) {
    $peak = if ($summary -and $null -ne $summary.memory_peak_bytes) { [int64]$summary.memory_peak_bytes } else { $null }
    $md = @(
      "# COLLECT $RunId", "",
      "| item | value |", "|---|---|",
      "| run ID | ``$RunId`` |",
      "| source | ``$Source`` |",
      "| dataset@version | ``$(if ($src) { $src.dataset } else { '?' })@$Version`` |",
      "| staging | ``$staging`` |",
      "| policy | ``$(if ($policy) { "$($policy.File)`` at ``$($policy.Branch)`` commit ``$($policy.Commit)`` of ``$($policy.Repo)" } else { '(not read)' })`` |",
      "| image | ``$imageId`` |",
      "| image size (docker image ls, on disk) | $imageSize |",
      "| memory peak (cgroup) | $(Format-Bytes $peak) of limit $Mem |",
      "| start / end | $($start.ToString('yyyy-MM-dd HH:mm:ss zzz')) / $($end.ToString('yyyy-MM-dd HH:mm:ss zzz')) |",
      "| duration | $([Math]::Round(($end - $start).TotalSeconds, 1)) s |",
      "| exit code | $exitCode |",
      "| manifest sha256 | ``$(if ($summary) { $summary.manifest_sha256 } else { '' })`` |",
      "| host check | $(if ($check) { "full sha256: $($check.Files) files, $($check.Bytes) bytes" } else { '(not done)' }) |",
      ""
    )
    if ($failure) { $md += "**Stopped:** $failure"; $md += "" }
    $md += "## Where the container could write (probe at start)"
    if ($summary -and $summary.writable) {
      foreach ($p in $summary.writable.PSObject.Properties) { $md += "- ``$($p.Name)``: $(if ($p.Value) { 'writable' } else { 'not writable' })" }
      $md += "- (``/tmp`` is an in-memory tmpfs of the container, not a host folder.)"
    } else { $md += "- (no probe)" }
    $md += ""
    $md += "## URLs read"
    if ($summary -and $summary.requests) {
      foreach ($r in @($summary.requests)) { $md += "- $($r.url): HTTP $($r.status), $($r.bytes) bytes, sha256 ``$($r.sha256)``" }
    } else { $md += "- (none)" }
    $md += ""
    $md += "## Next (host)"
    $md += '```'
    $md += "python ops\preservation\preserve.py publish `"$staging`""
    $md += "python ops\preservation\preserve.py register `"$(if ($src) { Join-Path (Join-Path $root $src.dataset) $Version })`" --study <study> --requirement regenerable"
    $md += "python ops\preservation\preserve.py catalog `"$(if ($src) { Join-Path (Join-Path $root $src.dataset) $Version })`" --study <study> --origin collected --license <...>"
    $md += '```'
    Set-Content -LiteralPath (Join-Path $runDir "COLLECT.md") -Value ($md -join "`n") -Encoding UTF8
    Write-Host "COLLECT.md: $(Join-Path $runDir 'COLLECT.md') (exit $exitCode)" -ForegroundColor Green
  }
}
exit 0
