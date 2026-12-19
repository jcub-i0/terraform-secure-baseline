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
  description = "Exact protected administrative IAM roles in this account, including the account-bootstrap applier. These roles administer storage and may reconcile records; use access_recovery_role_arns for policy-only recovery."
  type        = set(string)
  nullable    = false

  validation {
    condition = length(var.administrator_role_arns) > 0 && alltrue([
      for arn in var.administrator_role_arns :
      can(regex("^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/[A-Za-z0-9+=,.@_/-]+$", arn)) && !contains(concat(local.controller_role_arns, local.job_controller_arns, local.job_recovery_arns, local.broker_publisher_arns, flatten([for artifact in values(var.broker_artifacts) : tolist(artifact.deployment_role_arns)]), [for role in values(local.artifact_roles) : role.arn]), arn)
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
  description = "Dedicated protected release-artifact bucket, separate from all Terraform backends."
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

variable "broker_artifacts" {
  description = "Optional protected broker publishers and promoted package readers, keyed by registered application. Publishing alone grants no deployment approval."
  type = map(object({
    github               = object({ repository = string, environment = string })
    protected_deployment = optional(bool, false)
    deployment_role_arns = set(string)
    approved_package     = optional(object({ key = string, version_id = string }))
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([for application, artifact in var.broker_artifacts : (
      contains(keys(var.applications), application) &&
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", artifact.github.repository)) &&
      length(trimspace(artifact.github.environment)) > 0 && length(regexall("[*?]", artifact.github.environment)) == 0 &&
      !contains(concat(
        [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
        [for role in values(local.artifact_roles) : lower(role.subject)],
        var.operator_github == null ? [] : [lower("repo:${var.operator_github.repository}:environment:${replace(var.operator_github.environment, ":", "%3A")}")]
      ), lower("repo:${artifact.github.repository}:environment:${replace(artifact.github.environment, ":", "%3A")}")) &&
      length(setsubtract(toset([
        for mode in ["plan", artifact.protected_deployment ? "security" : "apply"] : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.name_prefix}-${application}-${mode}"
      ]), artifact.deployment_role_arns)) == 0 &&
      length(setsubtract(artifact.deployment_role_arns, toset([
        for mode in ["plan", artifact.protected_deployment ? "security" : "apply", "retire", "retire-plan"] : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.name_prefix}-${application}-${mode}"
      ]))) == 0 &&
      (artifact.approved_package == null ? true : (
        startswith(artifact.approved_package.key, "broker-artifacts/${application}/") &&
        endswith(artifact.approved_package.key, "/broker.zip") &&
        length(regexall("[*?]", artifact.approved_package.key)) == 0 &&
        length(trimspace(artifact.approved_package.version_id)) > 0 && artifact.approved_package.version_id != "null"
      ))
    )]) && length(distinct([for artifact in values(var.broker_artifacts) : lower("repo:${artifact.github.repository}:environment:${replace(artifact.github.environment, ":", "%3A")}")])) == length(var.broker_artifacts)
    error_message = "Broker publishers require registered applications, distinct exact trust, application-specific Plan and Apply (or protected Security) readers with optional retirement readers, and an optional exact version under their broker prefix."
  }
}

variable "job_admission_controllers" {
  description = "Optional protected admission controllers keyed by registered application. Keys come from approved foundation references; configuring a role initializes no records."
  type = map(object({
    github         = object({ repository = string, environment = string })
    gate_cmk_arn   = string
    ledger_cmk_arn = string
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([for application, control in var.job_admission_controllers : (
      contains(keys(var.applications), application) &&
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", control.github.repository)) &&
      length(trimspace(control.github.environment)) > 0 && length(regexall("[*?]", control.github.environment)) == 0 &&
      !contains(concat(
        [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
        [for role in values(local.artifact_roles) : lower(role.subject)],
        [for role in values(local.broker_publishers) : lower(role.subject)],
        var.operator_github == null ? [] : [lower("repo:${var.operator_github.repository}:environment:${replace(var.operator_github.environment, ":", "%3A")}")]
      ), lower("repo:${control.github.repository}:environment:${replace(control.github.environment, ":", "%3A")}")) &&
      alltrue([for key in [control.gate_cmk_arn, control.ledger_cmk_arn] :
        startswith(key, "arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/") &&
        length(regexall("[*?]", key)) == 0
      ])
    )]) && length(distinct([for control in values(var.job_admission_controllers) : lower("repo:${control.github.repository}:environment:${replace(control.github.environment, ":", "%3A")}")])) == length(var.job_admission_controllers)
    error_message = "Admission controllers require registered applications, distinct exact trust, and same-account/Region key ARNs."
  }
}

variable "job_recovery" {
  description = "Optional per-application recovery inspection/mutation identities. Requires the registered admission controller; creates no records or runtime activation."
  type = map(object({
    github = object({
      repository             = string
      inspection_environment = string
      mutation_environment   = string
    })
    cluster_arn = string
  }))
  default  = {}
  nullable = false

  validation {
    condition = alltrue([for application, recovery in var.job_recovery : (
      contains(keys(var.job_admission_controllers), application) &&
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", recovery.github.repository)) &&
      can(regex("^arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:cluster/[^*?$]+$", recovery.cluster_arn)) &&
      alltrue([for environment in [recovery.github.inspection_environment, recovery.github.mutation_environment] : (
        length(trimspace(environment)) > 0 && length(regexall("[*?$]", environment)) == 0 &&
        !contains(concat(
          [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
          [for role in values(local.artifact_roles) : lower(role.subject)],
          [for role in values(local.broker_publishers) : lower(role.subject)],
          [for role in values(local.job_controllers) : lower(role.subject)],
          var.operator_github == null ? [] : [lower("repo:${var.operator_github.repository}:environment:${replace(var.operator_github.environment, ":", "%3A")}")]
        ), lower("repo:${recovery.github.repository}:environment:${replace(environment, ":", "%3A")}"))
      )])
      )]) && length(distinct(flatten([for recovery in values(var.job_recovery) : [
        for environment in [recovery.github.inspection_environment, recovery.github.mutation_environment] :
        lower("repo:${recovery.github.repository}:environment:${replace(environment, ":", "%3A")}")
    ]]))) == 2 * length(var.job_recovery)
    error_message = "Recovery requires a registered admission scope, an exact same-account/Region cluster, and distinct inspection/mutation trust separate from every other execution identity."
  }
}

variable "job_fencing" {
  description = "Optional protected writer quarantine and source publication. Writer inventory and approval evidence are registered separately; no fence is installed by Terraform."
  type = object({
    github = object({
      repository              = string
      inspection_environment  = string
      fencing_environment     = string
      publication_environment = string
    })
    writer_role_arns             = set(string)
    retained_authority_role_arns = set(string)
    capture_applications         = set(string)
  })
  default = null

  validation {
    condition = var.job_fencing == null ? true : (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.job_fencing.github.repository)) &&
      length(var.job_fencing.writer_role_arns) > 0 &&
      length(setintersection(var.administrator_role_arns, toset(concat([for mode in ["inspect", "fence", "publish"] : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/job-fencing/${var.name_prefix}-job-fencing-${mode}"], [for application in var.job_fencing.capture_applications : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-${application}-job-broker-execution"])))) == 0 &&
      length(var.job_fencing.retained_authority_role_arns) > 0 &&
      length(setintersection(var.job_fencing.writer_role_arns, setunion(var.administrator_role_arns, var.job_fencing.retained_authority_role_arns, toset([for mode in ["inspect", "fence", "publish"] : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/job-fencing/${var.name_prefix}-job-fencing-${mode}"])))) == 0 &&
      alltrue([for arn in setunion(var.job_fencing.writer_role_arns, var.job_fencing.retained_authority_role_arns) :
        can(regex("^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/[A-Za-z0-9+=,.@_/-]+$", arn))
      ]) &&
      alltrue([for application in var.job_fencing.capture_applications : contains(keys(var.job_recovery), application)]) &&
      length(distinct([for environment in [var.job_fencing.github.inspection_environment, var.job_fencing.github.fencing_environment, var.job_fencing.github.publication_environment] : lower(replace(environment, ":", "%3A"))])) == 3 &&
      alltrue([for environment in [var.job_fencing.github.inspection_environment, var.job_fencing.github.fencing_environment, var.job_fencing.github.publication_environment] :
        length(trimspace(environment)) > 0 && length(regexall("[*?$]", environment)) == 0 &&
        !contains(concat(
          [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
          [for v in values(local.artifact_roles) : lower(v.subject)],
          [for v in values(local.broker_publishers) : lower(v.subject)],
          [for v in values(local.job_controllers) : lower(v.subject)],
          [for v in values(local.job_recovery_roles) : lower(v.subject)],
          var.operator_github == null ? [] : [lower("repo:${var.operator_github.repository}:environment:${replace(var.operator_github.environment, ":", "%3A")}")]
        ), lower("repo:${var.job_fencing.github.repository}:environment:${replace(environment, ":", "%3A")}"))
      ])
    )
    error_message = "Fencing requires exact same-account writers, separate retained authorities, registered capture applications and three distinct protected OIDC subjects."
  }
}

variable "foundation_retirement" {
  description = "Optional exact protected foundation retirement Environment. Separate transport survives quarantine of normal Plan uploaders."
  type        = object({ repository = string, environment = string, plan_environment = optional(string) })
  default     = null

  validation {
    condition = try(var.foundation_retirement.plan_environment, null) == null ? true : (
      length(trimspace(var.foundation_retirement.plan_environment)) > 0 && length(regexall("[*?$]", var.foundation_retirement.plan_environment)) == 0 &&
      !contains(concat(local.nonretirement_subjects, [lower("repo:${var.foundation_retirement.repository}:environment:${replace(var.foundation_retirement.environment, ":", "%3A")}")]), lower("repo:${var.foundation_retirement.repository}:environment:${replace(var.foundation_retirement.plan_environment, ":", "%3A")}"))
    )
    error_message = "Foundation retirement Plan transport must use a separate exact protected subject."
  }

  validation {
    condition = var.foundation_retirement == null ? true : (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.foundation_retirement.repository)) &&
      length(trimspace(var.foundation_retirement.environment)) > 0 &&
      length(regexall("[*?$]", var.foundation_retirement.environment)) == 0 &&
      !contains(concat(
        [lower("repo:${var.github.repository}:environment:${replace(var.github.environment, ":", "%3A")}")],
        [for role in values(merge(local.application_artifact_roles, local.foundation_artifact_roles)) : lower(role.subject)],
      ), lower("repo:${var.foundation_retirement.repository}:environment:${replace(var.foundation_retirement.environment, ":", "%3A")}"))
    )
    error_message = "Retirement transport requires exact trust separate from ordinary deployment and coordinator subjects."
  }
}

variable "application_retirement" {
  description = "Optional application retirement Plan/execution transport trust; reuses registered repositories and isolated prefixes."
  type        = map(object({ plan_environment = string, execution_environment = string }))
  default     = {}
  nullable    = false

  validation {
    condition = alltrue([for application, policy in var.application_retirement :
      contains(keys(var.applications), application) &&
      alltrue([for environment in values(policy) : length(trimspace(environment)) > 0 && length(regexall("[*?$]", environment)) == 0]) &&
      lower(replace(policy.plan_environment, ":", "%3A")) != lower(replace(policy.execution_environment, ":", "%3A"))
    ])
    error_message = "Retirement transports require a registered application and distinct exact Plan/execution Environments."
  }
}

variable "access_recovery_role_arns" {
  description = "Optional exact same-account roles for key, bucket and table policy repair; separate from administrators and operational identities."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for arn in var.access_recovery_role_arns :
      can(regex("^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/[A-Za-z0-9+=,.@_/-]+$", arn))
    ])
    error_message = "Access recovery requires exact same-account IAM role ARNs, without wildcards or session ARNs."
  }

  validation {
    condition = length(setintersection(var.access_recovery_role_arns, toset(concat(
      local.record_principals,
      local.artifact_readers,
      local.artifact_writers,
      flatten([for artifact in values(var.broker_artifacts) : tolist(artifact.deployment_role_arns)]),
    )))) == 0
    error_message = "Access recovery roles must be separate from administrators, controllers, transports, publishers and other registered operational identities."
  }

  validation {
    condition = var.job_fencing == null ? true : (
      length(setintersection(var.access_recovery_role_arns, var.job_fencing.writer_role_arns)) == 0 &&
      length(setsubtract(var.access_recovery_role_arns, var.job_fencing.retained_authority_role_arns)) == 0
    )
    error_message = "When fencing is configured, every access recovery role must be a retained authority and must not be a writer."
  }
}