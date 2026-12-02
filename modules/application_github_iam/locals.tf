locals {
  deployment_environments = {
    plan  = var.github.plan_environment
    apply = var.github.apply_environment
  }

  tags = {
    Name        = var.name_prefix
    Environment = var.environment
    Terraform   = "true"
  }
}

# Derive exact ARNs from ecs_job_broker's naming convention so account-bootstrap
# can define permissions before the broker resources exist. Both modules must use
# the same name_prefix; keep these resource names aligned with the broker module.
locals {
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
}

locals {
  broker_function_arn = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:function:${var.name_prefix}-job-broker"
  broker_mapping_arn  = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:event-source-mapping:*"
}

locals {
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
}

# Keep exact role/boundary conditions in bounded groups instead of widening IAM
# resources when a single managed policy would exceed AWS's size limit.
locals {
  runtime_role_groups = { for index, names in chunklist(sort(keys(var.runtime_roles)), 4) : tostring(index) => names }
}

locals {
  application_key_arns = var.broker_infrastructure == null ? [] : distinct(compact(concat(
    [var.broker_infrastructure.execution_ledger_cmk_arn, var.broker_infrastructure.broker_log_cmk_arn],
    var.broker_lambda == null ? [] : [var.broker_lambda.environment_cmk_arn, var.broker_lambda.artifact.cmk_arn],
  )))
}

# Use the broker module's exact names without reading application-owned state.
locals {
  broker_completion_rule_arn  = "arn:${data.aws_partition.current.partition}:events:${local.regional_account}:rule/${var.name_prefix}-job-broker-completion"
  broker_completion_queue_arn = "arn:${data.aws_partition.current.partition}:sqs:${local.regional_account}:${var.name_prefix}-job-broker-completion"
  broker_alarm_arns = [
    for suffix in [
      "broker-processing-dlq-messages",
      "job-completion-processing-dlq-messages",
      "job-completion-delivery-dlq-messages",
      "job-completion-dlq-delivery-failed",
    ] : "arn:${data.aws_partition.current.partition}:cloudwatch:${local.regional_account}:alarm:${var.name_prefix}-${suffix}"
  ]
  deployment_boundary_enabled = local.runtime_enabled || var.broker_completion_delivery != null
}

# Compact only the ceiling; exact account-owned grants keep explicit actions.
# These families cover the existing operations. sqs:*Queue also matches
# PurgeQueue, which remains explicitly denied. Future matching AWS actions
# still require an independently approved grant; this boundary grants nothing.
locals {
  deployment_boundary_action_groups = {
    "sqs:CreateQueue"            = "sqs:*Queue"
    "sqs:DeleteQueue"            = "sqs:*Queue"
    "sqs:TagQueue"               = "sqs:*Queue"
    "sqs:UntagQueue"             = "sqs:*Queue"
    "logs:PutRetentionPolicy"    = "logs:*RetentionPolicy"
    "logs:DeleteRetentionPolicy" = "logs:*RetentionPolicy"
    "logs:TagResource"           = "logs:*TagResource"
    "logs:UntagResource"         = "logs:*TagResource"
    "dynamodb:TagResource"       = "dynamodb:*TagResource"
    "dynamodb:UntagResource"     = "dynamodb:*TagResource"
  }
}
