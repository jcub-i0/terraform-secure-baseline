provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

# Real provider renders policy documents locally; command = plan never creates AWS resources.
variables {
  cloud_name                      = "unit-test"
  name_prefix                     = "unit-test-dev"
  environment                     = "dev"
  primary_region                  = "us-east-1"
  account_id                      = "123456789012"
  centralized_logs_bucket_name    = "unit-test-dev-centralized-logs"
  compliance_topic_arn            = "arn:aws:sns:us-east-1:123456789012:compliance"
  secops_topic_arn                = "arn:aws:sns:us-east-1:123456789012:secops"
  secops_event_bus_name           = "unit-test-dev-secops"
  sec_notifs_eventbridge_dlq_arn  = "arn:aws:sqs:us-east-1:123456789012:secops-dlq"
  guardduty_features              = []
  enable_config                   = false
  inspector_enabled               = false
  manage_securityhub_cspm_locally = false
  manage_securityhub_v2_locally   = false
  manage_guardduty_locally        = false
}


run "default_has_no_job_keys" {
  command = plan
  module { source = "../modules/security" }
  assert {
    condition = (
      length(aws_kms_key.application_job_requests) == 0 &&
      length(aws_kms_key.application_job_completion) == 0 &&
      length(aws_kms_key.application_job_ledger) == 0 &&
      length(aws_kms_key.application_job_logs) == 0 &&
      length(output.application_job_cmk_arns) == 0
    )
    error_message = "Job encryption must remain opt-in."
  }
}
run "independent_application_keys_and_service_policies" {
  command = plan
  module { source = "../modules/security" }
  variables {
    job_encryption_applications     = ["billing", "reports"]
    job_scheduler_dlq_schedule_keys = { reports = ["archive", "refresh"] }
  }
  override_resource {
    target          = aws_kms_key.application_job_requests["billing"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000001-0000-0000-0000-000000000000", key_id = "00000001-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_completion["billing"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000002-0000-0000-0000-000000000000", key_id = "00000002-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_ledger["billing"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000003-0000-0000-0000-000000000000", key_id = "00000003-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_logs["billing"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000004-0000-0000-0000-000000000000", key_id = "00000004-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_requests["reports"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000005-0000-0000-0000-000000000000", key_id = "00000005-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_completion["reports"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000006-0000-0000-0000-000000000000", key_id = "00000006-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_ledger["reports"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000007-0000-0000-0000-000000000000", key_id = "00000007-0000-0000-0000-000000000000" }
  }
  override_resource {
    target          = aws_kms_key.application_job_logs["reports"]
    override_during = plan
    values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000008-0000-0000-0000-000000000000", key_id = "00000008-0000-0000-0000-000000000000" }
  }

  assert {
    condition = (
      toset(keys(output.application_job_cmk_arns)) == toset(["billing", "reports"]) &&
      length(toset(flatten([for keys in values(output.application_job_cmk_arns) : values(keys)]))) == 8 &&
      length(aws_kms_key.job_admission_gate) == 0
    )
    error_message = "Each application needs four independent job keys without implicitly creating admission resources."
  }
  assert {
    condition = alltrue([
      for key in concat(values(aws_kms_key.application_job_requests), values(aws_kms_key.application_job_completion), values(aws_kms_key.application_job_ledger), values(aws_kms_key.application_job_logs)) :
      key.enable_key_rotation && key.deletion_window_in_days == 30
    ])
    error_message = "Every application job key must rotate and retain the deletion waiting period."
  }
  assert {
    condition = alltrue([
      for app, alias in aws_kms_alias.application_job_requests :
      alias.name == "alias/unit-test-dev/${app}/job-requests" &&
      alias.target_key_id == aws_kms_key.application_job_requests[app].key_id
    ])
    error_message = "Job requests aliases must bind to the matching application key."
  }
  assert {
    condition = alltrue([
      for app, alias in aws_kms_alias.application_job_completion :
      alias.name == "alias/unit-test-dev/${app}/job-completion" &&
      alias.target_key_id == aws_kms_key.application_job_completion[app].key_id
    ])
    error_message = "Job completion aliases must bind to the matching application key."
  }
  assert {
    condition = alltrue([
      for app, alias in aws_kms_alias.application_job_ledger :
      alias.name == "alias/unit-test-dev/${app}/job-ledger" &&
      alias.target_key_id == aws_kms_key.application_job_ledger[app].key_id
    ])
    error_message = "Job ledger aliases must bind to the matching application key."
  }
  assert {
    condition = alltrue([
      for app, alias in aws_kms_alias.application_job_logs :
      alias.name == "alias/unit-test-dev/${app}/job-logs" &&
      alias.target_key_id == aws_kms_key.application_job_logs[app].key_id
    ])
    error_message = "Job logs aliases must bind to the matching application key."
  }
  assert {
    condition = alltrue([
      for key in concat([aws_kms_key.application_job_requests["billing"]], values(aws_kms_key.application_job_ledger)) :
      jsondecode(key.policy).Statement == [{
        Sid       = "EnableIAMPermissions", Effect = "Allow", Action = "kms:*", Resource = "*",
        Principal = { AWS = "arn:aws:iam::123456789012:root" }
      }]
    ])
    error_message = "Ledger keys and request keys without approved schedules must delegate only to account IAM."
  }
  assert {
    condition = (
      length(jsondecode(aws_kms_key.application_job_requests["reports"].policy).Statement) == 2 &&
      alltrue([
        for s in jsondecode(aws_kms_key.application_job_requests["reports"].policy).Statement :
        s.Sid == "EnableIAMPermissions" ? (
          s.Effect == "Allow" && s.Action == "kms:*" && s.Resource == "*" &&
          s.Principal == { AWS = "arn:aws:iam::123456789012:root" }
          ) : (
          s.Sid == "AllowSchedulerDLQEncryption" && s.Effect == "Allow" && s.Resource == "*" &&
          s.Principal == { Service = "scheduler.amazonaws.com" } &&
          toset(s.Action) == toset(["kms:Decrypt", "kms:GenerateDataKey"]) &&
          s.Condition == { ArnEquals = { "kms:EncryptionContext:aws:sqs:arn" = [
            "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-reports-archive-scheduler-dlq",
            "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-reports-refresh-scheduler-dlq",
          ] } }
        )
      ])
    )
    error_message = "Scheduler service access must cover only the approved exact DLQs, without request-queue, wildcard, or other-application access."
  }
  assert {
    condition = alltrue([
      for app, key in aws_kms_key.application_job_completion :
      length(jsondecode(key.policy).Statement) == 2 && alltrue([
        for s in jsondecode(key.policy).Statement :
        s.Sid == "EnableIAMPermissions" ? s.Principal.AWS == "arn:aws:iam::123456789012:root" : (
          s.Sid == "AllowCompletionDelivery" && s.Effect == "Allow" && s.Resource == "*" &&
          s.Principal.Service == "events.amazonaws.com" &&
          toset(s.Action) == toset(["kms:Decrypt", "kms:GenerateDataKey"]) &&
          s.Condition == { ArnEquals = { "kms:EncryptionContext:aws:sqs:arn" = [
            "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-${app}-job-broker-completion",
            "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-${app}-job-completion-delivery-dlq",
          ] } }
        )
      ])
    ])
    error_message = "EventBridge must get only completion/delivery-DLQ cryptographic access, with no request or other-application context."
  }
  assert {
    condition = alltrue([
      for app, key in aws_kms_key.application_job_logs :
      length(jsondecode(key.policy).Statement) == 3 && alltrue([
        for s in jsondecode(key.policy).Statement :
        s.Sid == "EnableIAMPermissions" ? s.Principal.AWS == "arn:aws:iam::123456789012:root" : (
          s.Effect == "Allow" && s.Resource == "*" &&
          s.Principal.Service == "logs.us-east-1.amazonaws.com" &&
          (s.Sid == "AllowLogKeyDescription" ? s.Action == "kms:DescribeKey" && !contains(keys(s), "Condition") : (
            s.Sid == "AllowApplicationLogEncryption" &&
            toset(s.Action) == toset(["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*"]) &&
            toset(s.Condition.ArnLike["kms:EncryptionContext:aws:logs:arn"]) == toset([
              "arn:aws:logs:us-east-1:123456789012:log-group:/aws/lambda/unit-test-dev-${app}-job-broker",
              "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-test-dev-${app}/jobs/*",
            ])
          ))
        )
      ])
    ])
    error_message = "Log encryption must stay inside each application's groups; metadata access must carry no impossible context condition."
  }
}
run "reject_application_wildcard" {
  command = plan
  module { source = "../modules/security" }
  variables { job_encryption_applications = ["reports*"] }
  expect_failures = [var.job_encryption_applications]
}
run "reject_foundation_prefix_wildcard" {
  command = plan
  # Isolate policy-scope validation from unrelated legacy resource-name checks.
  plan_options { target = [data.aws_iam_policy_document.application_job_account] }
  module { source = "../modules/security" }
  variables {
    job_encryption_applications = ["reports"]
    name_prefix                 = "unit-test-*"
  }
  expect_failures = [var.job_encryption_applications]
}

run "reject_unknown_scheduler_dlq_application" {
  command = plan
  module { source = "../modules/security" }
  variables {
    job_encryption_applications     = ["reports"]
    job_scheduler_dlq_schedule_keys = { billing = ["archive"] }
  }
  expect_failures = [var.job_scheduler_dlq_schedule_keys]
}

run "reject_scheduler_dlq_schedule_wildcard" {
  command = plan
  module { source = "../modules/security" }
  variables {
    job_encryption_applications     = ["reports"]
    job_scheduler_dlq_schedule_keys = { reports = ["archive*"] }
  }
  expect_failures = [var.job_scheduler_dlq_schedule_keys]
}
