# Drift watcher: asks DSC "does this server still match its baseline?" every 10 seconds.
# DSC's own schedule can't run more often than every 15 minutes; this closes the gap.
# DSC still does the checking (Test-DscConfiguration) and the fixing (Start-DscConfiguration).
$interval = 10
$log = "C:\ProgramData\SiteDsc\drift.log"

while ($true) {
    try {
        $result = Test-DscConfiguration -Detailed -ErrorAction Stop
        if (-not $result.InDesiredState) {
            $detected = (Get-Date).ToUniversalTime()
            $drifted = @($result.ResourcesNotInDesiredState | ForEach-Object { $_.ResourceId }) -join ";"
            Start-DscConfiguration -UseExisting -Wait -Force -ErrorAction Stop | Out-Null
            $fixed = (Get-Date).ToUniversalTime()
            [ordered]@{
                detected_utc = $detected.ToString("o")
                fixed_utc    = $fixed.ToString("o")
                resources    = $drifted
            } | ConvertTo-Json -Compress | Add-Content -Path $log
        }
    }
    catch {
        # Usually "the LCM is busy" (DSC is already applying or checking). Try again next round.
    }
    Start-Sleep -Seconds $interval
}
