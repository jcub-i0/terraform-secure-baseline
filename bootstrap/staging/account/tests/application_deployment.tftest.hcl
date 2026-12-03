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
  cloud_name     = "unit"
  environment    = "staging"
  primary_region = "us-east-1"
}
run "application_roles_absent_by_default" {
  command = plan
  assert {
    condition     = length(module.application_github_iam) == 0 && length(output.application_deployment_roles) == 0 && length(output.application_runtime_permissions_boundary_arns) == 0
    error_message = "Existing account roots must not create application identities by default."
  }
}
run "configured_application_reuses_account_provider" {
  command = plan
  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "foundation"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
    application_deployments = {
      demo = {
        github = {
          repository        = "example/platform"
          plan_environment  = "demo-staging-plan"
          apply_environment = "demo-staging-apply"
        }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-staging-demo-state"
          state_object_arn = "arn:aws:s3:::unit-staging-demo-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-staging-demo-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  override_resource {
    target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_role.deployment["plan"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-plan" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_role.deployment["apply"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-apply" }
  }
  assert {
    condition = (
      length(module.platform_github_iam) == 1 && length(module.application_github_iam) == 1 &&
      output.application_deployment_roles["demo"].plan_role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-plan" &&
      output.application_deployment_roles["demo"].apply_role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-apply"
    )
    error_message = "The configured application must reuse the existing provider and publish both protected role identities."
  }
}

run "account_owned_runtime_boundary_output" {
  command = plan
  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "foundation"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
    application_deployments = {
      demo = {
        github = {
          repository        = "example/platform"
          plan_environment  = "demo-staging-plan"
          apply_environment = "demo-staging-apply"
        }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-staging-demo-state"
          state_object_arn = "arn:aws:s3:::unit-staging-demo-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-staging-demo-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
        broker_infrastructure = {
          execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
          broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        }
        runtime_roles = {
          "unit-staging-demo-job-broker-execution" = {
            boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
          }
        }
        broker_lambda = {
          environment_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
          artifact = {
            object_arn = "arn:aws:s3:::unit-protected-artifacts/broker/release.zip"
            version_id = "approved-version-1"
          }
        }
      }
    }
  }
  override_resource {
    target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_policy.runtime_boundary["unit-staging-demo-job-broker-execution"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-demo-job-broker-execution-boundary" }
  }
  assert {
    condition = output.application_runtime_permissions_boundary_arns == {
      demo = {
        "unit-staging-demo-job-broker-execution" = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-demo-job-broker-execution-boundary"
      }
    }
    error_message = "Account roots must forward the runtime authority inputs and publish the independent boundary ARN under the application and exact role name."
  }
}

run "completion_scope_selects_separate_boundary" {
  command = plan
  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "foundation"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
    application_deployments = {
      demo = {
        github = {
          repository        = "example/platform"
          plan_environment  = "demo-staging-plan"
          apply_environment = "demo-staging-apply"
        }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-staging-demo-state"
          state_object_arn = "arn:aws:s3:::unit-staging-demo-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-staging-demo-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
        broker_infrastructure = {
          execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
          broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        }
        broker_completion_delivery = {
          alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
        }
      }
    }
  }
  override_resource {
    target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_policy.deployment_boundary["apply"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" }
  }
  assert {
    condition = (
      module.application_github_iam["demo"].permissions_boundary_arns["apply"] == "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" &&
      length(output.application_runtime_permissions_boundary_arns["demo"]) == 0
    )
    error_message = "The account root must forward completion delivery independently of runtime roles and select its separate deployment ceiling."
  }
}

run "scheduler_scope_reuses_registered_runtime_roles" {
  command = plan
  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "foundation"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
    application_deployments = {
      demo = {
        github = {
          repository        = "example/platform"
          plan_environment  = "demo-staging-plan"
          apply_environment = "demo-staging-apply"
        }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-staging-demo-state"
          state_object_arn = "arn:aws:s3:::unit-staging-demo-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-staging-demo-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
        broker_infrastructure = {
          execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
          broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        }
        scheduler_infrastructure = {
          schedule_keys   = ["archive"]
          alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
        }
        runtime_roles = {
          "unit-staging-demo-archive-scheduler-execution" = {
            boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
          }
        }
      }
    }
  }
  override_resource {
    target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_policy.deployment_boundary["apply"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" }
  }
  assert {
    condition = (
      module.application_github_iam["demo"].permissions_boundary_arns["apply"] == "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" &&
      toset(keys(output.application_runtime_permissions_boundary_arns["demo"])) == toset(["unit-staging-demo-archive-scheduler-execution"])
    )
    error_message = "The account root must forward Scheduler infrastructure and its registered execution role and select the separate deployment ceiling."
  }
}

run "task_scope_reuses_registered_ecs_roles" {
  command = plan
  variables {
    enable_github_oidc  = true
    owner_github        = "example"
    repo_github         = "foundation"
    tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
    application_deployments = {
      demo = {
        github = {
          repository        = "example/platform"
          plan_environment  = "demo-staging-plan"
          apply_environment = "demo-staging-apply"
        }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-staging-demo-state"
          state_object_arn = "arn:aws:s3:::unit-staging-demo-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-staging-demo-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
        broker_infrastructure = {
          execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
          broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        }
        foundation_contract_parameter_name = "/tf-secure-baseline/staging/contracts/foundation/v1"
        ecs_task_infrastructure = {
          job_keys = ["archive"]
        }
        runtime_roles = {
          for suffix in ["ecs-execution", "ecs-task"] : "unit-staging-demo-archive-${suffix}" => {
            boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
          }
        }
      }
    }
  }
  override_resource {
    target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
  }
  override_resource {
    target          = module.application_github_iam["demo"].aws_iam_policy.deployment_boundary["apply"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" }
  }
  assert {
    condition = (
      module.application_github_iam["demo"].permissions_boundary_arns["apply"] == "arn:aws:iam::123456789012:policy/application-deployment/unit-staging-demo-apply-boundary" &&
      toset(keys(output.application_runtime_permissions_boundary_arns["demo"])) == toset(["unit-staging-demo-archive-ecs-execution", "unit-staging-demo-archive-ecs-task"])
    )
    error_message = "The account root must forward task infrastructure and its registered ECS roles and select the separate deployment ceiling."
  }
}
