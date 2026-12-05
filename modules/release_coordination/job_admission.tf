resource "aws_iam_role" "job_admission" {
  for_each             = local.job_controllers
  name                 = each.value.name
  path                 = "/job-admission/"
  assume_role_policy   = data.aws_iam_policy_document.job_admission_trust[each.key].json
  permissions_boundary = aws_iam_policy.job_admission[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "job_admission" {
  for_each = local.job_controllers
  name     = each.value.name
  path     = "/job-admission/"
  policy   = data.aws_iam_policy_document.job_admission[each.key].json
  tags     = local.tags
}

resource "aws_iam_role_policy_attachment" "job_admission" {
  for_each   = local.job_controllers
  role       = aws_iam_role.job_admission[each.key].name
  policy_arn = aws_iam_policy.job_admission[each.key].arn
}
