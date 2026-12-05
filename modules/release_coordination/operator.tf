resource "aws_iam_role" "operator" {
  count                = var.operator_github == null ? 0 : 1
  name                 = local.operator_role_name
  path                 = "/release-coordination/"
  assume_role_policy   = data.aws_iam_policy_document.operator_trust[0].json
  permissions_boundary = aws_iam_policy.operator[0].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "operator" {
  count  = var.operator_github == null ? 0 : 1
  name   = local.operator_role_name
  path   = "/release-coordination/"
  policy = data.aws_iam_policy_document.operator_permissions[0].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "operator" {
  count      = var.operator_github == null ? 0 : 1
  role       = aws_iam_role.operator[0].name
  policy_arn = aws_iam_policy.operator[0].arn
}
