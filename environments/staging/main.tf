data "aws_caller_identity" "current" {}
resource "random_id" "random_id" { byte_length = 4 }

module "baseline" {
  source = "../../baseline"

  cloud_name                             = var.cloud_name
  environment                            = var.environment
  main_vpc_cidr                          = var.main_vpc_cidr
  azs                                    = var.azs
  subnet_cidrs                           = var.subnet_cidrs
  account_id                             = data.aws_caller_identity.current.account_id
  random_id                              = random_id.random_id.hex
  primary_region                         = var.primary_region
  bucket_admin_principals                = var.bucket_admin_principals
  abuseipdb_api_key                      = var.abuseipdb_api_key
  enable_config                          = var.enable_config
  enable_rules                           = var.enable_rules
  backup_enabled                         = var.backup_enabled
  restore_testing_enabled                = var.restore_testing_enabled
  restore_testing_schedule               = var.restore_testing_schedule
  restore_validation_enabled             = var.restore_validation_enabled
  restore_validation_secret_arn          = var.restore_validation_secret_arn
  rds_multi_az                           = var.rds_multi_az
  rds_instance_class                     = var.rds_instance_class
  inspector_enabled                      = var.inspector_enabled
  inspector_resource_types               = var.inspector_resource_types
  deployment_profile                     = var.deployment_profile
  production_retirement_mode             = var.production_retirement_mode
  job_retirement_mode                    = var.job_retirement_mode
  egress_mode                            = var.egress_mode
  allowed_egress_domains                 = var.allowed_egress_domains
  break_glass_trusted_principal_arns     = var.break_glass_trusted_principal_arns
  secops_emails                          = var.secops_emails
  isolation_allowed                      = var.isolation_allowed
  ec2_auto_isolation_severities          = var.ec2_auto_isolation_severities
  manage_securityhub_cspm_locally        = var.manage_securityhub_cspm_locally
  manage_guardduty_locally               = var.manage_guardduty_locally
  manage_securityhub_v2_locally          = var.manage_securityhub_v2_locally
  repositories                           = var.repositories
  container_insights                     = var.container_insights
  alb_certificate_arn                    = var.alb_certificate_arn
  alb_ingress_cidrs                      = var.alb_ingress_cidrs
  alb_ssl_policy                         = var.alb_ssl_policy
  alb_access_logs_enabled                = var.alb_access_logs_enabled
  alb_access_logs_retention_days         = var.alb_access_logs_retention_days
  waf_enabled                            = var.waf_enabled
  waf_mode                               = var.waf_mode
  waf_rate_limit_requests                = var.waf_rate_limit_requests
  waf_sampled_requests_enabled           = var.waf_sampled_requests_enabled
  ecs_services                           = var.ecs_services
  job_admission_applications             = var.job_admission_applications
  job_encryption_applications            = var.job_encryption_applications
  job_scheduler_dlq_schedule_keys        = var.job_scheduler_dlq_schedule_keys
  foundation_application_contract        = var.foundation_application_contract
  fargate_platform_version               = var.fargate_platform_version
  additional_interface_endpoint_services = var.additional_interface_endpoint_services
}
