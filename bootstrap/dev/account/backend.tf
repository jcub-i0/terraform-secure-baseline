terraform {
  backend "s3" {
    bucket       = "anchorplane-dev-state"
    key          = "bootstrap/account/dev.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}