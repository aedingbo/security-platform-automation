# Verifies the BL-01 Windows security baseline and prints one JSON object.
# The same 10 checks the operator runs by hand in the manual runbook.

$expectedName = "SITE01-WIN01"

function Test-Control($id, $name, [scriptblock]$check) {
    try { $r = & $check; [pscustomobject]@{ id = $id; name = $name; pass = [bool]$r.pass; actual = "$($r.actual)" } }
    catch { [pscustomobject]@{ id = $id; name = $name; pass = $false; actual = "error: $($_.Exception.Message)" } }
}

$results = @(
    Test-Control 1 "Computer name" { $n = hostname; @{ pass = ($n -eq $expectedName); actual = $n } }
    Test-Control 2 "Time zone UTC" { $t = (Get-TimeZone).Id; @{ pass = ($t -eq "UTC"); actual = $t } }
    Test-Control 3 "Firewall all profiles" {
        $p = Get-NetFirewallProfile
        @{ pass = (@($p | Where-Object { -not $_.Enabled }).Count -eq 0); actual = (($p | ForEach-Object { "$($_.Name)=$($_.Enabled)" }) -join ",") }
    }
    Test-Control 4 "SMBv1 disabled" { $s = (Get-SmbServerConfiguration).EnableSMB1Protocol; @{ pass = (-not $s); actual = $s } }
    Test-Control 5 "Min password length 14" {
        $l = (net accounts | Select-String "Minimum password length").ToString().Split(":")[-1].Trim()
        @{ pass = ($l -eq "14"); actual = $l }
    }
    Test-Control 6 "Lockout threshold 5" {
        $l = (net accounts | Select-String "Lockout threshold").ToString().Split(":")[-1].Trim()
        @{ pass = ($l -eq "5"); actual = $l }
    }
    Test-Control 7 "Guest disabled" { $g = (Get-LocalUser -Name Guest).Enabled; @{ pass = (-not $g); actual = $g } }
    Test-Control 8 "Audit logon success and failure" {
        # Match only the indented "Logon" setting line, not the "Logon/Logoff" category heading
        $a = auditpol /get /subcategory:"Logon" | Where-Object { $_ -match '^\s+Logon\s{2,}' } | Select-Object -First 1
        @{ pass = ("$a" -match "Success and Failure"); actual = ("$a" -replace "\s+", " ").Trim() }
    }
    Test-Control 9 "Print Spooler not running" {
        $s = Get-Service -Name Spooler -ErrorAction SilentlyContinue
        if (-not $s) { @{ pass = $true; actual = "not installed" } }
        else { @{ pass = ($s.Status -eq "Stopped" -and $s.StartType -eq "Disabled"); actual = "$($s.Status)/$($s.StartType)" } }
    }
    Test-Control 10 "Defender real-time on" { $d = (Get-MpComputerStatus).RealTimeProtectionEnabled; @{ pass = $d; actual = $d } }
)

[pscustomobject]@{
    computer = $env:COMPUTERNAME
    checked_utc = (Get-Date).ToUniversalTime().ToString("o")
    passed = @($results | Where-Object pass).Count
    total = $results.Count
    controls = $results
} | ConvertTo-Json -Depth 4 -Compress
