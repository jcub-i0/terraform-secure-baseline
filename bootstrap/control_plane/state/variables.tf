variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "state_region" {
  description = "AWS Region hosting the Terraform state bucket and KMS key."
  type        = string
  default     = "us-east-1"
  nullable    = false
}

variable "bucket_admin_principals" {
  description = "IAM principal ARNs allowed to administer protected S3 bucket settings."
  type        = list(string)

  validation {
    condition     = length(var.bucket_admin_principals) > 0
    error_message = "bucket_admin_principals must contain at least one IAM principal ARN."
  }
}

variable "noncurrent_version_retention_days" {
  description = "Number of days to retain noncurrent state and lock object versions. Leave null to disable noncurrent version expiration and expired delete marker cleanup."
  type        = number
  default     = null
}