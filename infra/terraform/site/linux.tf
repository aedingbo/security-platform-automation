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

  # The services docker-compose.yml builds from ../services/<name> (integration service in step 10,
  # IoT simulator in step 11), so their source must sit next to the stack on the host.
  services_dir = "${path.module}/../../../services"
  service_files = [
    for f in fileset(local.services_dir, "**") : f
    if !strcontains(f, "__pycache__") && !strcontains(f, ".pytest_cache")
  ]

  # Every file the host needs, keyed by where it goes in the bucket (under site/).
  site_files = merge(
    { for f in local.stack_files : "site/stack/${f}" => "${local.stack_dir}/${f}" },
    { for f in local.service_files : "site/services/${f}" => "${local.services_dir}/${f}" },
  )

  # cloud-init: the first-boot instructions for Ubuntu. Built with yamlencode so indentation can't break it.
  # The files themselves come from S3, not from this script: user data is limited to 16 KB, and the
  # stack plus the integration service passed that in step 10.
  bucket = aws_s3_bucket.packages.bucket
  linux_cloud_config = "#cloud-config\n${yamlencode({
    runcmd = [
      # Cost guardrail: power off (= terminate) after the lab window.
      "shutdown -h +${var.self_destruct_hours * 60}",
      "apt-get update",
      "DEBIAN_FRONTEND=noninteractive apt-get install -y docker.io docker-compose-v2",
      # Compose uses buildx to build the integration service image; separate so a missing package can't stop Docker.
      "DEBIAN_FRONTEND=noninteractive apt-get install -y docker-buildx || true",
      "systemctl enable --now docker",
      # Download the stack and the integration service (read-only access to site/ only, see the IAM role below).
      "snap install aws-cli --classic",
      "/snap/bin/aws s3 sync s3://${local.bucket}/site/stack/ /opt/site-security/ --region ${var.region} --only-show-errors",
      "/snap/bin/aws s3 sync s3://${local.bucket}/site/services/ /opt/services/ --region ${var.region} --only-show-errors",
      "sh /opt/site-security/media/get-footage.sh",
      # Grafana admin password: generated on the server, never stored in code or notes.
      "umask 077 && echo \"GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 16)\" > /opt/site-security/.env",
      # Integration service login: token signing key and lab account passwords, generated here, never stored in code.
      "umask 077 && for v in AUTH_JWT_SECRET AUTH_VIEWER_PASSWORD AUTH_OPERATOR_PASSWORD AUTH_ADMIN_PASSWORD; do echo \"$v=$(openssl rand -hex 32)\" >> /opt/site-security/.env; done",
      # The integration service runs as a non-root user (uid 1000) and appends to the camera inventory.
      "chown -R 1000:1000 /opt/site-security/inventory",
      "cd /opt/site-security && docker compose up -d",
      "touch /opt/site-security/READY",
    ]
  })}"
}

# The host's files, uploaded to the site bucket. etag = the file's hash, so a changed file is uploaded again.
# Secrets (.env) and footage are excluded by the filters above.
resource "aws_s3_object" "site_files" {
  for_each = local.site_files

  bucket = aws_s3_bucket.packages.id
  key    = each.key
  source = each.value
  etag   = filemd5(each.value)
}

# The Linux host's own role: Systems Manager, plus read-only access to the site/ folder in the bucket.
# The Windows servers keep their role with no S3 access at all (patch pipeline design, ADR-006).
resource "aws_iam_role" "linux" {
  name_prefix = "${lower(var.site_name)}-linux-"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "linux_ssm_core" {
  role       = aws_iam_role.linux.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "linux_site_files" {
  name = "read-site-files"
  role = aws_iam_role.linux.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadSiteFiles"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = "${aws_s3_bucket.packages.arn}/site/*"
      },
      {
        Sid       = "ListSiteFolderOnly"
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.packages.arn
        Condition = { StringLike = { "s3:prefix" = ["site/*"] } }
      },
    ]
  })
}

resource "aws_iam_instance_profile" "linux" {
  name_prefix = "${lower(var.site_name)}-linux-"
  role        = aws_iam_role.linux.name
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
  iam_instance_profile   = aws_iam_instance_profile.linux.name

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

  user_data_base64 = base64gzip(local.linux_cloud_config)

  tags = {
    Name = "${var.site_name}-SEC01"
    Role = "security-stack"
  }

  # The files must be in S3, and the read permission in place, before the host boots and downloads them.
  depends_on = [aws_route_table_association.servers, aws_s3_object.site_files, aws_iam_role_policy.linux_site_files]
}
