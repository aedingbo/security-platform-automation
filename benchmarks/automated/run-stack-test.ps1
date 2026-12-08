<#
Step 7 test: the security stack on the AWS Linux host.
  1. Waits until the host has finished its first boot (Docker installed, stack started).
  2. Waits for the cameras to warm up, then runs stack-test.sh on the host through Systems Manager:
     health check + camera outage trials (time to alert, time to clear).
  3. Saves results to benchmarks/automated/results/stack-alerts.csv and prints the medians.
Run after: terraform -chdir=infra/terraform/site apply
#>
param(
    [int]$Trials = 10,
    [int]$WarmupMinutes = 5,
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)
$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\..\.."
$aws = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$terraform = (Get-Command terraform -ErrorAction SilentlyContinue).Source
if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }

function Invoke-Aws([string[]]$Arguments) {
    $out = & $aws @Arguments --profile $AwsProfile --region $Region --output json 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($out | Out-String) }
    return ($out | Out-String | ConvertFrom-Json)
}

# Runs shell lines on the host as root and returns the output text.
function Invoke-OnHost([string[]]$Lines, [int]$TimeoutSeconds = 300) {
    $paramsFile = Join-Path $env:TEMP "stack-test-ssm-params.json"
    $json = @{ commands = $Lines } | ConvertTo-Json -Depth 3
    [IO.File]::WriteAllText($paramsFile, $json, [Text.UTF8Encoding]::new($false))
    $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $script:Id, "--document-name", "AWS-RunShellScript",
        "--parameters", "file://$paramsFile", "--timeout-seconds", "$TimeoutSeconds")
    do {
        Start-Sleep -Seconds 5
        try { $inv = Invoke-Aws @("ssm", "get-command-invocation", "--command-id", $cmd.Command.CommandId, "--instance-id", $script:Id) }
        catch { $inv = @{ Status = "Pending" } }
    } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))
    if ($inv.Status -ne "Success") { throw "Command $($inv.Status): $($inv.StandardErrorContent)" }
    return $inv.StandardOutputContent
}

try { $null = Invoke-Aws @("sts", "get-caller-identity") } catch { throw "Not logged in to AWS. Run: aws sso login --profile $AwsProfile" }
$host_ = & $terraform "-chdir=$root\infra\terraform\site" output -json security_host | Out-String | ConvertFrom-Json
if (-not $host_.instance_id) { throw "Security host not found. Run terraform apply in infra/terraform/site first." }
$script:Id = $host_.instance_id
Write-Host "Security host: $script:Id"

# 1. Wait for first boot to finish.
$start = Get-Date
Write-Host "Waiting for the host to finish its first boot..."
while ($true) {
    try { $r = Invoke-OnHost @("test -f /opt/site-security/READY && echo READY || echo BOOTING") 60 } catch { $r = "NOT-REGISTERED" }
    $r = "$r".Trim()
    Write-Host ("  {0,5:N0} s  {1}" -f ((Get-Date) - $start).TotalSeconds, $r)
    if ($r -eq "READY") { break }
    if (((Get-Date) - $start).TotalMinutes -gt 30) { throw "Host not ready after 30 minutes." }
    Start-Sleep -Seconds 20
}
$bootMinutes = ((Get-Date) - $start).TotalMinutes
Write-Host ("Stack started {0:N1} min after the test began." -f $bootMinutes)

# 2. Warm up (cameras calibrate, Frigate sees people, recordings build up), then run the trials.
Write-Host "Warming up for $WarmupMinutes minutes..."
Start-Sleep -Seconds ($WarmupMinutes * 60)
Write-Host "Running $Trials camera outage trials on the host (about 2.5 minutes each)..."
$script = (Get-Content "$PSScriptRoot\stack-test.sh" -Raw) -replace "__TRIALS__", "$Trials"
$lines = $script -split "`r?`n"
$out = Invoke-OnHost $lines ($Trials * 400 + 300)
$out -split "`n" | Where-Object { $_ -match "^(HEALTH|TRIAL)" } | ForEach-Object { Write-Host "  $_" }

# 3. Save and summarize.
$runId = Get-Date -Format "yyyyMMdd-HHmmss"
$resultDir = Join-Path $root "benchmarks\automated\results"
New-Item -ItemType Directory -Force -Path $resultDir | Out-Null
$csv = Join-Path $resultDir "stack-alerts.csv"
if (-not (Test-Path $csv)) { "run_id,trial,detect_s,clear_s" | Set-Content $csv }
$rows = foreach ($m in [regex]::Matches($out, "TRIAL (\d+) detect_s=(\S+) clear_s=(\S+)")) {
    $row = [pscustomobject]@{ Trial = [int]$m.Groups[1].Value; Detect = $m.Groups[2].Value; Clear = $m.Groups[3].Value }
    Add-Content $csv ("{0},{1},{2},{3}" -f $runId, $row.Trial, $row.Detect, $row.Clear)
    $row
}
$health = [regex]::Match($out, "HEALTH .*").Value
Add-Content (Join-Path $resultDir "stack-health.log") "$runId boot_min=$([math]::Round($bootMinutes,1)) $health"

function Get-Median([double[]]$v) { $s = $v | Sort-Object; $n = $s.Count; if ($n % 2) { $s[[int][math]::Floor($n / 2)] } else { ($s[$n / 2 - 1] + $s[$n / 2]) / 2 } }
$okDetect = @($rows | Where-Object { $_.Detect -ne "timeout" } | ForEach-Object { [double]$_.Detect })
$okClear  = @($rows | Where-Object { $_.Clear -ne "timeout" } | ForEach-Object { [double]$_.Clear })
Write-Host ""
Write-Host "Done. Run $runId"
Write-Host "  $health"
Write-Host ("  Outage alerted: {0}/{1} trials; median {2:N1} s (min {3:N1}, max {4:N1}); includes the 60 s confirmation window" -f $okDetect.Count, $rows.Count, (Get-Median $okDetect), ($okDetect | Measure-Object -Minimum).Minimum, ($okDetect | Measure-Object -Maximum).Maximum)
Write-Host ("  Alerts cleared after recovery: {0}/{1} trials; median {2:N1} s" -f $okClear.Count, $rows.Count, (Get-Median $okClear))
Write-Host "  Results: $csv"
