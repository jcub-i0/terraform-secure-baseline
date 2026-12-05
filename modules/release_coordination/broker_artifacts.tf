resource "aws_iam_role" "broker_publisher" {
  for_each             = local.broker_publishers
  name                 = each.value.name
  path                 = "/release-artifacts/"
  assume_role_policy   = data.aws_iam_policy_document.broker_publisher_trust[each.key].json
  permissions_boundary = aws_iam_policy.broker_publisher[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "broker_publisher" {
  for_each = local.broker_publishers
  name     = each.value.name
  path     = "/release-artifacts/"
  policy   = data.aws_iam_policy_document.broker_publisher[each.key].json
  tags     = local.tags
}

resource "aws_iam_role_policy_attachment" "broker_publisher" {
  for_each   = local.broker_publishers
  role       = aws_iam_role.broker_publisher[each.key].name
  policy_arn = aws_iam_policy.broker_publisher[each.key].arn
}
