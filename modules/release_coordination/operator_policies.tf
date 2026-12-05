# Coordination transitions remain enforced by protected code and approval.
# This identity can retain evidence, but cannot administer IAM, storage or state.
data "aws_iam_policy_document" "operator_permissions" {
  count = var.operator_github == null ? 0 : 1

  statement {
    sid       = "DescribeCoordinationKeyThroughDynamoDB"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = [aws_kms_key.coordination.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = [local.dynamodb_service]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid       = "RetainOperatorEvidenceVersions"
    effect    = "Allow"
    actions   = ["s3:PutObject", "s3:GetObjectVersion"]
    resources = ["${local.artifact_bucket_arn}/${local.operator_evidence_prefix}*"]
  }

  statement {
    sid       = "EncryptOperatorEvidenceThroughS3"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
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

  statement {
    sid       = "CoordinateReleaseRecords"
    effect    = "Allow"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:ConditionCheckItem", "dynamodb:DescribeTable", "dynamodb:Scan"]
    resources = [local.table_arn]
  }

  statement {
    sid       = "ReadCurrentFoundationPublication"
    effect    = "Allow"
    actions   = ["ssm:GetParameter"]
    resources = [local.parameter_arn]
  }

  statement {
    sid       = "DecryptCoordinationThroughDynamoDB"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.coordination.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = [local.dynamodb_service]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:tableName"
      values   = [local.table_name]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:subscriberId"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}
