data "aws_iam_policy_document" "artifact_key" {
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

  dynamic "statement" {
    for_each = merge(
      { read = { principals = concat(local.artifact_readers, local.evidence_capture_arns), actions = ["kms:Decrypt"] } },
      length(local.artifact_writers) == 0 ? {} : { write = { principals = local.artifact_writers, actions = ["kms:Encrypt", "kms:GenerateDataKey"] } }
    )

    content {
      effect    = "Allow"
      actions   = statement.value.actions
      resources = ["*"]

      principals {
        type        = "AWS"
        identifiers = [local.account_arn]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = statement.value.principals
      }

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
  dynamic "statement" {
    for_each = length(local.broker_package_readers) == 0 ? [] : [true]

    content {
      sid       = "DelegatePromotedPackageKeyDescription"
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
        values   = keys(local.broker_package_readers)
      }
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

data "aws_iam_policy_document" "artifact_bucket" {
  dynamic "statement" {
    for_each = length(local.recovery_roles) == 0 ? [] : [true]

    content {
      sid       = "AllowRetainedBucketPolicyRecovery"
      effect    = "Allow"
      actions   = ["s3:GetBucketPolicy", "s3:PutBucketPolicy"]
      resources = [local.artifact_bucket_arn]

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
      not_actions = ["s3:GetBucketPolicy", "s3:PutBucketPolicy"]
      resources   = [local.artifact_bucket_arn, "${local.artifact_bucket_arn}/*"]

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
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [local.artifact_bucket_arn, "${local.artifact_bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  statement {
    sid       = "DenyUnapprovedPrincipals"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [local.artifact_bucket_arn, "${local.artifact_bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = local.artifact_principals
    }
  }

  statement {
    sid         = "DenyNonTransferOperationsExceptBootstrap"
    effect      = "Deny"
    not_actions = ["s3:PutObject", "s3:GetObjectVersion"]
    resources   = [local.artifact_bucket_arn, "${local.artifact_bucket_arn}/*"]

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

  statement {
    sid       = "DenyWritesExceptUploadAndBootstrap"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${local.artifact_bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = concat(local.administrators, local.artifact_writers)
    }
  }

  dynamic "statement" {
    for_each = local.artifact_roles

    content {
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = [statement.value.prefix_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.value.arn]
      }
    }
  }

  dynamic "statement" {
    for_each = local.operator_role_arns

    content {
      sid           = "RestrictOperatorEvidencePrefix"
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = ["${local.artifact_bucket_arn}/${local.operator_evidence_prefix}*"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.value]
      }
    }
  }

  statement {
    sid       = "ProtectOperatorEvidence"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${local.artifact_bucket_arn}/${local.operator_evidence_prefix}*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = concat(local.administrators, local.operator_role_arns)
    }
  }

  statement {
    sid       = "ProtectOperatorEvidenceReads"
    effect    = "Deny"
    actions   = ["s3:GetObjectVersion"]
    resources = ["${local.artifact_bucket_arn}/${local.operator_evidence_prefix}*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "aws:PrincipalArn"
      values   = concat(local.administrators, local.operator_role_arns, local.lifecycle_workflow_enabled ? [local.coordinator_role_arn] : [])
    }
  }

  dynamic "statement" {
    for_each = local.broker_publishers

    content {
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = [statement.value.prefix_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.value.arn]
      }
    }
  }

  dynamic "statement" {
    for_each = local.broker_package_readers

    content {
      effect        = "Deny"
      actions       = ["s3:GetObjectVersion"]
      not_resources = [statement.value.object_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.key]
      }
    }
  }

  dynamic "statement" {
    for_each = local.broker_package_readers

    content {
      effect    = "Deny"
      actions   = ["s3:GetObjectVersion"]
      resources = [statement.value.object_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.key]
      }

      condition {
        test     = "StringNotEquals"
        variable = "s3:VersionId"
        values   = [statement.value.version_id]
      }
    }
  }

  dynamic "statement" {
    for_each = local.job_controllers

    content {
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = [statement.value.prefix_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.value.arn]
      }
    }
  }

  dynamic "statement" {
    for_each = local.job_recovery_roles

    content {
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = ["${statement.value.evidence_arn}/*"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.value.arn]
      }
    }
  }

  # Sources come from protected administration or the separate source publisher.
  # Runtime capture and recovery mutation cannot manufacture source objects.
  dynamic "statement" {
    for_each = var.job_recovery

    content {
      effect    = "Deny"
      actions   = ["s3:PutObject"]
      resources = ["${local.artifact_bucket_arn}/job-recovery-evidence/${statement.key}/sources/*"]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnNotEqualsIfExists"
        variable = "aws:PrincipalArn"
        values   = concat(local.administrators, contains(keys(local.evidence_captures), statement.key) ? [local.fencing_roles["publish"].arn] : [])
      }
    }
  }

  # Constrain source/fence writers and runtime capture even if an identity
  # receives an unrelated identity policy later. No ordinary role can delete
  # versions or change bucket retention, encryption or lifecycle configuration.
  dynamic "statement" {
    for_each = local.fencing_evidence_access

    content {
      effect        = "Deny"
      actions       = ["s3:PutObject", "s3:GetObjectVersion"]
      not_resources = statement.value

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnEquals"
        variable = "aws:PrincipalArn"
        values   = [statement.key]
      }
    }
  }

  dynamic "statement" {
    for_each = local.evidence_captures

    content {
      effect    = "Deny"
      actions   = ["s3:PutObject"]
      resources = [statement.value.prefix_arn]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnNotEqualsIfExists"
        variable = "aws:PrincipalArn"
        values   = concat(local.administrators, [statement.value.arn])
      }
    }
  }

  statement {
    sid       = "RequireKmsEncryption"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${local.artifact_bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  statement {
    sid       = "RequireArtifactKey"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${local.artifact_bucket_arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = [aws_kms_key.artifacts.arn]
    }
  }
}
