output "name_prefix" {
  description = "Application naming scope."
  value       = module.application_jobs.name_prefix
}

output "foundation_publication" {
  description = "Observed publication metadata, including the Terraform value digest; independent approval remains required."
  value       = module.application_jobs.foundation_publication
}

output "foundation" {
  description = "Reviewed shared foundation references."
  value       = module.application_jobs.foundation
}

output "job_infrastructure" {
  description = "Selected foundation-owned admission gate and application job keys."
  value       = module.application_jobs.job_infrastructure
}

output "jobs" {
  description = "Per-job task definitions, IAM roles, and log groups for protected release preparation."
  value       = module.application_jobs.jobs
}

output "launcher_task_definition_arns" {
  description = "Exact task revisions selected for launcher policies, independently of newly registered job definitions."
  value       = module.application_jobs.launcher_task_definition_arns
}

output "broker" {
  description = "Application-owned broker infrastructure with runtime delivery disabled."
  value       = module.application_jobs.broker
}

output "scheduler" {
  description = "Disabled schedules and their producer identities; these outputs do not approve catalog entries."
  value       = module.application_jobs.scheduler
}

output "evidence_capture" {
  description = "Known capture destination for saved-plan verification, independent of newly created Lambda attributes."
  value       = module.application_jobs.evidence_capture
}
