locals {
  name_prefix = "${var.cloud_name}-${var.environment}"
}

# GLOBAL RESOURCES
data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

module "platform_github_iam" {
  source = "../../../modules/platform_github_iam"
  count  = var.enable_github_oidc ? 1 : 0

  cloud_name   = var.cloud_name
  environment  = var.environment
  owner_github = var.owner_github
  repo_github  = var.repo_github
  name_prefix  = local.name_prefix

  tf_state_bucket_arn     = var.tf_state_bucket_arn
  tf_state_bucket_cmk_arn = var.tf_state_bucket_cmk_arn

  primary_region           = var.primary_region
  account_id               = data.aws_caller_identity.current.account_id
  enable_apply_role_github = var.enable_apply_role_github
  branches_apply_github    = var.branches_apply_github
  environment_apply_github = var.environment_apply_github

  enable_image_publisher_role_github = var.enable_image_publisher_role_github
  branches_image_publisher_github    = var.branches_image_publisher_github

  foundation_retirement = var.foundation_retirement == null ? null : merge(var.foundation_retirement, {
    protected_resource_arns = setunion(var.foundation_retirement.protected_resource_arns, toset(local.foundation_retirement_protected))
    retained_key_arns = setunion(var.foundation_retirement.retained_key_arns, toset(compact(concat(
      [var.tf_state_bucket_cmk_arn],
      [for deployment in values(var.application_deployments) : deployment.backend.cmk_arn],
      var.release_coordination == null ? [] : [module.release_coordination[0].coordination.cmk_arn, module.release_coordination[0].artifacts.cmk_arn],
    ))))
  })

  lambda_cmk_arn          = var.lambda_cmk_arn
  secrets_manager_cmk_arn = var.secrets_manager_cmk_arn
}

module "application_github_iam" {
  source   = "../../../modules/application_github_iam"
  for_each = var.enable_github_oidc ? var.application_deployments : {}

  name_prefix                        = "${local.name_prefix}-${each.key}"
  environment                        = var.environment
  oidc_provider_arn                  = try(module.platform_github_iam[0].oidc_provider_arn, null)
  github                             = each.value.github
  protected_deployment               = each.value.protected_deployment
  retirement_environment             = each.value.retirement_environment
  retirement_plan_environment        = each.value.retirement_plan_environment
  backend                            = each.value.backend
  broker_infrastructure              = each.value.broker_infrastructure
  evidence_capture                   = try(module.release_coordination[0].job_fencing.capture[each.key], null)
  runtime_roles                      = each.value.runtime_roles
  broker_lambda                      = each.value.broker_lambda
  broker_completion_delivery         = each.value.broker_completion_delivery
  scheduler_infrastructure           = each.value.scheduler_infrastructure
  ecs_task_infrastructure            = each.value.ecs_task_infrastructure
  foundation_contract_parameter_name = each.value.foundation_contract_parameter_name
}

locals {
  protected_modes = ["security", "release", "promotion"]
  protected_subjects = flatten([for app in values(var.application_deployments) : [
    for mode in local.protected_modes :
    lower("repo:${app.github.repository}:environment:${replace(app.protected_deployment[mode].environment, ":", "%3A")}")
  ] if app.protected_deployment != null])
  broker_reader_modes = { for application, app in var.application_deployments : application => compact([
    "plan", app.protected_deployment == null ? "apply" : "security",
    app.retirement_environment == null ? null : "retire",
    app.retirement_plan_environment == null ? null : "retire-plan"
  ]) }
}

# Bootstrap retains coordination infrastructure across foundation/application retirement.
module "release_coordination" {
  source = "../../../modules/release_coordination"
  count  = var.release_coordination == null || !var.enable_github_oidc ? 0 : 1

  name_prefix       = local.name_prefix
  environment       = var.environment
  oidc_provider_arn = try(module.platform_github_iam[0].oidc_provider_arn, null)

  foundation = var.release_coordination.foundation_artifacts_enabled && var.environment_apply_github != null ? {
    repository        = "${var.owner_github}/${var.repo_github}"
    plan_environment  = "${var.environment}-plan"
    apply_environment = var.environment_apply_github
  } : null

  broker_artifacts = {
    for application, github in var.release_coordination.broker_artifact_publishers : application => {
      github               = github
      protected_deployment = try(var.application_deployments[application].protected_deployment, null) != null
      deployment_role_arns = toset([
        for mode in lookup(local.broker_reader_modes, application, []) : "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${local.name_prefix}-${application}-${mode}"
      ])
      approved_package = try(var.application_deployments[application].broker_lambda, null) == null ? null : {
        key        = trimprefix(var.application_deployments[application].broker_lambda.artifact.object_arn, "arn:${data.aws_partition.current.partition}:s3:::${coalesce(var.release_coordination.artifact_bucket_name, "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-release-plans")}/")
        version_id = var.application_deployments[application].broker_lambda.artifact.version_id
      }
    }
  }

  foundation_retirement = var.foundation_retirement == null ? null : {
    repository       = "${var.owner_github}/${var.repo_github}"
    environment      = var.foundation_retirement.github_environment
    plan_environment = var.foundation_retirement.plan_environment
  }

  application_retirement = { for application, deployment in var.application_deployments : application => {
    plan_environment      = deployment.retirement_plan_environment
    execution_environment = deployment.retirement_environment
  } if deployment.retirement_plan_environment != null && deployment.retirement_environment != null }

  job_fencing                        = var.release_coordination.job_fencing
  job_recovery                       = var.release_coordination.job_recovery
  job_admission_controllers          = var.release_coordination.job_admission_controllers
  operator_github                    = var.release_coordination.operator_github
  github                             = var.release_coordination.github
  administrator_role_arns            = var.release_coordination.administrator_role_arns
  access_recovery_role_arns          = var.release_coordination.access_recovery_role_arns
  foundation_contract_parameter_name = "/${var.cloud_name}/${var.environment}/contracts/foundation/v1"

  artifact_bucket_name = coalesce(
    var.release_coordination.artifact_bucket_name,
    "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-release-plans"
  )

  applications = {
    for application, deployment in var.application_deployments : application => deployment.github
  }
}

# Retained human recovery identity, independent of GitHub OIDC
module "access_recovery" {
  source = "../../../modules/access_recovery"
  count  = var.enable_access_recovery ? 1 : 0

  name_prefix = local.name_prefix
  environment = var.environment

  access_recovery_trusted_role_arn_patterns = var.access_recovery_trusted_role_arn_patterns
}