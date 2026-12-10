mock_provider "aws" {
  override_during = plan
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
override_resource {
  target          = module.application_github_iam["demo"].aws_iam_role.retirement_plan[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire-plan" }
}
run "retirement_planner_and_transport_wiring" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                      = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment      = "demo-retire"
        retirement_plan_environment = "demo-retire-plan"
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
        retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire-plan", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-upload", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-download"]
        capture_applications         = []
      }
    }
  }
  assert {
    condition     = output.application_retirement_roles["demo"].plan_role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire-plan"
    error_message = "Retirement planner and isolated transports must be wired through the account root."
  }
}
run "planner_must_be_retained" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                      = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment      = "demo-retire"
        retirement_plan_environment = "demo-retire-plan"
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
        retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-upload", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-download"]
        capture_applications         = []
      }
    }
  }
  expect_failures = [output.application_retirement_artifacts]
}
run "planner_cannot_share_foundation_plan_subject" {
  command = plan
  variables {
    application_deployments = {
      demo = {
        github                      = { repository = "example/platform", plan_environment = "demo-plan", apply_environment = "demo-apply" }
        retirement_environment      = "demo-retire"
        retirement_plan_environment = "staging-plan"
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
        retained_authority_role_arns = ["arn:aws:iam::123456789012:role/Bootstrap", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire", "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire-plan", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-upload", "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-demo-retirement-download"]
        capture_applications         = []
      }
    }
  }
  expect_failures = [output.application_retirement_artifacts]
}
