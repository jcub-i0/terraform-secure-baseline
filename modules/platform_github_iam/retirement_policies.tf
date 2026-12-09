data "aws_iam_policy_document" "foundation_retirement_trust" {
  count = var.foundation_retirement == null ? 0 : 1

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.owner_github}/${var.repo_github}:environment:${replace(var.foundation_retirement.github_environment, ":", "%3A")}"]
    }
  }
}

data "aws_iam_policy_document" "foundation_retirement_group" {
  for_each = local.retirement_grant_groups

  dynamic "statement" {
    for_each = each.value

    content {
      effect    = "Allow"
      actions   = statement.value.actions
      resources = statement.value.arns
    }
  }
}

data "aws_iam_policy_document" "foundation_retirement_support" {
  count = var.foundation_retirement == null ? 0 : 1

  statement {
    sid       = "ReadFoundationMetadata"
    effect    = "Allow"
    actions   = local.retirement_reads
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [var.primary_region]
    }
  }

  statement {
    sid       = "ReadGlobalIdentityMetadata"
    effect    = "Allow"
    actions   = ["iam:GetRole", "iam:GetRolePolicy", "iam:GetPolicy", "iam:GetPolicyVersion", "iam:GetInstanceProfile", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole", "iam:ListPolicyVersions", "iam:ListRoleTags"]
    resources = ["arn:${data.aws_partition.current.partition}:iam::${var.account_id}:*"]
  }

  statement {
    sid       = "ListFoundationBackend"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [var.tf_state_bucket_arn]

    condition {
      test     = "StringEquals"
      variable = "s3:prefix"
      values   = ["baseline/${var.environment}.tfstate", "baseline/${var.environment}.tfstate.tflock", "env:/"]
    }
  }

  statement {
    sid       = "ReadBackendLocation"
    effect    = "Allow"
    actions   = ["s3:GetBucketLocation"]
    resources = [var.tf_state_bucket_arn]
  }

  statement {
    sid       = "WriteFoundationState"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = [local.retirement_state_arn, local.retirement_lock_arn]
  }

  statement {
    sid       = "ReleaseFoundationLock"
    effect    = "Allow"
    actions   = ["s3:DeleteObject"]
    resources = [local.retirement_lock_arn]
  }

  statement {
    sid       = "UseBackendKeyThroughS3"
    effect    = "Allow"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = compact([var.tf_state_bucket_cmk_arn])

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = [local.retirement_s3_service]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [var.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = [var.tf_state_bucket_arn, local.retirement_state_arn, local.retirement_lock_arn]
    }
  }

  dynamic "statement" {
    for_each = length(var.foundation_retirement.secret_decrypt_key_arns) == 0 ? [] : [true]

    content {
      sid       = "RefreshManagedSecrets"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = sort(tolist(var.foundation_retirement.secret_decrypt_key_arns))

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${var.primary_region}.${data.aws_partition.current.dns_suffix}"]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [var.account_id]
      }
    }
  }

  dynamic "statement" {
    for_each = length(var.foundation_retirement.deletable_key_arns) == 0 ? [] : [true]

    content {
      sid       = "RetireApprovedDisposableKeys"
      effect    = "Allow"
      actions   = ["kms:ScheduleKeyDeletion"]
      resources = sort(tolist(var.foundation_retirement.deletable_key_arns))
    }
  }

  dynamic "statement" {
    for_each = length(local.retirement_account_actions) == 0 ? [] : [true]

    content {
      sid       = "RetireOptedInAccountControls"
      effect    = "Allow"
      actions   = local.retirement_account_actions
      resources = ["*"]

      condition {
        test     = "StringEquals"
        variable = "aws:RequestedRegion"
        values   = [var.primary_region]
      }
    }
  }

  dynamic "statement" {
    for_each = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? [] : [true]

    content {
      sid       = "RetireApprovedDisposableBuckets"
      effect    = "Allow"
      actions   = ["s3:GetBucket*", "s3:GetEncryptionConfiguration", "s3:GetLifecycleConfiguration", "s3:GetAccelerateConfiguration", "s3:ListBucket", "s3:ListBucketVersions", "s3:DeleteBucket", "s3:DeleteBucketPolicy", "s3:PutBucketOwnershipControls", "s3:PutBucketPublicAccessBlock", "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration"]
      resources = sort(tolist(var.foundation_retirement.disposable_bucket_arns))
    }
  }

  dynamic "statement" {
    for_each = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? [] : [true]

    content {
      sid       = "PurgeApprovedDisposableBucketVersions"
      effect    = "Allow"
      actions   = ["s3:DeleteObject", "s3:DeleteObjectVersion"]
      resources = [for arn in sort(tolist(var.foundation_retirement.disposable_bucket_arns)) : "${arn}/*"]
    }
  }
}
