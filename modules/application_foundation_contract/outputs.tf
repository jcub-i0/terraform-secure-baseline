output "foundation" {
  description = "Reviewed shared foundation references. Published metadata does not prove connectivity, permissions, or live health."
  value       = local.foundation

  precondition {
    condition     = length(local.contract_errors) == 0
    error_message = "Invalid foundation contract: ${join("; ", local.contract_errors)}."
  }
}

output "ecr_repositories" {
  description = "Only the explicitly requested foundation-owned repository entries. This is not field-level access control."
  value       = local.selected_repositories

  precondition {
    condition     = length(local.contract_errors) == 0
    error_message = "Invalid foundation contract: ${join("; ", local.contract_errors)}."
  }
}

output "job_infrastructure" {
  description = "Selected application ID, admission gate, and four dedicated job keys; null when jobs are not selected."
  value       = local.job_infrastructure

  precondition {
    condition     = length(local.contract_errors) == 0
    error_message = "Invalid foundation contract: ${join("; ", local.contract_errors)}."
  }
}

output "publication" {
  description = "Observed publication metadata and Terraform string digest. Independent raw-byte approval, eligibility, and pre-Apply coordination remain required."
  value = {
    name                   = data.aws_ssm_parameter.foundation.name
    arn                    = data.aws_ssm_parameter.foundation.arn
    version                = data.aws_ssm_parameter.foundation.version
    schema_version         = try(local.document.schema_version, null)
    foundation_revision    = try(local.document.foundation_revision, null)
    terraform_value_sha256 = try(sha256(data.aws_ssm_parameter.foundation.insecure_value), null)
  }

  precondition {
    condition     = length(local.contract_errors) == 0
    error_message = "Invalid foundation contract: ${join("; ", local.contract_errors)}."
  }
}
