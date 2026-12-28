output "ecs_job_launches" {
  description = "On-demand ECS launch requests and execution metadata keyed by job name."
  value       = local.ecs_job_launches
}

output "ecs_job_launch" {
  description = "Database job launch configuration for existing callers."
  value       = lookup(local.ecs_job_launches, local.database_job_name, null)
}

output "ecs_job_schedules" {
  description = "EventBridge Scheduler metadata keyed by scheduled job name."

  value = {
    for name, instance in module.ecs_schedule :
    name => instance.schedule
  }
}

output "ecs_service_runtime" {
  description = "Deployment and verification metadata for the application-owned synthetic ECS service."

  value = local.service_configured ? {
    account_id     = local.shared.account_id
    primary_region = local.shared.primary_region
    cluster_arn    = local.shared.cluster_arn

    service_arn         = module.ecs_service[0].services[local.service_name].arn
    service_name        = module.ecs_service[0].services[local.service_name].name
    task_definition_arn = module.ecs_service[0].task_definition_arns[local.service_name]
    security_group_id   = module.ecs_service[0].task_security_group_ids[local.service_name]
    log_group_name      = module.ecs_service[0].log_groups[local.service_name].name

    container_name = local.service_name
    container_port = local.service_port
    image_digest   = var.service.image_digest
    desired_count  = var.service.desired_count
  } : null
}