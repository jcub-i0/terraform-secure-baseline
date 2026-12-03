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
  target          = aws_sqs_queue.broker_requests[0]
  override_during = plan
  values          = { arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-job-broker-requests" }
}
override_resource {
  target          = aws_cloudwatch_log_group.broker[0]
  override_during = plan
  values          = { arn = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/unit-test-dev-job-broker" }
}
override_resource {
  target          = aws_dynamodb_table.execution_ledger[0]
  override_during = plan
  values          = { arn = "arn:aws:dynamodb:us-east-1:123456789012:table/unit-test-dev-job-execution-ledger" }
}
run "service_bound_runtime_encryption" {
  command = plan
  assert {
    condition = {
      for s in data.aws_iam_policy_document.broker_runtime[0].statement : s.sid => {
        actions    = toset(s.actions)
        resource   = one(s.resources)
        conditions = { for test, conditions in { for c in s.condition : c.test => c... } : test => { for c in conditions : c.variable => one(c.values) } }
      } if startswith(s.sid, "Use") || startswith(s.sid, "Describe") || s.sid == "DecryptBrokerRequests"
      } == {
      DecryptBrokerRequests = {
        actions  = toset(["kms:Decrypt"])
        resource = var.broker_request_queue_cmk_arn
        conditions = { StringEquals = {
          "kms:ViaService"                    = "sqs.us-east-1.amazonaws.com"
          "kms:CallerAccount"                 = "123456789012"
          "kms:EncryptionContext:aws:sqs:arn" = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-job-broker-requests"
        } }
      }
      UseExecutionLedgerCMK = {
        actions  = toset(["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"])
        resource = var.execution_ledger_cmk_arn
        conditions = { StringEquals = {
          "kms:ViaService"                                  = "dynamodb.us-east-1.amazonaws.com"
          "kms:CallerAccount"                               = "123456789012"
          "kms:EncryptionContext:aws:dynamodb:tableName"    = "unit-test-dev-job-execution-ledger"
          "kms:EncryptionContext:aws:dynamodb:subscriberId" = "123456789012"
        } }
      }
      DescribeExecutionLedgerKey = {
        actions    = toset(["kms:DescribeKey"])
        resource   = var.execution_ledger_cmk_arn
        conditions = { StringEquals = { "kms:ViaService" = "dynamodb.us-east-1.amazonaws.com", "kms:CallerAccount" = "123456789012" } }
      }
      UseBrokerLogKey = {
        actions  = toset(["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"])
        resource = var.broker_log_cmk_arn
        conditions = {
          StringEquals = { "kms:ViaService" = "logs.us-east-1.amazonaws.com", "kms:CallerAccount" = "123456789012" }
          ArnEquals    = { "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/unit-test-dev-job-broker" }
        }
      }
      DescribeBrokerLogKey = {
        actions    = toset(["kms:DescribeKey"])
        resource   = var.broker_log_cmk_arn
        conditions = { StringEquals = { "kms:ViaService" = "logs.us-east-1.amazonaws.com", "kms:CallerAccount" = "123456789012" } }
      }
    }
    error_message = "Broker encryption must reject other services/resources and direct KMS use; metadata reads must remain separate."
  }
}
