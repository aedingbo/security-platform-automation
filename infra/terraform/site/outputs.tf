output "vpc_id" {
  description = "The site network."
  value       = aws_vpc.site.id
}

output "windows_servers" {
  description = "Each Windows server: instance ID (for Systems Manager), public IP (for RDP) and private IP."
  value = {
    for name, server in aws_instance.windows : name => {
      instance_id = server.id
      public_ip   = server.public_ip
      private_ip  = server.private_ip
    }
  }
}

output "rdp_allowed_from" {
  description = "The single IPv4 address allowed to connect over RDP."
  value       = local.operator_cidr
}
