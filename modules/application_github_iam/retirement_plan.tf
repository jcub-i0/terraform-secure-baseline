# A separate subject cannot exchange its OIDC token for the execution role.
resource "aws_iam_role" "retirement_plan" {
  count                = var.retirement_plan_environment == null ? 0 : 1
  name                 = "${var.name_prefix}-retire-plan"
  path                 = "/application-deployment/"
  assume_role_policy   = data.aws_iam_policy_document.retirement_plan_trust[0].json
  permissions_boundary = local.deployment_boundary_enabled ? aws_iam_policy.deployment_boundary["plan"].arn : aws_iam_policy.deployment["plan"].arn
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "retirement_plan" {
  for_each   = local.retirement_plan_policy_arns
  role       = aws_iam_role.retirement_plan[0].name
  policy_arn = each.value
}
