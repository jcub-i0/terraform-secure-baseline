# Run the reusable module with the root's pinned provider and lockfile.
# Every run uses a mocked provider and command = plan.
mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_ssoadmin_instances" {
    defaults = {
      arns               = ["arn:aws:sso:::instance/ssoins-0123456789abcdef"]
      identity_store_ids = ["d-0123456789"]
    }
  }
}

override_resource {
  target          = aws_identitystore_group.secops_administrators[0]
  override_during = plan
  values          = { group_id = "aaaaaaaa-1111-2222-3333-444444444444" }
}

override_resource {
  target          = aws_identitystore_group.account_administrators[0]
  override_during = plan
  values          = { group_id = "bbbbbbbb-1111-2222-3333-444444444444" }
}

override_resource {
  target          = aws_ssoadmin_permission_set.secops_administrator[0]
  override_during = plan
  values          = { arn = "arn:aws:sso:::permissionSet/ssoins-0123456789abcdef/ps-1111111111111111" }
}

override_resource {
  target          = aws_ssoadmin_permission_set.account_administrator[0]
  override_during = plan
  values          = { arn = "arn:aws:sso:::permissionSet/ssoins-0123456789abcdef/ps-2222222222222222" }
}

variables {
  environment                = "dev"
  account_id                 = "111111111111"
  secops_operator_group_name = "SecOps-Operator-Dev"
  secops_event_bus_arn       = "arn:aws:events:us-east-1:111111111111:event-bus/unit-dev-secops-bus"
}

run "default_preserves_operator_only" {
  command = plan
  module { source = "../../../modules/identity_center" }

  assert {
    condition = (
      length(aws_identitystore_group.account_administrators) == 0 &&
      length(aws_ssoadmin_permission_set.account_administrator) == 0 &&
      length(aws_ssoadmin_managed_policy_attachment.account_administrator_access) == 0 &&
      length(aws_ssoadmin_account_assignment.account_administrators) == 0 &&
      length(aws_ssoadmin_permission_set.secops_administrator) == 0 &&
      aws_ssoadmin_permission_set.secops_operator[0].session_duration == "PT2H" &&
      toset(keys(output.permission_set_arns)) == toset(["secops-operator"])
    )
    error_message = "Existing callers must receive no new administrator resources by default."
  }
}

run "all_personas_can_be_disabled" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    enable_secops_operator     = false
    secops_operator_group_name = null
    secops_event_bus_arn       = null
  }

  assert {
    condition = (
      length(output.permission_set_arns) == 0 &&
      length(aws_ssoadmin_account_assignment.operators) == 0 &&
      length(aws_ssoadmin_account_assignment.administrators) == 0 &&
      length(aws_ssoadmin_account_assignment.account_administrators) == 0
    )
    error_message = "Disabling all personas must produce no account assignments."
  }
}

run "secops_administrator_remains_independent" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    environment                     = "secops"
    enable_secops_operator          = false
    enable_secops_administrator     = true
    secops_administrator_group_name = "SecOps-Administrator"
  }

  assert {
    condition = (
      aws_ssoadmin_permission_set.secops_administrator[0].name == "SecOps-Administrator-secops" &&
      aws_ssoadmin_permission_set.secops_administrator[0].session_duration == "PT2H" &&
      aws_ssoadmin_managed_policy_attachment.secops_administrator_access[0].managed_policy_arn == "arn:aws:iam::aws:policy/AdministratorAccess" &&
      aws_ssoadmin_account_assignment.administrators[0].target_id == var.account_id &&
      aws_ssoadmin_account_assignment.administrators[0].principal_id == aws_identitystore_group.secops_administrators[0].group_id &&
      toset(keys(output.permission_set_arns)) == toset(["secops-administrator"])
    )
    error_message = "Existing SecOps administration must retain its session, policy, group, and target account."
  }
}

run "account_administrator_needs_no_secops_configuration" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    enable_secops_operator     = false
    secops_operator_group_name = null
    secops_event_bus_arn       = null
    enable_account_admin       = true
    account_admin_group_name   = "Dev-Administrators"
  }

  assert {
    condition = (
      aws_identitystore_group.account_administrators[0].display_name == "Dev-Administrators" &&
      aws_ssoadmin_permission_set.account_administrator[0].name == "AccountAdministrator-dev" &&
      aws_ssoadmin_permission_set.account_administrator[0].session_duration == "PT1H" &&
      aws_ssoadmin_managed_policy_attachment.account_administrator_access[0].managed_policy_arn == "arn:aws:iam::aws:policy/AdministratorAccess" &&
      aws_ssoadmin_managed_policy_attachment.account_administrator_access[0].permission_set_arn == aws_ssoadmin_permission_set.account_administrator[0].arn &&
      aws_ssoadmin_account_assignment.account_administrators[0].target_id == var.account_id &&
      aws_ssoadmin_account_assignment.account_administrators[0].principal_type == "GROUP" &&
      aws_ssoadmin_account_assignment.account_administrators[0].principal_id == aws_identitystore_group.account_administrators[0].group_id &&
      aws_ssoadmin_account_assignment.account_administrators[0].permission_set_arn == aws_ssoadmin_permission_set.account_administrator[0].arn &&
      toset(keys(output.permission_set_arns)) == toset(["account-administrator"])
    )
    error_message = "Account administration must work independently with its own group, one-hour session, policy, and account assignment."
  }
}

run "both_administrators_keep_distinct_assignments" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    enable_secops_administrator     = true
    secops_administrator_group_name = "SecOps-Administrator"
    enable_account_admin            = true
    account_admin_group_name        = "Dev-Administrators"
  }

  assert {
    condition = (
      aws_ssoadmin_account_assignment.administrators[0].principal_id == aws_identitystore_group.secops_administrators[0].group_id &&
      aws_ssoadmin_account_assignment.account_administrators[0].principal_id == aws_identitystore_group.account_administrators[0].group_id &&
      aws_ssoadmin_account_assignment.administrators[0].principal_id != aws_ssoadmin_account_assignment.account_administrators[0].principal_id &&
      aws_ssoadmin_account_assignment.administrators[0].permission_set_arn == aws_ssoadmin_permission_set.secops_administrator[0].arn &&
      aws_ssoadmin_account_assignment.account_administrators[0].permission_set_arn == aws_ssoadmin_permission_set.account_administrator[0].arn &&
      aws_ssoadmin_managed_policy_attachment.secops_administrator_access[0].permission_set_arn == aws_ssoadmin_permission_set.secops_administrator[0].arn &&
      aws_ssoadmin_managed_policy_attachment.account_administrator_access[0].permission_set_arn == aws_ssoadmin_permission_set.account_administrator[0].arn &&
      toset(keys(output.permission_set_arns)) == toset(["secops-operator", "secops-administrator", "account-administrator"]) &&
      toset(flatten([for statement in jsondecode(aws_ssoadmin_permission_set_inline_policy.secops_operator_inline[0].inline_policy).Statement : statement.Action])) == toset(["events:ListEventBuses", "events:DescribeEventBus", "events:PutEvents"])
    )
    error_message = "Both administrators must retain independent grants without broadening the Operator policy."
  }
}

run "reject_missing_account_administrator_group" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    enable_account_admin = true
  }

  expect_failures = [var.account_admin_group_name]
}

run "reject_blank_account_administrator_group" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    enable_account_admin     = true
    account_admin_group_name = "   "
  }

  expect_failures = [var.account_admin_group_name]
}

run "operator_still_requires_event_bus" {
  command = plan
  module { source = "../../../modules/identity_center" }

  variables {
    secops_event_bus_arn = null
  }

  expect_failures = [var.secops_event_bus_arn]
}
