output "navigation_service_port" {
  description = "Port reserved for navigation-service on shared EC2 host."
  value       = var.navigation_service_port
}

output "navigation_service_security_group_id" {
  description = "Shared EC2 security group updated for navigation-service traffic."
  value       = data.terraform_remote_state.personal.outputs.ec2_security_group_id
}

output "navigation_service_ec2_ip" {
  description = "Shared EC2 public IP for navigation-service deployment."
  value       = data.terraform_remote_state.personal.outputs.ec2_instance_ip
}

output "navigation_service_data_volume_id" {
  description = "Encrypted EBS volume ID mounted at /data on the host (no container mounts it, meta#577)."
  value       = aws_ebs_volume.navigation_service_data.id
}
