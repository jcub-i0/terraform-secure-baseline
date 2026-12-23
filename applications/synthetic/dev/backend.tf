terraform {
  backend "s3" {
    # Supply bucket and kms_key_id during backend initialization.
    key          = "applications/synthetic/dev.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
