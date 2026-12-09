mock_provider "aws" {
  # This test covers wiring; module tests separately verify rendered policies.
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name          = "unit"
  environment         = "staging"
  primary_region      = "us-east-1"
  enable_github_oidc  = true
  owner_github        = "example"
  repo_github         = "platform"
  tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = module.application_github_iam["demo"].aws_iam_role.retirement[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["inspect"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-inspect" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["fence"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-fence" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["publish"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-staging-job-fencing-publish" }
}
run "retirement_absent_by_default" {
  command = plan
  assert {
    condition     = length(output.application_retirement_roles) == 0
    error_message = "Existing accounts must not create retirement authority implicitly."
  }
}
run "retirement_role_wiring" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
    release_coordination = {
      github                     = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns    = ["arn:aws:iam::123456789012:role/Bootstrap"]
      broker_artifact_publishers = { demo = { repository = "example/platform", environment = "publisher" } }
    }

  }
  assert {
    condition     = output.application_retirement_roles["demo"].role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
    error_message = "The account must pass retirement configuration and expose its separate identity."
  }
}
run "reject_shared_foundation_subject" {
  command = plan
  variables { application_deployments = {
    demo = {
      github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
      retirement_environment = "staging-plan"
      backend = {
        bucket_arn       = "arn:aws:s3:::unit-state"
        state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
        lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
        cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      }
    }
  } }
  expect_failures = [var.application_deployments]
}

run "retirement_must_be_explicitly_retained" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
    release_coordination = {
      github                  = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"]
      job_fencing = {
        github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
        writer_role_arns             = ["arn:aws:iam::123456789012:role/Writer"]
        retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"]
        capture_applications         = []
      }
    }
  }
  expect_failures = [var.release_coordination]
}
run "retirement_retained_authority_wiring" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
    release_coordination = {
      github                  = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"]
      job_fencing = {
        github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
        writer_role_arns             = ["arn:aws:iam::123456789012:role/Writer"]
        retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"]
        capture_applications         = []
      }
    }
  }
  assert {
    condition     = contains(output.job_fencing.retained_authority_role_arns, output.application_retirement_roles["demo"].role_arn)
    error_message = "Retirement must be reviewed as an active retained authority."
  }
}
run "reject_shared_coordinator_subject" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "coordinator"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
    release_coordination = { github = { repository = "example/platform", environment = "coordinator" }, administrator_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"] }
  }
  expect_failures = [var.release_coordination]
}

run "reject_foundation_apply_star_trust" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = "demo-*"
    repo_github              = "platform"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  expect_failures = [var.application_deployments]
}

run "reject_foundation_apply_question_trust" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = "demo-retir?"
    repo_github              = "platform"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  expect_failures = [var.application_deployments]
}

run "reject_foundation_repository_pattern" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = "demo-retire"
    repo_github              = "plat*"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  expect_failures = [var.application_deployments]
}

run "allow_distinct_literal_foundation_trust" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = "foundation-apply"
    repo_github              = "platform"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  assert {
    condition     = output.application_retirement_roles["demo"].role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
    error_message = "Non-overlapping or legacy trust must preserve the intended retirement opt-in behavior."
  }
}

run "allow_branch_based_foundation_trust" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = null
    repo_github              = "platform"
    branches_apply_github    = ["release/*"]
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  assert {
    condition     = output.application_retirement_roles["demo"].role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
    error_message = "Non-overlapping or legacy trust must preserve the intended retirement opt-in behavior."
  }
}

run "preserve_legacy_wildcard_trust_without_retirement" {
  command = plan
  variables {
    enable_apply_role_github = true
    environment_apply_github = "demo-*"
    repo_github              = "plat*"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = null
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  assert {
    condition     = length(output.application_retirement_roles) == 0
    error_message = "Non-overlapping or legacy trust must preserve the intended retirement opt-in behavior."
  }
}

run "ignore_disabled_foundation_apply_pattern" {
  command = plan
  variables {
    enable_apply_role_github = false
    environment_apply_github = "demo-*"
    repo_github              = "platform"
    application_deployments = {
      demo = {
        github                 = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment = "demo-retire"
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-state"
          state_object_arn = "arn:aws:s3:::unit-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  assert {
    condition     = output.application_retirement_roles["demo"].role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
    error_message = "Non-overlapping or legacy trust must preserve the intended retirement opt-in behavior."
  }
}
