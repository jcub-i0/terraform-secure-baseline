# Render IAM policy documents with the real provider's local implementation.
# All runs are plan-only; AWS identity/region inputs are supplied below.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_data {
  target = data.aws_partition.current
  values = { partition = "aws", dns_suffix = "amazonaws.com" }
}
override_data {
  target = data.aws_region.current
  values = { region = "us-east-1" }
}

variables {
  name_prefix       = "unit-dev-demo"
  environment       = "dev"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github = {
    repository        = "example/platform"
    plan_environment  = "demo-dev-plan"
    apply_environment = "demo-dev-apply"
  }
  backend = {
    bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
    state_object_arn = "arn:aws:s3:::unit-dev-demo-state/application.tfstate"
    lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
    cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  }
}

override_resource {
  target          = aws_iam_policy.deployment["plan"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan"
  }
}
override_resource {
  target          = aws_iam_policy.deployment["apply"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply"
  }
}


run "contract_read_is_opt_in" {
  command = plan
  assert {
    condition     = alltrue([for mode in ["plan", "apply"] : !strcontains(aws_iam_policy.deployment[mode].policy, "ssm:")])
    error_message = "Default identities must gain no SSM access."
  }
}
run "contract_read_is_exact_and_plan_only" {
  command = plan
  variables { foundation_contract_parameter_name = "/tf-secure-baseline/dev/contracts/foundation/v1" }
  assert {
    condition = (
      jsondecode(data.aws_iam_policy_document.foundation_contract[0].json).Statement[0].Action == "ssm:GetParameter" &&
      jsondecode(data.aws_iam_policy_document.foundation_contract[0].json).Statement[0].Resource == "arn:aws:ssm:us-east-1:123456789012:parameter/tf-secure-baseline/dev/contracts/foundation/v1" &&
      length([for s in jsondecode(aws_iam_policy.deployment["plan"].policy).Statement : s if try(s.Sid, "") == "FoundationContractRead"]) == 1 &&
      !strcontains(aws_iam_policy.deployment["apply"].policy, "ssm:") &&
      aws_iam_role.deployment["plan"].permissions_boundary == aws_iam_policy.deployment["plan"].arn
    )
    error_message = "Plan alone must read one exact parameter, using its grant as the initial boundary."
  }
}

run "reject_wildcard_parameter_scope" {
  command = plan
  variables { foundation_contract_parameter_name = "/tf-secure-baseline/*/contracts/foundation/v1" }
  expect_failures = [var.foundation_contract_parameter_name]
}

run "reject_selector_parameter_scope" {
  command = plan
  variables { foundation_contract_parameter_name = "/tf-secure-baseline/dev/contracts/foundation/v1:3" }
  expect_failures = [var.foundation_contract_parameter_name]
}

run "reject_policy_variable_parameter_scope" {
  command = plan
  variables { foundation_contract_parameter_name = "/tf-secure-baseline/$${aws:username}/contracts/foundation/v1" }
  expect_failures = [var.foundation_contract_parameter_name]
}
