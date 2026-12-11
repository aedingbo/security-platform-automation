<#
Self-healing benchmark on the AWS security host (step 12, the published numbers):
  1. Waits until the host has finished its first boot (stack, remediator and executor started).
  2. Copies self-healing-test.py to the host through Systems Manager (no inbound ports).
  3. Runs it: -DeviceTrials x (crash + hang + silent device) and -ServiceTrials x (one service frozen),
     timing alert and recovery, and whether the remediator or a human fixed each incident.
  4. Saves results/self-healing-aws.csv (one row per incident) and the raw output.
Run after: terraform -chdir=infra/terraform/site apply
#>
param(
    [int]$DeviceTrials = 10,
    [int]$ServiceTrials = 8,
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
    $paramsFile = Join-Path $env:TEMP "healing-tests-ssm-params.json"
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
if ($check -notmatch "remediator running" -or $check -notmatch "executor running") { throw "The remediator or executor is not running on the host. Check: docker compose logs remediator executor" }

# 2. Copy the test script.
$b64 = Get-GzipBase64 ([IO.File]::ReadAllBytes("$PSScriptRoot\self-healing-test.py"))
$null = Invoke-OnHost @("mkdir -p /opt/bench/results && chmod 777 /opt/bench/results",
    "echo '$b64' | base64 -d | gunzip > /opt/bench/self-healing-test.py") 60
Write-Host "Test script copied. Warming up for $WarmupMinutes minutes..."
Start-Sleep -Seconds ($WarmupMinutes * 60)

$runId = Get-Date -Format "yyyyMMdd-HHmmss"
$resultDir = Join-Path $root "benchmarks\automated\results"
$rawDir = Join-Path $resultDir "raw"
New-Item -ItemType Directory -Force -Path $rawDir | Out-Null
$docker = "docker run --rm --network site-security_default --env-file /opt/site-security/.env -v /opt/bench:/bench:ro -v /opt/bench/results:/results"

# 3. Run the benchmark (about 2.5 minutes per trial).
$minutes = [math]::Ceiling(($DeviceTrials + $ServiceTrials) * 2.5 + 5)
Write-Host "Running the self-healing benchmark (about $minutes minutes)..."
$docker = "docker run --rm --user root --network site-security_default --env-file /opt/site-security/.env -v /var/run/docker.sock:/var/run/docker.sock -v /opt/bench:/bench:ro -v /opt/bench/results:/results"
$out = Invoke-OnHost @("$docker site-security-integration python /bench/self-healing-test.py --device-trials $DeviceTrials --service-trials $ServiceTrials --run-id $runId --environment $Environment 2>&1 | tail -80") ($minutes * 60 + 1800)
$out -split "`n" | Where-Object { $_ -match "^(DEVICE|SERVICE|RESULT)" } | ForEach-Object { Write-Host "  $_" }
$result = ($out -split "`n" | Where-Object { $_ -like "RESULT *" } | Select-Object -First 1)
if (-not $result) { throw "No RESULT from the self-healing benchmark: $out" }
$out | Set-Content (Join-Path $rawDir "self-healing-aws-$runId.log")
$csvText = Invoke-OnHost @("cat /opt/bench/results/self-healing-$runId.csv") 60
$csvText | Set-Content (Join-Path $rawDir "self-healing-aws-$runId.csv")
$rows = $csvText | ConvertFrom-Csv
$rows | Export-Csv (Join-Path $resultDir "self-healing-aws.csv") -Append -NoTypeInformation
$actions = Invoke-OnHost @("docker exec site-security-remediator-1 cat /data/actions.jsonl") 60
$actions | Set-Content (Join-Path $rawDir "self-healing-actions-aws-$runId.jsonl")

# 4. Summary.
$auto = @($rows | Where-Object { $_.fixed_by -eq "remediator" })
Write-Host ""
Write-Host "Done. Run $runId"
Write-Host ("  Fixed automatically: {0} of {1} incidents; human interventions: {2}" -f $auto.Count, $rows.Count, ($rows.Count - $auto.Count))
foreach ($kind in "device", "service") {
    $rec = @($auto | Where-Object { $_.kind -eq $kind } | ForEach-Object { [double]$_.recovered_s })
    if ($rec.Count) { Write-Host ("  {0,-7} recovery (failure to healthy): median {1:N1} s, max {2:N1} s ({3} incidents)" -f $kind, (Get-Median $rec), ($rec | Measure-Object -Maximum).Maximum, $rec.Count) }
}
Write-Host "  $($result -replace '^RESULT ', '')"
Write-Host "  Results: $resultDir"