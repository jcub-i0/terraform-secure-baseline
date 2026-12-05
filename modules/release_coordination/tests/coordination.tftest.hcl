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

# Newly created keys can defer policy JSON rendering even when test ARNs are
# known. Check the provider's structured policy statements in those cases;
# do not replace the security policy with a mock JSON document.
run "durable_storage_and_exact_coordinator_authority" {
  command = plan
  assert {
    condition = (
      aws_dynamodb_table.coordination.billing_mode == "PAY_PER_REQUEST" &&
      aws_dynamodb_table.coordination.hash_key == "pk" &&
      aws_dynamodb_table.coordination.deletion_protection_enabled &&
      aws_dynamodb_table.coordination.point_in_time_recovery[0].enabled &&
      aws_dynamodb_table.coordination.server_side_encryption[0].enabled &&
      aws_dynamodb_table.coordination.server_side_encryption[0].kms_key_arn == aws_kms_key.coordination.arn &&
      !aws_dynamodb_table.coordination.ttl[0].enabled &&
      aws_kms_key.coordination.enable_key_rotation && aws_kms_key.coordination.deletion_window_in_days == 30 &&
      aws_iam_role.coordinator.permissions_boundary == aws_iam_role_policy_attachment.coordinator.policy_arn
    )
    error_message = "Coordination must retain encrypted protected records without TTL and bound the controller to its exact grant."
  }
  assert {
    condition = (
      jsondecode(data.aws_iam_policy_document.coordinator_trust.json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:dev%3Acoordinator" &&
      one([for s in data.aws_iam_policy_document.coordinator_permissions.statement : one(s.resources) if s.sid == "CoordinateReleaseRecords"]) == "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-release-coordination" &&
      one([for s in data.aws_iam_policy_document.coordinator_permissions.statement : one(s.actions) if s.sid == "ReadCurrentFoundationPublication"]) == "ssm:GetParameter" &&
      one([for s in data.aws_iam_policy_document.coordinator_permissions.statement : one(s.resources) if s.sid == "ReadCurrentFoundationPublication"]) == "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1" &&
      alltrue([for s in data.aws_iam_policy_document.coordinator_permissions.statement : alltrue([
        for action in s.actions : !contains(["dynamodb:DeleteItem", "ssm:PutParameter", "sts:AssumeRole", "iam:PassRole", "s3:PutObject"], action) && !startswith(action, "ecs:") && !startswith(action, "lambda:")
      ])])
    )
    error_message = "Coordinator trust and grants must not admit deployment, record deletion or publication mutation."
  }
  assert {
    condition = (
      toset({ for s in jsondecode(data.aws_iam_policy_document.coordination_table.json).Statement : s.Sid => s }["DenyUnapprovedRecordAccess"].Condition.ArnNotEqualsIfExists["aws:PrincipalArn"]) == toset([
        "arn:aws:iam::123456789012:role/BootstrapAdministrator", "arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-coordinator"
      ]) &&
      alltrue([for s in data.aws_iam_policy_document.coordinator_permissions.statement : (
        { for c in s.condition : c.variable => one(c.values) }["kms:EncryptionContext:aws:dynamodb:tableName"] == "unit-dev-release-coordination" &&
        { for c in s.condition : c.variable => one(c.values) }["kms:ViaService"] == "dynamodb.us-east-1.amazonaws.com"
      ) if s.sid == "DecryptCoordinationThroughDynamoDB"])
    )
    error_message = "Table and KMS policy scopes must preserve independent record ownership."
  }
}

run "artifact_storage_and_transport_isolation" {
  command = plan
  assert {
    condition = (
      !aws_s3_bucket.artifacts.force_destroy &&
      aws_s3_bucket_public_access_block.artifacts.block_public_acls && aws_s3_bucket_public_access_block.artifacts.block_public_policy &&
      aws_s3_bucket_public_access_block.artifacts.ignore_public_acls && aws_s3_bucket_public_access_block.artifacts.restrict_public_buckets &&
      aws_s3_bucket_versioning.artifacts.versioning_configuration[0].status == "Enabled" &&
      aws_s3_bucket_ownership_controls.artifacts.rule[0].object_ownership == "BucketOwnerEnforced" &&
      one(aws_s3_bucket_server_side_encryption_configuration.artifacts.rule).bucket_key_enabled &&
      one(one(aws_s3_bucket_server_side_encryption_configuration.artifacts.rule).apply_server_side_encryption_by_default).kms_master_key_id == aws_kms_key.artifacts.arn &&
      aws_kms_key.artifacts.arn != aws_kms_key.coordination.arn &&
      length(aws_iam_role.artifact_transport) == 4
    )
    error_message = "Sensitive plan bundles need separate encrypted/versioned private storage and per-application transport scope."
  }
  assert {
    condition = alltrue([for key, doc in data.aws_iam_policy_document.artifact_transport : (
      one(doc.statement[0].actions) == (endswith(key, "upload") ? "s3:PutObject" : "s3:GetObjectVersion") &&
      one(doc.statement[0].resources) == "arn:aws:s3:::unit-dev-release-plans/plans/${startswith(key, "reports-") ? "reports" : "billing"}/*" &&
      length(doc.statement) == 2 &&
      { for c in doc.statement[1].condition : c.variable => one(c.values) }["kms:EncryptionContext:aws:s3:arn"] == "arn:aws:s3:::unit-dev-release-plans" &&
      { for c in doc.statement[1].condition : c.variable => one(c.values) }["kms:ViaService"] == "s3.us-east-1.amazonaws.com"
    )])
    error_message = "Transport may only upload or read a version within its own prefix, through the dedicated S3 key."
  }
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.artifact_bucket.statement : s if try(one(s.not_resources), "") == "arn:aws:s3:::unit-dev-release-plans/plans/reports/*"]) == 2 &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(one(s.condition).values) if s.sid == "RequireArtifactKey"]) == aws_kms_key.artifacts.arn &&
      jsondecode(data.aws_iam_policy_document.artifact_trust["reports-upload"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:reports-dev-plan"
    )
    error_message = "Bucket restrictions and exact transport trust must preserve application separation and required encryption."
  }
}

run "no_artifact_transport_roles_without_applications" {
  command = plan
  variables { applications = {} }
  assert {
    condition     = length(aws_iam_role.artifact_transport) == 0 && length(output.artifacts.applications) == 0
    error_message = "Only registered applications receive transport identities."
  }
}
run "reject_wildcard_coordinator_trust" {
  command = plan
  variables { github = { repository = "example/*", environment = "dev-coordinator" } }
  expect_failures = [var.github]
}
run "reject_foreign_administrator" {
  command = plan
  variables { administrator_role_arns = ["arn:aws:iam::999999999999:role/Administrator"] }
  expect_failures = [var.administrator_role_arns]
}
run "reject_transport_as_administrator" {
  command = plan
  variables { administrator_role_arns = ["arn:aws:iam::123456789012:role/release-artifacts/unit-dev-reports-plan-upload"] }
  expect_failures = [var.administrator_role_arns]
}
run "reject_parameter_selector" {
  command = plan
  variables { foundation_contract_parameter_name = "/unit/dev/contracts/foundation/v1:12" }
  expect_failures = [var.foundation_contract_parameter_name]
}
run "reject_coordinator_subject_reuse" {
  command = plan
  variables {
    applications = { reports = { repository = "example/platform", plan_environment = "dev:coordinator", apply_environment = "reports-dev-apply" } }
  }
  expect_failures = [var.applications]
}
run "reject_ambiguous_artifact_namespace" {
  command = plan
  variables {
    applications = { "../reports" = { repository = "example/platform", plan_environment = "reports-dev-plan", apply_environment = "reports-dev-apply" } }
  }
  expect_failures = [var.applications]
}

run "reject_shared_application_subjects" {
  command = plan
  variables {
    applications = {
      reports = { repository = "example/platform", plan_environment = "shared-plan", apply_environment = "reports-apply" }
      billing = { repository = "example/platform", plan_environment = "shared-plan", apply_environment = "billing-apply" }
    }
  }
  expect_failures = [var.applications]
}

run "foundation_transport_preserves_application_addresses_and_scopes" {
  command = plan
  override_resource {
    target          = aws_iam_policy.artifact_transport["foundation/upload"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/release-artifacts/unit-dev-foundation-release-upload" }
  }
  variables {
    foundation = { repository = "example/platform", plan_environment = "dev-plan", apply_environment = "dev" }
    applications = {
      foundation = { repository = "example/platform", plan_environment = "foundation-app-plan", apply_environment = "foundation-app-apply" }
    }
  }
  assert {
    condition = (
      toset(keys(aws_iam_role.artifact_transport)) == toset(["foundation-upload", "foundation-download", "foundation/upload", "foundation/download"]) &&
      local.artifact_roles["foundation/upload"].name != local.artifact_roles["foundation-upload"].name &&
      output.artifacts.foundation.key_prefix == "foundation-plans/" &&
      output.artifacts.applications.foundation.key_prefix == "plans/foundation/" &&
      jsondecode(data.aws_iam_policy_document.artifact_trust["foundation/upload"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:dev-plan" &&
      jsondecode(data.aws_iam_policy_document.artifact_trust["foundation/download"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:dev" &&
      aws_iam_role.artifact_transport["foundation/upload"].permissions_boundary == aws_iam_role_policy_attachment.artifact_transport["foundation/upload"].policy_arn
    )
    error_message = "Foundation transport must preserve application addresses, independent subjects and the transport boundary."
  }
  assert {
    condition = (
      alltrue([for mode in ["upload", "download"] : (
        one(data.aws_iam_policy_document.artifact_transport["foundation/${mode}"].statement[0].resources) == "arn:aws:s3:::unit-dev-release-plans/foundation-plans/*" &&
        one(data.aws_iam_policy_document.artifact_transport["foundation/${mode}"].statement[0].actions) == (mode == "upload" ? "s3:PutObject" : "s3:GetObjectVersion") &&
        length(data.aws_iam_policy_document.artifact_transport["foundation/${mode}"].statement) == 2
      )]) &&
      length([for s in data.aws_iam_policy_document.artifact_bucket.statement : s if try(one(s.not_resources), "") == "arn:aws:s3:::unit-dev-release-plans/foundation-plans/*"]) == 2 &&
      one([for s in data.aws_iam_policy_document.coordinator_permissions.statement : toset(s.resources) if contains(s.actions, "s3:GetObjectVersion")]) == toset([
        "arn:aws:s3:::unit-dev-release-plans/plans/*", "arn:aws:s3:::unit-dev-release-plans/foundation-plans/*"
      ])
    )
    error_message = "Foundation and application artifacts must remain isolated; the coordinator only reads exact versions."
  }
}

run "foundation_transport_is_absent_by_default" {
  command = plan
  assert {
    condition     = output.artifacts.foundation == null && !contains(keys(local.artifact_roles), "foundation/upload")
    error_message = "Existing users must not gain foundation transport roles or permissions by default."
  }
}

run "reject_foundation_coordinator_subject_reuse" {
  command = plan
  variables { foundation = { repository = "example/platform", plan_environment = "dev:coordinator", apply_environment = "dev" } }
  expect_failures = [var.foundation]
}

run "reject_foundation_application_subject_reuse" {
  command = plan
  variables { foundation = { repository = "example/platform", plan_environment = "reports-dev-plan", apply_environment = "dev" } }
  expect_failures = [var.foundation]
}

run "reject_foundation_shared_plan_apply_subject" {
  command = plan
  variables { foundation = { repository = "example/platform", plan_environment = "dev", apply_environment = "dev" } }
  expect_failures = [var.foundation]
}

run "reject_foundation_transport_administration" {
  command = plan
  variables {
    foundation              = { repository = "example/platform", plan_environment = "dev-plan", apply_environment = "dev" }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/release-artifacts/unit-dev-foundation-release-upload"]
  }
  expect_failures = [var.administrator_role_arns]
}
