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
  scheduler_infrastructure = {
    schedule_keys   = ["archive", "report"]
    alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
  }
  # These fixtures verify deployment authority, not effective runtime permissions.
  runtime_roles = {
    for key in ["archive", "report"] : "unit-dev-demo-${key}-scheduler-execution" => {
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
  target          = aws_iam_policy.scheduler_infrastructure["plan"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan-scheduler-infrastructure" }
}

override_resource {
  target          = aws_iam_policy.scheduler_infrastructure["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-scheduler-infrastructure" }
}

run "scheduler_plan_configuration_reads" {
  command = plan

  assert {
    condition = (
      length(aws_iam_policy.scheduler_infrastructure) == 2 &&
      length(aws_iam_policy.broker_completion_delivery) == 0 &&
      alltrue([for mode in ["plan", "apply"] : (
        aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment_boundary[mode].arn &&
        aws_iam_role_policy_attachment.scheduler_infrastructure[mode].role == aws_iam_role.deployment[mode].name &&
        aws_iam_role_policy_attachment.scheduler_infrastructure[mode].policy_arn == aws_iam_policy.scheduler_infrastructure[mode].arn
      )]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.scheduler_infrastructure["plan"].policy).Statement : s.Action if s.Effect == "Allow"])) == toset([
        "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource", "scheduler:GetSchedule",
        "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags",
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource",
      ]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary["plan"].policy).Statement : [
        for a in flatten([s.Action]) : a if startswith(a, "scheduler:")
        ] if s.Effect == "Allow"])) == toset([
        "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource", "scheduler:GetSchedule",
      ])
    )
    error_message = "Scheduler scope must work independently of completion delivery, attach exact grants under the separate boundary and give Plan only Scheduler configuration reads."
  }
}

run "scheduler_apply_exact_resources_and_alarm_destination" {
  command = plan

  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      toset(flatten([{ for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement : s.Sid => s }["SchedulerGroupConfiguration"].Resource])) == toset([
        "arn:aws:scheduler:us-east-1:123456789012:schedule-group/unit-dev-demo-job-schedules",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement : s.Sid => s }["ApprovedScheduleConfiguration"].Resource])) == toset([
        "arn:aws:scheduler:us-east-1:123456789012:schedule/unit-dev-demo-job-schedules/unit-dev-demo-archive",
        "arn:aws:scheduler:us-east-1:123456789012:schedule/unit-dev-demo-job-schedules/unit-dev-demo-report",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement : s.Sid => s }["SchedulerFailureQueueConfiguration"].Resource])) == toset([
        "arn:aws:sqs:us-east-1:123456789012:unit-dev-demo-archive-scheduler-dlq",
        "arn:aws:sqs:us-east-1:123456789012:unit-dev-demo-report-scheduler-dlq",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement : s.Sid => s }["SchedulerFailureAlarmConfiguration"].Resource])) == toset([
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-archive-scheduler-dlq-messages",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-report-scheduler-dlq-messages",
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement :
        alltrue([for r in flatten([s.Resource]) : length(regexall("[*?]", r)) == 0]) if s.Effect == "Allow"
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.scheduler_infrastructure[mode].policy).Statement : s.Sid => s }["DenySyntheticAlarmSignals"].Action])) == toset([
        "cloudwatch:PutMetricData", "cloudwatch:SetAlarmState",
      ]) &&
      alltrue([for a in ["cloudwatch:PutMetricData", "cloudwatch:SetAlarmState", "ecs:RunTask", "lambda:Invoke*", "sqs:*Message*", "sts:AssumeRole"] :
        contains(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement : s.Action if s.Effect == "Deny"]), a)
      ])
    )])
    error_message = "Scheduler grants must select the exact registered schedules, group, queues and alarms; deployment runtime/data and synthetic-signal denials must remain."
  }

  assert {
    condition = (
      toset(flatten([for s in jsondecode(aws_iam_policy.scheduler_infrastructure["apply"].policy).Statement : s.Action if s.Effect == "Allow"])) == toset([
        "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource", "scheduler:CreateScheduleGroup", "scheduler:DeleteScheduleGroup", "scheduler:TagResource", "scheduler:UntagResource",
        "scheduler:GetSchedule", "scheduler:CreateSchedule", "scheduler:UpdateSchedule", "scheduler:DeleteSchedule",
        "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags", "sqs:CreateQueue", "sqs:DeleteQueue", "sqs:SetQueueAttributes", "sqs:TagQueue", "sqs:UntagQueue",
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource", "cloudwatch:DeleteAlarms", "cloudwatch:TagResource", "cloudwatch:UntagResource", "cloudwatch:PutMetricAlarm",
      ]) &&
      { for s in jsondecode(aws_iam_policy.scheduler_infrastructure["apply"].policy).Statement : s.Sid => s }["SchedulerFailureAlarmActions"].Condition == {
        "ForAllValues:StringEquals" = { "cloudwatch:AlarmActions" = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms" }
        Null                        = { "cloudwatch:AlarmActions" = "false" }
      } &&
      alltrue([for s in jsondecode(aws_iam_policy.scheduler_infrastructure["apply"].policy).Statement :
        s.Sid == "SchedulerFailureAlarmActions" if contains(flatten([s.Action]), "cloudwatch:PutMetricAlarm") && s.Effect == "Allow"
      ]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.runtime_iam["apply"].policy).Statement : s.Resource if contains(flatten([s.Action]), "iam:PassRole") && s.Effect == "Allow"])) == toset([
        "arn:aws:iam::123456789012:role/unit-dev-demo-archive-scheduler-execution",
        "arn:aws:iam::123456789012:role/unit-dev-demo-report-scheduler-execution",
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.runtime_iam["apply"].policy).Statement :
        s.Condition.StringEquals["iam:PassedToService"] == "scheduler.amazonaws.com" if contains(flatten([s.Action]), "iam:PassRole") && s.Effect == "Allow"
      ])
    )
    error_message = "Apply must have only approved lifecycle actions, destination-constrained alarm writes and existing exact Scheduler PassRole authority."
  }
}

run "reject_unregistered_schedule_role" {
  command = plan
  variables {
    scheduler_infrastructure = {
      schedule_keys   = ["unknown"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }
  }
  expect_failures = [var.scheduler_infrastructure]
}

run "reject_wildcard_schedule_key" {
  command = plan
  variables {
    scheduler_infrastructure = {
      schedule_keys   = ["*"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }
  }
  expect_failures = [var.scheduler_infrastructure]
}

run "reject_empty_schedule_scope" {
  command = plan
  variables {
    scheduler_infrastructure = {
      schedule_keys   = []
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }
  }
  expect_failures = [var.scheduler_infrastructure]
}

run "reject_foreign_scheduler_alarm_topic" {
  command = plan
  variables {
    scheduler_infrastructure = {
      schedule_keys   = ["archive"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:999999999999:unit-approved-alarms"
    }
  }
  expect_failures = [var.scheduler_infrastructure]
}

run "reject_wildcard_scheduler_alarm_topic" {
  command = plan
  variables {
    scheduler_infrastructure = {
      schedule_keys   = ["archive"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-*"
    }
  }
  expect_failures = [var.scheduler_infrastructure]
}
