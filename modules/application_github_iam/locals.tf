locals {
  deployment_environments = {
    plan  = var.github.plan_environment
    apply = var.github.apply_environment
  }

  # Apply keeps its existing address and becomes the infrastructure writer.
  # No existing GitHub subject gains a specialist role.
  split_deployment = var.protected_deployment != null
  protected_jobs = local.split_deployment ? {
    security  = var.protected_deployment.security
    release   = var.protected_deployment.release
    promotion = var.protected_deployment.promotion
  } : {}
  release_service = try(var.protected_deployment.service, null)
  service_family  = local.release_service == null ? null : "arn:${data.aws_partition.current.partition}:ecs:${local.regional_account}:task-definition/${var.name_prefix}-${local.release_service.key}:*"
  service_arn     = local.release_service == null ? null : "${replace(local.release_service.cluster_arn, ":cluster/", ":service/")}/${var.name_prefix}-${local.release_service.key}"

  # The same protected IAM resources keep their addresses when their grants move.
  security_writer = local.split_deployment ? aws_iam_role.protected["security"].name : aws_iam_role.deployment["apply"].name

  # Keys remain known during planning even when policy ARNs are not yet known.
  retirement_policy_arns = var.retirement_environment == null ? {} : merge(
    { deployment = aws_iam_policy.deployment["apply"].arn },
    local.runtime_enabled ? {
      runtime_iam          = aws_iam_policy.runtime_iam["apply"].arn
      runtime_policy_reads = aws_iam_policy.runtime_policy_reads[0].arn
    } : {},
    { for group in keys(local.runtime_role_groups) : "runtime_roles/${group}" => aws_iam_policy.runtime_role_management[group].arn },
    var.broker_lambda == null ? {} : { broker_lambda = aws_iam_policy.broker_lambda["apply"].arn },
    var.broker_completion_delivery == null ? {} : { completion = aws_iam_policy.broker_completion_delivery["apply"].arn },
    var.scheduler_infrastructure == null ? {} : { scheduler = aws_iam_policy.scheduler_infrastructure["apply"].arn },
    var.ecs_task_infrastructure == null ? {} : { ecs_task = aws_iam_policy.ecs_task_infrastructure["apply"].arn },
  )

  retirement_plan_policy_arns = var.retirement_plan_environment == null ? {} : merge(
    { deployment = aws_iam_policy.deployment["plan"].arn },
    local.runtime_enabled ? {
      runtime_iam          = aws_iam_policy.runtime_iam["plan"].arn
      runtime_policy_reads = aws_iam_policy.runtime_policy_reads[0].arn
    } : {},
    var.broker_lambda == null ? {} : { broker_lambda = aws_iam_policy.broker_lambda["plan"].arn },
    var.broker_completion_delivery == null ? {} : { completion = aws_iam_policy.broker_completion_delivery["plan"].arn },
    var.scheduler_infrastructure == null ? {} : { scheduler = aws_iam_policy.scheduler_infrastructure["plan"].arn },
    var.ecs_task_infrastructure == null ? {} : { ecs_task = aws_iam_policy.ecs_task_infrastructure["plan"].arn },
  )
  tags = {
    Name        = var.name_prefix
    Environment = var.environment
    Terraform   = "true"
  }

  # Derive exact ARNs from ecs_job_broker's naming convention so account-bootstrap
  # can define permissions before the broker resources exist. Both modules must use
  # the same name_prefix; keep these resource names aligned with the broker module.
  regional_account = "${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}"
  broker_queue_arns = [
    for suffix in [
      "job-broker-requests",
      "job-broker-processing-dlq",
      "job-broker-completion",
      "job-completion-processing-dlq",
      "job-completion-delivery-dlq",
    ] : "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-${suffix}"
  ]
  broker_ledger_arn    = "arn:${data.aws_partition.current.partition}:dynamodb:${local.regional_account}:table/${var.name_prefix}-job-execution-ledger"
  broker_log_group_arn = "arn:${data.aws_partition.current.partition}:logs:${local.regional_account}:log-group:/aws/lambda/${var.name_prefix}-job-broker"

  broker_function_arn = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:function:${var.name_prefix}-job-broker"
  broker_mapping_arn  = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:event-source-mapping:*"

  # Approved runtime-role authority.
  runtime_enabled = length(var.runtime_roles) > 0
  runtime_role_arns = {
    for name in keys(var.runtime_roles) :
    name => "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${name}"
  }
  runtime_launcher_role_arns = [
    for name, arn in local.runtime_role_arns : arn if endswith(name, "-launcher")
  ]

  # Derive these exact ARNs so bootstrap does not need application-state outputs.
  runtime_boundary_arns = {
    for name in keys(var.runtime_roles) :
    name => "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${name}-boundary"
  }
  runtime_pass_services = {
    for name in keys(var.runtime_roles) : name => (
      name == "${var.name_prefix}-job-broker-execution" ? "lambda.amazonaws.com" :
      endswith(name, "-scheduler-execution") ? "scheduler.amazonaws.com" :
      endswith(name, "-ecs-execution") || endswith(name, "-ecs-task") ? "ecs-tasks.amazonaws.com" : null
    )
  }

  # Keep exact role/boundary conditions in bounded groups instead of widening IAM
  # resources when a single managed policy would exceed AWS's size limit.
  runtime_role_groups = { for index, names in chunklist(sort(keys(var.runtime_roles)), 4) : tostring(index) => names }

  application_key_arns = var.broker_infrastructure == null ? [] : distinct(compact(concat(
    [var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn],
    var.broker_lambda == null ? [] : [var.broker_lambda.environment_cmk_arn, var.broker_lambda.artifact.cmk_arn],
  )))

  # Use the broker module's exact names without reading application-owned state.
  broker_completion_rule_arn  = "arn:${data.aws_partition.current.partition}:events:${local.regional_account}:rule/${var.name_prefix}-job-broker-completion"
  broker_completion_queue_arn = "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-broker-completion"
  broker_alarm_arns = [
    for suffix in [
      "broker-processing-dlq-messages",
      "job-completion-processing-dlq-messages",
      "job-completion-delivery-dlq-messages",
      "job-completion-dlq-delivery-failed",
      "job-launch-rejected",
      "job-recovery-attention",
      "job-task-failure",
      "job-broker-fault",
      "job-broker-errors",
      "job-broker-throttles",
      "job-requests-queue-age",
      "job-completion-queue-age",
    ] : "arn:${data.aws_partition.current.partition}:cloudwatch:${local.regional_account}:alarm:${var.name_prefix}-${suffix}"
  ]

  # Match ecs_job_scheduler names without depending on application-owned state.
  scheduler_keys       = var.scheduler_infrastructure == null ? toset([]) : var.scheduler_infrastructure.schedule_keys
  scheduler_group_name = "${var.name_prefix}-job-schedules"
  scheduler_group_arn  = "arn:${data.aws_partition.current.partition}:scheduler:${local.regional_account}:schedule-group/${local.scheduler_group_name}"
  scheduler_schedule_arns = [
    for key in sort(local.scheduler_keys) :
    "arn:${data.aws_partition.current.partition}:scheduler:${local.regional_account}:schedule/${local.scheduler_group_name}/${var.name_prefix}-${key}"
  ]
  scheduler_dlq_arns = [
    for key in sort(local.scheduler_keys) :
    "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-${key}-scheduler-dlq"
  ]
  scheduler_alarm_arns = [
    for key in sort(local.scheduler_keys) :
    "arn:${data.aws_partition.current.partition}:cloudwatch:${local.regional_account}:alarm:${var.name_prefix}-${key}-scheduler-dlq-messages"
  ]

  # Match ecs_task names so bootstrap can authorize deployment before the
  # application resources exist, without consuming application-owned state.
  ecs_task_keys = var.ecs_task_infrastructure == null ? toset([]) : var.ecs_task_infrastructure.job_keys
  ecs_task_definition_arns = [
    for key in sort(local.ecs_task_keys) :
    "arn:${data.aws_partition.current.partition}:ecs:${local.regional_account}:task-definition/${var.name_prefix}-job-${key}:*"
  ]
  ecs_task_log_group_arns = [
    for key in sort(local.ecs_task_keys) :
    "arn:${data.aws_partition.current.partition}:logs:${local.regional_account}:log-group:/aws/ecs/${var.name_prefix}/jobs/${key}"
  ]
  deployment_boundary_enabled = local.runtime_enabled || var.broker_completion_delivery != null || var.scheduler_infrastructure != null || var.ecs_task_infrastructure != null

  # The protected API service and its family are Plan-only additions.
  application_configuration_resources = distinct(concat([
    # Compact broker namespaces only in this ceiling. Exact grants still
    # select individual queues and the one broker log group; the log pattern
    # covers both ARN forms and can also match names with a broker suffix.
    "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-*",
    local.broker_ledger_arn, "${local.broker_log_group_arn}*",
    ], var.broker_completion_delivery == null ? [] : [local.broker_completion_rule_arn],
    var.broker_completion_delivery == null && var.scheduler_infrastructure == null ? [] : [
      "arn:${data.aws_partition.current.partition}:cloudwatch:${local.regional_account}:alarm:${var.name_prefix}-*",
      ], var.scheduler_infrastructure == null ? [] : [
      local.scheduler_group_arn,
      "arn:${data.aws_partition.current.partition}:scheduler:${local.regional_account}:schedule/${local.scheduler_group_name}/${var.name_prefix}-*",
      "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-*-scheduler-dlq",
      ], local.runtime_enabled ? concat([
        "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:role/${var.name_prefix}-*",
        "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:policy/application-runtime/${var.name_prefix}-*-boundary",
    ], flatten([for role in values(var.runtime_roles) : tolist(role.managed_policy_arns)])) : [],
    var.broker_lambda == null ? [] : [local.broker_function_arn],
    var.ecs_task_infrastructure == null ? [] : [
      "arn:${data.aws_partition.current.partition}:ecs:${local.regional_account}:task-definition/${var.name_prefix}-job-*:*",
      "arn:${data.aws_partition.current.partition}:logs:${local.regional_account}:log-group:/aws/ecs/${var.name_prefix}/jobs/*",
    ],
  ))

  # Compact only the ceiling; exact account-owned grants keep explicit actions.
  # Apply-only families include reads and writes, so Plan uses the read map only.
  # Matching additional/future actions still need an independently approved grant.
  # sqs:*Queue also matches PurgeQueue, which remains explicitly denied.
  deployment_boundary_action_groups = {
    for mode in keys(local.deployment_environments) : mode => merge({
      "sqs:GetQueueAttributes"              = "sqs:GetQueue*"
      "sqs:GetQueueUrl"                     = "sqs:GetQueue*"
      "dynamodb:DescribeTable"              = "dynamodb:Describe*"
      "dynamodb:DescribeTimeToLive"         = "dynamodb:Describe*"
      "dynamodb:DescribeContinuousBackups"  = "dynamodb:Describe*"
      "iam:ListPolicyVersions"              = "iam:List*"
      "lambda:ListTags"                     = "lambda:List*"
      "lambda:ListVersionsByFunction"       = "lambda:List*"
      "iam:GetRole"                         = "iam:GetRole*"
      "iam:GetRolePolicy"                   = "iam:GetRole*"
      "iam:ListRolePolicies"                = "iam:List*"
      "iam:ListAttachedRolePolicies"        = "iam:List*"
      "iam:ListRoleTags"                    = "iam:List*"
      "iam:ListInstanceProfilesForRole"     = "iam:List*"
      "lambda:GetFunction"                  = "lambda:GetFunction*"
      "lambda:GetFunctionConfiguration"     = "lambda:GetFunction*"
      "lambda:GetFunctionCodeSigningConfig" = "lambda:GetFunction*"
      "lambda:GetFunctionConcurrency"       = "lambda:GetFunction*"
      }, mode == "apply" ? {
      "ecs:TagResource"   = "ecs:*TagResource"
      "ecs:UntagResource" = "ecs:*TagResource"
      # Compact only the ceiling; broker filter grants retain exact actions/scope.
      "logs:DescribeMetricFilters"    = "logs:*MetricFilter*"
      "logs:PutMetricFilter"          = "logs:*MetricFilter*"
      "logs:DeleteMetricFilter"       = "logs:*MetricFilter*"
      "logs:CreateLogGroup"           = "logs:*LogGroup"
      "logs:DeleteLogGroup"           = "logs:*LogGroup"
      "events:DescribeRule"           = "events:*Rule"
      "events:PutRule"                = "events:*Rule"
      "events:DeleteRule"             = "events:*Rule"
      "events:ListTargetsByRule"      = "events:*Rule"
      "sqs:CreateQueue"               = "sqs:*Queue"
      "sqs:DeleteQueue"               = "sqs:*Queue"
      "sqs:TagQueue"                  = "sqs:*Queue"
      "sqs:UntagQueue"                = "sqs:*Queue"
      "logs:PutRetentionPolicy"       = "logs:*RetentionPolicy"
      "logs:DeleteRetentionPolicy"    = "logs:*RetentionPolicy"
      "logs:TagResource"              = "logs:*TagResource"
      "logs:UntagResource"            = "logs:*TagResource"
      "dynamodb:TagResource"          = "dynamodb:*TagResource"
      "dynamodb:UntagResource"        = "dynamodb:*TagResource"
      "iam:TagRole"                   = "iam:*TagRole"
      "iam:UntagRole"                 = "iam:*TagRole"
      "lambda:TagResource"            = "lambda:*TagResource"
      "lambda:UntagResource"          = "lambda:*TagResource"
      "events:TagResource"            = "events:*TagResource"
      "events:UntagResource"          = "events:*TagResource"
      "events:PutTargets"             = "events:*Targets"
      "events:RemoveTargets"          = "events:*Targets"
      "cloudwatch:TagResource"        = "cloudwatch:*TagResource"
      "cloudwatch:UntagResource"      = "cloudwatch:*TagResource"
      "cloudwatch:DescribeAlarms"     = "cloudwatch:*Alarms"
      "cloudwatch:DeleteAlarms"       = "cloudwatch:*Alarms"
      "scheduler:GetSchedule"         = "scheduler:*Schedule"
      "scheduler:CreateSchedule"      = "scheduler:*Schedule"
      "scheduler:UpdateSchedule"      = "scheduler:*Schedule"
      "scheduler:DeleteSchedule"      = "scheduler:*Schedule"
      "scheduler:GetScheduleGroup"    = "scheduler:*ScheduleGroup"
      "scheduler:CreateScheduleGroup" = "scheduler:*ScheduleGroup"
      "scheduler:DeleteScheduleGroup" = "scheduler:*ScheduleGroup"
      "scheduler:TagResource"         = "scheduler:*TagResource"
      "scheduler:UntagResource"       = "scheduler:*TagResource"
    } : {})
  }
}
