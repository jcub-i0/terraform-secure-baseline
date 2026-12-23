data "aws_partition" "current" {}

locals {
  job_name = var.foundation.job_name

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
    }
  }
}