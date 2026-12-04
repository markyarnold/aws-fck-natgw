output "name" {
  description = "Name used for the fck-nat resources (also the Auto Scaling group name in ha_mode)."
  value       = local.name
}

output "region" {
  description = "AWS region of the deployment."
  value       = data.aws_region.current.region
}

output "vpc_id" {
  description = "VPC that fck-nat serves."
  value       = var.vpc_id
}

output "public_subnet_id" {
  description = "Public subnet fck-nat runs in. Its route table must never point 0.0.0.0/0 at fck-nat."
  value       = var.public_subnet_id
}

output "availability_zone" {
  description = "Availability zone fck-nat runs in."
  value       = data.aws_subnet.public.availability_zone
}

output "eni_id" {
  description = "Static ENI. Private route tables send 0.0.0.0/0 here."
  value       = module.fck_nat.eni_id
}

output "eni_private_ip" {
  description = "Private IP of the static ENI."
  value       = data.aws_network_interface.static.private_ip
}

output "eip_allocation_id" {
  description = "Allocation ID of the Elastic IP."
  value       = local.eip_allocation_id
}

output "eip_public_ip" {
  description = "Public IP that all NAT'd traffic leaves from. Give this to anyone who allow-lists you."
  value       = local.eip_public_ip
}

output "eip_managed_here" {
  description = "true when this stack created the Elastic IP (it is released on destroy)."
  value       = local.create_eip
}

output "security_group_id" {
  description = "Security group on the fck-nat ENIs."
  value       = module.fck_nat.security_group_id
}

output "instance_type" {
  description = "Instance type in use."
  value       = module.fck_nat.instance_type
}

output "ami_id" {
  description = "fck-nat AMI in use."
  value       = module.fck_nat.ami_id
}

output "ha_mode" {
  description = "Whether the instance runs in an Auto Scaling group."
  value       = var.ha_mode
}

output "autoscaling_group_arn" {
  description = "Auto Scaling group ARN (ha_mode only)."
  value       = module.fck_nat.autoscaling_group_arn
}

output "role_name" {
  description = "IAM role used by the fck-nat instance."
  value       = module.fck_nat.role_name
}
