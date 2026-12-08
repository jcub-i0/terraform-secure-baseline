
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

run "capture_is_write_only_and_delivery_stays_disabled" {
  command = plan
  variables {
    broker_lambda_package = { bucket = "approved-artifacts", key = "broker/release.zip", version_id = "approved-version" }
    broker_lambda_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    evidence_capture      = { bucket = "protected-evidence", kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555", prefix = "job-recovery-evidence/demo/captures/" }
  }
  assert {
    condition = (anytrue([for s in data.aws_iam_policy_document.broker_runtime[0].statement : contains(s.actions, "s3:PutObject") && toset(s.resources) == toset(["arn:aws:s3:::protected-evidence/job-recovery-evidence/demo/captures/*"])]) &&
    alltrue([for s in data.aws_iam_policy_document.broker_runtime[0].statement : !contains(s.actions, "s3:GetObjectVersion") && !contains(s.actions, "s3:DeleteObject")]))
    error_message = "Broker capture must be scoped and write-only."
  }
  assert {
    condition     = (aws_lambda_function.broker[0].reserved_concurrent_executions == 0 && alltrue([for mapping in aws_lambda_event_source_mapping.broker_requests : !mapping.enabled]))
    error_message = "Capture wiring must not activate delivery."
  }
}
run "invalid_capture_prefix_rejected" {
  command = plan
  variables { evidence_capture = { bucket = "protected-evidence", kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555", prefix = "job-recovery-evidence/*/sources/" } }
  expect_failures = [var.evidence_capture]
}
