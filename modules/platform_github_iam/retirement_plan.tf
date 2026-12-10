resource "aws_iam_role" "foundation_retirement_plan" {
  count                = try(var.foundation_retirement.plan_environment, null) == null ? 0 : 1
  name                 = "${local.retirement_role_name}-plan"
  path                 = "/foundation-retirement/"
  assume_role_policy   = data.aws_iam_policy_document.foundation_retirement_plan_trust[0].json
  permissions_boundary = aws_iam_policy.foundation_retirement_plan[0].arn
}
resource "aws_iam_policy" "foundation_retirement_plan" {
  count  = try(var.foundation_retirement.plan_environment, null) == null ? 0 : 1
  name   = "${local.retirement_role_name}-plan"
  path   = "/foundation-retirement/"
  policy = data.aws_iam_policy_document.foundation_retirement_plan[0].json
  lifecycle {
    precondition {
      condition     = length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_plan[0].json))) <= 6144
      error_message = "Retirement Plan policy exceeds the managed-policy limit; review exact scope without broadening authority."
    }
  }
}
resource "aws_iam_role_policy_attachment" "foundation_retirement_plan" {
  count      = try(var.foundation_retirement.plan_environment, null) == null ? 0 : 1
  role       = aws_iam_role.foundation_retirement_plan[0].name
  policy_arn = aws_iam_policy.foundation_retirement_plan[0].arn
}
