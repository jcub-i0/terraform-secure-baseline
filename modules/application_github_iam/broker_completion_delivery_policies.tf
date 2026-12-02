data "aws_iam_policy_document" "broker_completion_delivery" {
  for_each = var.broker_completion_delivery == null ? {} : local.deployment_environments

  statement {
    sid    = "CompletionRuleConfiguration"
    effect = "Allow"
    actions = concat([
      "events:DescribeRule", "events:ListTargetsByRule", "events:ListTagsForResource",
      ], each.key == "apply" ? [
      "events:PutRule", "events:DeleteRule", "events:RemoveTargets", "events:TagResource", "events:UntagResource",
    ] : [])
    resources = [local.broker_completion_rule_arn]
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "CompletionQueueTarget"
      effect    = "Allow"
      actions   = ["events:PutTargets"]
      resources = [local.broker_completion_rule_arn]

      # TargetArn covers the destination, not the DLQ or input transformation.
      # Protected deployment must preserve those settings and the ECS pattern.
      condition {
        test     = "ForAllValues:ArnEquals"
        variable = "events:TargetArn"
        values   = [local.broker_completion_queue_arn]
      }
      condition {
        test     = "Null"
        variable = "events:TargetArn"
        values   = ["false"]
      }
    }
  }

  statement {
    sid    = "BrokerFailureAlarmConfiguration"
    effect = "Allow"
    actions = concat([
      "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource",
      ], each.key == "apply" ? [
      "cloudwatch:DeleteAlarms", "cloudwatch:TagResource", "cloudwatch:UntagResource",
    ] : [])
    resources = local.broker_alarm_arns
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "BrokerFailureAlarmActions"
      effect    = "Allow"
      actions   = ["cloudwatch:PutMetricAlarm"]
      resources = local.broker_alarm_arns

      condition {
        test     = "ForAllValues:StringEquals"
        variable = "cloudwatch:AlarmActions"
        values   = [var.broker_completion_delivery.alarm_topic_arn]
      }
      condition {
        test     = "Null"
        variable = "cloudwatch:AlarmActions"
        values   = ["false"]
      }
    }
  }

  statement {
    sid       = "DenySyntheticCompletionSignals"
    effect    = "Deny"
    actions   = ["events:PutEvents", "cloudwatch:PutMetricData", "cloudwatch:SetAlarmState"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "broker_completion_delivery" {
  for_each = var.broker_completion_delivery == null ? {} : local.deployment_environments

  name   = "${var.name_prefix}-${each.key}-broker-completion-delivery"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.broker_completion_delivery[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "broker_completion_delivery" {
  for_each = aws_iam_policy.broker_completion_delivery

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = each.value.arn
}
