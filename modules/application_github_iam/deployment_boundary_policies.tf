# Exact grants stay in separate account-owned policies. This ceiling limits the
# deployment identity to the application namespace, approved keys and actions.
# Exact role/boundary pairings, policy attachments and service encryption
# conditions remain enforced by its account-owned identity policies.
# It is never attached as an identity policy when runtime authority is enabled.
data "aws_iam_policy_document" "deployment_boundary" {
  for_each = local.runtime_enabled ? local.deployment_environments : {}

  source_policy_documents = [jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [for s in jsondecode(data.aws_iam_policy_document.deployment_permissions[each.key].json).Statement : s if startswith(s.Sid, "Backend") || s.Sid == "DenyDeploymentRuntimeExecution"],
    )
  })]

  statement {
    effect    = "Deny"
    actions   = ["sqs:*Message*", "sqs:PurgeQueue", "dynamodb:*Item", "dynamodb:Query", "dynamodb:Scan", "dynamodb:GetRecords", "dynamodb:PartiQL*"]
    resources = ["*"]
  }

  statement {
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy*", "iam:DeletePolicy*", "iam:SetDefaultPolicyVersion"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? toset(compact(values(local.runtime_pass_services))) : toset([])
    content {
      effect  = "Allow"
      actions = ["iam:PassRole"]
      resources = lookup({
        "lambda.amazonaws.com"    = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-job-broker-execution"]
        "ecs-tasks.amazonaws.com" = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*-ecs-execution", "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*-ecs-task"]
        "scheduler.amazonaws.com" = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*-scheduler-execution"]
      }, statement.value)
      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        values   = [statement.value]
      }
    }
  }

  statement {
    effect = "Allow"
    actions = distinct(flatten([
      for s in data.aws_iam_policy_document.broker_infrastructure[each.key].statement :
      [for action in s.actions : action if !startswith(action, "kms:")] if s.effect == "Allow" && s.sid != "RegionalLogGroupDiscovery"
    ]))
    resources = [
      "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-broker-*",
      "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-completion-*",
      local.broker_ledger_arn, local.broker_log_group_arn, "${local.broker_log_group_arn}:*",
    ]
  }

  statement {
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.region]
    }
  }

  # This ceiling bounds key use to approved application keys. The immutable
  # account-owned grants enforce each service, encryption context and grant
  # condition. The backend key retains its separate exact S3 conditions above.
  statement {
    effect = "Allow"
    actions = each.key == "apply" ? [
      "kms:DescribeKey", "kms:Encrypt", "kms:Decrypt", "kms:ReEncryptFrom", "kms:ReEncryptTo",
      "kms:GenerateDataKey", "kms:GenerateDataKeyWithoutPlaintext", "kms:CreateGrant",
    ] : ["kms:DescribeKey", "kms:Decrypt"]
    resources = local.application_key_arns
  }

  statement {
    effect = "Allow"
    actions = concat([
      "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListRoleTags",
      ], each.key == "apply" ? [
      "iam:DeleteRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:ListInstanceProfilesForRole",
    ] : [])
    resources = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*"]
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      effect    = "Allow"
      actions   = ["iam:CreateRole", "iam:PutRolePermissionsBoundary"]
      resources = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*"]
      # The exact grant additionally pairs each role with its one approved ARN.
      condition {
        test     = "ArnLike"
        variable = "iam:PermissionsBoundary"
        values   = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${var.name_prefix}-*-boundary"]
      }
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListPolicyVersions"]
    resources = distinct(concat(["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${var.name_prefix}-*-boundary"], flatten([for role in values(var.runtime_roles) : tolist(role.managed_policy_arns)])))
  }

  dynamic "statement" {
    for_each = var.broker_lambda == null ? [] : [true]
    content {
      effect = "Allow"
      actions = concat([
        "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetFunctionCodeSigningConfig",
        "lambda:GetFunctionConcurrency", "lambda:ListVersionsByFunction", "lambda:ListTags",
        ], each.key == "apply" ? [
        "lambda:CreateFunction", "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration",
        "lambda:DeleteFunction", "lambda:PutFunctionConcurrency", "lambda:TagResource", "lambda:UntagResource",
      ] : [])
      resources = [local.broker_function_arn]
    }
  }

  dynamic "statement" {
    for_each = var.broker_lambda == null ? [] : [true]
    content {
      effect    = "Allow"
      actions   = ["lambda:ListTags"]
      resources = [local.broker_mapping_arn]
    }
  }

  dynamic "statement" {
    for_each = var.broker_lambda == null ? [] : [true]
    content {
      effect = "Allow"
      actions = concat(["lambda:GetEventSourceMapping"], each.key == "apply" ? [
        "lambda:CreateEventSourceMapping", "lambda:UpdateEventSourceMapping", "lambda:DeleteEventSourceMapping",
      ] : [])
      resources = ["*"]
      condition {
        test     = "ArnEquals"
        variable = "lambda:FunctionArn"
        values   = [local.broker_function_arn]
      }
    }
  }

  dynamic "statement" {
    for_each = var.broker_lambda == null ? [] : [var.broker_lambda.artifact]
    content {
      effect    = "Allow"
      actions   = ["s3:GetObjectVersion"]
      resources = [statement.value.object_arn]
      condition {
        test     = "StringEquals"
        variable = "s3:VersionId"
        values   = [statement.value.version_id]
      }
    }
  }
}

locals {
  application_key_arns = var.broker_infrastructure == null ? [] : distinct(compact(concat(
    [var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn],
    var.broker_lambda == null ? [] : [var.broker_lambda.environment_cmk_arn, var.broker_lambda.artifact.cmk_arn],
  )))
}

resource "aws_iam_policy" "deployment_boundary" {
  for_each = local.runtime_enabled ? local.deployment_environments : {}

  name = "${var.name_prefix}-${each.key}-boundary"
  path = "/application-deployment/"
  policy = jsonencode({
    Version = "2012-10-17"
    # Keep statement IDs in the exact grant documents, and omit these optional
    # labels from the combined ceiling to conserve IAM managed-policy space.
    Statement = [for s in jsondecode(data.aws_iam_policy_document.deployment_boundary[each.key].json).Statement : { for key, value in s : key => value if key != "Sid" }]
  })
  tags = local.tags
}
