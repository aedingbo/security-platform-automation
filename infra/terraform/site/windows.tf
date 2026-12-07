# The site's Windows fleet. One block of code builds every server in var.windows_servers
# (for_each), each with its own fixed private IP. Hardening is PowerShell DSC (SiteBaseline),
# which keeps the 10 BL-01 controls enforced instead of applying them once.

resource "aws_instance" "windows" {
  for_each = var.windows_servers

  ami                    = var.ami_id
  instance_type          = var.instance_type
  key_name               = var.key_name
  subnet_id              = aws_subnet.servers.id
  private_ip             = each.value.private_ip
  vpc_security_group_ids = [aws_security_group.windows.id]
  iam_instance_profile   = aws_iam_instance_profile.ssm.name

  # Cost guardrail: an OS shutdown terminates the instance (see self-destruct task in user data).
  instance_initiated_shutdown_behavior = "terminate"

  credit_specification {
    cpu_credits = "unlimited"
  }

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 30
    encrypted             = true
    delete_on_termination = true
  }

  # First boot: self-destruct timer, write the DSC files, install Chocolatey (before DSC, because
  # DSC renames the server and reboots), then run the DSC bootstrap
  # (installs modules, configures DSC to auto-correct, starts the drift watcher, applies SiteBaseline).
  # Not indented on purpose: PowerShell here-strings must close ('@) at the start of a line.
  # Raw user data is limited to 16 KB.
  user_data = <<EOT
<powershell>
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(${var.self_destruct_hours})
$action  = New-ScheduledTaskAction -Execute "shutdown.exe" -Argument "/s /f /t 0"
Register-ScheduledTask -TaskName "LabSelfDestruct" -Trigger $trigger -Action $action -User "SYSTEM" -RunLevel Highest -Force | Out-Null

$dir = "C:\ProgramData\SiteDsc"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Set-Content -Path "$dir\SiteBaseline.ps1" -Value @'
${file("${path.module}/../../windows/dsc/SiteBaseline.ps1")}
'@
Set-Content -Path "$dir\drift-watcher.ps1" -Value @'
${file("${path.module}/../../windows/dsc/drift-watcher.ps1")}
'@
Set-Content -Path "$dir\bootstrap-dsc.ps1" -Value @'
${file("${path.module}/../../windows/dsc/bootstrap-dsc.ps1")}
'@
Set-Content -Path "$dir\bootstrap-choco.ps1" -Value @'
${file("${path.module}/../../windows/choco/bootstrap-choco.ps1")}
'@
try { & "$dir\bootstrap-choco.ps1" } catch { }
& "$dir\bootstrap-dsc.ps1" -ComputerName "${each.key}"
</powershell>
EOT

  tags = {
    Name = each.key
    Role = each.value.role
  }

  depends_on = [aws_route_table_association.servers]
}
