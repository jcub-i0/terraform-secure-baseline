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
  target          = aws_iam_policy.operator[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/release-coordination/unit-dev-release-operator" }
}

run "operator_absent_by_default" {
  command = plan
  assert {
    condition     = length(aws_iam_role.operator) == 0 && output.operator == null && length(aws_iam_role.artifact_transport) == 4
    error_message = "Existing registrations must retain their transport identities without an operator by default."
  }
}

run "operator_has_exact_trust_and_bounded_record_evidence_authority" {
  command = plan
  variables {
    operator_github = { repository = "example/platform", environment = "dev:operator" }
  }
  assert {
    condition = (
      length(aws_iam_role.operator) == 1 &&
      aws_iam_role.operator[0].permissions_boundary == aws_iam_role_policy_attachment.operator[0].policy_arn &&
      output.operator.evidence_key_prefix == "operator-evidence/" &&
      jsondecode(data.aws_iam_policy_document.operator_trust[0].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:dev%3Aoperator" &&
      jsondecode(data.aws_iam_policy_document.operator_trust[0].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
    )
    error_message = "The optional operator must use exact separate OIDC trust and its scoped grant as a boundary."
  }
  assert {
    condition = (
      one([for s in data.aws_iam_policy_document.operator_permissions[0].statement : one(s.resources) if s.sid == "CoordinateReleaseRecords"]) == "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-release-coordination" &&
      contains(one([for s in data.aws_iam_policy_document.operator_permissions[0].statement : s.actions if s.sid == "CoordinateReleaseRecords"]), "dynamodb:Scan") &&
      one([for s in data.aws_iam_policy_document.operator_permissions[0].statement : one(s.resources) if s.sid == "RetainOperatorEvidenceVersions"]) == "arn:aws:s3:::unit-dev-release-plans/operator-evidence/*" &&
      alltrue([for s in data.aws_iam_policy_document.operator_permissions[0].statement : alltrue([
        for action in s.actions : !contains(["dynamodb:DeleteItem", "ssm:PutParameter", "sts:AssumeRole", "iam:PassRole", "s3:DeleteObject", "s3:GetObject"], action) && !startswith(action, "iam:") && !startswith(action, "ecs:") && !startswith(action, "lambda:")
      ])]) &&
      length(data.aws_iam_policy_document.operator_permissions[0].statement) == 6
    )
    error_message = "Operator grants must cover exact records/evidence/publication without deployment, deletion, state or IAM administration."
  }
  assert {
    condition = (
      contains({ for s in jsondecode(data.aws_iam_policy_document.coordination_table.json).Statement : s.Sid => s }["DenyUnapprovedRecordAccess"].Condition.ArnNotEqualsIfExists["aws:PrincipalArn"], "arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-operator") &&
      { for s in jsondecode(data.aws_iam_policy_document.coordination_table.json).Statement : s.Sid => s }["DenyAdministrationExceptBootstrap"].Condition.ArnNotEqualsIfExists["aws:PrincipalArn"] == "arn:aws:iam::123456789012:role/BootstrapAdministrator" &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(s.not_resources) if s.sid == "RestrictOperatorEvidencePrefix"]) == "arn:aws:s3:::unit-dev-release-plans/operator-evidence/*" &&
      toset(one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(s.condition).values if s.sid == "ProtectOperatorEvidence"])) == toset([
        "arn:aws:iam::123456789012:role/BootstrapAdministrator", "arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-operator"
      ])
    )
    error_message = "Resource policies must admit record transitions without promoting the operator to administrator or exposing evidence to deployment roles."
  }
  assert {
    condition = alltrue([for s in data.aws_iam_policy_document.operator_permissions[0].statement : (
      { for c in s.condition : c.variable => one(c.values) }["kms:ViaService"] == "s3.us-east-1.amazonaws.com" &&
      { for c in s.condition : c.variable => one(c.values) }["kms:EncryptionContext:aws:s3:arn"] == "arn:aws:s3:::unit-dev-release-plans"
    ) if s.sid == "EncryptOperatorEvidenceThroughS3"])
    error_message = "Operator evidence encryption must remain bound to regional S3 and the exact existing artifact bucket."
  }
}

run "operator_can_use_a_separate_platform_repository" {
  command = plan
  variables {
    operator_github = { repository = "example/operations", environment = "dev:coordinator" }
  }
  assert {
    condition     = jsondecode(data.aws_iam_policy_document.operator_trust[0].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/operations:environment:dev%3Acoordinator"
    error_message = "Trust isolation compares complete repository/Environment subjects."
  }
}

run "reject_operator_coordinator_trust" {
  command = plan
  variables { operator_github = { repository = "example/platform", environment = "DEV:COORDINATOR" } }
  expect_failures = [var.operator_github]
}

run "reject_operator_application_plan_trust" {
  command = plan
  variables { operator_github = { repository = "example/platform", environment = "reports-dev-plan" } }
  expect_failures = [var.operator_github]
}

run "reject_operator_application_apply_trust" {
  command = plan
  variables { operator_github = { repository = "example/platform", environment = "billing-dev-apply" } }
  expect_failures = [var.operator_github]
}

run "reject_operator_wildcard_repository_trust" {
  command = plan
  variables { operator_github = { repository = "example/*", environment = "dev-operator" } }
  expect_failures = [var.operator_github]
}

run "reject_operator_wildcard_environment_trust" {
  command = plan
  variables { operator_github = { repository = "example/platform", environment = "dev-*" } }
  expect_failures = [var.operator_github]
}

run "reject_operator_foundation_trust" {
  command = plan
  variables {
    operator_github = { repository = "example/platform", environment = "dev-apply" }
    foundation      = { repository = "example/platform", plan_environment = "dev-plan", apply_environment = "dev-apply" }
  }
  expect_failures = [var.operator_github]
}

run "reject_operator_administrator" {
  command = plan
  variables {
    operator_github         = { repository = "example/platform", environment = "dev-operator" }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-operator"]
  }
  expect_failures = [var.administrator_role_arns]
}
