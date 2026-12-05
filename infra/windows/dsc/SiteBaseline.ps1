# SiteBaseline: the 10 CIS-based controls from BL-01, written as a PowerShell DSC configuration.
# Instead of steps ("if X is wrong, fix X"), each block declares how the server SHOULD look.
# DSC tests every block, fixes only the ones that don't match, and repeats on a schedule.
#
# Authorship (Paired): controls 4 and 7 hand-written by me with guidance; structure and
# controls 1-3, 5-6, 8-10 written by Claude, reviewed by me.
#
# How to read one block:
#   ResourceType  BlockName {          <- ResourceType = what kind of setting; BlockName = any label you choose
#       Property = "desired value"     <- the end state you want
#   }
#
# How to look up a resource's properties (Windows PowerShell 5.1):
#   Get-DscResource -Name <ResourceType> -Syntax
#   No brackets = required. [Brackets] = optional. Type: [string] "text", [bool] $true/$false, [UInt32] 14

Configuration SiteBaseline {
    param(
        [Parameter(Mandatory)]
        [string]$ComputerName
    )

    # Modules of ready-made settings (like Terraform providers). Each control below says which one it needs.
    Import-DscResource -ModuleName PSDesiredStateConfiguration   # built in: User, Script
    Import-DscResource -ModuleName ComputerManagementDsc         # Computer, TimeZone, SmbServerConfiguration
    Import-DscResource -ModuleName NetworkingDsc                 # FirewallProfile
    Import-DscResource -ModuleName SecurityPolicyDsc             # AccountPolicy
    Import-DscResource -ModuleName AuditPolicyDsc                # AuditPolicySubcategory

    Node "localhost" {

        # --- Control 1: computer name ---
        Computer ComputerName {
            Name = $ComputerName
        }

        # --- Control 2: time zone UTC ---
        TimeZone UTC {
            IsSingleInstance = "Yes"
            TimeZone         = "UTC"
        }

        # --- Control 3: firewall on for all three profiles (one block per profile) ---
        # Enabled is [string], so "True" is text in quotes, not $true.
        FirewallProfile FirewallDomainOn {
            Name    = "Domain"
            Enabled = "True"
        }

        FirewallProfile FirewallPrivateOn {
            Name    = "Private"
            Enabled = "True"
        }

        FirewallProfile FirewallPublicOn {
            Name    = "Public"
            Enabled = "True"
        }

        # --- Control 4: SMBv1 disabled ---
        SmbServerConfiguration DisableSMB1 {
            IsSingleInstance   = "Yes"
            EnableSMB1Protocol = $false
        }

        # --- Controls 5 and 6: password length 14, lockout after 5 failed attempts (one block) ---
        # Both values are [UInt32] (whole numbers), so no quotes.
        AccountPolicy PasswordPolicies {
            Name                      = "PasswordPolicies"
            Minimum_Password_Length   = 14
            Account_lockout_threshold = 5
        }

        # --- Control 7: Guest account disabled ---
        User DisableGuestAccount {
            UserName = "Guest"
            Disabled = $true
        }

        # --- Control 8: audit logon success AND failure (one block per flag) ---
        AuditPolicySubcategory AuditLogonSuccess {
            Name      = "Logon"
            AuditFlag = "Success"
            Ensure    = "Present"
        }

        AuditPolicySubcategory AuditLogonFailure {
            Name      = "Logon"
            AuditFlag = "Failure"
            Ensure    = "Present"
        }

        # --- Control 9: Print Spooler stopped and disabled, if it exists ---
        # Script resource: no ready-made resource handles "may not be installed", so we write the three parts.
        # Compliant = service missing, OR (stopped AND disabled).
        Script DisablePrintSpooler {
            GetScript = {
                $s = Get-Service -Name Spooler -ErrorAction SilentlyContinue
                $state = if ($s) { "$($s.Status)/$($s.StartType)" } else { "NotInstalled" }
                @{ Result = $state }
            }
            TestScript = {
                $s = Get-Service -Name Spooler -ErrorAction SilentlyContinue
                if (-not $s) { return $true }
                return ($s.Status -eq "Stopped" -and $s.StartType -eq "Disabled")
            }
            SetScript = {
                $s = Get-Service -Name Spooler -ErrorAction SilentlyContinue
                if ($s) {
                    Stop-Service -Name Spooler -Force
                    Set-Service -Name Spooler -StartupType Disabled
                }
            }
        }

        # --- Control 10: Defender real-time protection on ---
        Script DefenderRealtimeOn {
            GetScript = {
                @{ Result = "DisableRealtimeMonitoring=$((Get-MpPreference).DisableRealtimeMonitoring)" }
            }
            TestScript = {
                return ((Get-MpPreference).DisableRealtimeMonitoring -eq $false)
            }
            SetScript = {
                Set-MpPreference -DisableRealtimeMonitoring $false
            }
        }
    }
}
