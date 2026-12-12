<#
Screenshots for the README (docs/images/), taken with headless Chrome through the DevTools protocol.
No extra installs: PowerShell's own WebSocket client talks to Chrome.

  .\tools\capture-screenshots.ps1                  # portal demo + Grafana from the running local stack
  .\tools\capture-screenshots.ps1 -Only portal
  .\tools\capture-screenshots.ps1 -Only portal -PortalUrl https://aedingbo.github.io/security-platform-automation/

Grafana is signed in with the admin password from stack/.env, sent as a header; it is never printed.
#>
param([string]$Only = "", [string]$OutDir = "", [string]$PortalUrl = "http://127.0.0.1:8000/portal/?demo")
$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\.."
if (-not $OutDir) { $OutDir = Join-Path $root "docs\images" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$chrome = "C:\Program Files\Google\Chrome\Application\chrome.exe"
$profileDir = Join-Path $env:TEMP "shot-profile-$PID"
$port = 9333
$proc = Start-Process $chrome -ArgumentList "--headless=new", "--remote-debugging-port=$port", "--user-data-dir=$profileDir",
    "--hide-scrollbars", "--force-device-scale-factor=1", "about:blank" -PassThru
try {
    $target = $null
    for ($i = 0; $i -lt 40 -and -not $target; $i++) {
        Start-Sleep -Milliseconds 250
        try { $target = (Invoke-RestMethod "http://127.0.0.1:$port/json/list") | Where-Object type -eq "page" | Select-Object -First 1 } catch {}
    }
    $ws = [Net.WebSockets.ClientWebSocket]::new()
    $ws.Options.KeepAliveInterval = [TimeSpan]::Zero
    $ws.ConnectAsync([Uri]$target.webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()
    $script:msgId = 0

    function Send-Cdp([string]$Method, [hashtable]$Params = @{}) {
        $script:msgId++
        $json = @{ id = $script:msgId; method = $Method; params = $Params } | ConvertTo-Json -Depth 8 -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        $ws.SendAsync([ArraySegment[byte]]::new($bytes), "Text", $true, [Threading.CancellationToken]::None).Wait()
        $buffer = [byte[]]::new(1MB)
        while ($true) {
            $ms = [IO.MemoryStream]::new()
            do {
                $r = $ws.ReceiveAsync([ArraySegment[byte]]::new($buffer), [Threading.CancellationToken]::None).Result
                $ms.Write($buffer, 0, $r.Count)
            } while (-not $r.EndOfMessage)
            $msg = [Text.Encoding]::UTF8.GetString($ms.ToArray()) | ConvertFrom-Json -Depth 20
            if ($msg.id -eq $script:msgId) { return $msg.result }
        }
    }
    function Open-Page([string]$Url, [int]$Width = 1440, [int]$Height = 900, [int]$WaitMs = 3000) {
        $null = Send-Cdp "Emulation.setDeviceMetricsOverride" @{ width = $Width; height = $Height; deviceScaleFactor = 1; mobile = $false }
        $null = Send-Cdp "Page.navigate" @{ url = $Url }
        Start-Sleep -Milliseconds $WaitMs
    }
    function Invoke-Js([string]$Code, [int]$WaitMs = 500) {
        $r = Send-Cdp "Runtime.evaluate" @{ expression = $Code; awaitPromise = $true; returnByValue = $true }
        Start-Sleep -Milliseconds $WaitMs
        return $r.result.value
    }
    function Save-Shot([string]$Name, [switch]$FullPage) {
        $p = @{ format = "png" }
        if ($FullPage) {
            $m = Send-Cdp "Page.getLayoutMetrics"
            $p.clip = @{ x = 0; y = 0; width = $m.cssContentSize.width; height = $m.cssContentSize.height; scale = 1 }
            $p.captureBeyondViewport = $true
        }
        $shot = Send-Cdp "Page.captureScreenshot" $p
        [IO.File]::WriteAllBytes((Join-Path $OutDir $Name), [Convert]::FromBase64String($shot.data))
        Write-Host "  saved docs/images/$Name"
    }

    if (-not $Only -or $Only -eq "portal") {
        Write-Host "Portal demo..."
        Open-Page $PortalUrl 1440 900 4000
        $null = Invoke-Js "document.getElementById('tour-skip').click()" 2500   # let the camera clips load
        Save-Shot "portal-overview.png" -FullPage
        # A camera feed cut, captured while the feed is dark (alert not yet fired), with the camera wall and evidence in view.
        $null = Invoke-Js "window.Portal.cutCamera('front_gate'); document.getElementById('panel-cameras').scrollIntoView({block: 'start'}); true" 4000
        Save-Shot "portal-camera-outage.png"
        $null = Invoke-Js "new Promise((r) => { const w = () => window.Portal.isBusy() ? setTimeout(w, 300) : r(true); w(); })" 500
        $null = Invoke-Js "window.scrollTo(0, 0); true" 300
        # Tour stop on the device fleet, with a power cut replayed to the end.
        $null = Invoke-Js "document.getElementById('tour-btn').click()" 600
        $null = Invoke-Js "for (let i = 0; i < 5; i++) document.getElementById('tour-next').click()" 1500
        $null = Invoke-Js "window.Portal.breakDevice('hang').then(() => true)" 1200
        Save-Shot "portal-tour-self-healing.png"
        $null = Invoke-Js "document.getElementById('tour-skip').click(); window.Portal.switchRole('admin'); window.Portal.tamper(); window.Portal.verify().then(() => document.getElementById('panel-audit').scrollIntoView({block: 'center'}))" 1200
        Save-Shot "portal-audit-tamper.png"
    }
    if (-not $Only -or $Only -eq "grafana") {
        Write-Host "Grafana..."
        $secrets = @{}
        Get-Content (Join-Path $root "stack\.env") | ForEach-Object { if ($_ -match '^([A-Z_]+)=(.*)$') { $secrets[$matches[1]] = $matches[2] } }
        $basic = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("admin:$($secrets.GRAFANA_ADMIN_PASSWORD)"))
        $null = Send-Cdp "Network.enable"
        $null = Send-Cdp "Network.setExtraHTTPHeaders" @{ headers = @{ Authorization = "Basic $basic" } }
        Open-Page "http://127.0.0.1:3000/d/site-overview/site-security-overview?orgId=1&from=now-1h&to=now&kiosk" 1600 1250 9000
        Save-Shot "grafana-site-overview.png"
    }
}
finally {
    try { $ws.Dispose() } catch {}
    Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500
    Remove-Item -Recurse -Force $profileDir -ErrorAction SilentlyContinue
}
