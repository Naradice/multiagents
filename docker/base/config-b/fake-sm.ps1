# Tests only: a fake Study Manager on a free loopback port, answering GET /api/v1/runner/run-budgets/<id> from a table.
# Dot-source. The answers have the shape of study_manager's DataResponse / budget_to_dict.
function New-FakeBudgetBody([hashtable]$Change = @{}) {
  $b = [ordered]@{ id = 7; node_id = 11; delegation_id = 3; budget_seconds = 300; output_cap_bytes = 10737418240; granted_by = "scheduler"
    ceiling_check = @{ run_minutes_max = 10 }; created_at = "2026-12-28T00:00:00+00:00"; overage = @{ state = "none"; granted_bytes = $null } }
  foreach ($k in $Change.Keys) { if ($Change[$k] -is [string] -and $Change[$k] -ceq '(absent)') { $b.Remove($k) } else { $b[$k] = $Change[$k] } }
  return (@{ data = $b; meta = @{} } | ConvertTo-Json -Depth 6 -Compress)
}

# $Answers: id -> @{ Status; Body; DelaySeconds }. An unknown id gets 404. Requests lists the request lines seen.
function Start-FakeSm([hashtable]$Answers) {
  $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
  $listener.Start()
  $seen = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
  $job = Start-ThreadJob -ArgumentList $listener, $Answers, $seen -ScriptBlock {
    param($listener, $answers, $seen)
    while ($true) {
      try { $c = $listener.AcceptTcpClient() } catch { return }
      try {
        $s = $c.GetStream(); $reader = [System.IO.StreamReader]::new($s)
        $line = $reader.ReadLine(); while ($reader.ReadLine()) { }
        $seen.Enqueue($line)
        $a = if ($line -cmatch '\AGET /api/v1/runner/run-budgets/([0-9]+) ' -and $answers.ContainsKey([int]$Matches[1])) { $answers[[int]$Matches[1]] }
          else { @{ Status = 404; Body = '{"detail":"not found"}' } }
        if ($a.DelaySeconds) { Start-Sleep -Seconds $a.DelaySeconds }
        $body = [System.Text.Encoding]::UTF8.GetBytes($a.Body)
        $head = "HTTP/1.1 $($a.Status) X`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nLocation: http://127.0.0.1:1/`r`nConnection: close`r`n`r`n"
        $h = [System.Text.Encoding]::ASCII.GetBytes($head)
        $s.Write($h, 0, $h.Length); $s.Write($body, 0, $body.Length); $s.Flush()
      } catch { } finally { $c.Dispose() }
    }
  }
  return [pscustomobject]@{ Url = "http://127.0.0.1:$($listener.LocalEndpoint.Port)"; Requests = $seen; Listener = $listener; Job = $job }
}
function Stop-FakeSm($Sm) { $Sm.Listener.Stop(); Remove-Job -Job $Sm.Job -Force }
