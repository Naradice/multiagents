# Config B: process helpers for launch.ps1 and its tests (argument quoting, bounded child processes).
# Not in lib.ps1: the watchers do not use these. The gate hashes this file like every other launch script.
# Dot-source: . (Join-Path $PSScriptRoot "process.ps1")

# One command-line string for Start-Process -ArgumentList, which joins its values without quoting them. Each value is
# quoted by the Windows rules (CommandLineToArgvW): backslashes before a quote, or before the closing quote, are doubled,
# and a quote is escaped. The child then receives exactly the given values.
function Join-ProcessArgs([string[]]$Values) {
  return (@($Values | ForEach-Object { '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)\z', '$1$1') + '"' }) -join ' ')
}

# Runs one child process with a hard time limit and never throws. The limit is one monotonic clock for the process and for
# reading its output; with no time left nothing is started. On a timeout the whole process tree is killed.
# ExitCode is $null when the process timed out or could not start, so it never equals 0. A timeout says nothing about
# what the docker daemon did with the request: callers must treat the result as unknown.
function Invoke-Bounded([string]$File, [string[]]$ArgList, [double]$TimeoutSeconds) {
  $clock = [System.Diagnostics.Stopwatch]::StartNew()
  $r = [pscustomobject]@{ ExitCode = $null; TimedOut = $false; Out = ""; Err = "" }
  $p = $null
  if ($TimeoutSeconds -le 0) { $r.TimedOut = $true; $r.Err = "no time left; not started"; return $r }
  $left = { [int][Math]::Max(0, $TimeoutSeconds * 1000 - $clock.ElapsedMilliseconds) }
  try {
    $psi = [System.Diagnostics.ProcessStartInfo]::new($File)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = (Get-Location -PSProvider FileSystem).ProviderPath
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($a in $ArgList) { $psi.ArgumentList.Add($a) }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit((& $left))) { $r.TimedOut = $true; try { $p.Kill($true) } catch { } }
    # The pipes can outlive the process if something inherited them, so reading them counts against the same limit.
    # Output that did not arrive completely is a timeout too: a cut-off answer must not be read as an answer.
    if ($outTask.Wait((& $left))) { $r.Out = $outTask.Result } else { $r.TimedOut = $true }
    if ($errTask.Wait((& $left))) { $r.Err = $errTask.Result } else { $r.TimedOut = $true }
    if (-not $r.TimedOut) { $r.ExitCode = $p.ExitCode }
    if ($r.TimedOut) { $r.Err = "no answer within $TimeoutSeconds s; $($r.Err)" }
  } catch {
    $r.Err = "$($r.Err) $($_.Exception.Message)"
  } finally { if ($p) { $p.Dispose() } }
  return $r
}

# A docker call with a time limit. docker is resolved on PATH as PowerShell does (a docker.ps1 wrapper runs through pwsh).
function Invoke-BoundedDocker([string[]]$ArgList, [double]$TimeoutSeconds = 30) {
  $cmd = @(Get-Command docker -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)[0]
  if (-not $cmd) { return [pscustomobject]@{ ExitCode = $null; TimedOut = $false; Out = ""; Err = "docker is not on PATH" } }
  if ($cmd.CommandType -eq 'ExternalScript') { return Invoke-Bounded "pwsh" (@("-NoProfile", "-File", $cmd.Source) + $ArgList) $TimeoutSeconds }
  return Invoke-Bounded $cmd.Source $ArgList $TimeoutSeconds
}
