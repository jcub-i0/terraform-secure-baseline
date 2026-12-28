output "primary_region" {
  description = "AWS Region resolved from the workload provider."
  value       = data.aws_region.current.region
}

output "vpc_id" {
  description = "ID of the main VPC"
  value       = module.networking.vpc_id
}

output "name_prefix" {
  description = "Prefix/suffix used in naming convention ({CLOUD_NAME}-{ENV})"
  value       = local.name_prefix
}

output "centralized_logs_bucket_name" {
  description = "Name of the Centralized Logs S3 bucket ('bucket' S3 attribute)"
  value       = module.storage.centralized_logs_bucket_name
}

output "rds_address" {
  description = "DNS address of the RDS instance"
  value       = module.database.rds_address
}

output "rds_endpoint" {
  description = "Connection endpoint of the RDS instance in address:port form"
  value       = module.database.rds_endpoint
}

output "rds_port" {
  description = "Port on which the RDS instance accepts connections"
  value       = module.database.rds_port
}

output "rds_database_name" {
  description = "Initial database name configured on the RDS instance"
  value       = module.database.rds_database_name
}

output "rds_master_username" {
  description = "Master username configured on the RDS instance"
  value       = module.database.rds_master_username
}

output "rds_master_secret_arn" {
  description = "ARN of the Secrets Manager secret containing the RDS master password"
  value       = module.database.rds_master_secret_arn
}

output "rds_configuration" {
  description = "Validator-relevant Terraform-managed RDS configuration."
  value       = module.database.rds_configuration
}

output "data_sg_id" {
  description = "ID of the RDS/data security group"
  value       = module.database.data_sg_id
}

output "lambda_cmk_arn" {
  description = "ARN of the CMK used to encrypt Lambda functions"
  value       = module.security.lambda_cmk_arn
}

output "secrets_manager_cmk_arn" {
  description = "ARN of the CMK used to encrypt Secrets Manager secrets"
  value       = module.security.secrets_manager_cmk_arn
}

output "logs_cmk_arn" {
  description = "ARN of the CMK used to encrypt workload CloudWatch Logs"
  value       = module.security.logs_cmk_arn
}

output "logs_cmk_decrypt_policy_name" {
  description = "'Name' attribute of the 'Logs CMK Decrypt Policy' resource"
  value       = module.iam.logs_cmk_decrypt_policy_name
}

output "logs_s3_readonly_policy_name" {
  description = "'Name' attribute of the 'Logs S3 Readonly Policy' resource"
  value       = module.iam.logs_s3_readonly_policy_name
}

output "network_topology" {
  description = "Terraform-managed workload network topology keyed by subnet class and Availability Zone"

  value = {

    main_vpc_cidr = module.networking.main_vpc_cidr

    subnet_cidrs_by_az = (
      module.networking.subnet_cidrs_by_az
    )

    availability_zones = sort(
      keys(module.networking.compute_private_subnet_ids_map)
    )

    ingress_public_subnet_ids_by_az = (
      module.networking.ingress_public_subnet_ids_map
    )

    egress_public_subnet_ids_by_az = (
      module.networking.egress_public_subnet_ids_map
    )

    compute_private_subnet_ids_by_az = (
      module.networking.compute_private_subnet_ids_map
    )

    data_private_subnet_ids_by_az = (
      module.networking.data_private_subnet_ids_map
    )

    serverless_private_subnet_ids_by_az = (
      module.networking.serverless_private_subnet_ids_map
    )

    endpoint_private_subnet_ids_by_az = (
      module.networking.endpoint_private_subnet_ids_map
    )

    firewall_private_subnet_ids_by_az = (
      module.networking.firewall_private_subnet_ids_map
    )

    nat_gateway_ids_by_az = (
      module.networking.nat_gateway_ids_map
    )

    internet_gateway_id = (
      module.networking.internet_gateway_id
    )

    firewall_endpoint_ids_by_az = (
      local.effective_egress_mode == "network_firewall"
      ? module.firewall[0].firewall_endpoint_ids_by_az
      : {}
    )
  }
}

output "deployment_profile" {
  description = "Selected deployment profile"
  value       = var.deployment_profile
}

output "egress_mode" {
  description = "Selected egress mode input."
  value       = var.egress_mode
}

output "effective_egress_mode" {
  description = "Effective egress mode after resolving deployment_profile and egress_mode"
  value       = local.effective_egress_mode
}

output "effective_allowed_egress_domains" {
  description = "Effective Network Firewall domain targets; empty when Network Firewall is not instantiated"
  value = (
    local.effective_egress_mode == "network_firewall"
    ? module.firewall[0].effective_allowed_egress_domains
    : toset([])
  )
}

output "effective_cloudwatch_retention_days" {
  description = "Effective CloudWatch Logs retention period after resolving deployment_profile and cloudwatch_retention_days override"
  value       = local.effective_cloudwatch_retention_days
}

output "effective_enable_config" {
  description = "Effective AWS Config enablement after resolving deployment_profile and enable_config override."
  value       = local.effective_enable_config
}

output "effective_enable_rules" {
  description = "Effective AWS Config rule group settings after resolving deployment_profile, enable_config, and enable_rules."
  value       = local.effective_enable_rules
}

output "effective_backup_enabled" {
  description = "Effective AWS Backup enablement after resolving deployment_profile."
  value       = local.effective_backup_enabled
}

output "effective_backup_schedule" {
  description = "Effective AWS Backup schedule after resolving deployment_profile and backup_schedule override; null when backups are disabled"
  value       = local.effective_backup_schedule
}

output "effective_delete_backups_after_days" {
  description = "Effective AWS Backup retention period in days after resolving deployment_profile and delete_backups_after_days override; null when backups are disabled"
  value       = local.effective_delete_backups_after_days
}

output "effective_inspector_enabled" {
  description = "Effective Inspector enablement after resolving deployment_profile."
  value       = local.effective_inspector_enabled
}

output "effective_inspector_resource_types" {
  description = "Amazon Inspector resource types enabled after profile and override resolution."
  value       = local.effective_inspector_enabled ? local.effective_inspector_resource_types : []
}

output "db_port" {
  description = "Actual PostgreSQL listener port."
  value       = tostring(module.database.rds_port)
}

output "secops_topic_arn" {
  description = "ARN of the SecOps SNS notification topic."
  value       = module.monitoring.secops_topic_arn
}

output "effective_manage_securityhub_cspm_locally" {
  description = "Whether Security Hub CSPM resources are managed locally by Terraform in this workload account"
  value       = var.manage_securityhub_cspm_locally
}

output "effective_manage_securityhub_v2_locally" {
  description = "Whether Security Hub V2 resources are managed locally by Terraform in this workload account"
  value       = var.manage_securityhub_v2_locally
}

output "effective_manage_guardduty_locally" {
  description = "Whether GuardDuty resources are managed locally by Terraform in this workload account"
  value       = var.manage_guardduty_locally
}

output "lifecycle_protection" {
  description = "Effective destructive-lifecycle posture used by validation."

  value = {
    production_retirement_mode         = local.effective_production_retirement_mode
    rds_deletion_protection            = local.effective_rds_deletion_protection
    alb_deletion_protection            = local.effective_alb_deletion_protection
    network_firewall_delete_protection = local.effective_network_firewall_delete_protection
    ecr_force_delete                   = local.effective_ecr_force_delete
    ecs_service_force_delete           = local.effective_ecs_service_force_delete
    backup_vault_force_destroy         = local.effective_backup_vault_force_destroy
    centralized_logs_force_destroy     = local.effective_centralized_logs_force_destroy
    alb_access_logs_force_destroy      = local.effective_alb_access_logs_force_destroy
  }
}

output "ecr_repositories" {
  description = "Managed ECR repository metadata keyed by repository name"
  value       = module.ecr.repositories
}

output "ecr_cmk_arn" {
  description = "ARN of the KMS CMK used to encrypt workload ECR repositories"
  value       = module.security.ecr_cmk_arn
}

output "application_load_balancer" {
  description = "Shared ECS Application Load Balancer metadata; null when no ALB services are configured"

  value = length(local.ecs_alb_services) > 0 ? {
    arn               = module.application_load_balancer[0].load_balancer_arn
    arn_suffix        = module.application_load_balancer[0].load_balancer_arn_suffix
    dns_name          = module.application_load_balancer[0].dns_name
    security_group_id = module.application_load_balancer[0].security_group_id
    https_listener    = module.application_load_balancer[0].https_listener
    target_groups     = module.application_load_balancer[0].target_groups
    access_logs       = module.application_load_balancer[0].access_logs
    waf               = module.application_load_balancer[0].waf
  } : null
}

output "ecs_cluster" {
  description = "ECS cluster metadata"

  value = {
    arn                          = module.ecs_cluster.cluster_arn
    name                         = module.ecs_cluster.cluster_name
    container_insights           = module.ecs_cluster.container_insights
    container_insights_log_group = module.ecs_cluster.container_insights_log_group

    guardduty_fargate_runtime_monitoring_enabled = (
      module.ecs_cluster.guardduty_fargate_runtime_monitoring_enabled
    )

    guardduty_managed_tag_value = (
      module.ecs_cluster.guardduty_managed_tag_value
    )
  }
}

output "guardduty_fargate_agent_ecr_repository_arn" {
  description = "Regional GuardDuty Fargate agent ECR repository ARN, or null when runtime monitoring is disabled."
  value       = local.guardduty_fargate_agent_ecr_repository_arn
}

output "ecs_job_security_group_ids" {
  description = "Dedicated standalone ECS job security group IDs keyed by job name."
  value       = module.networking.ecs_job_security_group_ids
}

output "ecs_job_foundations" {
  description = "Selected non-secret foundation references for standalone ECS jobs, keyed by job name."
  value       = local.ecs_job_foundations
}

output "ecs_job_foundation" {
  description = "Selected non-secret foundation references for an independently managed standalone ECS job."

  value = var.ecs_job_handoff == null ? null : (
    local.ecs_job_foundations[var.ecs_job_handoff.job_name]
  )
}

output "ecs_service_foundations" {
  description = "Non-secret foundation references for independently managed ECS services, keyed by explicitly configured ECR repository name."

  value = {
    for repository_key in keys(var.repositories) :
    repository_key => {
      account_id     = var.account_id
      environment    = var.environment
      primary_region = data.aws_region.current.region
      name_prefix    = local.name_prefix

      cluster = {
        arn  = module.ecs_cluster.cluster_arn
        name = module.ecs_cluster.cluster_name
      }

      network = {
        vpc_id                     = module.networking.vpc_id
        compute_private_subnet_ids = values(module.networking.compute_private_subnet_ids_map)
        interface_endpoints_sg_id  = module.vpc_endpoints.interface_endpoints_sg_id
        s3_prefix_list_id          = module.vpc_endpoints.s3_prefix_list_id
      }

      repository = {
        arn            = module.ecr.repositories[repository_key].arn
        repository_url = module.ecr.repositories[repository_key].repository_url
      }

      logging = {
        kms_key_arn    = module.security.logs_cmk_arn
        retention_days = local.effective_cloudwatch_retention_days
      }

      guardduty_agent_ecr_repository_arn = local.guardduty_fargate_agent_ecr_repository_arn
    }
  }
}

output "ecs_services" {
  description = "ECS service metadata keyed by service name"
  value       = module.ecs_service.services
}

output "ecs_service_configuration" {
  description = "Validator-relevant ECS service configuration keyed by service name"

  value = {
    for service_name, service in local.deployable_ecs_services :
    service_name => merge(
      {
        desired_count = local.ecs_runtime_services[service_name].desired_count
        scaling       = local.ecs_runtime_services[service_name].scaling
        deployment    = service.deployment

        ingress_enabled = service.ingress != null

        # Additive runtime contract. Container names are map keys, independent
        # of registration order. Secret references are metadata only; ordinary
        # environment values are hashed so this output never copies their text.
        containers = {
          for container_name, container in merge(
            {
              (service_name) = merge(local.ecs_runtime_services[service_name], {
                essential                 = true
                cpu_units                 = null
                memory_limit_mib          = null
                memory_reservation_mib    = null
                command                   = null
                entry_point               = null
                read_only_root_filesystem = null
                port_mappings = [{
                  container_port = service.container_port
                  protocol       = "tcp"
                }]
              })
            },
            local.ecs_runtime_services[service_name].sidecars
            ) : container_name => {
            name                   = container_name
            image                  = container.image
            essential              = container.essential
            cpu                    = container.cpu_units
            memory                 = container.memory_limit_mib
            memoryReservation      = container.memory_reservation_mib
            command                = container.command
            entryPoint             = container.entry_point
            readonlyRootFilesystem = container.read_only_root_filesystem
            startTimeout           = container.start_timeout_seconds
            stopTimeout            = container.stop_timeout_seconds

            healthCheck = container.health_check == null ? null : {
              command     = container.health_check.command
              interval    = container.health_check.interval
              timeout     = container.health_check.timeout
              retries     = container.health_check.retries
              startPeriod = container.health_check.start_period
            }

            dependsOn = [for dependency in container.depends_on : {
              containerName = dependency.container_name
              condition     = dependency.condition
            }]

            mountPoints = [for mount in container.mount_points : {
              sourceVolume  = mount.source_volume
              containerPath = mount.container_path
              readOnly      = mount.read_only
            }]

            portMappings = [for port in container.port_mappings : {
              containerPort = port.container_port
              hostPort      = port.container_port
              protocol      = port.protocol
            }]

            logConfiguration = {
              logDriver = "awslogs"
              options = {
                awslogs-group         = module.ecs_service.log_groups[service_name].name
                awslogs-region        = var.primary_region
                awslogs-stream-prefix = "ecs"
                mode                  = "non-blocking"
              }
            }

            environment_hashes = [for name, value in container.environment_variables : {
              name         = name
              value_sha256 = sha256(value)
            }]

            secrets = [for name, value_from in container.secrets : {
              name      = name
              valueFrom = value_from
            }]
          }
        }

        task_cpu              = tostring(service.cpu)
        task_memory           = tostring(service.memory)
        cpu_architecture      = service.cpu_architecture
        task_volumes          = [for name in sort(tolist(service.task_volumes)) : { name = name }]
        ephemeral_storage_gib = service.ephemeral_storage_gib

        database_access             = service.database_access
        task_execution_kms_key_arns = sort(tolist(service.task_execution_kms_key_arns))

        guardduty_agent_ecr_repository_arns = sort(
          tolist(
            local.ecs_iam_services[service_name].guardduty_agent_ecr_repository_arns
          )
        )
      },

      length(service.task_role_managed_policy_arns) > 0 ? {
        task_role_managed_policy_arns = sort(tolist(service.task_role_managed_policy_arns))
      } : {},

      service.health_check != null ? {
        health_check = service.health_check
      } : {}
    )
  }
}

output "ecs_autoscaling_targets" {
  description = "Application Auto Scaling targets keyed by ECS service name."
  value       = module.ecs_service.autoscaling_targets
}

output "ecs_autoscaling_cpu_policies" {
  description = "CPU target-tracking policies keyed by ECS service name."
  value       = module.ecs_service.autoscaling_cpu_policies
}

output "ecs_autoscaling_memory_policies" {
  description = "Memory target-tracking policies keyed by ECS service name."
  value       = module.ecs_service.autoscaling_memory_policies
}

output "ecs_autoscaling_alb_request_policies" {
  description = "ALB request-count target-tracking policies keyed by ECS service name"
  value       = module.ecs_service.autoscaling_alb_request_policies
}

output "ecs_task_definition_arns" {
  description = "ECS task definition ARNs keyed by service name"
  value       = module.ecs_service.task_definition_arns
}

output "ecs_task_security_group_ids" {
  description = "ECS task Security Group IDs keyed by service name"
  value       = module.ecs_service.task_security_group_ids
}

output "ecs_log_groups" {
  description = "ECS CloudWatch log-group metadata keyed by service name"
  value       = module.ecs_service.log_groups
}

output "ecs_task_execution_roles" {
  description = "ECS task execution roles keyed by service name"
  value       = module.ecs_workload_iam.execution_roles
}

output "ecs_task_roles" {
  description = "ECS application task roles keyed by service name"
  value       = module.ecs_workload_iam.task_roles
}

output "ecs_task_deficit_alarms" {
  description = "ECS task-deficit operational alarms keyed by service name."
  value       = module.monitoring.ecs_task_deficit_alarms
}

output "ecs_ingress_unhealthy_target_alarms" {
  description = "ECS ingress unhealthy-target operational alarms keyed by service name."
  value       = module.monitoring.ecs_ingress_unhealthy_target_alarms
}

output "guardduty_ecs_runtime_coverage_notification" {
  description = "GuardDuty ECS Runtime Monitoring coverage-status notification metadata"
  value       = module.monitoring.guardduty_ecs_runtime_coverage_notification
}

output "interface_endpoint_ids" {
  description = "Interface VPC Endpoint IDs keyed by AWS service short name"
  value       = module.vpc_endpoints.interface_endpoint_ids
}

output "s3_prefix_list_id" {
  description = "AWS-managed S3 prefix list ID associated with the workload S3 Gateway Endpoint."
  value       = module.vpc_endpoints.s3_prefix_list_id
}

output "restore_testing" {
  description = "Effective and resource-backed AWS Backup Restore Testing configuration used by validation."

  value = {
    enabled               = local.effective_restore_testing_enabled
    restore_test_db_sg_id = module.database.restore_test_db_sg_id

    schedule = (
      local.effective_restore_testing_schedule
    )

    start_window_hours = (
      local.effective_restore_testing_start_window_hours
    )

    selection_window_days = (
      local.effective_restore_testing_selection_window_days
    )

    validation_window_hours = (
      local.effective_restore_testing_validation_window_hours
    )

    plan = module.backup.restore_testing_plan

    selection = module.backup.restore_testing_selection
  }
}

output "restore_validation" {
  description = "Resource-backed metadata for the optional RDS Restore Validation workflow; null when disabled."

  value = var.restore_validation_enabled ? {
    enabled = true

    coordinator_lambda_arn = module.restore_validation[0].coordinator_lambda_arn
    worker_lambda_arn      = module.restore_validation[0].worker_lambda_arn

    restore_validation_worker_sg_id = (
      module.restore_validation[0].restore_validation_worker_sg_id
    )

    event_rule_arn     = module.restore_validation[0].event_rule_arn
    validation_dlq_arn = module.restore_validation[0].validation_dlq_arn

    coordinator_log_group_name = (
      module.restore_validation[0].restore_validation_coordinator_log_group_name
    )

    worker_log_group_name = (
      module.restore_validation[0].restore_validation_worker_log_group_name
    )

    alarm_names = (
      module.restore_validation[0].alarm_names
    )
  } : null
}


output "backup_vault_configuration" {
  description = "Validator-relevant Terraform-managed Backup vault configuration."
  value       = module.backup.backup_vault_configuration
}
