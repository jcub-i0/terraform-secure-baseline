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

override_resource {
  target          = aws_iam_role.retirement[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-dev-demo-retire" }
}
run "separate_read_only_retirement_planner" {
  command = plan
  variables {
    retirement_environment      = "demo-retire"
    retirement_plan_environment = "demo-retire-plan"
  }
  assert {
    condition     = aws_iam_role.retirement_plan[0].permissions_boundary == aws_iam_role.deployment["plan"].permissions_boundary && keys(aws_iam_role_policy_attachment.retirement_plan) == ["deployment"] && aws_iam_role_policy_attachment.retirement_plan["deployment"].policy_arn == aws_iam_policy.deployment["plan"].arn && jsondecode(aws_iam_role.retirement_plan[0].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:demo-retire-plan"
    error_message = "The retirement planner must reuse only Plan grants and an independent exact subject."
  }
}
run "planner_requires_executor_registration" {
  command = plan
  variables { retirement_plan_environment = "demo-retire-plan" }
  expect_failures = [var.retirement_plan_environment]
}
run "planner_cannot_share_execution_subject" {
  command = plan
  variables {
    retirement_environment      = "demo-retire"
    retirement_plan_environment = "DEMO-RETIRE"
  }
  expect_failures = [var.retirement_plan_environment]
}
