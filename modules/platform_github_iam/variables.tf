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
  description = "GitHub organization or username (repository owner)"
  type        = string
}

variable "owner_id_github" {
  description = "Immutable numeric GitHub repository owner ID"
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[1-9][0-9]*$", var.owner_id_github))
    error_message = "owner_id_github must be a positive decimal GitHub owner ID."
  }
}

variable "repo_github" {
  description = "GitHub repository name"
  type        = string
}

variable "repo_id_github" {
  description = "Immutable numeric GitHub repository ID"
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[1-9][0-9]*$", var.repo_id_github))
    error_message = "repo_id_github must be a positive decimal GitHub repository ID."
  }
}

variable "tf_state_bucket_arn" {
  description = "ARN of the S3 bucket where the Terraform state is stored"
  type        = string
}

variable "tf_state_bucket_cmk_arn" {
  description = "ARN of the dedicated KMS CMK used for Terraform state"
  type        = string
  nullable    = false
}

# GitHub-Apply Role-related variables
variable "enable_apply_role_github" {
  description = "Enable the GitHub-Apply role"
  type        = bool
  default     = false
  nullable    = false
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