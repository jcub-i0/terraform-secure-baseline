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
  github                             = { repository = "example/platform", environment = "coordinator" }
  administrator_role_arns            = ["arn:aws:iam::123456789012:role/Administrator"]
  foundation_contract_parameter_name = "/unit/dev/contracts/foundation/v1"
  artifact_bucket_name               = "unit-dev-release-plans"
  applications = {
    reports = { repository = "example/platform", plan_environment = "reports-plan", apply_environment = "reports-apply" }
  }
}

run "recovery_is_absent_by_default" {
  command = plan

  assert {
    condition = (
      length(output.coordination.access_recovery_role_arns) == 0 &&
      local.policy_admin_roles == local.administrators &&
      alltrue([for doc in [
        data.aws_iam_policy_document.coordination_key,
        data.aws_iam_policy_document.artifact_key,
        data.aws_iam_policy_document.coordination_table,
        data.aws_iam_policy_document.artifact_bucket,
      ] : length([for s in doc.statement : s if try(endswith(s.sid, "PolicyRecovery"), false) || s.sid == "DenyOtherOperationsForAccessRecovery"]) == 0])
    )
    error_message = "Omitting recovery must preserve the existing policy grants and deny exceptions."
  }
}

run "exact_policy_repair_without_data_access" {
  command = plan
  variables {
    access_recovery_role_arns = [
      "arn:aws:iam::123456789012:role/AccessRecovery",
      "arn:aws:iam::123456789012:role/SecondaryRecovery",
    ]
  }

  assert {
    condition = alltrue([for doc in [data.aws_iam_policy_document.coordination_key, data.aws_iam_policy_document.artifact_key] : (
      length([for s in doc.statement : s if s.sid == "AllowRetainedKeyPolicyRecovery"]) == 1 &&
      alltrue([for s in doc.statement : (
        s.effect == "Allow" &&
        s.actions == toset(["kms:DescribeKey", "kms:GetKeyPolicy", "kms:PutKeyPolicy"]) &&
        s.resources == toset(["*"]) &&
        one(s.principals).type == "AWS" &&
        one(s.principals).identifiers == var.access_recovery_role_arns &&
        length(s.condition) == 0
      ) if s.sid == "AllowRetainedKeyPolicyRecovery"]) &&
      alltrue([for s in doc.statement : alltrue([
        for c in s.condition : length(setintersection(c.values, var.access_recovery_role_arns)) == 0
      ]) if s.sid != "AllowRetainedKeyPolicyRecovery"])
    )])
    error_message = "Both keys must grant direct, exact policy repair without adding recovery to administration or encryption delegation."
  }

  assert {
    condition = alltrue([for item in [
      { doc = data.aws_iam_policy_document.coordination_table, actions = ["dynamodb:GetResourcePolicy", "dynamodb:PutResourcePolicy"], resources = [local.table_arn], deny_resources = [local.table_arn] },
      { doc = data.aws_iam_policy_document.artifact_bucket, actions = ["s3:GetBucketPolicy", "s3:PutBucketPolicy"], resources = [local.artifact_bucket_arn], deny_resources = [local.artifact_bucket_arn, "${local.artifact_bucket_arn}/*"] },
      ] : (
      length([for s in item.doc.statement : s if s.effect == "Allow"]) == 1 &&
      alltrue([for s in item.doc.statement : (
        s.actions == toset(item.actions) && s.resources == toset(item.resources) &&
        one(s.principals).type == "AWS" && one(s.principals).identifiers == var.access_recovery_role_arns
      ) if s.effect == "Allow"]) &&
      length([for s in item.doc.statement : s if s.sid == "DenyOtherOperationsForAccessRecovery"]) == 1 &&
      alltrue([for s in item.doc.statement : (
        s.effect == "Deny" && s.not_actions == toset(item.actions) &&
        s.resources == toset(item.deny_resources) &&
        one(s.principals).type == "*" && one(s.principals).identifiers == toset(["*"]) &&
        one(s.condition).test == "ArnEquals" && one(s.condition).variable == "aws:PrincipalArn" &&
        toset(one(s.condition).values) == var.access_recovery_role_arns
      ) if s.sid == "DenyOtherOperationsForAccessRecovery"])
    )])
    error_message = "Bucket and table policies must grant only policy repair and explicitly deny recovery data and other control operations."
  }

  assert {
    condition = (
      one([for s in data.aws_iam_policy_document.coordination_table.statement : toset(one(s.condition).values) if s.sid == "DenyAdministrationExceptBootstrap"]) == setunion(var.administrator_role_arns, var.access_recovery_role_arns) &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : toset(one(s.condition).values) if s.sid == "DenyNonTransferOperationsExceptBootstrap"]) == setunion(var.administrator_role_arns, var.access_recovery_role_arns) &&
      length(setsubtract(var.access_recovery_role_arns, one([for s in data.aws_iam_policy_document.artifact_bucket.statement : toset(one(s.condition).values) if s.sid == "DenyUnapprovedPrincipals"]))) == 0 &&
      length(setintersection(var.access_recovery_role_arns, one([for s in data.aws_iam_policy_document.coordination_table.statement : toset(one(s.condition).values) if s.sid == "DenyUnapprovedRecordAccess"]))) == 0 &&
      length(setintersection(var.access_recovery_role_arns, one([for s in data.aws_iam_policy_document.artifact_bucket.statement : toset(one(s.condition).values) if s.sid == "DenyWritesExceptUploadAndBootstrap"]))) == 0 &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : toset(one(s.condition).values) if s.sid == "DenyInsecureTransport"]) == toset(["false"]) &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : toset(one(s.condition).values) if s.sid == "RequireArtifactKey"]) == toset([aws_kms_key.artifacts.arn])
    )
    error_message = "Deny exceptions must admit repair while retaining record, object-write, TLS and encryption restrictions."
  }
}

run "reject_foreign_account" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::999999999999:role/Recovery"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_wildcard_role" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::123456789012:role/Recovery*"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_session_arn" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:sts::123456789012:assumed-role/Recovery/session"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_iam_user" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::123456789012:user/Recovery"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_administrator_overlap" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::123456789012:role/Administrator"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_coordinator_overlap" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-coordinator"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_transport_overlap" {
  command = plan
  variables { access_recovery_role_arns = ["arn:aws:iam::123456789012:role/release-artifacts/unit-dev-reports-plan-upload"] }
  expect_failures = [var.access_recovery_role_arns]
}

run "recovery_is_retained_when_fencing" {
  command = plan
  variables {
    access_recovery_role_arns = ["arn:aws:iam::123456789012:role/AccessRecovery"]
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
      writer_role_arns             = ["arn:aws:iam::123456789012:role/Writer"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Administrator", "arn:aws:iam::123456789012:role/AccessRecovery"]
      capture_applications         = []
    }
  }
  assert {
    condition     = contains(output.job_fencing.retained_authority_role_arns, "arn:aws:iam::123456789012:role/AccessRecovery")
    error_message = "Recovery must survive writer fencing."
  }
}

run "reject_unretained_recovery" {
  command = plan
  variables {
    access_recovery_role_arns = ["arn:aws:iam::123456789012:role/AccessRecovery"]
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
      writer_role_arns             = ["arn:aws:iam::123456789012:role/Writer"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Administrator"]
      capture_applications         = []
    }
  }
  expect_failures = [var.access_recovery_role_arns]
}

run "reject_recovery_as_fenced_writer" {
  command = plan
  variables {
    access_recovery_role_arns = ["arn:aws:iam::123456789012:role/AccessRecovery"]
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
      writer_role_arns             = ["arn:aws:iam::123456789012:role/AccessRecovery"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Administrator"]
      capture_applications         = []
    }
  }
  expect_failures = [var.access_recovery_role_arns]
}
