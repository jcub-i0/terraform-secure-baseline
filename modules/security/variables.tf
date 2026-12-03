variable "cloud_name" {
  type = string
}

variable "name_prefix" {
  type = string
}

variable "environment" {
  type = string
}

variable "primary_region" {
  type = string
}

variable "centralized_logs_bucket_name" {
  type = string
}

variable "account_id" {
  type = string
}

variable "compliance_topic_arn" {
  type = string
}

variable "guardduty_features" {
  type = list(string)
}

variable "secops_event_bus_name" {
  type = string
}

variable "secops_topic_arn" {
  type = string
}

variable "enable_config" {
  type = bool
}

variable "enable_rules" {
  type = object({
    s3_baseline         = bool
    cloudtrail_baseline = bool
    rds_baseline        = bool
    ebs_baseline        = bool
    sg_baseline         = bool
    iam_baseline        = bool
    ec2_baseline        = bool
    kms_baseline        = bool
  })

  default = {
    s3_baseline         = true
    cloudtrail_baseline = true
    rds_baseline        = true
    ebs_baseline        = true
    sg_baseline         = true
    iam_baseline        = false
    ec2_baseline        = true
    kms_baseline        = true
  }
}

variable "inspector_enabled" {
  type = bool
}

variable "inspector_resource_types" {
  description = "Amazon Inspector resource types to enable. Lambda scan types are disabled by default because this baseline encrypts Lambda resources with customer-managed KMS keys, which Inspector Lambda scanning does not support."
  type        = list(string)
  default     = ["EC2"]

  validation {
    condition = alltrue([
      for resource_type in var.inspector_resource_types :
      contains(["EC2", "ECR", "LAMBDA", "LAMBDA_CODE", "CODE_REPOSITORY"], resource_type)
    ])
    error_message = "inspector_resource_types must contain only EC2, ECR, LAMBDA, LAMBDA_CODE, or CODE_REPOSITORY."
  }
}

variable "sec_notifs_eventbridge_dlq_arn" {
  description = "ARN of the 'security_notifications_eventbridge_dlq' DLQ"
  type        = string
}

variable "manage_securityhub_cspm_locally" {
  description = "Whether this workload account manages its own Security Hub CSPM enablement and standards. Set to false when CSPM is centrally managed from the security-operations account."
  type        = bool
  default     = true
}

variable "manage_securityhub_v2_locally" {
  description = "Whether this module manages Security Hub V2 directly in the workload account"
  type        = bool
  default     = true
}

variable "manage_guardduty_locally" {
  description = "Whether this workload account manages its own GuardDuty detector and detector features. Set to false when GuardDuty is centrally managed from the security-operations account."
  type        = bool
  default     = true
}

variable "job_admission_applications" {
  description = "Stable application IDs requring foundation-owned job admission encryption keys. Empty creates no admission keys."
  type        = set(string)
  default     = []
  nullable    = false
}

variable "job_encryption_applications" {
  description = "Stable application IDs requiring foundation-owned request, completion, ledger, and log CMKs. Empty creates no job keys."
  type        = set(string)
  default     = []
  nullable    = false

  # These names become IAM encryption-context scopes, not just resource names.
  validation {
    condition = alltrue([
      for application in var.job_encryption_applications :
      can(regex("^[A-Za-z0-9_-]+$", application))
    ]) && (length(var.job_encryption_applications) == 0 || length(regexall("[*?]", var.name_prefix)) == 0)
    error_message = "Job encryption application IDs must be nonempty alphanumeric, underscore, or hyphen identifiers without path separators or IAM wildcards; the foundation prefix must not contain IAM wildcards."
  }
}

variable "job_scheduler_dlq_schedule_keys" {
  description = "Approved Scheduler schedule keys by application ID, used only to scope request-key access to exact Scheduler DLQs."
  type        = map(set(string))
  default     = {}
  nullable    = false

  # Application membership and literal names bound the KMS service grant.
  validation {
    condition = alltrue([
      for application, schedule_keys in var.job_scheduler_dlq_schedule_keys :
      contains(var.job_encryption_applications, application) &&
      alltrue([
        for schedule_key in schedule_keys :
        can(regex("^[A-Za-z0-9_-]+$", schedule_key))
      ])
    ])
    error_message = "Scheduler DLQ approvals must name configured job-encryption applications and literal nonempty schedule keys without IAM wildcards or path separators."
  }
}