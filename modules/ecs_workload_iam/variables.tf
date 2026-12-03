variable "name_prefix" {
  description = "Naming prefix for workload IAM roles and inline policies."
  type        = string
}

variable "environment" {
  description = "Environment used for resource tagging."
  type        = string
}

variable "account_id" {
  description = "AWS account ID used by the ECS trust conditions and managed-policy ARN restriction."
  type        = string
}

variable "primary_region" {
  description = "AWS Region used by the ECS aws:SourceArn trust condition."
  type        = string
}

variable "workloads" {
  description = "ECS services and standalone jobs requiring task execution and application task IAM roles, keyed by stable workload name"

  type = map(object({
    ecr_repository_arns                 = set(string)
    guardduty_agent_ecr_repository_arns = optional(set(string), [])
    log_group_arns                      = set(string)
    log_cmk_arn                         = optional(string)

    execution_secret_arns         = optional(set(string), [])
    execution_ssm_parameter_arns  = optional(set(string), [])
    task_execution_kms_key_arns   = optional(set(string), [])
    task_role_managed_policy_arns = optional(set(string), [])

    # Account-bootstrap owns these policies; this module only attaches them.
    execution_permissions_boundary_arn = optional(string)
    task_permissions_boundary_arn      = optional(string)
  }))

  default = {}

  # An explicit empty string is treated as an absent boundary by the provider.
  validation {
    condition = alltrue(flatten([
      for workload in values(var.workloads) : [
        for arn in [workload.execution_permissions_boundary_arn, workload.task_permissions_boundary_arn] :
        arn == null ? true : length(trimspace(arn)) > 0
      ]
    ]))
    error_message = "Omit an optional workload boundary with null; an explicitly supplied boundary must not be empty."
  }

  # Both pull inventories are IAM Resources. GuardDuty repositories may belong
  # to another account; require exact repository ARNs without restricting owner.
  validation {
    condition = alltrue(flatten([
      for service in values(var.workloads) : [
        for repository_arn in setunion(service.ecr_repository_arns, service.guardduty_agent_ecr_repository_arns) :
        can(regex(
          "^arn:(aws|aws-us-gov|aws-cn):ecr:[a-z0-9-]+:[0-9]{12}:repository/[a-z0-9]+((\\.|_|__|-+)[a-z0-9]+)*(/[a-z0-9]+((\\.|_|__|-+)[a-z0-9]+)*)*$",
          repository_arn
        ))
      ]
    ]))

    error_message = "ecr_repository_arns and guardduty_agent_ecr_repository_arns must contain exact ECR repository ARNs in supported AWS partitions, without wildcard resources."
  }

  # These inputs are used verbatim as IAM Resources, so ECS parameter names
  # and paths must already have been resolved to full, exact parameter ARNs.
  validation {
    condition = alltrue(flatten([
      for service in values(var.workloads) : [
        for parameter_arn in service.execution_ssm_parameter_arns :
        can(regex("^arn:(aws|aws-us-gov|aws-cn):ssm:[a-z0-9-]+:[0-9]{12}:parameter/[A-Za-z0-9_./-]+$", parameter_arn))
      ]
    ]))

    error_message = "execution_ssm_parameter_arns must contain full SSM parameter ARNs without wildcard characters."
  }

  # kms:Decrypt Resources require key ARNs, including mrk- keys, not aliases.
  validation {
    condition = alltrue(flatten([
      for service in values(var.workloads) : [
        for key_arn in service.task_execution_kms_key_arns :
        can(regex("^arn:(aws|aws-us-gov|aws-cn):kms:[a-z0-9-]+:[0-9]{12}:key/[A-Za-z0-9-]+$", key_arn))
      ]
    ]))

    error_message = "task_execution_kms_key_arns must contain exact KMS key ARNs without wildcards, not key IDs or aliases."
  }

  validation {
    condition = alltrue(flatten([
      for service in values(var.workloads) : [
        for secret_arn in service.execution_secret_arns :
        can(regex(
          "^arn:(aws|aws-us-gov|aws-cn):secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:[A-Za-z0-9/_+=.@-]+-[A-Za-z0-9]{6}$",
          secret_arn
        ))
      ]
    ]))

    error_message = "execution_secret_arns must contain exact full Secrets Manager secret ARNs, including the six-character suffix, without wildcard resources or ECS selectors."
  }

  # A supplied log key grants service-mediated use only for exact workload groups.
  validation {
    condition = alltrue([
      for workload in values(var.workloads) : workload.log_cmk_arn == null ? true : (
        can(regex("^arn:${data.aws_partition.current.partition}:kms:${var.primary_region}:${var.account_id}:key/[A-Za-z0-9-]+$", workload.log_cmk_arn)) &&
        length(workload.log_group_arns) > 0 &&
        alltrue([
          for arn in workload.log_group_arns :
          startswith(arn, "arn:${data.aws_partition.current.partition}:logs:${var.primary_region}:${var.account_id}:log-group:") &&
          length(regexall("[*?]", arn)) == 0
        ])
      )
    ])
    error_message = "An optional log CMK must be an exact same-account/Region key ARN with nonempty, exact same-account/Region log group ARNs."
  }
}
