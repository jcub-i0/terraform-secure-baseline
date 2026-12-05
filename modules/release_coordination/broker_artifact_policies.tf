# Publishers write candidates. Bootstrap separately promotes exact reader versions.
data "aws_iam_policy_document" "broker_publisher_trust" {
  for_each = local.broker_publishers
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
      values   = [each.value.subject]
    }
  }
}

data "aws_iam_policy_document" "broker_publisher" {
  for_each = local.broker_publishers
  statement {
    sid       = "PublishAndVerifyBrokerVersions"
    effect    = "Allow"
    actions   = ["s3:PutObject", "s3:GetObjectVersion"]
    resources = [each.value.prefix_arn]
  }
  statement {
    sid       = "UseArtifactKeyThroughS3"
    effect    = "Allow"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.artifacts.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = [local.s3_service]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = [local.artifact_bucket_arn]
    }
  }
}
