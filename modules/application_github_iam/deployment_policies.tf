data "aws_iam_policy_document" "deployment_trust" {
  for_each = merge(local.deployment_environments, {
    for name, job in local.protected_jobs : name => job.environment
  })

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    dynamic "condition" {
      for_each = contains(keys(local.protected_jobs), each.key) ? [local.protected_jobs[each.key]] : []
      content {
        test     = "StringEquals"
        variable = "token.actions.githubusercontent.com:job_workflow_ref"
        values   = [condition.value.workflow_ref]
      }
    }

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
      values   = ["repo:${var.github.repository}:environment:${replace(each.value, ":", "%3A")}"]
    }
  }
}

# Reuse the same backend permissions in the deployment grant and its boundary.
data "aws_iam_policy_document" "backend_permissions" {
  for_each = local.deployment_environments

  statement {
    sid       = "BackendBucketMetadata"
    effect    = "Allow"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [var.backend.bucket_arn]
  }

  statement {
    sid       = "BackendState"
    effect    = "Allow"
    actions   = each.key == "apply" ? ["s3:GetObject", "s3:PutObject"] : ["s3:GetObject"]
    resources = [var.backend.state_object_arn]
  }

  statement {
    sid       = "BackendLock"
    effect    = "Allow"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [var.backend.lock_object_arn]
  }

  statement {
    sid       = "BackendEncryptionThroughS3"
    effect    = "Allow"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
    resources = [var.backend.cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:s3:arn"
      values   = [var.backend.bucket_arn]
    }
  }

  statement {
    sid       = "BackendKeyDescription"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = [var.backend.cmk_arn]
  }
}

data "aws_iam_policy_document" "deployment_permissions" {
  for_each = local.deployment_environments

  source_policy_documents = concat(
    var.broker_infrastructure == null ? [] : [
      data.aws_iam_policy_document.broker_infrastructure[each.key].json
    ],
    [data.aws_iam_policy_document.backend_permissions[each.key].json],
    each.key == "plan" && var.foundation_contract_parameter_name != null ? [
      data.aws_iam_policy_document.foundation_contract[0].json
    ] : [],
  )
}
