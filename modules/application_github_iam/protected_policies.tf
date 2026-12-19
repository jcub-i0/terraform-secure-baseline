locals {
  # Omit the optional backend statement IDs from compact grants and ceilings.
  # Keep all original resources, actions and KMS conditions.
  backend_statements = [
    for s in jsondecode(data.aws_iam_policy_document.backend_permissions["apply"].json).Statement :
    { for k, v in s : k => v if k != "Sid" }
  ]
  job_pass_roles = flatten([for key in sort(local.ecs_task_keys) : [
    for suffix in ["ecs-execution", "ecs-task"] : local.runtime_role_arns["${var.name_prefix}-${key}-${suffix}"]
  ]])
  service_pass_roles = local.release_service == null ? [] : [
    for suffix in ["ecs-execution", "ecs-task"] : local.runtime_role_arns["${var.name_prefix}-${local.release_service.key}-${suffix}"]
  ]
  launcher_names = [for key in sort(local.ecs_task_keys) : "${var.name_prefix}-${key}-launcher" if local.split_deployment]

  protected_grants = local.split_deployment ? {
    infrastructure-pass = data.aws_iam_policy_document.protected_pass["infrastructure-pass"].minified_json
    release             = data.aws_iam_policy_document.protected_release[0].minified_json
    promotion           = data.aws_iam_policy_document.protected_promotion[0].minified_json
  } : {}
}

# Retirement shares the runtime grants. Restrict Security independently in
# its permissions boundary and inline guard so retirement can still clean up.
data "aws_iam_policy_document" "security_denials" {
  count = local.split_deployment ? 1 : 0

  statement {
    effect    = "Deny"
    actions   = ["iam:DeleteRole", "iam:UpdateAssumeRolePolicy"]
    resources = ["*"]
  }

  statement {
    effect    = "Deny"
    actions   = ["iam:PutRolePolicy", "iam:DeleteRolePolicy"]
    resources = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*-launcher"]
  }
}

data "aws_iam_policy_document" "protected_guard" {
  for_each = local.split_deployment ? toset(["apply", "security", "release", "promotion"]) : toset([])

  source_policy_documents = concat(
    [data.aws_iam_policy_document.deployment_denials.json],
    each.key == "security" ? [data.aws_iam_policy_document.security_denials[0].json] : []
  )

  dynamic "statement" {
    for_each = contains(["apply", "release"], each.key) ? [] : [var.backend]
    iterator = backend
    content {
      effect    = "Deny"
      actions   = ["s3:*", "kms:*"]
      resources = [backend.value.bucket_arn, "${backend.value.bucket_arn}/*", backend.value.cmk_arn]
    }
  }
}

# Both writers can pass job roles. Only Release can pass the service role pair.
data "aws_iam_policy_document" "protected_pass" {
  for_each = local.split_deployment ? toset(["infrastructure-pass", "release"]) : toset([])

  statement {
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = concat(local.job_pass_roles, each.key == "release" ? local.service_pass_roles : [])

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  dynamic "statement" {
    for_each = length(local.scheduler_keys) == 0 ? [] : [true]
    content {
      effect    = "Allow"
      actions   = ["iam:PassRole"]
      resources = [for key in sort(local.scheduler_keys) : local.runtime_role_arns["${var.name_prefix}-${key}-scheduler-execution"]]

      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        values   = ["scheduler.amazonaws.com"]
      }
    }
  }
}

# Neither registration nor service promotion grants direct launch authority.
# The protected executor must verify the exact revision and request contents.
data "aws_iam_policy_document" "protected_release" {
  count = local.split_deployment ? 1 : 0

  source_policy_documents = [
    jsonencode({ Version = "2012-10-17", Statement = local.backend_statements }),
    data.aws_iam_policy_document.protected_pass["release"].json,
  ]

  statement {
    effect    = "Allow"
    actions   = ["ecs:DescribeTaskDefinition"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.region]
    }
  }

  statement {
    effect    = "Allow"
    actions   = ["ecs:RegisterTaskDefinition", "ecs:TagResource", "ecs:UntagResource", "ecs:ListTagsForResource"]
    resources = concat(local.ecs_task_definition_arns, compact([local.service_family]))
  }

  dynamic "statement" {
    for_each = length(local.scheduler_keys) == 0 ? [] : [true]
    content {
      effect    = "Allow"
      actions   = ["scheduler:GetSchedule", "scheduler:UpdateSchedule"]
      resources = local.scheduler_schedule_arns
    }
  }

  dynamic "statement" {
    for_each = local.release_service[*]
    content {
      effect    = "Allow"
      actions   = ["ecs:DescribeServices", "ecs:ListTagsForResource"]
      resources = [local.service_arn]
    }
  }

  dynamic "statement" {
    for_each = local.release_service[*]
    iterator = service
    content {
      effect    = "Allow"
      actions   = ["ecs:UpdateService"]
      resources = [local.service_arn]

      condition {
        test     = "ArnEquals"
        variable = "ecs:cluster"
        values   = [service.value.cluster_arn]
      }

      condition {
        test     = "ArnLike"
        variable = "ecs:task-definition"
        values   = [local.service_family]
      }

      condition {
        test     = "ForAllValues:StringEquals"
        variable = "ecs:subnet"
        values   = sort(service.value.subnet_ids)
      }

      condition {
        test     = "BoolIfExists"
        variable = "ecs:auto-assign-public-ip"
        values   = ["false"]
      }

      condition {
        test     = "BoolIfExists"
        variable = "ecs:enable-execute-command"
        values   = ["false"]
      }
    }
  }
}

data "aws_iam_policy_document" "protected_promotion" {
  count = local.split_deployment ? 1 : 0

  statement {
    effect    = "Allow"
    actions   = ["iam:GetRole", "iam:GetRolePolicy"]
    resources = [for name in local.launcher_names : local.runtime_role_arns[name]]
  }

  # Keep the exact role and boundary paired in a separate statement per launcher.
  dynamic "statement" {
    for_each = local.launcher_names
    iterator = launcher
    content {
      effect    = "Allow"
      actions   = ["iam:PutRolePolicy"]
      resources = [local.runtime_role_arns[launcher.value]]

      condition {
        test     = "ArnEquals"
        variable = "iam:PermissionsBoundary"
        values   = [local.runtime_boundary_arns[launcher.value]]
      }
    }
  }
}
