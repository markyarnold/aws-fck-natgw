locals {
  # IAM names are account-wide, so the default includes the VPC and AZ. That
  # also lets one VPC have an fck-nat per AZ (one deployment folder each).
  name = coalesce(var.name, "fck-nat-${var.vpc_id}-${data.aws_subnet.public.availability_zone}")

  create_eip        = var.existing_eip_allocation_id == null
  eip_allocation_id = local.create_eip ? aws_eip.this[0].allocation_id : var.existing_eip_allocation_id
  eip_public_ip     = local.create_eip ? aws_eip.this[0].public_ip : data.aws_eip.existing[0].public_ip
}

data "aws_region" "current" {}

data "aws_subnet" "public" {
  id = var.public_subnet_id

  lifecycle {
    postcondition {
      condition     = self.vpc_id == var.vpc_id
      error_message = "public_subnet_id (${var.public_subnet_id}) is not in vpc_id (${var.vpc_id})."
    }
  }
}

# Static public IP for all outbound traffic from the private subnets.
resource "aws_eip" "this" {
  count = local.create_eip ? 1 : 0

  domain = "vpc"
  tags   = merge(var.tags, { Name = local.name })
}

data "aws_eip" "existing" {
  count = local.create_eip ? 0 : 1

  id = var.existing_eip_allocation_id
}

# Official fck-nat Terraform module, maintained by Doriann Corlouer (RaJiska).
# fck-nat itself is by Andrew Guenther: https://github.com/AndrewGuenther/fck-nat
# https://registry.terraform.io/modules/RaJiska/fck-nat/aws
#
# It creates: a static private ENI (source/dest check off) that the route
# tables point at, a security group allowing all traffic from the VPC CIDRs,
# an IAM role/instance profile, a launch template using the latest fck-nat
# AMI, and (ha_mode) a one-instance Auto Scaling group. On boot the fck-nat
# service associates the Elastic IP and attaches the static ENI.
#
# Route tables are deliberately NOT managed here: scripts/routes.sh prints
# (or runs) the exact commands, so cut-over from a NAT gateway stays a
# deliberate, reversible step.
module "fck_nat" {
  source  = "RaJiska/fck-nat/aws"
  version = "1.6.1"

  name      = local.name
  vpc_id    = var.vpc_id
  subnet_id = data.aws_subnet.public.id

  instance_type        = var.instance_type
  ami_id               = var.ami_id
  ha_mode              = var.ha_mode
  use_spot_instances   = var.use_spot_instances
  eip_allocation_ids   = [local.eip_allocation_id]
  use_cloudwatch_agent = var.use_cloudwatch_agent
  attach_ssm_policy    = var.attach_ssm_policy
  credit_specification = var.credit_specification
  ebs_root_volume_size = var.ebs_root_volume_size

  update_route_tables = false

  tags = var.tags
}

data "aws_network_interface" "static" {
  id = module.fck_nat.eni_id
}
