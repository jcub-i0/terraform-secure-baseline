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

run "no_retirement_transports_by_default" {
  command = plan
  assert {
    condition     = (output.foundation_retirement_artifacts == null && length(local.foundation_retirement_artifact_roles) == 0)
    error_message = "Foundation retirement isolation or wiring changed."
  }
}
run "separate_retirement_prefix_and_credentials" {
  command = plan
  variables {
    foundation_retirement = {
      "repository" : "example/platform",
      "environment" : "dev:retire"
    }
  }
  assert {
    condition = (
      local.foundation_retirement_artifact_roles["foundation-retirement/upload"].prefix_arn == "arn:aws:s3:::unit-dev-release-plans/foundation-retirement-plans/*" &&
      local.foundation_retirement_artifact_roles["foundation-retirement/download"].subject == "repo:example/platform:environment:dev%3Aretire" &&
      length([for s in data.aws_iam_policy_document.artifact_transport["foundation-retirement/upload"].statement : s if contains(s.actions, "s3:PutObject") && !contains(s.actions, "s3:GetObjectVersion")]) == 1 &&
      length([for s in data.aws_iam_policy_document.artifact_transport["foundation-retirement/download"].statement : s if contains(s.actions, "s3:GetObjectVersion") && !contains(s.actions, "s3:PutObject")]) == 1 &&
      length([for s in data.aws_iam_policy_document.artifact_bucket.statement : s if s.effect == "Deny" && try(contains(s.not_resources, "arn:aws:s3:::unit-dev-release-plans/foundation-retirement-plans/*"), false)]) == 2 &&
      !contains(local.controller_role_arns, local.foundation_retirement_artifact_roles["foundation-retirement/upload"].arn)
    )
    error_message = "Foundation retirement isolation or wiring changed."
  }
}
run "ordinary_foundation_addresses_preserved" {
  command = plan
  variables {
    foundation = {
      "repository" : "example/platform",
      "plan_environment" : "foundation-plan",
      "apply_environment" : "foundation-apply"
    }
    foundation_retirement = {
      "repository" : "example/platform",
      "environment" : "foundation-retire"
    }
  }
  assert {
    condition = (
      local.artifact_roles["foundation/upload"].name == "unit-dev-foundation-release-upload" &&
      local.artifact_roles["foundation/download"].prefix_arn == "arn:aws:s3:::unit-dev-release-plans/foundation-plans/*" &&
      length(local.foundation_retirement_artifact_roles) == 2
    )
    error_message = "Foundation retirement isolation or wiring changed."
  }
}
run "reject_shared_ordinary_transport_subject" {
  command = plan
  variables {
    foundation_retirement = {
      "repository" : "example/platform",
      "environment" : "reports-dev-apply"
    }
  }
  expect_failures = [var.foundation_retirement]
}
run "reject_shared_coordinator_subject" {
  command = plan
  variables {
    foundation_retirement = {
      "repository" : "example/platform",
      "environment" : "dev:coordinator"
    }
  }
  expect_failures = [var.foundation_retirement]
}
