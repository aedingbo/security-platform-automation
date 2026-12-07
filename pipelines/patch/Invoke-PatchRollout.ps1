<#
.SYNOPSIS
  Canary patch rollout: installs a package one ring at a time and stops at the first unhealthy server.

.DESCRIPTION
  Rings come from rings.json: canary (MGMT01) first, the domain controller last.
  For each server: install the new version, check its health.
    Healthy   -> move on to the next server.
    Unhealthy -> put the server back on the previous version, raise an alert, and stop.
                 Servers in later rings never receive the bad version (small blast radius).

  Returns one result object:
    Status     "Completed" or "Halted"
    Patched    servers that are healthy on the new version
    HaltedAt   the server where the rollout stopped (or $null)
    RolledBack $true if that server is healthy again on the previous version

.NOTES
  Paired. The plumbing (SitePatch.psm1, rings.json, build-package.ps1) is generated.
  The rollout logic between the "Your code" markers is hand-written.

.EXAMPLE
  .\Invoke-PatchRollout.ps1 -Version 1.1.0 -PreviousVersion 1.0.0
#>
param(
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$PreviousVersion,
    [string]$Package = "siteagent"
)

$ErrorActionPreference = "Stop"
Import-Module "$PSScriptRoot\SitePatch.psm1"
Initialize-SitePatch

$rings   = Get-SiteRings   # each ring has .Name and .Servers
$patched = @()

Write-Host "Rolling out $Package $Version (previous: $PreviousVersion)"


# ---- Your code starts here ----
foreach ($ring in $rings) {
  Write-Host "=== Ring $($ring.Name) ==="
  foreach ($server in $ring.Servers) {
    $install = Install-SitePackage -Server $server -Version $Version -Package $Package
    $health = Test-SiteHealth -Server $server -Version $Version -Package $Package

    if (-not $health.Healthy) {
      Write-Host "UNHEALTHY: $($health.Reason). Rolling back $server to $PreviousVersion"
      $null = Install-SitePackage -Server $server -Version $PreviousVersion -Package $Package
      $back = Test-SiteHealth -Server $server -Version $PreviousVersion -Package $Package
      Send-SiteAlert -Message "Patch $Package $Version failed health check on $server and was rolled back to $PreviousVersion. Rollout halted. Reason: $($health.Reason)" -Server $server -Version $Version
      return [pscustomobject]@{ Status = "Halted"; Patched = $patched; HaltedAt =$server; RolledBack = $back.Healthy }
    }
    $patched += $server
  }
}

# ---- Your code ends here ----

Write-Host "Rollout complete: $($patched.Count) servers on $Version"
[pscustomobject]@{ Status = "Completed"; Patched = $patched; HaltedAt = $null; RolledBack = $false }
