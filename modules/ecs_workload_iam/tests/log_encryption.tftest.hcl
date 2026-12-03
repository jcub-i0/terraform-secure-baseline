provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

variables {
  name_prefix    = "unit-test-dev"
  environment    = "dev"
  account_id     = "123456789012"
  primary_region = "us-east-1"

  workloads = {
    api = {
      ecr_repository_arns = [
        "arn:aws:ecr:us-east-1:123456789012:repository/api",
        "arn:aws:ecr:us-east-1:123456789012:repository/scanner"
      ]

      log_group_arns = [
        "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-test-dev/api"
      ]

      execution_secret_arns = [
        "arn:aws:secretsmanager:us-east-1:123456789012:secret:app-AbCdEf",
        "arn:aws:secretsmanager:us-east-1:123456789012:secret:scanner-GhIjKl"
      ]

      execution_ssm_parameter_arns = [
        "arn:aws:ssm:us-east-1:123456789012:parameter/app/config"
      ]

      task_execution_kms_key_arns = [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ]
    }
  }
}

run "optional_log_key_uses_exact_groups" {
  command = plan
  variables {
    workloads = { api = merge(var.workloads.api, { log_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333" }) }
  }
  assert {
    condition = alltrue([
      for s in jsondecode(data.aws_iam_policy_document.ecs_task_execution_policies["api"].json).Statement :
      !contains(["AllowLogKeyUse", "AllowLogKeyDescription"], s.Sid) ? true : (
        s.Resource == var.workloads.api.log_cmk_arn &&
        s.Condition.StringEquals == { "kms:ViaService" = "logs.us-east-1.amazonaws.com", "kms:CallerAccount" = "123456789012" } &&
        (s.Sid == "AllowLogKeyDescription" ? s.Action == "kms:DescribeKey" && !contains(keys(s.Condition), "ArnEquals") : (
          toset(s.Action) == toset(["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"]) &&
          s.Condition.ArnEquals["kms:EncryptionContext:aws:logs:arn"] == "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-test-dev/api"
        ))
      )
    ]) && length([for s in jsondecode(data.aws_iam_policy_document.ecs_task_execution_policies["api"].json).Statement : s if contains(["AllowLogKeyUse", "AllowLogKeyDescription"], s.Sid)]) == 2
    error_message = "Optional workload log-key permissions must allow only its exact groups via Logs, with separate metadata access."
  }
}
run "reject_wildcard_log_context" {
  command = plan
  variables {
    workloads = { api = merge(var.workloads.api, {
      log_cmk_arn    = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      log_group_arns = ["arn:aws:logs:us-east-1:123456789012:log-group:*"]
    }) }
  }
  expect_failures = [var.workloads]
}
run "reject_foreign_log_key" {
  command = plan
  variables {
    workloads = { api = merge(var.workloads.api, { log_cmk_arn = "arn:aws:kms:us-east-1:999999999999:key/33333333-3333-3333-3333-333333333333" }) }
  }
  expect_failures = [var.workloads]
}
