output "primary_region" {
  description = "AWS Region resolved from the workload provider."
  value       = module.baseline.primary_region
}

output "vpc_id" {
  description = "ID of the main VPC"
  value       = module.baseline.vpc_id
}

output "name_prefix" {
  description = "Prefix/suffix used in naming convention ({CLOUD_NAME}-{ENV})"
  value       = module.baseline.name_prefix
}

output "centralized_logs_bucket_name" {
  description = "Name of the Centralized Logs S3 bucket ('bucket' S3 attribute)"
  value       = module.baseline.centralized_logs_bucket_name
}

output "rds_address" {
  description = "DNS address of the RDS instance"
  value       = module.baseline.rds_address
}

output "rds_endpoint" {
  description = "Connection endpoint of the RDS instance in address:port form"
  value       = module.baseline.rds_endpoint
}

output "rds_port" {
  description = "Port on which the RDS instance accepts connections"
  value       = module.baseline.rds_port
}

output "rds_database_name" {
  description = "Initial database name configured on the RDS instance"
  value       = module.baseline.rds_database_name
}

output "rds_master_username" {
  description = "Master username configured on the RDS instance"
  value       = module.baseline.rds_master_username
}

output "rds_master_secret_arn" {
  description = "ARN of the Secrets Manager secret containing the RDS master password"
  value       = module.baseline.rds_master_secret_arn
}

output "data_sg_id" {
  description = "ID of the RDS/data security group"
  value       = module.baseline.data_sg_id
}

output "lambda_cmk_arn" {
  description = "ARN of the 'staging' env's CMK used to encrypt Lambda functions"
  value       = module.baseline.lambda_cmk_arn
}

output "secrets_manager_cmk_arn" {
  description = "ARN of the 'staging' env's CMK used to encrypt Secrets Manager secrets"
  value       = module.baseline.secrets_manager_cmk_arn
}

output "logs_cmk_decrypt_policy_name" {
  description = "'Name' attribute of the 'staging' env's 'Logs CMK Decrypt Policy' resource"
  value       = module.baseline.logs_cmk_decrypt_policy_name
}

output "logs_s3_readonly_policy_name" {
  description = "'Name' attribute of the 'staging' env's 'Logs S3 Readonly Policy' resource"
  value       = module.baseline.logs_s3_readonly_policy_name
}

output "network_topology" {
  description = "Terraform-managed workload network topology keyed by subnet class and Availability Zone"
  value       = module.baseline.network_topology
}

output "deployment_profile" {
  description = "Selected deployment profile"
  value       = module.baseline.deployment_profile
}

output "egress_mode" {
  description = "Selected egress mode input"
  value       = module.baseline.egress_mode
}

output "effective_egress_mode" {
  description = "Effective egress mode after resolving deployment_profile and egress_mode"
  value       = module.baseline.effective_egress_mode
}

output "effective_allowed_egress_domains" {
  description = "Effective Network Firewall domain targets; empty when Network Firewall is not instantiated"
  value       = module.baseline.effective_allowed_egress_domains
}

output "effective_cloudwatch_retention_days" {
  description = "Effective CloudWatch Logs retention period after resolving deployment_profile and cloudwatch_retention_days override"
  value       = module.baseline.effective_cloudwatch_retention_days
}

output "effective_enable_config" {
  description = "Effective AWS Config enablement after resolving deployment_profile and enable_config override"
  value       = module.baseline.effective_enable_config
}

output "effective_enable_rules" {
  description = "Effective AWS Config rule group settings after resolving deployment_profile, enable_config, and enable_rules"
  value       = module.baseline.effective_enable_rules
}

output "effective_backup_enabled" {
  description = "Effective AWS Backup enablement after resolving deployment_profile"
  value       = module.baseline.effective_backup_enabled
}

output "effective_backup_schedule" {
  description = "Effective AWS Backup schedule after resolving deployment_profile and backup_schedule override; null when backups are disabled"
  value       = module.baseline.effective_backup_schedule
}

output "effective_delete_backups_after_days" {
  description = "Effective AWS Backup retention period in days after resolving deployment_profile and delete_backups_after_days override; null when backups are disabled"
  value       = module.baseline.effective_delete_backups_after_days
}

output "effective_inspector_enabled" {
  description = "Effective Inspector enablement after resolving deployment_profile"
  value       = module.baseline.effective_inspector_enabled
}

output "effective_inspector_resource_types" {
  description = "Amazon Inspector resource types enabled after profile and override resolution."
  value       = module.baseline.effective_inspector_resource_types
}

output "db_port" {
  description = "Port used by the database (Postgres=5432, MySQL=3306)"
  value       = module.baseline.db_port
}

output "secops_topic_arn" {
  description = "ARN of the SecOps SNS notification topic."
  value       = module.baseline.secops_topic_arn
}

output "effective_manage_securityhub_cspm_locally" {
  description = "Whether Security Hub CSPM resources are managed locally by Terraform in this workload account"
  value       = module.baseline.effective_manage_securityhub_cspm_locally
}

output "effective_manage_securityhub_v2_locally" {
  description = "Whether Security Hub V2 resources are managed locally by Terraform in this workload account"
  value       = module.baseline.effective_manage_securityhub_v2_locally
}

output "effective_manage_guardduty_locally" {
  description = "Whether GuardDuty resources are managed locally by Terraform in this workload account"
  value       = module.baseline.effective_manage_guardduty_locally
}

output "lifecycle_protection" {
  description = "Effective destructive-lifecycle posture used by validation"
  value       = module.baseline.lifecycle_protection
}

output "ecr_repositories" {
  description = "Managed ECR repository metadata keyed by repository name"
  value       = module.baseline.ecr_repositories
}

output "application_load_balancer" {
  description = "Shared ECS Application Load Balancer metadata; null when no ALB services are configured"
  value       = module.baseline.application_load_balancer
}

output "ecs_cluster" {
  description = "ECS cluster metadata."
  value       = module.baseline.ecs_cluster
}

output "ecs_job_foundation" {
  description = "Selected non-secret foundation references for an independently managed standalone ECS job."

  value = var.ecs_job_handoff == null ? null : {
    account_id     = data.aws_caller_identity.current.account_id
    environment    = var.environment
    primary_region = module.baseline.primary_region
    name_prefix    = module.baseline.name_prefix
    job_name       = var.ecs_job_handoff.job_name

    cluster = {
      arn  = module.baseline.ecs_cluster.arn
      name = module.baseline.ecs_cluster.name
    }

    network = {
      compute_private_subnet_ids = values(
        module.baseline.network_topology.compute_private_subnet_ids_by_az
      )

      security_group_id = (
        module.baseline.ecs_job_security_group_ids[var.ecs_job_handoff.job_name]
      )
    }

    repository = {
      arn = (
        module.baseline.ecr_repositories[var.ecs_job_handoff.repository_key].arn
      )

      repository_url = (
        module.baseline.ecr_repositories[var.ecs_job_handoff.repository_key].repository_url
      )
    }

    logging = {
      kms_key_arn    = module.baseline.logs_cmk_arn
      retention_days = module.baseline.effective_cloudwatch_retention_days
    }

    guardduty_agent_ecr_repository_arn = (
      module.baseline.guardduty_fargate_agent_ecr_repository_arn
    )

    database = var.ecs_job_networks[var.ecs_job_handoff.job_name].database_access ? {
      address                 = module.baseline.rds_address
      port                    = module.baseline.rds_port
      database_name           = module.baseline.rds_database_name
      secrets_manager_cmk_arn = module.baseline.secrets_manager_cmk_arn
    } : null
  }
}

output "ecs_services" {
  description = "ECS service metadata keyed by service name."
  value       = module.baseline.ecs_services
}

output "ecs_task_definition_arns" {
  description = "ECS task definition ARNs keyed by service name."
  value       = module.baseline.ecs_task_definition_arns
}

output "ecs_task_security_group_ids" {
  description = "ECS task Security Group IDs keyed by service name."
  value       = module.baseline.ecs_task_security_group_ids
}

output "ecs_log_groups" {
  description = "ECS CloudWatch log-group metadata keyed by service name."
  value       = module.baseline.ecs_log_groups
}

output "ecs_task_execution_roles" {
  description = "ECS task execution roles keyed by service name."
  value       = module.baseline.ecs_task_execution_roles
}

output "ecs_task_roles" {
  description = "ECS application task roles keyed by service name."
  value       = module.baseline.ecs_task_roles
}

output "s3_prefix_list_id" {
  description = "AWS-managed S3 prefix list ID associated with the workload S3 Gateway Endpoint."
  value       = module.baseline.s3_prefix_list_id
}

output "ecs_service_configuration" {
  description = "Validator-relevant ECS service configuration keyed by service name."
  value       = module.baseline.ecs_service_configuration
}

output "ecs_autoscaling_targets" {
  description = "Application Auto Scaling targets keyed by ECS service name."
  value       = module.baseline.ecs_autoscaling_targets
}

output "ecs_autoscaling_cpu_policies" {
  description = "CPU target-tracking policies keyed by ECS service name."
  value       = module.baseline.ecs_autoscaling_cpu_policies
}

output "ecs_autoscaling_memory_policies" {
  description = "Memory target-tracking policies keyed by ECS service name."
  value       = module.baseline.ecs_autoscaling_memory_policies
}

output "ecs_autoscaling_alb_request_policies" {
  description = "ALB request-count target-tracking policies keyed by ECS service name"
  value       = module.baseline.ecs_autoscaling_alb_request_policies
}

output "ecs_task_deficit_alarms" {
  description = "ECS task-deficit operational alarms keyed by service name."
  value       = module.baseline.ecs_task_deficit_alarms
}

output "ecs_ingress_unhealthy_target_alarms" {
  description = "ECS ingress unhealthy-target operational alarms keyed by service name."
  value       = module.baseline.ecs_ingress_unhealthy_target_alarms
}

output "guardduty_ecs_runtime_coverage_notification" {
  description = "GuardDuty ECS Runtime Monitoring coverage-status notification metadata"
  value       = module.baseline.guardduty_ecs_runtime_coverage_notification
}

output "interface_endpoint_ids" {
  description = "Interface VPC Endpoint IDs keyed by AWS service short name"
  value       = module.baseline.interface_endpoint_ids
}

output "logs_cmk_arn" {
  description = "ARN of the KMS CMK used to encrypt workload CloudWatch Logs."
  value       = module.baseline.logs_cmk_arn
}

output "ecr_cmk_arn" {
  description = "ARN of the KMS CMK used to encrypt workload ECR repositories."
  value       = module.baseline.ecr_cmk_arn
}

output "restore_testing" {
  description = "Effective and resource-backed AWS Backup Restore Testing configuration used by validation."
  value       = module.baseline.restore_testing
}

output "restore_validation" {
  description = "Resource-backed metadata for the optional RDS Restore Validation workflow; null when disabled."
  value       = module.baseline.restore_validation
}

output "rds_configuration" {
  description = "Validator-relevant Terraform-managed RDS configuration."
  value       = module.baseline.rds_configuration
}

output "backup_vault_configuration" {
  description = "Validator-relevant Terraform-managed Backup vault configuration."
  value       = module.baseline.backup_vault_configuration
}