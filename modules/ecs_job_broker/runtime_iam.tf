data "aws_region" "current" {}
data "aws_partition" "current" {}

data "aws_iam_policy_document" "broker_runtime" {
  count = length(var.jobs) > 0 ? 1 : 0

  dynamic "statement" {
    for_each = var.evidence_capture == null ? [] : [var.evidence_capture]

    content {
      effect    = "Allow"
      actions   = ["s3:PutObject"]
      resources = ["arn:${data.aws_partition.current.partition}:s3:::${statement.value.bucket}/${statement.value.prefix}*"]
    }
  }

  dynamic "statement" {
    for_each = var.evidence_capture == null ? [] : [var.evidence_capture]

    content {
      effect    = "Allow"
      actions   = ["kms:Encrypt", "kms:GenerateDataKey", "kms:Decrypt"]
      resources = [statement.value.kms_key_id]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${split(":", statement.value.kms_key_id)[3]}.${data.aws_partition.current.dns_suffix}"]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [split(":", statement.value.kms_key_id)[4]]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:s3:arn"
        values   = ["arn:${data.aws_partition.current.partition}:s3:::${statement.value.bucket}"]
      }
    }
  }

  statement {
    sid    = "ConsumeBrokerRequests"
    effect = "Allow"

    actions = [
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:GetQueueAttributes"
    ]

    resources = [
      aws_sqs_queue.broker_requests[0].arn
    ]
  }

  statement {
    sid       = "DecryptBrokerRequests"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [var.broker_request_queue_cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["sqs.${data.aws_region.current.region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:sqs:arn"
      values   = [aws_sqs_queue.broker_requests[0].arn]
    }
  }

  statement {
    sid    = "AccessExecutionLedger"
    effect = "Allow"

    actions = [
      "dynamodb:GetItem",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:ConditionCheckItem"
    ]

    resources = [
      aws_dynamodb_table.execution_ledger[0].arn
    ]
  }

  statement {
    sid    = "UseExecutionLedgerCMK"
    effect = "Allow"

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]

    resources = [var.execution_ledger_cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["dynamodb.${data.aws_region.current.region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:tableName"
      values   = [aws_dynamodb_table.execution_ledger[0].name]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:subscriberId"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }
  }

  # Key metadata requests do not carry a cryptographic encryption context.
  statement {
    sid       = "DescribeExecutionLedgerKey"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = [var.execution_ledger_cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["dynamodb.${data.aws_region.current.region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }
  }

  statement {
    sid    = "WriteBrokerLogs"
    effect = "Allow"

    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]

    resources = [
      "${aws_cloudwatch_log_group.broker[0].arn}:*"
    ]
  }

  statement {
    sid       = "UseBrokerLogKey"
    effect    = "Allow"
    actions   = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"]
    resources = [var.broker_log_cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["logs.${data.aws_region.current.region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }

    condition {
      test     = "ArnEquals"
      variable = "kms:EncryptionContext:aws:logs:arn"
      values   = [aws_cloudwatch_log_group.broker[0].arn]
    }
  }

  statement {
    sid       = "DescribeBrokerLogKey"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = [var.broker_log_cmk_arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["logs.${data.aws_region.current.region}.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [split(":", var.approved_cluster_arn)[4]]
    }
  }

  dynamic "statement" {
    for_each = var.admission_gate == null ? [] : [var.admission_gate]

    content {
      sid    = "ReadAdmissionGate"
      effect = "Allow"
      actions = [
        "dynamodb:GetItem",
        "dynamodb:ConditionCheckItem"
      ]
      resources = [statement.value.table_arn]
    }
  }

  dynamic "statement" {
    for_each = var.admission_gate == null ? [] : [var.admission_gate]

    content {
      sid       = "DecryptAdmissionGate"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = [statement.value.cmk_arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["dynamodb.${split(":", statement.value.table_arn)[3]}.amazonaws.com"]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:dynamodb:tableName"
        values   = [split("/", statement.value.table_arn)[1]]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:dynamodb:subscriberId"
        values   = [split(":", statement.value.table_arn)[4]]
      }
    }
  }

  dynamic "statement" {
    for_each = var.completion_delivery == null ? [] : [var.completion_delivery]
    content {
      sid       = "ConsumeBrokerCompletion"
      effect    = "Allow"
      actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
      resources = [aws_sqs_queue.broker_completion[0].arn]
    }
  }

  dynamic "statement" {
    for_each = var.completion_delivery == null ? [] : [var.completion_delivery]
    content {
      sid       = "DecryptBrokerCompletion"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = [statement.value.queue_cmk_arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["sqs.${data.aws_region.current.region}.amazonaws.com"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:sqs:arn"
        values   = [aws_sqs_queue.broker_completion[0].arn]
      }
    }
  }
}

resource "aws_iam_role_policy" "broker_runtime" {
  count = length(var.jobs) > 0 ? 1 : 0

  name   = "${var.name_prefix}-broker-runtime"
  role   = aws_iam_role.broker_execution[0].id
  policy = data.aws_iam_policy_document.broker_runtime[0].json
}
