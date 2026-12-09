data "aws_iam_policy_document" "retirement_trust" {
  count = var.retirement_environment == null ? 0 : 1

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github.repository}:environment:${replace(var.retirement_environment, ":", "%3A")}"]
    }
  }
}

data "aws_iam_policy_document" "retirement_fence" {
  count = var.retirement_environment == null ? 0 : 1

  # Retirement execution cannot restore authority to a quarantined writer.
  statement {
    effect    = "Deny"
    actions   = ["iam:DetachRolePolicy"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = ["arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSDenyAll"]
    }
  }
}
