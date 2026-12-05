# The site's Windows fleet. One block of code builds every server in var.windows_servers
# (for_each), each with the same hardened settings as BL-01 and its own fixed private IP.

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

  user_data = <<-EOT
    <powershell>
    # Cost guardrail: shut down (and therefore terminate) after ${var.self_destruct_hours} hours.
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddHours(${var.self_destruct_hours})
    $action  = New-ScheduledTaskAction -Execute "shutdown.exe" -Argument "/s /f /t 0"
    Register-ScheduledTask -TaskName "LabSelfDestruct" -Trigger $trigger -Action $action -User "SYSTEM" -RunLevel Highest -Force | Out-Null

    # Apply the 10-control security baseline (renames the computer and restarts at the end).
    & {
    ${file("${path.module}/../../windows/apply-baseline.ps1")}
    } -ComputerName "${each.key}"
    </powershell>
  EOT

  tags = {
    Name = each.key
    Role = each.value.role
  }

  depends_on = [aws_route_table_association.servers]
}
