terraform {
  required_version = "=1.17.1"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.72.0"
    }
  }
}

provider "aws" {
  region              = local.shared.primary_region
  allowed_account_ids = [local.shared.account_id]
}
