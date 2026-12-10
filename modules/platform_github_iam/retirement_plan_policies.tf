data "aws_iam_policy_document" "foundation_retirement_plan_trust" {
  count = try(var.foundation_retirement.plan_environment, null) == null ? 0 : 1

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
      values   = ["repo:${var.owner_github}/${var.repo_github}:environment:${replace(var.foundation_retirement.plan_environment, ":", "%3A")}"]
    }
  }
}

data "aws_iam_policy_document" "foundation_retirement_plan" {
  count = try(var.foundation_retirement.plan_environment, null) == null ? 0 : 1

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
    sid       = "ReadFoundationState"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = [local.retirement_state_arn, local.retirement_lock_arn]
  }

  statement {
    sid       = "WriteFoundationLock"
    effect    = "Allow"
    actions   = ["s3:PutObject"]
    resources = [local.retirement_lock_arn]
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
    for_each = { for name, scope in local.retirement_scopes : name => scope if length([for action in scope.actions : action if can(regex(":(Get|Describe|List)", action))]) > 0 }

    content {
      effect    = "Allow"
      actions   = [for action in statement.value.actions : action if can(regex(":(Get|Describe|List)", action))]
      resources = statement.value.arns
    }
  }

  dynamic "statement" {
    for_each = length([for action in local.retirement_account_actions : action if can(regex(":(Get|Describe|List)", action))]) == 0 ? [] : [true]

    content {
      effect    = "Allow"
      actions   = [for action in local.retirement_account_actions : action if can(regex(":(Get|Describe|List)", action))]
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
      effect    = "Allow"
      actions   = ["s3:GetBucket*", "s3:GetEncryptionConfiguration", "s3:GetLifecycleConfiguration", "s3:GetAccelerateConfiguration", "s3:ListBucket", "s3:ListBucketVersions"]
      resources = sort(tolist(var.foundation_retirement.disposable_bucket_arns))
    }
  }
}
