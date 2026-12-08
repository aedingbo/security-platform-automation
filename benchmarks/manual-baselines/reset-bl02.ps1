<#
BL-02 setup (not timed): puts the site back to "parking_lot camera installed but not onboarded".
Removes the parking_lot camera from Frigate's config and the inventory, deletes its old recordings
(so the recording check can't pass on files from an earlier run), restarts Frigate and waits for it.
Run from the project folder: .\benchmarks\manual-baselines\reset-bl02.ps1
#>
$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\..\.."
$stack = Join-Path $root "stack"
$config = Join-Path $stack "frigate\config.yml"
$inventory = Join-Path $stack "inventory\cameras.csv"
$utf8 = [Text.UTF8Encoding]::new($false)

# 1. Frigate config: remove the "  parking_lot:" block (that line plus every following line indented 4+ spaces or blank).
$text = [IO.File]::ReadAllText($config)
$new = [regex]::Replace($text, '(?m)^  parking_lot:[^\n]*\n(?:(?:    [^\n]*|[ \t]*\r?)\n)*', '')
[IO.File]::WriteAllText($config, $new, $utf8)
Write-Host ("Frigate config: {0}" -f $(if ($new -ne $text) { "parking_lot removed" } else { "parking_lot was not there" }))

# 2. Inventory: remove the parking_lot line.
$lines = [IO.File]::ReadAllLines($inventory) | Where-Object { $_ -notmatch '^parking_lot,' }
[IO.File]::WriteAllText($inventory, (($lines -join "`n") + "`n"), $utf8)
Write-Host "Inventory: parking_lot removed"

# 3. Delete old parking_lot recordings, then restart Frigate and wait until its API answers.
Push-Location $stack
try {
    docker compose exec -T frigate sh -c "find /media/frigate/recordings -type d -name parking_lot -prune -exec rm -rf {} +" 2>$null
    docker compose restart frigate 2>&1 | Out-Null
}
finally { Pop-Location }
$start = Get-Date
do {
    Start-Sleep -Seconds 3
    try { $ok = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 3 http://127.0.0.1:5000/api/version).StatusCode -eq 200 } catch { $ok = $false }
} until ($ok -or ((Get-Date) - $start).TotalSeconds -gt 180)
if (-not $ok) { throw "Frigate did not come back within 3 minutes. Check: docker compose logs frigate" }
$cams = (Invoke-RestMethod http://127.0.0.1:5000/api/config).cameras.PSObject.Properties.Name -join ", "
Write-Host "Frigate cameras now: $cams"
Write-Host "Reset done. Start the stopwatch at step 1."
