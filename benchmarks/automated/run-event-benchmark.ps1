<#
.SYNOPSIS
  Event pipeline benchmark: unique security records (plus duplicates and noise) through
  MQTT -> integration service -> SQLite. Measures delivery success and publish-to-stored latency.

.DESCRIPTION
  Runs event-benchmark.py in a throwaway container built from the integration service image,
  on the stack's Docker network, reading the service's database volume. The local stack must be running
  (docker compose up -d in stack/).

  -Modes runs the same workload against each SQLite write-path setting (see services/integration/app/store.py),
  restarting the service in that mode first. Used for the latency investigation:
      .\run-event-benchmark.ps1 -Modes default,wal,wal-bg -Runs 3
  The service is always put back in "wal-bg" (production) at the end.

  Results: benchmarks/automated/results/event-benchmark.csv (one summary row per run)
           benchmarks/automated/results/raw/event-latency-<run>.csv (one row per record)
#>
param(
    [int]$Detections = 5000,          # each detection = 2 unique records ("new" + "end"): 10,000 records
    [int]$Rate = 200,                 # messages per second
    [int]$Runs = 1,                   # runs per mode
    [string[]]$Modes = @("wal-bg")
)
$ErrorActionPreference = "Stop"
$repo = Resolve-Path "$PSScriptRoot\..\.."
$stack = Join-Path $repo "stack"
$results = Join-Path $PSScriptRoot "results"
$raw = Join-Path $results "raw"
New-Item -ItemType Directory -Force $raw | Out-Null

function Start-Integration([string]$mode) {
    $env:SQLITE_MODE = $mode
    Push-Location $stack
    try {
        docker compose up -d --build --force-recreate integration 2>&1 | Out-Null
        $health = $null
        for ($i = 0; $i -lt 30 -and -not $health; $i++) {
            # 127.0.0.1, not localhost: Windows tries IPv6 (::1) first, and the stack listens on IPv4 only.
            try { $health = Invoke-RestMethod http://127.0.0.1:8000/health -TimeoutSec 5 } catch { Start-Sleep 1 }
        }
        if (-not $health) { throw "Integration service is not answering on http://127.0.0.1:8000/health" }
    } finally { Pop-Location }
}

try {
    foreach ($mode in $Modes) {
        Write-Host "=== Mode $mode ==="
        Start-Integration $mode
        Start-Sleep 5   # let the service settle before measuring
        for ($r = 1; $r -le $Runs; $r++) {
            $runId = Get-Date -Format "yyyyMMdd-HHmmss"
            Write-Host "--- Run $r of $Runs ($runId)"
            docker run --rm `
                --network site-security_default `
                -v site-security_integration-data:/data `
                -v "${PSScriptRoot}:/bench:ro" `
                -v "${results}:/results" `
                site-security-integration `
                python /bench/event-benchmark.py --detections $Detections --rate $Rate --run-id $runId --mode $mode
            if ($LASTEXITCODE -ne 0) { throw "Benchmark run $runId failed" }
            Move-Item (Join-Path $results "event-latency-$runId.csv") $raw -Force
            if ($r -lt $Runs) { Start-Sleep 10 }
        }
    }
} finally {
    if (($Modes -join ",") -ne "wal-bg") {
        Write-Host "Putting the service back in production mode (wal-bg)"
        Start-Integration "wal-bg"
    }
    Remove-Item Env:SQLITE_MODE -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "All runs:"
Import-Csv (Join-Path $results "event-benchmark.csv") |
    Format-Table run_id, mode, unique_sent, unique_stored, delivery_pct, duplicates_dropped, p50_ms, p95_ms, p99_ms, max_ms -AutoSize
