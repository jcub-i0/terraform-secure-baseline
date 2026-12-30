terraform {
  backend "s3" {
    bucket       = "anchorplane-staging-state"
    key          = "foundation.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}