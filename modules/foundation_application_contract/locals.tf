locals {
  parameter_name = "/${var.cloud_name}/${var.environment}/contracts/foundation/v1"

  # Assemble only this typed projection. Do not merge arbitrary foundation outputs.
  contract_value = jsonencode(merge({
    schema_version      = 1
    environment         = var.environment
    account_id          = data.aws_caller_identity.current.account_id
    region              = data.aws_region.current.region
    foundation_revision = var.foundation_revision
    network             = var.foundation.network
    database            = var.foundation.database
    ecs                 = var.foundation.ecs
    ecr_repositories = {
      for key, repository in var.foundation.ecr_repositories :
      key => merge(repository, { owner = "foundation" })
    }
    security            = var.foundation.security
    logging             = var.foundation.logging
    monitoring          = var.foundation.monitoring
    job_admission_gates = var.foundation.job_admission_gates
    capabilities = {
      database_staging_run_state_eligible = false
      database_dedicated_to_application   = false
    }
    }, length(var.foundation.application_job_keys) == 0 ? {} : {
    # Optional v1 field; preserve existing payload bytes when no keys are selected.
    application_job_keys = var.foundation.application_job_keys
  }))

  # Terraform length() counts characters, not UTF-8 bytes. Base64 encodes every
  # three bytes as four ASCII characters; subtract its trailing padding bytes.
  contract_base64 = base64encode(local.contract_value)
  contract_bytes  = length(local.contract_base64) * 3 / 4 - length(regexall("=", local.contract_base64))
}
