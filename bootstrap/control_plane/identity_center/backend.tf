terraform {
  backend "s3" {
    bucket       = "anchorplane-control-plane-state"
    key          = "control-plane/identity-center.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}