<#
.SYNOPSIS
  Patch pipeline test (step 6): good package goes everywhere, bad package is stopped at the canary.

.DESCRIPTION
  Run after `terraform apply` in infra/terraform/site. Does not build or destroy servers.
    1. Waits until every server has Chocolatey and is compliant with the DSC baseline.
    2. Builds and uploads siteagent 1.0.0 (good), 1.1.0 (good) and 1.2.0 (BROKEN on purpose).
    3. Each trial:
         reset  - every server back on 1.0.0 (setup, not measured)
         good   - Invoke-PatchRollout 1.0.0 -> 1.1.0. Expected: Completed, 3 of 3 patched.
         bad    - Invoke-PatchRollout 1.1.0 -> 1.2.0. Expected: Halted at the canary, rolled back,
                  blast radius 1 (only the canary ever received the bad version).
         verify - every server checked independently: healthy on 1.1.0?
  Blast radius and timings come from the event log the plumbing writes (patch-events.csv),
  not from what the rollout script reports about itself.
  Results: results/patch-rollout.csv

.EXAMPLE
  .\run-patch-test.ps1 -Trials 10
#>
param(
    [int]$Trials = 10,
    [int]$ReadyTimeoutMinutes = 30,
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)

$ErrorActionPreference = "Stop"
$root      = Resolve-Path "$PSScriptRoot\..\.."
$patchDir  = Join-Path $root "pipelines\patch"
$rollout   = Join-Path $patchDir "Invoke-PatchRollout.ps1"
$outDir    = Join-Path $PSScriptRoot "results"
$csv       = Join-Path $outDir "patch-rollout.csv"
$eventsCsv = Join-Path $outDir "patch-events.csv"

Import-Module (Join-Path $patchDir "SitePatch.psm1") -Force
Initialize-SitePatch -AwsProfile $AwsProfile -Region $Region
$servers = Get-SiteServers
$runId = Get-Date -Format "yyyyMMdd-HHmmss"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
if (-not (Test-Path $csv)) {
    "run_id,trial,scenario,version,status,servers_patched,halted_at,blast_radius,rolled_back,fleet_healthy_after,rollout_s,detect_s,rollback_s,recovery_s,note" | Set-Content $csv
}

# 1. Ready check
Write-Host "`n=== Waiting for all servers: Chocolatey installed and DSC compliant ==="
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$pending = @($servers)
$check = 'if (-not (Test-Path "$env:ProgramData\chocolatey\bin\choco.exe")) { "NO CHOCOLATEY YET" } else { try { if (Test-DscConfiguration -ErrorAction Stop) { "READY" } else { "DSC NOT COMPLIANT YET" } } catch { "DSC BUSY" } }'
while ($pending.Count -gt 0 -and $clock.Elapsed.TotalMinutes -lt $ReadyTimeoutMinutes) {
    foreach ($s in @($pending)) {
        try { $state = (Invoke-OnSiteServer $s @($check) 120).Trim() }
        catch { $state = "NOT READY: " + (($_.Exception.Message -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1).Trim()) }
        Write-Host ("  {0,-14} {1,5:N1} min  {2}" -f $s, $clock.Elapsed.TotalMinutes, $state)
        if ($state -eq "READY") { $pending = @($pending | Where-Object { $_ -ne $s }) }
    }
    if ($pending.Count -gt 0) { Start-Sleep -Seconds 20 }
}
if ($pending.Count -gt 0) { throw "Not ready after $ReadyTimeoutMinutes min: $($pending -join ', ')" }

# 2. Build and upload the three test packages
Write-Host "`n=== Building packages ==="
& (Join-Path $patchDir "build-package.ps1") -Version 1.0.0 -Upload -AwsProfile $AwsProfile -Region $Region
& (Join-Path $patchDir "build-package.ps1") -Version 1.1.0 -Upload -AwsProfile $AwsProfile -Region $Region
& (Join-Path $patchDir "build-package.ps1") -Version 1.2.0 -Broken -Upload -AwsProfile $AwsProfile -Region $Region

function Get-Events([string]$Id) { @(Import-Csv $eventsCsv | Where-Object { $_.rollout_id -eq $Id }) }

# The rollout script may also output other objects; keep only its result (the one with a Status).
function Invoke-Rollout([string]$Id, [string]$Version, [string]$Previous) {
    Set-SitePatchRolloutId $Id
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $out = @(& $rollout -Version $Version -PreviousVersion $Previous)
    $result = $out | Where-Object { $_ -and $_.PSObject.Properties.Name -contains "Status" } | Select-Object -Last 1
    return @{ Result = $result; Seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1) }
}

function Add-Row($trial, $scenario, $version, $r, $seconds, $blast, $fleetOk, $detect, $rollback, $recovery, $note) {
    $patchedCount = if ($r) { @($r.Patched).Count } else { "" }
    Add-Content $csv ("$runId,$trial,$scenario,$version,{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},`"{10}`"" -f `
        $(if ($r) { $r.Status } else { "no result" }), $patchedCount, $(if ($r) { $r.HaltedAt } else { "" }),
        $blast, $(if ($r) { $r.RolledBack } else { "" }), $fleetOk, $seconds, $detect, $rollback, $recovery, $note)
}

# 3. Trials
for ($t = 1; $t -le $Trials; $t++) {
    Write-Host "`n=== Trial $t of $Trials ==="
    try {
        Write-Host "-- reset: every server to 1.0.0"
        Set-SitePatchRolloutId "$runId-t$t-reset"
        foreach ($s in $servers) {
            $null = Install-SitePackage -Server $s -Version 1.0.0
            if (-not (Test-SiteHealth -Server $s -Version 1.0.0).Healthy) { throw "reset failed on $s" }
        }

        Write-Host "-- good rollout: 1.1.0"
        $g = Invoke-Rollout "$runId-t$t-good" "1.1.0" "1.0.0"
        $goodInstalls = @(Get-Events "$runId-t$t-good" | Where-Object { $_.event -eq "install" -and $_.version -eq "1.1.0" })
        Add-Row $t "good" "1.1.0" $g.Result $g.Seconds $goodInstalls.Count "" "" "" "" "expected Completed, 3 patched"

        Write-Host "-- bad rollout: 1.2.0 (broken on purpose)"
        $bid = "$runId-t$t-bad"
        $b = Invoke-Rollout $bid "1.2.0" "1.1.0"
        $ev = Get-Events $bid
        # Blast radius = servers that ever received the bad version, from the event log.
        $blast = @($ev | Where-Object { $_.event -eq "install" -and $_.version -eq "1.2.0" } | Select-Object -ExpandProperty server -Unique).Count
        $detect = $rollback = $recovery = ""
        $fail = $ev | Where-Object { $_.event -eq "health" -and $_.version -eq "1.2.0" -and $_.ok -eq "False" } | Select-Object -First 1
        if ($fail) {
            $badInstall = $ev | Where-Object { $_.event -eq "install" -and $_.version -eq "1.2.0" -and $_.server -eq $fail.server } | Select-Object -First 1
            $back = $ev | Where-Object { $_.event -eq "health" -and $_.version -eq "1.1.0" -and $_.ok -eq "True" -and $_.server -eq $fail.server -and [datetime]$_.utc -gt [datetime]$fail.utc } | Select-Object -First 1
            $detect = $fail.seconds   # bad install finished -> health check says unhealthy
            if ($back) {
                $rollback = [math]::Round(([datetime]$back.utc - [datetime]$fail.utc).TotalSeconds, 1)       # unhealthy -> healthy again on 1.1.0
                $recovery = [math]::Round(([datetime]$back.utc - [datetime]$badInstall.utc).TotalSeconds, 1) # bad install finished -> healthy again
            }
        }

        Write-Host "-- verify: every server should be healthy on 1.1.0"
        Set-SitePatchRolloutId "$runId-t$t-verify"
        $fleetOk = $true
        foreach ($s in $servers) { if (-not (Test-SiteHealth -Server $s -Version 1.1.0).Healthy) { $fleetOk = $false } }
        Add-Row $t "bad" "1.2.0" $b.Result $b.Seconds $blast $fleetOk $detect $rollback $recovery "expected Halted at canary, blast radius 1"
        Write-Host ("  blast radius {0}, detected in {1} s, rolled back in {2} s, fleet healthy: {3}" -f $blast, $detect, $rollback, $fleetOk)
    }
    catch {
        $msg = $_.Exception.Message -replace '[\r\n,"]+', ' '
        Write-Host "  trial failed: $msg"
        Add-Content $csv "$runId,$t,error,,,,,,,,,,,,`"$msg`""
    }
}

Write-Host "`nDone. Results: $csv (raw events: $eventsCsv)"
Write-Host "Remember: terraform destroy in infra/terraform/site when finished."
