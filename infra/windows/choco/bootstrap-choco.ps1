<#
.SYNOPSIS
  First boot: installs Chocolatey and removes the public community source.

.DESCRIPTION
  After this runs, the server can only install packages that the patch pipeline hands it
  (from the site's private package source). That is the supply-chain control: nothing is
  pulled from the public internet by name.
  Runs from user data BEFORE the DSC bootstrap, because DSC renames the server and reboots it.
  Log: C:\ProgramData\SiteDsc\bootstrap-choco.log
#>
$ErrorActionPreference = "Stop"
Start-Transcript -Path "C:\ProgramData\SiteDsc\bootstrap-choco.log" -Append | Out-Null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Set-ExecutionPolicy Bypass -Scope Process -Force
    # Official Chocolatey install script (the only time this server talks to the public Chocolatey site).
    Invoke-Expression ((New-Object Net.WebClient).DownloadString("https://community.chocolatey.org/install.ps1"))

    $choco = "$env:ProgramData\chocolatey\bin\choco.exe"
    & $choco source remove --name="chocolatey" --limit-output
    & $choco feature disable --name="showDownloadProgress" --limit-output
    New-Item -ItemType Directory -Force -Path "C:\ProgramData\SiteFeed" | Out-Null
    Write-Output "Chocolatey $(& $choco --version) installed; sources now: $(& $choco source list --limit-output)"
}
finally {
    Stop-Transcript | Out-Null
}
