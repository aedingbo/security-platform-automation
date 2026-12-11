<#
Device outage benchmark on the AWS security host (step 11, the published numbers):
  1. Waits until the host has finished its first boot (stack, integration service and IoT simulator started).
  2. Copies device-outage-test.py to the host through Systems Manager (no inbound ports).
  3. Runs it: a quiet period with all 100 devices online, -Trials x (crash + hang + silent device), then
     one mass outage. Times detection, alert and recovery for each broken device.
  4. Saves results/device-outage-aws.csv (one row per broken device) and the raw output.
Run after: terraform -chdir=infra/terraform/site apply
#>
param(
    [int]$Trials = 10,
    [int]$SoakSeconds = 300,
    [int]$WarmupMinutes = 3,
    [string]$Environment = "aws-m7i.large-gp3",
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
    $paramsFile = Join-Path $env:TEMP "device-tests-ssm-params.json"
    $json = @{ commands = $Lines; executionTimeout = @("$TimeoutSeconds") } | ConvertTo-Json -Depth 3
    [IO.File]::WriteAllText($paramsFile, $json, [Text.UTF8Encoding]::new($false))
    $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $script:Id, "--document-name", "AWS-RunShellScript",
        "--parameters", "file://$paramsFile")
    do {
        Start-Sleep -Seconds 5
        try { $inv = Invoke-Aws @("ssm", "get-command-invocation", "--command-id", $cmd.Command.CommandId, "--instance-id", $script:Id) }
        catch { $inv = @{ Status = "Pending" } }
    } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))
    if ($inv.Status -ne "Success") { throw "Command $($inv.Status): $($inv.StandardOutputContent) $($inv.StandardErrorContent)" }
    return $inv.StandardOutputContent
}

function Get-GzipBase64([byte[]]$Bytes) {
    $ms = [IO.MemoryStream]::new()
    $gz = [IO.Compression.GZipStream]::new($ms, [IO.Compression.CompressionLevel]::Optimal)
    $gz.Write($Bytes, 0, $Bytes.Length); $gz.Close()
    return [Convert]::ToBase64String($ms.ToArray())
}

function Get-Median([double[]]$v) { $s = $v | Sort-Object; $n = $s.Count; if ($n % 2) { $s[[int][math]::Floor($n / 2)] } else { ($s[$n / 2 - 1] + $s[$n / 2]) / 2 } }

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
$check = Invoke-OnHost @("curl -sf http://127.0.0.1:8000/health || echo INTEGRATION-DOWN",
    "docker compose -f /opt/site-security/docker-compose.yml ps --format '{{.Service}} {{.State}}'") 60
Write-Host $check
if ($check -match "INTEGRATION-DOWN") { throw "The integration service is not answering on the host. Check: docker compose logs integration" }
if ($check -notmatch "iot-simulator running") { throw "The IoT simulator is not running on the host. Check: docker compose logs iot-simulator" }

# 2. Copy the test script.
$b64 = Get-GzipBase64 ([IO.File]::ReadAllBytes("$PSScriptRoot\device-outage-test.py"))
$null = Invoke-OnHost @("mkdir -p /opt/bench/results && chmod 777 /opt/bench/results",
    "echo '$b64' | base64 -d | gunzip > /opt/bench/device-outage-test.py") 60
Write-Host "Test script copied. Warming up for $WarmupMinutes minutes..."
Start-Sleep -Seconds ($WarmupMinutes * 60)

$runId = Get-Date -Format "yyyyMMdd-HHmmss"
$resultDir = Join-Path $root "benchmarks\automated\results"
$rawDir = Join-Path $resultDir "raw"
New-Item -ItemType Directory -Force -Path $rawDir | Out-Null
$docker = "docker run --rm --network site-security_default --env-file /opt/site-security/.env -v /opt/bench:/bench:ro -v /opt/bench/results:/results"

# 3. Run the benchmark (quiet period + about 3 minutes per trial + the mass outage).
$minutes = [math]::Ceiling($SoakSeconds / 60 + $Trials * 3 + 5)
Write-Host "Running the device outage benchmark (about $minutes minutes)..."
$out = Invoke-OnHost @("$docker site-security-integration python /bench/device-outage-test.py --trials $Trials --soak-seconds $SoakSeconds --run-id $runId --environment $Environment 2>&1 | tail -60") ($minutes * 60 + 1200)
$out -split "`n" | Where-Object { $_ -match "^(SOAK|TRIAL|MASS|RESULT)" } | ForEach-Object { Write-Host "  $_" }
$result = ($out -split "`n" | Where-Object { $_ -like "RESULT *" } | Select-Object -First 1)
if (-not $result) { throw "No RESULT from the device outage benchmark: $out" }
$out | Set-Content (Join-Path $rawDir "device-outage-aws-$runId.log")

$csvText = Invoke-OnHost @("cat /opt/bench/results/device-outage-$runId.csv") 60
$csvText | Set-Content (Join-Path $rawDir "device-outage-aws-$runId.csv")
$rows = $csvText | ConvertFrom-Csv
$rows | Export-Csv (Join-Path $resultDir "device-outage-aws.csv") -Append -NoTypeInformation

# 4. Summary.
Write-Host ""
Write-Host "Done. Run $runId"
foreach ($mode in "crash", "hang", "silent") {
    $m = @($rows | Where-Object { $_.mode -eq $mode })
    $det = @($m | Where-Object { $_.detect_s } | ForEach-Object { [double]$_.detect_s })
    $alr = @($m | Where-Object { $_.alert_s } | ForEach-Object { [double]$_.alert_s })
    $rec = @($m | Where-Object { $_.recover_s } | ForEach-Object { [double]$_.recover_s })
    if ($det.Count) {
        Write-Host ("  {0,-6} detected {1}/{2}: median {3:N1} s (max {4:N1}); alert median {5:N1} s; recovered median {6:N1} s" -f
            $mode, $det.Count, $m.Count, (Get-Median $det), ($det | Measure-Object -Maximum).Maximum,
            $(if ($alr.Count) { Get-Median $alr } else { [double]::NaN }), $(if ($rec.Count) { Get-Median $rec } else { [double]::NaN }))
    } else { Write-Host "  $mode detected 0/$($m.Count)" }
}
Write-Host "  $($result -replace '^RESULT ', '')"
Write-Host "  Results: $resultDir"
