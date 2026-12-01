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

  statement {
    sid       = "ReadApprovedRuntimePolicies"
    effect    = "Allow"
    actions   = ["iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListPolicyVersions"]
    resources = distinct(concat(values(local.runtime_boundary_arns), flatten([for role in values(var.runtime_roles) : tolist(role.managed_policy_arns)])))
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? toset(compact(values(local.runtime_pass_services))) : toset([])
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

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = each.value.arn
}

# Keep exact role/boundary conditions in bounded groups instead of widening IAM
# resources when a single managed policy would exceed AWS's size limit.
locals {
  runtime_role_groups = { for index, names in chunklist(sort(keys(var.runtime_roles)), 4) : tostring(index) => names }
}

data "aws_iam_policy_document" "runtime_role_management" {
  for_each = var.runtime_roles

  statement {
    effect = "Allow"
    actions = [
      "iam:CreateRole", "iam:PutRolePermissionsBoundary", "iam:DeleteRole",
      "iam:UpdateRole", "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
    ]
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

  role       = aws_iam_role.deployment["apply"].name
  policy_arn = each.value.arn
}
