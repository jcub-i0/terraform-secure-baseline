# One deny-only document feeds both the role guards and the boundaries.
# Omit Sids so document composition cannot replace these statements by name.
data "aws_iam_policy_document" "deployment_denials" {
  # These unconditional denials have the same resource scope; combining them
  # saves policy space without changing their effect.
  statement {
    effect = "Deny"
    actions = concat([
      "ecs:RunTask", "ecs:StartTask", "ecs:ExecuteCommand", "lambda:Invoke*", "sts:AssumeRole",
      "sqs:*Message*", "sqs:PurgeQueue", "dynamodb:*Item", "dynamodb:Query", "dynamodb:Scan", "dynamodb:GetRecords", "dynamodb:PartiQL*",
      "iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy*", "iam:DeletePolicy*", "iam:SetDefaultPolicyVersion",
      ],
      var.broker_completion_delivery == null ? [] : ["events:PutEvents"],
      var.broker_completion_delivery == null && var.scheduler_infrastructure == null ? [] : [
        "cloudwatch:PutMetricData", "cloudwatch:SetAlarmState",
    ])

    resources = ["*"]
  }
}

# Account-owned permissions boundary for the application Plan and Apply roles.
# Defines their maximum permissions; separate identity policies grant access.
data "aws_iam_policy_document" "deployment_boundary" {
  for_each = local.deployment_boundary_enabled ? local.deployment_environments : {}

  # Reuse the backend statements with their exact resources and conditions.
  source_policy_documents = concat(
    [data.aws_iam_policy_document.backend_permissions[each.key].json],
    each.key == "plan" && var.foundation_contract_parameter_name != null ? [
      data.aws_iam_policy_document.foundation_contract[0].json
    ] : [],
    [data.aws_iam_policy_document.deployment_denials.json],
  )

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

  # Configuration actions with compatible resource types share this ceiling.
  # Exact grants retain delivery conditions. Keep backend I/O,
  # keys, PassRole, role creation and mapping operations in separate statements.
  # Mapping ARNs must stay out: Lambda function tagging must not grant mapping
  # tag writes. Exact delivery grants select the approved failure alarms.
  statement {
    sid    = "ApplicationConfiguration"
    effect = "Allow"
    # Translate configuration actions through the mode's reviewed families.
    # Unmapped actions remain literal; deduplicate only after translation.
    actions = distinct([
      for action in concat(
        flatten([
          for s in data.aws_iam_policy_document.broker_infrastructure[each.key].statement :
          [for action in s.actions : action if !startswith(action, "kms:")] if s.effect == "Allow" && s.sid != "RegionalLogGroupDiscovery"
        ]),

        var.broker_completion_delivery == null ? [] : flatten([
          for s in data.aws_iam_policy_document.broker_completion_delivery[each.key].statement : tolist(s.actions) if s.effect == "Allow"
        ]),

        var.scheduler_infrastructure == null ? [] : flatten([
          for s in data.aws_iam_policy_document.scheduler_infrastructure[each.key].statement : tolist(s.actions) if s.effect == "Allow"
        ]),

        var.ecs_task_infrastructure == null ? [] : flatten([
          for s in data.aws_iam_policy_document.ecs_task_infrastructure[each.key].statement :
          tolist(s.actions) if s.effect == "Allow" && s.sid != "RegionalTaskDefinitionRead"
        ]),

        local.runtime_enabled ? concat([
          "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListRoleTags",
          "iam:GetPolicy*", "iam:ListPolicyVersions",
          ], each.key == "apply" ? [
          "iam:DeleteRole", "iam:UpdateRole", "iam:*RolePolicy", "iam:TagRole", "iam:UntagRole", "iam:ListInstanceProfilesForRole",
        ] : []) : [],

        var.broker_lambda == null ? [] : concat([
          "lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetFunctionCodeSigningConfig",
          "lambda:GetFunctionConcurrency", "lambda:ListVersionsByFunction", "lambda:ListTags",
          ], each.key == "apply" ? [
          "lambda:CreateFunction", "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration",
          "lambda:DeleteFunction", "lambda:PutFunctionConcurrency", "lambda:TagResource", "lambda:UntagResource",
        ] : []),
      ) : lookup(local.deployment_boundary_action_groups[each.key], action, action)
    ])

    resources = distinct(concat(
      each.key == "plan" && local.release_service != null ? [local.service_family, local.service_arn] : [], [
        # Compact broker namespaces only in this ceiling. Exact grants still
        # select individual queues and the one broker log group; the log pattern
        # covers both ARN forms and can also match names with a broker suffix.
        "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-*",
        local.broker_ledger_arn, "${local.broker_log_group_arn}*",
      ], var.broker_completion_delivery == null ? [] : [local.broker_completion_rule_arn],
      var.broker_completion_delivery == null && var.scheduler_infrastructure == null ? [] : [
        "arn:${data.aws_partition.current.partition}:cloudwatch:${local.regional_account}:alarm:${var.name_prefix}-*",
        ], var.scheduler_infrastructure == null ? [] : [
        local.scheduler_group_arn,
        "arn:${data.aws_partition.current.partition}:scheduler:${local.regional_account}:schedule/${local.scheduler_group_name}/${var.name_prefix}-*",
        "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-*-scheduler-dlq",
        ], local.runtime_enabled ? concat([
          "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*",
          "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${var.name_prefix}-*-boundary",
      ], flatten([for role in values(var.runtime_roles) : tolist(role.managed_policy_arns)])) : [],
      var.broker_lambda == null ? [] : [local.broker_function_arn],
      var.ecs_task_infrastructure == null ? [] : [
        "arn:${data.aws_partition.current.partition}:ecs:${local.regional_account}:task-definition/${var.name_prefix}-job-*:*",
        "arn:${data.aws_partition.current.partition}:logs:${local.regional_account}:log-group:/aws/ecs/${var.name_prefix}/jobs/*",
      ],
    ))
  }

  statement {
    sid    = "RegionalDiscovery"
    effect = "Allow"
    actions = concat(
      ["logs:DescribeLogGroups"],
      var.ecs_task_infrastructure == null ? [] : ["ecs:DescribeTaskDefinition"],
    )
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.region]
    }
  }

  # The exact grants retain service, encryption-context and grant conditions.
  # Backend key access remains separately constrained above.
  statement {
    sid    = "ApplicationKeys"
    effect = "Allow"
    actions = each.key == "apply" ? [
      "kms:DescribeKey", "kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*",
      "kms:GenerateDataKey", "kms:GenerateDataKeyWithoutPlaintext", "kms:CreateGrant",
    ] : ["kms:DescribeKey", "kms:Decrypt"]

    resources = local.application_key_arns
  }

  dynamic "statement" {
    for_each = local.runtime_enabled && each.key == "apply" ? [true] : []

    content {
      sid       = "RuntimeRoleCreation"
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
      effect    = "Allow"
      actions   = each.key == "apply" ? ["lambda:*EventSourceMapping"] : ["lambda:GetEventSourceMapping"]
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

resource "aws_iam_policy" "deployment_boundary" {
  for_each = local.deployment_boundary_enabled ? local.deployment_environments : {}

  name = "${var.name_prefix}-${each.key}-boundary"
  path = "/application-deployment/"
  policy = each.key == "apply" && local.split_deployment ? local.infrastructure_ceiling : jsonencode({
    Version = "2012-10-17"
    # Keep statement IDs in the exact grant documents, and omit these optional
    # labels from the combined ceiling to conserve IAM managed-policy space.
    Statement = [
      for statement in jsondecode(data.aws_iam_policy_document.deployment_boundary[each.key].json).Statement : {
        for key, value in statement : key => value
        if key != "Sid"
      }
    ]
  })

  tags = local.tags

  lifecycle {
    postcondition {
      condition     = length(jsonencode(jsondecode(self.policy))) <= 6144
      error_message = "Deployment boundary exceeds 6,144 characters. Configure protected_deployment to separate writers or reduce the approved scope."
    }
  }
}
