data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  table_name            = "${var.name_prefix}-release-coordination"
  table_arn             = "arn:${data.aws_partition.current.partition}:dynamodb:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:table/${local.table_name}"
  account_arn           = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"
  coordinator_role_name = "${var.name_prefix}-release-coordinator"
  # Derive this ARN so key/table policies do not create a role-policy-key cycle.
  coordinator_role_arn     = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-coordination/${local.coordinator_role_name}"
  operator_role_name       = "${var.name_prefix}-release-operator"
  operator_role_arn        = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-coordination/${local.operator_role_name}"
  operator_role_arns       = var.operator_github == null ? [] : [local.operator_role_arn]
  controller_role_arns     = concat([local.coordinator_role_arn], local.operator_role_arns)
  operator_evidence_prefix = "operator-evidence/"
  parameter_arn            = "arn:${data.aws_partition.current.partition}:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter${var.foundation_contract_parameter_name}"
  dynamodb_service         = "dynamodb.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"
  administrators           = sort(tolist(var.administrator_role_arns))
  record_principals        = sort(concat(local.administrators, local.controller_role_arns))
  artifact_bucket_arn      = "arn:${data.aws_partition.current.partition}:s3:::${var.artifact_bucket_name}"
  application_artifact_roles = merge({}, [
    for application, github in var.applications : {
      for mode in ["upload", "download"] : "${application}-${mode}" => {
        application = application
        mode        = mode
        name        = "${var.name_prefix}-${application}-plan-${mode}"
        arn         = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${var.name_prefix}-${application}-plan-${mode}"
        prefix_arn  = "${local.artifact_bucket_arn}/plans/${application}/*"
        subject     = "repo:${github.repository}:environment:${replace(mode == "upload" ? github.plan_environment : github.apply_environment, ":", "%3A")}"
      }
    }
  ]...)
  # Slash keys cannot collide with application IDs; existing application addresses stay unchanged.
  foundation_artifact_roles = var.foundation == null ? {} : {
    for mode in ["upload", "download"] : "foundation/${mode}" => {
      application = null
      mode        = mode
      name        = "${var.name_prefix}-foundation-release-${mode}"
      arn         = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${var.name_prefix}-foundation-release-${mode}"
      prefix_arn  = "${local.artifact_bucket_arn}/foundation-plans/*"
      subject     = "repo:${var.foundation.repository}:environment:${replace(mode == "upload" ? var.foundation.plan_environment : var.foundation.apply_environment, ":", "%3A")}"
    }
  }
  artifact_roles      = merge(local.application_artifact_roles, local.foundation_artifact_roles)
  artifact_writers    = sort(concat(local.operator_role_arns, local.broker_publisher_arns, [for role in values(local.artifact_roles) : role.arn if role.mode == "upload"]))
  artifact_readers    = sort(concat(local.controller_role_arns, local.broker_publisher_arns, keys(local.broker_package_readers), [for role in values(local.artifact_roles) : role.arn if role.mode == "download"]))
  artifact_principals = sort(distinct(concat(local.administrators, local.artifact_writers, local.artifact_readers)))
  broker_publishers = {
    for application, artifact in var.broker_artifacts : application => {
      name       = "${var.name_prefix}-${application}-broker-publisher"
      arn        = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${var.name_prefix}-${application}-broker-publisher"
      prefix_arn = "${local.artifact_bucket_arn}/broker-artifacts/${application}/*"
      subject    = "repo:${artifact.github.repository}:environment:${replace(artifact.github.environment, ":", "%3A")}"
    }
  }
  broker_publisher_arns = [for publisher in values(local.broker_publishers) : publisher.arn]
  broker_package_readers = merge({}, [for application, artifact in var.broker_artifacts : {
    for role in artifact.deployment_role_arns : role => {
      object_arn = "${local.artifact_bucket_arn}/${artifact.approved_package.key}"
      version_id = artifact.approved_package.version_id
    } if artifact.approved_package != null
  }]...)
  s3_service = "s3.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"
  tags = {
    Name        = local.table_name
    Environment = var.environment
    Terraform   = "true"
  }
}
