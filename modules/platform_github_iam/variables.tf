########################
# GITHUB OIDC VARIABLES
########################

variable "cloud_name" {
  type = string
}

variable "environment" {
  type = string
}

variable "name_prefix" {
  type = string
}

variable "primary_region" {
  type = string
}

variable "account_id" {
  type = string
}

variable "owner_github" {
  description = "GitHub organization or username (repo owner)"
  type        = string
}

variable "repo_github" {
  description = "GitHub repository name"
  type        = string
}

variable "tf_state_bucket_arn" {
  description = "ARN of the S3 bucket where the Terraform state is stored"
  type        = string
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

  validation {
    condition = (
      length(var.branches_image_publisher_github) > 0 &&
      alltrue([
        for branch in var.branches_image_publisher_github :
        length(trimspace(branch)) > 0
      ])
    )
    error_message = "branches_image_publisher_github must contain at least one non-empty branch name."
  }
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

variable "foundation_retirement" {
  description = "Optional bootstrap-approved foundation retirement scope. Empty capabilities grant no teardown access. This does not authorize a lifecycle operation."
  type = object({
    github_environment      = string
    plan_environment        = optional(string)
    resources               = optional(map(set(string)), {})
    disposable_bucket_arns  = optional(set(string), [])
    deletable_key_arns      = optional(set(string), [])
    retained_key_arns       = optional(set(string), [])
    secret_decrypt_key_arns = optional(set(string), [])
    account_controls        = optional(set(string), [])
    protected_resource_arns = optional(set(string), [])
  })
  default = null

  validation {
    condition = try(var.foundation_retirement.plan_environment, null) == null ? true : (
      length(trimspace(var.foundation_retirement.plan_environment)) > 0 &&
      length(regexall("[*?$]", var.foundation_retirement.plan_environment)) == 0 &&
      !contains([for value in compact(["${var.environment}-plan", var.environment_apply_github, var.foundation_retirement.github_environment]) : lower(replace(value, ":", "%3A"))], lower(replace(var.foundation_retirement.plan_environment, ":", "%3A")))
    )
    error_message = "Retirement planning requires an exact Environment separate from ordinary and retirement execution."
  }

  validation {
    condition = var.foundation_retirement == null ? true : (
      alltrue([for value in compact([var.owner_github, var.repo_github, var.environment,
        var.enable_apply_role_github ? var.environment_apply_github : null,
        var.foundation_retirement.github_environment,
      ]) : length(regexall("[*?$]", value)) == 0]) &&
      length(trimspace(var.foundation_retirement.github_environment)) > 0 &&
      !contains([for value in compact(["${var.environment}-plan", var.environment_apply_github]) : lower(replace(value, ":", "%3A"))], lower(replace(var.foundation_retirement.github_environment, ":", "%3A"))) &&
      var.tf_state_bucket_cmk_arn != null
    )
    error_message = "Retirement needs an exact separate Environment, literal foundation trust, and the foundation backend key."
  }

  validation {
    condition = var.foundation_retirement == null ? true : (
      alltrue([for name, arns in var.foundation_retirement.resources :
        contains(keys(local.retirement_capabilities), name) && alltrue([for arn in arns :
          length(regexall("[*?$]", arn)) == 0 &&
          startswith(arn, "arn:${data.aws_partition.current.partition}:${try(local.retirement_capabilities[name].service, "invalid")}:${try(local.retirement_capabilities[name].service, "") == "iam" ? "" : var.primary_region}:${var.account_id}:")
        ])
      ]) &&
      alltrue([for capability in var.foundation_retirement.account_controls : contains(keys(local.retirement_account_capabilities), capability)])
    )
    error_message = "Retirement accepts only reviewed capabilities and exact resources in this account/Region; account-level controls require explicit opt-in."
  }

  validation {
    condition = var.foundation_retirement == null ? true : (
      alltrue([for arn in setunion(var.foundation_retirement.deletable_key_arns, var.foundation_retirement.retained_key_arns, var.foundation_retirement.secret_decrypt_key_arns) :
        startswith(arn, "arn:${data.aws_partition.current.partition}:kms:${var.primary_region}:${var.account_id}:key/") && length(regexall("[*?$]", arn)) == 0
      ]) &&
      length(setintersection(var.foundation_retirement.deletable_key_arns, toset(compact(concat(tolist(var.foundation_retirement.retained_key_arns), [var.tf_state_bucket_cmk_arn]))))) == 0 &&
      alltrue([for arn in var.foundation_retirement.disposable_bucket_arns :
        can(regex("^arn:${data.aws_partition.current.partition}:s3:::[^/*?$]+$", arn)) && arn != var.tf_state_bucket_arn
      ]) &&
      length(setintersection(toset(flatten([for arns in values(var.foundation_retirement.resources) : tolist(arns)])), var.foundation_retirement.protected_resource_arns)) == 0 &&
      length(setintersection(var.foundation_retirement.disposable_bucket_arns, var.foundation_retirement.protected_resource_arns)) == 0
    )
    error_message = "Retirement scope must preserve backend/protected resources and retained keys; key scope must stay in this account/Region."
  }
}
