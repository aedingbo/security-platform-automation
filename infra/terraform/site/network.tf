# The site's own network. One VPC = one data center site.
# No NAT gateway (about $33/month even when idle): servers sit in a public subnet,
# and the security group below is what keeps them closed to the internet.

data "http" "operator_ip" {
  url = "https://checkip.amazonaws.com"

  # Network blips happen; try again instead of failing the whole plan.
  retry {
    attempts     = 3
    min_delay_ms = 1000
  }
}

locals {
  operator_cidr = "${chomp(data.http.operator_ip.response_body)}/32"
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "site" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${var.site_name}-vpc"
  }
}

resource "aws_internet_gateway" "site" {
  vpc_id = aws_vpc.site.id

  tags = {
    Name = "${var.site_name}-igw"
  }
}

resource "aws_subnet" "servers" {
  vpc_id                  = aws_vpc.site.id
  cidr_block              = var.servers_subnet_cidr
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true

  tags = {
    Name = "${var.site_name}-servers"
  }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.site.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.site.id
  }

  tags = {
    Name = "${var.site_name}-public"
  }
}

resource "aws_route_table_association" "servers" {
  subnet_id      = aws_subnet.servers.id
  route_table_id = aws_route_table.public.id
}

# --- Firewall for the Windows servers ---

resource "aws_security_group" "windows" {
  name_prefix = "${lower(var.site_name)}-windows-"
  description = "Windows servers: RDP from the operator only; servers may talk to each other"
  vpc_id      = aws_vpc.site.id

  tags = {
    Name = "${var.site_name}-windows"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "rdp_operator" {
  security_group_id = aws_security_group.windows.id
  description       = "RDP from operator IPv4 only"
  ip_protocol       = "tcp"
  from_port         = 3389
  to_port           = 3389
  cidr_ipv4         = local.operator_cidr
}

resource "aws_vpc_security_group_ingress_rule" "server_to_server" {
  security_group_id            = aws_security_group.windows.id
  description                  = "All traffic between site servers (domain, DSC, monitoring)"
  ip_protocol                  = "-1"
  referenced_security_group_id = aws_security_group.windows.id
}

resource "aws_vpc_security_group_egress_rule" "all_outbound" {
  security_group_id = aws_security_group.windows.id
  description       = "All outbound (Windows activation, updates, Systems Manager)"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
}
