provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

variables {
  name_prefix                  = "unit-test-dev"
  environment                  = "dev"
  broker_request_queue_arn     = "arn:aws:sqs:us-east-1:123456789012:broker-requests"
  dlq_kms_key_arn              = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
  broker_request_queue_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
  alarm_topic_arn              = "arn:aws:sns:us-east-1:123456789012:application-alerts"
  admission_generation         = "generation-test"
}

# Prevent AWS STS calls across all test runs.
override_data {
  target          = data.aws_caller_identity.current
  override_during = plan

  values = {
    account_id = "123456789012"
  }
}


override_resource {
  target          = aws_sqs_queue.scheduler_dlq["archive"]
  override_during = plan
  values          = { arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-archive-scheduler-dlq" }
}
run "distinct_keys_keep_queue_context_pairing" {
  command = plan
  variables {
    dlq_kms_key_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    schedules       = { archive = { job_key = "archive", schedule_expression = "rate(1 day)" } }
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.scheduler_delivery["archive"].statement :
      !startswith(s.sid, "Use") ? true : (
        toset(s.actions) == toset(["kms:Decrypt", "kms:GenerateDataKey"]) &&
        one(s.resources) == (s.sid == "UseRequestQueueKey" ? var.broker_request_queue_cmk_arn : var.dlq_kms_key_arn) &&
        { for test, conditions in { for c in s.condition : c.test => c... } : test => { for c in conditions : c.variable => one(c.values) } } == { StringEquals = {
          "kms:ViaService"                    = "sqs.us-east-1.amazonaws.com"
          "kms:CallerAccount"                 = "123456789012"
          "kms:EncryptionContext:aws:sqs:arn" = s.sid == "UseRequestQueueKey" ? var.broker_request_queue_arn : "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-archive-scheduler-dlq"
        } }
      )
    ]) && aws_scheduler_schedule.jobs["archive"].state == "DISABLED"
    error_message = "Each Scheduler key grant must pair one key with its own queue context and keep the schedule disabled."
  }
}

run "optional_request_key_remains_optional" {
  command = plan
  variables {
    broker_request_queue_cmk_arn = null
    schedules                    = { archive = { job_key = "archive", schedule_expression = "rate(1 day)" } }
  }
  assert {
    condition = (
      toset([for s in data.aws_iam_policy_document.scheduler_delivery["archive"].statement : s.sid]) ==
      toset(["SendBrokerRequest", "SendFailureToDLQ", "UseSchedulerDLQKey"]) &&
      one([for s in data.aws_iam_policy_document.scheduler_delivery["archive"].statement : one(s.resources) if s.sid == "UseSchedulerDLQKey"]) == var.dlq_kms_key_arn &&
      aws_scheduler_schedule.jobs["archive"].state == "DISABLED"
    )
    error_message = "Omitting the optional request key must preserve SQS delivery and DLQ encryption without adding a null key grant."
  }
}

run "request_key_caller_is_execution_role_account" {
  command = plan
  variables {
    broker_request_queue_arn     = "arn:aws:sqs:us-west-2:999999999999:broker-requests"
    broker_request_queue_cmk_arn = "arn:aws:kms:us-west-2:999999999999:key/11111111-1111-1111-1111-111111111111"
    schedules                    = { archive = { job_key = "archive", schedule_expression = "rate(1 day)" } }
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.scheduler_delivery["archive"].statement :
      !startswith(s.sid, "Use") ? true : (
        toset(s.actions) == toset(["kms:Decrypt", "kms:GenerateDataKey"]) &&
        one(s.resources) == (s.sid == "UseRequestQueueKey" ? var.broker_request_queue_cmk_arn : var.dlq_kms_key_arn) &&
        { for c in s.condition : "${c.test}|${c.variable}" => one(c.values) } == {
          "StringEquals|kms:ViaService"                    = s.sid == "UseRequestQueueKey" ? "sqs.us-west-2.amazonaws.com" : "sqs.us-east-1.amazonaws.com"
          "StringEquals|kms:CallerAccount"                 = "123456789012"
          "StringEquals|kms:EncryptionContext:aws:sqs:arn" = s.sid == "UseRequestQueueKey" ? var.broker_request_queue_arn : "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-archive-scheduler-dlq"
        }
      )
    ]) && length(data.aws_iam_policy_document.scheduler_delivery["archive"].statement) == 4
    error_message = "Cross-account request encryption must use the role account while preserving the destination queue's region, key, and context."
  }
}
