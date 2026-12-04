<#
.SYNOPSIS
  Automated BL-01 benchmark: builds the Windows server with Terraform, waits until all
  10 baseline controls pass (checked through AWS Systems Manager), records the time,
  then destroys the server.

.DESCRIPTION
  Timing matches the manual runbook:
    - Clock starts when the build starts (the manual clock starts at the IP check;
      Terraform's first action is the same IP check).
    - Clock stops when all 10 verification checks pass.
    - Destroying the server afterwards is not timed (cleanup is out of scope on both sides).

.EXAMPLE
  .\run-bl01.ps1 -Runs 10
#>
param(
    [int]$Runs = 1,
    [int]$TimeoutMinutes = 25,
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)

$ErrorActionPreference = "Stop"
$root       = Resolve-Path "$PSScriptRoot\..\.."
$tfDir      = Join-Path $root "infra\terraform\bl01-windows-server"
$verifyPath = Join-Path $root "infra\windows\verify-baseline.ps1"
$outDir     = Join-Path $PSScriptRoot "results"
$csvPath    = Join-Path $outDir "bl01-automated.csv"
$rawDir     = Join-Path $outDir "raw"
$aws        = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$terraform  = (Get-Command terraform -ErrorAction SilentlyContinue).Source
if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }

New-Item -ItemType Directory -Force -Path $outDir, $rawDir | Out-Null
if (-not (Test-Path $csvPath)) {
    "run_id,run,started_utc,success,wall_clock_min,apply_min,verify_min,verify_attempts,controls_passed,controls_total,operator_steps,instance_type,region,notes" | Set-Content $csvPath
}

function Invoke-Aws([string[]]$Arguments) {
    $out = & $aws @Arguments --profile $AwsProfile --region $Region --output json 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($out | Out-String) }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

# Preflight: valid AWS login
try { $who = Invoke-Aws @("sts", "get-caller-identity"); Write-Host "AWS identity: $($who.Arn)" }
catch { throw "Not logged in to AWS. Run: aws sso login --profile $AwsProfile" }

# One-time setup (not timed)
Push-Location $tfDir
& $terraform init -input=false -no-color | Out-Null
if ($LASTEXITCODE -ne 0) { Pop-Location; throw "terraform init failed" }

# SSM parameters file with the verification script
$paramsFile = Join-Path $env:TEMP "bl01-verify-params.json"
@{ commands = @(Get-Content $verifyPath) } | ConvertTo-Json -Depth 3 | Set-Content -Path $paramsFile -Encoding utf8

$batchId = Get-Date -Format "yyyyMMdd-HHmmss"

for ($run = 1; $run -le $Runs; $run++) {
    $runId = "$batchId-$run"
    $log = Join-Path $rawDir "$runId-terraform.log"
    $startedUtc = (Get-Date).ToUniversalTime().ToString("o")
    Write-Host "`n=== Run $run of $Runs ($runId) ==="

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $success = $false; $notes = ""; $attempts = 0; $applyMin = $null; $verify = $null

    try {
        # Build
        & $terraform apply -auto-approve -input=false -no-color *> $log
        if ($LASTEXITCODE -ne 0) { throw "terraform apply failed (see $log)" }
        $applyMin = [math]::Round($clock.Elapsed.TotalMinutes, 2)
        $instanceId = (& $terraform output -raw instance_id).Trim()
        Write-Host "Instance $instanceId created in $applyMin min. Waiting for baseline checks..."

        # Verify until all controls pass or timeout
        while ($clock.Elapsed.TotalMinutes -lt $TimeoutMinutes) {
            $attempts++
            try {
                $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $instanceId,
                    "--document-name", "AWS-RunPowerShellScript", "--parameters", "file://$paramsFile",
                    "--timeout-seconds", "120")
                $commandId = $cmd.Command.CommandId
                do {
                    Start-Sleep -Seconds 3
                    try { $inv = Invoke-Aws @("ssm", "get-command-invocation", "--command-id", $commandId, "--instance-id", $instanceId) }
                    catch { $inv = @{ Status = "Pending" } }
                } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))

                if ($inv.Status -eq "Success") {
                    $json = ($inv.StandardOutputContent -split "`n" | Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1)
                    $verify = $json | ConvertFrom-Json
                    Write-Host ("  check {0}: {1}/{2} controls passing" -f $attempts, $verify.passed, $verify.total)
                    if ($verify.passed -eq $verify.total) { $success = $true; break }
                }
            }
            catch {
                # Usually: the Systems Manager agent is not registered yet (server still booting)
                Write-Host "  check ${attempts}: server not reachable through Systems Manager yet"
            }
            Start-Sleep -Seconds 10
        }
        $clock.Stop()
        if (-not $success) { $notes = "Timed out after $TimeoutMinutes min" }
    }
    catch {
        $clock.Stop()
        $notes = $_.Exception.Message -replace "[\r\n,]+", " "
    }

    $wallMin = [math]::Round($clock.Elapsed.TotalMinutes, 2)
    $verifyMin = if ($applyMin) { [math]::Round($wallMin - $applyMin, 2) } else { "" }
    if ($verify) { $verify | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $rawDir "$runId-verify.json") }

    $line = @($runId, $run, $startedUtc, $success, $wallMin, $applyMin, $verifyMin, $attempts,
        $(if ($verify) { $verify.passed } else { "" }), $(if ($verify) { $verify.total } else { "" }),
        1, "t3.medium", $Region, "`"$notes`"") -join ","
    Add-Content -Path $csvPath -Value $line
    Write-Host ("Result: success={0}, wall-clock {1} min" -f $success, $wallMin)

    # Cleanup (not timed)
    Write-Host "Destroying..."
    & $terraform destroy -auto-approve -input=false -no-color *>> $log
    if ($LASTEXITCODE -ne 0) { Write-Warning "terraform destroy failed. Check the AWS console for leftover resources. Log: $log" }
}

Pop-Location
Write-Host "`nDone. Results: $csvPath"
