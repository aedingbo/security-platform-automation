# Runs ON a site server (sent through Systems Manager by run-drift-test.ps1).
# Metric 8, drift detection: turn the Public firewall profile off, then wait for the
# drift watcher to notice and DSC to turn it back on. Prints one JSON line with the timings.
$log = "C:\ProgramData\SiteDsc\drift.log"

function ConvertTo-Utc($value) {
    if ($value -is [datetime]) { return $value.ToUniversalTime() }
    return [datetime]::Parse($value).ToUniversalTime()
}

$injected = (Get-Date).ToUniversalTime()
Set-NetFirewallProfile -Profile Public -Enabled False

$deadline = $injected.AddMinutes(3)
$entry = $null
$restored = $false
while ((Get-Date).ToUniversalTime() -lt $deadline) {
    Start-Sleep -Milliseconds 500
    if (Test-Path $log) {
        $entry = Get-Content $log | ForEach-Object { $_ | ConvertFrom-Json } |
            Where-Object { (ConvertTo-Utc $_.detected_utc) -ge $injected } | Select-Object -First 1
    }
    $restored = ("$((Get-NetFirewallProfile -Profile Public).Enabled)" -eq "True")
    if ($entry -and $restored) { break }
}

$out = [ordered]@{
    injected_utc = $injected.ToString("o")
    detected_utc = $null
    fixed_utc    = $null
    detect_s     = $null
    fix_s        = $null
    restored     = $restored
    resources    = $null
}
if ($entry) {
    $detected = ConvertTo-Utc $entry.detected_utc
    $fixed    = ConvertTo-Utc $entry.fixed_utc
    $out.detected_utc = $detected.ToString("o")
    $out.fixed_utc    = $fixed.ToString("o")
    $out.detect_s     = [math]::Round(($detected - $injected).TotalSeconds, 1)
    $out.fix_s        = [math]::Round(($fixed - $injected).TotalSeconds, 1)
    $out.resources    = $entry.resources
}
$out | ConvertTo-Json -Compress
