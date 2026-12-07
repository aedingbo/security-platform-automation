$ErrorActionPreference = "Stop"
$taskName = "SiteAgent"
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $taskName
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
}
Remove-Item -Path "$env:ProgramFiles\SiteAgent" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -Path "C:\ProgramData\SiteAgent" -Recurse -Force -ErrorAction SilentlyContinue
