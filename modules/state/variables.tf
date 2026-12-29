variable "name_prefix" {
  description = "'cloud_name'-'environment'"
}

variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
  default     = "tf-secure-baseline"
}

variable "environment" {
  description = "Environment name"
  type        = string
  default     = "dev"
}

variable "account_id" {
  description = "ID of the AWS account managing this environment"
  type        = string
}

variable "bucket_admin_principals" {
  description = "Principals allowed to manage bucket guardrails (policy/versioning)"
  type        = list(string)
}

variable "noncurrent_version_retention_days" {
  description = "Number of days to retain noncurrent state and lock object versions. Leave null to disable noncurrent version expiration and expired delete marker cleanup."
  type        = number
  default     = null
}