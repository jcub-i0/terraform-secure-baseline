# Local policy rendering only. All AWS identity reads are overridden.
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
override_resource {
  target          = aws_kms_key.coordination
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
}
override_resource {
  target          = aws_kms_key.artifacts
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222" }
}
override_resource {
  target          = aws_iam_policy.coordinator
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/release-coordination/unit-dev-release-coordinator" }
}
variables {
  name_prefix                        = "unit-dev"
  environment                        = "dev"
  oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github                             = { repository = "example/platform", environment = "dev:coordinator" }
  administrator_role_arns            = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
  foundation_contract_parameter_name = "/unit/dev/contracts/foundation/v1"
  artifact_bucket_name               = "unit-dev-release-plans"
  applications = {
    reports = { repository = "example/platform", plan_environment = "reports-dev-plan", apply_environment = "reports-dev-apply" }
    billing = { repository = "example/platform", plan_environment = "billing-dev-plan", apply_environment = "billing-dev-apply" }
  }
}


override_resource {
  target          = aws_iam_policy.broker_publisher["reports"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/release-artifacts/unit-dev-reports-broker-publisher" }
}

run "isolated_retirement_transports" {
  command = plan
  variables {
    application_retirement = { reports = { plan_environment = "reports-retire-plan", execution_environment = "reports-retire" } }
    foundation_retirement  = { repository = "example/platform", environment = "foundation-retire", plan_environment = "foundation-retire-plan" }
  }
  assert {
    condition     = local.artifact_roles["application-retirement/reports/upload"].subject == "repo:example/platform:environment:reports-retire-plan" && local.artifact_roles["application-retirement/reports/download"].subject == "repo:example/platform:environment:reports-retire" && local.artifact_roles["application-retirement/reports/upload"].prefix_arn == "arn:aws:s3:::unit-dev-release-plans/application-retirement-plans/reports/*" && local.artifact_roles["foundation-retirement/upload"].subject == "repo:example/platform:environment:foundation-retire-plan"
    error_message = "Retirement transport must use separate identities and storage prefixes."
  }
  assert {
    condition     = contains(one([for s in data.aws_iam_policy_document.coordinator_permissions.statement : s.resources if s.sid == "ReadPlanBundleVersions"]), "arn:aws:s3:::unit-dev-release-plans/operator-evidence/*") && contains(one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(s.condition).values if s.sid == "ProtectOperatorEvidenceReads"]), local.coordinator_role_arn) && !contains(one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(s.condition).values if s.sid == "ProtectOperatorEvidence"]), local.coordinator_role_arn)
    error_message = "Lifecycle coordination may verify retained evidence versions but must never write operator evidence."
  }

}
run "reject_retirement_transport_on_normal_apply_subject" {
  command = plan
  variables { application_retirement = { reports = { plan_environment = "reports-retire-plan", execution_environment = "reports-dev-apply" } } }
  expect_failures = [output.application_retirement_artifacts]
}
run "reject_shared_retirement_plan_and_execution_subject" {
  command = plan
  variables { application_retirement = { reports = { plan_environment = "reports-retire", execution_environment = "REPORTS-RETIRE" } } }
  expect_failures = [var.application_retirement]
}
