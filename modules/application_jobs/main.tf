data "aws_partition" "current" {}

module "application_foundation_contract" {
  source = "../application_foundation_contract"

  account_id           = var.account_id
  primary_region       = var.primary_region
  environment          = var.environment
  expected_publication = var.expected_publication
  ecr_repository_keys  = local.repository_keys
  job_application_id   = var.application_id
}

module "ecs_workload_iam" {
  source = "../ecs_workload_iam"

  name_prefix    = local.name_prefix
  environment    = var.environment
  account_id     = var.account_id
  primary_region = var.primary_region

  workloads = {
    for job_key, job in var.jobs : job_key => {
      ecr_repository_arns = [
        for key in local.job_repository_keys[job_key] :
        module.application_foundation_contract.ecr_repositories[key].arn
      ]
      guardduty_agent_ecr_repository_arns = (
        module.application_foundation_contract.foundation.ecs.guardduty_agent_ecr_repository_arn == null ? [] :
        [module.application_foundation_contract.foundation.ecs.guardduty_agent_ecr_repository_arn]
      )
      log_group_arns = [local.job_log_group_arns[job_key]]
      log_cmk_arn    = module.application_foundation_contract.job_infrastructure.keys.logs_cmk_arn

      execution_secret_arns         = job.execution_secret_arns
      execution_ssm_parameter_arns  = job.execution_ssm_parameter_arns
      task_execution_kms_key_arns   = job.task_execution_kms_key_arns
      task_role_managed_policy_arns = job.task_role_managed_policy_arns

      execution_permissions_boundary_arn = lookup(var.runtime_permissions_boundary_arns, "${local.name_prefix}-${job_key}-ecs-execution", null)
      task_permissions_boundary_arn      = lookup(var.runtime_permissions_boundary_arns, "${local.name_prefix}-${job_key}-ecs-task", null)
    }
  }
}

module "ecs_task" {
  source = "../ecs_task"

  name_prefix               = local.name_prefix
  environment               = var.environment
  primary_region            = var.primary_region
  logs_cmk_arn              = module.application_foundation_contract.job_infrastructure.keys.logs_cmk_arn
  cloudwatch_retention_days = module.application_foundation_contract.foundation.logging.cloudwatch_retention_days
  retain_task_definitions   = true

  tasks = {
    for job_key, job in var.jobs : job_key => {
      image              = "${module.application_foundation_contract.ecr_repositories[job.repository_key].repository_url}@${job.image_digest}"
      cpu                = job.cpu
      memory             = job.memory
      execution_role_arn = module.ecs_workload_iam.execution_roles[job_key].arn
      task_role_arn      = module.ecs_workload_iam.task_roles[job_key].arn

      cpu_architecture      = job.cpu_architecture
      command               = job.command
      environment_variables = job.environment_variables
      secrets               = job.secrets
      task_volumes          = job.task_volumes
      ephemeral_storage_gib = job.ephemeral_storage_gib
      mount_points          = job.mount_points
      depends_on            = job.depends_on

      sidecars = {
        for sidecar_key, sidecar in job.sidecars : sidecar_key => {
          image                 = "${module.application_foundation_contract.ecr_repositories[sidecar.repository_key].repository_url}@${sidecar.image_digest}"
          essential             = sidecar.essential
          command               = sidecar.command
          environment_variables = sidecar.environment_variables
          secrets               = sidecar.secrets
        }
      }
    }
  }
}

module "ecs_job_broker" {
  source = "../ecs_job_broker"

  name_prefix          = local.name_prefix
  environment          = var.environment
  approved_cluster_arn = module.application_foundation_contract.foundation.ecs.cluster_arn

  jobs = {
    for job_key, task in module.ecs_task.task_definitions : job_key => {
      task_definition_arn               = local.launcher_task_definition_arns[job_key]
      execution_role_arn                = task.execution_role_arn
      task_role_arn                     = task.task_role_arn
      launcher_permissions_boundary_arn = lookup(var.runtime_permissions_boundary_arns, "${local.name_prefix}-${job_key}-launcher", null)
    }
  }

  broker_permissions_boundary_arn   = lookup(var.runtime_permissions_boundary_arns, "${local.name_prefix}-job-broker-execution", null)
  broker_request_queue_cmk_arn      = module.application_foundation_contract.job_infrastructure.keys.request_queue_cmk_arn
  retirement_mode                   = var.retirement_mode
  execution_ledger_cmk_arn          = module.application_foundation_contract.job_infrastructure.keys.execution_ledger_cmk_arn
  broker_log_cmk_arn                = module.application_foundation_contract.job_infrastructure.keys.logs_cmk_arn
  cloudwatch_retention_days         = module.application_foundation_contract.foundation.logging.cloudwatch_retention_days
  alarm_topic_arn                   = module.application_foundation_contract.foundation.monitoring.alarm_topic_arn
  queue_age_alarm_threshold_seconds = var.queue_age_alarm_threshold_seconds
  admission_gate                    = module.application_foundation_contract.job_infrastructure.admission_gate

  completion_delivery = {
    queue_cmk_arn               = module.application_foundation_contract.job_infrastructure.keys.completion_queue_cmk_arn
    task_definition_family_arns = local.completion_family_arns
  }

  # Only role outputs belong on this edge. Schedule outputs also depend on
  # the broker queue through their targets and would create a dependency cycle.
  request_producer_role_arns = setunion(var.on_demand_producer_role_arns, toset([
    for role in values(module.ecs_job_scheduler.execution_roles) : role.arn
  ]))

  # A protected package may create the function; all runtime delivery stays disabled.
  evidence_capture      = var.evidence_capture
  broker_lambda_package = var.broker_lambda_package
  broker_lambda_cmk_arn = var.broker_lambda_package == null ? null : module.application_foundation_contract.foundation.security.lambda_kms_key_arn
}

module "ecs_job_scheduler" {
  source = "../ecs_job_scheduler"

  name_prefix                  = local.name_prefix
  environment                  = var.environment
  broker_request_queue_arn     = module.ecs_job_broker.broker_request_queue.arn
  broker_request_queue_cmk_arn = module.application_foundation_contract.job_infrastructure.keys.request_queue_cmk_arn
  dlq_kms_key_arn              = module.application_foundation_contract.job_infrastructure.keys.request_queue_cmk_arn
  alarm_topic_arn              = module.application_foundation_contract.foundation.monitoring.alarm_topic_arn
  admission_generation         = var.admission_generation

  schedules = {
    for schedule_key, schedule in var.schedules : schedule_key => {
      job_key                      = schedule.job_key
      schedule_expression          = schedule.schedule_expression
      timezone                     = schedule.timezone
      maximum_retry_attempts       = schedule.maximum_retry_attempts
      maximum_event_age_in_seconds = schedule.maximum_event_age_in_seconds
      permissions_boundary_arn     = lookup(var.runtime_permissions_boundary_arns, "${local.name_prefix}-${schedule_key}-scheduler-execution", null)
      enabled                      = false
    }
  }
}
