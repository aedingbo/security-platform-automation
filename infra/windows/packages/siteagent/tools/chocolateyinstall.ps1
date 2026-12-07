# Runs on install, upgrade AND rollback (a rollback is an install of the older version),
# so it always stops the running agent first and replaces it cleanly.
$ErrorActionPreference = "Stop"
$toolsDir   = Split-Path -Parent $MyInvocation.MyCommand.Definition
$installDir = "$env:ProgramFiles\SiteAgent"
$taskName   = "SiteAgent"

if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}

New-Item -ItemType Directory -Force -Path $installDir | Out-Null
Copy-Item -Path "$toolsDir\agent.ps1" -Destination "$installDir\agent.ps1" -Force
Set-Content -Path "$installDir\version.txt" -Value $env:ChocolateyPackageVersion

$action   = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$installDir\agent.ps1`""
$trigger  = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -User "SYSTEM" -RunLevel Highest -Force | Out-Null
Start-ScheduledTask -TaskName $taskName
