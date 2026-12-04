# Automated equivalent of manual baseline BL-01:
# one Windows Server 2022 Core instance with the same settings as the manual runbook,
# with the 10-control security baseline applied at first boot.

# --- Operator IP (replaces runbook step 1: checking the IPv4 address by hand) ---

data "http" "operator_ip" {
  url = "https://checkip.amazonaws.com"
}

locals {
  operator_cidr = "${chomp(data.http.operator_ip.response_body)}/32"
}

# --- Network: default VPC, same as the manual runbook ---

data "aws_vpc" "default" {
  default = true
}

resource "aws_security_group" "rdp" {
  name_prefix = "bl01-rdp-"
  description = "BL-01: RDP from the operator IPv4 address only"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "RDP from operator IPv4"
    from_port   = 3389
    to_port     = 3389
    protocol    = "tcp"
    cidr_blocks = [local.operator_cidr]
  }

  egress {
    description = "All outbound (Windows activation, updates, Systems Manager)"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle {
    create_before_destroy = true
  }
}

# --- IAM role so the automation can verify the server through AWS Systems Manager (no RDP needed) ---

resource "aws_iam_role" "ssm" {
  name_prefix = "bl01-ssm-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "ssm" {
  name_prefix = "bl01-ssm-"
  role        = aws_iam_role.ssm.name
}

# --- The server ---

resource "aws_instance" "windows" {
  ami                    = var.ami_id
  instance_type          = var.instance_type
  key_name               = var.key_name
  vpc_security_group_ids = [aws_security_group.rdp.id]
  iam_instance_profile   = aws_iam_instance_profile.ssm.name

  # Cost guardrail: an OS shutdown terminates the instance (see self-destruct task in user data).
  instance_initiated_shutdown_behavior = "terminate"

  credit_specification {
    cpu_credits = "unlimited" # same as the manual launch (AWS default for t3)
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
    } -ComputerName "${var.server_name}"
    </powershell>
  EOT

  tags = {
    Name = var.server_name
  }
}
