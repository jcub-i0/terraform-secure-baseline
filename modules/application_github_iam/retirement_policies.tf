data "aws_iam_policy_document" "retirement_trust" {
  count = var.retirement_environment == null ? 0 : 1

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github.repository}:environment:${replace(var.retirement_environment, ":", "%3A")}"]
    }
  }
}

data "aws_iam_policy_document" "retirement_fence" {
  count = var.retirement_environment == null ? 0 : 1

  # Retirement execution cannot restore authority to a quarantined writer.
  statement {
    effect    = "Deny"
    actions   = ["iam:DetachRolePolicy"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = ["arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSDenyAll"]
    }
  }

  # Retirement reuses managed policies for their exact resource and condition
  # bindings. Independently exclude ordinary deployment writes from the role.
  dynamic "statement" {
    for_each = local.split_deployment ? [true] : []
    content {
      effect = "Deny"
      not_actions = [
        "s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:GetObjectVersion", "s3:ListBucket", "s3:GetBucketLocation",
        "kms:DescribeKey", "kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey",
        "iam:GetRole", "iam:GetRolePolicy", "iam:GetPolicy", "iam:GetPolicyVersion", "iam:List*",
        "iam:DeleteRole", "iam:DeleteRolePolicy", "iam:DetachRolePolicy",
        "sqs:GetQueue*", "sqs:ListQueueTags", "sqs:DeleteQueue", "sqs:SetQueueAttributes",
        "dynamodb:Describe*", "dynamodb:ListTagsOfResource", "dynamodb:DeleteTable", "dynamodb:UpdateTable",
        "logs:Describe*", "logs:ListTagsForResource", "logs:DeleteLogGroup", "logs:DeleteMetricFilter", "logs:DeleteRetentionPolicy",
        "lambda:GetFunction*", "lambda:GetEventSourceMapping", "lambda:List*", "lambda:DeleteFunction", "lambda:DeleteEventSourceMapping",
        "events:DescribeRule", "events:List*", "events:RemoveTargets", "events:DeleteRule",
        "scheduler:GetSchedule", "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource", "scheduler:DeleteSchedule", "scheduler:DeleteScheduleGroup",
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource", "cloudwatch:DeleteAlarms",
        "ecs:DescribeTaskDefinition", "ecs:ListTagsForResource",
      ]
      resources = ["*"]
    }
  }
}
