resource "aws_iam_role" "job_recovery" {
  for_each             = local.job_recovery_roles
  name                 = each.value.name
  path                 = "/job-recovery/"
  assume_role_policy   = data.aws_iam_policy_document.job_recovery_trust[each.key].json
  permissions_boundary = aws_iam_policy.job_recovery[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "job_recovery" {
  for_each = local.job_recovery_roles
  name     = each.value.name
  path     = "/job-recovery/"
  policy   = data.aws_iam_policy_document.job_recovery[each.key].json
  tags     = local.tags
}

resource "aws_iam_role_policy_attachment" "job_recovery" {
  for_each   = local.job_recovery_roles
  role       = aws_iam_role.job_recovery[each.key].name
  policy_arn = aws_iam_policy.job_recovery[each.key].arn
}
