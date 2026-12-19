########################
# GITHUB OIDC VARIABLES
########################

variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
}

variable "primary_region" {
  type = string
}

variable "enable_github_oidc" {
  description = "Enable GitHub OIDC federation resources for CI/CD"
  type        = bool
  default     = false
}

variable "owner_github" {
  description = "GitHub organization or username (repo owner)"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.owner_github != null
    error_message = "'owner_github' must be set when 'enable_github_oidc' is 'true'."
  }
}

variable "repo_github" {
  description = "GitHub repository name"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.repo_github != null
    error_message = "'repo_github' must be set when 'enable_github_oidc' is 'true'."
  }
}

variable "tf_state_bucket_arn" {
  description = "ARN of the S3 bucket where the Terraform state is stored"
  type        = string
  default     = null

  validation {
    condition     = !var.enable_github_oidc || var.tf_state_bucket_arn != null
    error_message = "'tf_state_bucket_arn' must be set when 'enable_github_oidc' is 'true'."
  }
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

variable "application_deployments" {
  description = "Protected platform-owned application Plan/Apply and optional retirement identities, keyed by application."
  type = map(object({
    github = object({
      repository        = string
      plan_environment  = string
      apply_environment = string
    })

    backend = object({
      bucket_arn       = string
      state_object_arn = string
      lock_object_arn  = string
      cmk_arn          = string
    })

    protected_deployment = optional(object({
      security  = object({ environment = string, workflow_ref = string })
      release   = object({ environment = string, workflow_ref = string })
      promotion = object({ environment = string, workflow_ref = string })
      service = optional(object({
        key         = string
        cluster_arn = string
        subnet_ids  = set(string)
      }))
    }))

    retirement_environment             = optional(string)
    retirement_plan_environment        = optional(string)
    foundation_contract_parameter_name = optional(string)

    runtime_roles = optional(map(object({
      boundary_policy_json = string
      managed_policy_arns  = optional(set(string), [])
    })), {})

    broker_lambda = optional(object({
      environment_cmk_arn = string
      artifact = object({
        object_arn = string
        version_id = string
        cmk_arn    = optional(string)
      })
    }))

    broker_completion_delivery = optional(object({
      alarm_topic_arn = string
    }))

    scheduler_infrastructure = optional(object({
      schedule_keys   = set(string)
      alarm_topic_arn = string
    }))

    ecs_task_infrastructure = optional(object({
      job_keys = set(string)
    }))

    broker_infrastructure = optional(object({
      execution_ledger_cmk_arn = string
      broker_log_cmk_arn       = string
    }))
  }))

  default  = {}
  nullable = false

  validation {
    condition     = length(var.application_deployments) == 0 || var.enable_github_oidc
    error_message = "Application deployment identities require the account's GitHub OIDC provider."
  }

  validation {
    condition = (
      length(distinct([for deployment in values(var.application_deployments) :
        lower("repo:${deployment.github.repository}:environment:${replace(deployment.retirement_environment, ":", "%3A")}") if deployment.retirement_environment != null
      ])) == length([for deployment in values(var.application_deployments) : deployment if deployment.retirement_environment != null]) &&
      alltrue([for deployment in values(var.application_deployments) : deployment.retirement_environment == null ? true : (
        (lower(deployment.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
        !contains([for environment in compact(["${var.environment}-plan", var.environment_apply_github]) : lower(replace(environment, ":", "%3A"))], lower(replace(deployment.retirement_environment, ":", "%3A")))) &&
        alltrue([for other in values(var.application_deployments) :
          lower(other.github.repository) != lower(deployment.github.repository) ||
          !contains([for environment in [other.github.plan_environment, other.github.apply_environment] : lower(replace(environment, ":", "%3A"))], lower(replace(deployment.retirement_environment, ":", "%3A")))
        ])
      )])
    )
    error_message = "Each retirement Environment must be distinct from other registered application and foundation deployment subjects."
  }

  validation {
    condition = alltrue(flatten([for name, app in var.application_deployments : [
      for mode in local.protected_modes : (
        (lower(app.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
        !contains([for env in compact(["${var.environment}-plan", var.environment_apply_github]) : lower(replace(env, ":", "%3A"))], lower(replace(app.protected_deployment[mode].environment, ":", "%3A")))) &&
        alltrue([for key, other in var.application_deployments :
          key == name || lower(other.github.repository) != lower(app.github.repository) ||
          !contains([for env in compact(concat(
            [other.github.plan_environment, other.github.apply_environment, other.retirement_environment, other.retirement_plan_environment],
            other.protected_deployment == null ? [] : [for m in local.protected_modes : other.protected_deployment[m].environment]
          )) : lower(replace(env, ":", "%3A"))], lower(replace(app.protected_deployment[mode].environment, ":", "%3A")))
        ])
      )
    ] if app.protected_deployment != null]))
    error_message = "Protected jobs require distinct GitHub subjects, separate from other deployments, retirement and control roles."
  }

  # Retirement isolation requires literal foundation Environment subjects.
  # Branch-based Apply subjects use a different OIDC subject form.
  validation {
    condition = !anytrue([
      for deployment in values(var.application_deployments) : deployment.retirement_environment != null || deployment.protected_deployment != null
      ]) || alltrue([
      for value in compact([
        var.owner_github,
        var.repo_github,
        var.environment,
        var.enable_apply_role_github ? var.environment_apply_github : null,
      ]) : length(regexall("[*?]", value)) == 0
    ])
    error_message = "Protected deployments and retirement require literal foundation OIDC repository and Environment identifiers."
  }
}

variable "release_coordination" {
  description = "Optional bootstrap-owned coordination storage and identities. Null creates none; configuring infrastructure does not authorize deployment or initialize eligibility."
  type = object({
    github = object({
      repository  = string
      environment = string
    })

    administrator_role_arns      = set(string)
    access_recovery_role_arns    = optional(set(string), [])
    artifact_bucket_name         = optional(string)
    foundation_artifacts_enabled = optional(bool, false)
    broker_artifact_publishers   = optional(map(object({ repository = string, environment = string })), {})

    job_fencing = optional(object({
      github = object({
        repository              = string
        inspection_environment  = string
        fencing_environment     = string
        publication_environment = string
      })

      writer_role_arns             = set(string)
      retained_authority_role_arns = set(string)
      capture_applications         = set(string)
    }))

    job_recovery = optional(map(object({
      github = object({
        repository             = string
        inspection_environment = string
        mutation_environment   = string
      })

      cluster_arn = string
    })), {})

    job_admission_controllers = optional(map(object({
      github         = object({ repository = string, environment = string })
      gate_cmk_arn   = string
      ledger_cmk_arn = string
    })), {})

    operator_github = optional(object({
      repository  = string
      environment = string
    }))
  })

  default = null

  validation {
    condition = try(var.release_coordination.job_fencing, null) == null ? true : alltrue(flatten([
      for application, deployment in var.application_deployments : [
        for mode in ["plan", "apply", "security", "release", "promotion"] :
        contains(var.release_coordination.job_fencing.writer_role_arns, "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${local.name_prefix}-${application}-${mode}")
      ] if deployment.protected_deployment != null
    ]))
    error_message = "Fencing must cover all five ordinary roles of each protected deployment."
  }

  validation {
    condition = var.release_coordination == null ? true : length(setintersection(
      toset(concat(local.protected_subjects, [
        for deployment in values(var.application_deployments) :
        lower("repo:${deployment.github.repository}:environment:${replace(deployment.retirement_environment, ":", "%3A")}") if deployment.retirement_environment != null
      ])),
      toset([for github in concat(
        [var.release_coordination.github],
        var.release_coordination.operator_github == null ? [] : [var.release_coordination.operator_github],
        values(var.release_coordination.broker_artifact_publishers),
        [for controller in values(var.release_coordination.job_admission_controllers) : controller.github],
        flatten([for recovery in values(var.release_coordination.job_recovery) : [
          for environment in [recovery.github.inspection_environment, recovery.github.mutation_environment] :
          { repository = recovery.github.repository, environment = environment }
        ]]),
        var.release_coordination.job_fencing == null ? [] : [
          for environment in [var.release_coordination.job_fencing.github.inspection_environment, var.release_coordination.job_fencing.github.fencing_environment, var.release_coordination.job_fencing.github.publication_environment] :
          { repository = var.release_coordination.job_fencing.github.repository, environment = environment }
        ],
      ) : lower("repo:${github.repository}:environment:${replace(github.environment, ":", "%3A")}")])
    )) == 0
    error_message = "Protected deployment and retirement trust must be separate from coordinator, operator, publisher, admission, recovery and fencing subjects."
  }

  validation {
    condition = try(var.release_coordination.job_fencing, null) == null ? true : alltrue([
      for application, deployment in var.application_deployments : deployment.retirement_environment == null ? true : (
        !contains(var.release_coordination.job_fencing.writer_role_arns, "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.cloud_name}-${var.environment}-${application}-retire") &&
        contains(var.release_coordination.job_fencing.retained_authority_role_arns, "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.cloud_name}-${var.environment}-${application}-retire")
      )
    ])
    error_message = "Retirement executors must be explicitly retained authorities, separate from the quarantined writer inventory."
  }

  validation {
    condition = try(var.release_coordination.job_fencing, null) == null ? true : alltrue([
      for environment in [var.release_coordination.job_fencing.github.inspection_environment, var.release_coordination.job_fencing.github.fencing_environment, var.release_coordination.job_fencing.github.publication_environment] :
      lower(var.release_coordination.job_fencing.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
      !contains(compact([lower("${var.environment}-plan"), var.environment_apply_github == null ? null : lower(replace(var.environment_apply_github, ":", "%3A"))]), lower(replace(environment, ":", "%3A")))
    ])
    error_message = "Fencing and publication trust must remain separate from foundation execution, including when artifact transport is absent."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue(flatten([
      for recovery in values(var.release_coordination.job_recovery) : [
        for environment in [recovery.github.inspection_environment, recovery.github.mutation_environment] :
        lower(recovery.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
        !contains(compact([lower("${var.environment}-plan"), var.environment_apply_github == null ? null : lower(replace(var.environment_apply_github, ":", "%3A"))]), lower(replace(environment, ":", "%3A")))
      ]
    ]))
    error_message = "Recovery trust must remain separate from foundation execution."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue([
      for application, control in var.release_coordination.job_admission_controllers : (
        contains(keys(var.application_deployments), application) &&
        (lower(control.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
        !contains(compact([lower("${var.environment}-plan"), var.environment_apply_github == null ? null : lower(replace(var.environment_apply_github, ":", "%3A"))]), lower(replace(control.github.environment, ":", "%3A"))))
      )
    ])
    error_message = "Admission controllers require registered applications and trust separate from foundation execution."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue([
      for application, github in var.release_coordination.broker_artifact_publishers : (
        contains(keys(var.application_deployments), application) &&
        (lower(github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
        !contains(compact([lower("${var.environment}-plan"), var.environment_apply_github == null ? null : lower(replace(var.environment_apply_github, ":", "%3A"))]), lower(replace(github.environment, ":", "%3A"))))
      )
    ])
    error_message = "Broker publishers require registered applications and trust separate from foundation execution."
  }

  validation {
    condition = var.release_coordination == null ? true : (
      !var.release_coordination.foundation_artifacts_enabled || var.environment_apply_github != null
    )
    error_message = "Foundation artifact transport requires the protected foundation Apply Environment."
  }

  validation {
    condition     = var.release_coordination == null ? true : var.enable_github_oidc
    error_message = "Release coordination reuses the account OIDC provider; enable GitHub OIDC before configuring it."
  }

  validation {
    condition = var.release_coordination == null ? true : (
      lower(var.release_coordination.github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
      !contains(concat(
        [lower(replace("${var.environment}-plan", ":", "%3A"))],
        var.environment_apply_github == null ? [] : [lower(replace(var.environment_apply_github, ":", "%3A"))]
      ), lower(replace(var.release_coordination.github.environment, ":", "%3A")))
    )
    error_message = "Coordinator jobs must not reuse a foundation Terraform execution Environment subject."
  }

  validation {
    condition = var.release_coordination == null ? true : (var.release_coordination.operator_github == null ? true : (
      lower(var.release_coordination.operator_github.repository) != lower("${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}") ||
      !contains(concat(
        [lower(replace("${var.environment}-plan", ":", "%3A"))],
        var.environment_apply_github == null ? [] : [lower(replace(var.environment_apply_github, ":", "%3A"))]
      ), lower(replace(var.release_coordination.operator_github.environment, ":", "%3A")))
    ))
    error_message = "Operator jobs must not reuse a foundation Terraform execution Environment subject."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue(flatten([
      for application in keys(var.application_deployments) : [
        for mode in concat(["plan", "apply"], var.application_deployments[application].protected_deployment == null ? [] : local.protected_modes) : alltrue([
          for administrator in var.release_coordination.administrator_role_arns :
          !endswith(administrator, ":role/application-deployment/${var.cloud_name}-${var.environment}-${application}-${mode}")
        ])
      ]
    ]))
    error_message = "Application deployment roles cannot be coordination administrators."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue([
      for bucket_arn in compact(concat([var.tf_state_bucket_arn], [for deployment in values(var.application_deployments) : deployment.backend.bucket_arn])) :
      !endswith(bucket_arn, ":::${coalesce(var.release_coordination.artifact_bucket_name, "${var.cloud_name}-${var.environment}-${data.aws_caller_identity.current.account_id}-release-plans")}")
    ])
    error_message = "Release artifacts must use a dedicated bucket, separate from application and foundation state."
  }

  validation {
    condition = var.release_coordination == null ? true : alltrue(flatten([
      for administrator in var.release_coordination.administrator_role_arns : [
        for mode in ["plan", "apply"] :
        !endswith(administrator, ":role/${var.cloud_name}-${var.environment}-github-${mode}-role")
      ]
    ]))
    error_message = "Foundation Terraform execution roles cannot be coordination administrators."
  }

  validation {
    condition = var.release_coordination == null ? true : length(setintersection(
      var.release_coordination.access_recovery_role_arns,
      toset(concat(
        [for mode in ["plan", "apply", "image-publisher"] :
          "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.cloud_name}-${var.environment}-github-${mode}-role"
        ],
        flatten([for application in keys(var.application_deployments) : [
          for mode in concat(["plan", "apply", "retire", "retire-plan"], var.application_deployments[application].protected_deployment == null ? [] : local.protected_modes) :
          "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.cloud_name}-${var.environment}-${application}-${mode}"
        ]]),
        [for mode in ["retire", "retire-plan"] :
          "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/foundation-retirement/${var.cloud_name}-${var.environment}-foundation-${mode}"
        ],
      ))
    )) == 0
    error_message = "Access recovery must be separate from platform publishing, Terraform execution and retirement roles."
  }
}

variable "foundation_retirement" {
  description = "Optional approved foundation retirement scope; bootstrap adds mandatory retained-resource guards."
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
    condition = var.foundation_retirement == null ? true : alltrue([
      for env in compact([var.foundation_retirement.github_environment, var.foundation_retirement.plan_environment]) :
      !contains(local.protected_subjects, lower("repo:${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}:environment:${replace(env, ":", "%3A")}"))
    ])
    error_message = "Foundation retirement cannot share protected deployment subjects."
  }

  validation {
    condition = var.foundation_retirement == null ? true : (
      var.enable_github_oidc && var.tf_state_bucket_cmk_arn != null &&
      try(var.release_coordination.job_fencing, null) != null
    )
    error_message = "Foundation retirement requires GitHub OIDC, the backend key and explicit retained-authority registration."
  }

  validation {
    condition = var.foundation_retirement == null ? true : !contains(local.foundation_other_subjects,
    lower("repo:${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}:environment:${replace(var.foundation_retirement.github_environment, ":", "%3A")}"))
    error_message = "Foundation retirement must use a separate protected subject from application deployment/retirement and operational identities."
  }

  validation {
    condition = var.foundation_retirement == null || try(var.release_coordination.job_fencing, null) == null ? true : (
      length(setintersection(toset(concat(local.foundation_retirement_authorities, try(var.foundation_retirement.plan_environment, null) == null ? [] : [local.foundation_retirement_plan_arn])), var.release_coordination.job_fencing.writer_role_arns)) == 0 &&
      length(setsubtract(toset(concat(local.foundation_retirement_authorities, try(var.foundation_retirement.plan_environment, null) == null ? [] : [local.foundation_retirement_plan_arn])), var.release_coordination.job_fencing.retained_authority_role_arns)) == 0 &&
      length(setintersection(toset(concat(local.foundation_retirement_authorities, try(var.foundation_retirement.plan_environment, null) == null ? [] : [local.foundation_retirement_plan_arn])), var.release_coordination.administrator_role_arns)) == 0
    )
    error_message = "The foundation executor and both retirement transports must be explicitly retained, separate from writers and bootstrap administrators."
  }
}

variable "enable_access_recovery" {
  description = "Create a retained role for explicitly delegated resource-policy recovery."
  type        = bool
  default     = false
  nullable    = false
}

variable "access_recovery_trusted_role_arn_patterns" {
  description = "Same-account Identity Center role patterns allowed to assume the recovery role."
  type        = set(string)
  default     = []
  nullable    = false
}
