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
    condition     = var.foundation == null || length(var.foundations) == 0
    error_message = "Use either foundation or foundations for job selection, never both."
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

variable "service" {
  description = "Optional synthetic HTTP service with a dev foundation handoff, independent image digest and desired task count."

  type = object({
    foundation = object({
      account_id     = string
      environment    = string
      primary_region = string
      name_prefix    = string

      cluster = object({
        arn  = string
        name = string
      })

      network = object({
        vpc_id                     = string
        compute_private_subnet_ids = list(string)
        interface_endpoints_sg_id  = string
        s3_prefix_list_id          = string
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
    })

    image_digest  = string
    desired_count = optional(number, 1)
  })

  default = null

  validation {
    condition     = var.service != null || length(local.jobs) > 0
    error_message = "Select at least one synthetic job or supply a service."
  }

  validation {
    condition = var.service == null ? true : (
      try(var.service.foundation.environment == "dev", false) &&
      var.service.image_digest != null
    )

    error_message = "The synthetic service requires a dev foundation handoff and an image digest."
  }

  validation {
    condition = var.service == null || alltrue([
      for name in keys(local.jobs) :
      lower(name) != lower(local.service_name)
    ])

    error_message = "The synthetic service and selected jobs must have distinct workload names."
  }
}

variable "image_digest" {
  description = "Immutable SHA-256 digest shared by the selected standalone synthetic jobs."

  type    = string
  default = null

  validation {
    condition     = (var.image_digest != null) == (length(local.jobs) > 0)
    error_message = "Supply image_digest only when deploying one or more standalone jobs."
  }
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