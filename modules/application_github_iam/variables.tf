variable "name_prefix" {
  description = "Unique application/environment prefix for deployment roles and policies."
  type        = string
}

variable "environment" {
  description = "Environment identifier for resource tags."
  type        = string
}

variable "oidc_provider_arn" {
  description = "Existing account-owned GitHub OIDC provider; this module does not create one."
  type        = string
  nullable    = false

  validation {
    condition     = var.oidc_provider_arn == "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"
    error_message = "Use the existing GitHub OIDC provider in this account and partition."
  }
}

variable "github" {
  description = "Protected platform repository's exact OIDC repository segment (including immutable IDs if used), and distinct protected GitHub Environments."
  type = object({
    repository        = string
    plan_environment  = string
    apply_environment = string
  })
  nullable = false

  validation {
    condition = (
      can(regex("^[^/:*?\\s]+/[^/:*?\\s]+$", var.github.repository)) &&
      length(trimspace(var.github.plan_environment)) > 0 &&
      length(trimspace(var.github.apply_environment)) > 0 &&
      length(regexall("[*?]", var.github.plan_environment)) == 0 &&
      length(regexall("[*?]", var.github.apply_environment)) == 0 &&
      lower(replace(var.github.plan_environment, ":", "%3A")) != lower(replace(var.github.apply_environment, ":", "%3A"))
    )
    error_message = "Trust requires one exact repository and distinct, nonempty Plan/Apply Environments; wildcards are not allowed."
  }
}

variable "backend" {
  description = "The dedicated application_state_backend module's iam_resources output; backend and deployment roles must use the same account and region."
  type = object({
    bucket_arn       = string
    state_object_arn = string
    lock_object_arn  = string
    cmk_arn          = string
  })
  nullable = false

  validation {
    condition = (
      can(regex("^arn:${data.aws_partition.current.partition}:s3:::[^/:*?]+$", var.backend.bucket_arn)) &&
      var.backend.state_object_arn == "${var.backend.bucket_arn}/application.tfstate" &&
      var.backend.lock_object_arn == "${var.backend.bucket_arn}/application.tfstate.tflock" &&
      can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", var.backend.cmk_arn))
    )
    error_message = "Backend grants require one exact bucket, application.tfstate and its lock, and one regional CMK in this account."
  }
}

variable "broker_infrastructure" {
  description = "Optional protected broker infrastructure scope, using name_prefix for resource names. The ledger and log CMKs must be independently approved; null preserves backend-only permissions."
  type = object({
    execution_ledger_cmk_arn = string
    broker_log_cmk_arn       = string
  })
  default = null

  validation {
    condition = var.broker_infrastructure == null ? true : (
      can(regex("^[A-Za-z0-9_-]+$", var.name_prefix)) &&
      alltrue([
        for arn in [var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn] : (
          can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", arn)) &&
          arn != var.backend.cmk_arn
        )
      ])
    )
    error_message = "Broker infrastructure requires a literal resource-name prefix and exact regional ledger/log CMKs in this account, distinct from the backend CMK."
  }
}

variable "runtime_roles" {
  description = "Account-approved runtime roles keyed by exact module-generated role name. Ceiling JSON is protected bootstrap configuration, not application-supplied policy. Empty preserves existing deployment permissions."
  type = map(object({
    boundary_policy_json = string
    managed_policy_arns  = optional(set(string), [])
  }))
  default  = {}
  nullable = false

  validation {
    condition = length(var.runtime_roles) == 0 ? true : (
      var.broker_infrastructure != null &&
      can(regex("^[A-Za-z0-9_-]+$", var.name_prefix)) &&
      alltrue([
        for name in keys(var.runtime_roles) : (
          name == "${var.name_prefix}-job-broker-execution" ||
          can(regex("^${var.name_prefix}-[A-Za-z0-9_-]+-(ecs-execution|ecs-task|launcher|scheduler-execution)$", name))
        )
      ])
    )
    error_message = "Runtime authority requires broker infrastructure scope and exact role names from this application's workload, broker, launcher or Scheduler modules."
  }

  validation {
    condition = alltrue(flatten([
      for role in values(var.runtime_roles) : [
        for arn in role.managed_policy_arns :
        can(regex("^arn:${data.aws_partition.current.partition}:iam::(${data.aws_caller_identity.current.account_id}|aws):policy/[A-Za-z0-9+=,.@_/-]+$", arn))
      ]
    ]))
    error_message = "Managed-policy attachments require exact approved AWS-managed or same-account policy ARNs without wildcards."
  }
}

variable "broker_lambda" {
  description = "Optional protected broker Lambda deployment scope. The artifact is read-only and pinned to an approved S3 object version; publishing remains separate."
  type = object({
    environment_cmk_arn = string
    artifact = object({
      object_arn = string
      version_id = string
      cmk_arn    = optional(string)
    })
  })
  default = null

  validation {
    condition = var.broker_lambda == null ? true : (
      var.broker_infrastructure != null &&
      contains(keys(var.runtime_roles), "${var.name_prefix}-job-broker-execution") &&
      can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", var.broker_lambda.environment_cmk_arn)) &&
      var.broker_lambda.environment_cmk_arn != var.backend.cmk_arn &&
      can(regex("^arn:${data.aws_partition.current.partition}:s3:::[^/:*?]+/[^*?]+$", var.broker_lambda.artifact.object_arn)) &&
      !startswith(var.broker_lambda.artifact.object_arn, "${var.backend.bucket_arn}/") &&
      length(trimspace(var.broker_lambda.artifact.version_id)) > 0 &&
      var.broker_lambda.artifact.version_id != "null" &&
      (var.broker_lambda.artifact.cmk_arn == null ? true : (
        can(regex("^arn:${data.aws_partition.current.partition}:kms:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:key/[A-Za-z0-9-]+$", var.broker_lambda.artifact.cmk_arn)) &&
        var.broker_lambda.artifact.cmk_arn != var.backend.cmk_arn
      ))
    )
    error_message = "Lambda scope requires the approved broker role, exact regional CMKs distinct from the backend key, and a version-pinned artifact outside the state bucket."
  }
}

variable "broker_completion_delivery" {
  description = "Optional completion-rule and broker failure-alarm deployment scope. Supply the approved regional SNS topic; null adds no delivery permissions."
  type = object({
    alarm_topic_arn = string
  })
  default = null

  validation {
    condition = var.broker_completion_delivery == null ? true : (
      var.broker_infrastructure != null &&
      can(regex("^arn:${data.aws_partition.current.partition}:sns:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:[^:*?\\s]+$", var.broker_completion_delivery.alarm_topic_arn))
    )
    error_message = "Completion delivery requires broker infrastructure scope and one exact SNS topic in this account and region."
  }
}

variable "scheduler_infrastructure" {
  description = "Optional deployment scope for approved schedules, their delivery-failure queues and alarms. Keys must match registered Scheduler execution roles; null adds no permissions."
  type = object({
    schedule_keys   = set(string)
    alarm_topic_arn = string
  })
  default = null

  validation {
    condition = var.scheduler_infrastructure == null ? true : try(
      var.broker_infrastructure != null &&
      length(var.scheduler_infrastructure.schedule_keys) > 0 &&
      alltrue([
        for key in var.scheduler_infrastructure.schedule_keys :
        can(regex("^[A-Za-z0-9_-]+$", key)) &&
        contains(keys(var.runtime_roles), "${var.name_prefix}-${key}-scheduler-execution")
      ]) &&
      can(regex("^arn:${data.aws_partition.current.partition}:sns:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:[^:*?\\s]+$", var.scheduler_infrastructure.alarm_topic_arn)),
      false
    )
    error_message = "Scheduler scope requires broker infrastructure, nonempty exact schedule keys with registered execution roles, and one exact SNS topic in this account and region."
  }
}

variable "ecs_task_infrastructure" {
  description = "Optional deployment scope for approved job task families and log groups. Each job requires registered ECS execution and task roles; null adds no permissions."
  type = object({
    job_keys = set(string)
  })
  default = null

  validation {
    condition = var.ecs_task_infrastructure == null ? true : try(
      var.broker_infrastructure != null &&
      length(var.ecs_task_infrastructure.job_keys) > 0 &&
      alltrue([
        for key in var.ecs_task_infrastructure.job_keys :
        can(regex("^[A-Za-z0-9_-]+$", key)) &&
        contains(keys(var.runtime_roles), "${var.name_prefix}-${key}-ecs-execution") &&
        contains(keys(var.runtime_roles), "${var.name_prefix}-${key}-ecs-task")
      ]),
      false
    )
    error_message = "Task deployment requires broker infrastructure and nonempty exact job keys with registered ECS execution and task roles."
  }
}

variable "foundation_contract_parameter_name" {
  description = "Exact foundation contract parameter name readable by Application Plan; null grants no SSM access."
  type        = string
  default     = null

  validation {
    condition = var.foundation_contract_parameter_name == null ? true : can(regex(
      "^/[A-Za-z0-9_./-]+/contracts/foundation/v1$",
      var.foundation_contract_parameter_name
    ))
    error_message = "Use one literal schema-v1 foundation parameter path, without wildcards, IAM policy variables, labels, or version selectors."
  }
}

variable "evidence_capture" {
  description = "Optional protected broker evidence destination. The account-owned artifact key and bucket must grant this broker capture-only access."
  type        = object({ bucket = string, kms_key_id = string, prefix = string })
  default     = null

  validation {
    condition = var.evidence_capture == null ? true : (
      can(regex("^job-recovery-evidence/[A-Za-z0-9_-]+/captures/$", var.evidence_capture.prefix)) &&
      length(regexall("[*?/$:]", var.evidence_capture.bucket)) == 0 &&
      can(regex("^arn:[^:]+:kms:[^:]+:[0-9]{12}:key/[^*?$]+$", var.evidence_capture.kms_key_id))
    )
    error_message = "Evidence capture requires a concrete bucket, KMS key ARN and application-specific captures prefix."
  }
}

variable "retirement_environment" {
  description = "Optional distinct protected GitHub Environment for application retirement execution. Null creates no retirement identity."
  type        = string
  default     = null

  validation {
    condition = var.retirement_environment == null ? true : (
      length(trimspace(var.retirement_environment)) > 0 &&
      length(regexall("[*?$]", var.retirement_environment)) == 0 &&
      !contains([for environment in [var.github.plan_environment, var.github.apply_environment] : lower(replace(environment, ":", "%3A"))], lower(replace(var.retirement_environment, ":", "%3A")))
    )
    error_message = "Retirement requires an exact protected Environment separate from Plan and Apply."
  }
}

variable "retirement_plan_environment" {
  description = "Optional separate protected retirement Plan Environment; requires the retirement executor."
  type        = string
  default     = null
  validation {
    condition = var.retirement_plan_environment == null ? true : (
      var.retirement_environment != null && length(trimspace(var.retirement_plan_environment)) > 0 &&
      length(regexall("[*?$]", var.retirement_plan_environment)) == 0 &&
      !contains([for value in compact([var.github.plan_environment, var.github.apply_environment, var.retirement_environment]) : lower(replace(value, ":", "%3A"))], lower(replace(var.retirement_plan_environment, ":", "%3A")))
    )
    error_message = "Retirement planning requires a separate exact Environment and a configured executor."
  }
}

variable "protected_deployment" {
  description = "Opt into separate Security, Release and Promotion jobs. Pin each reusable workflow to a commit in the protected repository. Service promotion is optional."
  type = object({
    security  = object({ environment = string, workflow_ref = string })
    release   = object({ environment = string, workflow_ref = string })
    promotion = object({ environment = string, workflow_ref = string })
    service = optional(object({
      key         = string
      cluster_arn = string
      subnet_ids  = set(string)
    }))
  })
  default = null

  validation {
    condition = var.protected_deployment == null ? true : try(
      alltrue([for job in [var.protected_deployment.security, var.protected_deployment.release, var.protected_deployment.promotion] : (
        can(regex("^[A-Za-z0-9_.:-]+$", job.environment)) &&
        startswith(job.workflow_ref, "${replace(var.github.repository, "/@[0-9]+/", "")}/.github/workflows/") &&
        can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\\.github/workflows/[A-Za-z0-9_.-]+\\.ya?ml@[0-9a-f]{40}$", job.workflow_ref))
      )]) &&
      length(distinct([for name in compact([
        var.github.plan_environment, var.github.apply_environment, var.retirement_environment, var.retirement_plan_environment,
        var.protected_deployment.security.environment, var.protected_deployment.release.environment, var.protected_deployment.promotion.environment
      ]) : lower(replace(name, ":", "%3A"))])) == 5 + (var.retirement_environment == null ? 0 : 1) + (var.retirement_plan_environment == null ? 0 : 1),
      false
    )
    error_message = "Use distinct protected Environments and exact same-repository reusable workflow references ending in @<40 lowercase hex characters>."
  }

  validation {
    condition = var.protected_deployment == null ? true : try(
      length(var.ecs_task_infrastructure.job_keys) > 0 &&
      alltrue([for key in var.ecs_task_infrastructure.job_keys :
        length(var.runtime_roles["${var.name_prefix}-${key}-launcher"].managed_policy_arns) == 0
      ]) &&
      (var.protected_deployment.service == null ? true : (
        can(regex("^[A-Za-z0-9_-]+$", var.protected_deployment.service.key)) &&
        !contains(var.ecs_task_infrastructure.job_keys, var.protected_deployment.service.key) &&
        !startswith(var.protected_deployment.service.key, "job-") &&
        alltrue([for suffix in ["ecs-execution", "ecs-task"] :
          contains(keys(var.runtime_roles), "${var.name_prefix}-${var.protected_deployment.service.key}-${suffix}")
        ]) &&
        can(regex("^arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:cluster/[A-Za-z0-9_-]+$", var.protected_deployment.service.cluster_arn)) &&
        length(var.protected_deployment.service.subnet_ids) > 0 &&
        alltrue([for id in var.protected_deployment.service.subnet_ids : can(regex("^subnet-([a-f0-9]{8}|[a-f0-9]{17})$", id))])
      )), false
    )
    error_message = "Register a launcher without managed attachments for each job. A service requires its own non-job family, ECS role pair, exact local cluster ARN and approved subnet IDs."
  }
}
