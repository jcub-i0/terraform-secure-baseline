# Build the protected roles from the original, reviewed statements. The combined
# Apply document is only a source in this mode. It is never installed in IAM.
locals {
  apply_statements = {
    for s in flatten([for mode, doc in data.aws_iam_policy_document.deployment_boundary : jsondecode(doc.json).Statement if mode == "apply" && local.split_deployment]) :
    s.Sid => { for k, v in s : k => v if k != "Sid" } if can(s.Sid)
  }
  deployment_denials  = jsondecode(data.aws_iam_policy_document.deployment_denials.json).Statement
  infrastructure_pass = local.split_deployment ? jsondecode(local.protected_grants["infrastructure-pass"]).Statement : null

  # Partition the existing ceiling by AWS service, including its resource list.
  # Only the existing exact grants confer authority. Keep all explicit denials.
  infrastructure_ceiling = !local.split_deployment ? null : jsonencode({
    Version = "2012-10-17"
    Statement = concat(local.backend_statements, local.infrastructure_pass, local.deployment_denials, [
      local.apply_statements.RegionalDiscovery,
      {
        Effect   = "Allow"
        Action   = [for a in local.apply_statements.ApplicationConfiguration.Action : a if !contains(["iam", "lambda"], split(":", a)[0])]
        Resource = [for r in local.apply_statements.ApplicationConfiguration.Resource : r if !contains(["iam", "lambda"], split(":", r)[2])]
      },
      merge(local.apply_statements.ApplicationKeys, {
        Resource = distinct([var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn])
      })
    ])
  })

  # Use the complete Lambda grant, including version, function, service,
  # encryption context and grant conditions. No state credentials here.
  security_ceiling = !local.split_deployment ? null : jsonencode({
    Version = "2012-10-17"
    Statement = concat(local.deployment_denials, [
      local.apply_statements.RuntimeRoleCreation,
      {
        Effect = "Allow"
        Action = concat(
          [for a in local.apply_statements.ApplicationConfiguration.Action : a if startswith(a, "iam:") && a != "iam:*RolePolicy"],
          ["iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        )
        Resource = [for r in local.apply_statements.ApplicationConfiguration.Resource : r if split(":", r)[2] == "iam"]
      },
      {
        Effect   = "Deny"
        Action   = ["iam:PutRolePolicy", "iam:UpdateAssumeRolePolicy"]
        Resource = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*-launcher"
      }
      ], [for s in jsondecode(data.aws_iam_policy_document.runtime_iam["apply"].json).Statement : s if s.Action == "iam:PassRole"],
      [for s in flatten([for mode, doc in data.aws_iam_policy_document.broker_lambda : jsondecode(doc.json).Statement if mode == "apply"]) :
        { for k, v in s : k => v if k != "Sid" }
      ]
    )
  })

  protected_ceilings = !local.split_deployment ? {} : merge({
    security  = local.security_ceiling
    release   = data.aws_iam_policy_document.routine_boundary["release"].minified_json
    promotion = data.aws_iam_policy_document.routine_boundary["promotion"].minified_json
    }, var.retirement_environment == null ? {} : {
    retire = jsonencode({
      Version = "2012-10-17"
      Statement = [
        for s in jsondecode(data.aws_iam_policy_document.retirement_boundary[0].json).Statement :
        { for k, v in s : k => v if k != "Sid" }
      ]
    })
  })
}

# Release and Promotion use their exact grant plus the mandatory denials.
data "aws_iam_policy_document" "routine_boundary" {
  for_each = local.split_deployment ? toset(["release", "promotion"]) : toset([])

  source_policy_documents = [
    local.protected_grants[each.key],
    data.aws_iam_policy_document.deployment_denials.json,
  ]
}

# Retirement owns its configuration verbs. Changes to Plan grants, the
# foundation contract or statement labels must not expand them implicitly.
data "aws_iam_policy_document" "retirement_boundary" {
  count = local.split_deployment && var.retirement_environment != null ? 1 : 0

  source_policy_documents = [
    data.aws_iam_policy_document.backend_permissions["apply"].json,
    data.aws_iam_policy_document.deployment_denials.json,
    data.aws_iam_policy_document.application_boundary_support["plan"].json,
  ]

  statement {
    effect = "Allow"
    actions = concat(
      [
        "sqs:GetQueue*", "sqs:ListQueueTags", "sqs:DeleteQueue", "sqs:SetQueueAttributes",
        "dynamodb:Describe*", "dynamodb:ListTagsOfResource", "dynamodb:DeleteTable", "dynamodb:UpdateTable",
        "logs:ListTagsForResource", "logs:DescribeMetricFilters", "logs:DeleteLogGroup", "logs:DeleteMetricFilter", "logs:DeleteRetentionPolicy",
        "iam:GetRole*", "iam:GetPolicy*", "iam:List*", "iam:DeleteRole", "iam:DeleteRolePolicy", "iam:DetachRolePolicy", "iam:ListInstanceProfilesForRole",
        "ecs:ListTagsForResource",
      ],
      local.release_service == null ? [] : ["ecs:DescribeServices"],
      var.broker_lambda == null ? [] : ["lambda:GetFunction*", "lambda:List*", "lambda:DeleteFunction"],
      var.broker_completion_delivery == null ? [] : [
        "events:DescribeRule", "events:ListTargetsByRule", "events:ListTagsForResource", "events:DeleteRule", "events:RemoveTargets",
      ],
      var.scheduler_infrastructure == null ? [] : [
        "scheduler:GetSchedule", "scheduler:GetScheduleGroup", "scheduler:ListTagsForResource",
        "scheduler:DeleteSchedule", "scheduler:DeleteScheduleGroup",
      ],
      var.scheduler_infrastructure == null && var.broker_completion_delivery == null ? [] : [
        "cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource", "cloudwatch:DeleteAlarms",
      ],
    )
    resources = local.application_configuration_resources
  }

  dynamic "statement" {
    for_each = var.broker_lambda == null ? [] : [true]

    content {
      effect    = "Allow"
      actions   = ["lambda:DeleteEventSourceMapping"]
      resources = [local.broker_mapping_arn]

      condition {
        test     = "ArnEquals"
        variable = "lambda:FunctionArn"
        values   = [local.broker_function_arn]
      }
    }
  }
}
