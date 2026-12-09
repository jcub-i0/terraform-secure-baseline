mock_provider "aws" {
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name              = "unit"
  environment             = "staging"
  bucket_admin_principals = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
}
run "retirement_backend_writer_wiring" {
  command = plan
  variables {
    application_state_backends = {
      demo = {
        bucket_name = "unit-staging-demo-state"
        access = {
          plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
          apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
          retirement_role_arn     = "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
          administrator_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"]
        }
      }
    }
  }
  assert {
    condition     = output.application_state_backends["demo"].retirement_role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire" && output.application_state_backends["demo"].backend.key == "application.tfstate"
    error_message = "The state root must preserve the optional exact retirement writer while retaining the existing backend."
  }
}
