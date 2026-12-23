data "aws_partition" "current" {}

locals {
  job_name = var.foundation.job_name
  database = var.foundation.database

  image = "${var.foundation.repository.repository_url}@${var.image_digest}"

  # Derive the log-group ARN independently of the task definition
  # to avoid a circular dependency between workload IAM and ECS.
  log_group_name = "/aws/ecs/${var.foundation.name_prefix}/jobs/${local.job_name}"

  log_group_arn = "arn:${data.aws_partition.current.partition}:logs:${var.foundation.primary_region}:${var.foundation.account_id}:log-group:${local.log_group_name}"
}

module "ecs_workload_iam" {
  source = "../../../modules/ecs_workload_iam"

  name_prefix    = var.foundation.name_prefix
  environment    = var.foundation.environment
  account_id     = var.foundation.account_id
  primary_region = var.foundation.primary_region

  workloads = {
    (local.job_name) = {
      ecr_repository_arns = [
        var.foundation.repository.arn
      ]

      guardduty_agent_ecr_repository_arns = (
        var.foundation.guardduty_agent_ecr_repository_arn == null
        ? toset([])
        : toset([var.foundation.guardduty_agent_ecr_repository_arn])
      )

      log_group_arns = [
        local.log_group_arn
      ]

      log_cmk_arn = var.foundation.logging.kms_key_arn

      execution_secret_arns = [
        var.database_secret_arn
      ]

      task_execution_kms_key_arns = [
        local.database.secrets_manager_cmk_arn
      ]
    }
  }
}

module "ecs_task" {
  source = "../../../modules/ecs_task"

  name_prefix    = var.foundation.name_prefix
  environment    = var.foundation.environment
  primary_region = var.foundation.primary_region

  logs_cmk_arn              = var.foundation.logging.kms_key_arn
  cloudwatch_retention_days = var.foundation.logging.retention_days

  tasks = {
    (local.job_name) = {
      image  = local.image
      cpu    = 256
      memory = 512

      execution_role_arn = module.ecs_workload_iam.execution_roles[local.job_name].arn
      task_role_arn      = module.ecs_workload_iam.task_roles[local.job_name].arn

      environment_variables = {
        PGHOST        = local.database.address
        PGPORT        = tostring(local.database.port)
        PGDATABASE    = local.database.database_name
        PGSSLMODE     = "verify-full"
        PGSSLROOTCERT = "/etc/ssl/certs/rds-global-bundle.pem"
      }

      secrets = {
        PGUSER     = "${var.database_secret_arn}:username::"
        PGPASSWORD = "${var.database_secret_arn}:password::"
      }
    }
  }
}
