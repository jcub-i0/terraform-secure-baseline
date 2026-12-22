# Independent plans for the same job. Hold revision 17 until explicit promotion.
# scripts/tests/test-job-revision-registration.py inspects the nested IAM policy
# and EventBridge pattern, neither of which is a public composition output.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

variables {
  cloud_name     = "unit"
  environment    = "staging"
  application_id = "reports"
  account_id     = "123456789012"
  primary_region = "us-east-1"
  expected_publication = {
    name                = "/unit/staging/contracts/foundation/v1"
    arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    version             = 12
    value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
    foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }
  runtime_permissions_boundary_arns = {
    for role in ["job-broker-execution", "report-ecs-execution", "report-ecs-task", "report-launcher"] :
    "unit-staging-reports-${role}" => "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-${role}-boundary"
  }
  retained_completion_job_keys = ["retired"]
  jobs = {
    report = {
      repository_key = "worker"
      image_digest   = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      cpu            = 256
      memory         = 512
    }
  }
}

override_data {
  target = module.application_foundation_contract.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.ecs_job_scheduler.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.application_foundation_contract.data.aws_ssm_parameter.foundation
  values = {
    arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    type           = "String"
    version        = 12
    insecure_value = file("tests/fixtures/foundation-v1.json")
  }
}

# Model all established roles so every inline policy target is known.
override_resource {
  target          = module.ecs_job_broker.aws_iam_role.broker_execution[0]
  override_during = plan
  values = {
    id  = "unit-staging-reports-job-broker-execution"
    arn = "arn:aws:iam::123456789012:role/unit-staging-reports-job-broker-execution"
  }
}

override_resource {
  target          = module.ecs_job_broker.aws_iam_role.launcher["report"]
  override_during = plan
  values = {
    id  = "unit-staging-reports-report-launcher"
    arn = "arn:aws:iam::123456789012:role/unit-staging-reports-report-launcher"
  }
}

override_resource {
  target          = module.ecs_workload_iam.aws_iam_role.ecs_task_execution_roles["report"]
  override_during = plan
  values = {
    id  = "unit-staging-reports-report-ecs-execution"
    arn = "arn:aws:iam::123456789012:role/unit-staging-reports-report-ecs-execution"
  }
}

override_resource {
  target          = module.ecs_workload_iam.aws_iam_role.ecs_task_roles["report"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/unit-staging-reports-report-ecs-task" }
}

# Use the same replacement identities for registration, promotion and rollback.
override_resource {
  target          = module.ecs_task.aws_ecs_task_definition.jobs["report"]
  override_during = plan
  values = {
    arn                  = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:18"
    arn_without_revision = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report"
    revision             = 18
    id                   = "unit-staging-reports-job-report"
    region               = "us-east-1"
  }
}

run "approved_worker" {
  command = plan

  variables {
    jobs = { report = merge(var.jobs.report, {
      image_digest = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }) }
  }

  override_resource {
    target          = module.ecs_task.aws_ecs_task_definition.jobs["report"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:17", revision = 17 }
  }

  assert {
    condition     = output.jobs.report.task_definition.revision == 17 && output.launcher_task_definition_arns.report == output.jobs.report.task_definition.arn
    error_message = "Without an approval map the launcher must follow the registered worker."
  }
}

run "register_worker" {
  command = plan

  # Defer the fixture values so the plan sees unknown replacement ARNs.
  override_resource {
    target          = module.ecs_task.aws_ecs_task_definition.jobs["report"]
    override_during = apply
  }

  variables {
    approved_launcher_task_definition_arns = run.approved_worker.launcher_task_definition_arns
  }

  assert {
    condition = (
      output.jobs.report.task_definition.family == run.approved_worker.jobs.report.task_definition.family &&
      output.launcher_task_definition_arns.report == run.approved_worker.jobs.report.task_definition.arn &&
      local.completion_family_arns == toset([
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report",
        "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-retired"
      ])
    )
    error_message = "The launcher and both completion families must remain known while registering a new image."
  }
}

run "registered_worker_before_promotion" {
  command = plan

  variables {
    approved_launcher_task_definition_arns = run.approved_worker.launcher_task_definition_arns
  }

  assert {
    condition = (
      output.jobs.report.task_definition.revision == 18 &&
      output.jobs.report.task_definition.arn != run.approved_worker.jobs.report.task_definition.arn &&
      output.launcher_task_definition_arns.report == run.approved_worker.jobs.report.task_definition.arn
    )
    error_message = "The registered inventory must expose the new worker even while the launcher retains its prior approval."
  }
}

run "promote_worker" {
  command = plan
  variables {
    approved_launcher_task_definition_arns = { report = run.registered_worker_before_promotion.jobs.report.task_definition.arn }
  }
  assert {
    condition     = output.launcher_task_definition_arns.report == output.jobs.report.task_definition.arn && output.jobs.report.task_definition.revision == 18
    error_message = "Explicit approval must select revision 18 without registering another definition."
  }
}

run "rollback_worker" {
  command = plan
  variables {
    approved_launcher_task_definition_arns = run.approved_worker.launcher_task_definition_arns
  }
  assert {
    condition = (
      output.launcher_task_definition_arns.report == run.approved_worker.jobs.report.task_definition.arn &&
      output.jobs.report.task_definition.arn == run.promote_worker.jobs.report.task_definition.arn
    )
    error_message = "Selecting a retained revision must preserve the registered inventory."
  }
}

run "legacy_null_launcher_selection" {
  command = plan
  variables { approved_launcher_task_definition_arns = null }
  assert {
    condition     = output.launcher_task_definition_arns.report == output.jobs.report.task_definition.arn
    error_message = "An explicit null must preserve automatic selection even with revision retention."
  }
}

run "reject_missing_launcher_approval" {
  command = plan
  variables { approved_launcher_task_definition_arns = {} }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_retained_job_as_active_launcher" {
  command = plan
  variables {
    approved_launcher_task_definition_arns = merge(run.approved_worker.launcher_task_definition_arns, {
      retired = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-retired:4"
    })
  }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_other_job_family" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-retired:17" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_other_environment_launcher" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-prod-reports-job-report:17" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_foreign_launcher_account" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:222222222222:task-definition/unit-staging-reports-job-report:17" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_foreign_launcher_region" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-west-2:123456789012:task-definition/unit-staging-reports-job-report:17" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_foreign_launcher_partition" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws-cn:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:17" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_null_launcher_entry" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = null } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_unqualified_launcher_family" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_wildcard_launcher_revision" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:*" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}

run "reject_zero_launcher_revision" {
  command = plan
  variables { approved_launcher_task_definition_arns = { report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:0" } }
  expect_failures = [var.approved_launcher_task_definition_arns]
}
