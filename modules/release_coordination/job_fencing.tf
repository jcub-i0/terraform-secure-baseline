resource "aws_iam_role" "job_fencing" {
  for_each             = local.fencing_roles
  name                 = each.value.name
  path                 = "/job-fencing/"
  assume_role_policy   = data.aws_iam_policy_document.job_fencing_trust[each.key].json
  permissions_boundary = aws_iam_policy.job_fencing[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "job_fencing" {
  for_each = local.fencing_roles
  name     = each.value.name
  path     = "/job-fencing/"
  policy   = data.aws_iam_policy_document.job_fencing[each.key].json
  tags     = local.tags
}

resource "aws_iam_role_policy_attachment" "job_fencing" {
  for_each   = local.fencing_roles
  role       = aws_iam_role.job_fencing[each.key].name
  policy_arn = aws_iam_policy.job_fencing[each.key].arn
}
