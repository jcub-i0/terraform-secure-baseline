data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  deployment_environments = {
    plan  = var.github.plan_environment
    apply = var.github.apply_environment
  }

  tags = {
    Name        = var.name_prefix
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_iam_role" "deployment" {
  for_each = local.deployment_environments

  name               = "${var.name_prefix}-${each.key}"
  path               = "/application-deployment/"
  assume_role_policy = data.aws_iam_policy_document.deployment_trust[each.key].json

  # Initial ceiling permits backend IO only. Deployment grants and independently
  # governed runtime-role ceilings are the following implementation step.
  permissions_boundary = aws_iam_policy.deployment[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "deployment" {
  for_each = local.deployment_environments

  name   = "${var.name_prefix}-${each.key}"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.deployment_permissions[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "deployment" {
  for_each = local.deployment_environments

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = aws_iam_policy.deployment[each.key].arn
}