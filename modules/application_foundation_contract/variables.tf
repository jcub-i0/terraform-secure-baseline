variable "account_id" {
  description = "Expected application deployment account, supplied by protected configuration."
  type        = string
  nullable    = false
}

variable "primary_region" {
  description = "Expected application deployment Region, supplied by protected configuration."
  type        = string
  nullable    = false
}

variable "environment" {
  description = "Expected foundation environment."
  type        = string
  nullable    = false
}

variable "expected_publication" {
  description = "Independently approved publication identity; never derive these expectations from the parameter being checked."
  type = object({
    name                = string
    arn                 = string
    version             = number
    value_sha256        = string
    foundation_revision = string
  })
  nullable = false

  validation {
    condition = try(
      can(regex("^/[A-Za-z0-9_./-]+$", var.expected_publication.name)) &&
      var.expected_publication.version >= 1 &&
      floor(var.expected_publication.version) == var.expected_publication.version &&
      can(regex("^[0-9a-f]{64}$", var.expected_publication.value_sha256)) &&
      can(regex("^[0-9a-f]{40}$", var.expected_publication.foundation_revision)),
      false
    )
    error_message = "Supply an exact unqualified parameter path, positive integer version, lowercase SHA-256 digest, and full lowercase foundation commit SHA."
  }
}

variable "ecr_repository_keys" {
  description = "Exact published repository entries required by this application. Missing selections fail."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for key in var.ecr_repository_keys : try(trimspace(key) != "", false)])
    error_message = "Repository selections must be non-null, non-empty keys."
  }
}

variable "job_application_id" {
  description = "Application whose admission gate and four job keys are required. Null selects no job infrastructure."
  type        = string
  default     = null

  validation {
    condition     = var.job_application_id == null ? true : trimspace(var.job_application_id) != ""
    error_message = "job_application_id must be null or a non-empty exact application ID."
  }
}
