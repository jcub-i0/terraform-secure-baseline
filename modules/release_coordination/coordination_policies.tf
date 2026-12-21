data "aws_iam_policy_document" "coordination_key" {
  statement {
    sid       = "DelegateCoordinatorKeyDescription"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = local.coordination_readers
    }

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
    sid       = "DelegateBootstrapAdministration"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = local.administrators
    }
  }

  statement {
    sid       = "DelegateCoordinatorDecryptThroughDynamoDB"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = [local.account_arn]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:PrincipalArn"
      values   = local.coordination_readers
    }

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

  dynamic "statement" {
    for_each = length(local.recovery_roles) == 0 ? [] : [true]

    content {
      sid       = "AllowRetainedKeyPolicyRecovery"
      effect    = "Allow"
      actions   = ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:PutKeyPolicy"]
      resources = ["*"]

      principals {
        type        = "AWS"
        identifiers = local.recovery_roles
      }
    }
  }
}

# Operational access requires identity policies; recovery receives direct policy-repair grants.
data "aws_iam_policy_document" "coordination_table" {
  dynamic "statement" {
    for_each = length(local.recovery_roles) == 0 ? [] : [true]

    content {
      sid       = "AllowRetainedTablePolicyRecovery"
      effect    = "Allow"
      actions   = ["dynamodb:GetResourcePolicy", "dynamodb:PutResourcePolicy"]
      resources = [local.table_arn]

      principals {
        type        = "AWS"
        identifiers = local.recovery_roles
      }
    }
  }

  dynamic "statement" {
    for_each = length(local.recovery_roles) == 0 ? [] : [true]

    content {
      sid         = "DenyOtherOperationsForAccessRecovery"
      effect      = "Deny"
      not_actions = ["dynamodb:GetResourcePolicy", "dynamodb:PutResourcePolicy"]
      resources   = [local.table_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = local.recovery_roles
      }
    }
  }

  statement {
    sid       = "DenyUnapprovedRecordAccess"
    effect    = "Deny"
    actions   = ["dynamodb:*Item", "dynamodb:Query", "dynamodb:Scan", "dynamodb:PartiQL*"]
    resources = [local.table_arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = local.record_principals
    }
  }

  statement {
    sid         = "DenyAdministrationExceptBootstrap"
    effect      = "Deny"
    not_actions = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:ConditionCheckItem", "dynamodb:DescribeTable", "dynamodb:Scan"]
    resources   = [local.table_arn]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = local.policy_admin_roles
    }
  }
}

data "aws_iam_policy_document" "coordinator_permissions" {
  # Inspection stays read-only and is reduced to one target by the workflow session.
  source_policy_documents = length(local.job_controllers) == 0 ? [] : [data.aws_iam_policy_document.job_admission_read["coordinator"].json]

  statement {
    # The coordination and job keys have identical DescribeKey conditions.
    # Keep Decrypt separate because each grant binds different table contexts.
    sid       = "DescribeCoordinationKeysThroughDynamoDB"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = distinct(concat([aws_kms_key.coordination.arn], [for target in local.job_inspection_targets : target.key]))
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
    sid     = "ReadPlanBundleVersions"
    effect  = "Allow"
    actions = ["s3:GetObjectVersion"]
    resources = concat(
      ["${local.artifact_bucket_arn}/plans/*"],
      var.foundation == null ? [] : ["${local.artifact_bucket_arn}/foundation-plans/*"],
      local.lifecycle_workflow_enabled ? concat(
        ["${local.artifact_bucket_arn}/${local.operator_evidence_prefix}*", local.fencing_prefix],
        var.foundation_retirement == null ? [] : ["${local.artifact_bucket_arn}/foundation-retirement-plans/*"],
        [for application in keys(var.application_retirement) : "${local.artifact_bucket_arn}/application-retirement-plans/${application}/*"],
      ) : []
    )
  }

  statement {
    sid       = "DecryptPlanBundlesThroughS3"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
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
