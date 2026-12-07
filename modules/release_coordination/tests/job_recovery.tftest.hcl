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
run "absent_without_registration" {
  command = plan
  variables { job_recovery = {} }
  assert {
    condition     = length(aws_iam_role.job_recovery) == 0 && output.job_recovery == {}
    error_message = "Recovery roles must remain opt-in."
  }
}
run "separate_exact_trust_and_boundaries" {
  command = plan
  assert {
    condition = alltrue([for mode in ["inspect", "mutate"] : (
      aws_iam_role.job_recovery["reports/${mode}"].permissions_boundary == aws_iam_role_policy_attachment.job_recovery["reports/${mode}"].policy_arn &&
      jsondecode(data.aws_iam_policy_document.job_recovery_trust["reports/${mode}"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:reports%3A${mode}"
    )]) && output.job_recovery["reports"].evidence_key_prefix == "job-recovery-evidence/reports/"
    error_message = "Inspection and mutation must use distinct exact trust with attached boundaries."
  }
  assert {
    # Keeping every action/resource/condition value as an array is a conservative
    # upper bound on the provider's JSON, which collapses one-element arrays.
    condition = alltrue([for policy in data.aws_iam_policy_document.job_recovery : length(jsonencode({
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
    error_message = "Each complete recovery grant/boundary must fit the managed-policy limit."
  }
}
run "inspection_cannot_write_or_operate_tasks" {
  command = plan
  assert {
    condition = alltrue([for action in flatten([for statement in data.aws_iam_policy_document.job_recovery["reports/inspect"].statement : tolist(statement.actions)]) :
      contains(["dynamodb:GetItem", "dynamodb:DescribeTable", "dynamodb:Scan", "kms:Decrypt", "kms:DescribeKey", "ecs:ListTasks", "ecs:DescribeTasks", "s3:GetObjectVersion"], action)
    ])
    error_message = "The inspection role must remain read-only."
  }
  assert {
    condition = alltrue([for statement in data.aws_iam_policy_document.job_recovery["reports/inspect"].statement : (
      one(statement.resources) == "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-reports-job-execution-ledger" &&
      length([for condition in statement.condition : condition if condition.variable == "dynamodb:Select" && one(condition.values) == "SPECIFIC_ATTRIBUTES"]) == 1 &&
      length([for condition in statement.condition : condition if condition.variable == "dynamodb:Attributes" && condition.test == "ForAllValues:StringEquals" && !contains(condition.values, "intent_json")]) == 1
    ) if contains(statement.actions, "dynamodb:Scan")])
    error_message = "Discovery must project safe metadata from the exact ledger."
  }
}
run "mutation_has_no_initialization_deletion_or_source_write" {
  command = plan
  assert {
    condition = alltrue([for statement in data.aws_iam_policy_document.job_recovery["reports/mutate"].statement :
      length(setintersection(statement.actions, toset(["dynamodb:DeleteItem", "ecs:RunTask", "ecs:StopTask", "iam:PassRole", "dynamodb:Scan"]))) == 0
    ])
    error_message = "Recovery must not gain task, deletion, scanning or role-passing authority."
  }
  assert {
    condition = alltrue([for statement in data.aws_iam_policy_document.job_recovery["reports/mutate"].statement : (
      one(statement.resources) == "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-reports-job-execution-ledger" &&
      length([for condition in statement.condition : condition if condition.variable == "dynamodb:EnclosingOperation" && contains(condition.values, "TransactWriteItems")]) == 1 &&
      length([for condition in statement.condition : condition if condition.variable == "dynamodb:LeadingKeys" && condition.test == "ForAllValues:StringLike" && !contains(condition.values, "gate:v1:*")]) == 1
    ) if contains(statement.actions, "dynamodb:UpdateItem")])
    error_message = "Ledger updates must require transactions and cannot modify the gate."
  }
  assert {
    condition = alltrue([for statement in data.aws_iam_policy_document.job_recovery["reports/mutate"].statement :
      length([for condition in statement.condition : condition if condition.variable == "dynamodb:LeadingKeys" && condition.test == "ForAllValues:StringLike" && one(condition.values) == "task:v1:*"]) == 1
    if contains(statement.actions, "dynamodb:PutItem")])
    error_message = "Recovery can create only immutable task lookups, never accounting or request records."
  }
  assert {
    condition = one([for statement in data.aws_iam_policy_document.job_recovery["reports/mutate"].statement : one(statement.resources)
    if contains(statement.actions, "s3:PutObject")]) == "arn:aws:s3:::unit-dev-release-plans/job-recovery-evidence/reports/decisions/*"
    error_message = "Recovery must not author its source evidence."
  }
  assert {
    condition = length([for statement in data.aws_iam_policy_document.artifact_bucket.statement : statement if(
      statement.effect == "Deny" && contains(statement.actions, "s3:PutObject") &&
      contains(statement.resources, "arn:aws:s3:::unit-dev-release-plans/job-recovery-evidence/reports/sources/*") &&
      length([for condition in statement.condition : condition if condition.test == "ArnNotEqualsIfExists" && condition.variable == "aws:PrincipalArn" && toset(condition.values) == toset(local.administrators)]) == 1
    )]) == 1
    error_message = "The bucket must reserve source evidence writes for protected administrators."
  }
}
run "ecs_and_kms_observations_are_scoped" {
  command = plan
  assert {
    condition = alltrue(flatten([for policy in data.aws_iam_policy_document.job_recovery : [
      for statement in policy.statement : length([for condition in statement.condition : condition if condition.test == "ArnEquals" && condition.variable == "ecs:cluster" && one(condition.values) == "arn:aws:ecs:us-east-1:123456789012:cluster/shared"]) == 1
      if length(setintersection(statement.actions, toset(["ecs:DescribeTasks", "ecs:ListTasks"]))) > 0
    ]]))
    error_message = "ECS observation must stay in the approved cluster."
  }
  assert {
    condition = alltrue(flatten([for policy in data.aws_iam_policy_document.job_recovery : [
      for statement in policy.statement : (
        length([for condition in statement.condition : condition if condition.variable == "kms:ViaService" && contains(["s3.us-east-1.amazonaws.com", "dynamodb.us-east-1.amazonaws.com"], one(condition.values))]) == 1 &&
        length([for condition in statement.condition : condition if condition.variable == "kms:CallerAccount" && one(condition.values) == "123456789012"]) == 1
      ) if anytrue([for action in statement.actions : startswith(action, "kms:")])
    ]]))
    error_message = "KMS access must be service- and account-bound."
  }
}
run "coordinator_does_not_gain_request_reads" {
  command = plan
  assert {
    condition = (
      alltrue([for statement in data.aws_iam_policy_document.job_admission_read["coordinator"].statement : alltrue([
        for condition in statement.condition : !contains(condition.values, "request:v1:*")
      ])]) &&
      !contains(local.controller_role_arns, local.job_recovery_roles["reports/mutate"].arn) &&
      contains(local.coordination_readers, local.job_recovery_roles["reports/inspect"].arn)
    )
    error_message = "Recovery read identities must not widen the coordinator's authority."
  }
}
run "reject_shared_roles" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/platform", inspection_environment = "same", mutation_environment = "same" }
    cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_coordinator_subject" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/platform", inspection_environment = "dev:coordinator", mutation_environment = "recovery" }
    cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_application_apply_subject" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/platform", inspection_environment = "reports-apply", mutation_environment = "recovery" }
    cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_admission_subject" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/platform", inspection_environment = "reports-admission", mutation_environment = "recovery" }
    cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_wildcard_trust" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/*", inspection_environment = "inspect", mutation_environment = "mutate" }
    cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_foreign_cluster" {
  command = plan
  variables { job_recovery = { reports = {
    github      = { repository = "example/platform", inspection_environment = "inspect", mutation_environment = "mutate" }
    cluster_arn = "arn:aws:ecs:us-west-2:123456789012:cluster/shared"
  } } }
  expect_failures = [var.job_recovery]
}
run "reject_recovery_administrator" {
  command = plan
  variables { administrator_role_arns = ["arn:aws:iam::123456789012:role/job-recovery/unit-dev-reports-job-recovery-mutate"] }
  expect_failures = [var.administrator_role_arns]
}

run "reject_missing_admission_registration" {
  command = plan
  variables { job_admission_controllers = {} }
  expect_failures = [var.job_recovery]
}
