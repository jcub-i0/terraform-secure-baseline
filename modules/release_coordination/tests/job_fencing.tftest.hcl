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
    condition = alltrue([for mode, policy in data.aws_iam_policy_document.job_fencing :
      mode == "fence" ?
      toset(flatten([for s in policy.statement : s.resources if s.effect == "Allow" && contains(s.actions, "iam:AttachRolePolicy")])) == toset(var.job_fencing.writer_role_arns) :
      alltrue([for s in policy.statement : !contains(s.actions, "iam:AttachRolePolicy") if s.effect == "Allow"])
    ])
    error_message = "Only the fencer may attach policies, and only to exact registered writers, never retained or unregistered roles."
  }
  assert {
    condition = alltrue([for s in data.aws_iam_policy_document.job_fencing["fence"].statement :
      length(s.condition) == 0 if s.effect == "Allow" && contains(s.actions, "iam:AttachRolePolicy")
    ])
    error_message = "The writer grant must permit AWSDenyAll; the separate explicit deny restricts the requested policy."
  }
}
run "reject_other_or_missing_attachment_policy" {
  command = plan
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.job_fencing["fence"].statement : s if s.effect == "Deny"]) == 1 &&
      length([for s in data.aws_iam_policy_document.job_fencing["fence"].statement : s if(
        s.effect == "Deny" &&
        toset(s.actions) == toset(["iam:AttachRolePolicy"]) &&
        toset(s.resources) == toset(["*"]) &&
        length(s.condition) == 1 &&
        alltrue([for c in s.condition :
          c.test == "ArnNotEqualsIfExists" && c.variable == "iam:PolicyARN" &&
          toset(c.values) == toset(["arn:aws:iam::aws:policy/AWSDenyAll"])
        ])
      )]) == 1
    )
    error_message = "A global explicit deny must reject every other policy ARN and a missing PolicyARN, while exempting exactly AWS AWSDenyAll."
  }
}
run "inspection_scope_and_iam_actions_remain_exact" {
  command = plan
  assert {
    condition = alltrue(flatten([for policy in data.aws_iam_policy_document.job_fencing : [
      for action in ["iam:GetRole", "iam:ListAttachedRolePolicies"] :
      toset(flatten([for s in policy.statement : s.resources if s.effect == "Allow" && contains(s.actions, action)])) ==
      setunion(var.job_fencing.writer_role_arns, var.job_fencing.retained_authority_role_arns)
    ]]))
    error_message = "Every fencing mode must inspect all exact writer and retained roles without granting inspection of outsiders."
  }
  assert {
    condition = alltrue([for mode, policy in data.aws_iam_policy_document.job_fencing :
      toset(flatten([for s in policy.statement : [for action in s.actions : action if startswith(action, "iam:") || action == "*"] if s.effect == "Allow"])) ==
      toset(concat(["iam:GetRole", "iam:ListAttachedRolePolicies"], mode == "fence" ? ["iam:AttachRolePolicy"] : []))
    ])
    error_message = "IAM grants must contain only exact inspection actions and the fencer's attachment action, without action wildcards."
  }
  assert {
    condition = alltrue(flatten([for policy in data.aws_iam_policy_document.job_fencing : [
      for s in policy.statement : length(s.condition) == 0 if s.effect == "Allow" &&
      length(setintersection(s.actions, toset(["iam:GetRole", "iam:ListAttachedRolePolicies"]))) > 0
    ]]))
    error_message = "IAM inspection must not depend on the attachment-only PolicyARN context key."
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
  # Reproduce the M2 account-bootstrap scale with synthetic identities and full
  # role paths. The old repeated-writer grant exceeds 6,144 at this size.
  variables {
    name_prefix               = "tf-secure-baseline-dev"
    artifact_bucket_name      = "tf-secure-baseline-dev-123456789012-release-plans"
    administrator_role_arns   = ["arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_0000000000000000"]
    job_admission_controllers = {}
    job_recovery              = {}
    job_fencing = {
      github = { repository = "example/platform", inspection_environment = "fencing:inspect", fencing_environment = "fencing:install", publication_environment = "fencing:publish" }
      writer_role_arns = concat(
        [for mode in ["plan", "apply", "image-publisher"] : "arn:aws:iam::123456789012:role/tf-secure-baseline-dev-github-${mode}-role"],
        flatten([for application in ["m2-a", "m2-b", "m2-absent"] : concat(
          [for mode in ["plan", "apply"] : "arn:aws:iam::123456789012:role/application-deployment/tf-secure-baseline-dev-${application}-${mode}"],
          ["arn:aws:iam::123456789012:role/release-artifacts/tf-secure-baseline-dev-${application}-plan-upload"]
        )]),
        ["arn:aws:iam::123456789012:role/release-artifacts/tf-secure-baseline-dev-foundation-release-upload"],
        [for application in ["m2-a", "m2-b"] : "arn:aws:iam::123456789012:role/release-artifacts/tf-secure-baseline-dev-${application}-broker-publisher"]
      )
      retained_authority_role_arns = concat(
        [
          "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_0000000000000000",
          "arn:aws:iam::123456789012:role/tf-secure-baseline-dev-access-recovery"
        ],
        flatten([for application in ["m2-a", "m2-b", "m2-absent"] : concat(
          [for mode in ["retire", "retire-plan"] : "arn:aws:iam::123456789012:role/application-deployment/tf-secure-baseline-dev-${application}-${mode}"],
          [for mode in ["upload", "download"] : "arn:aws:iam::123456789012:role/release-artifacts/tf-secure-baseline-dev-${application}-retirement-${mode}"]
        )]),
        [for mode in ["retire", "retire-plan"] : "arn:aws:iam::123456789012:role/foundation-retirement/tf-secure-baseline-dev-foundation-${mode}"],
        [for mode in ["upload", "download"] : "arn:aws:iam::123456789012:role/release-artifacts/tf-secure-baseline-dev-foundation-retirement-${mode}"]
      )
      capture_applications = []
    }
  }
  assert {
    condition     = length(var.job_fencing.writer_role_arns) == 15 && length(var.job_fencing.retained_authority_role_arns) == 18
    error_message = "Keep the size regression at the M2 inventory of 15 writers and 18 retained authorities."
  }
  assert {
    # Compact JSON with arrays even for singleton values conservatively bounds
    # provider-rendered size. Keep every statement, resource and condition.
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
    error_message = "All fencing policies must fit the 6,144-character managed-policy limit at M2 inventory scale."
  }
}
run "inspection_and_capture_policies_fit_aws_size_limit" {
  command = plan
  assert {
    # Compact JSON with arrays even for singleton values conservatively bounds
    # provider-rendered size. Keep every statement, resource and condition.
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
    error_message = "Fencing policies with job inspection and capture scopes must fit the managed-policy limit."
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
