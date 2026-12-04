data "aws_iam_policy_document" "artifact_trust" {
  for_each = local.artifact_roles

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

data "aws_iam_policy_document" "artifact_transport" {
  for_each = local.artifact_roles

  statement {
    sid       = "TransferApplicationPlanBundles"
    effect    = "Allow"
    actions   = each.value.mode == "upload" ? ["s3:PutObject"] : ["s3:GetObjectVersion"]
    resources = [each.value.prefix_arn]
  }

  statement {
    sid       = "UseArtifactKeyThroughS3"
    effect    = "Allow"
    actions   = each.value.mode == "upload" ? ["kms:Encrypt", "kms:GenerateDataKey"] : ["kms:Decrypt"]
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
