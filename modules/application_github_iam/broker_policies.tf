# Derive exact ARNs from ecs_job_broker's naming convention so account-bootstrap
# can define permissions before the broker resources exist. Both modules must use
# the same name_prefix; keep these resource names aligned with the broker module.
locals {
  regional_account = "${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}"
  broker_queue_arns = [
    for suffix in [
      "job-broker-requests",
      "job-broker-processing-dlq",
      "job-broker-completion",
      "job-completion-processing-dlq",
      "job-completion-delivery-dlq",
    ] : "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-${suffix}"
  ]
  broker_ledger_arn    = "arn:${data.aws_partition.current.partition}:dynamodb:${local.regional_account}:table/${var.name_prefix}-job-execution-ledger"
  broker_log_group_arn = "arn:${data.aws_partition.current.partition}:logs:${local.regional_account}:log-group:/aws/lambda/${var.name_prefix}-job-broker"
}

data "aws_iam_policy_document" "broker_infrastructure" {
  for_each = var.broker_infrastructure == null ? {} : local.deployment_environments

  statement {
    sid    = "BrokerQueueConfiguration"
    effect = "Allow"
    actions = concat(
      ["sqs:GetQueueAttributes", "sqs:GetQueueUrl", "sqs:ListQueueTags"],
      each.key == "apply" ? [
        "sqs:CreateQueue",
        "sqs:DeleteQueue",
        "sqs:SetQueueAttributes",
        "sqs:TagQueue",
        "sqs:UntagQueue",
      ] : []
    )
    resources = local.broker_queue_arns
  }

  statement {
    sid    = "BrokerLedgerConfiguration"
    effect = "Allow"
    actions = concat(
      [
        "dynamodb:DescribeTable",
        "dynamodb:DescribeContinuousBackups",
        "dynamodb:DescribeTimeToLive",
        "dynamodb:ListTagsOfResource",
      ],
      each.key == "apply" ? [
        "dynamodb:CreateTable",
        "dynamodb:UpdateTable",
        "dynamodb:DeleteTable",
        "dynamodb:UpdateContinuousBackups",
        "dynamodb:TagResource",
        "dynamodb:UntagResource",
      ] : []
    )
    resources = [local.broker_ledger_arn]
  }

  # DescribeLogGroups does not support resource-level authorization.
  statement {
    sid       = "RegionalLogGroupDiscovery"
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.region]
    }
  }

  # Tagging uses the ARN without :*, while other log-group operations use :*.
  statement {
    sid    = "BrokerLogGroupConfiguration"
    effect = "Allow"
    actions = concat(
      ["logs:ListTagsForResource"],
      each.key == "apply" ? [
        "logs:CreateLogGroup",
        "logs:DeleteLogGroup",
        "logs:PutRetentionPolicy",
        "logs:DeleteRetentionPolicy",
        "logs:AssociateKmsKey",
        "logs:TagResource",
        "logs:UntagResource",
      ] : []
    )
    resources = [local.broker_log_group_arn, "${local.broker_log_group_arn}:*"]
  }

  statement {
    sid     = "BrokerInfrastructureKeyDescriptions"
    effect  = "Allow"
    actions = ["kms:DescribeKey"]
    resources = distinct([
      var.broker_infrastructure.execution_ledger_cmk_arn,
      var.broker_infrastructure.broker_log_cmk_arn,
    ])
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid    = "BrokerLedgerEncryptionThroughDynamoDB"
      effect = "Allow"
      actions = [
        "kms:Encrypt",
        "kms:Decrypt",
        "kms:ReEncryptFrom",
        "kms:ReEncryptTo",
        "kms:GenerateDataKey",
        "kms:GenerateDataKeyWithoutPlaintext",
      ]
      resources = [var.broker_infrastructure.execution_ledger_cmk_arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["dynamodb.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:dynamodb:tableName"
        values   = ["${var.name_prefix}-job-execution-ledger"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:dynamodb:subscriberId"
        values   = [data.aws_caller_identity.current.account_id]
      }
    }
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "BrokerLedgerServiceGrant"
      effect    = "Allow"
      actions   = ["kms:CreateGrant"]
      resources = [var.broker_infrastructure.execution_ledger_cmk_arn]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["dynamodb.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
      condition {
        test     = "Bool"
        variable = "kms:GrantIsForAWSResource"
        values   = ["true"]
      }
    }
  }

  # Explicit denies also cover resource-policy grants to a role session.
  statement {
    sid    = "DenyDeploymentRuntimeExecution"
    effect = "Deny"
    actions = [
      "ecs:RunTask",
      "ecs:StartTask",
      "ecs:ExecuteCommand",
      "lambda:Invoke*",
      "sts:AssumeRole",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "DenyDeploymentQueueData"
    effect = "Deny"
    actions = [
      "sqs:SendMessage",
      "sqs:ReceiveMessage",
      "sqs:DeleteMessage",
      "sqs:ChangeMessageVisibility",
      "sqs:PurgeQueue",
      "sqs:StartMessageMoveTask",
      "sqs:CancelMessageMoveTask",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "DenyDeploymentDynamoDBData"
    effect = "Deny"
    actions = [
      "dynamodb:GetItem",
      "dynamodb:BatchGetItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "dynamodb:GetRecords",
      "dynamodb:PutItem",
      "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
      "dynamodb:BatchWriteItem",
      "dynamodb:ConditionCheckItem",
      "dynamodb:PartiQL*",
    ]
    resources = ["*"]
  }
}
