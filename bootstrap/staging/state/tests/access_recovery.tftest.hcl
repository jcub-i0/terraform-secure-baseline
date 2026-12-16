mock_provider "aws" {
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}

variables {
  cloud_name              = "unit"
  environment             = "dev"
  bucket_admin_principals = ["arn:aws:iam::123456789012:role/bootstrap-admin"]

  application_state_backends = {
    demo = {
      bucket_name = "unit-dev-demo-state"
      access = {
        plan_role_arn             = "arn:aws:iam::123456789012:role/application/demo-plan"
        apply_role_arn            = "arn:aws:iam::123456789012:role/application/demo-apply"
        administrator_role_arns   = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
        access_recovery_role_arns = ["arn:aws:iam::123456789012:role/unit-dev-access-recovery"]
      }
    }
  }
}

run "root_forwards_separate_recovery_role" {
  command = plan
  assert {
    condition     = contains(module.application_state["demo"].access_recovery_role_arns, "arn:aws:iam::123456789012:role/unit-dev-access-recovery")
    error_message = "State roots must preserve recovery role inputs instead of dropping the optional access field."
  }
}