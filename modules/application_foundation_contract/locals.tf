locals {
  document = try(jsondecode(data.aws_ssm_parameter.foundation.insecure_value), null)

  # Project reviewed fields explicitly. Preserve AZ keys and do not return an
  # arbitrary decoded document to application resources.
  foundation = try({
    account_id  = local.document.account_id
    region      = local.document.region
    environment = local.document.environment
    network = {
      vpc_id = local.document.network.vpc_id
      compute_private_subnet_ids_by_az = {
        for az, id in local.document.network.compute_private_subnet_ids_by_az : az => id
      }
      ingress_public_subnet_ids_by_az = {
        for az, id in local.document.network.ingress_public_subnet_ids_by_az : az => id
      }
      endpoint_security_group_id = local.document.network.endpoint_security_group_id
      s3_prefix_list_id          = local.document.network.s3_prefix_list_id
      effective_egress_mode      = local.document.network.effective_egress_mode
    }
    database = {
      identifier        = local.document.database.identifier
      arn               = local.document.database.arn
      address           = local.document.database.address
      port              = local.document.database.port
      database_name     = local.document.database.database_name
      security_group_id = local.document.database.security_group_id
      engine            = local.document.database.engine
      engine_version    = local.document.database.engine_version
    }
    ecs = {
      cluster_name                          = local.document.ecs.cluster_name
      cluster_arn                           = local.document.ecs.cluster_arn
      guardduty_runtime_monitoring_expected = local.document.ecs.guardduty_runtime_monitoring_expected
      guardduty_agent_ecr_repository_arn    = local.document.ecs.guardduty_agent_ecr_repository_arn
    }
    security = {
      logs_kms_key_arn    = local.document.security.logs_kms_key_arn
      secrets_kms_key_arn = local.document.security.secrets_kms_key_arn
      lambda_kms_key_arn  = local.document.security.lambda_kms_key_arn
    }
    logging = {
      cloudwatch_retention_days = local.document.logging.cloudwatch_retention_days
    }
    monitoring = {
      alarm_topic_arn = local.document.monitoring.alarm_topic_arn
    }
    capabilities = {
      database_staging_run_state_eligible = local.document.capabilities.database_staging_run_state_eligible
      database_dedicated_to_application   = local.document.capabilities.database_dedicated_to_application
    }
  }, null)

  repositories = try({
    for key, repository in local.document.ecr_repositories : key => {
      name           = repository.name
      arn            = repository.arn
      repository_url = repository.repository_url
      owner          = repository.owner
    }
  }, null)
  admission_gates = try({
    for application, gate in local.document.job_admission_gates : application => {
      table_arn = gate.table_arn
      cmk_arn   = gate.cmk_arn
    }
  }, null)
  application_job_keys = try({
    for application, keys in lookup(local.document, "application_job_keys", {}) : application => {
      request_queue_cmk_arn    = keys.request_queue_cmk_arn
      completion_queue_cmk_arn = keys.completion_queue_cmk_arn
      execution_ledger_cmk_arn = keys.execution_ledger_cmk_arn
      logs_cmk_arn             = keys.logs_cmk_arn
    }
  }, null)

  # Comparing JSON structures rejects unknown fields, missing fields and wrong
  # container shapes. This re-encoding is ONLY a schema check, never the digest.
  projected_document = try(merge(local.foundation, {
    schema_version      = 1
    foundation_revision = local.document.foundation_revision
    ecr_repositories    = local.repositories
    job_admission_gates = local.admission_gates
    }, contains(keys(local.document), "application_job_keys") ? {
    application_job_keys = local.application_job_keys
  } : {}), null)

  # Keep tuples here: values()/tomap() can coerce mixed primitive types before
  # validation. Expand one inventory level with concat instead of flatten, so
  # malformed list-valued fields remain lists and fail the string check.
  # Only the GuardDuty agent ARN may be null, handled separately.
  required_strings = try(concat(
    [local.document.account_id, local.document.region, local.document.environment, local.document.foundation_revision],
    [for key in ["vpc_id", "endpoint_security_group_id", "s3_prefix_list_id", "effective_egress_mode"] : local.foundation.network[key]],
    [for az, id in local.foundation.network.compute_private_subnet_ids_by_az : id],
    [for az, id in local.foundation.network.ingress_public_subnet_ids_by_az : id],
    [for key in ["identifier", "arn", "address", "database_name", "security_group_id", "engine", "engine_version"] : local.foundation.database[key]],
    [local.foundation.ecs.cluster_name, local.foundation.ecs.cluster_arn],
    [for key, arn in local.foundation.security : arn],
    [local.foundation.monitoring.alarm_topic_arn],
    concat([], [for key, repository in local.repositories : [for field, value in repository : value]]...),
    concat([], [for application, gate in local.admission_gates : [for field, value in gate : value]]...),
    concat([], [for application, keys in local.application_job_keys : [for field, value in keys : value]]...)
  ), [])

  schema_valid = try(
    local.document != null && local.foundation != null &&
    local.repositories != null && local.admission_gates != null && local.application_job_keys != null &&
    jsonencode(local.document) == jsonencode(local.projected_document) &&
    alltrue([for value in local.required_strings : try(value == tostring(value) && trimspace(value) != "", false)]) &&
    alltrue([for value in [local.foundation.database.port, local.foundation.logging.cloudwatch_retention_days] : value != null && value == tonumber(value)]) &&
    (local.foundation.ecs.guardduty_runtime_monitoring_expected == true || local.foundation.ecs.guardduty_runtime_monitoring_expected == false),
    false
  )

  target_valid = try(
    local.document.account_id == var.account_id &&
    local.document.region == var.primary_region &&
    local.document.environment == var.environment &&
    local.document.foundation_revision == var.expected_publication.foundation_revision,
    false
  )

  # Foundation resource references stay in the intended account and Region.
  # GuardDuty's AWS-owned repository is the explicit cross-account exception.
  arn_namespace    = "arn:${data.aws_partition.current.partition}"
  regional_account = "${var.primary_region}:${var.account_id}"
  scoped_arns = try(concat(
    [
      { arn = local.foundation.database.arn, prefix = "${local.arn_namespace}:rds:${local.regional_account}:db:" },
      { arn = local.foundation.ecs.cluster_arn, prefix = "${local.arn_namespace}:ecs:${local.regional_account}:cluster/" },
      { arn = local.foundation.monitoring.alarm_topic_arn, prefix = "${local.arn_namespace}:sns:${local.regional_account}:" }
    ],
    [for field, arn in local.foundation.security : { arn = arn, prefix = "${local.arn_namespace}:kms:${local.regional_account}:key/" }],
    [for key, repository in local.repositories : { arn = repository.arn, prefix = "${local.arn_namespace}:ecr:${local.regional_account}:repository/" }],
    flatten([for application, gate in local.admission_gates : [
      { arn = gate.table_arn, prefix = "${local.arn_namespace}:dynamodb:${local.regional_account}:table/" },
      { arn = gate.cmk_arn, prefix = "${local.arn_namespace}:kms:${local.regional_account}:key/" }
    ]]),
    flatten([for application, keys in local.application_job_keys : [
      for field, arn in keys : { arn = arn, prefix = "${local.arn_namespace}:kms:${local.regional_account}:key/" }
    ]])
  ), [])
  references_valid = try(
    alltrue([for item in local.scoped_arns :
      startswith(item.arn, item.prefix) && length(item.arn) > length(item.prefix) &&
      length(regexall("[?*$]", item.arn)) == 0
    ]) &&
    alltrue([for key, repository in local.repositories : repository.owner == "foundation"]),
    false
  )

  guardduty_valid = try(
    local.foundation.ecs.guardduty_runtime_monitoring_expected == true
    ? can(regex("^${local.arn_namespace}:ecr:${var.primary_region}:[0-9]{12}:repository/aws-guardduty-agent-fargate$", local.foundation.ecs.guardduty_agent_ecr_repository_arn))
    : local.foundation.ecs.guardduty_agent_ecr_repository_arn == null,
    false
  )
  capabilities_valid = try(
    local.foundation.capabilities.database_staging_run_state_eligible == false &&
    local.foundation.capabilities.database_dedicated_to_application == false,
    false
  )

  selected_repositories = try({ for key in var.ecr_repository_keys : key => local.repositories[key] }, null)
  job_infrastructure = var.job_application_id == null ? null : try({
    application_id = var.job_application_id
    admission_gate = local.admission_gates[var.job_application_id]
    keys           = local.application_job_keys[var.job_application_id]
  }, null)

  contract_errors = compact([
    local.schema_valid ? "" : "unsupported or malformed schema-v1 document (including unknown fields)",
    local.target_valid ? "" : "account, Region, environment, or foundation revision mismatch",
    local.references_valid ? "" : "foundation references must have exact account/Region scopes and foundation-owned repositories",
    local.guardduty_valid ? "" : "GuardDuty participation requires its exact regional agent repository; disabled participation requires null",
    local.capabilities_valid ? "" : "database lifecycle eligibility is unsupported by this reader version",
    local.selected_repositories != null ? "" : "a requested ECR repository is missing",
    (var.job_application_id == null || local.job_infrastructure != null) ? "" : "the selected application requires its admission gate and all four job keys"
  ])
}
