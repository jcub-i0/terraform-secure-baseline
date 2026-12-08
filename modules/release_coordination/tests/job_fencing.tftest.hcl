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
override_resource {
  target          = aws_iam_policy.job_admission["reports"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-admission/unit-dev-reports-job-admission" }
}
variables {
  name_prefix                        = "unit-dev"
  environment                        = "dev"
  oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github                             = { repository = "example/platform", environment = "dev:coordinator" }
  administrator_role_arns            = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
  foundation_contract_parameter_name = "/unit/dev/contracts/foundation/v1"
  artifact_bucket_name               = "unit-dev-release-plans"
  job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  }
  applications = {
    reports = { repository = "example/platform", plan_environment = "reports-plan", apply_environment = "reports-apply" }
  }
  job_admission_controllers = {
    reports = {
      github         = { repository = "example/platform", environment = "reports-admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    }
  }
  job_recovery = {
    reports = {
      github      = { repository = "example/platform", inspection_environment = "reports:inspect", mutation_environment = "reports:mutate" }
      cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
    }
  }
}

override_resource {
  target          = aws_iam_policy.job_recovery["reports/inspect"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-recovery/unit-dev-reports-job-recovery-inspect" }
}
override_resource {
  target          = aws_iam_policy.job_recovery["reports/mutate"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-recovery/unit-dev-reports-job-recovery-mutate" }
}
override_resource {
  target          = aws_iam_policy.job_fencing["inspect"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-fencing/unit-dev-job-fencing-inspect" }
}
override_resource {
  target          = aws_iam_policy.job_fencing["fence"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-fencing/unit-dev-job-fencing-fence" }
}
override_resource {
  target          = aws_iam_policy.job_fencing["publish"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-fencing/unit-dev-job-fencing-publish" }
}
run "absent_without_registration" {
  command = plan
  variables { job_fencing = null }
  assert {
    condition     = (length(aws_iam_role.job_fencing) == 0 && output.job_fencing == null && length(local.evidence_captures) == 0)
    error_message = "Legacy roots must gain no fencing/capture authority by default."
  }
}
run "separate_subjects_and_boundaries" {
  command = plan
  assert {
    condition = (alltrue([for mode, role in aws_iam_role.job_fencing : role.permissions_boundary == aws_iam_role_policy_attachment.job_fencing[mode].policy_arn]) &&
    jsondecode(data.aws_iam_policy_document.job_fencing_trust["fence"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:fencing%3Ainstall")
    error_message = "Every fencing role requires its own exact subject and matching permissions boundary."
  }
}
run "only_fencer_can_attach_only_deny_all" {
  command = plan
  assert {
    condition = (length([for s in data.aws_iam_policy_document.job_fencing["fence"].statement : s if contains(s.actions, "iam:AttachRolePolicy") && toset(s.resources) == toset(var.job_fencing.writer_role_arns) && anytrue([for c in s.condition : c.variable == "iam:PolicyARN" && toset(c.values) == toset(["arn:aws:iam::aws:policy/AWSDenyAll"])])]) == 1 &&
    alltrue([for mode in ["inspect", "publish"] : alltrue([for s in data.aws_iam_policy_document.job_fencing[mode].statement : !contains(s.actions, "iam:AttachRolePolicy")])]))
    error_message = "Only the fencer may attach exactly AWSDenyAll to registered writers."
  }
}
run "no_unfencing_deployment_or_record_repair" {
  command = plan
  assert {
    condition     = (alltrue(flatten([for policy in data.aws_iam_policy_document.job_fencing : [for s in policy.statement : length(setintersection(s.actions, toset(["iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:PassRole", "dynamodb:UpdateItem", "dynamodb:PutItem", "ecs:RunTask", "ecs:StopTask", "s3:DeleteObject", "s3:DeleteObjectVersion", "kms:ScheduleKeyDeletion"]))) == 0]])))
    error_message = "Fencing and source publication cannot repair, deploy, launch, remove fences or delete retained evidence."
  }
}
run "source_and_capture_authorities_are_separate" {
  command = plan
  assert {
    condition = (alltrue([for s in data.aws_iam_policy_document.job_fencing["inspect"].statement : !contains(s.actions, "s3:PutObject")]) &&
      alltrue([for s in data.aws_iam_policy_document.job_fencing["fence"].statement : !contains(s.actions, "s3:PutObject") || toset(s.resources) == toset([local.fencing_prefix])]) &&
    anytrue([for s in data.aws_iam_policy_document.job_fencing["publish"].statement : contains(s.actions, "s3:PutObject") && contains(coalesce(s.resources, []), "arn:aws:s3:::unit-dev-release-plans/job-recovery-evidence/reports/sources/*")]))
    error_message = "Inspection is read-only and only the publisher gains source writes."
  }
  assert {
    condition = (alltrue([for s in data.aws_iam_policy_document.artifact_bucket.statement :
      !contains(s.actions, "s3:PutObject") || !contains(coalesce(s.resources, []), "arn:aws:s3:::unit-dev-release-plans/job-recovery-evidence/reports/sources/*") ||
      alltrue([for c in s.condition : c.variable != "aws:PrincipalArn" || !contains(c.values, local.evidence_captures["reports"].arn)])
    ]) && output.job_fencing.capture.reports.prefix == "job-recovery-evidence/reports/captures/")
    error_message = "Runtime capture cannot publish a recovery source."
  }
}
run "retained_storage_survives_workload_retirement" {
  command = plan
  assert {
    condition     = (aws_s3_bucket_versioning.artifacts.versioning_configuration[0].status == "Enabled" && !aws_s3_bucket.artifacts.force_destroy && aws_kms_key.artifacts.enable_key_rotation)
    error_message = "Evidence requires versioned retained bootstrap storage and its key."
  }
}
run "bounded_policies_fit_aws_size_limit" {
  command = plan
  assert {
    condition = alltrue([for policy in data.aws_iam_policy_document.job_fencing : length(jsonencode({
      Version = "2012-10-17"
      Statement = [for statement in policy.statement : merge(
        { Effect = statement.effect, Action = statement.actions, Resource = statement.resources },
        statement.sid == "" || statement.sid == null ? {} : { Sid = statement.sid },
        length(statement.condition) == 0 ? {} : { Condition = {
          for test in distinct([for condition in statement.condition : condition.test]) : test => {
            for condition in statement.condition : condition.variable => condition.values if condition.test == test
          }
        } }
      )]
    })) <= 6144])
    error_message = "This representative inventory must fit a managed permissions boundary."
  }
}
run "reject_wildcard_writer" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/*"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  } }
  expect_failures = [var.job_fencing]
}
run "reject_foreign_writer" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::999999999999:role/foreign"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  } }
  expect_failures = [var.job_fencing]
}
run "reject_self_fencing" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/job-fencing/unit-dev-job-fencing-fence"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  } }
  expect_failures = [var.job_fencing]
}
run "reject_administrator_fencing" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  } }
  expect_failures = [var.job_fencing]
}
run "reject_shared_oidc" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "reports:mutate", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["reports"]
  } }
  expect_failures = [var.job_fencing]
}
run "reject_unknown_capture" {
  command = plan
  variables { job_fencing = {
    github                       = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
    writer_role_arns             = ["arn:aws:iam::123456789012:role/unit-dev-github-apply-role"]
    retained_authority_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    capture_applications         = ["unknown"]
  } }
  expect_failures = [var.job_fencing]
}
