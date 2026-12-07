# Plans use the real provider for policy rendering, with all AWS reads overridden.
# Resource ARNs stay unknown unless a run explicitly overrides them.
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
    "unit-staging-reports-job-broker-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-job-broker-execution-boundary"
    "unit-staging-reports-report-ecs-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
    "unit-staging-reports-report-ecs-task"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-task-boundary"
    "unit-staging-reports-report-launcher"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"
    "unit-staging-reports-archive-ecs-execution"       = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-execution-boundary"
    "unit-staging-reports-archive-ecs-task"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-task-boundary"
    "unit-staging-reports-archive-launcher"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-launcher-boundary"
    "unit-staging-reports-nightly-scheduler-execution" = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-nightly-scheduler-execution-boundary"
    "unit-staging-reports-weekly-scheduler-execution"  = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-weekly-scheduler-execution-boundary"
  }
  jobs = {
    report = {
      repository_key                = "worker"
      image_digest                  = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      cpu                           = 256
      memory                        = 512
      command                       = ["generate-report"]
      environment_variables         = { MODE = "report" }
      secrets                       = { TOKEN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:reports-token-abcdef:token::" }
      execution_secret_arns         = ["arn:aws:secretsmanager:us-east-1:123456789012:secret:reports-token-abcdef"]
      execution_ssm_parameter_arns  = ["arn:aws:ssm:us-east-1:123456789012:parameter/reports/config"]
      task_execution_kms_key_arns   = ["arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"]
      task_role_managed_policy_arns = ["arn:aws:iam::123456789012:policy/reports-data"]
      task_volumes                  = ["scratch"]
      ephemeral_storage_gib         = 30
      mount_points                  = [{ source_volume = "scratch", container_path = "/scratch", read_only = false }]
      sidecars = {
        prepare = {
          repository_key        = "api"
          image_digest          = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
          command               = ["prepare"]
          environment_variables = { MODE = "prepare" }
        }
      }
      depends_on = [{ container_name = "prepare", condition = "SUCCESS" }]
    }
    archive = {
      repository_key = "worker"
      image_digest   = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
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

run "fresh_on_demand_composition" {
  command = plan

  assert {
    condition = (
      output.name_prefix == "unit-staging-reports" &&
      output.broker.observability.metric_namespace == "TerraformSecureBaseline/Jobs/unit-staging-reports" &&
      toset(keys(output.broker.observability.alarm_arns)) == toset(["LaunchRejected", "RecoveryAttention", "TaskFailure", "BrokerFault", "QueueAge_requests", "QueueAge_completion"]) &&
      output.foundation_publication.terraform_value_sha256 == var.expected_publication.value_sha256 &&
      output.job_infrastructure.application_id == "reports" &&
      output.job_infrastructure.keys == jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports &&
      toset(keys(module.application_foundation_contract.ecr_repositories)) == toset(["api", "worker"]) &&
      local.job_repository_keys.archive == toset(["worker"]) &&
      local.job_repository_keys.report == toset(["worker", "api"])
    )
    error_message = "Composition must preserve the approved publication and select repositories per job, including sidecars."
  }

  assert {
    condition = (
      output.scheduler.group == null &&
      length(output.scheduler.schedules) == 0 &&
      length(output.scheduler.execution_roles) == 0 &&
      module.ecs_job_broker.broker_lambda == null &&
      module.ecs_job_broker.broker_event_source_mapping_uuid == null &&
      output.broker.completion_delivery.event_source_mapping_uuid == null &&
      output.broker.completion_delivery.rule.name == "unit-staging-reports-job-broker-completion"
    )
    error_message = "Initial composition must include completion transport without creating any runtime consumer."
  }

  assert {
    condition = alltrue([
      for key, job in output.jobs :
      job.task_definition.family == "unit-staging-reports-job-${key}" &&
      job.execution_role.name == "unit-staging-reports-${key}-ecs-execution" &&
      job.task_role.name == "unit-staging-reports-${key}-ecs-task" &&
      job.launcher_role.name == "unit-staging-reports-${key}-launcher" &&
      job.log_group.name == "/aws/ecs/unit-staging-reports/jobs/${key}" &&
      local.job_log_group_arns[key] == "arn:aws:logs:us-east-1:123456789012:log-group:${job.log_group.name}"
    ])
    error_message = "Task families, boundary identities, and derived IAM log scopes must agree with the child modules."
  }
}

run "fresh_scheduled_composition" {
  command = plan
  variables {
    admission_generation         = "generation-reviewed"
    on_demand_producer_role_arns = ["arn:aws:iam::123456789012:role/reports-api"]
    schedules = {
      nightly = { job_key = "report", schedule_expression = "rate(1 day)" }
      weekly  = { job_key = "archive", schedule_expression = "rate(7 days)" }
    }
  }
  assert {
    condition = (
      output.foundation_publication.terraform_value_sha256 == var.expected_publication.value_sha256 &&
      toset(keys(output.scheduler.execution_roles)) == toset(["nightly", "weekly"]) &&
      alltrue([for key, schedule in output.scheduler.schedules :
        schedule.state == "DISABLED" && schedule.job_key == var.schedules[key].job_key &&
        output.scheduler.execution_roles[key].name == "unit-staging-reports-${key}-scheduler-execution"
      ]) && module.ecs_job_broker.broker_lambda == null
    )
    error_message = "A first plan with two unknown producer ARNs must stay acyclic, keep the reader at Plan, and disable all schedules."
  }
}

run "retained_completion_scope" {
  command = plan
  variables { retained_completion_job_keys = ["retired", "report"] }
  override_resource {
    target          = module.ecs_task.aws_ecs_task_definition.jobs["report"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:7" }
  }
  override_resource {
    target          = module.ecs_task.aws_ecs_task_definition.jobs["archive"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-archive:3" }
  }
  assert {
    condition = local.completion_family_arns == toset([
      "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report",
      "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-archive",
      "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-retired"
    ])
    error_message = "Completion coverage must include current and retained application families, without revisions or duplicates."
  }
}

run "reject_empty_jobs" {
  command = plan
  variables { jobs = {} }
  expect_failures = [var.jobs]
}

run "reject_unknown_scheduled_job" {
  command = plan
  variables {
    admission_generation = "generation-reviewed"
    schedules            = { nightly = { job_key = "missing", schedule_expression = "rate(1 day)" } }
  }
  expect_failures = [var.schedules]
}

run "reject_wrong_publication_scope" {
  command = plan
  variables { cloud_name = "different" }
  expect_failures = [var.expected_publication, var.runtime_permissions_boundary_arns]
}

run "reject_missing_task_boundary" {
  command = plan
  variables {
    runtime_permissions_boundary_arns = {
      "unit-staging-reports-job-broker-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-job-broker-execution-boundary"
      "unit-staging-reports-report-ecs-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
      "unit-staging-reports-report-launcher"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"
      "unit-staging-reports-archive-ecs-execution"       = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-execution-boundary"
      "unit-staging-reports-archive-ecs-task"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-task-boundary"
      "unit-staging-reports-archive-launcher"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-launcher-boundary"
      "unit-staging-reports-nightly-scheduler-execution" = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-nightly-scheduler-execution-boundary"
      "unit-staging-reports-weekly-scheduler-execution"  = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-weekly-scheduler-execution-boundary"
    }
  }
  expect_failures = [var.runtime_permissions_boundary_arns]
}

run "reject_reused_task_boundary" {
  command = plan
  variables {
    runtime_permissions_boundary_arns = {
      "unit-staging-reports-job-broker-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-job-broker-execution-boundary"
      "unit-staging-reports-report-ecs-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
      "unit-staging-reports-report-ecs-task"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
      "unit-staging-reports-report-launcher"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"
      "unit-staging-reports-archive-ecs-execution"       = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-execution-boundary"
      "unit-staging-reports-archive-ecs-task"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-task-boundary"
      "unit-staging-reports-archive-launcher"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-launcher-boundary"
      "unit-staging-reports-nightly-scheduler-execution" = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-nightly-scheduler-execution-boundary"
      "unit-staging-reports-weekly-scheduler-execution"  = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-weekly-scheduler-execution-boundary"
    }
  }
  expect_failures = [var.runtime_permissions_boundary_arns]
}

run "reject_retained_family_escape" {
  command = plan
  variables { retained_completion_job_keys = ["*"] }
  expect_failures = [var.retained_completion_job_keys]
}

run "resolved_identity_wiring" {
  command = plan
  variables {
    admission_generation         = "generation-reviewed"
    on_demand_producer_role_arns = ["arn:aws:iam::123456789012:role/reports-api"]
    schedules = {
      nightly = { job_key = "report", schedule_expression = "rate(1 day)" }
      weekly  = { job_key = "archive", schedule_expression = "rate(7 days)" }
    }
  }
  override_resource {
    target          = module.ecs_workload_iam.aws_iam_role.ecs_task_execution_roles["report"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-staging-reports-report-ecs-execution" }
  }
  override_resource {
    target          = module.ecs_workload_iam.aws_iam_role.ecs_task_roles["report"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-staging-reports-report-ecs-task" }
  }
  override_resource {
    target          = module.ecs_workload_iam.aws_iam_role.ecs_task_execution_roles["archive"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-staging-reports-archive-ecs-execution" }
  }
  override_resource {
    target          = module.ecs_workload_iam.aws_iam_role.ecs_task_roles["archive"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:role/unit-staging-reports-archive-ecs-task" }
  }
  override_resource {
    target          = module.ecs_job_scheduler.aws_iam_role.scheduler_execution["nightly"]
    override_during = plan
    values = {
      arn       = "arn:aws:iam::123456789012:role/unit-staging-reports-nightly-scheduler-execution"
      unique_id = "AROAEXAMPLENIGHTLY"
    }
  }
  override_resource {
    target          = module.ecs_job_scheduler.aws_iam_role.scheduler_execution["weekly"]
    override_during = plan
    values = {
      arn       = "arn:aws:iam::123456789012:role/unit-staging-reports-weekly-scheduler-execution"
      unique_id = "AROAEXAMPLEWEEKLY"
    }
  }
  assert {
    condition = alltrue([for key, job in output.jobs :
      job.task_definition.execution_role_arn == "arn:aws:iam::123456789012:role/unit-staging-reports-${key}-ecs-execution" &&
      job.task_definition.task_role_arn == "arn:aws:iam::123456789012:role/unit-staging-reports-${key}-ecs-task"
    ])
    error_message = "Each registered definition must use its own generated execution and application roles."
  }
  assert {
    condition = alltrue([for key, role in output.scheduler.execution_roles :
      role.arn == "arn:aws:iam::123456789012:role/unit-staging-reports-${key}-scheduler-execution" &&
      role.unique_id == "AROAEXAMPLE${upper(key)}"
    ])
    error_message = "Composition must preserve Scheduler producer ARNs and unique IAM identities for separate approval."
  }
}

run "approved_package_preserves_disabled_delivery" {
  command = plan
  variables {
    broker_lambda_package = { bucket = "unit-release-plans", key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
  }
  assert {
    condition     = module.ecs_job_broker.broker_lambda.name == "unit-staging-reports-job-broker"
    error_message = "A protected package can create the broker without changing runtime delivery controls."
  }
}
