variable "vpc_id" {
  description = "ID of the VPC to deploy fck-nat into."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "vpc_id must look like vpc-0123456789abcdef0."
  }

  validation {
    condition     = var.vpc_id != "vpc-0123456789abcdef0"
    error_message = "vpc_id is still the example placeholder. Set your VPC's ID in deployment.hcl (find it with: make discover REGION=<region>)."
  }
}

variable "public_subnet_id" {
  description = "ID of a PUBLIC subnet (its route table sends 0.0.0.0/0 to an internet gateway) in the same VPC. fck-nat runs here."
  type        = string

  validation {
    condition     = can(regex("^subnet-[0-9a-f]+$", var.public_subnet_id))
    error_message = "public_subnet_id must look like subnet-0123456789abcdef0."
  }

  validation {
    condition     = var.public_subnet_id != "subnet-0123456789abcdef0"
    error_message = "public_subnet_id is still the example placeholder. Set a PUBLIC subnet's ID in deployment.hcl (find one with: make discover VPC=<vpc_id>)."
  }
}

variable "name" {
  description = "Name for every resource. IAM names are account-wide, so it must be unique in the account. Defaults to fck-nat-<vpc_id>-<az>."
  type        = string
  default     = null

  validation {
    condition     = var.name == null || can(regex("^[a-zA-Z0-9+=,.@_-]{1,48}$", var.name))
    error_message = "name must be 1-48 characters of letters, digits and +=,.@_-"
  }
}

variable "instance_type" {
  description = "EC2 instance type. Arm (Graviton, e.g. t4g.nano) and x86 (e.g. t3.micro) are both supported; the right fck-nat AMI is picked automatically."
  type        = string
  default     = "t3.micro"
}

variable "ami_id" {
  description = "Pin a specific fck-nat AMI. null uses the latest fck-nat AMI for the instance's architecture (a new AMI release then shows up as a launch template change in plan)."
  type        = string
  default     = null
}

variable "ha_mode" {
  description = "Run the instance in a one-instance Auto Scaling group so a failed instance is replaced automatically. The static ENI and the Elastic IP move to the replacement, so route tables never need changing."
  type        = bool
  default     = true
}

variable "existing_eip_allocation_id" {
  description = "Use this existing Elastic IP (eipalloc-...) instead of creating one. Useful when the public IP is allow-listed by third parties and must survive a destroy."
  type        = string
  default     = null

  validation {
    condition     = var.existing_eip_allocation_id == null || can(regex("^eipalloc-[0-9a-f]+$", var.existing_eip_allocation_id))
    error_message = "existing_eip_allocation_id must look like eipalloc-0123456789abcdef0."
  }
}

variable "use_spot_instances" {
  description = "Run on Spot capacity (cheaper, but AWS can reclaim the instance; with ha_mode the ASG replaces it after a short outage)."
  type        = bool
  default     = false
}

variable "use_cloudwatch_agent" {
  description = "Install the CloudWatch agent and publish network metrics. Adds roughly $17/month in custom metrics."
  type        = bool
  default     = false
}

variable "attach_ssm_policy" {
  description = "Allow AWS Systems Manager Session Manager to connect to the fck-nat instance (no SSH key or open port needed)."
  type        = bool
  default     = true
}

variable "credit_specification" {
  description = "CPU credit option for burstable (t3/t4g) instances: \"standard\" or \"unlimited\". null keeps the AWS default (unlimited for t3/t4g)."
  type        = string
  default     = null

  validation {
    condition     = var.credit_specification == null || contains(["standard", "unlimited"], coalesce(var.credit_specification, "x"))
    error_message = "credit_specification must be \"standard\", \"unlimited\" or null."
  }
}

variable "ebs_root_volume_size" {
  description = "Root volume size in GB."
  type        = number
  default     = 8
}

variable "tags" {
  description = "Extra tags for every resource."
  type        = map(string)
  default     = {}
}
