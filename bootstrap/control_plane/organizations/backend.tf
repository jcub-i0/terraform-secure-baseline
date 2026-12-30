terraform {
  backend "s3" {
    bucket       = "anchorplane-control-plane-state"
    key          = "bootstrap/organizations.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}