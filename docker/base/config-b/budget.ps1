# Config B: the run's budget, read from Study Manager's run_budgets, and the claim that makes each budget single-use
# (T-120 item 3). Dot-source after lib.ps1 and gate-root.ps1. Reads Study Manager only with GET; nothing is written there.

# Operational launches use this address only. Tests pass another loopback address (launch.ps1 -StudyManagerUrl).
$script:ConfigBStudyManagerUrl = 'http://127.0.0.1:8100'
# Study Manager's own sanity bound (run_budgets.BUDGET_SECONDS_MAX); the real ceiling is the delegation's.
$script:ConfigBBudgetSecondsMax = 10000000

# One folder for the whole PC, not one per Windows account: Study Manager is local to the PC, so this covers its budgets.
function Get-ConfigBBudgetLedgerDir { return $script:ConfigBClaimDir }

# Returns the budget row, or throws. Only a complete 200 answer whose numbers are the given ones counts.
function Read-ConfigBRunBudget {
  param([Parameter(Mandatory)][string]$BaseUrl, [Parameter(Mandatory)][long]$BudgetId, [Parameter(Mandatory)][long]$ExperimentId,
        [Parameter(Mandatory)][long]$DelegationId, [int]$TimeoutSeconds = 20)
  if ($BaseUrl -cnotmatch '\Ahttp://127\.0\.0\.1:[0-9]{1,5}\z') { throw "Run budget refused: Study Manager must be http://127.0.0.1:<port>." }
  $handler = [System.Net.Http.HttpClientHandler]::new()
  $handler.UseProxy = $false; $handler.AllowAutoRedirect = $false
  $client = [System.Net.Http.HttpClient]::new($handler)
  try {
    # The limit covers the whole answer, body included.
    $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    $client.MaxResponseContentBufferSize = 1MB
    try {
      $resp = $client.GetAsync("$BaseUrl/api/v1/runner/run-budgets/$BudgetId").GetAwaiter().GetResult()
      $status = [int]$resp.StatusCode
      $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    } catch { throw "Run budget $BudgetId could not be read from Study Manager: $($_.Exception.Message)" }
  } finally { $client.Dispose() }
  if ($status -ne 200) { throw "Run budget $BudgetId could not be read from Study Manager (HTTP $status)." }
  # 'data' must be one object that names each field once: a list, or a second value for a field, is not an answer.
  try {
    $data = [System.Text.Json.JsonDocument]::Parse($body).RootElement.GetProperty('data')
    $names = @(if ("$($data.ValueKind)" -ceq 'Object') { $data.EnumerateObject() | ForEach-Object { $_.Name } })
    $b = Get-Prop (ConvertFrom-Json $body) 'data'
  } catch { throw "Run budget $BudgetId could not be read: the answer is not JSON with 'data'." }
  if ($names.Count -eq 0 -or @($names | Sort-Object -Unique -CaseSensitive).Count -ne $names.Count) { throw "Run budget $BudgetId refused: 'data' is not one object with each field once." }

  # Whole JSON numbers only: a string, a fraction, true or a missing field never matches.
  foreach ($want in @(@('id', $BudgetId), @('node_id', $ExperimentId), @('delegation_id', $DelegationId), @('output_cap_bytes', [long]$script:ConfigBOutputCapBytes))) {
    $got = Get-Prop $b $want[0]
    if ($got -isnot [long] -or $got -ne $want[1]) { throw "Run budget $BudgetId refused: $($want[0]) is '$got', expected $($want[1])." }
  }
  $sec = Get-Prop $b 'budget_seconds'
  if ($sec -isnot [long] -or $sec -lt 1 -or $sec -gt $script:ConfigBBudgetSecondsMax) { throw "Run budget $BudgetId refused: budget_seconds is '$sec'." }
  return [pscustomobject]@{ Id = $BudgetId; ExperimentId = $ExperimentId; DelegationId = $DelegationId; Seconds = [int]$sec }
}

function Get-ConfigBClaimPath([string]$LedgerDir, [long]$BudgetId) { return Join-Path $LedgerDir "budget-$BudgetId.json" }

# Study Manager does not record that a budget was used, so the launcher does: one file per budget number, created
# exclusively. Of two launches with the same number only one gets past this. A claim is never given back, also when
# the run fails later: the next run needs a new budget.
function New-ConfigBBudgetClaim([string]$LedgerDir, [long]$BudgetId, [System.Collections.IDictionary]$Data) {
  $path = Get-ConfigBClaimPath $LedgerDir $BudgetId
  try {
    [void][System.IO.Directory]::CreateDirectory($LedgerDir)
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
  } catch {
    if (Test-Path -LiteralPath $path) { throw "Run budget $BudgetId was already used ($path)." }
    throw "Run budget $BudgetId could not be claimed: $($_.Exception.Message)"
  }
  try {
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes(($Data | ConvertTo-Json))
    $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true)
  } finally { $fs.Dispose() }
}
