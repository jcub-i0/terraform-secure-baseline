output "task_security_group_ids" {
  description = "ECS task Security Group IDs keyed by service name"

  value = {
    for service_name, security_group in aws_security_group.task_security_groups :
    service_name => security_group.id
  }
}

output "log_groups" {
  description = "ECS CloudWatch log-group metadata keyed by service name"

  value = {
    for service_name, log_group in aws_cloudwatch_log_group.service_logs :
    service_name => {
      arn  = log_group.arn
      name = log_group.name
    }
  }
}

output "task_definition_arns" {
  description = "Registered ECS task definition ARNs keyed by service name"
  value       = local.registered_task_definition_arns
}

output "service_task_definition_arns" {
  description = "Task revisions selected for fixed-count and autoscaled ECS services, keyed by service name."
  value       = local.service_task_definition_arns
}

output "services" {
  description = "ECS service metadata keyed by service name"

  value = merge(
    {
      for service_name, service in aws_ecs_service.services :
      service_name => {
        arn                                = service.arn
        name                               = service.name
        platform_version                   = service.platform_version
        deployment_minimum_healthy_percent = service.deployment_minimum_healthy_percent
        deployment_maximum_percent         = service.deployment_maximum_percent
        health_check_grace_period_seconds  = service.health_check_grace_period_seconds
        availability_zone_rebalancing      = service.availability_zone_rebalancing
      }
    },
    {
      for service_name, service in aws_ecs_service.autoscaled_services :
      service_name => {
        arn                                = service.arn
        name                               = service.name
        platform_version                   = service.platform_version
        deployment_minimum_healthy_percent = service.deployment_minimum_healthy_percent
        deployment_maximum_percent         = service.deployment_maximum_percent
        health_check_grace_period_seconds  = service.health_check_grace_period_seconds
        availability_zone_rebalancing      = service.availability_zone_rebalancing
      }
    },
  )
}

output "autoscaling_targets" {
  description = "Application Auto Scaling targets for autoscaled ECS services."

  value = {
    for service_name, target in aws_appautoscaling_target.ecs_services :
    service_name => {
      arn                = target.arn
      resource_id        = target.resource_id
      min_capacity       = target.min_capacity
      max_capacity       = target.max_capacity
      scalable_dimension = target.scalable_dimension
      service_namespace  = target.service_namespace
    }
  }
}

output "autoscaling_cpu_policies" {
  description = "CPU target-tracking scaling policies keyed by ECS service name."

  value = {
    for service_name, policy in aws_appautoscaling_policy.ecs_cpu_target_tracking :
    service_name => {
      arn                = policy.arn
      name               = policy.name
      policy_type        = policy.policy_type
      resource_id        = policy.resource_id
      scalable_dimension = policy.scalable_dimension
      service_namespace  = policy.service_namespace

      target_value = policy.target_tracking_scaling_policy_configuration[0].target_value

      scale_in_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_in_cooldown
      )

      scale_out_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_out_cooldown
      )

      predefined_metric_type = (
        policy.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type
      )
    }
  }
}

output "autoscaling_memory_policies" {
  description = "Memory target-tracking scaling policies keyed by ECS service name."

  value = {
    for service_name, policy in aws_appautoscaling_policy.ecs_memory_target_tracking :
    service_name => {
      arn                = policy.arn
      name               = policy.name
      policy_type        = policy.policy_type
      resource_id        = policy.resource_id
      scalable_dimension = policy.scalable_dimension
      service_namespace  = policy.service_namespace

      target_value = policy.target_tracking_scaling_policy_configuration[0].target_value

      scale_in_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_in_cooldown
      )

      scale_out_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_out_cooldown
      )

      predefined_metric_type = (
        policy.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type
      )
    }
  }
}

output "autoscaling_alb_request_policies" {
  description = "ALB request-count target-tracking scaling policies keyed by ECS service name"

  value = {
    for service_name, policy in aws_appautoscaling_policy.ecs_alb_request_target_tracking :
    service_name => {
      arn                = policy.arn
      name               = policy.name
      policy_type        = policy.policy_type
      resource_id        = policy.resource_id
      scalable_dimension = policy.scalable_dimension
      service_namespace  = policy.service_namespace

      target_value = policy.target_tracking_scaling_policy_configuration[0].target_value

      scale_in_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_in_cooldown
      )

      scale_out_cooldown = (
        policy.target_tracking_scaling_policy_configuration[0].scale_out_cooldown
      )

      predefined_metric_type = (
        policy.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].predefined_metric_type
      )

      resource_label = (
        policy.target_tracking_scaling_policy_configuration[0].predefined_metric_specification[0].resource_label
      )
    }
  }
}
