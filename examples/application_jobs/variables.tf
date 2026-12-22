# Input shapes mirror application_jobs; security checks stay in that module.
variable "cloud_name" {
  description = "Foundation naming scope, shared with account bootstrap."
  type        = string
  nullable    = false
}

variable "environment" {
  description = "Foundation environment used by the publication path and application resources."
  type        = string
  nullable    = false
}

variable "application_id" {
  description = "Application entry in the foundation publication and account-bootstrap boundary inventory."
  type        = string
  nullable    = false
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
}

variable "runtime_permissions_boundary_arns" {
  description = "Account-bootstrap boundary ARNs keyed by exact runtime role name. Every generated role requires its own account-owned boundary."
  type        = map(string)
  nullable    = false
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
}

variable "approved_launcher_task_definition_arns" {
  description = "Protected selection of one exact launcher revision per current job. Null follows registration for callers without a separate selection."
  type        = map(string)
  default     = null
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
  description = "Account-bootstrap capture destination; null preserves the disabled reference configuration."
  type        = object({ bucket = string, kms_key_id = string, prefix = string })
  default     = null
}

variable "retirement_mode" {
  description = "Protected lifecycle preparation only; defaults preserve job table deletion protection."
  type        = bool
  default     = false
  nullable    = false
}
