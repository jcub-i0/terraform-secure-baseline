variable "foundation" {
  description = "Foundation references required by the standalone synthetic ECS job."

  type = object({
    account_id     = string
    environment    = string
    primary_region = string
    name_prefix    = string
    job_name       = string

    cluster = object({
      arn  = string
      name = string
    })

    network = object({
      compute_private_subnet_ids = list(string)
      security_group_id          = string
    })

    repository = object({
      arn            = string
      repository_url = string
    })

    logging = object({
      kms_key_arn    = string
      retention_days = number
    })

    guardduty_agent_ecr_repository_arn = string

    database = object({
      address                 = string
      port                    = number
      database_name           = string
      secrets_manager_cmk_arn = string
    })
  })

  default = null

  validation {
    condition = var.foundation == null ? true : (
      var.foundation.environment == "dev" &&
      var.foundation.database != null &&
      var.foundation.job_name != "synthetic-version"
    )

    error_message = "The single handoff must be a dev database job. synthetic-version is reserved for the version check."
  }
}

variable "foundations" {
  description = "Selected dev job handoffs from ecs_job_foundations."

  type = map(object({
    account_id     = string
    environment    = string
    primary_region = string
    name_prefix    = string
    job_name       = string

    cluster = object({
      arn  = string
      name = string
    })

    network = object({
      compute_private_subnet_ids = list(string)
      security_group_id          = string
    })

    repository = object({
      arn            = string
      repository_url = string
    })

    logging = object({
      kms_key_arn    = string
      retention_days = number
    })

    guardduty_agent_ecr_repository_arn = string

    database = object({
      address                 = string
      port                    = number
      database_name           = string
      secrets_manager_cmk_arn = string
    })
  }))

  default  = {}
  nullable = false

  validation {
    condition     = var.foundation == null ? length(var.foundations) > 0 : length(var.foundations) == 0
    error_message = "Supply either foundation or a nonempty foundations map."
  }

  validation {
    condition = alltrue([
      for name, f in var.foundations :
      f.job_name == name && f.environment == "dev" && (
        (name == "synthetic-db" && f.database != null) ||
        (name == "synthetic-version" && f.database == null)
      )
    ])

    error_message = "Select matching dev handoffs for synthetic-db with database access or synthetic-version without it."
  }

  validation {
    condition = length(distinct(compact([
      for f in var.foundations : f.network.security_group_id
    ]))) == length(var.foundations)

    error_message = "Each selected job needs a distinct security group."
  }
}

variable "image_digest" {
  description = "Immutable SHA-256 digest of the synthetic application image."

  type     = string
  nullable = false
}

variable "database_secret_arn" {
  description = "Restricted synthetic database credential ARN, required only for the database job."

  type    = string
  default = null

  validation {
    condition = var.database_secret_arn == null ? !local.has_database_job : (
      local.has_database_job && startswith(
        var.database_secret_arn,
        "arn:${data.aws_partition.current.partition}:secretsmanager:${local.shared.primary_region}:${local.shared.account_id}:secret:${local.shared.name_prefix}/applications/synthetic/"
      )
    )

    error_message = "Supply the synthetic application secret ARN in the foundation account and Region only when deploying the database job."
  }
}

variable "job_schedules" {
  description = "Optional EventBridge schedules keyed by selected synthetic job name."

  type = map(object({
    schedule_expression = string
    enabled             = optional(bool, false)
  }))

  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for name, config in var.job_schedules :
      config != null && contains(keys(local.jobs), name)
    ])

    error_message = "Each job_schedules entry must configure a job selected by foundation or foundations."
  }
}