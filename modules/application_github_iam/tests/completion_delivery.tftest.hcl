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
  broker_completion_delivery = {
    alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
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

run "completion_plan_reads_and_optional_boundary" {
  command = plan

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 0 &&
      length(aws_iam_policy.broker_completion_delivery) == 2 &&
      alltrue([for mode in ["plan", "apply"] : (
        aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment_boundary[mode].arn &&
        aws_iam_role_policy_attachment.broker_completion_delivery[mode].role == aws_iam_role.deployment[mode].name &&
        aws_iam_role_policy_attachment.deployment[mode].policy_arn != aws_iam_policy.deployment_boundary[mode].arn
      )]) &&
      toset(flatten([for s in jsondecode(aws_iam_policy.broker_completion_delivery["plan"].policy).Statement : s.Action if s.Effect == "Allow"])) == toset([
        "events:DescribeRule", "events:ListTargetsByRule", "events:ListTagsForResource",
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource",
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary["apply"].policy).Statement :
        alltrue([for a in flatten([s.Action]) : !startswith(a, "iam:")]) if s.Effect == "Allow"
      ])
    )
    error_message = "Completion scope must work without runtime roles, use the separate ceiling, grant Plan only configuration reads and introduce no runtime IAM authority."
  }
}

run "completion_apply_scope_and_destination_conditions" {
  command = plan

  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      toset(flatten([{ for s in jsondecode(aws_iam_policy.broker_completion_delivery[mode].policy).Statement : s.Sid => s }["CompletionRuleConfiguration"].Resource])) == toset([
        "arn:aws:events:us-east-1:123456789012:rule/unit-dev-demo-job-broker-completion",
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.broker_completion_delivery[mode].policy).Statement : s.Sid => s }["BrokerFailureAlarmConfiguration"].Resource])) == toset([
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-broker-processing-dlq-messages",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-completion-processing-dlq-messages",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-completion-delivery-dlq-messages",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-completion-dlq-delivery-failed",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-launch-rejected",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-recovery-attention",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-task-failure",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-broker-fault",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-broker-errors",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-broker-throttles",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-requests-queue-age",
        "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-demo-job-completion-queue-age",
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.broker_completion_delivery[mode].policy).Statement : !contains(flatten([s.Resource]), "*") if s.Effect == "Allow"]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.broker_completion_delivery[mode].policy).Statement : s.Sid => s }["DenySyntheticCompletionSignals"].Action])) == toset([
        "events:PutEvents", "cloudwatch:PutMetricData", "cloudwatch:SetAlarmState",
      ])
    )])
    error_message = "Delivery grants must select the exact default-bus rule and approved broker alarms and deny synthetic signals."
  }

  assert {
    condition = (
      toset(flatten([for s in jsondecode(aws_iam_policy.broker_completion_delivery["apply"].policy).Statement : s.Action if s.Effect == "Allow"])) == toset([
        "events:DescribeRule", "events:ListTargetsByRule", "events:ListTagsForResource", "events:PutRule", "events:DeleteRule", "events:RemoveTargets", "events:TagResource", "events:UntagResource", "events:PutTargets",
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource", "cloudwatch:DeleteAlarms", "cloudwatch:TagResource", "cloudwatch:UntagResource", "cloudwatch:PutMetricAlarm",
      ]) &&
      { for s in jsondecode(aws_iam_policy.broker_completion_delivery["apply"].policy).Statement : s.Sid => s }["CompletionQueueTarget"].Condition == {
        "ForAllValues:ArnEquals" = { "events:TargetArn" = "arn:aws:sqs:us-east-1:123456789012:unit-dev-demo-job-broker-completion" }
        Null                     = { "events:TargetArn" = "false" }
      } &&
      { for s in jsondecode(aws_iam_policy.broker_completion_delivery["apply"].policy).Statement : s.Sid => s }["BrokerFailureAlarmActions"].Condition == {
        "ForAllValues:StringEquals" = { "cloudwatch:AlarmActions" = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms" }
        Null                        = { "cloudwatch:AlarmActions" = "false" }
      } &&
      alltrue([for s in jsondecode(aws_iam_policy.broker_completion_delivery["apply"].policy).Statement :
        s.Sid == "CompletionQueueTarget" if contains(flatten([s.Action]), "events:PutTargets") && s.Effect == "Allow"
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.broker_completion_delivery["apply"].policy).Statement :
        s.Sid == "BrokerFailureAlarmActions" if contains(flatten([s.Action]), "cloudwatch:PutMetricAlarm") && s.Effect == "Allow"
      ])
    )
    error_message = "Apply must have only the reviewed lifecycle actions; target and alarm writes require every supplied destination to match, with missing context rejected."
  }
}

run "reject_completion_without_broker_scope" {
  command = plan
  variables { broker_infrastructure = null }
  expect_failures = [var.broker_completion_delivery]
}

run "reject_foreign_alarm_topic" {
  command = plan
  variables {
    broker_completion_delivery = { alarm_topic_arn = "arn:aws:sns:us-east-1:999999999999:unit-approved-alarms" }
  }
  expect_failures = [var.broker_completion_delivery]
}

run "reject_wildcard_alarm_topic" {
  command = plan
  variables {
    broker_completion_delivery = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-*" }
  }
  expect_failures = [var.broker_completion_delivery]
}

run "metric_filter_authority_is_configuration_only" {
  command = plan
  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      toset(flatten([{ for s in jsondecode(aws_iam_policy.deployment[mode].policy).Statement : s.Sid => s }["BrokerMetricFilterConfiguration"].Resource])) == toset([
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/unit-dev-demo-job-broker:*"
      ]) &&
      toset(flatten([{ for s in jsondecode(aws_iam_policy.deployment[mode].policy).Statement : s.Sid => s }["BrokerMetricFilterConfiguration"].Action])) == toset(concat(
        ["logs:DescribeMetricFilters"], mode == "apply" ? ["logs:PutMetricFilter", "logs:DeleteMetricFilter"] : []
      )) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment[mode].policy).Statement :
        !contains(flatten([s.Action]), "logs:PutLogEvents") if s.Effect == "Allow"
      ]) &&
      alltrue([for action in concat(["logs:DescribeMetricFilters"], mode == "apply" ? ["logs:PutMetricFilter", "logs:DeleteMetricFilter"] : []) :
        contains(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement : s.Action if s.Effect == "Allow"]), mode == "apply" ? "logs:*MetricFilter*" : action)
      ])
    )])
    error_message = "Plan reads and Apply manages filters only on the exact broker log group; the boundary must permit those configuration actions without granting event injection."
  }
}
