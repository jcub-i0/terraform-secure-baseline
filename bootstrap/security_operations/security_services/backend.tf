terraform {
  backend "s3" {
    bucket       = "anchorplane-security-operations-state"
    key          = "security-operation/security-services.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}