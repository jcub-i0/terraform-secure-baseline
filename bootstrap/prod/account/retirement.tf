locals {
  # Derive bootstrap identity/resource scope before workload resources exist.
  # These are protection patterns, not grants to everything sharing a prefix.
  foundation_retirement_plan_arn = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/foundation-retirement/${local.name_prefix}-foundation-retire-plan"
  foundation_retirement_authorities = [
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/foundation-retirement/${local.name_prefix}-foundation-retire",
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${local.name_prefix}-foundation-retirement-upload",
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${local.name_prefix}-foundation-retirement-download",
  ]
  retirement_existing_subjects = [for github in concat(
    flatten([for app in values(var.application_deployments) : [
      for environment in compact([app.github.plan_environment, app.github.apply_environment, app.retirement_environment]) :
      { repository = app.github.repository, environment = environment }
    ]]),
    var.enable_access_recovery ? [
      "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${local.name_prefix}-access-recovery",
    ] : [],
    var.release_coordination == null ? [] : concat(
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
    ),
  ) : lower("repo:${github.repository}:environment:${replace(github.environment, ":", "%3A")}")]

  foundation_other_subjects = concat(local.retirement_existing_subjects, [for app in values(var.application_deployments) : lower("repo:${app.github.repository}:environment:${replace(app.retirement_plan_environment, ":", "%3A")}") if app.retirement_plan_environment != null])

  foundation_retirement_protected = concat(
    [for alias in ["state-cmk", "release-coordination", "release-artifacts"] :
      "arn:${data.aws_partition.current.partition}:kms:${var.primary_region}:${data.aws_caller_identity.current.account_id}:alias/${local.name_prefix}/${alias}"
    ],
    [for path in ["application-deployment", "application-runtime", "release-artifacts", "release-coordination", "release-operator", "job-admission", "job-recovery", "job-fencing"] :
      "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${path}/*"
    ],
    [for path in ["application-deployment", "application-runtime", "release-artifacts", "release-coordination", "release-operator", "job-admission", "job-recovery", "job-fencing"] :
      "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/${path}/*"
    ],
    flatten([for application, deployment in var.application_deployments : [
      deployment.backend.bucket_arn, "${deployment.backend.bucket_arn}/*",
      "arn:${data.aws_partition.current.partition}:kms:${var.primary_region}:${data.aws_caller_identity.current.account_id}:alias/${local.name_prefix}-${application}/application-state",
      "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${local.name_prefix}-${application}-*",
      "arn:${data.aws_partition.current.partition}:dynamodb:${var.primary_region}:${data.aws_caller_identity.current.account_id}:table/${local.name_prefix}-${application}-job-execution-ledger",
      "arn:${data.aws_partition.current.partition}:sqs:${var.primary_region}:${data.aws_caller_identity.current.account_id}:${local.name_prefix}-${application}-*",
      "arn:${data.aws_partition.current.partition}:lambda:${var.primary_region}:${data.aws_caller_identity.current.account_id}:function:${local.name_prefix}-${application}-*",
    ]]),
    var.enable_access_recovery ? [
      "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${local.name_prefix}-access-recovery",
    ] : [],
    var.release_coordination == null ? [] : concat(
      tolist(var.release_coordination.administrator_role_arns),
      var.release_coordination.job_fencing == null ? [] : tolist(var.release_coordination.job_fencing.retained_authority_role_arns),
      [
        "arn:${data.aws_partition.current.partition}:dynamodb:${var.primary_region}:${data.aws_caller_identity.current.account_id}:table/${local.name_prefix}-release-coordination",
        "arn:${data.aws_partition.current.partition}:s3:::${coalesce(var.release_coordination.artifact_bucket_name, "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-release-plans")}",
        "arn:${data.aws_partition.current.partition}:s3:::${coalesce(var.release_coordination.artifact_bucket_name, "${local.name_prefix}-${data.aws_caller_identity.current.account_id}-release-plans")}/*",
      ],
    ),
  )
  lifecycle_plan_subjects = concat(
    [for app in values(var.application_deployments) : lower("repo:${app.github.repository}:environment:${replace(app.retirement_plan_environment, ":", "%3A")}") if app.retirement_plan_environment != null],
    try(var.foundation_retirement.plan_environment, null) == null ? [] : [lower("repo:${var.owner_github}/${var.repo_github}:environment:${replace(var.foundation_retirement.plan_environment, ":", "%3A")}")],
  )
  lifecycle_other_subjects = concat(
    local.retirement_existing_subjects,
    [for environment in compact(["${var.environment}-plan", var.environment_apply_github, try(var.foundation_retirement.github_environment, null)]) : lower("repo:${coalesce(var.owner_github, "unset")}/${coalesce(var.repo_github, "unset")}:environment:${replace(environment, ":", "%3A")}")],
    flatten([for app in values(var.application_deployments) : [for environment in compact([app.github.plan_environment, app.github.apply_environment, app.retirement_environment]) : lower("repo:${app.github.repository}:environment:${replace(environment, ":", "%3A")}")]]),
    var.release_coordination == null ? [] : [lower("repo:${var.release_coordination.github.repository}:environment:${replace(var.release_coordination.github.environment, ":", "%3A")}")],
  )
  lifecycle_application_authorities = flatten([for application, app in var.application_deployments : [
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/application-deployment/${local.name_prefix}-${application}-retire-plan",
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${local.name_prefix}-${application}-retirement-upload",
    "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/release-artifacts/${local.name_prefix}-${application}-retirement-download",
  ] if app.retirement_plan_environment != null])
}
