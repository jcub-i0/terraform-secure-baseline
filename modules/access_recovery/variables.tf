variable "name_prefix" {
  description = "Prefix used to name the retained recovery role."
  type        = string
}

variable "environment" {
  description = "Environment associated with the recovery role."
  type        = string
}

variable "trusted_identity_center_role_arn_patterns" {
  description = "Same-account Identity Center role patterns; only the generated suffix may be wildcarded."
  type        = set(string)
  nullable    = false

  validation {
    condition = length(var.trusted_identity_center_role_arn_patterns) > 0 && alltrue([
      for arn in var.trusted_identity_center_role_arn_patterns : can(regex(
        "^arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/aws-reserved/sso[.]amazonaws[.]com/([a-z0-9-]+/)?AWSReservedSSO_[A-Za-z0-9+=,.@_-]+_[*]$",
        arn
      ))
    ])

    error_message = "Trust must identify a same-account Identity Center permission-set role, with a wildcard only for its generated suffix."
  }
}