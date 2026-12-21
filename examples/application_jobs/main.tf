module "application_jobs" {
  source          = "../../modules/application_jobs"
  retirement_mode = var.retirement_mode

  cloud_name     = var.cloud_name
  environment    = var.environment
  application_id = var.application_id
  account_id     = var.account_id
  primary_region = var.primary_region

  expected_publication              = var.expected_publication
  runtime_permissions_boundary_arns = var.runtime_permissions_boundary_arns

  jobs                                   = var.jobs
  approved_launcher_task_definition_arns = var.approved_launcher_task_definition_arns
  schedules                              = var.schedules
  admission_generation                   = var.admission_generation
  on_demand_producer_role_arns           = var.on_demand_producer_role_arns
  retained_completion_job_keys           = var.retained_completion_job_keys
  evidence_capture                       = var.evidence_capture
  broker_lambda_package                  = var.broker_lambda_package
  queue_age_alarm_threshold_seconds      = var.queue_age_alarm_threshold_seconds
}
