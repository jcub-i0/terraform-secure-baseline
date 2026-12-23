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

  nullable = false

  validation {
    condition     = var.foundation.environment == "dev"
    error_message = "The synthetic dev application requires a dev foundation."
  }

  validation {
    condition     = var.foundation.database != null
    error_message = "The synthetic ECS job requires foundation database connectivity."
  }
}

variable "image_digest" {
  description = "Immutable SHA-256 digest of the synthetic application image."

  type     = string
  nullable = false
}

variable "database_secret_arn" {
  description = "Secrets Manager ARN containing the restricted synthetic application database credential."

  type     = string
  nullable = false

  validation {
    condition = startswith(
      var.database_secret_arn,
      "arn:${data.aws_partition.current.partition}:secretsmanager:${var.foundation.primary_region}:${var.foundation.account_id}:secret:${var.foundation.name_prefix}/applications/synthetic/"
    )

    error_message = "The database credential must belong to the synthetic application's Secrets Manager namespace in the foundation account and Region."
  }
}
