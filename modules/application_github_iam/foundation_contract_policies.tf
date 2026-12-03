# Account bootstrap can authorize the exact parameter before foundation creates
# it. Plan reads publication data; a separate protected coordinator owns approval.
data "aws_iam_policy_document" "foundation_contract" {
  count = var.foundation_contract_parameter_name == null ? 0 : 1

  statement {
    sid     = "FoundationContractRead"
    effect  = "Allow"
    actions = ["ssm:GetParameter"]
    resources = [
      "arn:${data.aws_partition.current.partition}:ssm:${local.regional_account}:parameter${var.foundation_contract_parameter_name}"
    ]
  }
}
