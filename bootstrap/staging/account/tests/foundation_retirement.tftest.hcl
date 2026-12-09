mock_provider "aws" {
  mock_data "aws_iam_policy_document" { defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" } }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name              = "unit"
  environment             = "staging"
  primary_region          = "us-east-1"
  enable_github_oidc      = true
  owner_github            = "example"
  repo_github             = "platform"
  tf_state_bucket_arn     = "arn:aws:s3:::unit-foundation-state"
  tf_state_bucket_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_role.foundation_retirement[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/foundation-retirement/unit-staging-foundation-retire" }
}
override_resource {
  target          = module.release_coordination[0].aws_kms_key.coordination
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222" }
}
override_resource {
  target          = module.release_coordination[0].aws_kms_key.artifacts
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333" }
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
run "default_retirement_absent" {
  command = plan
  assert {
    condition     = (output.foundation_retirement == null)
    error_message = "Foundation retirement isolation or wiring changed."
  }
}
run "executor_and_retained_transports" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "staging-retire",
      "resources" : {
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-staging/api"
        ]
      }
    }
    release_coordination = {
      "github" : {
        "repository" : "example/platform",
        "environment" : "coordinator"
      },
      "administrator_role_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "job_fencing" : {
        "github" : {
          "repository" : "example/platform",
          "inspection_environment" : "inspect",
          "fencing_environment" : "fence",
          "publication_environment" : "publish"
        },
        "writer_role_arns" : [
          "arn:aws:iam::123456789012:role/unit-staging-github-apply-role"
        ],
        "retained_authority_role_arns" : [
          "arn:aws:iam::123456789012:role/Bootstrap",
          "arn:aws:iam::123456789012:role/foundation-retirement/unit-staging-foundation-retire",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-upload",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-download"
        ],
        "capture_applications" : []
      }
    }
  }
  assert {
    condition = (
      output.foundation_retirement.executor.role_arn == "arn:aws:iam::123456789012:role/foundation-retirement/unit-staging-foundation-retire" &&
      output.foundation_retirement.executor.state_object_arn == "arn:aws:s3:::unit-foundation-state/baseline/staging.tfstate" &&
      output.foundation_retirement.artifacts.key_prefix == "foundation-retirement-plans/" &&
      contains(output.job_fencing.retained_authority_role_arns, output.foundation_retirement.executor.role_arn) &&
      contains(local.foundation_retirement_protected, "arn:aws:dynamodb:us-east-1:123456789012:table/unit-staging-release-coordination")
    )
    error_message = "Foundation retirement isolation or wiring changed."
  }
}
run "reject_unregistered_retirement_authorities" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "staging-retire",
      "resources" : {
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-staging/api"
        ]
      }
    }
    release_coordination = {
      "github" : {
        "repository" : "example/platform",
        "environment" : "coordinator"
      },
      "administrator_role_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "job_fencing" : {
        "github" : {
          "repository" : "example/platform",
          "inspection_environment" : "inspect",
          "fencing_environment" : "fence",
          "publication_environment" : "publish"
        },
        "writer_role_arns" : [
          "arn:aws:iam::123456789012:role/unit-staging-github-apply-role"
        ],
        "retained_authority_role_arns" : [
          "arn:aws:iam::123456789012:role/Bootstrap"
        ],
        "capture_applications" : []
      }
    }
  }
  expect_failures = [var.foundation_retirement]
}
run "reject_coordinator_trust_overlap" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "coordinator",
      "resources" : {
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-staging/api"
        ]
      }
    }
    release_coordination = {
      "github" : {
        "repository" : "example/platform",
        "environment" : "coordinator"
      },
      "administrator_role_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "job_fencing" : {
        "github" : {
          "repository" : "example/platform",
          "inspection_environment" : "inspect",
          "fencing_environment" : "fence",
          "publication_environment" : "publish"
        },
        "writer_role_arns" : [
          "arn:aws:iam::123456789012:role/unit-staging-github-apply-role"
        ],
        "retained_authority_role_arns" : [
          "arn:aws:iam::123456789012:role/Bootstrap",
          "arn:aws:iam::123456789012:role/foundation-retirement/unit-staging-foundation-retire",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-upload",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-download"
        ],
        "capture_applications" : []
      }
    }
  }
  expect_failures = [var.foundation_retirement]
}
run "reject_application_retirement_overlap" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "demo-retire",
      "resources" : {
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-staging/api"
        ]
      }
    }
    release_coordination = {
      "github" : {
        "repository" : "example/platform",
        "environment" : "coordinator"
      },
      "administrator_role_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "job_fencing" : {
        "github" : {
          "repository" : "example/platform",
          "inspection_environment" : "inspect",
          "fencing_environment" : "fence",
          "publication_environment" : "publish"
        },
        "writer_role_arns" : [
          "arn:aws:iam::123456789012:role/unit-staging-github-apply-role"
        ],
        "retained_authority_role_arns" : [
          "arn:aws:iam::123456789012:role/Bootstrap",
          "arn:aws:iam::123456789012:role/foundation-retirement/unit-staging-foundation-retire",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-upload",
          "arn:aws:iam::123456789012:role/release-artifacts/unit-staging-foundation-retirement-download",
          "arn:aws:iam::123456789012:role/application-deployment/unit-staging-demo-retire"
        ],
        "capture_applications" : []
      }
    }
    application_deployments = {
      "demo" : {
        "github" : {
          "repository" : "example/platform",
          "plan_environment" : "demo-plan",
          "apply_environment" : "demo-apply"
        },
        "retirement_environment" : "demo-retire",
        "backend" : {
          "bucket_arn" : "arn:aws:s3:::demo-state",
          "state_object_arn" : "arn:aws:s3:::demo-state/application.tfstate",
          "lock_object_arn" : "arn:aws:s3:::demo-state/application.tfstate.tflock",
          "cmk_arn" : "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
  }
  expect_failures = [var.foundation_retirement]
}
run "reject_retirement_without_fencing_registration" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "staging-retire",
      "resources" : {
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-staging/api"
        ]
      }
    }
  }
  expect_failures = [var.foundation_retirement]
}
