<#
.SYNOPSIS
  MDE's acceptance on one config B image: its two allowlisted scripts give the same results under config B limits.
.DESCRIPTION
  Copies scripts/sum_identity.py and scripts/polynomial_always_prime.py from the MDE commit (raw bytes; refused unless
  the sha256 equals allowlist.json of that commit) and mde-acceptance.py into a new one-commit repo, runs it once through
  launch.ps1 -ImageId (test-only gate, 600 s budget), runs the same file with -ReferencePython, and compares. Also checks
  the platform and package versions reported from inside the container. Exit 0 = everything matches.
#>
param(
  [Parameter(Mandatory)][string]$ImageId,
  [Parameter(Mandatory)][string]$GatePath,
  [Parameter(Mandatory)][string]$MdeRepo,
  [Parameter(Mandatory)][string]$ReferencePython,
  [Parameter(Mandatory)][string]$WorkDir,
  [string]$MdeCommit = "7ca6829fe4cfe8911161282639c4a28e333434d7"
)
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "lib.ps1")
$work = Get-ConfigBFullPath $WorkDir
New-Item -ItemType Directory -Path $work -ErrorAction Stop | Out-Null
$repo = Join-Path $work "repo"; $code = Join-Path $repo "code"
New-Item -ItemType Directory -Path $code | Out-Null

# cat-file through cmd: a PowerShell pipeline would rewrite the bytes.
function Save-Blob([string]$Path, [string]$To) {
  & cmd /c "git -C `"$MdeRepo`" cat-file blob $($MdeCommit):$Path > `"$To`""
  if ($LASTEXITCODE -ne 0) { throw "could not read $Path at $MdeCommit from $MdeRepo" }
}
Save-Blob "allowlist.json" (Join-Path $work "allowlist.json")
$allow = (Get-Content -LiteralPath (Join-Path $work "allowlist.json") -Raw | ConvertFrom-Json).entries
if (@($allow).Count -ne 2) { throw "expected exactly two allowlisted scripts" }
foreach ($name in @("sum_identity", "polynomial_always_prime")) {
  $to = Join-Path $code "$name.py"
  Save-Blob "scripts/$name.py" $to
  $entry = @($allow | Where-Object { $_.name -ceq $name })
  if ($entry.Count -ne 1 -or (Get-FileSha256 $to) -cne $entry[0].sha256) { throw "$name.py does not match allowlist.json" }
}
Copy-Item -LiteralPath (Join-Path $PSScriptRoot "mde-acceptance.py") -Destination $code

& git -C $repo init -q
& git -C $repo -c core.autocrlf=false add -A
& git -C $repo -c user.email=t@t.invalid -c user.name=test commit -q -m "MDE allowlisted scripts at $MdeCommit"
$commit = (& git -C $repo rev-parse HEAD).Trim()

$refOut = Join-Path $work "reference"; New-Item -ItemType Directory -Path $refOut | Out-Null
& $ReferencePython -I (Join-Path $code "mde-acceptance.py") --out $refOut
if ($LASTEXITCODE -ne 0) { throw "the reference run failed" }

$run = Join-Path $work "run"
& pwsh -NoProfile -File (Join-Path $PSScriptRoot "launch.ps1") -Name "$($script:ConfigBTestPrefix)mde-$([guid]::NewGuid().ToString('N').Substring(0, 8))" `
  -RepoDir $repo -ApprovedCommit $commit -AllowedFolder code -BudgetSeconds 600 -BudgetSource stopgap-test -GatePath $GatePath -TestOnlyGate `
  -RunDir $run -Workload "python3 mde-acceptance.py --environment --out /out" -ImageId $ImageId
if ($LASTEXITCODE -ne 0) { throw "the config B run failed; see $run" }

$rec = Get-Content -LiteralPath (Join-Path $run "run.json") -Raw | ConvertFrom-Json
$envRec = Get-Content -LiteralPath (Join-Path $run "out\environment.json") -Raw | ConvertFrom-Json
$limits = @((Get-Content -LiteralPath (Join-Path $run "self-check.json") -Raw | ConvertFrom-Json).checks | Where-Object { $_.Id -cin @('1a', '3d', '5a', '5b', '5c') })
$got = Get-Content -LiteralPath (Join-Path $run "out\results.json") -Raw
$want = Get-Content -LiteralPath (Join-Path $refOut "results.json") -Raw
$r = $got | ConvertFrom-Json

$glibc = [version]$envRec.libc[1]
$versions = @{ mpmath = "1.3.0"; numpy = "2.3.3"; scipy = "1.17.1"; sympy = "1.14.0" }
$checks = [ordered]@{
  "results equal the reference" = ($got -ceq $want)
  "identities hold to 1000 and 100000" = (@('odd_sum_1000', 'odd_sum_100000', 'tenth_degree_sum_100000' | Where-Object { @($r.$_.output.findings | Where-Object { $_.supports -ceq 'claim' -and $_.verdict -ceq 'pass' }).Count -eq 2 }).Count -eq 3)
  "n^2+n+41 refuted at 40 by 41" = ($r.euler_prime_refuted_at_40.output.findings[0].counterexample.n -eq 40 -and $r.euler_prime_refuted_at_40.output.findings[0].counterexample.factor -ceq "41")
  "100001 primality tests, no counterexample" = ($r.prime_100001_tests.output.findings[0].scope.to -eq 100000 -and $r.prime_100001_tests.output.findings[0].supports -ceq 'claim')
  "Linux x86_64, glibc >= 2.28" = ($envRec.system -ceq "Linux" -and $envRec.machine -ceq "x86_64" -and $envRec.libc[0] -ceq "glibc" -and $glibc -ge [version]"2.28")
  "CPython 3.13, same as run.json" = ($envRec.python -clike "3.13.*" -and $rec.python_version -ceq $envRec.python)
  "package versions" = (@($versions.Keys | Where-Object { $envRec.packages.$_ -cne $versions[$_] }).Count -eq 0)
  "image ID and outcome" = ($rec.image_id -ceq $ImageId -and $rec.outcome -ceq "ok")
}
"image_id=$($rec.image_id)"
"python=$($rec.python_version) glibc=$($envRec.libc[1]) machine=$($envRec.machine) outcome=$($rec.outcome) started=$($rec.started_utc) ended=$($rec.ended_utc)"
$limits | ForEach-Object { "limit $($_.Id) pass=$($_.Pass) $($_.Evidence)" }
"results sha256: config B=$(Get-FileSha256 (Join-Path $run 'out\results.json')) reference=$(Get-FileSha256 (Join-Path $refOut 'results.json'))"
$checks.GetEnumerator() | ForEach-Object { "$(if ($_.Value) { 'ok  ' } else { 'FAIL' }) $($_.Key)" }
if (@($checks.Values | Where-Object { -not $_ }).Count -gt 0) { exit 1 }
