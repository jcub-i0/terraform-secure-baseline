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