output "ecs_job_launch" {
  description = "Standalone synthetic ECS job launch configuration and execution metadata."

  value = {
    account_id     = var.foundation.account_id
    primary_region = var.foundation.primary_region
    container_name = local.job_name
    log_group_name = module.ecs_task.log_groups[local.job_name].name

    run_task = {
      cluster        = var.foundation.cluster.arn
      taskDefinition = module.ecs_task.task_definitions[local.job_name].arn
      launchType     = "FARGATE"
      # JSON-key-specific Secrets Manager injection requires
      # Linux Fargate platform version 1.4.0 or later.
      platformVersion = "1.4.0"
      count           = 1

      networkConfiguration = {
        awsvpcConfiguration = {
          subnets        = var.foundation.network.compute_private_subnet_ids
          securityGroups = [var.foundation.network.security_group_id]
          assignPublicIp = "DISABLED"
        }
      }
    }
  }
}
