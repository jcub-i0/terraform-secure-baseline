# Render IAM policy documents with the real provider's local implementation.
# All runs are plan-only; AWS identity/region inputs are supplied below.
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

variables {
  broker_infrastructure = {
    execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
    broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
  }
  ecs_task_infrastructure = {
    job_keys = ["archive", "report"]
  }
  # These fixtures verify deployment authority, not effective runtime permissions.
  runtime_roles = {
    for suffix in ["archive-ecs-execution", "archive-ecs-task", "report-ecs-execution", "report-ecs-task"] : "unit-dev-demo-${suffix}" => {
      boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
    }
  }
  name_prefix       = "unit-dev-demo"
  environment       = "dev"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github = {
    repository        = "example/platform"
    plan_environment  = "demo-dev-plan"
    apply_environment = "demo-dev-apply"
  }
  backend = {
    bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
    state_object_arn = "arn:aws:s3:::unit-dev-demo-state/application.tfstate"
    lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
    cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  }
}

override_resource {
  target          = aws_iam_policy.deployment["plan"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan"
  }
}
override_resource {
  target          = aws_iam_policy.deployment["apply"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply"
  }
}

override_resource {
  target          = aws_iam_policy.deployment_boundary["plan"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan-boundary" }
}
override_resource {
  target          = aws_iam_policy.deployment_boundary["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-boundary" }
}

override_resource {
  target          = aws_iam_policy.ecs_task_infrastructure["plan"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan-ecs-task-infrastructure" }
}

override_resource {
  target          = aws_iam_policy.ecs_task_infrastructure["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-ecs-task-infrastructure" }
}


run "task_plan_reads_and_exact_metadata_scope" {
  command = plan

  assert {
    condition = (
      toset(flatten([for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["plan"].policy).Statement : s.Action])) == toset([
        "ecs:DescribeTaskDefinition", "ecs:ListTagsForResource", "logs:ListTagsForResource",
      ]) &&
      { for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["plan"].policy).Statement : s.Sid => s }["RegionalTaskDefinitionRead"].Resource == "*" &&
      { for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["plan"].policy).Statement : s.Sid => s }["RegionalTaskDefinitionRead"].Condition.StringEquals["aws:RequestedRegion"] == "us-east-1" &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["plan"].policy).Statement : s.Sid => s }["ApprovedTaskDefinitionConfiguration"].Resource])) == toset([
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-demo-job-archive:*",
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-demo-job-report:*",
      ]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary["plan"].policy).Statement :
        [for a in flatten([s.Action]) : a if startswith(a, "ecs:")] if s.Effect == "Allow"
      ])) == toset(["ecs:DescribeTaskDefinition", "ecs:ListTagsForResource"])
    )
    error_message = "Plan must have regional task-definition reads and exact family metadata access without registration or task-launch authority."
  }

  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      aws_iam_role_policy_attachment.ecs_task_infrastructure[mode].role == aws_iam_role.deployment[mode].name &&
      aws_iam_role_policy_attachment.ecs_task_infrastructure[mode].policy_arn == aws_iam_policy.ecs_task_infrastructure[mode].arn &&
      aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment_boundary[mode].arn &&
      aws_iam_role_policy_attachment.ecs_task_infrastructure[mode].policy_arn != aws_iam_role.deployment[mode].permissions_boundary &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.ecs_task_infrastructure[mode].policy).Statement : s.Sid => s }["ApprovedJobLogGroupConfiguration"].Resource])) == toset([
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev-demo/jobs/archive",
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev-demo/jobs/archive:*",
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev-demo/jobs/report",
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev-demo/jobs/report:*",
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement :
        try(s.Condition.StringEquals["aws:RequestedRegion"], "") == "us-east-1"
        if s.Effect == "Allow" && contains(flatten([s.Action]), "ecs:DescribeTaskDefinition")
      ])
    )])
    error_message = "Both roles need separate exact grants, both job-log ARN forms and a regional read ceiling."
  }
}

run "task_apply_registers_retained_revisions_without_launch_or_retirement" {
  command = plan

  assert {
    condition = (
      toset(flatten([{ for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["apply"].policy).Statement : s.Sid => s }["ApprovedTaskDefinitionConfiguration"].Action])) == toset([
        "ecs:ListTagsForResource", "ecs:RegisterTaskDefinition", "ecs:TagResource", "ecs:UntagResource",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["apply"].policy).Statement : s.Sid => s }["ApprovedTaskDefinitionConfiguration"].Resource])) == toset([
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-demo-job-archive:*",
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-demo-job-report:*",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["apply"].policy).Statement : s.Sid => s }["ApprovedJobLogGroupConfiguration"].Action])) == toset([
        "logs:ListTagsForResource", "logs:CreateLogGroup", "logs:DeleteLogGroup",
        "logs:PutRetentionPolicy", "logs:DeleteRetentionPolicy", "logs:AssociateKmsKey",
        "logs:TagResource", "logs:UntagResource",
      ]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary["apply"].policy).Statement :
        [for a in flatten([s.Action]) : a if startswith(a, "ecs:")] if s.Effect == "Allow"
      ])) == toset(["ecs:DescribeTaskDefinition", "ecs:ListTagsForResource", "ecs:RegisterTaskDefinition", "ecs:*TagResource"])
    )
    error_message = "Apply must register and tag only approved families and configure exact job log groups; the ceiling must omit ECS launch, service and retirement grants."
  }

  assert {
    condition = (
      { for s in jsondecode(data.aws_iam_policy_document.runtime_iam["apply"].json).Statement : s.Condition.StringEquals["iam:PassedToService"] => toset(flatten([s.Resource])) if s.Action == "iam:PassRole" } == {
        "ecs-tasks.amazonaws.com" = toset([
          "arn:aws:iam::123456789012:role/unit-dev-demo-archive-ecs-execution",
          "arn:aws:iam::123456789012:role/unit-dev-demo-archive-ecs-task",
          "arn:aws:iam::123456789012:role/unit-dev-demo-report-ecs-execution",
          "arn:aws:iam::123456789012:role/unit-dev-demo-report-ecs-task",
        ])
      } &&
      alltrue([for mode in ["plan", "apply"] : alltrue([
        for action in ["ecs:RunTask", "ecs:StartTask", "ecs:ExecuteCommand", "sts:AssumeRole", "lambda:Invoke*"] :
        contains(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement : s.Action if s.Effect == "Deny"]), action)
      ])]) &&
      alltrue([for s in jsondecode(aws_iam_policy.ecs_task_infrastructure["apply"].policy).Statement :
        alltrue([for action in flatten([s.Action]) : startswith(action, "ecs:") || startswith(action, "logs:")])
      ])
    )
    error_message = "Reuse only service-conditioned registered ECS roles, preserve direct-execution denials, and add no KMS or application-data grants."
  }
}

run "reject_missing_ecs_execution" {
  command = plan
  variables {
    runtime_roles = { for name, role in var.runtime_roles : name => role if name != "unit-dev-demo-archive-ecs-execution" }
  }
  expect_failures = [var.ecs_task_infrastructure]
}

run "reject_missing_ecs_task" {
  command = plan
  variables {
    runtime_roles = { for name, role in var.runtime_roles : name => role if name != "unit-dev-demo-archive-ecs-task" }
  }
  expect_failures = [var.ecs_task_infrastructure]
}

run "reject_wildcard_job" {
  command = plan
  variables {
    ecs_task_infrastructure = { job_keys = ["*"] }
  }
  expect_failures = [var.ecs_task_infrastructure]
}

run "reject_empty_jobs" {
  command = plan
  variables {
    ecs_task_infrastructure = { job_keys = [] }
  }
  expect_failures = [var.ecs_task_infrastructure]
}

run "reject_null_jobs" {
  command = plan
  variables {
    ecs_task_infrastructure = { job_keys = null }
  }
  expect_failures = [var.ecs_task_infrastructure]
}
