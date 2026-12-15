mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_data "aws_partition" {
    defaults = {
      partition  = "aws"
      dns_suffix = "amazonaws.com"
    }
  }
}

variables {
  name_prefix = "unit-dev"
  environment = "dev"

  trusted_identity_center_role_arn_patterns = [
    "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_*"
  ]
}

run "trust_is_limited_to_named_permission_set" {
  command = plan

  assert {
    condition = (
      aws_iam_role.recovery.name == "unit-dev-access-recovery" &&
      aws_iam_role.recovery.max_session_duration == 3600 &&
      length(jsondecode(aws_iam_role.recovery.assume_role_policy).Statement) == 1 &&
      jsondecode(aws_iam_role.recovery.assume_role_policy).Statement[0].Principal.AWS == "arn:aws:iam::123456789012:root" &&
      jsondecode(aws_iam_role.recovery.assume_role_policy).Statement[0].Action == "sts:AssumeRole" &&
      keys(jsondecode(aws_iam_role.recovery.assume_role_policy).Statement[0].Condition) == ["ArnLike"] &&
      toset(jsondecode(aws_iam_role.recovery.assume_role_policy).Statement[0].Condition.ArnLike["aws:PrincipalArn"]) == var.trusted_identity_center_role_arn_patterns
    )

    error_message = "Recovery trust must require the approved same-account Identity Center role; no unconditional account or IAM-user MFA trust is allowed."
  }
}

run "regional_identity_center_path_supported" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/eu-west-1/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  assert {
    condition = (
      toset(jsondecode(aws_iam_role.recovery.assume_role_policy).Statement[0].Condition.ArnLike["aws:PrincipalArn"]) ==
      var.trusted_identity_center_role_arn_patterns
    )

    error_message = "Trust must preserve the Identity Center home-region path."
  }
}

run "reject_empty_trust" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = []
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_iam_user" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:user/operator"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_account_root" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:root"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_foreign_account" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::999999999999:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_foreign_partition" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws-us-gov:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_all_permission_sets" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_*"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_permission_set_wildcard" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-*_*"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_region_wildcard" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/*/AWSReservedSSO_AccountAdministrator-dev_*"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_session_arn" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:sts::123456789012:assumed-role/AccountAdministrator/session"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}

run "reject_exact_suffix" {
  command = plan

  variables {
    trusted_identity_center_role_arn_patterns = [
      "arn:aws:iam::123456789012:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_AccountAdministrator-dev_0123456789abcdef"
    ]
  }

  expect_failures = [var.trusted_identity_center_role_arn_patterns]
}
