# ====================================================================
# NOTICE: PROPRIETARY CODE
# ====================================================================
# This repository is the property of Nano Nexus Consulting.
#
#
# This code is made publicly viewable for demonstration purposes only.
# No license is granted to use, copy, modify, or distribute this code
# without explicit written permission.
# ====================================================================

data "aws_partition" "current" {}

data "aws_region" "current" {
  lifecycle {
    postcondition {
      condition     = self.region == var.primary_region
      error_message = "primary_region must match the AWS provider region."
    }

    postcondition {
      condition = (
        !local.effective_guardduty_fargate_runtime_monitoring_enabled ||
        contains(
          keys(local.guardduty_fargate_agent_ecr_account_ids),
          self.region
        )
      )

      error_message = "GuardDuty Fargate Runtime Monitoring is enabled, but the AWS provider region is not supported by the baseline's GuardDuty agent ECR account mapping."
    }
  }
}

data "aws_availability_zones" "standard" {
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }

  lifecycle {
    postcondition {
      condition = (
        length(self.names) >= (
          var.deployment_profile == "production" ? 3 : 2
        )
      )

      error_message = "The selected primary_region does not expose enough standard Availability Zones for the deployment profile."
    }

    postcondition {
      condition = (
        var.azs == null ||
        alltrue([
          for az in var.azs :
          contains(self.names, az)
        ])
      )

      error_message = "Every explicit azs entry must be a standard Availability Zone in primary_region."
    }
  }
}

###############
# MODULE CALLS
###############

module "networking" {
  source = "../modules/networking"

  name_prefix = local.name_prefix
  environment = var.environment
  cloud_name  = var.cloud_name

  main_vpc_cidr = var.main_vpc_cidr
  subnet_cidrs  = local.effective_subnet_cidrs
  azs           = local.effective_azs

  egress_mode = local.effective_egress_mode

  firewall_endpoint_ids_by_az = (
    local.effective_egress_mode == "network_firewall"
    ? module.firewall[0].firewall_endpoint_ids_by_az
    : {}
  )
}

module "security_policy" {
  source = "../modules/networking/security_policy"

  egress_mode                = local.effective_egress_mode
  compute_sg_id              = module.compute.compute_sg_id
  data_sg_id                 = module.database.data_sg_id
  lambda_ec2_isolation_sg_id = module.automation.lambda_ec2_isolation_sg_id
  lambda_ec2_rollback_sg_id  = module.automation.lambda_ec2_rollback_sg_id
  interface_endpoints_sg_id  = module.vpc_endpoints.interface_endpoints_sg_id
  db_port                    = var.db_port
  quarantine_sg_id           = module.compute.quarantine_sg_id
  s3_prefix_list_id          = module.vpc_endpoints.s3_prefix_list_id

  ecs_security_policy_services = local.ecs_security_policy_services

  restore_validation_enabled = var.restore_validation_enabled
  restore_test_db_sg_id      = module.database.restore_test_db_sg_id

  restore_validation_worker_sg_id = (
    var.restore_validation_enabled
    ? module.restore_validation[0].restore_validation_worker_sg_id
    : null
  )
}

module "compute" {
  source = "../modules/compute"

  name_prefix = local.name_prefix
  vpc_id      = module.networking.vpc_id
  environment = var.environment

  compute_private_subnet_ids_map = module.networking.compute_private_subnet_ids_map
  compute_sg_rule_ids            = module.security_policy.compute_sg_rule_ids
  ebs_cmk_arn                    = module.security.ebs_cmk_arn
  isolation_allowed              = var.isolation_allowed
  backup_enabled                 = local.effective_backup_enabled

  interface_endpoint_ids    = module.vpc_endpoints.interface_endpoint_ids
  interface_endpoints_sg_id = module.vpc_endpoints.interface_endpoints_sg_id
  data_sg_id                = module.database.data_sg_id
  db_port                   = var.db_port
  patch_tag_value           = var.patch_tag_value
}

module "database" {
  source = "../modules/database"

  name_prefix                      = local.name_prefix
  environment                      = var.environment
  vpc_id                           = module.networking.vpc_id
  rds_multi_az                     = local.effective_rds_multi_az
  rds_deletion_protection          = local.effective_rds_deletion_protection
  rds_skip_final_snapshot          = local.effective_rds_skip_final_snapshot
  rds_delete_automated_backups     = local.effective_rds_delete_automated_backups
  rds_final_snapshot_identifier    = local.effective_rds_final_snapshot_identifier
  rds_instance_class               = var.rds_instance_class
  db_username                      = var.db_username
  data_private_subnet_ids_list     = module.networking.data_private_subnet_ids_list
  backup_enabled                   = local.effective_backup_enabled
  restore_testing_enabled          = local.effective_restore_testing_enabled
  cloudwatch_retention_days        = local.effective_cloudwatch_retention_days
  logs_cmk_arn                     = module.security.logs_cmk_arn
  secrets_manager_cmk_arn          = module.security.secrets_manager_cmk_arn
  rds_performance_insights_cmk_arn = module.security.rds_performance_insights_cmk_arn
}

module "storage" {
  source = "../modules/storage"

  cloud_name                     = var.cloud_name
  name_prefix                    = local.name_prefix
  environment                    = var.environment
  primary_region                 = var.primary_region
  account_id                     = var.account_id
  random_id                      = var.random_id
  logs_cmk_arn                   = module.security.logs_cmk_arn
  bucket_admin_principals        = var.bucket_admin_principals
  centralized_logs_force_destroy = local.effective_centralized_logs_force_destroy
}

module "iam" {
  source = "../modules/iam"

  cloud_name     = var.cloud_name
  name_prefix    = local.name_prefix
  environment    = var.environment
  account_id     = var.account_id
  primary_region = var.primary_region

  logs_cmk_arn = module.security.logs_cmk_arn

  centralized_logs_bucket_arn        = module.storage.centralized_logs_bucket_arn
  break_glass_trusted_principal_arns = var.break_glass_trusted_principal_arns

  alb_access_logs_bucket_arn = (
    length(local.ecs_alb_services) > 0
    ? module.application_load_balancer[0].access_logs.bucket_arn
    : null
  )
}

module "ecs_workload_iam" {
  source = "../modules/ecs_workload_iam"

  name_prefix    = local.name_prefix
  environment    = var.environment
  account_id     = var.account_id
  primary_region = var.primary_region

  workloads = local.ecs_iam_services
}

module "security" {
  source = "../modules/security"

  name_prefix                  = local.name_prefix
  cloud_name                   = var.cloud_name
  environment                  = var.environment
  account_id                   = var.account_id
  primary_region               = var.primary_region
  centralized_logs_bucket_name = module.storage.centralized_logs_bucket_name

  manage_securityhub_cspm_locally = var.manage_securityhub_cspm_locally
  manage_securityhub_v2_locally   = var.manage_securityhub_v2_locally
  manage_guardduty_locally        = var.manage_guardduty_locally
  guardduty_features              = var.guardduty_features
  enable_rules                    = local.effective_enable_rules
  inspector_enabled               = local.effective_inspector_enabled
  inspector_resource_types        = local.effective_inspector_resource_types

  enable_config = local.effective_enable_config

  compliance_topic_arn           = module.monitoring.compliance_topic_arn
  secops_topic_arn               = module.monitoring.secops_topic_arn
  secops_event_bus_name          = module.automation.secops_event_bus_name
  sec_notifs_eventbridge_dlq_arn = module.monitoring.sec_notifs_eventbridge_dlq_arn

  job_admission_applications      = var.job_admission_applications
  job_encryption_applications     = var.job_encryption_applications
  job_scheduler_dlq_schedule_keys = var.job_scheduler_dlq_schedule_keys
}

module "job_admission_gate" {
  source          = "../modules/ecs_job_admission_gate"
  retirement_mode = var.job_retirement_mode
  for_each        = var.job_admission_applications

  name_prefix            = "${local.name_prefix}-${each.key}"
  environment            = var.environment
  admission_gate_cmk_arn = module.security.job_admission_gate_cmk_arns[each.key]
}

module "logging" {
  source = "../modules/logging"

  cloud_name     = var.cloud_name
  environment    = var.environment
  name_prefix    = local.name_prefix
  primary_region = var.primary_region

  vpc_id     = module.networking.vpc_id
  account_id = var.account_id

  centralized_logs_bucket_id  = module.storage.centralized_logs_bucket_id
  centralized_logs_bucket_arn = module.storage.centralized_logs_bucket_arn
  logs_cmk_arn                = module.security.logs_cmk_arn

  cloudwatch_retention_days = local.effective_cloudwatch_retention_days
}

module "monitoring" {
  source = "../modules/monitoring"

  name_prefix = local.name_prefix
  environment = var.environment
  account_id  = var.account_id

  cloudtrail_logs_group_name          = module.logging.cloudtrail_logs_group_name
  logs_cmk_arn                        = module.security.logs_cmk_arn
  tamper_detection_rule_arn           = module.security.tamper_detection_rule_arn
  securityhub_high_critical_rule_arn  = module.automation.securityhub_high_critical_rule_arn
  securityhub_high_critical_rule_name = module.automation.securityhub_high_critical_rule_name

  break_glass_admin_role_arn = module.iam.break_glass_admin_role_arn

  secops_emails = var.secops_emails

  ecs_task_deficit_services = local.ecs_task_deficit_monitoring_services
  ecs_ingress_services      = local.ecs_ingress_monitoring_services
}

module "automation" {
  source = "../modules/automation"

  cloud_name     = var.cloud_name
  account_id     = var.account_id
  name_prefix    = local.name_prefix
  environment    = var.environment
  primary_region = var.primary_region

  vpc_id                        = module.networking.vpc_id
  serverless_private_subnet_ids = module.networking.serverless_private_subnet_ids_list
  interface_endpoints_sg_id     = module.vpc_endpoints.interface_endpoints_sg_id
  quarantine_sg_id              = module.compute.quarantine_sg_id

  ec2_auto_isolation_severities = var.ec2_auto_isolation_severities

  cloudwatch_retention_days = local.effective_cloudwatch_retention_days

  secops_topic_arn        = module.monitoring.secops_topic_arn
  lambda_cmk_arn          = module.security.lambda_cmk_arn
  logs_cmk_arn            = module.security.logs_cmk_arn
  secrets_manager_cmk_arn = module.security.secrets_manager_cmk_arn

  abuseipdb_api_key = var.abuseipdb_api_key

  ip_enrichment_write_to_securityhub = var.ip_enrichment_write_to_securityhub
  ip_enrich_max_ips_per_event        = var.ip_enrich_max_ips_per_event
  ip_enrich_abuseipdb_max_age        = var.ip_enrich_abuseipdb_max_age
  ip_enrich_max_ips_extracted        = var.ip_enrich_max_ips_extracted
}

module "vpc_endpoints" {
  source = "../modules/vpc_endpoints"

  name_prefix    = local.name_prefix
  vpc_id         = module.networking.vpc_id
  environment    = var.environment
  account_id     = var.account_id
  primary_region = var.primary_region

  additional_interface_endpoint_services = var.additional_interface_endpoint_services

  compute_private_subnet_ids_map       = module.networking.compute_private_subnet_ids_map
  serverless_private_subnet_ids_map    = module.networking.serverless_private_subnet_ids_map
  endpoint_private_subnet_ids_map      = module.networking.endpoint_private_subnet_ids_map
  endpoint_private_route_table_ids_map = module.networking.endpoint_private_route_table_ids_map

  s3_gateway_endpoint_rt_ids_list = concat(
    values(module.networking.endpoint_private_route_table_ids_map),
    values(module.networking.compute_private_route_table_ids_map),
    values(module.networking.serverless_private_route_table_ids_map)
  )

  subnet_cidrs = local.effective_subnet_cidrs
}

module "firewall" {
  count  = local.effective_egress_mode == "network_firewall" ? 1 : 0
  source = "../modules/firewall"

  name_prefix = local.name_prefix
  cloud_name  = var.cloud_name
  environment = var.environment
  vpc_id      = module.networking.vpc_id

  cloudwatch_retention_days = local.effective_cloudwatch_retention_days
  allowed_egress_domains    = local.effective_allowed_egress_domains

  firewall_private_subnet_ids_map = module.networking.firewall_private_subnet_ids_map
  logs_cmk_arn                    = module.security.logs_cmk_arn
  centralized_logs_bucket_arn     = module.storage.centralized_logs_bucket_arn
  centralized_logs_bucket_name    = module.storage.centralized_logs_bucket_name

  delete_protection = local.effective_network_firewall_delete_protection
}

module "patch_management" {
  source = "../modules/patch_management"

  name_prefix     = local.name_prefix
  environment     = var.environment
  patch_tag_value = var.patch_tag_value
}

module "security_dashboard" {
  source = "../modules/security_dashboard"

  environment = var.environment

  depends_on = [
    module.security
  ]
}

module "ecr" {
  source = "../modules/ecr"

  name_prefix = local.name_prefix
  environment = var.environment

  kms_key_arn  = module.security.ecr_cmk_arn
  repositories = local.effective_repositories

  force_delete = local.effective_ecr_force_delete
}

module "ecs_cluster" {
  source = "../modules/ecs_cluster"

  name_prefix = local.name_prefix
  environment = var.environment

  container_insights        = var.container_insights
  cloudwatch_retention_days = local.effective_cloudwatch_retention_days
  logs_cmk_arn              = module.security.logs_cmk_arn

  guardduty_fargate_runtime_monitoring_enabled = (
    local.effective_guardduty_fargate_runtime_monitoring_enabled
  )
}

module "ecs_service" {
  source = "../modules/ecs_service"

  name_prefix    = local.name_prefix
  environment    = var.environment
  primary_region = var.primary_region

  availability_zone_rebalancing = (
    local.effective_ecs_availability_zone_rebalancing
  )

  vpc_id           = module.networking.vpc_id
  cluster_arn      = module.ecs_cluster.cluster_arn
  cluster_name     = module.ecs_cluster.cluster_name
  platform_version = var.fargate_platform_version

  compute_private_subnet_ids = toset(
    module.networking.compute_private_subnet_ids_list
  )

  cloudwatch_retention_days = local.effective_cloudwatch_retention_days
  logs_cmk_arn              = module.security.logs_cmk_arn

  services     = local.ecs_runtime_services
  force_delete = local.effective_ecs_service_force_delete

  execution_policy_ids            = module.ecs_workload_iam.execution_policy_ids
  task_role_policy_attachment_ids = module.ecs_workload_iam.task_role_policy_attachment_ids
  security_policy_rule_ids        = local.ecs_security_policy_rule_ids
}

module "application_load_balancer" {
  count  = length(local.ecs_alb_services) > 0 ? 1 : 0
  source = "../modules/application_load_balancer"

  name_prefix = local.name_prefix
  environment = var.environment
  account_id  = var.account_id
  random_id   = var.random_id

  access_logs_enabled        = local.effective_alb_access_logs_enabled
  access_logs_retention_days = local.effective_alb_access_logs_retention_days
  access_logs_force_destroy  = local.effective_alb_access_logs_force_destroy
  bucket_admin_principals    = var.bucket_admin_principals

  waf_enabled                  = var.waf_enabled
  waf_mode                     = var.waf_mode
  waf_rate_limit_requests      = var.waf_rate_limit_requests
  waf_sampled_requests_enabled = var.waf_sampled_requests_enabled

  vpc_id = module.networking.vpc_id

  ingress_public_subnet_ids = toset(
    module.networking.ingress_public_subnet_ids_list
  )

  certificate_arn = var.alb_certificate_arn
  ingress_cidrs   = var.alb_ingress_cidrs
  ssl_policy      = var.alb_ssl_policy

  services = local.ecs_alb_services

  enable_deletion_protection = local.effective_alb_deletion_protection
}

module "backup" {
  source = "../modules/backup"

  name_prefix = local.name_prefix
  environment = var.environment

  backup_enabled            = local.effective_backup_enabled
  backup_schedule           = local.effective_backup_schedule
  backup_vault_cmk_arn      = module.security.backup_vault_cmk_arn
  delete_backups_after_days = local.effective_delete_backups_after_days

  force_destroy = local.effective_backup_vault_force_destroy

  restore_testing_enabled                 = local.effective_restore_testing_enabled
  restore_testing_schedule                = local.effective_restore_testing_schedule
  restore_testing_start_window_hours      = local.effective_restore_testing_start_window_hours
  restore_testing_selection_window_days   = local.effective_restore_testing_selection_window_days
  restore_testing_validation_window_hours = local.effective_restore_testing_validation_window_hours
  restore_testing_rds_arn                 = module.database.rds_configuration.arn
  restore_testing_db_subnet_group_name    = module.database.rds_configuration.db_subnet_group_name

  restore_testing_vpc_security_group_ids = (
    local.effective_restore_testing_enabled
    ? [module.database.restore_test_db_sg_id]
    : []
  )
}

module "restore_validation" {
  count  = var.restore_validation_enabled ? 1 : 0
  source = "../modules/restore_validation"

  name_prefix    = local.name_prefix
  environment    = var.environment
  account_id     = var.account_id
  primary_region = var.primary_region

  vpc_id            = module.networking.vpc_id
  worker_subnet_ids = module.networking.serverless_private_subnet_ids_list

  restore_test_db_sg_id = module.database.restore_test_db_sg_id

  restore_testing_plan_arn = module.backup.restore_testing_plan.arn
  source_rds_arn           = module.database.rds_configuration.arn

  restore_validation_secret_arn = var.restore_validation_secret_arn
  secrets_manager_cmk_arn       = module.security.secrets_manager_cmk_arn

  lambda_cmk_arn            = module.security.lambda_cmk_arn
  logs_cmk_arn              = module.security.logs_cmk_arn
  cloudwatch_retention_days = local.effective_cloudwatch_retention_days

  db_name = module.database.rds_database_name
  db_port = tonumber(var.db_port)

  secops_topic_arn = module.monitoring.secops_topic_arn
}

module "foundation_application_contract" {
  source = "../modules/foundation_application_contract"
  count  = var.foundation_application_contract == null ? 0 : 1

  cloud_name          = var.cloud_name
  environment         = var.environment
  foundation_revision = var.foundation_application_contract.foundation_revision

  foundation = {
    network = {
      vpc_id                           = module.networking.vpc_id
      compute_private_subnet_ids_by_az = module.networking.compute_private_subnet_ids_map
      ingress_public_subnet_ids_by_az  = module.networking.ingress_public_subnet_ids_map
      endpoint_security_group_id       = module.vpc_endpoints.interface_endpoints_sg_id
      s3_prefix_list_id                = module.vpc_endpoints.s3_prefix_list_id
      effective_egress_mode            = local.effective_egress_mode
    }
    database = {
      identifier        = module.database.rds_configuration.identifier
      arn               = module.database.rds_configuration.arn
      address           = module.database.rds_address
      port              = module.database.rds_port
      database_name     = module.database.rds_database_name
      security_group_id = module.database.data_sg_id
      engine            = module.database.rds_engine.engine
      engine_version    = module.database.rds_engine.engine_version
    }
    ecs = {
      cluster_name                          = module.ecs_cluster.cluster_name
      cluster_arn                           = module.ecs_cluster.cluster_arn
      guardduty_runtime_monitoring_expected = local.effective_guardduty_fargate_runtime_monitoring_enabled
      guardduty_agent_ecr_repository_arn    = local.guardduty_fargate_agent_ecr_repository_arn
    }
    ecr_repositories = {
      for key in var.foundation_application_contract.ecr_repository_keys : key => {
        name           = module.ecr.repositories[key].name
        arn            = module.ecr.repositories[key].arn
        repository_url = module.ecr.repositories[key].repository_url
      }
    }
    security = {
      logs_kms_key_arn    = module.security.logs_cmk_arn
      secrets_kms_key_arn = module.security.secrets_manager_cmk_arn
      lambda_kms_key_arn  = module.security.lambda_cmk_arn
    }
    logging = {
      cloudwatch_retention_days = local.effective_cloudwatch_retention_days
    }
    monitoring = {
      alarm_topic_arn = module.monitoring.secops_topic_arn
    }
    application_job_keys = {
      for application in var.foundation_application_contract.job_encryption_applications :
      application => module.security.application_job_cmk_arns[application]
    }
    job_admission_gates = {
      for application in var.foundation_application_contract.job_admission_applications :
      application => module.job_admission_gate[application].admission_gate
    }
  }
}
