terraform {
  # The upstream fck-nat module needs >= 1.9. The S3 backend's native
  # lock file (use_lockfile, set in root.hcl) needs >= 1.10.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.0, < 7.0"
    }
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = ">= 2.3"
    }
  }
}
