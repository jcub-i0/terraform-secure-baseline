# Plan and Apply read the same exact policies. Keep that ARN list separate
# from role configuration and PassRole so each grant fits more workloads.
data "aws_iam_policy_document" "runtime_policy_reads" {
  count = local.runtime_enabled ? 1 : 0

  statement {
    sid    = "ReadApprovedRuntimePolicies"
    effect = "Allow"
    actions = [
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:ListPolicyVersions"
    ]

    resources = distinct(concat(values(local.runtime_boundary_arns), flatten([for role in values(var.runtime_roles) : tolist(role.managed_policy_arns)])))
  }
}

resource "aws_iam_policy" "runtime_policy_reads" {
  count = local.runtime_enabled ? 1 : 0

  name   = "${var.name_prefix}-runtime-policy-reads"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.runtime_policy_reads[0].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "runtime_policy_reads" {
  for_each = local.runtime_enabled ? local.deployment_environments : {}

  role       = each.key == "apply" ? local.security_writer : aws_iam_role.deployment[each.key].name
  policy_arn = aws_iam_policy.runtime_policy_reads[0].arn
}

data "aws_iam_policy_document" "runtime_iam" {
  for_each = local.runtime_enabled ? local.deployment_environments : {}

  statement {
    sid    = "RuntimeRoleConfiguration"
    effect = "Allow"
    actions = concat([
      "iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies", "iam:ListRoleTags",
      ], each.key == "apply" ? [
      "iam:TagRole", "iam:UntagRole", "iam:ListInstanceProfilesForRole",
    ] : [])
    resources = values(local.runtime_role_arns)
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? toset([
      for service in compact(values(local.runtime_pass_services)) : service
      if !local.split_deployment || (service == "lambda.amazonaws.com" && var.broker_lambda != null)
    ]) : toset([])
    
    content {
      effect    = "Allow"
      actions   = ["iam:PassRole"]
      resources = [for name, service in local.runtime_pass_services : local.runtime_role_arns[name] if service == statement.value]
      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        values   = [statement.value]
      }
    }
  }

  statement {
    sid       = "DenyBoundaryRemovalAndPolicyAdministration"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy", "iam:CreatePolicyVersion", "iam:SetDefaultPolicyVersion", "iam:DeletePolicyVersion", "iam:DeletePolicy"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "runtime_iam" {
  for_each = local.runtime_enabled ? local.deployment_environments : {}

  name   = "${var.name_prefix}-${each.key}-runtime-iam"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.runtime_iam[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "runtime_iam" {
  for_each = aws_iam_policy.runtime_iam

  role       = each.key == "apply" ? local.security_writer : aws_iam_role.deployment[each.key].name
  policy_arn = each.value.arn
}

data "aws_iam_policy_document" "runtime_role_management" {
  for_each = var.runtime_roles

  statement {
    effect = "Allow"
    actions = concat([
      "iam:CreateRole", "iam:PutRolePermissionsBoundary", "iam:DeleteRole",
      "iam:UpdateRole", "iam:DeleteRolePolicy",
      ], local.split_deployment ? [] : ["iam:UpdateAssumeRolePolicy"],
      local.split_deployment && endswith(each.key, "-launcher") ? [] : ["iam:PutRolePolicy"]
    )
    resources = [local.runtime_role_arns[each.key]]
    condition {
      test     = "ArnEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.runtime_boundary_arns[each.key]]
    }
  }

  dynamic "statement" {
    for_each = length(each.value.managed_policy_arns) > 0 ? { (each.key) = each.value } : {}
    iterator = role
    content {
      effect    = "Allow"
      actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
      resources = [local.runtime_role_arns[role.key]]
      condition {
        test     = "ArnEquals"
        variable = "iam:PolicyARN"
        values   = role.value.managed_policy_arns
      }
      condition {
        test     = "ArnEquals"
        variable = "iam:PermissionsBoundary"
        values   = [local.runtime_boundary_arns[role.key]]
      }
    }
  }
}

data "aws_iam_policy_document" "runtime_role_group" {
  for_each = local.runtime_role_groups

  source_policy_documents = [for name in each.value : data.aws_iam_policy_document.runtime_role_management[name].json]
}

resource "aws_iam_policy" "runtime_role_management" {
  for_each = local.runtime_role_groups

  name   = "${var.name_prefix}-apply-runtime-roles-${each.key}"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.runtime_role_group[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "runtime_role_management" {
  for_each = aws_iam_policy.runtime_role_management

  role       = local.security_writer
  policy_arn = each.value.arn
}
