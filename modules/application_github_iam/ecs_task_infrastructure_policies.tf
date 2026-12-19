data "aws_iam_policy_document" "ecs_task_infrastructure" {
  for_each = var.ecs_task_infrastructure == null ? {} : local.deployment_environments

  # ECS cannot restrict DescribeTaskDefinition to a task family. Regional reads
  # include other task definitions; secrets must be references, not environment values.
  statement {
    sid       = "RegionalTaskDefinitionRead"
    effect    = "Allow"
    actions   = ["ecs:DescribeTaskDefinition"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.region]
    }
  }

  # Revisions are assigned by ECS, so only the revision segment is wildcarded.
  # Deregistration is intentionally absent: protected deployments retain revisions
  # with ecs_task.retain_task_definitions and use separate protected cleanup.
  statement {
    sid    = "ApprovedTaskDefinitionConfiguration"
    effect = "Allow"
    actions = concat([
      "ecs:ListTagsForResource",
      ], each.key == "apply" ? [
      "ecs:RegisterTaskDefinition", "ecs:TagResource", "ecs:UntagResource",
    ] : [])
    resources = concat(local.ecs_task_definition_arns, each.key == "plan" && local.release_service != null ? [local.service_family] : [])
  }

  dynamic "statement" {
    for_each = each.key == "plan" && local.release_service != null ? [local.service_arn] : []
    content {
      sid       = "ReadApprovedService"
      effect    = "Allow"
      actions   = ["ecs:DescribeServices", "ecs:ListTagsForResource"]
      resources = [statement.value]
    }
  }

  # Regional DescribeLogGroups is already supplied by broker infrastructure.
  # Tagging uses the ARN without :*, while other log-group operations use :*.
  statement {
    sid    = "ApprovedJobLogGroupConfiguration"
    effect = "Allow"
    actions = concat([
      "logs:ListTagsForResource",
      ], each.key == "apply" ? [
      "logs:CreateLogGroup", "logs:DeleteLogGroup",
      "logs:PutRetentionPolicy", "logs:DeleteRetentionPolicy",
      "logs:AssociateKmsKey", "logs:TagResource", "logs:UntagResource",
    ] : [])
    resources = concat(
      local.ecs_task_log_group_arns,
      [for arn in local.ecs_task_log_group_arns : "${arn}:*"],
    )
  }
}

resource "aws_iam_policy" "ecs_task_infrastructure" {
  for_each = var.ecs_task_infrastructure == null ? {} : local.deployment_environments

  name   = "${var.name_prefix}-${each.key}-ecs-task-infrastructure"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.ecs_task_infrastructure[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "ecs_task_infrastructure" {
  for_each = var.ecs_task_infrastructure == null ? {} : local.deployment_environments

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = aws_iam_policy.ecs_task_infrastructure[each.key].arn
}
