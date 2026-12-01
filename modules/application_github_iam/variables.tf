variable "name_prefix" {
  description = "Unique application/environment prefix for deployment roles and policies."
  type        = string
}

variable "environment" {
  description = "Environment identifier for resource tags."
  type        = string
}

variable "oidc_provider_arn" {
  description = "Existing account-owned GitHub OIDC provider; this module does not create one."
  type        = string
  nullable    = false

  validation {
    condition     = var.oidc_provider_arn == "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"
    error_message = "Use the existing GitHub OIDC provider in this account and partition."
  }
}

variable "github" {
  description = "Protected platform repository's exact OIDC repository segment (including immutable IDs if used), and distinct protected GitHub Environments."
  type = object({
    repository        = string
    plan_environment  = string
    apply_environment = string
  })
  nullable = false

  validation {
    condition = (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.github.repository)) &&
      length(trimspace(var.github.plan_environment)) > 0 &&
      length(trimspace(var.github.apply_environment)) > 0 &&
      length(regexall("[*?]", var.github.plan_environment)) == 0 &&
      length(regexall("[*?]", var.github.apply_environment)) == 0 &&
      lower(replace(var.github.plan_environment, ":", "%3A")) != lower(replace(var.github.apply_environment, ":", "%3A"))
    )
    error_message = "Trust requires one exact repository and distinct, nonempty Plan/Apply Environments; wildcards are not allowed."
  }
}

variable "backend" {
  description = "The dedicated application_state_backend module's iam_resources output; backend and deployment roles must use the same account and region."
  type = object({
    bucket_arn       = string
    state_object_arn = string
    lock_object_arn  = string
    cmk_arn          = string
  })
  nullable = false

  validation {
    condition = (
      can(regex("^arn:${data.aws_partition.current.partition}:s3:::[^/:*?]+$", var.backend.bucket_arn)) &&
      var.backend.state_object_arn == "${var.backend.bucket_arn}/application.tfstate" &&
      var.backend.lock_object_arn == "${var.backend.bucket_arn}/application.tfstate.tflock" &&
      can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", var.backend.cmk_arn))
    )
    error_message = "Backend grants require one exact bucket, application.tfstate and its lock, and one regional CMK in this account."
  }
}

variable "broker_infrastructure" {
  description = "Optional protected broker infrastructure scope, using name_prefix for resource names. The ledger and log CMKs must be independently approved; null preserves backend-only permissions."
  type = object({
    execution_ledger_cmk_arn = string
    broker_log_cmk_arn       = string
  })
  default = null

  validation {
    condition = var.broker_infrastructure == null ? true : (
      can(regex("^[A-Za-z0-9_-]+$", var.name_prefix)) &&
      alltrue([
        for arn in [var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn] : (
          can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", arn)) &&
          arn != var.backend.cmk_arn
        )
      ])
    )
    error_message = "Broker infrastructure requires a literal resource-name prefix and exact regional ledger/log CMKs in this account, distinct from the backend CMK."
  }
}
