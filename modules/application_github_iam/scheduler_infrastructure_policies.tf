data "aws_iam_policy_document" "scheduler_infrastructure" {
  for_each = var.scheduler_infrastructure == null ? {} : local.deployment_environments

  statement {
    sid    = "SchedulerGroupConfiguration"
    effect = "Allow"
    actions = concat([
      "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource",
      ], each.key == "apply" ? [
      "scheduler:CreateScheduleGroup", "scheduler:DeleteScheduleGroup",
      "scheduler:TagResource", "scheduler:UntagResource",
    ] : [])
    resources = [local.scheduler_group_arn]
  }

  # Scheduler has no target-ARN or disabled-state condition key. Protected
  # configuration and the registered execution roles' boundaries constrain delivery.
  statement {
    sid    = "ApprovedScheduleConfiguration"
    effect = "Allow"
    actions = concat([
      "scheduler:GetSchedule",
      ], each.key == "apply" ? [
      "scheduler:CreateSchedule", "scheduler:UpdateSchedule", "scheduler:DeleteSchedule",
    ] : [])
    resources = local.scheduler_schedule_arns
  }

  statement {
    sid    = "SchedulerFailureQueueConfiguration"
    effect = "Allow"
    actions = concat([
      "sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags",
      ], each.key == "apply" ? [
      "sqs:CreateQueue", "sqs:DeleteQueue", "sqs:SetQueueAttributes", "sqs:TagQueue", "sqs:UntagQueue",
    ] : [])
    resources = local.scheduler_dlq_arns
  }

  statement {
    sid    = "SchedulerFailureAlarmConfiguration"
    effect = "Allow"
    actions = concat([
      "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource",
      ], each.key == "apply" ? [
      "cloudwatch:DeleteAlarms", "cloudwatch:TagResource", "cloudwatch:UntagResource",
    ] : [])
    resources = local.scheduler_alarm_arns
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "SchedulerFailureAlarmActions"
      effect    = "Allow"
      actions   = ["cloudwatch:PutMetricAlarm"]
      resources = local.scheduler_alarm_arns

      condition {
        test     = "ForAllValues:StringEquals"
        variable = "cloudwatch:AlarmActions"
        values   = [var.scheduler_infrastructure.alarm_topic_arn]
      }
      condition {
        test     = "Null"
        variable = "cloudwatch:AlarmActions"
        values   = ["false"]
      }
    }
  }

  statement {
    sid       = "DenySyntheticAlarmSignals"
    effect    = "Deny"
    actions   = ["cloudwatch:PutMetricData", "cloudwatch:SetAlarmState"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "scheduler_infrastructure" {
  for_each = var.scheduler_infrastructure == null ? {} : local.deployment_environments

  name   = "${var.name_prefix}-${each.key}-scheduler-infrastructure"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.scheduler_infrastructure[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "scheduler_infrastructure" {
  for_each = aws_iam_policy.scheduler_infrastructure

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = each.value.arn
}
