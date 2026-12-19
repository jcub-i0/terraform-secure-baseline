# Render the real IAM documents through the account root with local identity data.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
}
override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_data {
  target = module.application_github_iam["demo"].data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_data {
  target = module.release_coordination[0].data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["inspect"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-dev-job-fencing-inspect" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["fence"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-dev-job-fencing-fence" }
}
override_resource {
  target          = module.release_coordination[0].aws_iam_role.job_fencing["publish"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/job-fencing/unit-dev-job-fencing-publish" }
}
variables {
  cloud_name          = "unit"
  environment         = "dev"
  primary_region      = "us-east-1"
  enable_github_oidc  = true
  owner_github        = "example"
  repo_github         = "platform"
  tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
  application_deployments = {
    demo = {
      github = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
      protected_deployment = { for mode in ["security", "release", "promotion"] : mode => {
        environment  = "demo-${mode}"
        workflow_ref = "example/platform/.github/workflows/${mode}.yml@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      } }
      backend = {
        bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
        state_object_arn = "arn:aws:s3:::unit-dev-demo-state/application.tfstate"
        lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
        cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      }
      broker_infrastructure = {
        execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
        broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      }
      ecs_task_infrastructure = { job_keys = ["scan"] }
      runtime_roles = { for suffix in ["ecs-task", "ecs-execution", "launcher"] : "unit-dev-demo-scan-${suffix}" => {
        boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
      } }
    }
  }
  release_coordination = {
    github                     = { repository = "example/platform", environment = "coordinator" }
    administrator_role_arns    = ["arn:aws:iam::123456789012:role/Bootstrap"]
    broker_artifact_publishers = { demo = { repository = "example/platform", environment = "broker-publish" } }
    job_fencing = {
      github                       = { repository = "example/platform", inspection_environment = "inspect", fencing_environment = "fence", publication_environment = "publish" }
      writer_role_arns             = [for mode in ["plan", "apply", "security", "release", "promotion"] : "arn:aws:iam::123456789012:role/application-deployment/unit-dev-demo-${mode}"]
      retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap"]
      capture_applications         = []
    }
  }
}

run "protected_jobs_have_distinct_authority" {
  command = plan
  assert {
    condition = (
      toset(keys(output.application_protected_role_arns.demo)) == toset(["security", "release", "promotion"]) &&
      toset(keys(output.application_deployment_roles.demo)) == toset(["plan_role_arn", "apply_role_arn"]) &&
      local.broker_reader_modes.demo == tolist(["plan", "security"]) &&
      output.job_fencing.writer_role_arns == toset(var.release_coordination.job_fencing.writer_role_arns)
    )
    error_message = "Account bootstrap must expose separate specialist roles and cover them in the configured writer inventory."
  }
}

run "reject_missing_promotion_writer" {
  command = plan
  variables {
    release_coordination = merge(var.release_coordination, {
      job_fencing = merge(var.release_coordination.job_fencing, {
        writer_role_arns = [for arn in var.release_coordination.job_fencing.writer_role_arns : arn if !endswith(arn, "-promotion")]
      })
    })
  }
  expect_failures = [var.release_coordination]
}

run "reject_coordinator_sharing_security_subject" {
  command = plan
  variables {
    release_coordination = merge(var.release_coordination, {
      github = { repository = "example/platform", environment = "DEMO-SECURITY" }
    })
  }
  expect_failures = [var.release_coordination]
}

run "reject_specialist_as_foundation_planner" {
  command = plan
  variables {
    application_deployments = {
      demo = merge(var.application_deployments.demo, {
        protected_deployment = merge(var.application_deployments.demo.protected_deployment, {
          promotion = merge(var.application_deployments.demo.protected_deployment.promotion, { environment = "dev-plan" })
        })
      })
    }
  }
  expect_failures = [var.application_deployments]
}
