# First-boot bootstrap for a site server: install DSC modules, configure the LCM,
# compile SiteBaseline, start the drift watcher, apply the baseline.
# Expects SiteBaseline.ps1 and drift-watcher.ps1 in C:\ProgramData\SiteDsc (written by user data).
param([Parameter(Mandatory)][string]$ComputerName)

$ErrorActionPreference = "Stop"
$dir = "C:\ProgramData\SiteDsc"
Start-Transcript -Path "$dir\bootstrap.log" -Append

# 1. Modules, pinned to the versions the configuration was written and compiled against
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
$modules = [ordered]@{
    ComputerManagementDsc = "10.0.0"
    NetworkingDsc         = "9.1.0"
    SecurityPolicyDsc     = "2.10.0.0"
    AuditPolicyDsc        = "1.4.0.0"
}
foreach ($m in $modules.GetEnumerator()) {
    Install-Module -Name $m.Key -RequiredVersion $m.Value -Scope AllUsers -Force
}

# 2. Local Configuration Manager (the DSC engine on the server): enforce and auto-correct
[DscLocalConfigurationManager()]
Configuration LcmSettings {
    Node "localhost" {
        Settings {
            RefreshMode                    = "Push"
            ConfigurationMode              = "ApplyAndAutoCorrect"
            ConfigurationModeFrequencyMins = 15
            RebootNodeIfNeeded             = $true
            ActionAfterReboot              = "ContinueConfiguration"
        }
    }
}
LcmSettings -OutputPath "$dir\lcm" | Out-Null
Set-DscLocalConfigurationManager -Path "$dir\lcm" -Force

# 3. Compile the baseline into a MOF
. "$dir\SiteBaseline.ps1"
SiteBaseline -ComputerName $ComputerName -OutputPath "$dir\mof" | Out-Null

# 4. Drift watcher: starts at every boot as SYSTEM, restarts if it ever stops
$action   = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$dir\drift-watcher.ps1`""
$trigger  = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName "SiteDscDriftWatcher" -Action $action -Trigger $trigger -Settings $settings -User "SYSTEM" -RunLevel Highest -Force | Out-Null

Stop-Transcript

# 5. Apply. The rename needs a restart: the LCM restarts the server and finishes the baseline after boot,
#    and the watcher starts with that boot.
Start-DscConfiguration -Path "$dir\mof" -Wait -Force -Verbose *>> "$dir\first-apply.log"
