variable "cloud_name" {
  description = "Foundation naming scope, shared with account bootstrap."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z0-9_-]+$", var.cloud_name))
    error_message = "cloud_name must be a literal naming scope without paths or IAM wildcards."
  }
}

variable "environment" {
  description = "Foundation environment used by the publication path and application resources."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z0-9_-]+$", var.environment))
    error_message = "environment must be a literal naming scope without paths or IAM wildcards."
  }
}

variable "application_id" {
  description = "Application entry in the foundation publication and account-bootstrap boundary inventory."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z0-9_-]+$", var.application_id))
    error_message = "application_id must be a literal naming scope without paths or IAM wildcards."
  }
}

variable "account_id" {
  description = "Expected deployment account, supplied by protected configuration."
  type        = string
  nullable    = false
}

variable "primary_region" {
  description = "Expected deployment Region, supplied by protected configuration."
  type        = string
  nullable    = false
}

variable "expected_publication" {
  description = "Independently approved foundation publication; never derive expectations from the parameter being checked."
  type = object({
    name                = string
    arn                 = string
    version             = number
    value_sha256        = string
    foundation_revision = string
  })
  nullable = false

  validation {
    condition     = var.expected_publication.name == "/${var.cloud_name}/${var.environment}/contracts/foundation/v1"
    error_message = "The expected publication path must match this composition's cloud and environment."
  }
}

variable "runtime_permissions_boundary_arns" {
  description = "Account-bootstrap boundary ARNs keyed by exact runtime role name. Every generated role requires its own account-owned boundary."
  type        = map(string)
  nullable    = false

  validation {
    condition = alltrue([
      for role_name in local.runtime_role_names :
      lookup(var.runtime_permissions_boundary_arns, role_name, null) ==
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:policy/application-runtime/${role_name}-boundary"
    ])
    error_message = "Supply the exact account-bootstrap application-runtime/<role-name>-boundary policy ARN for every generated role."
  }
}

variable "jobs" {
  description = "Nonempty standalone job inventory. Images select published repositories and immutable digests; secret references do not grant IAM permissions."
  type = map(object({
    repository_key = string
    image_digest   = string
    cpu            = number
    memory         = number

    cpu_architecture      = optional(string, "X86_64")
    command               = optional(list(string))
    environment_variables = optional(map(string), {})
    secrets               = optional(map(string), {})
    task_volumes          = optional(set(string), [])
    ephemeral_storage_gib = optional(number)

    mount_points = optional(list(object({
      source_volume  = string
      container_path = string
      read_only      = optional(bool, false)
    })), [])

    sidecars = optional(map(object({
      repository_key        = string
      image_digest          = string
      essential             = optional(bool, false)
      command               = optional(list(string))
      environment_variables = optional(map(string), {})
      secrets               = optional(map(string), {})
    })), {})

    depends_on = optional(list(object({
      container_name = string
      condition      = string
    })), [])

    execution_secret_arns         = optional(set(string), [])
    execution_ssm_parameter_arns  = optional(set(string), [])
    task_execution_kms_key_arns   = optional(set(string), [])
    task_role_managed_policy_arns = optional(set(string), [])
  }))
  nullable = false

  validation {
    condition = length(var.jobs) > 0 && alltrue([
      for key in keys(var.jobs) : can(regex("^[A-Za-z0-9_-]+$", key))
    ])
    error_message = "Declare at least one job with a literal key suitable for its protected role and task-family scope."
  }
}

variable "approved_launcher_task_definition_arns" {
  description = "Exact approved task revision ARN for every current job. Null lets launchers follow registered revisions."
  type        = map(string)
  default     = null

  validation {
    condition     = var.approved_launcher_task_definition_arns == null ? true : keys(var.approved_launcher_task_definition_arns) == keys(var.jobs)
    error_message = "Launcher approvals must cover every current job and no other keys."
  }

  validation {
    condition = var.approved_launcher_task_definition_arns == null ? true : alltrue([
      for key, arn in var.approved_launcher_task_definition_arns :
      try(regex("^(.+):[1-9][0-9]*$", arn)[0] == "${local.job_family_arn_prefix}${key}", false)
    ])
    error_message = "Each launcher approval must identify an exact positive revision of its own job family in the deployment account, partition and Region."
  }
}

variable "schedules" {
  description = "Optional schedules targeting declared jobs. Delivery is always disabled in this checkpoint."
  type = map(object({
    job_key                      = string
    schedule_expression          = string
    timezone                     = optional(string, "UTC")
    maximum_retry_attempts       = optional(number, 3)
    maximum_event_age_in_seconds = optional(number, 3600)
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for key, schedule in var.schedules :
      can(regex("^[A-Za-z0-9_-]+$", key)) && contains(keys(var.jobs), schedule.job_key)
    ])
    error_message = "Each schedule requires a literal key and must target a job declared in this composition."
  }
}

variable "admission_generation" {
  description = "Protected release generation; required by ecs_job_scheduler when schedules are configured."
  type        = string
  default     = null
}

variable "on_demand_producer_role_arns" {
  description = "Additional exact request-producer roles. Their identity permissions and catalog authorization are managed separately."
  type        = set(string)
  default     = []
  nullable    = false
}

variable "retained_completion_job_keys" {
  description = "Previous job families in this application that must continue matching completion events until drained. Does not retain their IAM roles or logs."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for key in var.retained_completion_job_keys : can(regex("^[A-Za-z0-9_-]+$", key))])
    error_message = "Retained job keys must stay within this application's literal task-family namespace."
  }
}

variable "broker_lambda_package" {
  description = "Protected, reviewed broker artifact version. Null omits the function; configuring a package never enables runtime delivery."
  type        = object({ bucket = string, key = string, version_id = string })
  default     = null
}

variable "queue_age_alarm_threshold_seconds" {
  description = "Independent request/completion queue age thresholds. Alerts are operational observations, not drain or recovery evidence."
  type = object({
    requests   = optional(number, 900)
    completion = optional(number, 900)
  })
  default  = {}
  nullable = false
}

variable "evidence_capture" {
  description = "Optional protected broker evidence destination. The account-owned artifact key and bucket must grant this broker capture-only access."
  type        = object({ bucket = string, kms_key_id = string, prefix = string })
  default     = null

  validation {
    condition = var.evidence_capture == null ? true : (
      var.evidence_capture.prefix == "job-recovery-evidence/${var.application_id}/captures/" &&
      length(regexall("[*?/$:]", var.evidence_capture.bucket)) == 0 &&
      can(regex("^arn:${data.aws_partition.current.partition}:kms:${var.primary_region}:${var.account_id}:key/[^*?$]+$", var.evidence_capture.kms_key_id))
    )
    error_message = "Evidence capture requires a concrete bucket, KMS key ARN and application-specific captures prefix."
  }
}

variable "retirement_mode" {
  description = "Protected lifecycle preparation only; defaults preserve job table deletion protection."
  type        = bool
  default     = false
  nullable    = false
}
