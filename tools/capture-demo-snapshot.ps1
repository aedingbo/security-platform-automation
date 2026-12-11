<#
Captures real data from the running local stack for the portal's interactive demo (GitHub Pages).
The demo replays this recorded data; it never invents values.

Saves to services/integration/app/portal/demo/:
  snapshot.json    recent security events, audit log (with hashes), device changes, self-healing actions
  <camera>.jpg     each inventory camera's latest frame (CC0 lab footage)
Then run: python tools/build-demo-data.py
Passwords are read from stack/.env and never printed.
#>
$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\.."
$out = Join-Path $root "services\integration\app\portal\demo"
New-Item -ItemType Directory -Force -Path $out | Out-Null
$secrets = @{}
Get-Content (Join-Path $root "stack\.env") | ForEach-Object { if ($_ -match '^([A-Z_]+)=(.*)$') { $secrets[$matches[1]] = $matches[2] } }
$api = "http://127.0.0.1:8000"
$token = (Invoke-RestMethod -Method Post "$api/token" -ContentType application/json `
    -Body (@{ username = "admin"; password = $secrets.AUTH_ADMIN_PASSWORD } | ConvertTo-Json)).access_token
$h = @{ Authorization = "Bearer $token" }
# Invoke-RestMethod returns a JSON array as one object; unroll it into a real list.
function Get-List([string]$Path) { $r = Invoke-RestMethod "$api$Path" -Headers $h; return , @($r | ForEach-Object { $_ }) }

$snapshot = [ordered]@{
    captured_utc   = (Get-Date).ToUniversalTime().ToString("o")
    source         = "local lab stack (Docker Compose), integration service API"
    events         = Get-List "/events?limit=40"
    audit          = Get-List "/audit?limit=60"
    device_changes = Get-List "/devices/changes?limit=40"
    remediation    = Get-List "/remediation?limit=40"
    cameras        = Get-List "/cameras"
}
$json = $snapshot | ConvertTo-Json -Depth 6
[IO.File]::WriteAllText((Join-Path $out "snapshot.json"), $json, [Text.UTF8Encoding]::new($false))
foreach ($cam in $snapshot.cameras) {
    Invoke-WebRequest "$api/cameras/$($cam.camera)/snapshot" -Headers $h -OutFile (Join-Path $out "$($cam.camera).jpg")
}
Write-Host ("Captured {0} events, {1} audit entries, {2} device changes, {3} self-healing actions, {4} camera frames" -f `
    $snapshot.events.Count, $snapshot.audit.Count, $snapshot.device_changes.Count, $snapshot.remediation.Count, $snapshot.cameras.Count)
