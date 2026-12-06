# Refusals of collect.ps1 that must happen before Docker starts and before anything is created
# (no Docker needed: every check here runs before the launcher touches Docker).
#   pwsh -NoProfile -File docker/collect/collect.tests.ps1
# Exits non-zero on the first failure. Run by tests/docker-collect.test.ts when pwsh and git exist.
$ErrorActionPreference = "Stop"
$collect = Join-Path $PSScriptRoot "collect.ps1"

$script:failures = 0
function Check([string]$Name, [scriptblock]$Body) {
  try { & $Body; Write-Host "ok   $Name" }
  catch { $script:failures++; Write-Host "FAIL $Name :: $($_.Exception.Message)" }
}
function Assert-True($Cond, [string]$Msg) { if (-not $Cond) { throw $Msg } }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("collect-test-" + [guid]::NewGuid().ToString("N"))
$root = Join-Path $tmp "data\datasets"; $runs = Join-Path $tmp "runs"; $repo = Join-Path $tmp "policy-repo"
New-Item -ItemType Directory -Path $root, $runs, (Join-Path $repo "policy"), (Join-Path $repo "collectors") | Out-Null

function Invoke-Git { & git -C $repo -c core.autocrlf=false -c user.name=t -c user.email=t@localhost @args 2>$null | Out-Null }
function Write-Policy([string]$Sources) {
  [System.IO.File]::WriteAllText((Join-Path $repo "policy\data.yaml"), "sources:`n$Sources" + "datasets: []`n")
}
$entry = "  - name: {0}`n    dataset: tiny`n    script: collectors/{1}`n    url_prefix: 'https://example.org/a/'`n    max_bytes: 1000`n"

# Runs collect.ps1 in a child pwsh (it calls `exit`) and returns its output and exit code.
function Invoke-Collect([string[]]$Extra) {
  $args = @("-NoProfile", "-NonInteractive", "-File", $collect, "-Version", "v1", "-DatasetsRoot", $root,
            "-PolicyRepo", $repo, "-OutRoot", $runs, "-RunName", "t") + $Extra
  $out = & pwsh @args 2>&1 | Out-String
  $exit = $LASTEXITCODE
  # pwsh wraps long error lines at the console width ("\n     | "); join them back before matching.
  $flat = ($out -replace '\r?\n\s*\|\s?', ' ') -replace '\s+', ' '
  return [pscustomobject]@{ Exit = $exit; Out = $flat }
}
function Assert-NothingCreated {
  $made = @(Get-ChildItem -LiteralPath $root -Recurse -Force) + @(Get-ChildItem -LiteralPath $runs -Force)
  Assert-True ($made.Count -eq 0) "created: $($made.FullName -join ', ')"
  $left = @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter "sandbox-collect-*" -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -gt $script:startedAt })
  Assert-True ($left.Count -eq 0) "temporary export folder left: $($left.FullName -join ', ')"
}

try {
  $script:startedAt = Get-Date
  # main: source "signed" with its script. work: an unmerged source and a changed script.
  [System.IO.File]::WriteAllText((Join-Path $repo "collectors\c.py"), "print('main')`n")
  Write-Policy ($entry -f "signed", "c.py")
  Invoke-Git init -q -b main
  Invoke-Git add -A
  Invoke-Git commit -q -m "main: signed source"
  Invoke-Git checkout -q -b work
  [System.IO.File]::WriteAllText((Join-Path $repo "collectors\w.py"), "print('unreviewed')`n")
  Write-Policy (($entry -f "signed", "c.py") + ($entry -f "unmerged", "w.py"))
  Invoke-Git add -A
  Invoke-Git commit -q -m "work: unmerged source"
  Invoke-Git checkout -q main

  Check "-PolicyBranch is not accepted (the branch is always main)" {
    $r = Invoke-Collect @("-Source", "unmerged", "-PolicyBranch", "work")
    Assert-True ($r.Exit -ne 0) "exit $($r.Exit)"
    Assert-True ($r.Out -match "PolicyBranch") "output: $($r.Out)"
    Assert-NothingCreated
  }
  Check "a source only on a work branch is refused before Docker and before anything is created" {
    $r = Invoke-Collect @("-Source", "unmerged")
    Assert-True ($r.Exit -ne 0) "exit $($r.Exit)"
    Assert-True ($r.Out -match "Refusing source 'unmerged': it is not in the sources of the policy \(policy/data.yaml at main") "output: $($r.Out)"
    Assert-NothingCreated
  }
  Check "a policy entry whose script is not on main is refused the same way" {
    Write-Policy (($entry -f "signed", "c.py") + ($entry -f "noscript", "missing.py"))
    Invoke-Git commit -q -am "main: source without its script"
    $r = Invoke-Collect @("-Source", "noscript")
    Assert-True ($r.Exit -ne 0) "exit $($r.Exit)"
    Assert-True ($r.Out -match "has no 'collectors/missing.py' on 'main'") "output: $($r.Out)"
    Assert-NothingCreated
  }
  Check "an existing version or staging folder is refused before Docker" {
    New-Item -ItemType Directory -Path (Join-Path $root "tiny\v1") | Out-Null
    $r = Invoke-Collect @("-Source", "signed")
    Assert-True ($r.Exit -ne 0 -and $r.Out -match "already exists") "output: $($r.Out)"
    Remove-Item -LiteralPath (Join-Path $root "tiny") -Recurse -Force
    Assert-NothingCreated
  }
  # With Docker (opt-in, it starts a container): a failing script stops with the container's error,
  # COLLECT.md is still written, and _staging is left for a person.
  if ($env:MULTIAGENTS_DOCKER_TESTS -eq "1") {
    Check "docker: a signed source fills _staging with SOURCE.md and a manifest the host accepts" {
      [System.IO.File]::WriteAllText((Join-Path $repo "collectors\good.py"), "import collectlib`ncollectlib.output('a.csv').write_bytes(b'x,y\n1,2\n')`n")
      Write-Policy (($entry -f "signed", "c.py") + ($entry -f "good", "good.py"))
      Invoke-Git add -A
      Invoke-Git commit -q -m "main: good source"
      $r = Invoke-Collect @("-Source", "good", "-RunId", "20261206-0000_good")
      Assert-True ($r.Exit -eq 0) "exit $($r.Exit): $($r.Out)"
      $st = Join-Path $root "tiny\_staging\v1"
      foreach ($f in @("a.csv", "SOURCE.md", "MANIFEST.sha256", "MANIFEST.tsv")) { Assert-True (Test-Path -LiteralPath (Join-Path $st $f)) "missing $f" }
      $md = Get-Content -LiteralPath (Join-Path $runs "20261206-0000_good\COLLECT.md") -Raw
      Assert-True ($md -match "host check \| full sha256: 2 files" -and $md -match "``/`` ?: not writable" -and $md -match "``/staging``: writable") "COLLECT.md: $md"
      Remove-Item -LiteralPath (Join-Path $root "tiny") -Recurse -Force
    }
    Check "docker: a failing script is reported in COLLECT.md and _staging is kept" {
      [System.IO.File]::WriteAllText((Join-Path $repo "collectors\bad.py"), "import collectlib`ncollectlib.output('a.csv').write_bytes(b'1')`nraise RuntimeError('boom')`n")
      Write-Policy (($entry -f "signed", "c.py") + ($entry -f "bad", "bad.py"))
      Invoke-Git add -A
      Invoke-Git commit -q -m "main: failing source"
      $r = Invoke-Collect @("-Source", "bad", "-RunId", "20261206-0000_bad")
      Assert-True ($r.Exit -ne 0 -and $r.Out -match "The collection failed \(exit 1\): RuntimeError: boom") "output: $($r.Out)"
      $md = Join-Path $runs "20261206-0000_bad\COLLECT.md"
      Assert-True (Test-Path -LiteralPath $md) "no COLLECT.md"
      Assert-True ((Get-Content -LiteralPath $md -Raw) -match "\*\*Stopped:\*\* The collection failed") "COLLECT.md has no stop reason"
      Assert-True (Test-Path -LiteralPath (Join-Path $root "tiny\_staging\v1\a.csv")) "_staging was not kept"
    }
  }
} finally {
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failures -gt 0) { Write-Host "$($script:failures) check(s) failed"; exit 1 }
Write-Host "all checks passed"
