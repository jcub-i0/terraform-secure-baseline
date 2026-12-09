# Account bootstrap owns both grants and ceiling; foundation state owns neither.
resource "aws_iam_role" "foundation_retirement" {
  count = var.foundation_retirement == null ? 0 : 1

  name                 = local.retirement_role_name
  path                 = "/foundation-retirement/"
  assume_role_policy   = data.aws_iam_policy_document.foundation_retirement_trust[0].json
  permissions_boundary = aws_iam_policy.foundation_retirement_boundary[0].arn
}

resource "aws_iam_policy" "foundation_retirement_boundary" {
  count = var.foundation_retirement == null ? 0 : 1

  name   = "${local.retirement_role_name}-boundary"
  path   = "/foundation-retirement/"
  policy = data.aws_iam_policy_document.foundation_retirement_boundary[0].json

  lifecycle {
    precondition {
      condition     = length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_boundary[0].json))) <= 6144
      error_message = "Retirement boundary exceeds the managed-policy limit; review/compact the policy without broadening authority."
    }
  }
}

# Group exact grants without duplicating the resource inventory in the ceiling.
resource "aws_iam_policy" "foundation_retirement_grants" {
  for_each = merge(
    { for group, scopes in local.retirement_grant_groups : group => data.aws_iam_policy_document.foundation_retirement_group[group].json },
    var.foundation_retirement == null ? {} : { support = data.aws_iam_policy_document.foundation_retirement_support[0].json },
  )

  name   = "${local.retirement_role_name}-${each.key}"
  path   = "/foundation-retirement/"
  policy = each.value

  lifecycle {
    precondition {
      condition     = length(jsonencode(jsondecode(each.value))) <= 6144
      error_message = "Retirement grant exceeds the managed-policy limit; reduce the approved scope or review policy grouping."
    }
  }
}

resource "aws_iam_role_policy_attachment" "foundation_retirement" {
  for_each = aws_iam_policy.foundation_retirement_grants

  role       = aws_iam_role.foundation_retirement[0].name
  policy_arn = each.value.arn
}

# Explicit data/resource denials remain effective alongside any other grant.
# The boundary prevents the executor from removing or replacing this guard.
resource "aws_iam_role_policy" "foundation_retirement_guard" {
  count = var.foundation_retirement == null ? 0 : 1

  name   = "retirement-resource-guard"
  role   = aws_iam_role.foundation_retirement[0].id
  policy = data.aws_iam_policy_document.foundation_retirement_guard[0].json

  lifecycle {
    precondition {
      condition     = length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_guard[0].json))) <= 10240
      error_message = "Retirement resource guard exceeds the role inline-policy limit; review protected inventory without dropping protections."
    }
  }
}
