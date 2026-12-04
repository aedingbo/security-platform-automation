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
| Security group rule, instance launch, connecting, applying the 10 controls, verification | Creating a VPC (the default VPC is used), creating the key pair (one-time setup), patching, monitoring agents, terminating the instance afterwards |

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
| 9 | Print Spooler not running: either not installed, or stopped and disabled | Servers don't print; PrintNightmare used this service | `Get-Service Spooler -ErrorAction SilentlyContinue \| Select Status, StartType` | No output (not installed), or `Stopped`, `Disabled` |
| 10 | Microsoft Defender real-time protection on | Basic malware protection | `Get-MpComputerStatus \| Select RealTimeProtectionEnabled` | `True` |

## Runbook

Written by the operator during the guided Practice Run, based on the AWS and Microsoft documentation, then used unchanged for Runs 1 to 3.

Each **numbered** line is one step as defined in the [README](README.md). Unnumbered "Check" lines are visual confirmations and are not counted as steps. Navigation (opening menus, switching tabs) is not listed.

### Stopwatch

| Moment | Button |
|---|---|
| Step 1 (open the IP check page) | **Start** |
| Step 15 (Launch instance clicked) | **Lap** (waiting starts) |
| Status shows 3/3 checks passed | **Lap** (working resumes) |
| Step 33 (rename command entered, server restarts) | **Lap** (waiting starts) |
| Password prompt appears on reconnect | **Lap** (working resumes) |
| Step 45 (last verification passes) | **Stop** |

Touch time = the working laps added together. Wall-clock time = total.

### A. Prepare

1. Open https://checkip.amazonaws.com and note my IPv4 address. **[Start]**
2. Open the AWS access portal and sign in (fingerprint).
3. Under the account name, click **AdministratorAccess** to open the console.
   - Check: the region (top right) is **United States (Ohio)**.

### B. Launch the instance

From the console home: **Get started > Launch a virtual server > Launch instance**.

4. **Name and tags:** type `SITE01-WIN01`.
5. **Application and OS Images:** search for `2022 Core`.
6. Select **Microsoft Windows Server 2022 Core Base** (provided by Amazon).
   - Check: AMI ID is `ami-0447aaca3dcfa1102`.
7. **Instance type:** type `t3.medium` and select it.
   - Check: it says **t3**.medium, not t2.
8. **Key pair:** select `lab-windows-key`.
9. **Network settings > Allow RDP traffic from:** select **Custom**.
10. Type my IPv4 address from step 1 followed by `/32` (for example `172.125.25.36/32`) and press Enter.
    - Do **not** use "My IP": it can pick an IPv6 address, which blocks RDP.
11. **Configure storage:** change **gp2** to **gp3** (size stays 30 GiB).
12. Click **Advanced**, expand **Volume 1**, set **Encrypted** to **Encrypted** (KMS key: default).
13. **Advanced details > Metadata version:** select **V2 only (token required)**.
    - Check the Summary: Windows Server 2022 Core, t3.medium, 1 volume of 30 GiB.
14. Leave **Number of instances** at 1.
15. Click **Launch instance**. **[Lap]**
    - Wait until **Instances > Status check** shows **3/3 checks passed** (about 4 minutes). **[Lap]**

### C. Connect

From **Instances**: tick `SITE01-WIN01` > **Connect** > **RDP (Remote Desktop Protocol)** tab > **Get Windows password**.

16. Click **Upload private key file** and select `C:\Users\aedin\.ssh\lab-windows-key.pem`.
17. Click **Decrypt password**.
18. Copy the password.
19. Back on the RDP tab, click **Download** (RDP shortcut file).
20. Open the `.rdp` file. Tick **Clipboard** only.
    - Check: "Remote computer" matches the instance's public DNS name.
21. Click **Connect**.
22. Enter user `Administrator`, paste the password, click OK.
23. On the certificate warning, click **Yes**.
24. In SConfig, type `15` and press Enter to open PowerShell.

### D. Configure the security baseline

Paste each command (right-click pastes in the console) and press Enter. No output means success.

25. `Set-TimeZone -Id "UTC"`
26. `Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled True`
27. `Set-SmbServerConfiguration -EnableSMB1Protocol $false -Force`
28. `net accounts /minpwlen:14`
29. `net accounts /lockoutthreshold:5`
30. `Disable-LocalUser -Name Guest`
31. `auditpol /set /subcategory:"Logon" /success:enable /failure:enable`
32. `Set-MpPreference -DisableRealtimeMonitoring $false`
    - Print Spooler (control 9): no command needed. The service is not installed on this AMI, which is confirmed in step 43.
33. `Rename-Computer -NewName "SITE01-WIN01" -Restart` **[Lap]**
    - The session disconnects. Wait about 1 minute.

### E. Reconnect

34. Open the same `.rdp` file. If it cannot connect, wait 30 seconds and try again. When the password prompt appears: **[Lap]**
35. Paste the password and click OK (click **Yes** if the certificate warning appears again).
36. In SConfig, type `15` and press Enter.
    - Check: SConfig shows **Computer name: SITE01-WIN01**.

### F. Verify (all must pass)

37. `hostname` → `SITE01-WIN01`
38. `Get-TimeZone` → `Id : UTC`
39. `Get-NetFirewallProfile | Select Name, Enabled` → all `True`
40. `Get-SmbServerConfiguration | Select EnableSMB1Protocol` → `False`
41. `net accounts` → `Minimum password length: 14` and `Lockout threshold: 5`
42. `Get-LocalUser Guest | Select Enabled` → `False`
43. `Get-Service Spooler -ErrorAction SilentlyContinue` → no output
44. `auditpol /get /subcategory:"Logon"` → `Success and Failure`
45. `Get-MpComputerStatus | Select RealTimeProtectionEnabled` → `True` **[Stop]**

If a check fails, fix it right away, re-run the check, and count it as an error.

### G. Cleanup (not timed)

- **Instances:** tick `SITE01-WIN01` > **Instance state > Terminate (delete) instance** > leave "Skip OS shutdown" unticked > **Terminate (delete)**.
- Record the run in the table below and in [`results.csv`](results.csv).

### One-time setup (done during the Practice Run, not repeated)

- Created key pair `lab-windows-key` (RSA, .pem) and moved the file to `C:\Users\aedin\.ssh\`.

### Practice Run notes

- "My IP" filled in an IPv6 range (`/32` in IPv6 is a very large block), but RDP connects over IPv4, so the connection was blocked. Fixed by deleting the rule and adding a new one with the IPv4 address `/32` (AWS cannot change an IPv6 rule to IPv4). Runbook step 10 now sets the IPv4 address at launch.
- `Stop-Service Spooler` failed because the Print Spooler is not installed on this AMI. Control 9 updated to accept "not installed."
- There is no signal when a restarted server is back; the method is to retry the RDP connection.

## Run log

The Practice Run is guided and untimed; it is used to write the runbook and is not included in results. Runs 1 to 3 follow the same runbook, unguided and timed.

| Run | Date | Wall-clock (min) | Touch time (min) | Steps | Errors | Notes |
|---|---|---|---|---|---|---|
| Practice | 2026-12-02 | n/a | n/a | n/a | 2 | Guided; used to write the runbook. Errors: "My IP" picked IPv6; Spooler commands failed (service not installed) |
| 1 | 2026-12-03 | 23.08 | 18.54 | 46 | 0 | Laps: work 8:37.9, wait 3:51.8 (boot), work 8:09.3, wait 0:40.4 (restart), work 1:45.2. Extra step: Set-TimeZone re-run after copying backticks caused a `>>` continuation prompt |
| 2 | 2026-12-03 | 14.66 | 11.03 | 45 | 0 | Laps: work 3:43.0, wait 2:43.4 (boot), work 4:49.9, wait 0:54.3 (restart), work 2:28.7 |
| 3 | 2026-12-04 | 12.19 | 8.31 | 45 | 0 | Laps: work 2:37.3, wait 3:18.9 (boot), work 3:27.0, wait 0:33.9 (restart), work 2:14.4 |

### Result (median of Runs 1 to 3)

| Measure | Run 1 | Run 2 | Run 3 | **Median** |
|---|---|---|---|---|
| Wall-clock time (min) | 23.08 | 14.66 | 12.19 | **14.66** |
| Hands-on time (min) | 18.54 | 11.03 | 8.31 | **11.03** |
| Operator steps | 46 | 45 | 45 | **45** |
| Errors | 0 | 0 | 0 | **0** |

**Learning effect:** times fell from Run 1 to Run 3 as the operator learned the procedure (wall-clock down 47%). The median is reported rather than the slowest run, so the baseline is not inflated by first-run unfamiliarity. Run 3 alone would be the most conservative baseline (12.19 min wall-clock, 8.31 min hands-on); comparisons in the benchmark report state both.

**Operator:** beginner (first time using AWS EC2 and Windows Server Core), following the written runbook.

**Cost note:** each run leaves one `t3.medium` Windows instance running. Terminate it in the EC2 console right after each run (about $0.06 per hour).
