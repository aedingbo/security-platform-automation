<#
Event pipeline benchmark on the AWS security host (the published numbers).
  1. Waits until the host has finished its first boot (Docker installed, stack and integration service started).
  2. Copies event-benchmark.py to the host through Systems Manager (no inbound ports).
  3. For each SQLite write-path setting (-Modes), restarts the integration service in that setting and runs the
     same workload -Runs times: 10,000 unique records + 1,000 duplicates + 1,000 "update" noise messages.
  4. Saves one summary row per run to results/event-benchmark-aws.csv and every record's latency
     (sorted) to results/raw/event-latency-aws-<run>.csv. Puts the service back in wal-bg at the end.
Run after: terraform -chdir=infra/terraform/site apply
See benchmarks/event-latency-investigation.md for why each setting exists.
#>
param(
    [string[]]$Modes = @("default", "wal", "wal-bg"),
    [int]$Runs = 3,
    [int]$Detections = 5000,   # each detection = 2 unique records: 10,000 records per run
    [int]$Rate = 200,          # messages per second
    [int]$WarmupMinutes = 2,
    [string]$Environment = "aws-m7i.large-gp3",   # recorded with every result row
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
    $paramsFile = Join-Path $env:TEMP "event-bench-ssm-params.json"
    $json = @{ commands = $Lines } | ConvertTo-Json -Depth 3
    [IO.File]::WriteAllText($paramsFile, $json, [Text.UTF8Encoding]::new($false))
    $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $script:Id, "--document-name", "AWS-RunShellScript",
        "--parameters", "file://$paramsFile", "--timeout-seconds", "$TimeoutSeconds")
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

function Expand-GzipBase64([string]$Text) {
    $in = [IO.MemoryStream]::new([Convert]::FromBase64String($Text))
    $gz = [IO.Compression.GZipStream]::new($in, [IO.Compression.CompressionMode]::Decompress)
    $reader = [IO.StreamReader]::new($gz)
    return $reader.ReadToEnd()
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
$check = Invoke-OnHost @("curl -sf http://127.0.0.1:8000/health || echo INTEGRATION-DOWN", "docker compose -f /opt/site-security/docker-compose.yml ps --format '{{.Service}} {{.State}}'") 60
Write-Host $check
if ($check -match "INTEGRATION-DOWN") { throw "The integration service is not answering on the host. Check: docker compose logs integration" }

# 2. Copy the benchmark script to the host (compressed, so it fits in one command).
$b64 = Get-GzipBase64 ([IO.File]::ReadAllBytes("$PSScriptRoot\event-benchmark.py"))
$null = Invoke-OnHost @(
    "mkdir -p /opt/bench/results && chmod 777 /opt/bench/results",
    "echo '$b64' | base64 -d | gunzip > /opt/bench/event-benchmark.py",
    "wc -l /opt/bench/event-benchmark.py") 60
Write-Host "Benchmark script copied. Warming up for $WarmupMinutes minutes..."
Start-Sleep -Seconds ($WarmupMinutes * 60)

# 3. Run each mode.
$resultDir = Join-Path $root "benchmarks\automated\results"
$rawDir = Join-Path $resultDir "raw"
New-Item -ItemType Directory -Force -Path $rawDir | Out-Null
$csv = Join-Path $resultDir "event-benchmark-aws.csv"
$rows = @()

function Set-HostMode([string]$Mode) {
    $null = Invoke-OnHost @(
        "cd /opt/site-security",
        "SQLITE_MODE=$Mode docker compose up -d --force-recreate integration 2>&1 | tail -1",
        "for i in `$(seq 60); do curl -sf http://127.0.0.1:8000/health >/dev/null && break; sleep 1; done",
        "docker compose logs integration 2>&1 | grep 'event store ready' | tail -1") 180
}

try {
    foreach ($mode in $Modes) {
        Write-Host "=== Mode $mode ==="
        Set-HostMode $mode
        Start-Sleep -Seconds 5
        for ($r = 1; $r -le $Runs; $r++) {
            $runId = Get-Date -Format "yyyyMMdd-HHmmss"
            Write-Host "--- Run $r of $Runs ($runId)"
            $out = Invoke-OnHost @(
                "docker run --rm --network site-security_default -v site-security_integration-data:/data -v /opt/bench:/bench:ro -v /opt/bench/results:/results site-security-integration python /bench/event-benchmark.py --detections $Detections --rate $Rate --run-id $runId --mode $mode 2>&1 | tail -3") 1800
            $line = ($out -split "`n" | Where-Object { $_ -like "RESULT *" } | Select-Object -First 1)
            if (-not $line) { throw "No RESULT line from run ${runId}: $out" }
            Write-Host "  $line"
            $fields = [ordered]@{ environment = $Environment }
            foreach ($kv in ($line -replace "^RESULT ", "") -split " ") { $k, $v = $kv -split "=", 2; $fields[$k] = $v }
            $row = [pscustomobject]$fields
            $row | Export-Csv $csv -Append -NoTypeInformation
            $rows += $row

            # Every record's latency, sorted, compressed so it fits in one Systems Manager reply.
            $rawOut = Invoke-OnHost @(
                "python3 -c ""import csv,gzip,base64;v=sorted(float(r['latency_ms']) for r in csv.DictReader(open('/opt/bench/results/event-latency-$runId.csv')));print(base64.b64encode(gzip.compress(chr(10).join(f'{x:.2f}' for x in v).encode())).decode())""") 120
            try {
                $values = Expand-GzipBase64 $rawOut.Trim()
                Set-Content (Join-Path $rawDir "event-latency-aws-$runId.csv") ("latency_ms`n" + $values)
            } catch { Write-Warning "Raw latencies for $runId were too large to fetch in one reply; the summary row is saved." }
            if ($r -lt $Runs) { Start-Sleep -Seconds 10 }
        }
    }
} finally {
    if (($Modes -join ",") -ne "wal-bg") { Write-Host "Putting the service back in wal-bg"; Set-HostMode "wal-bg" }
}

# 4. Summary: median of the runs for each mode.
function Get-Median([double[]]$v) { $s = $v | Sort-Object; $n = $s.Count; if ($n % 2) { $s[[int][math]::Floor($n / 2)] } else { ($s[$n / 2 - 1] + $s[$n / 2]) / 2 } }
Write-Host ""
Write-Host "Done. Per mode (median of $Runs runs):"
foreach ($mode in $Modes) {
    $m = @($rows | Where-Object mode -eq $mode)
    if (-not $m) { continue }
    Write-Host ("  {0,-8} delivered {1}% | duplicates dropped {2} | p50 {3} ms | p95 {4} ms | p99 {5} ms | max {6} ms" -f $mode,
        (Get-Median ($m.delivery_pct)), (Get-Median ($m.duplicates_dropped)), (Get-Median ($m.p50_ms)), (Get-Median ($m.p95_ms)),
        (Get-Median ($m.p99_ms)), (Get-Median ($m.max_ms)))
}
Write-Host "  Results: $csv"
