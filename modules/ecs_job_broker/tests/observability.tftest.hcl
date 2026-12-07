
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

variables {
  name_prefix = "unit-test-dev"
  environment = "dev"

  approved_cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/unit-test-dev"

  permissions_boundary_arn     = "arn:aws:iam::123456789012:policy/approved-workload-boundary"
  broker_request_queue_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
  execution_ledger_cmk_arn     = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  broker_log_cmk_arn           = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"

  cloudwatch_retention_days = 30
  alarm_topic_arn           = "arn:aws:sns:us-east-1:123456789012:application-alerts"

  jobs = {
    archive = {
      task_definition_arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/archive:3"
      execution_role_arn  = "arn:aws:iam::123456789012:role/archive-execution"
      task_role_arn       = "arn:aws:iam::123456789012:role/archive-task"
    }

    report = {
      task_definition_arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/report:5"
      execution_role_arn  = "arn:aws:iam::123456789012:role/report-execution"
      task_role_arn       = "arn:aws:iam::123456789012:role/report-task"
    }
  }
}


override_resource {
  target          = aws_sqs_queue.broker_completion[0]
  override_during = plan
  values = {
    arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-job-broker-completion"
    url = "https://sqs.us-east-1.amazonaws.com/123456789012/unit-test-dev-job-broker-completion"
  }
}
override_resource {
  target          = aws_sqs_queue.broker_completion_dlq["delivery"]
  override_during = plan
  values = {
    arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-job-completion-delivery-dlq"
    url = "https://sqs.us-east-1.amazonaws.com/123456789012/unit-test-dev-job-completion-delivery-dlq"
  }
}
override_resource {
  target          = aws_sqs_queue.broker_completion_dlq["processing"]
  override_during = plan
  values = {
    arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-job-completion-processing-dlq"
    url = "https://sqs.us-east-1.amazonaws.com/123456789012/unit-test-dev-job-completion-processing-dlq"
  }
}
override_resource {
  target          = aws_cloudwatch_event_rule.broker_completion[0]
  override_during = plan
  values = {
    arn = "arn:aws:events:us-east-1:123456789012:rule/unit-test-dev-job-broker-completion"
  }
}

run "no_jobs_no_observability" {
  command = plan
  variables { jobs = {} }
  assert {
    condition = (
      length(aws_cloudwatch_log_metric_filter.broker_signal) == 0 &&
      length(aws_cloudwatch_metric_alarm.broker_signal) == 0 &&
      length(aws_cloudwatch_metric_alarm.broker_health) == 0 &&
      length(aws_cloudwatch_metric_alarm.broker_queue_age) == 0 &&
      output.broker_observability == null
    )
    error_message = "An empty job catalog must not create observability resources."
  }
}

run "scoped_signals_and_request_age" {
  command = plan
  assert {
    condition = (
      toset(keys(aws_cloudwatch_log_metric_filter.broker_signal)) == toset(["LaunchRejected", "RecoveryAttention", "TaskFailure", "BrokerFault"]) &&
      alltrue([for signal, filter in aws_cloudwatch_log_metric_filter.broker_signal : (
        filter.log_group_name == aws_cloudwatch_log_group.broker[0].name &&
        filter.pattern == "{ ($.schema_version = 1) && ($.event_type = \"JOB_BROKER_RESULT\") && ($.${signal} IS TRUE) }" &&
        one(filter.metric_transformation).namespace == "TerraformSecureBaseline/Jobs/unit-test-dev" &&
        one(filter.metric_transformation).name == signal &&
        one(filter.metric_transformation).value == "1" &&
        tonumber(one(filter.metric_transformation).default_value) == 0 &&
        length(coalesce(one(filter.metric_transformation).dimensions, {})) == 0
      )]) &&
      alltrue([for alarm in values(aws_cloudwatch_metric_alarm.broker_signal) : (
        alarm.statistic == "Sum" && alarm.period == 300 &&
        alarm.evaluation_periods == 1 && alarm.datapoints_to_alarm == 1 && alarm.threshold == 0 &&
        alarm.comparison_operator == "GreaterThanThreshold" && alarm.treat_missing_data == "notBreaching" &&
        toset(alarm.alarm_actions) == toset([var.alarm_topic_arn]) &&
        length(coalesce(alarm.ok_actions, [])) == 0
      )])
    )
    error_message = "Only versioned broker observations produce fixed-cardinality signal metrics and investigation alarms."
  }
  assert {
    condition = (
      length(aws_cloudwatch_metric_alarm.broker_health) == 0 &&
      toset(keys(aws_cloudwatch_metric_alarm.broker_queue_age)) == toset(["requests"]) &&
      aws_cloudwatch_metric_alarm.broker_queue_age["requests"].threshold == 900 &&
      aws_cloudwatch_metric_alarm.broker_queue_age["requests"].dimensions.QueueName == aws_sqs_queue.broker_requests[0].name &&
      aws_cloudwatch_metric_alarm.broker_queue_age["requests"].metric_name == "ApproximateAgeOfOldestMessage" &&
      output.broker_observability.metric_namespace == "TerraformSecureBaseline/Jobs/unit-test-dev"
    )
    error_message = "Only existing queues/functions receive native alarms; default request age is 15 minutes."
  }
}

run "packaged_runtime_stays_disabled_with_health_alarms" {
  command = plan
  variables {
    completion_delivery = {
      queue_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
      task_definition_family_arns = [
        "arn:aws:ecs:us-east-1:123456789012:task-definition/archive",
        "arn:aws:ecs:us-east-1:123456789012:task-definition/report"
      ]
    }
    broker_lambda_package = {
      bucket     = "unit-test-approved-artifacts"
      key        = "broker/release-1/broker.zip"
      version_id = "test-version-001"
    }
    broker_lambda_cmk_arn             = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    queue_age_alarm_threshold_seconds = { requests = 1200, completion = 1800 }
  }
  assert {
    condition = (
      toset(keys(aws_cloudwatch_metric_alarm.broker_health)) == toset(["Errors", "Throttles"]) &&
      alltrue([for metric, alarm in aws_cloudwatch_metric_alarm.broker_health : (
        alarm.namespace == "AWS/Lambda" && alarm.metric_name == metric &&
        alarm.dimensions.FunctionName == aws_lambda_function.broker[0].function_name &&
        alarm.statistic == "Sum" && alarm.period == 300 &&
        alarm.evaluation_periods == 3 && alarm.datapoints_to_alarm == 2 && alarm.threshold == 0 &&
        alarm.treat_missing_data == "notBreaching" && toset(alarm.alarm_actions) == toset([var.alarm_topic_arn])
      )]) &&
      alltrue([for queue, alarm in aws_cloudwatch_metric_alarm.broker_queue_age : (
        alarm.threshold == var.queue_age_alarm_threshold_seconds[queue] &&
        alarm.namespace == "AWS/SQS" && alarm.statistic == "Maximum" && alarm.period == 60 &&
        alarm.evaluation_periods == 2 && alarm.datapoints_to_alarm == 2 &&
        alarm.treat_missing_data == "notBreaching" && toset(alarm.alarm_actions) == toset([var.alarm_topic_arn])
      )]) &&
      aws_cloudwatch_metric_alarm.broker_queue_age["completion"].dimensions.QueueName == aws_sqs_queue.broker_completion[0].name &&
      length(output.broker_observability.alarm_arns) == 8 &&
      length(aws_cloudwatch_metric_alarm.broker_completion_dlq_visible) == 2
    )
    error_message = "Native alarms must bind to this Lambda and both queues with independent age thresholds, preserving DLQ coverage."
  }
  assert {
    condition = (
      aws_lambda_function.broker[0].reserved_concurrent_executions == 0 &&
      aws_lambda_event_source_mapping.broker_requests[0].enabled == false &&
      aws_lambda_event_source_mapping.broker_completion[0].enabled == false &&
      aws_cloudwatch_event_rule.broker_completion[0].state == "DISABLED"
    )
    error_message = "Adding alarms must not activate any runtime delivery."
  }
}
