# The site's Linux host: runs the security stack (stack/docker-compose.yml) in Docker.
# Zero inbound ports. Operators reach Grafana and Frigate through Systems Manager port forwarding,
# so nothing on this server is reachable from the internet.

# Latest Ubuntu 24.04 LTS image, looked up from Canonical's public parameter (no hard-coded AMI ID).
data "aws_ssm_parameter" "ubuntu" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

locals {
  stack_dir = "${path.module}/../../../stack"

  # Every stack file except secrets (.env) and footage (downloaded on the host instead).
  stack_files = [
    for f in fileset(local.stack_dir, "**") : f
    if !startswith(f, ".") && !endswith(f, ".webm") && !endswith(f, ".mp4") && !endswith(f, ".part")
  ]

  # The integration service (step 10). docker-compose.yml builds it from ../services/integration,
  # so its source must sit next to the stack on the host.
  service_dir = "${path.module}/../../../services/integration"
  service_files = [
    for f in fileset(local.service_dir, "**") : f
    if !strcontains(f, "__pycache__") && !strcontains(f, ".pytest_cache")
  ]

  # cloud-init: the first-boot instructions for Ubuntu. Built with yamlencode so indentation can't break it.
  # Files are sent as plain text (yamlencode escapes them safely): text compresses about 3 times better
  # than base64, which keeps the whole script under the 16 KB user data limit. Known limit: as the
  # service grows, code delivery moves to a container registry built by the CI/CD pipeline (step 14).
  linux_cloud_config = "#cloud-config\n${yamlencode({
    # Copy the stack and the integration service onto the server.
    write_files = concat(
      [for f in local.stack_files : {
        path    = "/opt/site-security/${f}"
        content = file("${local.stack_dir}/${f}")
      }],
      [for f in local.service_files : {
        path    = "/opt/services/integration/${f}"
        content = file("${local.service_dir}/${f}")
      }],
    )
    runcmd = [
      # Cost guardrail: power off (= terminate) after the lab window.
      "shutdown -h +${var.self_destruct_hours * 60}",
      "apt-get update",
      "DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose-v2",
      # Compose uses buildx to build the integration service image; separate so a missing package can't stop Docker.
      "DEBIAN_FRONTEND=noninteractive apt-get install -y docker-buildx || true",
      "systemctl enable --now docker",
      "sh /opt/site-security/media/get-footage.sh",
      # Grafana admin password: generated on the server, never stored in code or notes.
      "umask 077 && echo \"GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16)\" > /opt/site-security/.env",
      "cd /opt/site-security && docker compose up -d",
      "touch /opt/site-security/READY",
    ]
  })}"
}

resource "aws_security_group" "linux" {
  name_prefix = "${lower(var.site_name)}-linux-"
  description = "Security stack host: no inbound at all; outbound for packages, images and Systems Manager"
  vpc_id      = aws_vpc.site.id

  tags = {
    Name = "${var.site_name}-linux"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "linux_outbound" {
  security_group_id = aws_security_group.linux.id
  description       = "All outbound (Ubuntu packages, container images, footage, Systems Manager)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}

resource "aws_instance" "linux" {
  ami                    = data.aws_ssm_parameter.ubuntu.value
  instance_type          = var.linux_instance_type
  subnet_id              = aws_subnet.servers.id
  private_ip             = var.linux_private_ip
  vpc_security_group_ids = [aws_security_group.linux.id]
  iam_instance_profile   = aws_iam_instance_profile.ssm.name

  instance_initiated_shutdown_behavior = "terminate"

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 40 # container images (about 8 GB) + 6 hours of recordings (about 6 GB)
    encrypted             = true
    delete_on_termination = true
  }

  # Compressed so the whole stack fits under the 16 KB user data limit.
  user_data_base64 = base64gzip(local.linux_cloud_config)

  tags = {
    Name = "${var.site_name}-SEC01"
    Role = "security-stack"
  }

  depends_on = [aws_route_table_association.servers]
}
