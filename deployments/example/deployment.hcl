# ---------------------------------------------------------------------------
# Template for a hand-made deployment. The easy way is to run `make`, which
# writes deployments/<name>/deployment.hcl for you from what is in your account.
# By hand: make new NAME=prod-eu-west-2, then edit that copy.
# ---------------------------------------------------------------------------
locals {
  # Region of the VPC.
  aws_region = "eu-west-2"

  # VPC to serve, and a PUBLIC subnet in it (route table sends 0.0.0.0/0 to an
  # internet gateway). Find them with:  make discover REGION=eu-west-2
  vpc_id           = "vpc-0123456789abcdef0"
  public_subnet_id = "subnet-0123456789abcdef0"

  # ---- Optional settings (defaults shown) --------------------------------

  # t3.micro: x86, ~64 Mbps sustained / up to 5 Gbps burst, ~$7.60/month.
  # t4g.nano (Arm) is the cheapest option at ~$3/month; any type works.
  instance_type = "t3.micro"

  # Self-healing: a one-instance Auto Scaling group. The static ENI and the
  # Elastic IP move to a replacement instance, so routes never change.
  # ha_mode = true

  # Keep a public IP that partners allow-list: create the EIP once by hand and
  # put its allocation ID here; destroy will then leave it alone.
  # existing_eip_allocation_id = "eipalloc-0123456789abcdef0"

  # name                 = "fck-nat-<vpc_id>-<az>"  # unique in the account
  # ami_id               = null    # pin an fck-nat AMI; null = latest
  # use_spot_instances   = false
  # use_cloudwatch_agent = false   # ~$17/month of custom metrics
  # attach_ssm_policy    = true    # Session Manager access to the NAT box
  # credit_specification = null    # "standard" caps cost but can throttle
  # ebs_root_volume_size = 8

  # Extra tags on every resource.
  tags = {
    # Owner = "platform-team"
  }
}
