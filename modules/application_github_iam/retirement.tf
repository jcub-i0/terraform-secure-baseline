resource "aws_iam_role" "retirement" {
  count = var.retirement_environment == null ? 0 : 1

  name                 = "${var.name_prefix}-retire"
  path                 = "/application-deployment/"
  assume_role_policy   = data.aws_iam_policy_document.retirement_trust[0].json
  permissions_boundary = local.split_deployment ? aws_iam_policy.protected_boundary["retire"].arn : aws_iam_role.deployment["apply"].permissions_boundary
  tags                 = local.tags
}

# Reuse existing grants under the retirement ceiling. Never attach a specialist boundary as a grant.
resource "aws_iam_role_policy_attachment" "retirement" {
  for_each = local.retirement_policy_arns

  role       = aws_iam_role.retirement[0].name
  policy_arn = each.value
}

# A role-local explicit Deny preserves quarantine without duplicating the
# existing managed boundary or consuming another managed-policy attachment.
resource "aws_iam_role_policy" "retirement_fence" {
  count = var.retirement_environment == null ? 0 : 1

  name   = "${var.name_prefix}-retire-fence-guard"
  role   = aws_iam_role.retirement[0].id
  policy = data.aws_iam_policy_document.retirement_fence[0].json
}
