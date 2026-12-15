mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}

variables {
  cloud_name     = "unit"
  environment    = "dev"
  primary_region = "us-east-1"
}

run "recovery_is_disabled_by_default" {
  command = plan

  assert {
    condition     = length(module.access_recovery) == 0 && output.access_recovery_role_arn == null
    error_message = "Existing callers must not create a recovery role unless explicitly enabled."
  }
}

run "recovery_is_independent_of_github_oidc" {
  command = plan

  variables {
    enable_access_recovery = true
    access_recovery_trusted_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  override_resource {
    target          = module.access_recovery[0].aws_iam_role.recovery
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-dev-access-recovery" }
  }

  assert {
    condition = (
      length(module.platform_github_iam) == 0 &&
      output.access_recovery_role_arn == "arn:aws:iam::123456789012:role/unit-dev-access-recovery" &&
      module.access_recovery[0].role_name == "unit-dev-access-recovery" &&
      contains(local.foundation_retirement_protected, output.access_recovery_role_arn)
    )
    error_message = "Recovery must work without GitHub OIDC and remain protected from foundation retirement."
  }
}

run "recovery_preserves_existing_oidc_wiring" {
  command = plan

  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "platform"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"

    enable_access_recovery = true
    access_recovery_trusted_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  override_resource {
    target          = module.access_recovery[0].aws_iam_role.recovery
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-dev-access-recovery" }
  }

  assert {
    condition = (
      length(module.platform_github_iam) == 1 &&
      length(module.access_recovery) == 1 &&
      output.access_recovery_role_arn == "arn:aws:iam::123456789012:role/unit-dev-access-recovery"
    )
    error_message = "Enabling recovery must preserve the existing platform GitHub module."
  }
}