resource "aws_iam_role" "protected" {
  for_each = local.protected_jobs

  name                 = "${var.name_prefix}-${each.key}"
  path                 = "/application-deployment/"
  assume_role_policy   = data.aws_iam_policy_document.deployment_trust[each.key].json
  permissions_boundary = aws_iam_policy.protected_boundary[each.key].arn
  tags                 = local.tags
}

# Keep the explicit deployment denials on the identities as well as their
# boundaries. A resource policy must never turn a provider-only job into a
# backend client, even if it grants directly to an assumed-role session.
resource "aws_iam_role_policy" "protected_guard" {
  for_each = local.split_deployment ? toset(["apply", "security", "release", "promotion"]) : toset([])

  name = "${var.name_prefix}-${each.key}-guard"
  role = each.key == "apply" ? aws_iam_role.deployment["apply"].name : aws_iam_role.protected[each.key].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([local.apply_statements.DeploymentDenials], contains(["apply", "release"], each.key) ? [] : [{
      Effect   = "Deny"
      Action   = ["s3:*", "kms:*"]
      Resource = [var.backend.bucket_arn, "${var.backend.bucket_arn}/*", var.backend.cmk_arn]
    }])
  })
}

resource "aws_iam_policy" "protected_boundary" {
  for_each = local.protected_ceilings

  name   = "${var.name_prefix}-${each.key}-boundary"
  path   = "/application-deployment/"
  policy = each.value
  tags   = local.tags

  lifecycle {
    precondition {
      condition     = length(each.value) <= 6144
      error_message = "The ${each.key} permissions boundary exceeds 6,144 characters. Reduce the registered scope."
    }
  }
}

resource "aws_iam_policy" "protected_grant" {
  for_each = local.protected_grants

  name   = "${var.name_prefix}-${each.key}"
  path   = "/application-deployment/"
  policy = each.value
  tags   = local.tags

  lifecycle {
    precondition {
      condition     = length(each.value) <= 6144
      error_message = "The ${each.key} grant exceeds 6,144 characters. Reduce the registered scope."
    }
  }
}

resource "aws_iam_role_policy_attachment" "protected" {
  for_each = local.protected_grants

  role       = each.key == "infrastructure-pass" ? aws_iam_role.deployment["apply"].name : aws_iam_role.protected[each.key].name
  policy_arn = aws_iam_policy.protected_grant[each.key].arn
}
