# BL-01: Provision a Windows Server and Apply the Security Baseline

## Task

By hand, using the AWS console and a remote session:

1. Launch **one** Windows Server 2022 **Core** EC2 instance in `us-east-2`, type `t3.medium`.
2. Allow remote access **only from the operator's IP address** (security group).
3. Connect to the instance.
4. Apply the 10 security baseline controls below.
5. Run every verification check and confirm that all of them pass.

**Clock starts:** when you open the EC2 console home page.
**Clock stops:** when the last verification check passes.

## Scope

| In scope | Out of scope (same for the automated version) |
|---|---|
| Key pair, security group, instance launch, connecting, applying the 10 controls, verification | Creating a VPC (the default VPC is used), patching, monitoring agents, terminating the instance afterwards |

## Security baseline (the 10 controls)

These are the same 10 controls the PowerShell DSC configuration will enforce in Part 6. They are a small, common subset of the CIS Benchmark for Windows Server.

| # | Control | Why it matters | Verification command | Expected result |
|---|---|---|---|---|
| 1 | Computer name is `SITE01-WIN01` | Consistent naming makes fleets manageable | `hostname` | `SITE01-WIN01` |
| 2 | Time zone is UTC | Logs from many sites line up in one time zone | `Get-TimeZone` | `Id : UTC` |
| 3 | Windows Firewall on for all profiles | Blocks unexpected inbound traffic | `Get-NetFirewallProfile \| Select Name, Enabled` | All `True` |
| 4 | SMBv1 disabled | Old file-sharing protocol exploited by WannaCry | `Get-SmbServerConfiguration \| Select EnableSMB1Protocol` | `False` |
| 5 | Minimum password length 14 | Resists password guessing | `net accounts` | `Minimum password length: 14` |
| 6 | Account lockout after 5 failed attempts | Stops brute-force attacks | `net accounts` | `Lockout threshold: 5` |
| 7 | Guest account disabled | Removes an anonymous way in | `Get-LocalUser Guest \| Select Enabled` | `False` |
| 8 | Audit logon success and failure | Records who logged in and failed attempts | `auditpol /get /subcategory:"Logon"` | `Success and Failure` |
| 9 | Print Spooler stopped and disabled | Servers don't print; PrintNightmare used this service | `Get-Service Spooler \| Select Status, StartType` | `Stopped`, `Disabled` |
| 10 | Microsoft Defender real-time protection on | Basic malware protection | `Get-MpComputerStatus \| Select RealTimeProtectionEnabled` | `True` |

## Runbook (written by the operator from vendor documentation)

> To be written before the first timed run. List every step needed, in order, based on the official docs. Each numbered line should be one **step** as defined in the [README](README.md).

Reference documentation (search for these titles):
- AWS: "Launch an EC2 instance using the launch instance wizard in the console"
- AWS: "Connect to your Windows instance using RDP"
- AWS: "Create a security group"
- Microsoft: "Rename-Computer", "Set-TimeZone", "Set-NetFirewallProfile", "Set-SmbServerConfiguration", "net accounts", "auditpol set", "Set-Service"

### Steps

1.
2.
3.

## Run log

| Run | Date | Wall-clock (min) | Touch time (min) | Steps | Errors | Notes |
|---|---|---|---|---|---|---|
| 1 | | | | | | |
| 2 | | | | | | |
| 3 | | | | | | |

**Cost note:** each run leaves one `t3.medium` Windows instance running. Terminate it in the EC2 console right after each run (about $0.06 per hour).
