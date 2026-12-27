# Config B: process helpers for launch.ps1 and its tests (argument quoting, bounded child processes).
# Not in lib.ps1 on purpose: lib.ps1 is hashed by the first-use gate, and the watchers do not use these.
# Dot-source: . (Join-Path $PSScriptRoot "process.ps1")

# One command-line string for Start-Process -ArgumentList, which joins its values without quoting them. Each value is
# quoted by the Windows rules (CommandLineToArgvW): backslashes before a quote, or before the closing quote, are doubled,
# and a quote is escaped. The child then receives exactly the given values.
function Join-ProcessArgs([string[]]$Values) {
  return (@($Values | ForEach-Object { '"' + (($_ -replace '(\\*)"', '$1$1\"') -replace '(\\+)\z', '$1$1') + '"' }) -join ' ')
}

# Runs one child process with a hard time limit and never throws. On a timeout the whole process tree is killed.
# ExitCode is $null when the process timed out or could not start, so it never equals 0. A timeout says nothing about
# what the docker daemon did with the request: callers must treat the result as unknown.
function Invoke-Bounded([string]$File, [string[]]$ArgList, [int]$TimeoutSeconds) {
  $r = [pscustomobject]@{ ExitCode = $null; TimedOut = $false; Out = ""; Err = "" }
  $p = $null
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
    if ($p.WaitForExit($TimeoutSeconds * 1000)) { $r.ExitCode = $p.ExitCode }
    else { $r.TimedOut = $true; try { $p.Kill($true) } catch { } }
    # The pipes can outlive the process if something inherited them, so reading them is bounded too.
    if ($outTask.Wait(5000)) { $r.Out = $outTask.Result }
    if ($errTask.Wait(5000)) { $r.Err = $errTask.Result }
    if ($r.TimedOut) { $r.Err = "no answer within $TimeoutSeconds s; $($r.Err)" }
  } catch {
    $r.Err = "$($r.Err) $($_.Exception.Message)"
  } finally { if ($p) { $p.Dispose() } }
  return $r
}

# A docker call with a time limit. docker is resolved on PATH as PowerShell does (a docker.ps1 wrapper runs through pwsh).
function Invoke-BoundedDocker([string[]]$ArgList, [int]$TimeoutSeconds = 30) {
  $cmd = @(Get-Command docker -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)[0]
  if (-not $cmd) { return [pscustomobject]@{ ExitCode = $null; TimedOut = $false; Out = ""; Err = "docker is not on PATH" } }
  if ($cmd.CommandType -eq 'ExternalScript') { return Invoke-Bounded "pwsh" (@("-NoProfile", "-File", $cmd.Source) + $ArgList) $TimeoutSeconds }
  return Invoke-Bounded $cmd.Source $ArgList $TimeoutSeconds
}
