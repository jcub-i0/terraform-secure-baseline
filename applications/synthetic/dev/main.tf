data "aws_partition" "current" {}

locals {
  jobs = var.foundation == null ? var.foundations : tomap({
    (var.foundation.job_name) = var.foundation
  })

  database_job_name = var.foundation == null ? "synthetic-db" : var.foundation.job_name
  has_database_job  = contains(keys(local.jobs), local.database_job_name)

  service_name = "synthetic-http"

  # Jobs and the optional service share one dev foundation and ECR repository.
  shared = one(distinct([
    for f in concat(values(local.jobs), var.service[*].foundation) : {
      account_id           = f.account_id
      primary_region       = f.primary_region
      environment          = f.environment
      name_prefix          = f.name_prefix
      cluster_arn          = f.cluster.arn
      cluster_name         = f.cluster.name
      subnets              = f.network.compute_private_subnet_ids
      repository           = f.repository
      logging              = f.logging
      agent_repository_arn = f.guardduty_agent_ecr_repository_arn
    }
  ]))

  fargate_platform_version = "1.4.0"

  image = var.image_digest == null ? null : "${local.shared.repository.repository_url}@${var.image_digest}"

  # Derive these independently of ecs_task to avoid an IAM dependency cycle.
  log_group_arns = {
    for name in keys(local.jobs) :
    name => "arn:${data.aws_partition.current.partition}:logs:${local.shared.primary_region}:${local.shared.account_id}:log-group:/aws/ecs/${local.shared.name_prefix}/jobs/${name}"
  }

  # Match ecs_service log-group naming without depending on its resources.
  service_log_group_arn = (
    "arn:${data.aws_partition.current.partition}:logs:${local.shared.primary_region}:${local.shared.account_id}:log-group:/aws/ecs/${local.shared.name_prefix}/${local.service_name}"
  )
}

module "ecs_workload_iam" {
  source = "../../../modules/ecs_workload_iam"

  name_prefix    = local.shared.name_prefix
  environment    = local.shared.environment
  account_id     = local.shared.account_id
  primary_region = local.shared.primary_region

  workloads = {
    for name, f in local.jobs : name => {
      ecr_repository_arns                 = [local.shared.repository.arn]
      guardduty_agent_ecr_repository_arns = local.shared.agent_repository_arn[*]
      log_group_arns                      = [local.log_group_arns[name]]
      log_cmk_arn                         = local.shared.logging.kms_key_arn

      execution_secret_arns       = name == local.database_job_name ? [var.database_secret_arn] : []
      task_execution_kms_key_arns = name == local.database_job_name ? [f.database.secrets_manager_cmk_arn] : []
    }
  }
}

module "ecs_service_iam" {
  source = "../../../modules/ecs_workload_iam"

  name_prefix    = local.shared.name_prefix
  environment    = local.shared.environment
  account_id     = local.shared.account_id
  primary_region = local.shared.primary_region

  workloads = var.service == null ? {} : {
    (local.service_name) = {
      ecr_repository_arns                 = [local.shared.repository.arn]
      guardduty_agent_ecr_repository_arns = local.shared.agent_repository_arn[*]
      log_group_arns                      = [local.service_log_group_arn]
      log_cmk_arn                         = local.shared.logging.kms_key_arn
    }
  }
}

module "ecs_task" {
  source = "../../../modules/ecs_task"

  name_prefix    = local.shared.name_prefix
  environment    = local.shared.environment
  primary_region = local.shared.primary_region

  logs_cmk_arn              = local.shared.logging.kms_key_arn
  cloudwatch_retention_days = local.shared.logging.retention_days

  tasks = {
    for name, f in local.jobs : name => {
      image       = local.image
      cpu         = 256
      memory      = 512
      entry_point = name == "synthetic-version" ? ["psql"] : null
      command     = name == "synthetic-version" ? ["--version"] : null

      execution_role_arn = module.ecs_workload_iam.execution_roles[name].arn
      task_role_arn      = module.ecs_workload_iam.task_roles[name].arn

      environment_variables = name == local.database_job_name ? {
        PGHOST        = f.database.address
        PGPORT        = tostring(f.database.port)
        PGDATABASE    = f.database.database_name
        PGSSLMODE     = "verify-full"
        PGSSLROOTCERT = "/etc/ssl/certs/rds-global-bundle.pem"
      } : {}

      secrets = name == local.database_job_name ? {
        PGUSER     = "${var.database_secret_arn}:username::"
        PGPASSWORD = "${var.database_secret_arn}:password::"
      } : {}
    }
  }
}

locals {
  ecs_job_launches = {
    for name, f in local.jobs : name => {
      account_id     = local.shared.account_id
      primary_region = local.shared.primary_region
      container_name = name
      log_group_name = module.ecs_task.log_groups[name].name

      run_task = {
        cluster         = local.shared.cluster_arn
        taskDefinition  = module.ecs_task.task_definitions[name].arn
        launchType      = "FARGATE"
        platformVersion = local.fargate_platform_version
        count           = 1

        networkConfiguration = {
          awsvpcConfiguration = {
            subnets        = local.shared.subnets
            securityGroups = [f.network.security_group_id]
            assignPublicIp = "DISABLED"
          }
        }
      }
    }
  }
}

module "ecs_schedule" {
  source   = "../../../modules/ecs_schedule"
  for_each = var.job_schedules

  name        = "${local.shared.name_prefix}-${each.key}-scheduler"
  environment = local.shared.environment
  account_id  = local.shared.account_id

  schedule_expression = each.value.schedule_expression
  enabled             = each.value.enabled

  cluster_arn      = local.shared.cluster_arn
  task_definition  = module.ecs_task.task_definitions[each.key]
  network          = local.jobs[each.key].network
  platform_version = local.fargate_platform_version

  # The task definition references the roles, but their policies attach separately.
  depends_on = [module.ecs_workload_iam.execution_policy_ids]
}