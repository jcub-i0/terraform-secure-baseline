variable "name" {
  description = "Stable name shared by the schedule, dedicated group and Scheduler role."
  type        = string
  nullable    = false
}

variable "environment" {
  description = "Environment tag for the group, role and dead-letter queue."
  type        = string
  nullable    = false
}

variable "account_id" {
  description = "Workload account that owns the schedule and ECS resources."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "Supply the 12-digit workload account ID."
  }
}

variable "schedule_expression" {
  description = "EventBridge Scheduler expression evaluated in UTC."
  type        = string
  nullable    = false
}

variable "enabled" {
  description = "Enable scheduled invocations."
  type        = bool
  default     = false
  nullable    = false
}

variable "cluster_arn" {
  description = "Exact ECS cluster ARN for this job."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^${local.ecs_prefix}cluster/[A-Za-z0-9_-]+$", var.cluster_arn))
    error_message = "Use an exact cluster ARN in the workload account and provider Region."
  }
}

variable "task_definition" {
  description = "One entry from ecs_task.task_definitions."

  type = object({
    arn                = string
    execution_role_arn = string
    task_role_arn      = string
  })

  nullable = false

  validation {
    condition = can(regex(
      "^${local.ecs_prefix}task-definition/[A-Za-z0-9_-]+:[1-9][0-9]*$",
      var.task_definition.arn
    ))
    error_message = "Use an exact task definition revision in the workload account and provider Region."
  }

  validation {
    condition = alltrue([
      for arn in [var.task_definition.execution_role_arn, var.task_definition.task_role_arn] :
      can(regex("^${local.role_prefix}[A-Za-z0-9+=,.@_/-]+$", arn))
    ])
    error_message = "Pass only exact ECS role ARNs in the workload account."
  }
}

variable "network" {
  description = "Private compute subnets and the job's dedicated security group."

  type = object({
    compute_private_subnet_ids = set(string)
    security_group_id          = string
  })

  nullable = false

  validation {
    condition = try(
      length(compact(tolist(var.network.compute_private_subnet_ids))) > 0 &&
      trimspace(var.network.security_group_id) != "",
      false
    )
    error_message = "Supply private subnets and a dedicated job security group."
  }
}

variable "platform_version" {
  description = "Linux Fargate platform version used for this job."
  type        = string
  nullable    = false
}