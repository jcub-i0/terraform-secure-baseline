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

run "promoted_retirement_reader_has_exact_read_only_version" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = [for mode in ["plan", "apply", "retire"] : "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-${mode}"]
        approved_package     = { key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
      }
    }
  }
  assert {
    condition = (
      length(local.broker_package_readers) == 3 &&
      local.broker_package_readers["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-retire"].version_id == "reviewed-v1" &&
      local.broker_package_readers["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-retire"].object_arn == "arn:aws:s3:::unit-dev-release-plans/broker-artifacts/reports/123/1/broker.zip" &&
      !contains(local.artifact_writers, "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-retire") &&
      length([for s in data.aws_iam_policy_document.artifact_bucket.statement : s if length([for c in s.condition : c if c.variable == "s3:VersionId" && c.test == "StringNotEquals" && one(c.values) == "reviewed-v1"]) == 1]) == 3
    )
    error_message = "An explicitly registered retirement reader must remain pinned to the same promoted version and must not publish artifacts."
  }
}
run "reject_foreign_retirement_reader" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-other-retire"]
      }
    }
  }
  expect_failures = [var.broker_artifacts]
}
run "retirement_reader_does_not_replace_required_deployers" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-retire"]
      }
    }
  }
  expect_failures = [var.broker_artifacts]
}
