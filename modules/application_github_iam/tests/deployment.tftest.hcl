# Render IAM policy documents with the real provider's local implementation.
# All runs are plan-only; AWS identity/region inputs are supplied below.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_data {
  target = data.aws_partition.current
  values = { partition = "aws", dns_suffix = "amazonaws.com" }
}
override_data {
  target = data.aws_region.current
  values = { region = "us-east-1" }
}

variables {
  name_prefix       = "unit-dev-demo"
  environment       = "dev"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github = {
    repository        = "example/platform"
    plan_environment  = "demo-dev-plan"
    apply_environment = "demo-dev-apply"
  }
  backend = {
    bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
    state_object_arn = "arn:aws:s3:::unit-dev-demo-state/application.tfstate"
    lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
    cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  }
}

override_resource {
  target          = aws_iam_policy.deployment["plan"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan"
  }
}
override_resource {
  target          = aws_iam_policy.deployment["apply"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply"
  }
}

run "protected_trust_and_initial_boundaries" {
  command = plan
  assert {
    condition = alltrue([
      for mode in ["plan", "apply"] : (
        aws_iam_role.deployment[mode].path == "/application-deployment/" &&
        aws_iam_role.deployment[mode].name == "unit-dev-demo-${mode}" &&
        aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment[mode].arn &&
        aws_iam_role_policy_attachment.deployment[mode].policy_arn == aws_iam_policy.deployment[mode].arn &&
        length(jsondecode(aws_iam_role.deployment[mode].assume_role_policy).Statement) == 1 &&
        jsondecode(aws_iam_role.deployment[mode].assume_role_policy).Statement[0].Effect == "Allow" &&
        toset(flatten([jsondecode(aws_iam_role.deployment[mode].assume_role_policy).Statement[0].Action])) == toset(["sts:AssumeRoleWithWebIdentity"]) &&
        toset(flatten([jsondecode(aws_iam_role.deployment[mode].assume_role_policy).Statement[0].Principal.Federated])) == toset([var.oidc_provider_arn]) &&
        jsondecode(aws_iam_role.deployment[mode].assume_role_policy).Statement[0].Condition.StringEquals == {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "repo:example/platform:environment:demo-dev-${mode}"
        }
      )
    ])
    error_message = "Plan and Apply must use separate exact environment trust and their own account-managed permission ceilings."
  }
}

run "exact_backend_io_and_no_deployment_grants" {
  command = plan
  assert {
    condition = alltrue([
      for mode in ["plan", "apply"] : {
        for statement in jsondecode(aws_iam_policy.deployment[mode].policy).Statement :
        statement.Sid => {
          effect     = statement.Effect
          actions    = toset(flatten([statement.Action]))
          resources  = toset(flatten([statement.Resource]))
          conditions = try(statement.Condition, {})
        }
        } == {
        BackendBucketMetadata = {
          effect     = "Allow"
          actions    = toset(["s3:ListBucket", "s3:GetBucketLocation"])
          resources  = toset([var.backend.bucket_arn])
          conditions = {}
        }
        BackendState = {
          effect     = "Allow"
          actions    = toset(mode == "apply" ? ["s3:GetObject", "s3:PutObject"] : ["s3:GetObject"])
          resources  = toset([var.backend.state_object_arn])
          conditions = {}
        }
        BackendLock = {
          effect     = "Allow"
          actions    = toset(["s3:GetObject", "s3:PutObject", "s3:DeleteObject"])
          resources  = toset([var.backend.lock_object_arn])
          conditions = {}
        }
        BackendEncryptionThroughS3 = {
          effect    = "Allow"
          actions   = toset(["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"])
          resources = toset([var.backend.cmk_arn])
          conditions = {
            StringEquals = {
              "kms:CallerAccount"                = "123456789012"
              "kms:ViaService"                   = "s3.us-east-1.amazonaws.com"
              "kms:EncryptionContext:aws:s3:arn" = var.backend.bucket_arn
            }
          }
        }
        BackendKeyDescription = {
          effect     = "Allow"
          actions    = toset(["kms:DescribeKey"])
          resources  = toset([var.backend.cmk_arn])
          conditions = {}
        }
      }
    ])
    error_message = "Plan may read state, Apply may read/write state, both manage only its lock, and encryption must remain S3/bucket-bound without administration or runtime grants."
  }
}

run "immutable_repository_subject_and_encoded_environment" {
  command = plan
  variables {
    github = {
      repository        = "example@123/platform@456"
      plan_environment  = "demo:plan"
      apply_environment = "demo:apply"
    }
  }
  assert {
    condition     = jsondecode(aws_iam_role.deployment["apply"].assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example@123/platform@456:environment:demo%3Aapply"
    error_message = "Trust must preserve immutable repository IDs and GitHub's environment colon encoding."
  }
}

run "reject_shared_environment" {
  command = plan
  variables {
    github = {
      repository        = "example/platform"
      plan_environment  = "production"
      apply_environment = "Production"
    }
  }
  expect_failures = [var.github]
}

run "reject_wildcard_repository" {
  command = plan
  variables {
    github = {
      repository        = "example/*"
      plan_environment  = "demo-plan"
      apply_environment = "demo-apply"
    }
  }
  expect_failures = [var.github]
}

run "reject_foreign_provider" {
  command = plan
  variables {
    oidc_provider_arn = "arn:aws:iam::999999999999:oidc-provider/token.actions.githubusercontent.com"
  }
  expect_failures = [var.oidc_provider_arn]
}

run "reject_broadened_state_scope" {
  command = plan
  variables {
    backend = {
      bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
      state_object_arn = "arn:aws:s3:::unit-dev-demo-state/*"
      lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
      cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
  }
  expect_failures = [var.backend]
}

run "reject_colliding_encoded_environments" {
  command = plan
  variables {
    github = {
      repository        = "example/platform"
      plan_environment  = "demo:deploy"
      apply_environment = "demo%3Adeploy"
    }
  }
  expect_failures = [var.github]
}
