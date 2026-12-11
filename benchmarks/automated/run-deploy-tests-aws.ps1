<#
Deploy and rollback benchmark (step 14, the published numbers). Run from the laptop while the AWS site is up.

  -Pairs x (deploy main, then deploy demo/broken-release), each through the real GitHub Actions deploy workflow
  (OIDC to AWS, release to S3, deploy.sh on the host through Systems Manager, smoke test, automatic rollback).

demo/broken-release has one deliberate bug the unit tests don't cover (GET /events fails). CI passes it;
the deploy's smoke test must catch it and roll back. Every deploy's timings come from the host's
deploy/deploy-log.csv, written by deploy.sh itself. Saves results/deploy-rollback-aws.csv.
Needs: gh (logged in), the site applied (terraform apply), AWS login for the result download.
#>
param(
    [int]$Pairs = 5,
    [string]$Environment = "aws-m7i.large-gp3",
    [string]$AwsProfile = "lab",
    [string]$Region = "us-east-2"
)
$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\..\.."
$aws = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$terraform = (Get-Command terraform -ErrorAction SilentlyContinue).Source
if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }
$repo = "aedingbo/security-platform-automation"

function Invoke-Aws([string[]]$Arguments) {
    $out = & $aws @Arguments --profile $AwsProfile --region $Region --output json 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($out | Out-String) }
    return ($out | Out-String | ConvertFrom-Json)
}
function Invoke-OnHost([string[]]$Lines, [int]$TimeoutSeconds = 120) {
    $paramsFile = Join-Path $env:TEMP "deploy-tests-ssm-params.json"
    [IO.File]::WriteAllText($paramsFile, (@{ commands = $Lines; executionTimeout = @("$TimeoutSeconds") } | ConvertTo-Json -Depth 3), [Text.UTF8Encoding]::new($false))
    $cmd = Invoke-Aws @("ssm", "send-command", "--instance-ids", $script:Id, "--document-name", "AWS-RunShellScript", "--parameters", "file://$paramsFile")
    do {
        Start-Sleep -Seconds 4
        try { $inv = Invoke-Aws @("ssm", "get-command-invocation", "--command-id", $cmd.Command.CommandId, "--instance-id", $script:Id) } catch { $inv = @{ Status = "Pending" } }
    } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))
    if ($inv.Status -ne "Success") { throw "Command $($inv.Status): $($inv.StandardErrorContent)" }
    return $inv.StandardOutputContent
}
function Get-Median([double[]]$v) { $s = $v | Sort-Object; $n = $s.Count; if ($n % 2) { $s[[int][math]::Floor($n / 2)] } else { ($s[$n / 2 - 1] + $s[$n / 2]) / 2 } }

$host_ = & $terraform "-chdir=$root\infra\terraform\site" output -json security_host | Out-String | ConvertFrom-Json
if (-not $host_.instance_id) { throw "Security host not found. Run terraform apply in infra/terraform/site first." }
$script:Id = $host_.instance_id
$ready = (Invoke-OnHost @("test -f /opt/site-security/READY && echo READY || echo BOOTING")).Trim()
if ($ready -ne "READY") { throw "The host has not finished booting yet." }

git -C $root fetch -q origin main demo/broken-release
$versions = @{ (git -C $root rev-parse --short=12 origin/main) = "main"; (git -C $root rev-parse --short=12 origin/demo/broken-release) = "demo/broken-release" }
$startLines = [int](Invoke-OnHost @("test -f /opt/site-security/deploy/deploy-log.csv && wc -l < /opt/site-security/deploy/deploy-log.csv || echo 0")).Trim()

$runs = @()
for ($p = 1; $p -le $Pairs; $p++) {
    foreach ($ref in "main", "demo/broken-release") {
        $before = (gh run list --repo $repo --workflow deploy.yml --limit 1 --json databaseId | ConvertFrom-Json).databaseId
        # GitHub's dispatch API sometimes answers HTTP 500; retry a few times before giving up.
        for ($try = 1; $try -le 4; $try++) {
            gh workflow run deploy.yml --repo $repo -f "ref=$ref" 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { break }
            if ($try -eq 4) { throw "Could not start the deploy workflow for $ref after 4 tries." }
            Start-Sleep -Seconds (10 * $try)
        }
        do { Start-Sleep -Seconds 4; $id = (gh run list --repo $repo --workflow deploy.yml --limit 1 --json databaseId | ConvertFrom-Json).databaseId } while ($id -eq $before)
        gh run watch $id --repo $repo --exit-status --interval 10 *> $null
        $conclusion = (gh run view $id --repo $repo --json conclusion | ConvertFrom-Json).conclusion
        Write-Host ("  pair {0} {1,-20} run {2}: {3}" -f $p, $ref, $id, $conclusion)
        $runs += [pscustomobject]@{ ref = $ref; run_id = $id; conclusion = $conclusion }
    }
}

# Timings from the host's own log (written by deploy.sh), only the lines from this benchmark.
$csv = Invoke-OnHost @("tail -n +$([math]::Max(2, $startLines + 1)) /opt/site-security/deploy/deploy-log.csv")
$header = "time_utc,version,previous,result,smoke_failure,deploy_s,bad_version_live_s"
$rows = @(($header + "`n" + $csv.Trim()) | ConvertFrom-Csv)
$i = 0
$out = foreach ($r in $rows) {
    [pscustomobject]@{ environment = $Environment; time_utc = $r.time_utc; ref = $versions[$r.version]; version = $r.version
        result = $r.result; smoke_failure = $r.smoke_failure; deploy_s = $r.deploy_s; bad_version_live_s = $r.bad_version_live_s
        workflow_run = $runs[$i].run_id; workflow_conclusion = $runs[$i].conclusion }
    $i++
}
$resultFile = Join-Path $root "benchmarks\automated\results\deploy-rollback-aws.csv"
$out | Export-Csv $resultFile -NoTypeInformation -Append

$good = @($out | Where-Object result -eq "deployed")
$bad = @($out | Where-Object result -eq "rolled_back")
$failed = @($out | Where-Object result -eq "rollback_failed")
Write-Host ""
Write-Host ("Deployed: {0}; rolled back: {1}; rollback failed: {2}" -f $good.Count, $bad.Count, $failed.Count)
if ($good.Count) { Write-Host ("  Good release live in: median {0:N1} s (start of deploy to smoke test passed)" -f (Get-Median @($good | ForEach-Object { [double]$_.deploy_s }))) }
if ($bad.Count) {
    $live = @($bad | ForEach-Object { [double]$_.bad_version_live_s })
    Write-Host ("  Bad release live before automatic rollback: median {0:N1} s, max {1:N1} s" -f (Get-Median $live), ($live | Measure-Object -Maximum).Maximum)
}
Write-Host "  Results: $resultFile"
