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

run "empty_schedules" {
  command = plan

  variables {
    admission_generation = null
  }

  assert {
    condition = (
      length(aws_scheduler_schedule_group.jobs) == 0 &&
      length(aws_scheduler_schedule.jobs) == 0 &&
      length(aws_sqs_queue.scheduler_dlq) == 0 &&
      length(aws_iam_role.scheduler_execution) == 0 &&
      length(aws_iam_role_policy.scheduler_delivery) == 0 &&
      length(aws_cloudwatch_metric_alarm.scheduler_dlq_visible) == 0 &&
      output.schedule_group == null &&
      length(output.schedules) == 0 &&
      length(output.execution_roles) == 0
    )

    error_message = "Empty schedules must create no Scheduler-owned resources."
  }
}

run "independent_disabled_schedules" {
  command = plan

  assert {
    condition = alltrue([
      for role in values(aws_iam_role.scheduler_execution) : role.permissions_boundary == null
    ])
    error_message = "Omitted Scheduler boundaries must preserve legacy role configuration."
  }

  variables {
    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }

      report = {
        job_key             = "report"
        schedule_expression = "cron(0 8 * * ? *)"
      }
    }
  }

  assert {
    condition = (
      toset(keys(aws_scheduler_schedule.jobs)) ==
      toset(["archive", "report"]) &&
      toset(keys(aws_sqs_queue.scheduler_dlq)) ==
      toset(["archive", "report"]) &&
      toset(keys(aws_iam_role.scheduler_execution)) ==
      toset(["archive", "report"]) &&
      toset(keys(aws_cloudwatch_metric_alarm.scheduler_dlq_visible)) ==
      toset(["archive", "report"])
    )

    error_message = "Each schedule must have its own IAM role, DLQ, and alarm."
  }

  assert {
    condition = alltrue([
      for name, schedule in aws_scheduler_schedule.jobs :
      schedule.state == "DISABLED" &&
      schedule.target[0].arn == var.broker_request_queue_arn &&
      jsondecode(schedule.target[0].input).schema_version == 2 &&
      jsondecode(schedule.target[0].input).admission_generation == var.admission_generation &&
      jsondecode(schedule.target[0].input).job_key ==
      var.schedules[name].job_key
    ])

    error_message = "Schedules must remain disabled and send schema-v2 requests with the configured generation to the broker queue."
  }

  assert {
    condition = alltrue([
      for name, queue in aws_sqs_queue.scheduler_dlq :
      queue.kms_master_key_id == var.dlq_kms_key_arn &&
      aws_cloudwatch_metric_alarm.scheduler_dlq_visible[name].dimensions["QueueName"] ==
      queue.name
    ])

    error_message = "Each DLQ must use the configured CMK and have its own alarm."
  }

  assert {
    condition = alltrue([
      for name, schedule in aws_scheduler_schedule.jobs :
      strcontains(
        schedule.target[0].input,
        "<aws.scheduler.schedule-arn>"
      ) &&
      strcontains(
        schedule.target[0].input,
        "<aws.scheduler.scheduled-time>"
      ) &&
      try(
        jsondecode(schedule.target[0].input).schedule_arn ==
        "<aws.scheduler.schedule-arn>" &&
        jsondecode(schedule.target[0].input).scheduled_time ==
        "<aws.scheduler.scheduled-time>" &&
        jsondecode(schedule.target[0].input).request_key ==
        "<aws.scheduler.schedule-arn>|<aws.scheduler.scheduled-time>",
        false
      )
    ])

    error_message = "Scheduler input must retain literal context tokens and valid JSON request fields."
  }
}

run "reject_missing_broker_queue" {
  command = plan

  variables {
    broker_request_queue_arn = null

    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  expect_failures = [var.broker_request_queue_arn]
}

run "reject_missing_dlq_cmk" {
  command = plan

  variables {
    dlq_kms_key_arn = null

    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  expect_failures = [var.dlq_kms_key_arn]
}

run "reject_invalid_schedule_configuration" {
  command = plan

  variables {
    schedules = {
      archive = {
        job_key                = "archive"
        schedule_expression    = "invalid-expression"
        maximum_retry_attempts = 186
      }
    }
  }

  expect_failures = [var.schedules]
}

run "scheduler_iam_policy_contract" {
  command = plan

  variables {
    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  # Supply deterministic ARNs for plan-time policy statement assertions.
  override_resource {
    target          = aws_scheduler_schedule_group.jobs[0]
    override_during = plan

    values = {
      arn = "arn:aws:scheduler:us-east-1:123456789012:schedule-group/unit-test-dev-job-schedules"
    }
  }

  override_resource {
    target          = aws_sqs_queue.scheduler_dlq["archive"]
    override_during = plan

    values = {
      arn = "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-archive-scheduler-dlq"
    }
  }

  assert {
    condition = (
      length(data.aws_iam_policy_document.scheduler_assume_role["archive"].statement) == 1 &&
      alltrue([
        for s in data.aws_iam_policy_document.scheduler_assume_role["archive"].statement :
        s.effect == "Allow" &&
        toset(s.actions) == toset(["sts:AssumeRole"]) &&
        length(s.principals) == 1 &&
        one(s.principals).type == "Service" &&
        toset(one(s.principals).identifiers) == toset(["scheduler.amazonaws.com"]) &&
        length(s.condition) == 2 &&
        {
          for c in s.condition :
          "${c.test}|${c.variable}" => toset(c.values)
          } == {
          "StringEquals|aws:SourceAccount" = toset(["123456789012"])
          "ArnEquals|aws:SourceArn" = toset([
            "arn:aws:scheduler:us-east-1:123456789012:schedule-group/unit-test-dev-job-schedules"
          ])
        }
      ])
    )

    error_message = "Scheduler trust must be restricted to its service, account, and schedule group."
  }

  assert {
    condition = (
      length(data.aws_iam_policy_document.scheduler_delivery["archive"].statement) == 4 &&
      {
        for s in data.aws_iam_policy_document.scheduler_delivery["archive"].statement :
        s.sid => {
          effect    = s.effect
          actions   = toset(s.actions)
          resources = toset(s.resources)
        }
        } == {
        SendBrokerRequest = {
          effect    = "Allow"
          actions   = toset(["sqs:SendMessage"])
          resources = toset([var.broker_request_queue_arn])
        }

        SendFailureToDLQ = {
          effect  = "Allow"
          actions = toset(["sqs:SendMessage"])
          resources = toset([
            "arn:aws:sqs:us-east-1:123456789012:unit-test-dev-archive-scheduler-dlq"
          ])
        }

        UseRequestQueueKey = {
          effect    = "Allow"
          actions   = toset(["kms:GenerateDataKey", "kms:Decrypt"])
          resources = toset([var.broker_request_queue_cmk_arn])
        }
        UseSchedulerDLQKey = {
          effect = "Allow"
          actions = toset([
            "kms:GenerateDataKey",
            "kms:Decrypt"
          ])
          resources = toset([var.dlq_kms_key_arn])
        }
      }
    )

    error_message = "Scheduler delivery statements must contain only the approved SQS and KMS grants."
  }
}

run "reject_missing_admission_generation" {
  command = plan

  variables {
    admission_generation = null

    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  expect_failures = [var.admission_generation]
}

run "reject_padded_admission_generation" {
  command = plan

  variables {
    admission_generation = " generation-test "

    schedules = {
      archive = {
        job_key             = "archive"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  expect_failures = [var.admission_generation]
}

run "independent_scheduler_boundaries" {
  command = plan
  variables {
    schedules = {
      archive = {
        job_key                  = "archive"
        schedule_expression      = "rate(1 day)"
        permissions_boundary_arn = "arn:aws:iam::123456789012:policy/runtime/archive-scheduler"
      }
      report = {
        job_key                  = "report"
        schedule_expression      = "rate(1 day)"
        permissions_boundary_arn = "arn:aws:iam::123456789012:policy/runtime/report-scheduler"
      }
    }
  }
  assert {
    condition = alltrue([
      for name in ["archive", "report"] : (
        aws_iam_role.scheduler_execution[name].permissions_boundary == "arn:aws:iam::123456789012:policy/runtime/${name}-scheduler" &&
        aws_scheduler_schedule.jobs[name].state == "DISABLED"
      )
    ])
    error_message = "Each Scheduler identity must receive its configured ceiling without activating its schedule."
  }
}

run "reject_blank_scheduler_boundary" {
  command = plan
  variables {
    schedules = {
      archive = {
        job_key                  = "archive"
        schedule_expression      = "rate(1 day)"
        permissions_boundary_arn = ""
      }
    }
  }
  expect_failures = [var.schedules]
}

run "producer_identity_output" {
  command = plan

  variables {
    schedules = {
      report = {
        job_key             = "report"
        schedule_expression = "rate(1 day)"
      }
    }
  }

  override_resource {
    target          = aws_iam_role.scheduler_execution["report"]
    override_during = plan
    values = {
      arn       = "arn:aws:iam::123456789012:role/unit-test-dev-report-scheduler-execution"
      unique_id = "AROAEXAMPLEIDENTITY123"
    }
  }

  assert {
    condition = (
      output.execution_roles.report.arn == "arn:aws:iam::123456789012:role/unit-test-dev-report-scheduler-execution" &&
      output.execution_roles.report.name == "unit-test-dev-report-scheduler-execution" &&
      output.execution_roles.report.unique_id == "AROAEXAMPLEIDENTITY123"
    )
    error_message = "Producer identity must expose the IAM unique ID, distinct from the role name, without requiring schedule creation."
  }
}
