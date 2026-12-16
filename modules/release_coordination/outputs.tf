output "coordination" {
  description = "Bootstrap-owned references for separately protected coordinator jobs; these values do not approve a publication or release."
  value = {
    table_name                         = aws_dynamodb_table.coordination.name
    table_arn                          = aws_dynamodb_table.coordination.arn
    cmk_arn                            = aws_kms_key.coordination.arn
    coordinator_role_arn               = aws_iam_role.coordinator.arn
    foundation_contract_parameter_name = var.foundation_contract_parameter_name
    foundation_contract_parameter_arn  = local.parameter_arn
    access_recovery_role_arns          = var.access_recovery_role_arns
  }
}

output "artifacts" {
  description = "Protected plan-bundle storage and exact transport identities; manifests must bind object VersionId and digest independently."
  value = {
    bucket_name = aws_s3_bucket.artifacts.bucket
    bucket_arn  = aws_s3_bucket.artifacts.arn
    cmk_arn     = aws_kms_key.artifacts.arn

    foundation = var.foundation == null ? null : {
      key_prefix        = "foundation-plans/"
      upload_role_arn   = aws_iam_role.artifact_transport["foundation/upload"].arn
      download_role_arn = aws_iam_role.artifact_transport["foundation/download"].arn
    }

    applications = {
      for application in keys(var.applications) : application => {
        key_prefix        = "plans/${application}/"
        upload_role_arn   = aws_iam_role.artifact_transport["${application}-upload"].arn
        download_role_arn = aws_iam_role.artifact_transport["${application}-download"].arn
      }
    }
  }
}

output "operator" {
  description = "Optional protected operator identity and retained evidence prefix; GitHub approval configuration is managed separately."
  value = var.operator_github == null ? null : {
    role_arn            = aws_iam_role.operator[0].arn
    github              = var.operator_github
    evidence_key_prefix = local.operator_evidence_prefix
  }
}

output "broker_artifacts" {
  description = "Candidate publisher references and protected promotion status; these outputs grant no release approval."
  value = {
    for application, publisher in local.broker_publishers : application => {
      bucket             = aws_s3_bucket.artifacts.bucket
      cmk_arn            = aws_kms_key.artifacts.arn
      key_prefix         = "broker-artifacts/${application}/"
      publisher_role_arn = aws_iam_role.broker_publisher[application].arn
      github             = var.broker_artifacts[application].github
      approved_package   = var.broker_artifacts[application].approved_package
    }
  }
}

output "job_admission_controllers" {
  description = "Protected controller and read-only inspection references. These outputs initialize no records and authorize no runtime activation."
  value = {
    for application, controller in local.job_controllers : application => {
      role_arn            = aws_iam_role.job_admission[application].arn
      github              = var.job_admission_controllers[application].github
      inspection_role_arn = local.coordinator_role_arn
      gate_table_arn      = controller.gate_arn
      ledger_table_arn    = controller.ledger_arn
      gate_pk             = controller.gate_pk
      accounting_pk       = controller.accounting_pk
      evidence_key_prefix = "job-admission-evidence/${application}/"
    }
  }
}

output "job_recovery" {
  description = "Protected recovery identities and evidence prefix; no initialization, launch or admission authority."
  value = {
    for application, recovery in var.job_recovery : application => {
      inspection_role_arn = aws_iam_role.job_recovery["${application}/inspect"].arn
      mutation_role_arn   = aws_iam_role.job_recovery["${application}/mutate"].arn
      github              = recovery.github
      cluster_arn         = recovery.cluster_arn
      evidence_key_prefix = "job-recovery-evidence/${application}/"
    } if contains(keys(local.job_controllers), application)
  }
}

output "job_fencing" {
  description = "Protected fencing identities, registered scope and evidence storage. These references establish no effective fence."
  value = var.job_fencing == null ? null : {
    roles                        = { for mode, role in aws_iam_role.job_fencing : mode => role.arn }
    github                       = var.job_fencing.github
    writer_role_arns             = var.job_fencing.writer_role_arns
    retained_authority_role_arns = var.job_fencing.retained_authority_role_arns
    evidence_key_prefix          = "job-fencing-evidence/${var.environment}/"
    capture = { for application in keys(local.evidence_captures) : application => {
      bucket     = aws_s3_bucket.artifacts.bucket
      kms_key_id = aws_kms_key.artifacts.arn
      prefix     = "job-recovery-evidence/${application}/captures/"
    } }
  }
}

output "foundation_retirement_artifacts" {
  description = "Optional isolated retirement plan transport; callers must bind exact versions and obtain lifecycle approval separately."
  value = var.foundation_retirement == null ? null : {
    bucket_name       = aws_s3_bucket.artifacts.bucket
    bucket_arn        = aws_s3_bucket.artifacts.arn
    cmk_arn           = aws_kms_key.artifacts.arn
    key_prefix        = "foundation-retirement-plans/"
    upload_role_arn   = aws_iam_role.artifact_transport["foundation-retirement/upload"].arn
    download_role_arn = aws_iam_role.artifact_transport["foundation-retirement/download"].arn
  }
}

output "application_retirement_artifacts" {
  description = "Isolated per-application retirement transports; exact plan versions still require lifecycle approval."
  value = { for application in keys(var.application_retirement) : application => {
    bucket_name       = aws_s3_bucket.artifacts.bucket
    cmk_arn           = aws_kms_key.artifacts.arn
    key_prefix        = "application-retirement-plans/${application}/"
    upload_role_arn   = aws_iam_role.artifact_transport["application-retirement/${application}/upload"].arn
    download_role_arn = aws_iam_role.artifact_transport["application-retirement/${application}/download"].arn
  } }

  precondition {
    condition = (
      length(distinct(local.retirement_transport_subjects)) == length(local.retirement_transport_subjects) &&
      length(setintersection(toset(local.retirement_transport_subjects), toset(concat(
        local.nonretirement_subjects,
        [for role in values(local.foundation_retirement_artifact_roles) : lower(role.subject)],
      )))) == 0
    )
    error_message = "Application retirement subjects must be separate from other application and foundation authorities."
  }

}
