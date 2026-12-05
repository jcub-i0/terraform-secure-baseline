variable "name_prefix" {
  description = "Protected environment naming scope shared by foundation and application releases."
  type        = string
}

variable "environment" {
  description = "Environment identifier for resource tags."
  type        = string
}

variable "oidc_provider_arn" {
  description = "Existing account-owned GitHub OIDC provider."
  type        = string
  nullable    = false

  validation {
    condition     = var.oidc_provider_arn == "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"
    error_message = "Use the existing GitHub OIDC provider in this account and partition."
  }
}

variable "github" {
  description = "Exact protected platform repository and dedicated coordinator Environment. Never use this identity in Terraform execution jobs."
  type = object({
    repository  = string
    environment = string
  })
  nullable = false

  validation {
    condition = (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.github.repository)) &&
      length(trimspace(var.github.environment)) > 0 &&
      length(regexall("[*?]", var.github.environment)) == 0
    )
    error_message = "Coordinator trust requires an exact repository and nonempty Environment without IAM wildcards."
  }
}

variable "administrator_role_arns" {
  description = "Exact protected bootstrap/recovery IAM roles in this account, including the bootstrap applier. These roles administer the key/table and may reconcile records."
  type        = set(string)
  nullable    = false

  validation {
    condition = length(var.administrator_role_arns) > 0 && alltrue([
      for arn in var.administrator_role_arns :
      can(regex("^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/[A-Za-z0-9+=,.@_/-]+$", arn)) && !contains(concat(local.controller_role_arns, [for role in values(local.artifact_roles) : role.arn]), arn)
    ])
    error_message = "Supply exact same-account bootstrap/recovery roles, separate from the coordinator identity."
  }
}

variable "foundation_contract_parameter_name" {
  description = "Exact unqualified foundation publication path; the coordinator only reads it."
  type        = string
  nullable    = false

  validation {
    condition = (
      startswith(var.foundation_contract_parameter_name, "/") &&
      !startswith(var.foundation_contract_parameter_name, "//") &&
      length(regexall("[*?:$]", var.foundation_contract_parameter_name)) == 0
    )
    error_message = "Use one absolute foundation parameter path without wildcards, IAM variables, labels or version selectors."
  }
}

variable "artifact_bucket_name" {
  description = "Dedicated bucket for sensitive saved-plan bundles, separate from all Terraform backends."
  type        = string
  nullable    = false
}

variable "applications" {
  description = "Registered application deployment trust. Artifact transport roles reuse their exact Plan/Apply subjects without extending deployment permissions."
  type = map(object({
    repository        = string
    plan_environment  = string
    apply_environment = string
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([
      for application, github in var.applications : (
        can(regex("^[A-Za-z0-9_-]+$", application)) &&
        can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", github.repository)) &&
        alltrue([for environment in [github.plan_environment, github.apply_environment] :
          length(trimspace(environment)) > 0 && length(regexall("[*?]", environment)) == 0
        ]) &&
        lower(replace(github.plan_environment, ":", "%3A")) != lower(replace(github.apply_environment, ":", "%3A")) &&
        alltrue([for environment in [github.plan_environment, github.apply_environment] :
          lower("repo:${github.repository}:environment:${replace(environment, ":", "%3A")}") !=
          lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")
        ])
      )
    ])
    error_message = "Application IDs and trust must be exact; Plan/Apply subjects must be distinct and cannot reuse the coordinator subject."
  }

  validation {
    condition = length(distinct(flatten([
      for github in values(var.applications) : [
        for environment in [github.plan_environment, github.apply_environment] :
        lower("repo:${github.repository}:environment:${replace(environment, ":", "%3A")}")
      ]
    ]))) == 2 * length(var.applications)
    error_message = "Each application transport identity needs its own exact Plan/Apply subject; subjects cannot be shared across applications."
  }
}

variable "foundation" {
  description = "Optional normal foundation Plan/Apply transport trust. Null preserves application-only artifact identities."
  type = object({
    repository        = string
    plan_environment  = string
    apply_environment = string
  })
  default = null

  validation {
    condition = var.foundation == null ? true : (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.foundation.repository)) &&
      alltrue([for environment in [var.foundation.plan_environment, var.foundation.apply_environment] :
        length(trimspace(environment)) > 0 && length(regexall("[*?]", environment)) == 0
      ]) &&
      length(distinct(concat(
        [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
        flatten([for github in values(var.applications) : [
          for environment in [github.plan_environment, github.apply_environment] :
          lower("repo:${github.repository}:environment:${replace(environment, ":", "%3A")}")
        ]]),
        [for environment in [var.foundation.plan_environment, var.foundation.apply_environment] :
          lower("repo:${var.foundation.repository}:environment:${replace(environment, ":", "%3A")}")
        ]
      ))) == 3 + 2 * length(var.applications)
    )
    error_message = "Foundation trust must be exact and distinct from coordinator and application Plan/Apply subjects."
  }
}

variable "operator_github" {
  description = "Optional protected operator repository/Environment for reviewed initialization and recovery. Null creates no operator identity. Approval policy is configured separately in protected workflow configuration."
  type = object({
    repository  = string
    environment = string
  })
  default = null

  validation {
    condition = var.operator_github == null ? true : (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.operator_github.repository)) &&
      length(trimspace(var.operator_github.environment)) > 0 &&
      length(regexall("[*?]", var.operator_github.environment)) == 0 &&
      !contains(concat(
        [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
        [for role in values(local.artifact_roles) : lower(role.subject)]
      ), lower("repo:${var.operator_github.repository}:environment:${replace(var.operator_github.environment, ":", "%3A")}"))
    )
    error_message = "Operator trust must be exact and separate from coordinator and Terraform execution subjects."
  }
}
