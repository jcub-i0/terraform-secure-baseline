variable "name_prefix" {
  description = "Resource naming prefix for the application."
  type        = string
}

variable "environment" {
  description = "Application environment identifier."
  type        = string
}

variable "approved_cluster_arn" {
  description = "Exact foundation-owned ECS cluster ARN"
  type        = string
}

variable "jobs" {
  description = "Approved standalone jobs, keyed by job name"
  type = map(object({
    task_definition_arn               = string
    execution_role_arn                = string
    task_role_arn                     = string
    launcher_permissions_boundary_arn = optional(string)
  }))

  default = {}

  validation {
    condition = alltrue([
      for job in values(var.jobs) :
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):ecs:[a-z0-9-]+:[0-9]{12}:task-definition/[A-Za-z0-9_-]+:[1-9][0-9]*$",
        job.task_definition_arn
      ))
    ])

    error_message = "Each job must reference an exact ECS task-definition revision ARN."
  }
}

variable "broker_request_queue_cmk_arn" {
  description = "Externally supplied application-dedicated CMK ARN for broker request queue encryption"
  type        = string
  default     = null

  validation {
    condition = (
      length(var.jobs) == 0 ||
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.broker_request_queue_cmk_arn
      ))
    )

    error_message = "Configured jobs require an exact CMK ARN for the broker request queue."
  }
}

variable "execution_ledger_cmk_arn" {
  description = "Externally supplied application-dedicated customer-managed KMS key ARN for execution ledger encryption"
  type        = string
  default     = null

  validation {
    condition = (
      length(var.jobs) == 0 ||
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.execution_ledger_cmk_arn
      ))
    )

    error_message = "Configured jobs require an exact customer-managed KMS key ARN for the execution ledger."
  }
}

variable "broker_log_cmk_arn" {
  description = "Externally supplied application-dedicated CMK ARN for broker Lambda logs"
  type        = string
  default     = null

  validation {
    condition = (
      length(var.jobs) == 0 ||
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.broker_log_cmk_arn
      ))
    )

    error_message = "Configured jobs require an exact CMK ARN for broker Lambda logs."
  }
}

variable "cloudwatch_retention_days" {
  description = "CloudWatch Logs retention period supplied by the application composition"
  type        = number
  default     = null

  validation {
    condition = (
      length(var.jobs) == 0 ||
      var.cloudwatch_retention_days != null
    )

    error_message = "Configured jobs require an explicit CloudWatch Logs retention period."
  }
}

variable "broker_lambda_package" {
  description = "Approved version-pinned S3 ZIP artifact for the broker Lambda function. Null disables function creation"

  type = object({
    bucket     = string
    key        = string
    version_id = string
  })

  default = null

  validation {
    condition = var.broker_lambda_package == null ? true : (
      length(var.jobs) > 0 &&
      length(trimspace(var.broker_lambda_package.bucket)) > 0 &&
      length(trimspace(var.broker_lambda_package.key)) > 0 &&
      length(trimspace(var.broker_lambda_package.version_id)) > 0 &&
      var.broker_lambda_package.version_id != "null"
    )

    error_message = "A broker Lambda package requires configured jobs and a nonempty S3 bucket, key, and object version ID."
  }
}

variable "broker_lambda_cmk_arn" {
  description = "Approved customer-managed KMS key ARN for Lambda environment encryption"
  type        = string
  default     = null

  validation {
    condition = (
      var.broker_lambda_package == null ||
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.broker_lambda_cmk_arn
      ))
    )

    error_message = "A configured broker Lambda package requires an exact customer-managed KMS key ARN."
  }
}

variable "alarm_topic_arn" {
  description = "Existing approved SNS topic for broker processing-failure alarms"
  type        = string
  default     = null

  validation {
    condition = (
      length(var.jobs) == 0 ||
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):sns:[a-z0-9-]+:[0-9]{12}:[A-Za-z0-9_-]+$",
        var.alarm_topic_arn
      ))
    )

    error_message = "Configured jobs require an exact SNS alarm topic ARN."
  }
}

variable "admission_gate" {
  description = "Protected foundation gate references. Null adds no gate-access permissions."
  type = object({
    table_arn = string
    cmk_arn   = string
  })
  default = null

  validation {
    condition = var.admission_gate == null ? true : try(
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):dynamodb:[a-z0-9-]+:[0-9]{12}:table/[A-Za-z0-9_.-]+$",
        var.admission_gate.table_arn
      )) &&
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.admission_gate.cmk_arn
      )) &&
      alltrue([
        for arn in [var.admission_gate.table_arn, var.admission_gate.cmk_arn] :
        regex("^arn:([^:]+):[^:]+:([^:]+):([^:]+):", arn) ==
        regex("^arn:([^:]+):[^:]+:([^:]+):([^:]+):", var.approved_cluster_arn)
      ]) &&
      split("/", var.admission_gate.table_arn)[1] != "${var.name_prefix}-job-execution-ledger",
      false
    )
    error_message = "The gate requires exact table/key ARNs in the approved cluster's partition, account, and Region, and must be separate from the execution ledger."
  }
}

variable "completion_delivery" {
  description = "Protected completion transport. Retain job family ARNs until their tasks and pending events have drained. Null creates no completion resources."
  type = object({
    queue_cmk_arn               = string
    task_definition_family_arns = set(string)
  })
  default = null

  validation {
    condition = var.completion_delivery == null ? true : try(
      length(var.jobs) > 0 &&
      can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$",
        var.completion_delivery.queue_cmk_arn
      )) &&
      length(var.completion_delivery.task_definition_family_arns) > 0 &&
      alltrue([
        for arn in var.completion_delivery.task_definition_family_arns :
        can(regex(
          "^arn:(aws|aws-us-gov|aws-cn):ecs:[a-z0-9-]+:[0-9]{12}:task-definition/[A-Za-z0-9_-]+$",
          arn
        ))
      ]) &&
      alltrue([
        for arn in concat(
          [var.completion_delivery.queue_cmk_arn],
          tolist(var.completion_delivery.task_definition_family_arns)
        ) :
        regex("^arn:([^:]+):[^:]+:([^:]+):([^:]+):", arn) ==
        regex("^arn:([^:]+):[^:]+:([^:]+):([^:]+):", var.approved_cluster_arn)
      ]) &&
      alltrue([
        for job in values(var.jobs) :
        contains(
          var.completion_delivery.task_definition_family_arns,
          replace(job.task_definition_arn, "/:[0-9]+$/", "")
        )
      ]),
      false
    )
    error_message = "Completion delivery requires configured jobs, an exact CMK and revision-free family ARNs in the approved cluster's scope, covering every current job."
  }
}

variable "request_producer_role_arns" {
  description = "Exact IAM roles permitted to submit broker requests. Empty denies all submissions; producers still need their own SQS and KMS permissions."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for arn in var.request_producer_role_arns : try(
        can(regex(
          "^arn:(aws|aws-us-gov|aws-cn):iam::[0-9]{12}:role/[A-Za-z0-9+=,.@_/-]+$",
          arn
        )) &&
        split(":", arn)[1] == split(":", var.approved_cluster_arn)[1] &&
        split(":", arn)[4] == split(":", var.approved_cluster_arn)[4],
        false
      )
    ])
    error_message = "Request producers must be exact IAM role ARNs in the approved cluster's partition and account; wildcard and session ARNs are not allowed."
  }
}

variable "permissions_boundary_arn" {
  description = "Legacy shared boundary fallback. Protected deployments should supply the broker boundary and a launcher boundary for every job."
  type        = string
  default     = null

  validation {
    condition = length(var.jobs) == 0 || (
      try(length(trimspace(
        var.broker_permissions_boundary_arn != null ?
        var.broker_permissions_boundary_arn : var.permissions_boundary_arn
      )) > 0, false) &&
      alltrue([
        for job in values(var.jobs) : try(length(trimspace(
          job.launcher_permissions_boundary_arn != null ?
          job.launcher_permissions_boundary_arn : var.permissions_boundary_arn
        )) > 0, false)
      ])
    )
    error_message = "Configured jobs require nonempty boundaries for the broker and every launcher, supplied explicitly or through the legacy shared fallback."
  }
}

variable "broker_permissions_boundary_arn" {
  description = "Account-owned boundary for the broker execution role. Null uses the legacy shared fallback."
  type        = string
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
      can(regex("^job-recovery-evidence/[A-Za-z0-9_-]+/captures/$", var.evidence_capture.prefix)) &&
      length(regexall("[*?/$:]", var.evidence_capture.bucket)) == 0 &&
      can(regex("^arn:[^:]+:kms:[^:]+:[0-9]{12}:key/[^*?$]+$", var.evidence_capture.kms_key_id))
    )
    error_message = "Evidence capture requires a concrete bucket, KMS key ARN and application-specific captures prefix."
  }
}

variable "retirement_mode" {
  description = "Protected retirement preparation: allow later ledger deletion; does not enable delivery or remove accounting records."
  type        = bool
  default     = false
  nullable    = false
}
