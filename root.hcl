# ---------------------------------------------------------------------------
# Root Terragrunt configuration, shared by every folder under deployments/.
#
# A deployment folder holds two files:
#   deployment.hcl  - the values you edit (region, VPC, subnet, size)
#   terragrunt.hcl  - three lines that include this file; never edit it
#
# Credentials and account come from whatever AWS session you are using
# (AWS_PROFILE, SSO, environment variables, instance role...). Nothing
# account-specific is stored in this repo.
# ---------------------------------------------------------------------------

locals {
  deployment      = read_terragrunt_config("${get_terragrunt_dir()}/deployment.hcl").locals
  deployment_name = basename(get_terragrunt_dir())

  aws_region = local.deployment.aws_region
  account_id = get_aws_account_id()

  # One state bucket per account and region, created on first run
  # (make does this for you; with plain terragrunt pass --backend-bootstrap).
  # Override with FCKNAT_STATE_BUCKET if your organisation has a naming policy.
  state_bucket = get_env("FCKNAT_STATE_BUCKET", "fck-nat-tfstate-${local.account_id}-${local.aws_region}")

  default_tags = merge(
    {
      Project    = "fck-nat"
      Deployment = local.deployment_name
      ManagedBy  = "terragrunt"
    },
    try(local.deployment.tags, {}),
  )
}

remote_state {
  backend = "s3"

  generate = {
    path      = "backend.tf"
    if_exists = "overwrite_terragrunt"
  }

  config = {
    bucket       = local.state_bucket
    key          = "${local.deployment_name}/terraform.tfstate"
    region       = local.aws_region
    encrypt      = true
    use_lockfile = true
  }
}

generate "provider" {
  path      = "provider.tf"
  if_exists = "overwrite_terragrunt"
  contents  = <<-EOF
    provider "aws" {
      region = "${local.aws_region}"

      default_tags {
        tags = ${jsonencode(local.default_tags)}
      }
    }
  EOF
}

terraform {
  source = "${get_parent_terragrunt_dir()}/modules//fck-nat"

  # The first Auto Scaling group in an account fails to launch its instance
  # unless Auto Scaling's own service role already exists. Create it if missing.
  before_hook "autoscaling_role" {
    commands = ["apply"]
    execute  = ["${get_parent_terragrunt_dir()}/scripts/autoscaling-role.sh", local.aws_region]
    if       = try(local.deployment.ha_mode, true)
  }

  # After every successful apply, offer to point the VPC's private route tables
  # at fck-nat. Changes nothing unless you say yes; without a terminal it only
  # prints the AWS CLI commands. The interactive `make` skips it and asks itself.
  after_hook "print_route_commands" {
    commands     = ["apply"]
    execute      = ["${get_parent_terragrunt_dir()}/scripts/routes.sh", "--from-hook", "--ask"]
    run_on_error = false
  }
}

# Every key in deployment.hcl except aws_region and tags is a module input.
inputs = merge(
  { for k, v in local.deployment : k => v if !contains(["aws_region", "tags"], k) },
  { tags = try(local.deployment.tags, {}) },
)
