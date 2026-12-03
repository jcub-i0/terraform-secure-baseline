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
  region              = var.primary_region
  allowed_account_ids = [var.account_id]

  # The protected runner supplies Plan or Apply credentials externally.
  # This root does not assume another role or select a credential profile.
}
