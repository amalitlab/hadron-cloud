output "instance_id" {
  value       = aws_instance.host.id
  description = "EC2 instance ID."
}

output "public_ip" {
  value       = aws_eip.host.public_ip
  description = "Elastic IP of the host (fixed across stop/start)."
}

output "private_ip" {
  value       = aws_instance.host.private_ip
  description = "Private IPv4 address of the host inside the VPC."
}

output "security_group_id" {
  value       = aws_security_group.host.id
  description = "Security group of the host. Reference it from other groups (e.g. RDS) to admit the host."
}

output "ssh_command" {
  value       = "ssh admin@${aws_eip.host.public_ip}"
  description = "SSH as the Debian default user, with the private key of key_name."
}

output "dns_records" {
  value       = { for k, r in cloudflare_record.host : k => r.hostname }
  description = "Cloudflare records created, if any."
}
