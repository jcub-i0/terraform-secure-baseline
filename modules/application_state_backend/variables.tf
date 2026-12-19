variable "name_prefix" {
  description = "Application/environment prefix for the backend key alias and tags."
  type        = string
}

variable "environment" {
  type = string
}

variable "bucket_name" {
  description = "Globally unique bucket name dedicated to this application/environment."
  type        = string
}

variable "access" {
  description = "Exact platform-administered roles; include the bootstrap writer in administrator_role_arns."
  type = object({
    plan_role_arn             = string
    apply_role_arn            = string
    administrator_role_arns   = set(string)
    access_recovery_role_arns = optional(set(string), [])
    release_role_arn          = optional(string)
    retirement_role_arn       = optional(string)
    retirement_plan_role_arn  = optional(string)
  })
  nullable = false

  validation {
    condition = var.access.release_role_arn == null ? true : (
      var.access.release_role_arn == "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${var.name_prefix}-release"
    )
    error_message = "Only the protected Release role for this application may be added as a release writer."
  }

  validation {
    condition = alltrue([
      for arn in concat(
        [var.access.plan_role_arn, var.access.apply_role_arn],
        [for arn in [var.access.release_role_arn, var.access.retirement_role_arn, var.access.retirement_plan_role_arn] : arn if arn != null],
        tolist(var.access.administrator_role_arns),
        tolist(var.access.access_recovery_role_arns)
        ) : can(regex(
          "^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/[A-Za-z0-9+=,.@_/-]+$",
          arn
      ))
    ])
    error_message = "Backend access requires exact IAM role ARNs in this account and partition; wildcard and session ARNs are not allowed."
  }

  validation {
    condition = (
      length(var.access.administrator_role_arns) > 0 &&
      length(distinct(compact([var.access.plan_role_arn, var.access.apply_role_arn, var.access.release_role_arn, var.access.retirement_role_arn, var.access.retirement_plan_role_arn]))) == length(compact([var.access.plan_role_arn, var.access.apply_role_arn, var.access.release_role_arn, var.access.retirement_role_arn, var.access.retirement_plan_role_arn])) &&
      length(setintersection(
        var.access.administrator_role_arns,
        toset(compact([var.access.plan_role_arn, var.access.apply_role_arn, var.access.release_role_arn, var.access.retirement_role_arn, var.access.retirement_plan_role_arn]))
      )) == 0 &&
      length(setintersection(
        var.access.access_recovery_role_arns,
        setunion(var.access.administrator_role_arns, toset(compact([
          var.access.plan_role_arn, var.access.apply_role_arn,
          var.access.release_role_arn, var.access.retirement_role_arn, var.access.retirement_plan_role_arn
        ])))
      )) == 0
    )
    error_message = "Plan, Apply, optional Release and optional retirement must be distinct roles, with at least one separate platform administrator; recovery roles must be separate from all of them."
  }
}