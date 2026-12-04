output "instance_id" {
  description = "EC2 instance ID, used by the benchmark harness to verify the server through Systems Manager."
  value       = aws_instance.windows.id
}

output "public_ip" {
  description = "Public IPv4 address (RDP is allowed only from the operator IP)."
  value       = aws_instance.windows.public_ip
}

output "rdp_allowed_from" {
  description = "The single IPv4 address allowed to connect over RDP."
  value       = local.operator_cidr
}
