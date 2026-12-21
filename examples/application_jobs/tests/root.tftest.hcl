# Exercise the complete root without backend access or AWS API reads.
# New resource ARNs remain unknown so a first deployment must still plan.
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
    unit-staging-reports-job-broker-execution        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-job-broker-execution-boundary"
    unit-staging-reports-report-ecs-execution        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
    unit-staging-reports-report-ecs-task             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-task-boundary"
    unit-staging-reports-report-launcher             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"
    unit-staging-reports-nightly-scheduler-execution = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-nightly-scheduler-execution-boundary"
  }

  jobs = {
    report = {
      repository_key = "worker"
      image_digest   = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      cpu            = 256
      memory         = 512
      command        = ["generate-report"]
      sidecars = {
        prepare = {
          repository_key = "api"
          image_digest   = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
          command        = ["prepare"]
        }
      }
      depends_on = [{ container_name = "prepare", condition = "SUCCESS" }]
    }
  }
}

override_data {
  target = module.application_jobs.module.application_foundation_contract.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.application_jobs.module.ecs_job_scheduler.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.application_jobs.module.application_foundation_contract.data.aws_ssm_parameter.foundation
  values = {
    arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    type           = "String"
    version        = 12
    insecure_value = file("tests/fixtures/foundation-v1.json")
  }
}

run "default_root_preserves_release_outputs" {
  command = plan

  assert {
    condition = (
      output.name_prefix == "unit-staging-reports" &&
      output.broker.observability.metric_namespace == "TerraformSecureBaseline/Jobs/unit-staging-reports" &&
      toset(keys(output.broker.observability.alarm_arns)) == toset(["LaunchRejected", "RecoveryAttention", "TaskFailure", "BrokerFault", "QueueAge_requests", "QueueAge_completion"]) &&
      output.foundation_publication.name == var.expected_publication.name &&
      output.foundation_publication.version == var.expected_publication.version &&
      output.foundation_publication.foundation_revision == var.expected_publication.foundation_revision &&
      output.foundation_publication.terraform_value_sha256 == var.expected_publication.value_sha256 &&
      output.foundation.account_id == var.account_id &&
      output.foundation.region == var.primary_region &&
      output.job_infrastructure.application_id == var.application_id &&
      output.job_infrastructure.keys == jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports
    )
    error_message = "The application root must preserve the independently expected publication and selected foundation references."
  }

  assert {
    condition = (
      keys(output.jobs) == ["report"] &&
      output.jobs.report.task_definition.family == "unit-staging-reports-job-report" &&
      output.jobs.report.execution_role.name == "unit-staging-reports-report-ecs-execution" &&
      output.jobs.report.task_role.name == "unit-staging-reports-report-ecs-task" &&
      output.jobs.report.launcher_role.name == "unit-staging-reports-report-launcher" &&
      output.broker.request_queue.name == "unit-staging-reports-job-broker-requests" &&
      output.broker.completion_delivery.event_source_mapping_uuid == null &&
      output.scheduler.group == null &&
      length(output.scheduler.schedules) == 0 &&
      length(output.scheduler.execution_roles) == 0
    )
    error_message = "The root must compose the requested job and expose inactive broker infrastructure without creating schedules by default."
  }
}

run "configured_schedule_stays_disabled" {
  command = plan

  variables {
    admission_generation         = "generation-reviewed"
    on_demand_producer_role_arns = ["arn:aws:iam::123456789012:role/reports-api"]
    retained_completion_job_keys = ["retired"]
    schedules = {
      nightly = {
        job_key                      = "report"
        schedule_expression          = "cron(0 8 * * ? *)"
        timezone                     = "America/New_York"
        maximum_retry_attempts       = 2
        maximum_event_age_in_seconds = 1800
      }
    }
  }

  assert {
    condition = (
      output.scheduler.group.name == "unit-staging-reports-job-schedules" &&
      keys(output.scheduler.schedules) == ["nightly"] &&
      output.scheduler.schedules.nightly.state == "DISABLED" &&
      output.scheduler.schedules.nightly.job_key == "report" &&
      output.scheduler.execution_roles.nightly.name == "unit-staging-reports-nightly-scheduler-execution" &&
      output.foundation_publication.terraform_value_sha256 == var.expected_publication.value_sha256 &&
      output.broker.completion_delivery.event_source_mapping_uuid == null
    )
    error_message = "Adding schedules through the root must preserve the producer identity and publication without enabling runtime delivery."
  }
}

run "approved_package_preserves_disabled_delivery" {
  command = plan
  variables {
    broker_lambda_package = { bucket = "unit-release-plans", key = "broker-artifacts/reports/123/1/broker.zip", version_id = "reviewed-v1" }
  }
  assert {
    condition     = module.application_jobs.broker.lambda_function.name == "unit-staging-reports-job-broker"
    error_message = "A protected package can create the broker without changing runtime delivery controls."
  }
}

run "protected_launcher_stays_pinned_during_registration" {
  command = plan
  variables {
    approved_launcher_task_definition_arns = {
      report = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:17"
    }
  }
  assert {
    condition     = output.launcher_task_definition_arns == var.approved_launcher_task_definition_arns
    error_message = "The protected selection must remain known while the new task ARN is unknown."
  }
}

run "unselected_launcher_follows_registration" {
  command = plan
  override_resource {
    target          = module.application_jobs.module.ecs_task.aws_ecs_task_definition.jobs["report"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-staging-reports-job-report:18" }
  }
  assert {
    condition     = output.launcher_task_definition_arns.report == output.jobs.report.task_definition.arn
    error_message = "Omitting the selection must keep legacy registration behavior."
  }
}
