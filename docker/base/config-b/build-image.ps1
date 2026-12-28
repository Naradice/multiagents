<#
.SYNOPSIS
  Builds the config B image (image/Dockerfile) and prints its ID (sha256:...), the only line on stdout.
.DESCRIPTION
  Pass the printed ID to launch.ps1 -ImageId. A rebuild normally gives a different ID. The tag only keeps the image
  from being pruned; nothing selects the image by it. -IidFile also writes the ID to a file.
#>
param([string]$Tag = "sandbox-cfgb-mde:local", [string]$IidFile)
$ErrorActionPreference = "Stop"
$own = -not $IidFile
if ($own) { $IidFile = Join-Path ([IO.Path]::GetTempPath()) "cfgb-iid-$([guid]::NewGuid().ToString('N'))" }
try {
  # --provenance=false: no attestation manifest, so the ID names the image itself.
  & docker build --provenance=false --iidfile $IidFile -t $Tag (Join-Path $PSScriptRoot "image") | ForEach-Object { [Console]::Error.WriteLine($_) }
  if ($LASTEXITCODE -ne 0) { throw "docker build failed (exit $LASTEXITCODE)" }
  $id = (Get-Content -LiteralPath $IidFile -Raw).Trim()
  if ($id -cnotmatch '\Asha256:[0-9a-f]{64}\z') { throw "unexpected image id '$id'" }
  Write-Output $id
} finally {
  if ($own) { Remove-Item -LiteralPath $IidFile -ErrorAction SilentlyContinue }
}
