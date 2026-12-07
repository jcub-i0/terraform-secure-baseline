data "aws_iam_policy_document" "job_recovery_trust" {
  for_each = local.job_recovery_roles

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

data "aws_iam_policy_document" "job_recovery" {
  for_each = local.job_recovery_roles

  statement {
    sid       = "ReadLedger"
    effect    = "Allow"
    actions   = ["dynamodb:GetItem"]
    resources = [each.value.ledger_arn]
    condition {
      test     = "ForAllValues:StringLike"
      variable = "dynamodb:LeadingKeys"
      values   = ["request:v1:*", "slot:v1:*", "task:v1:*", each.value.accounting_pk]
    }
    condition {
      test     = "Null"
      variable = "dynamodb:LeadingKeys"
      values   = ["false"]
    }
  }

  dynamic "statement" {
    for_each = {
      gate         = { arn = each.value.gate_arn, pk = each.value.gate_pk }
      coordination = { arn = local.table_arn, pk = "ENVIRONMENT" }
    }
    content {
      effect    = "Allow"
      actions   = each.value.mode == "mutate" ? ["dynamodb:GetItem", "dynamodb:ConditionCheckItem"] : ["dynamodb:GetItem"]
      resources = [statement.value.arn]
      condition {
        test     = "ForAllValues:StringEquals"
        variable = "dynamodb:LeadingKeys"
        values   = [statement.value.pk]
      }
      condition {
        test     = "Null"
        variable = "dynamodb:LeadingKeys"
        values   = ["false"]
      }
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["dynamodb:DescribeTable"]
    resources = [each.value.gate_arn, each.value.ledger_arn, local.table_arn]
  }

  # Scan is investigation only. Restrict the returned attributes, including all
  # generations, without allowing request keys, execution intent or job bodies.
  dynamic "statement" {
    for_each = each.value.mode == "inspect" ? [true] : []
    content {
      sid       = "DiscoverObligations"
      effect    = "Allow"
      actions   = ["dynamodb:Scan"]
      resources = [each.value.ledger_arn]
      condition {
        test     = "ForAllValues:StringEquals"
        variable = "dynamodb:Attributes"
        values   = ["pk", "record_type", "status", "attempt_id", "job_key", "admission_generation", "task_arn"]
      }
      condition {
        test     = "StringEquals"
        variable = "dynamodb:Select"
        values   = ["SPECIFIC_ATTRIBUTES"]
      }
      condition {
        test     = "Null"
        variable = "dynamodb:Attributes"
        values   = ["false"]
      }
    }
  }

  # DynamoDB evaluates these item actions inside TransactWriteItems. Conditional
  # expressions and allowed state transitions remain protected code contracts.
  dynamic "statement" {
    for_each = each.value.mode == "mutate" ? {
      update = { actions = ["dynamodb:UpdateItem"], keys = ["request:v1:*", "slot:v1:*", each.value.accounting_pk] }
      lookup = { actions = ["dynamodb:PutItem", "dynamodb:ConditionCheckItem"], keys = ["task:v1:*"] }
      slot   = { actions = ["dynamodb:ConditionCheckItem"], keys = ["slot:v1:*"] }
    } : {}
    content {
      effect    = "Allow"
      actions   = statement.value.actions
      resources = [each.value.ledger_arn]
      condition {
        test     = "ForAllValues:StringLike"
        variable = "dynamodb:LeadingKeys"
        values   = statement.value.keys
      }
      condition {
        test     = "Null"
        variable = "dynamodb:LeadingKeys"
        values   = ["false"]
      }
      condition {
        test     = "ForAnyValue:StringEquals"
        variable = "dynamodb:EnclosingOperation"
        values   = ["TransactWriteItems"]
      }
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [each.value.gate_key, each.value.ledger_key, aws_kms_key.coordination.arn]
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
      values   = [each.value.gate_name, each.value.ledger_name, local.table_name]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:dynamodb:subscriberId"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = [each.value.gate_key, each.value.ledger_key, aws_kms_key.coordination.arn]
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
    actions   = ["ecs:DescribeTasks"]
    resources = ["arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:task/*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [each.value.cluster_arn]
    }
  }

  dynamic "statement" {
    for_each = each.value.mode == "inspect" ? [true] : []
    content {
      effect    = "Allow"
      actions   = ["ecs:ListTasks"]
      resources = ["*"]
      condition {
        test     = "ArnEquals"
        variable = "ecs:cluster"
        values   = [each.value.cluster_arn]
      }
    }
  }

  # Source evidence is populated through protected platform administration.
  # Recovery can publish decisions, but cannot manufacture/overwrite its sources.
  statement {
    effect    = "Allow"
    actions   = ["s3:GetObjectVersion"]
    resources = ["${each.value.evidence_arn}/sources/*", "${each.value.evidence_arn}/decisions/*"]
  }

  dynamic "statement" {
    for_each = each.value.mode == "mutate" ? [true] : []
    content {
      effect    = "Allow"
      actions   = ["s3:PutObject"]
      resources = ["${each.value.evidence_arn}/decisions/*"]
    }
  }

  statement {
    effect    = "Allow"
    actions   = each.value.mode == "mutate" ? ["kms:Decrypt", "kms:GenerateDataKey"] : ["kms:Decrypt"]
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
}
