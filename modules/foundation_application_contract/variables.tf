variable "cloud_name" {
  description = "Foundation namespace used in the parameter path."
  type        = string
}

variable "environment" {
  description = "Foundation environment used in the document and parameter path."
  type        = string
}

variable "foundation_revision" {
  description = "Full reviewed Git commit SHA of the applied foundation source; not deployment approval."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{40}$", var.foundation_revision))
    error_message = "foundation_revision must be a full lowercase 40-character Git commit SHA."
  }
}

variable "foundation" {
  description = "Explicit non-secret foundation projection; never pass complete state or secret-bearing output objects."
  type = object({
    network = object({
      vpc_id                           = string
      compute_private_subnet_ids_by_az = map(string)
      ingress_public_subnet_ids_by_az  = map(string)
      endpoint_security_group_id       = string
      s3_prefix_list_id                = string
      effective_egress_mode            = string
    })
    database = object({
      identifier        = string
      arn               = string
      address           = string
      port              = number
      database_name     = string
      security_group_id = string
      engine            = string
      engine_version    = string
    })
    ecs = object({
      cluster_name                          = string
      cluster_arn                           = string
      guardduty_runtime_monitoring_expected = bool
      guardduty_agent_ecr_repository_arn    = string
    })
    ecr_repositories = map(object({
      name           = string
      arn            = string
      repository_url = string
    }))
    security = object({
      logs_kms_key_arn    = string
      secrets_kms_key_arn = string
      lambda_kms_key_arn  = string
    })
    logging = object({
      cloudwatch_retention_days = number
    })
    monitoring = object({
      alarm_topic_arn = string
    })
    application_job_keys = optional(map(object({
      request_queue_cmk_arn    = string
      completion_queue_cmk_arn = string
      execution_ledger_cmk_arn = string
      logs_cmk_arn             = string
    })), {})
    job_admission_gates = map(object({
      table_arn = string
      cmk_arn   = string
    }))
  })

  validation {
    condition = try(
      var.foundation.ecs.guardduty_runtime_monitoring_expected
      ? can(regex("^arn:(aws|aws-us-gov|aws-cn):ecr:[a-z0-9-]+:[0-9]{12}:repository/aws-guardduty-agent-fargate$", var.foundation.ecs.guardduty_agent_ecr_repository_arn))
      : var.foundation.ecs.guardduty_agent_ecr_repository_arn == null,
      false
    )
    error_message = "GuardDuty participation requires an exact agent repository ARN; disabled participation must publish null."
  }
}
