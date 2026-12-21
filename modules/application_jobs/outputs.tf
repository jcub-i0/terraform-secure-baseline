output "name_prefix" {
  description = "Application naming scope shared with protected foundation and account configuration."
  value       = local.name_prefix
}

output "foundation_publication" {
  description = "Observed publication metadata, including the Terraform value digest. This is not independent raw-byte approval."
  value       = module.application_foundation_contract.publication
}

output "foundation" {
  description = "Reviewed shared foundation references; not proof of runtime connectivity or permissions."
  value       = module.application_foundation_contract.foundation
}

output "job_infrastructure" {
  description = "Selected foundation-owned admission gate and application job keys."
  value       = module.application_foundation_contract.job_infrastructure
}

output "jobs" {
  description = "Registered job definitions, IAM identities, and log groups for protected release preparation."
  value = {
    for job_key, task in module.ecs_task.task_definitions : job_key => {
      task_definition = task
      execution_role  = module.ecs_workload_iam.execution_roles[job_key]
      task_role       = module.ecs_workload_iam.task_roles[job_key]
      launcher_role   = module.ecs_job_broker.launcher_roles[job_key]
      log_group       = module.ecs_task.log_groups[job_key]
    }
  }
}

output "launcher_task_definition_arns" {
  description = "Task revisions selected for launcher policies, keyed by job. These can differ from the registered definitions in jobs."
  value       = local.launcher_task_definition_arns
}

output "broker" {
  description = "Application-owned broker infrastructure. An optional approved package creates only disabled runtime infrastructure."
  value = {
    lambda_function     = module.ecs_job_broker.broker_lambda
    execution_role      = module.ecs_job_broker.broker_execution_role
    request_queue       = module.ecs_job_broker.broker_request_queue
    processing_dlq      = module.ecs_job_broker.broker_processing_dlq
    execution_ledger    = module.ecs_job_broker.execution_ledger
    log_group           = module.ecs_job_broker.broker_log_group
    completion_delivery = module.ecs_job_broker.broker_completion_delivery
    evidence_capture    = module.ecs_job_broker.evidence_capture
    observability       = module.ecs_job_broker.broker_observability
  }
}

output "scheduler" {
  description = "Disabled schedules and their producer identities. Unique role IDs are evidence for later independent catalog approval."
  value = {
    group           = module.ecs_job_scheduler.schedule_group
    schedules       = module.ecs_job_scheduler.schedules
    execution_roles = module.ecs_job_scheduler.execution_roles
  }
}

output "evidence_capture" {
  description = "Known capture destination for saved-plan verification, independent of newly created Lambda attributes."
  value       = module.ecs_job_broker.evidence_capture
}
