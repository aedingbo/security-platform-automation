<#
.SYNOPSIS
  Metric 8 (drift detection) and fleet compliance, on a running site.

.DESCRIPTION
  Run after `terraform apply` in infra/terraform/site. Does not build or destroy anything.
    1. Waits until every Windows server reports Test-DscConfiguration = True
       (fleet compliance: all 10 controls in place on all 3 servers).
    2. Runs -Trials drift tests, rotating across the servers. Each trial turns the Public
       firewall profile off and measures how long until the drift watcher detects it and
       DSC turns it back on (timed on the server itself, so both clocks are the same).
  Results: results/fleet-compliance.csv and results/drift-detection.csv

.EXAMPLE
  .\run-drift-test.ps1 -Trials 10
#>
param(
    [int]$Trials = 10,
    [int]$ReadyTimeoutMinutes = 30,
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)

$ErrorActionPreference = "Stop"
$root       = Resolve-Path "$PSScriptRoot\..\.."
$tfDir      = Join-Path $root "infra\terraform\site"
$injectPath = Join-Path $PSScriptRoot "inject-drift.ps1"
$outDir     = Join-Path $PSScriptRoot "results"
$driftCsv   = Join-Path $outDir "drift-detection.csv"
$fleetCsv   = Join-Path $outDir "fleet-compliance.csv"
$aws        = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$terraform  = (Get-Command terraform -ErrorAction SilentlyContinue).Source
if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }

New-Item -ItemType Directory -Force -Path $outDir | Out-Null
if (-not (Test-Path $driftCsv)) { "run_id,trial,server,injected_utc,detect_s,fix_s,restored,resources" | Set-Content $driftCsv }
if (-not (Test-Path $fleetCsv)) { "run_id,server,in_desired_state,checked_utc,minutes_after_start" | Set-Content $fleetCsv }

function Invoke-Aws([string[]]$Arguments) {
    $out = & $aws @Arguments --profile $AwsProfile --region $Region --output json 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($out | Out-String) }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

# Runs PowerShell lines on one server through Systems Manager and returns its output text.
function Invoke-OnServer([string]$InstanceId, [string[]]$Lines, [int]$TimeoutSeconds = 120) {
    $paramsFile = Join-Path $env:TEMP "drift-ssm-params.json"
    # UTF-8 without a BOM: Windows PowerShell 5.1's "-Encoding utf8" adds an invisible BOM that the AWS CLI rejects.
    $json = @{ commands = $Lines } | ConvertTo-Json -Depth 3
    [System.IO.File]::WriteAllText($paramsFile, $json, [System.Text.UTF8Encoding]::new($false))
    $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $InstanceId,
        "--document-name", "AWS-RunPowerShellScript", "--parameters", "file://$paramsFile",
        "--timeout-seconds", "$TimeoutSeconds")
    $commandId = $cmd.Command.CommandId
    do {
        Start-Sleep -Seconds 2
        try { $inv = Invoke-Aws @("ssm", "get-command-invocation", "--command-id", $commandId, "--instance-id", $InstanceId) }
        catch { $inv = @{ Status = "Pending" } }
    } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))
    if ($inv.Status -ne "Success") { throw "Command $($inv.Status): $($inv.StandardErrorContent)" }
    return $inv.StandardOutputContent
}

# Preflight
try { $who = Invoke-Aws @("sts", "get-caller-identity"); Write-Host "AWS identity: $($who.Arn)" }
catch { throw "Not logged in to AWS. Run: aws sso login --profile $AwsProfile" }

Push-Location $tfDir
$servers = (& $terraform output -json windows_servers | Out-String | ConvertFrom-Json)
Pop-Location
if (-not $servers) { throw "No servers in Terraform output. Run terraform apply in infra/terraform/site first." }
$names = @($servers.PSObject.Properties.Name | Sort-Object)
$runId = Get-Date -Format "yyyyMMdd-HHmmss"

# 1. Fleet compliance: wait until every server is in its desired state
Write-Host "`n=== Fleet compliance: waiting for all servers to report in desired state ==="
$clock = [System.Diagnostics.Stopwatch]::StartNew()
$pending = @($names)
$checkLine = 'try { if (Test-DscConfiguration -ErrorAction Stop) { "COMPLIANT" } else { "DRIFTED" } } catch { "BUSY" }'
while ($pending.Count -gt 0 -and $clock.Elapsed.TotalMinutes -lt $ReadyTimeoutMinutes) {
    foreach ($name in @($pending)) {
        $id = $servers.$name.instance_id
        try { $state = (Invoke-OnServer $id @($checkLine)).Trim() }
        catch {
            # Show the real reason, not a guess (an earlier version hid a file-encoding bug behind "not reachable").
            $reason = ($_.Exception.Message -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1).Trim()
            $state = "NOT READY: $reason"
        }
        Write-Host ("  {0,-14} {1,5:N1} min  {2}" -f $name, $clock.Elapsed.TotalMinutes, $state)
        if ($state -eq "COMPLIANT") {
            Add-Content $fleetCsv ("$runId,$name,True,{0},{1:N2}" -f (Get-Date).ToUniversalTime().ToString("o"), $clock.Elapsed.TotalMinutes)
            $pending = @($pending | Where-Object { $_ -ne $name })
        }
    }
    if ($pending.Count -gt 0) { Start-Sleep -Seconds 20 }
}
foreach ($name in $pending) {
    Add-Content $fleetCsv ("$runId,$name,False,{0},{1:N2}" -f (Get-Date).ToUniversalTime().ToString("o"), $clock.Elapsed.TotalMinutes)
}
if ($pending.Count -gt 0) { throw "Not compliant after $ReadyTimeoutMinutes min: $($pending -join ', ')" }
Write-Host "All $($names.Count) servers compliant."

# 2. Drift trials
$inject = @(Get-Content $injectPath)
for ($t = 1; $t -le $Trials; $t++) {
    $name = $names[($t - 1) % $names.Count]
    $id = $servers.$name.instance_id
    Write-Host "`n=== Drift trial $t of $Trials on $name ==="
    try {
        $raw = Invoke-OnServer $id $inject 300
        $r = ($raw -split "`n" | Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1) | ConvertFrom-Json
        Write-Host ("  detected after {0} s, fixed after {1} s, restored={2}" -f $r.detect_s, $r.fix_s, $r.restored)
        Add-Content $driftCsv ("$runId,$t,$name,{0},{1},{2},{3},`"{4}`"" -f $r.injected_utc, $r.detect_s, $r.fix_s, $r.restored, $r.resources)
    }
    catch {
        $msg = $_.Exception.Message -replace "[\r\n,]+", " "
        Write-Host "  trial failed: $msg"
        Add-Content $driftCsv "$runId,$t,$name,,,,False,`"error: $msg`""
    }
    Start-Sleep -Seconds 15
}

Write-Host "`nDone. Results: $driftCsv and $fleetCsv"
Write-Host "Remember: terraform destroy in infra/terraform/site when finished."
