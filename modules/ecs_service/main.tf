locals {
  registered_task_definition_arns = {
    for key, task in aws_ecs_task_definition.task_definitions : key => task.arn
  }
  service_task_definition_arns = (
    var.approved_service_task_definition_arns == null
    ? local.registered_task_definition_arns
    : var.approved_service_task_definition_arns
  )

  # Fixed-count services remain on the original aws_ecs_service.services
  # resource address so Terraform continues to own desired_count and existing
  # v1.8 state addresses remain stable.
  fixed_services = {
    for service_name, service in var.services :
    service_name => service
    if service.scaling == null
  }

  # Autoscaled services require a separate ECS resource because Terraform
  # lifecycle.ignore_changes cannot be selected conditionally per for_each
  # instance. Application Auto Scaling owns desired_count after creation.
  autoscaled_services = {
    for service_name, service in var.services :
    service_name => service
    if service.scaling != null
  }

  cpu_target_tracking_services = {
    for service_name, service in local.autoscaled_services :
    service_name => service
    if service.scaling.cpu_target_percent != null
  }

  memory_target_tracking_services = {
    for service_name, service in local.autoscaled_services :
    service_name => service
    if service.scaling.memory_target_percent != null
  }

  alb_request_target_tracking_services = {
    for service_name, service in local.autoscaled_services :
    service_name => service
    if service.scaling.alb_requests_per_target != null
  }
}

resource "aws_security_group" "task_security_groups" {
  for_each = var.services

  name        = "${var.name_prefix}-${each.key}-ECS-Task-SG"
  description = "Security Group for ECS service ${each.key}"
  vpc_id      = var.vpc_id

  tags = {
    Name        = "${var.name_prefix}-${each.key}-ECS-Task-SG"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_ecs_task_definition" "task_definitions" {
  for_each = var.services

  skip_destroy             = var.retain_task_definitions
  family                   = "${var.name_prefix}-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"

  cpu    = each.value.cpu
  memory = each.value.memory

  execution_role_arn = each.value.execution_role_arn
  task_role_arn      = each.value.task_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = each.value.cpu_architecture
  }

  dynamic "volume" {
    for_each = each.value.task_volumes

    content {
      name = volume.value
    }
  }

  dynamic "ephemeral_storage" {
    for_each = each.value.ephemeral_storage_gib == null ? [] : [each.value.ephemeral_storage_gib]

    content {
      size_in_gib = ephemeral_storage.value
    }
  }

  container_definitions = jsonencode(concat(
    [
      merge(
        {
          name      = each.key
          image     = each.value.image
          essential = true

          portMappings = [
            {
              containerPort = each.value.container_port
              hostPort      = each.value.container_port
              protocol      = "tcp"
            }
          ]

          environment = [
            for name, value in each.value.environment_variables : {
              name  = name
              value = value
            }
          ]

          secrets = [
            for name, value_from in each.value.secrets : {
              name      = name
              valueFrom = value_from
            }
          ]

          logConfiguration = {
            logDriver = "awslogs"

            options = {
              awslogs-group         = aws_cloudwatch_log_group.service_logs[each.key].name
              awslogs-region        = var.primary_region
              awslogs-stream-prefix = "ecs"

              mode = "non-blocking"
            }
          }
        },

        each.value.health_check == null ? {} : {
          healthCheck = {
            command     = each.value.health_check.command
            interval    = each.value.health_check.interval
            timeout     = each.value.health_check.timeout
            retries     = each.value.health_check.retries
            startPeriod = each.value.health_check.start_period
          }
        },

        each.value.start_timeout_seconds == null ? {} : {
          startTimeout = each.value.start_timeout_seconds
        },

        each.value.stop_timeout_seconds == null ? {} : {
          stopTimeout = each.value.stop_timeout_seconds
        },

        length(each.value.depends_on) == 0 ? {} : {
          dependsOn = [
            for dependency in each.value.depends_on : {
              containerName = dependency.container_name
              condition     = dependency.condition
            }
          ]
        },

        length(each.value.mount_points) == 0 ? {} : {
          mountPoints = [
            for mount in each.value.mount_points : {
              sourceVolume  = mount.source_volume
              containerPath = mount.container_path
              readOnly      = mount.read_only
            }
          ]
        }
      )
    ],
    [
      for sidecar_name in sort(keys(each.value.sidecars)) : merge(
        {
          name      = sidecar_name
          image     = each.value.sidecars[sidecar_name].image
          essential = each.value.sidecars[sidecar_name].essential

          environment = [
            for name, value in each.value.sidecars[sidecar_name].environment_variables : {
              name  = name
              value = value
            }
          ]

          secrets = [
            for name, value_from in each.value.sidecars[sidecar_name].secrets : {
              name      = name
              valueFrom = value_from
            }
          ]

          logConfiguration = {
            logDriver = "awslogs"

            options = {
              awslogs-group         = aws_cloudwatch_log_group.service_logs[each.key].name
              awslogs-region        = var.primary_region
              awslogs-stream-prefix = "ecs"

              mode = "non-blocking"
            }
          }
        },

        each.value.sidecars[sidecar_name].health_check == null ? {} : {
          healthCheck = {
            command     = each.value.sidecars[sidecar_name].health_check.command
            interval    = each.value.sidecars[sidecar_name].health_check.interval
            timeout     = each.value.sidecars[sidecar_name].health_check.timeout
            retries     = each.value.sidecars[sidecar_name].health_check.retries
            startPeriod = each.value.sidecars[sidecar_name].health_check.start_period
          }
        },

        each.value.sidecars[sidecar_name].start_timeout_seconds == null ? {} : {
          startTimeout = each.value.sidecars[sidecar_name].start_timeout_seconds
        },

        each.value.sidecars[sidecar_name].stop_timeout_seconds == null ? {} : {
          stopTimeout = each.value.sidecars[sidecar_name].stop_timeout_seconds
        },

        each.value.sidecars[sidecar_name].cpu_units == null ? {} : {
          cpu = each.value.sidecars[sidecar_name].cpu_units
        },

        each.value.sidecars[sidecar_name].memory_limit_mib == null ? {} : {
          memory = each.value.sidecars[sidecar_name].memory_limit_mib
        },

        each.value.sidecars[sidecar_name].memory_reservation_mib == null ? {} : {
          memoryReservation = each.value.sidecars[sidecar_name].memory_reservation_mib
        },

        each.value.sidecars[sidecar_name].command == null ? {} : {
          command = each.value.sidecars[sidecar_name].command
        },

        each.value.sidecars[sidecar_name].entry_point == null ? {} : {
          entryPoint = each.value.sidecars[sidecar_name].entry_point
        },

        length(each.value.sidecars[sidecar_name].port_mappings) == 0 ? {} : {
          portMappings = [
            for port in each.value.sidecars[sidecar_name].port_mappings : {
              containerPort = port.container_port
              hostPort      = port.container_port
              protocol      = port.protocol
            }
          ]
        },

        each.value.sidecars[sidecar_name].read_only_root_filesystem == null ? {} : {
          readonlyRootFilesystem = each.value.sidecars[sidecar_name].read_only_root_filesystem
        },

        length(each.value.sidecars[sidecar_name].depends_on) == 0 ? {} : {
          dependsOn = [
            for dependency in each.value.sidecars[sidecar_name].depends_on : {
              containerName = dependency.container_name
              condition     = dependency.condition
            }
          ]
        },

        length(each.value.sidecars[sidecar_name].mount_points) == 0 ? {} : {
          mountPoints = [
            for mount in each.value.sidecars[sidecar_name].mount_points : {
              sourceVolume  = mount.source_volume
              containerPath = mount.container_path
              readOnly      = mount.read_only
            }
          ]
        }
      )
    ]
  ))

  tags = {
    Name        = "${var.name_prefix}-${each.key}"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_log_group" "service_logs" {
  for_each = var.services

  name              = "/aws/ecs/${var.name_prefix}/${each.key}"
  retention_in_days = var.cloudwatch_retention_days
  kms_key_id        = var.logs_cmk_arn

  tags = {
    Name        = "/aws/ecs/${var.name_prefix}/${each.key}"
    Environment = var.environment
    Terraform   = "true"
  }
}

## ECS task execution IAM policy IDs that must exist before ECS services launch
resource "terraform_data" "ecs_execution_policy_ready" {
  input = var.execution_policy_ids
}

## Optional application task-role policy attachments must exist before launch.
## Empty policy sets create no readiness resources.
resource "terraform_data" "ecs_task_role_policy_ready" {
  for_each = var.task_role_policy_attachment_ids
  input    = each.value
}

## ECS Security Group rule IDs that must exist before ECS services launch
resource "terraform_data" "ecs_security_policy_ready" {
  input = var.security_policy_rule_ids
}

resource "aws_ecs_service" "services" {
  #checkov:skip=CKV_AWS_332:Platform version defaults to LATEST through a configurable module input; Checkov does not resolve the value. Overrides require review, and validate-ecs-runtime.sh checks the live service configuration.
  for_each = local.fixed_services

  name            = "${var.name_prefix}-${each.key}"
  cluster         = var.cluster_arn
  task_definition = local.service_task_definition_arns[each.key]
  desired_count   = each.value.desired_count

  availability_zone_rebalancing = var.availability_zone_rebalancing

  deployment_minimum_healthy_percent = each.value.deployment.minimum_healthy_percent
  deployment_maximum_percent         = each.value.deployment.maximum_percent
  health_check_grace_period_seconds  = each.value.deployment.health_check_grace_period_seconds

  launch_type      = "FARGATE"
  platform_version = var.platform_version

  force_delete = var.force_delete

  network_configuration {
    subnets          = var.compute_private_subnet_ids
    security_groups  = [aws_security_group.task_security_groups[each.key].id]
    assign_public_ip = false
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  dynamic "load_balancer" {
    for_each = each.value.target_group_arn != null ? [each.value.target_group_arn] : []

    content {
      target_group_arn = load_balancer.value
      container_name   = each.key
      container_port   = each.value.container_port
    }
  }

  depends_on = [
    terraform_data.ecs_execution_policy_ready,
    terraform_data.ecs_task_role_policy_ready,
    terraform_data.ecs_security_policy_ready,
  ]

  tags = {
    Name        = "${var.name_prefix}-${each.key}"
    Environment = var.environment
    Terraform   = "true"
  }
}

# Application Auto Scaling owns desired_count after initial service creation.
# Keep this resource separate from fixed-count services so Terraform does not
# reconcile legitimate runtime scaling back to the configured bootstrap count.
resource "aws_ecs_service" "autoscaled_services" {
  #checkov:skip=CKV_AWS_332:Platform version defaults to LATEST through a configurable module input; Checkov does not resolve the value. Overrides require review, and validate-ecs-runtime.sh checks the live service configuration.
  for_each = local.autoscaled_services

  name            = "${var.name_prefix}-${each.key}"
  cluster         = var.cluster_arn
  task_definition = local.service_task_definition_arns[each.key]
  desired_count   = each.value.desired_count

  availability_zone_rebalancing = var.availability_zone_rebalancing

  deployment_minimum_healthy_percent = each.value.deployment.minimum_healthy_percent
  deployment_maximum_percent         = each.value.deployment.maximum_percent
  health_check_grace_period_seconds  = each.value.deployment.health_check_grace_period_seconds

  launch_type      = "FARGATE"
  platform_version = var.platform_version

  force_delete = var.force_delete

  lifecycle {
    ignore_changes = [
      desired_count,
    ]
  }

  network_configuration {
    subnets          = var.compute_private_subnet_ids
    security_groups  = [aws_security_group.task_security_groups[each.key].id]
    assign_public_ip = false
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  dynamic "load_balancer" {
    for_each = each.value.target_group_arn != null ? [each.value.target_group_arn] : []

    content {
      target_group_arn = load_balancer.value
      container_name   = each.key
      container_port   = each.value.container_port
    }
  }

  depends_on = [
    terraform_data.ecs_execution_policy_ready,
    terraform_data.ecs_task_role_policy_ready,
    terraform_data.ecs_security_policy_ready,
  ]

  tags = {
    Name        = "${var.name_prefix}-${each.key}"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_appautoscaling_target" "ecs_services" {
  for_each = local.autoscaled_services

  min_capacity = each.value.scaling.min_capacity
  max_capacity = each.value.scaling.max_capacity

  resource_id = "service/${var.cluster_name}/${aws_ecs_service.autoscaled_services[each.key].name}"

  scalable_dimension = "ecs:service:DesiredCount"
  service_namespace  = "ecs"

  tags = {
    Name        = "${var.name_prefix}-${each.key}-ECS-AutoScaling"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_appautoscaling_policy" "ecs_cpu_target_tracking" {
  for_each = local.cpu_target_tracking_services

  name        = "${var.name_prefix}-${each.key}-ecs-cpu-target-tracking"
  policy_type = "TargetTrackingScaling"

  resource_id        = aws_appautoscaling_target.ecs_services[each.key].resource_id
  scalable_dimension = aws_appautoscaling_target.ecs_services[each.key].scalable_dimension
  service_namespace  = aws_appautoscaling_target.ecs_services[each.key].service_namespace

  target_tracking_scaling_policy_configuration {
    target_value = each.value.scaling.cpu_target_percent

    scale_in_cooldown  = each.value.scaling.scale_in_cooldown_seconds
    scale_out_cooldown = each.value.scaling.scale_out_cooldown_seconds

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageCPUUtilization"
    }
  }
}

resource "aws_appautoscaling_policy" "ecs_memory_target_tracking" {
  for_each = local.memory_target_tracking_services

  name        = "${var.name_prefix}-${each.key}-ecs-memory-target-tracking"
  policy_type = "TargetTrackingScaling"

  resource_id        = aws_appautoscaling_target.ecs_services[each.key].resource_id
  scalable_dimension = aws_appautoscaling_target.ecs_services[each.key].scalable_dimension
  service_namespace  = aws_appautoscaling_target.ecs_services[each.key].service_namespace

  target_tracking_scaling_policy_configuration {
    target_value = each.value.scaling.memory_target_percent

    scale_in_cooldown  = each.value.scaling.scale_in_cooldown_seconds
    scale_out_cooldown = each.value.scaling.scale_out_cooldown_seconds

    predefined_metric_specification {
      predefined_metric_type = "ECSServiceAverageMemoryUtilization"
    }
  }
}

resource "aws_appautoscaling_policy" "ecs_alb_request_target_tracking" {
  for_each = local.alb_request_target_tracking_services

  name        = "${var.name_prefix}-${each.key}-ecs-alb-request-target-tracking"
  policy_type = "TargetTrackingScaling"

  resource_id        = aws_appautoscaling_target.ecs_services[each.key].resource_id
  scalable_dimension = aws_appautoscaling_target.ecs_services[each.key].scalable_dimension
  service_namespace  = aws_appautoscaling_target.ecs_services[each.key].service_namespace

  target_tracking_scaling_policy_configuration {
    target_value = each.value.scaling.alb_requests_per_target

    scale_in_cooldown  = each.value.scaling.scale_in_cooldown_seconds
    scale_out_cooldown = each.value.scaling.scale_out_cooldown_seconds

    predefined_metric_specification {
      predefined_metric_type = "ALBRequestCountPerTarget"
      resource_label         = each.value.alb_request_resource_label
    }
  }
}
