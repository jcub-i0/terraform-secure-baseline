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
  region              = var.foundation.primary_region
  allowed_account_ids = [var.foundation.account_id]
}
