########################
# GITHUB OIDC VARIABLES
########################

variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "primary_region" {
  type = string
}

variable "enable_github_oidc" {
  description = "Enable GitHub OIDC federation resources for CI/CD"
  type        = bool
  default     = false
}

variable "owner_github" {
  description = "GitHub organization or username (repo owner)"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.owner_github != null
    error_message = "'owner_github' must be set when 'enable_github_oidc' is 'true'."
  }
}

variable "repo_github" {
  description = "GitHub repository name"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.repo_github != null
    error_message = "'repo_github' must be set when 'enable_github_oidc' is 'true'."
  }
}

variable "tf_state_bucket_arn" {
  description = "ARN of the S3 bucket where the Terraform state is stored"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.tf_state_bucket_arn != null
    error_message = "'tf_state_bucket_arn' must be set when 'enable_github_oidc' is 'true'."
  }
}

variable "tf_state_bucket_cmk_arn" {
  description = "ARN of the KMS CMK used to encrypt the Terraform State bucket"
  type        = string
  default     = null
}

# GitHub-Apply Role-related variables
variable "enable_apply_role_github" {
  description = "Enable the GitHub-Apply role"
  type        = bool
  default     = false
}

variable "branches_apply_github" {
  description = "Allowed GitHub branches when environment_apply_github is null. Otherwise, branch restrictions are managed through GitHub Environment settings."
  type        = list(string)
  default     = ["main"]
}

variable "environment_apply_github" {
  description = "GitHub environment allowed to assume the GitHub-Apply role"
  type        = string
  default     = null
}

# GitHub-Image-Publisher role-related variables
variable "enable_image_publisher_role_github" {
  description = "Enable the GitHub Image Publisher role"
  type        = bool
  default     = false
}

variable "branches_image_publisher_github" {
  description = "Git branches allowed to assume the GitHub Image Publisher role"
  type        = list(string)
  default     = ["main"]
}

variable "lambda_cmk_arn" {
  description = "ARN of the CMK used to encrypt Lambda functions"
  type        = string
  default     = null
}

variable "secrets_manager_cmk_arn" {
  description = "ARN of the CMK used to encrypt Secrets Manager secrets"
  type        = string
  default     = null
}

variable "application_deployments" {
  description = "Protected platform-owned application Plan/Apply identities, keyed by application."
  type = map(object({
    github = object({
      repository        = string
      plan_environment  = string
      apply_environment = string
    })
    backend = object({
      bucket_arn       = string
      state_object_arn = string
      lock_object_arn  = string
      cmk_arn          = string
    })
    foundation_contract_parameter_name = optional(string)
    runtime_roles = optional(map(object({
      boundary_policy_json = string
      managed_policy_arns  = optional(set(string), [])
    })), {})
    broker_lambda = optional(object({
      environment_cmk_arn = string
      artifact = object({
        object_arn = string
        version_id = string
        cmk_arn    = optional(string)
      })
    }))
    broker_completion_delivery = optional(object({
      alarm_topic_arn = string
    }))
    scheduler_infrastructure = optional(object({
      schedule_keys   = set(string)
      alarm_topic_arn = string
    }))
    ecs_task_infrastructure = optional(object({
      job_keys = set(string)
    }))
    broker_infrastructure = optional(object({
      execution_ledger_cmk_arn = string
      broker_log_cmk_arn       = string
    }))
  }))
  default  = {}
  nullable = false

  validation {
    condition     = length(var.application_deployments) == 0 || var.enable_github_oidc
    error_message = "Application deployment identities require the account's GitHub OIDC provider."
  }
}