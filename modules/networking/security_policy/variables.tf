variable "egress_mode" {
  type = string
}

variable "compute_sg_id" {
  type = string
}

variable "data_sg_id" {
  type = string
}

variable "lambda_ec2_isolation_sg_id" {
  type = string
}

variable "lambda_ec2_rollback_sg_id" {
  type = string
}

variable "interface_endpoints_sg_id" {
  type = string
}

variable "db_port" {
  type = string
}

variable "quarantine_sg_id" {
  type = string
}

variable "ecs_security_policy_services" {
  description = "ECS service security-policy inputs keyed by service name"

  type = map(object({
    task_sg_id      = string
    container_port  = number
    alb_sg_id       = optional(string)
    alb_access      = optional(bool, false)
    database_access = optional(bool, false)
  }))

  default = {}
}

variable "ecs_security_policy_jobs" {
  description = "Standalone ECS job security group and database access relationships."

  type = map(object({
    task_sg_id      = string
    database_access = optional(bool, false)
    db_port         = number
  }))

  default  = {}
  nullable = false
}

variable "s3_prefix_list_id" {
  description = "AWS-managed S3 prefix list ID used for private S3 access"
  type        = string
  default     = null

  validation {
    condition = (
      (
        length(var.ecs_security_policy_services) == 0 &&
        length(var.ecs_security_policy_jobs) == 0
      ) ||
      var.s3_prefix_list_id != null
    )

    error_message = "s3_prefix_list_id must be provided when ECS services or standalone jobs are configured."
  }
}

variable "restore_validation_enabled" {
  description = "Whether automated RDS restore validation is enabled."
  type        = bool
  default     = false
  nullable    = false
}


variable "restore_test_db_sg_id" {
  description = "Security group assigned to temporary Restore Testing databases."
  type        = string
  default     = null

  validation {
    condition = (
      !var.restore_validation_enabled ||
      can(regex("^sg-[0-9a-f]{8}([0-9a-f]{9})?$", var.restore_test_db_sg_id))
    )

    error_message = "restore_test_db_sg_id must be a valid EC2 security group ID when restore_validation_enabled is true."
  }
}

variable "restore_validation_worker_sg_id" {
  description = "Security group assigned to the restore validation Lambda worker."
  type        = string
  default     = null

  validation {
    condition = (
      !var.restore_validation_enabled ||
      can(regex("^sg-[0-9a-f]{8}([0-9a-f]{9})?$", var.restore_validation_worker_sg_id))
    )

    error_message = "restore_validation_worker_sg_id must be a valid EC2 security group ID when restore_validation_enabled is true."
  }
}
