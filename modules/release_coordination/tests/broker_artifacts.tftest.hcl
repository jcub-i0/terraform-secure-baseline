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

run "publisher_absent_by_default" {
  command = plan
  assert {
    condition     = length(aws_iam_role.broker_publisher) == 0 && length(output.broker_artifacts) == 0 && length(aws_iam_role.artifact_transport) == 4
    error_message = "Existing transport addresses remain without optional broker publishers."
  }
}

run "scoped_candidate_publisher" {
  command = plan
  variables { broker_artifacts = {
    reports = {
      github               = { repository = "example/platform", environment = "reports-publish" }
      deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
    }
  } }
  assert {
    condition = (
      aws_iam_role.broker_publisher["reports"].permissions_boundary == aws_iam_role_policy_attachment.broker_publisher["reports"].policy_arn &&
      output.broker_artifacts["reports"].approved_package == null &&
      output.broker_artifacts["reports"].key_prefix == "broker-artifacts/reports/" &&
      length(local.broker_package_readers) == 0 &&
      jsondecode(data.aws_iam_policy_document.broker_publisher_trust["reports"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:reports-publish"
    )
    error_message = "Publishing candidates must not authorize deployment readers."
  }
  assert {
    condition = (
      one([for s in data.aws_iam_policy_document.broker_publisher["reports"].statement : one(s.resources) if s.sid == "PublishAndVerifyBrokerVersions"]) == "arn:aws:s3:::unit-dev-release-plans/broker-artifacts/reports/*" &&
      toset(flatten([for s in data.aws_iam_policy_document.broker_publisher["reports"].statement : tolist(s.actions)])) == toset(["s3:PutObject", "s3:GetObjectVersion", "kms:GenerateDataKey", "kms:Decrypt"]) &&
      { for c in one([for s in data.aws_iam_policy_document.broker_publisher["reports"].statement : s.condition if s.sid == "UseArtifactKeyThroughS3"]) : c.variable => one(c.values) }["kms:EncryptionContext:aws:s3:arn"] == "arn:aws:s3:::unit-dev-release-plans"
    )
    error_message = "Publishers receive only their prefix and S3-bound key use."
  }
}

run "promotion_admits_only_exact_package_readers" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
        approved_package     = { key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
      }
    }
  }
  assert {
    condition = (
      length(local.broker_package_readers) == 2 &&
      alltrue([for r in values(local.broker_package_readers) : r.version_id == "reviewed-v1" && r.object_arn == "arn:aws:s3:::unit-dev-release-plans/broker-artifacts/reports/123/1/broker.zip"]) &&
      length([for s in data.aws_iam_policy_document.artifact_bucket.statement : s if length([for c in s.condition : c if c.variable == "s3:VersionId" && c.test == "StringNotEquals" && one(c.values) == "reviewed-v1"]) == 1]) == 2 &&
      alltrue([for role in keys(local.broker_package_readers) : !contains(local.artifact_writers, role)]) &&
      contains(local.artifact_readers, "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply")
    )
    error_message = "Promoted deployment roles can only read the exact package version and cannot write artifacts."
  }
}

run "reject_wildcard_trust" {
  command = plan
  variables { broker_artifacts = {
    reports = {
      github               = { repository = "example/platform", environment = "reports-*" }
      deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
    }
  } }
  expect_failures = [var.broker_artifacts]
}

run "reject_coordinator_trust" {
  command = plan
  variables { broker_artifacts = {
    reports = {
      github               = { repository = "example/platform", environment = "dev:coordinator" }
      deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
    }
  } }
  expect_failures = [var.broker_artifacts]
}

run "reject_application_trust" {
  command = plan
  variables { broker_artifacts = {
    reports = {
      github               = { repository = "example/platform", environment = "reports-dev-apply" }
      deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
    }
  } }
  expect_failures = [var.broker_artifacts]
}

run "reject_foreign_reader" {
  command = plan
  variables { broker_artifacts = {
    reports = {
      github               = { repository = "example/platform", environment = "reports-publish" }
      deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-billing-apply"]
    }
  } }
  expect_failures = [var.broker_artifacts]
}

run "reject_operator_trust" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
      }
    }
    operator_github = { repository = "example/platform", environment = "reports-publish" }
  }
  expect_failures = [var.broker_artifacts]
}

run "reject_foundation_trust" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
      }
    }
    foundation = { repository = "example/platform", plan_environment = "foundation-plan", apply_environment = "reports-publish" }
  }
  expect_failures = [var.broker_artifacts]
}

run "reject_publisher_administrator" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
      }
    }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/release-artifacts/unit-dev-reports-broker-publisher"]
  }
  expect_failures = [var.administrator_role_arns]
}

run "reject_foreign_package_prefix" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
        approved_package     = { key = "broker-artifacts/billing/123/1/broker.zip", version_id = "reviewed-v1" }
      }
    }
  }
  expect_failures = [var.broker_artifacts]
}

run "reject_unpromoted_reader_administrator" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
      }
    }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"]
  }
  expect_failures = [var.administrator_role_arns]
}

run "protected_package_moves_to_security" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        protected_deployment = true
        approved_package     = { key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
        deployment_role_arns = [for mode in ["plan", "security"] : "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-${mode}"]
      }
    }
  }
  assert {
    condition     = toset(keys(local.broker_package_readers)) == toset([for mode in ["plan", "security"] : "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-${mode}"]) && alltrue([for r in values(local.broker_package_readers) : r.version_id == "reviewed-v1"])
    error_message = "Only Plan and Security should read the exact approved package version."
  }
}

run "reject_apply_as_extra_protected_package_reader" {
  command = plan
  variables {
    broker_artifacts = {
      reports = {
        github               = { repository = "example/platform", environment = "reports-publish" }
        protected_deployment = true
        approved_package     = { key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
        deployment_role_arns = [for mode in ["plan", "security", "apply"] : "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-${mode}"]
      }
    }
  }
  expect_failures = [var.broker_artifacts]
}
