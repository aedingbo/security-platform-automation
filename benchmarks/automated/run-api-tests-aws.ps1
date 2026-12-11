<#
Integration service API tests on the AWS security host (the published numbers):
  1. Waits until the host has finished its first boot (files from S3, stack and integration service started).
  2. Copies security-test.py and onboarding-test.py to the host through Systems Manager (no inbound ports).
  3. Security test suite: unauthorized requests rejected (metric 11), positive controls, audit coverage.
  4. Onboarding: -Trials x (reset parking_lot, log in as operator, one POST /cameras), each step timed.
  5. Saves results/security-tests-aws.csv, results/onboarding-aws.csv and the per-case/per-trial raw files.
Run after: terraform -chdir=infra/terraform/site apply
#>
param(
    [int]$Trials = 10,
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
    $paramsFile = Join-Path $env:TEMP "api-tests-ssm-params.json"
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

# 2. Copy the test scripts.
$lines = @("mkdir -p /opt/bench/results && chmod 777 /opt/bench/results")
foreach ($f in "security-test.py", "onboarding-test.py") {
    $b64 = Get-GzipBase64 ([IO.File]::ReadAllBytes("$PSScriptRoot\$f"))
    $lines += "echo '$b64' | base64 -d | gunzip > /opt/bench/$f"
}
$null = Invoke-OnHost $lines 60
Write-Host "Test scripts copied. Warming up for $WarmupMinutes minutes..."
Start-Sleep -Seconds ($WarmupMinutes * 60)

$runId = Get-Date -Format "yyyyMMdd-HHmmss"
$resultDir = Join-Path $root "benchmarks\automated\results"
$rawDir = Join-Path $resultDir "raw"
New-Item -ItemType Directory -Force -Path $rawDir | Out-Null
$docker = "docker run --rm --network site-security_default --env-file /opt/site-security/.env -v /opt/bench:/bench:ro -v /opt/bench/results:/results"

# 3. Security test suite.
Write-Host "Running the security test suite..."
$out = Invoke-OnHost @("$docker site-security-integration python /bench/security-test.py --run-id $runId 2>&1 | tail -40") 600
$out -split "`n" | Where-Object { $_ -match "^(RESULT|FAIL)" } | ForEach-Object { Write-Host "  $_" }
$sec = ($out -split "`n" | Where-Object { $_ -like "RESULT *" } | Select-Object -First 1)
if (-not $sec) { throw "No RESULT from the security tests: $out" }
$fields = [ordered]@{ environment = $Environment }
foreach ($kv in ($sec -replace "^RESULT ", "") -split " ") { $k, $v = $kv -split "=", 2; $fields[$k] = $v }
[pscustomobject]$fields | Export-Csv (Join-Path $resultDir "security-tests-aws.csv") -Append -NoTypeInformation
Invoke-OnHost @("cat /opt/bench/results/security-test-$runId.csv") 60 | Set-Content (Join-Path $rawDir "security-test-aws-$runId.csv")

# 4. Onboarding trials (each is a Frigate restart for the reset plus one for the onboarding).
Write-Host "Running $Trials onboarding trials (about 2 to 3 minutes each)..."
$out = Invoke-OnHost @("$docker -v /opt/site-security/inventory:/inventory site-security-integration python /bench/onboarding-test.py --trials $Trials --run-id $runId --environment $Environment 2>&1 | tail -30") ($Trials * 600 + 600)
$out -split "`n" | Where-Object { $_ -match "^(TRIAL|DONE)" } | ForEach-Object { Write-Host "  $_" }
$csvText = Invoke-OnHost @("cat /opt/bench/results/onboarding-$runId.csv") 60
$csvText | Set-Content (Join-Path $rawDir "onboarding-aws-$runId.csv")
$rows = $csvText | ConvertFrom-Csv
$summary = Join-Path $resultDir "onboarding-aws.csv"
$rows | Export-Csv $summary -Append -NoTypeInformation

# 5. Summary.
$ok = @($rows | Where-Object { $_.onboarded -eq "True" })
Write-Host ""
Write-Host "Done. Run $runId"
Write-Host "  Security: $($sec -replace '^RESULT ', '')"
if ($ok.Count) {
    $caller = @($ok | ForEach-Object { [double]$_.caller_s })
    Write-Host ("  Onboarding: {0}/{1} succeeded; median {2:N1} s (min {3:N1}, max {4:N1}); 1 API call vs 16 manual steps" -f
        $ok.Count, $rows.Count, (Get-Median $caller), ($caller | Measure-Object -Minimum).Minimum, ($caller | Measure-Object -Maximum).Maximum)
    foreach ($s in "probe_stream", "add_to_frigate", "wait_live", "wait_monitored", "wait_recording", "write_inventory") {
        Write-Host ("    {0,-16} median {1:N2} s" -f $s, (Get-Median @($ok | ForEach-Object { [double]$_.$s })))
    }
} else { Write-Host "  Onboarding: 0/$($rows.Count) succeeded. See $summary" }
Write-Host "  Results: $resultDir"
