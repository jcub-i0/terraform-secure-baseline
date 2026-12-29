terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 6.72.0"
    }
    time = {
      source  = "hashicorp/time"
      version = ">= 0.14.2"
    }
  }
}
