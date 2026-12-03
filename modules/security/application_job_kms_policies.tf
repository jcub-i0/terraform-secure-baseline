# Account delegation keeps role grants and boundaries authoritative, without
# requiring application roles to exist before foundation creates these keys.
data "aws_iam_policy_document" "application_job_account" {
  count = length(var.job_encryption_applications) > 0 ? 1 : 0

  statement {
    sid       = "EnableIAMPermissions"
    effect    = "Allow"
    actions   = ["kms:*"]
    resources = ["*"]

    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${var.account_id}:root"]
    }
  }
}

# Derive exact DLQ ARNs from protected configuration before application resources
# exist. The application Scheduler prefix must be ${var.name_prefix}-${application}.
data "aws_iam_policy_document" "application_job_requests" {
  for_each = var.job_encryption_applications

  source_policy_documents = [data.aws_iam_policy_document.application_job_account[0].json]

  # No approved schedules means no Scheduler service-principal grant.
  dynamic "statement" {
    for_each = length(lookup(var.job_scheduler_dlq_schedule_keys, each.key, [])) > 0 ? [true] : []

    content {
      sid       = "AllowSchedulerDLQEncryption"
      effect    = "Allow"
      actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
      resources = ["*"]

      principals {
        type        = "Service"
        identifiers = ["scheduler.amazonaws.com"]
      }

      condition {
        test     = "ArnEquals"
        variable = "kms:EncryptionContext:aws:sqs:arn"
        values = [
          for schedule_key in sort(tolist(var.job_scheduler_dlq_schedule_keys[each.key])) :
          "arn:${data.aws_partition.current.partition}:sqs:${var.primary_region}:${var.account_id}:${var.name_prefix}-${each.key}-${schedule_key}-scheduler-dlq"
        ]
      }
    }
  }
}

# Match ecs_job_broker's names without reading application-owned state.
# The application composition must use ${var.name_prefix}-${application}.
data "aws_iam_policy_document" "application_job_completion" {
  for_each = var.job_encryption_applications

  source_policy_documents = [data.aws_iam_policy_document.application_job_account[0].json]

  statement {
    sid       = "AllowCompletionDelivery"
    effect    = "Allow"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    # EventBridge sends directly to these two queues. The processing DLQ is
    # populated by SQS redrive. Exact rule/account checks remain in queue policies.
    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:sqs:arn"
      values = [
        "arn:${data.aws_partition.current.partition}:sqs:${var.primary_region}:${var.account_id}:${var.name_prefix}-${each.key}-job-broker-completion",
        "arn:${data.aws_partition.current.partition}:sqs:${var.primary_region}:${var.account_id}:${var.name_prefix}-${each.key}-job-completion-delivery-dlq",
      ]
    }
  }
}

data "aws_iam_policy_document" "application_job_logs" {
  for_each = var.job_encryption_applications

  source_policy_documents = [data.aws_iam_policy_document.application_job_account[0].json]

  statement {
    sid    = "AllowApplicationLogEncryption"
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ReEncrypt*",
      "kms:GenerateDataKey*",
    ]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["logs.${var.primary_region}.${data.aws_partition.current.dns_suffix}"]
    }

    condition {
      test     = "ArnLike"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values = [
        "arn:${data.aws_partition.current.partition}:logs:${var.primary_region}:${var.account_id}:log-group:/aws/lambda/${var.name_prefix}-${each.key}-job-broker",
        "arn:${data.aws_partition.current.partition}:logs:${var.primary_region}:${var.account_id}:log-group:/aws/ecs/${var.name_prefix}-${each.key}/jobs/*",
      ]
    }
  }

  # DescribeKey has no encryption context and cannot use the statement above.
  statement {
    sid       = "AllowLogKeyDescription"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]

    principals {
      type        = "Service"
      identifiers = ["logs.${var.primary_region}.${data.aws_partition.current.dns_suffix}"]
    }
  }
}
