mock_provider "aws" {
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  name_prefix = "unit-dev-demo"
  environment = "dev"
  bucket_name = "unit-dev-demo-123456789012-state"
  access = {
    plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
    apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
    administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
  }
}
override_resource {
  target          = aws_kms_key.state
  override_during = plan
  values = {
    arn    = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    key_id = "11111111-1111-1111-1111-111111111111"
  }
}
run "retirement_writer_remains_separate_from_administration" {
  command = plan
  variables {
    access = {
      plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = "arn:aws:iam::123456789012:role/application/demo-retire"
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  assert {
    condition = (
      output.retirement_role_arn == var.access.retirement_role_arn &&
      toset(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "DelegateBackendEncryptionThroughS3"]).Condition.ArnEquals["aws:PrincipalArn"]) == toset([var.access.plan_role_arn, var.access.apply_role_arn, var.access.retirement_role_arn]) &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyStateWritesExceptApplyAndAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"]) == setunion(var.access.administrator_role_arns, toset([var.access.apply_role_arn, var.access.retirement_role_arn])) &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyStateDeletionExceptAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"]) == var.access.administrator_role_arns &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyNonBackendOperationsExceptAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"]) == var.access.administrator_role_arns &&
      toset(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "DelegateAdministrationToPlatformRoles"]).Condition.ArnEquals["aws:PrincipalArn"]) == var.access.administrator_role_arns
    )
    error_message = "Retirement may use state/lock encryption and write state, without becoming an administrator or deleting state history."
  }
}

run "reject_retirement_same_as_apply" {
  command = plan
  variables {
    access = {
      plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = "arn:aws:iam::123456789012:role/application/demo-apply"
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  expect_failures = [var.access]
}

run "reject_retirement_administrator" {
  command = plan
  variables {
    access = {
      plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = "arn:aws:iam::123456789012:role/bootstrap-admin"
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  expect_failures = [var.access]
}

run "reject_retirement_foreign_account" {
  command = plan
  variables {
    access = {
      plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = "arn:aws:iam::999999999999:role/retire"
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  expect_failures = [var.access]
}

run "reject_blank_plan_identity" {
  command = plan
  variables {
    access = {
      plan_role_arn           = ""
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = "arn:aws:iam::123456789012:role/application/demo-retire"
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  expect_failures = [var.access]
}

run "reject_blank_retirement_identity" {
  command = plan
  variables {
    access = {
      plan_role_arn           = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn          = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_role_arn     = ""
      administrator_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  expect_failures = [var.access]
}

run "retirement_planner_never_becomes_state_writer" {
  command = plan
  variables {
    access = {
      plan_role_arn            = "arn:aws:iam::123456789012:role/application/demo-plan"
      apply_role_arn           = "arn:aws:iam::123456789012:role/application/demo-apply"
      retirement_plan_role_arn = "arn:aws:iam::123456789012:role/application/demo-retire-plan"
      administrator_role_arns  = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    }
  }
  assert {
    condition     = contains(local.backend_roles, var.access.retirement_plan_role_arn) && !contains(local.state_writer_roles, var.access.retirement_plan_role_arn) && !contains(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyStateWritesExceptApplyAndAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"], var.access.retirement_plan_role_arn)
    error_message = "Retirement planning must receive backend reads/locking without a state-write exemption."
  }
}
