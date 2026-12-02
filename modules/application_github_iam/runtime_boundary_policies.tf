# These documents come from protected account-bootstrap configuration, never
# application state or ordinary application CI. Use aws_iam_policy_document in
# the calling configuration to describe each independently approved ceiling.
data "aws_iam_policy_document" "runtime_boundary" {
  for_each = var.runtime_roles

  source_policy_documents = [each.value.boundary_policy_json]

  # Omit Sids so these mandatory restrictions cannot replace or be replaced by
  # caller-supplied statements with matching IDs during document composition.
  statement {
    effect    = "Deny"
    actions   = ["lambda:Invoke*"]
    resources = [local.broker_function_arn, "${local.broker_function_arn}:*"]
  }

  dynamic "statement" {
    for_each = length(local.runtime_launcher_role_arns) > 0 ? [true] : []

    content {
      effect    = "Deny"
      actions   = ["sts:AssumeRole"]
      resources = local.runtime_launcher_role_arns

      # Other runtime roles are denied unconditionally. The broker must use
      # credentials from its own function; missing context also triggers Deny.
      dynamic "condition" {
        for_each = each.key == "${var.name_prefix}-job-broker-execution" ? [true] : []

        content {
          test     = "ArnNotEqualsIfExists"
          variable = "lambda:SourceFunctionArn"
          values   = [local.broker_function_arn]
        }
      }
    }
  }
}

resource "aws_iam_policy" "runtime_boundary" {
  for_each = var.runtime_roles

  name   = "${each.key}-boundary"
  path   = "/application-runtime/"
  policy = data.aws_iam_policy_document.runtime_boundary[each.key].json
  tags   = local.tags
}
