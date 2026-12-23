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
}
