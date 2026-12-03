terraform {
  # Supply bucket, Region, and CMK from the reviewed state-bootstrap output.
  # Backend configuration is initialized before Terraform input variables.
  backend "s3" {
    bucket       = ""
    key          = "application.tfstate"
    region       = ""
    encrypt      = true
    kms_key_id   = ""
    use_lockfile = true
  }
}
