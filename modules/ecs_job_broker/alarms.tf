resource "aws_cloudwatch_metric_alarm" "broker_processing_dlq_visible" {
  count = length(var.jobs) > 0 ? 1 : 0

  alarm_name = "${var.name_prefix}-broker-processing-dlq-messages"

  alarm_description = "Failed broker requests are present in the processing DLQ."

  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0

  treat_missing_data = "notBreaching"

  dimensions = {
    QueueName = aws_sqs_queue.broker_processing_dlq[0].name
  }

  alarm_actions = [var.alarm_topic_arn]

  tags = {
    Name        = "${var.name_prefix}-broker-processing-dlq-messages"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_metric_alarm" "broker_completion_dlq_visible" {
  for_each = aws_sqs_queue.broker_completion_dlq

  alarm_name        = "${var.name_prefix}-job-completion-${each.key}-dlq-messages"
  alarm_description = "Completion events require protected investigation; DLQ presence does not authorize slot release."

  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  dimensions          = { QueueName = each.value.name }
  alarm_actions       = [var.alarm_topic_arn]

  tags = {
    Name        = "${var.name_prefix}-job-completion-${each.key}-dlq-messages"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_metric_alarm" "broker_completion_dlq_delivery_failed" {
  count = local.completion_enabled ? 1 : 0

  alarm_name        = "${var.name_prefix}-job-completion-dlq-delivery-failed"
  alarm_description = "EventBridge could not preserve an undelivered completion event in its DLQ."

  namespace           = "AWS/Events"
  metric_name         = "InvocationsFailedToBeSentToDlq"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  dimensions          = { RuleName = aws_cloudwatch_event_rule.broker_completion[0].name }
  alarm_actions       = [var.alarm_topic_arn]

  tags = {
    Name        = "${var.name_prefix}-job-completion-dlq-delivery-failed"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_metric_alarm" "broker_signal" {
  for_each = aws_cloudwatch_log_metric_filter.broker_signal

  alarm_name          = each.value.name
  alarm_description   = local.broker_signals[each.key].description
  namespace           = local.broker_metric_namespace
  metric_name         = each.key
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"

  # Notifications request investigation; OK never establishes recovery or drain.
  alarm_actions = [var.alarm_topic_arn]

  tags = {
    Name        = each.value.name
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_metric_alarm" "broker_health" {
  for_each = length(aws_lambda_function.broker) > 0 ? local.broker_health_metrics : {}

  alarm_name          = "${var.name_prefix}-job-broker-${each.value}"
  alarm_description   = "Sustained broker Lambda ${lower(each.key)}; inspect delivery and execution records."
  namespace           = "AWS/Lambda"
  metric_name         = each.key
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 3
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = 0
  treat_missing_data  = "notBreaching"
  dimensions          = { FunctionName = aws_lambda_function.broker[0].function_name }
  alarm_actions       = [var.alarm_topic_arn]

  tags = {
    Name        = "${var.name_prefix}-job-broker-${each.value}"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_cloudwatch_metric_alarm" "broker_queue_age" {
  for_each = local.broker_age_queues

  alarm_name          = "${var.name_prefix}-job-${each.key}-queue-age"
  alarm_description   = "Broker ${each.key} queue age exceeds the operating threshold; approximate age does not establish drain or replace DLQ monitoring."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = each.value.threshold
  treat_missing_data  = "notBreaching"
  dimensions          = { QueueName = each.value.name }
  alarm_actions       = [var.alarm_topic_arn]

  tags = {
    Name        = "${var.name_prefix}-job-${each.key}-queue-age"
    Environment = var.environment
    Terraform   = "true"
  }
}
