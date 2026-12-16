mock_provider "aws" {
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}

variables {
  name_prefix = "unit-dev-demo"
  environment = "dev"
  bucket_name = "unit-dev-demo-state"
  access = {
    plan_role_arn             = "arn:aws:iam::123456789012:role/application/demo-plan"
    apply_role_arn            = "arn:aws:iam::123456789012:role/application/demo-apply"
    retirement_role_arn       = "arn:aws:iam::123456789012:role/application/demo-retire"
    retirement_plan_role_arn  = "arn:aws:iam::123456789012:role/application/demo-retire-plan"
    administrator_role_arns   = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    access_recovery_role_arns = ["arn:aws:iam::123456789012:role/unit-dev-access-recovery"]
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

run "recovery_is_granted_only_on_this_key_and_bucket" {
  command = plan
  assert {
    condition = (
      length(jsondecode(aws_kms_key.state.policy).Statement) == 4 &&
      toset(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "AllowRetainedKeyPolicyRecovery"]).Principal.AWS) == var.access.access_recovery_role_arns &&
      toset(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "AllowRetainedKeyPolicyRecovery"]).Action) == toset(["kms:DescribeKey", "kms:GetKeyPolicy", "kms:PutKeyPolicy"]) &&
      one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "AllowRetainedKeyPolicyRecovery"]).Resource == "*" &&
      length([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Effect == "Allow"]) == 1 &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "AllowRetainedBucketPolicyRecovery"]).Principal.AWS) == var.access.access_recovery_role_arns &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "AllowRetainedBucketPolicyRecovery"]).Action) == toset(["s3:GetBucketPolicy", "s3:PutBucketPolicy"]) &&
      one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "AllowRetainedBucketPolicyRecovery"]).Resource == "arn:aws:s3:::unit-dev-demo-state"
    )
    error_message = "Recovery must grant only explicit key/bucket policy repair on these resources."
  }
}

run "recovery_does_not_inherit_normal_writer_or_admin_access" {
  command = plan
  assert {
    condition = (
      toset(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "DelegateAdministrationToPlatformRoles"]).Condition.ArnEquals["aws:PrincipalArn"]) == var.access.administrator_role_arns &&
      !contains(one([for s in jsondecode(aws_kms_key.state.policy).Statement : s if s.Sid == "DelegateBackendEncryptionThroughS3"]).Condition.ArnEquals["aws:PrincipalArn"], "arn:aws:iam::123456789012:role/unit-dev-access-recovery") &&
      !contains(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyStateWritesExceptApplyAndAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"], "arn:aws:iam::123456789012:role/unit-dev-access-recovery") &&
      !contains(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyStateDeletionExceptAdministrators"]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"], "arn:aws:iam::123456789012:role/unit-dev-access-recovery") &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyOtherOperationsForAccessRecovery"]).NotAction) == toset(["s3:GetBucketPolicy", "s3:PutBucketPolicy"]) &&
      toset(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyOtherOperationsForAccessRecovery"]).Condition.ArnEquals["aws:PrincipalArn"]) == var.access.access_recovery_role_arns &&
      one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Condition.Bool["aws:SecureTransport"] == "false"
    )
    error_message = "Recovery must not acquire normal key usage, state writes, object deletion or transport exceptions."
  }
}

run "recovery_is_exempted_from_policy_blocking_denies" {
  command = plan
  assert {
    condition = alltrue([
      for sid in ["DenyUnapprovedBackendPrincipals", "DenyNonBackendOperationsExceptAdministrators"] :
      contains(one([for s in jsondecode(aws_s3_bucket_policy.state.policy).Statement : s if s.Sid == sid]).Condition.ArnNotEqualsIfExists["aws:PrincipalArn"], "arn:aws:iam::123456789012:role/unit-dev-access-recovery")
    ])
    error_message = "The explicit policy-repair grant must not be defeated by the normal backend denies."
  }
}

run "reject_recovery_plan_overlap" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application/demo-plan"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_apply_overlap" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application/demo-apply"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_retirement_overlap" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application/demo-retire"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_retirement_planner_overlap" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application/demo-retire-plan"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_admin_overlap" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/bootstrap-admin"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_iam_user" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:user/recovery"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_wildcard" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/*"]
    })
  }
  expect_failures = [var.access]
}

run "reject_recovery_foreign_account" {
  command = plan
  variables {
    access = merge(var.access, {
      access_recovery_role_arns = ["arn:aws:iam::999999999999:role/unit-dev-access-recovery"]
    })
  }
  expect_failures = [var.access]
}