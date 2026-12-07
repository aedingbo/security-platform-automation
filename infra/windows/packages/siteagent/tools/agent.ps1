# Site Agent: writes a heartbeat every 5 seconds so the patch pipeline's health check can see it is alive
# and which version is running.
$version = (Get-Content "$PSScriptRoot\version.txt" -Raw).Trim()
$dir = "C:\ProgramData\SiteAgent"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
while ($true) {
    @{ version = $version; utc = (Get-Date).ToUniversalTime().ToString("o") } |
        ConvertTo-Json -Compress | Set-Content -Path "$dir\heartbeat.json"
    Start-Sleep -Seconds 5
}
