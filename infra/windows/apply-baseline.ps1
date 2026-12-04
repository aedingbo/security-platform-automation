# Applies the BL-01 Windows security baseline (10 CIS-based controls).
# Idempotent: checks state before changing it, so it is safe to run more than once.
# Used as EC2 user data in the automated BL-01 build. Part 6 replaces it with PowerShell DSC.

param(
    [string]$ComputerName = "SITE01-WIN01"
)

$ErrorActionPreference = "Stop"
Start-Transcript -Path "C:\ProgramData\baseline-apply.log" -Append

# 2. Time zone UTC
if ((Get-TimeZone).Id -ne "UTC") { Set-TimeZone -Id "UTC" }

# 3. Firewall on for all profiles
Set-NetFirewallProfile -Profile Domain, Public, Private -Enabled True

# 4. SMBv1 disabled
if ((Get-SmbServerConfiguration).EnableSMB1Protocol) {
    Set-SmbServerConfiguration -EnableSMB1Protocol $false -Force
}

# 5. Minimum password length 14, 6. Lockout after 5 failed attempts
net accounts /minpwlen:14 | Out-Null
net accounts /lockoutthreshold:5 | Out-Null

# 7. Guest account disabled
$guest = Get-LocalUser -Name Guest -ErrorAction SilentlyContinue
if ($guest -and $guest.Enabled) { Disable-LocalUser -Name Guest }

# 8. Audit logon success and failure
auditpol /set /subcategory:"Logon" /success:enable /failure:enable | Out-Null

# 9. Print Spooler: only act if the service exists (not installed on the Server Core AMI)
$spooler = Get-Service -Name Spooler -ErrorAction SilentlyContinue
if ($spooler) {
    if ($spooler.Status -ne "Stopped") { Stop-Service -Name Spooler -Force }
    Set-Service -Name Spooler -StartupType Disabled
}

# 10. Defender real-time protection on
Set-MpPreference -DisableRealtimeMonitoring $false

# 1. Computer name (last, because it needs a restart)
if ($env:COMPUTERNAME -ne $ComputerName) {
    Rename-Computer -NewName $ComputerName -Force
    Stop-Transcript
    Restart-Computer -Force
}
else {
    Stop-Transcript
}
