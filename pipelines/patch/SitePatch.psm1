<#
  SitePatch: the plumbing for the patch pipeline (step 6). Generated.
  The rollout logic that USES these functions is hand-written in Invoke-PatchRollout.ps1.

  Initialize-SitePatch   log in check, read the servers and bucket from Terraform
  Get-SiteRings          the patch order (rings.json): canary first, most critical last
  Install-SitePackage    install one version of a package on one server (through Systems Manager)
  Test-SiteHealth        is the server healthy on the expected version?
  Send-SiteAlert         raise an alert (console + results/patch-alerts.log)

  Every action is logged with a timestamp to benchmarks/automated/results/patch-events.csv,
  which the bad-package test uses to measure detection and rollback times.
#>

$script:Root      = Resolve-Path "$PSScriptRoot\..\.."
$script:Aws       = "C:\Program Files\Amazon\AWSCLIV2\aws.exe"
$script:OutDir    = Join-Path $PSScriptRoot "out"
$script:ResultDir = Join-Path $script:Root "benchmarks\automated\results"
$script:EventsCsv = Join-Path $script:ResultDir "patch-events.csv"
$script:AlertsLog = Join-Path $script:ResultDir "patch-alerts.log"
$script:Ready     = $false
$script:RolloutId = "manual-" + (Get-Date -Format "yyyyMMdd-HHmmss")
$script:Choco     = '$env:ProgramData\chocolatey\bin\choco.exe'

function Invoke-SiteAws([string[]]$Arguments, [switch]$Text) {
    $out = & $script:Aws @Arguments --profile $script:AwsProfile --region $script:Region 2>&1
    if ($LASTEXITCODE -ne 0) { throw ($out | Out-String) }
    if ($Text) { return ($out | Out-String).Trim() }
    if ($out) { return ($out | Out-String | ConvertFrom-Json) }
}

function Write-PatchEvent([string]$Server, [string]$EventName, [string]$Version, [bool]$Ok, [double]$Seconds, [string]$Detail) {
    New-Item -ItemType Directory -Force -Path $script:ResultDir | Out-Null
    if (-not (Test-Path $script:EventsCsv)) { "rollout_id,utc,server,event,version,ok,seconds,detail" | Set-Content $script:EventsCsv }
    $clean = ($Detail -replace '[\r\n"]+', ' ').Trim()
    Add-Content $script:EventsCsv ("{0},{1},{2},{3},{4},{5},{6:N1},`"{7}`"" -f $script:RolloutId,
        (Get-Date).ToUniversalTime().ToString("o"), $Server, $EventName, $Version, $Ok, $Seconds, $clean)
}

# Runs PowerShell lines on one server through Systems Manager and returns its output text.
function Invoke-OnSiteServer([string]$Server, [string[]]$Lines, [int]$TimeoutSeconds = 300) {
    $id = $script:Servers.$Server.instance_id
    if (-not $id) { throw "Unknown server '$Server'. Known: $($script:Servers.PSObject.Properties.Name -join ', ')" }
    $paramsFile = Join-Path $env:TEMP "sitepatch-ssm-params.json"
    # UTF-8 without a BOM (Windows PowerShell 5.1's -Encoding utf8 adds one, and the AWS CLI rejects it).
    $json = @{ commands = $Lines } | ConvertTo-Json -Depth 3
    [System.IO.File]::WriteAllText($paramsFile, $json, [System.Text.UTF8Encoding]::new($false))
    $cmd = Invoke-SiteAws @("ssm", "send-command", "--instance-ids", $id, "--document-name", "AWS-RunPowerShellScript",
        "--parameters", "file://$paramsFile", "--timeout-seconds", "$TimeoutSeconds", "--output", "json")
    do {
        Start-Sleep -Seconds 2
        try { $inv = Invoke-SiteAws @("ssm", "get-command-invocation", "--command-id", $cmd.Command.CommandId, "--instance-id", $id, "--output", "json") }
        catch { $inv = @{ Status = "Pending" } }
    } while ($inv.Status -in @("Pending", "InProgress", "Delayed"))
    if ($inv.Status -ne "Success") { throw "Command $($inv.Status) on ${Server}: $($inv.StandardErrorContent)" }
    return $inv.StandardOutputContent
}

function Initialize-SitePatch {
    param([string]$AwsProfile = "lab", [string]$Region = "us-east-2", [switch]$Force)
    if ($script:Ready -and -not $Force) { return }
    $script:AwsProfile = $AwsProfile
    $script:Region = $Region
    try { $null = Invoke-SiteAws @("sts", "get-caller-identity", "--output", "json") }
    catch { throw "Not logged in to AWS. Run: aws sso login --profile $AwsProfile" }

    $terraform = (Get-Command terraform -ErrorAction SilentlyContinue).Source
    if (-not $terraform) { $terraform = "C:\Program Files\Terraform\terraform.exe" }
    Push-Location (Join-Path $script:Root "infra\terraform\site")
    try {
        $script:Servers = (& $terraform output -json windows_servers | Out-String | ConvertFrom-Json)
        $script:Bucket  = (& $terraform output -raw packages_bucket)
    }
    finally { Pop-Location }
    if (-not $script:Servers -or -not $script:Bucket) { throw "Site not found. Run terraform apply in infra/terraform/site first." }
    $script:Ready = $true
}

# Labels every event that follows, so one rollout's events can be found later.
function Set-SitePatchRolloutId([string]$Id) { $script:RolloutId = $Id }

function Get-SiteServers { Initialize-SitePatch; return @($script:Servers.PSObject.Properties.Name | Sort-Object) }

function Get-SiteRings {
    $rings = Get-Content (Join-Path $PSScriptRoot "rings.json") -Raw | ConvertFrom-Json
    return @($rings | ForEach-Object { [pscustomobject]@{ Name = $_.name; Servers = @($_.servers) } })
}

function Install-SitePackage {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Version,
        [string]$Package = "siteagent"
    )
    Initialize-SitePatch
    $file = "$Package.$Version.nupkg"
    $hashFile = Join-Path $script:OutDir "$file.sha256"
    if (-not (Test-Path $hashFile)) { throw "No $file in pipelines/patch/out. Run build-package.ps1 -Version $Version -Upload first." }
    $sha = (Get-Content $hashFile -Raw).Trim()

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # A link to this one package that stops working after 15 minutes. The server needs no AWS permissions.
        $url = Invoke-SiteAws @("s3", "presign", "s3://$($script:Bucket)/$Package/$file", "--expires-in", "900") -Text
        $lines = @(
            '$ErrorActionPreference = "Stop"'
            '[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12'
            '$feed = "C:\ProgramData\SiteFeed"'
            'New-Item -ItemType Directory -Force -Path $feed | Out-Null'
            "Get-ChildItem `$feed -Filter '$Package.*.nupkg' | Remove-Item -Force"
            "`$file = Join-Path `$feed '$file'"
            "Invoke-WebRequest -UseBasicParsing -Uri '$url' -OutFile `$file"
            # Supply-chain check: refuse a package whose fingerprint doesn't match what the pipeline built.
            "if ((Get-FileHash `$file -Algorithm SHA256).Hash -ne '$sha') { Remove-Item `$file; throw 'Package hash mismatch: refusing to install' }"
            "& `"$($script:Choco)`" upgrade $Package --version $Version --source `$feed --allow-downgrade --yes --no-progress --limit-output"
            'if ($LASTEXITCODE -ne 0) { throw "choco exited with code $LASTEXITCODE" }'
            "'INSTALLED $Package $Version'"
        )
        $null = Invoke-OnSiteServer $Server $lines 600
        $result = [pscustomobject]@{ Server = $Server; Version = $Version; Succeeded = $true; Seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1); Error = $null }
    }
    catch {
        $result = [pscustomobject]@{ Server = $Server; Version = $Version; Succeeded = $false; Seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1); Error = $_.Exception.Message.Trim() }
    }
    Write-PatchEvent $Server "install" $Version $result.Succeeded $result.Seconds $result.Error
    Write-Host ("  [{0}] install {1} {2}: {3} ({4} s)" -f $Server, $Package, $Version, $(if ($result.Succeeded) { "ok" } else { "FAILED $($result.Error)" }), $result.Seconds)
    return $result
}

function Test-SiteHealth {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Version,
        [string]$Package = "siteagent",
        [int]$WaitSeconds = 30
    )
    Initialize-SitePatch
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    # Runs ON the server. Three checks:
    #   1. Chocolatey says the expected version is installed
    #   2. The agent is alive on that version (heartbeat newer than 15 s), waiting up to $WaitSeconds for it
    #   3. DSC still reports the server compliant with the security baseline
    $remote = @'
$expected = "__VERSION__"
$installed = (& "$env:ProgramData\chocolatey\bin\choco.exe" list __PACKAGE__ --exact --limit-output) | Where-Object { $_ -like "__PACKAGE__|*" }
$installed = if ($installed) { ($installed -split "\|")[1] } else { "none" }
$deadline = (Get-Date).AddSeconds(__WAIT__)
$alive = $false; $beat = "no heartbeat"
do {
    try {
        $hb  = Get-Content "C:\ProgramData\SiteAgent\heartbeat.json" -Raw -ErrorAction Stop | ConvertFrom-Json
        $age = ((Get-Date).ToUniversalTime() - ([datetime]$hb.utc).ToUniversalTime()).TotalSeconds
        $beat = "version $($hb.version), $([int]$age) s old"
        if ($hb.version -eq $expected -and $age -le 15) { $alive = $true }
    } catch { }
    if (-not $alive) { Start-Sleep -Seconds 3 }
} while (-not $alive -and (Get-Date) -lt $deadline)
$dsc = "busy"
for ($i = 0; $i -lt 3 -and $dsc -eq "busy"; $i++) {
    try { $dsc = if (Test-DscConfiguration -ErrorAction Stop) { "compliant" } else { "drifted" } } catch { Start-Sleep -Seconds 5 }
}
@{ installed = $installed; heartbeat = $beat; alive = $alive; dsc = $dsc } | ConvertTo-Json -Compress
'@
    $remote = $remote.Replace("__VERSION__", $Version).Replace("__PACKAGE__", $Package).Replace("__WAIT__", "$WaitSeconds")
    try {
        $raw = Invoke-OnSiteServer $Server ($remote -split "`r?`n") 180
        $r = ($raw -split "`n" | Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1) | ConvertFrom-Json
        $problems = @()
        if ($r.installed -ne $Version) { $problems += "installed version is $($r.installed), expected $Version" }
        if (-not $r.alive)            { $problems += "agent not running on $Version ($($r.heartbeat))" }
        if ($r.dsc -eq "drifted")     { $problems += "security baseline drifted" }   # "busy" = DSC mid-check; not a failure
        $healthy = ($problems.Count -eq 0)
        $reason = if ($healthy) { "ok: $($r.heartbeat), dsc $($r.dsc)" } else { $problems -join "; " }
    }
    catch {
        $healthy = $false
        $reason = "health check could not run: $($_.Exception.Message.Trim())"
    }
    $seconds = [math]::Round($clock.Elapsed.TotalSeconds, 1)
    Write-PatchEvent $Server "health" $Version $healthy $seconds $reason
    Write-Host ("  [{0}] health on {1}: {2} - {3}" -f $Server, $Version, $(if ($healthy) { "HEALTHY" } else { "UNHEALTHY" }), $reason)
    return [pscustomobject]@{ Server = $Server; Version = $Version; Healthy = $healthy; Reason = $reason; Seconds = $seconds }
}

function Send-SiteAlert {
    param([Parameter(Mandatory)][string]$Message, [string]$Server = "", [string]$Version = "")
    New-Item -ItemType Directory -Force -Path $script:ResultDir | Out-Null
    $alert = [ordered]@{ utc = (Get-Date).ToUniversalTime().ToString("o"); rollout_id = $script:RolloutId; server = $Server; version = $Version; message = $Message }
    Add-Content $script:AlertsLog ($alert | ConvertTo-Json -Compress)
    Write-PatchEvent $Server "alert" $Version $false 0 $Message
    Write-Warning "ALERT: $Message"
}

Export-ModuleMember -Function Initialize-SitePatch, Set-SitePatchRolloutId, Get-SiteServers, Get-SiteRings,
    Install-SitePackage, Test-SiteHealth, Send-SiteAlert, Invoke-OnSiteServer
