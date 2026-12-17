data "aws_iam_policy_document" "job_fencing_trust" {
  for_each = local.fencing_roles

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

data "aws_iam_policy_document" "job_fencing" {
  for_each = local.fencing_roles

  statement {
    effect = "Allow"
    actions = concat(
      ["iam:GetRole", "iam:ListAttachedRolePolicies"],
      each.key == "fence" ? ["iam:AttachRolePolicy"] : []
    )
    resources = sort(tolist(
      each.key == "fence" ? var.job_fencing.writer_role_arns :
      setunion(var.job_fencing.writer_role_arns, var.job_fencing.retained_authority_role_arns)
    ))
  }

  dynamic "statement" {
    for_each = each.key == "fence" ? [true] : []

    content {
      effect    = "Allow"
      actions   = ["iam:GetRole", "iam:ListAttachedRolePolicies"]
      resources = sort(tolist(var.job_fencing.retained_authority_role_arns))
    }
  }

  dynamic "statement" {
    for_each = each.key == "fence" ? [true] : []

    content {
      effect    = "Deny"
      actions   = ["iam:AttachRolePolicy"]
      resources = ["*"]

      condition {
        test     = "ArnNotEqualsIfExists"
        variable = "iam:PolicyARN"
        values   = ["arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSDenyAll"]
      }
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["dynamodb:DescribeTable"]
    resources = concat([local.table_arn], [for target in local.job_inspection_targets : target.arn])
  }

  statement {
    effect    = "Allow"
    actions   = ["dynamodb:GetItem"]
    resources = concat([local.table_arn], [for target in local.job_inspection_targets : target.arn])

    condition {
      test     = "ForAllValues:StringLike"
      variable = "dynamodb:LeadingKeys"
      values   = concat(["ENVIRONMENT"], [for target in local.job_inspection_targets : target.pk], each.key == "fence" ? [] : ["request:v1:*"])
    }

    condition {
      test     = "Null"
      variable = "dynamodb:LeadingKeys"
      values   = ["false"]
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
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

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:tableName"
      values   = concat([local.table_name], [for target in local.job_inspection_targets : target.name])
    }
  }

  statement {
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
    effect    = "Allow"
    actions   = ["s3:GetObjectVersion"]
    resources = local.fencing_evidence_access[each.value.arn]
  }

  dynamic "statement" {
    for_each = each.key == "inspect" ? [] : [true]

    content {
      effect  = "Allow"
      actions = ["s3:PutObject"]
      resources = concat([local.fencing_prefix], each.key == "publish" ? [
        for application in keys(local.evidence_captures) : "${local.artifact_bucket_arn}/job-recovery-evidence/${application}/sources/*"
      ] : [])
    }
  }

  statement {
    effect    = "Allow"
    actions   = each.key == "inspect" ? ["kms:Decrypt"] : ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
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

  dynamic "statement" {
    for_each = each.key == "fence" || length(var.job_recovery) == 0 ? [] : [true]

    content {
      effect    = "Allow"
      actions   = ["ecs:DescribeTasks"]
      resources = ["arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:task/*"]

      condition {
        test     = "ArnEquals"
        variable = "ecs:cluster"
        values   = distinct([for recovery in values(var.job_recovery) : recovery.cluster_arn])
      }
    }
  }
}
