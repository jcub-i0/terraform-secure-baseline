locals {
  broker_metric_namespace = "TerraformSecureBaseline/Jobs/${var.name_prefix}"
  broker_signals = {
    LaunchRejected    = { suffix = "launch-rejected", description = "ECS conclusively rejected a job launch; inspect the correlated broker observation." }
    RecoveryAttention = { suffix = "recovery-attention", description = "A job obligation or result recording needs investigation; this alert grants no recovery authority." }
    TaskFailure       = { suffix = "task-failure", description = "A bound task failed to start or a named container exited nonzero; task termination is not application success." }
    BrokerFault       = { suffix = "broker-fault", description = "Broker configuration, permissions, processing or invocation budget prevented normal handling." }
  }
  broker_health_metrics = {
    Errors    = "errors"
    Throttles = "throttles"
  }
  broker_age_queues = length(var.jobs) == 0 ? {} : merge(
    { requests = { name = aws_sqs_queue.broker_requests[0].name, threshold = var.queue_age_alarm_threshold_seconds.requests } },
    local.completion_enabled ? { completion = { name = aws_sqs_queue.broker_completion[0].name, threshold = var.queue_age_alarm_threshold_seconds.completion } } : {},
  )
}

resource "aws_cloudwatch_log_metric_filter" "broker_signal" {
  for_each = length(var.jobs) > 0 ? local.broker_signals : {}

  name           = "${var.name_prefix}-job-${each.value.suffix}"
  log_group_name = aws_cloudwatch_log_group.broker[0].name
  pattern        = "{ ($.schema_version = 1) && ($.event_type = \"JOB_BROKER_RESULT\") && ($.${each.key} IS TRUE) }"

  # Counts observations, not unique executions. Task/request IDs stay in logs.
  metric_transformation {
    name          = each.key
    namespace     = local.broker_metric_namespace
    value         = "1"
    default_value = 0
    unit          = "Count"
  }
}
