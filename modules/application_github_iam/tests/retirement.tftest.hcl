# Render IAM policy documents with the real provider's local implementation.
# All runs are plan-only; AWS identity/region inputs are supplied below.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

override_data {
  target = data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}
override_data {
  target = data.aws_partition.current
  values = { partition = "aws", dns_suffix = "amazonaws.com" }
}
override_data {
  target = data.aws_region.current
  values = { region = "us-east-1" }
}

variables {
  name_prefix       = "unit-dev-demo"
  environment       = "dev"
  oidc_provider_arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github = {
    repository        = "example/platform"
    plan_environment  = "demo-dev-plan"
    apply_environment = "demo-dev-apply"
  }
  backend = {
    bucket_arn       = "arn:aws:s3:::unit-dev-demo-state"
    state_object_arn = "arn:aws:s3:::unit-dev-demo-state/application.tfstate"
    lock_object_arn  = "arn:aws:s3:::unit-dev-demo-state/application.tfstate.tflock"
    cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  }
}

override_resource {
  target          = aws_iam_policy.deployment["plan"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan"
  }
}
override_resource {
  target          = aws_iam_policy.deployment["apply"]
  override_during = plan
  values = {
    arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply"
  }
}

override_resource {
  target          = aws_iam_role.retirement[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:role/application-deployment/unit-dev-demo-retire" }
}
run "retirement_absent_by_default" {
  command = plan
  assert {
    condition     = length(aws_iam_role.retirement) == 0 && length(aws_iam_role_policy_attachment.retirement) == 0 && length(aws_iam_role_policy.retirement_fence) == 0 && output.retirement_role_arn == null && length(aws_iam_role.deployment) == 2
    error_message = "Legacy configuration must retain exactly its existing Plan/Apply identities."
  }
}
run "retirement_trust_backend_grant_and_existing_ceiling" {
  command = plan
  variables { retirement_environment = "demo:retire" }
  assert {
    condition = (
      aws_iam_role.retirement[0].name == "unit-dev-demo-retire" &&
      aws_iam_role.retirement[0].path == "/application-deployment/" &&
      aws_iam_role.retirement[0].permissions_boundary == aws_iam_role.deployment["apply"].permissions_boundary &&
      output.retirement_role_arn == "arn:aws:iam::123456789012:role/application-deployment/unit-dev-demo-retire" &&
      jsondecode(aws_iam_role.retirement[0].assume_role_policy).Statement[0].Condition.StringEquals == {
        "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        "token.actions.githubusercontent.com:sub" = "repo:example/platform:environment:demo%3Aretire"
      } &&
      toset(flatten([jsondecode(aws_iam_role.retirement[0].assume_role_policy).Statement[0].Action])) == toset(["sts:AssumeRoleWithWebIdentity"]) &&
      toset(flatten([jsondecode(aws_iam_role.retirement[0].assume_role_policy).Statement[0].Principal.Federated])) == toset([var.oidc_provider_arn]) &&
      keys(aws_iam_role_policy_attachment.retirement) == ["deployment"] &&
      aws_iam_role_policy_attachment.retirement["deployment"].policy_arn == aws_iam_policy.deployment["apply"].arn
    )
    error_message = "Retirement must have a separate exact subject and reuse the bounded Apply backend grant/ceiling."
  }
  assert {
    condition = (
      length(jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement) == 1 &&
      jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement[0].Effect == "Deny" &&
      toset(flatten([jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement[0].Action])) == toset(["iam:DetachRolePolicy"]) &&
      jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement[0].Resource == "*" &&
      toset(flatten([jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement[0].Condition.ArnEquals["iam:PolicyARN"]])) == toset(["arn:aws:iam::aws:policy/AWSDenyAll"])
    )
    error_message = "The executor must explicitly deny quarantine removal without granting additional permissions."
  }
}
run "retirement_reuses_all_configured_apply_grants" {
  command = plan
  variables {
    retirement_environment      = "demo-retire"
    retirement_plan_environment = "demo-retire-plan"
    broker_infrastructure = {
      execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    }
    runtime_roles = {
      for suffix in ["job-broker-execution", "report-launcher", "report-ecs-execution", "report-ecs-task", "report-scheduler-execution"] : "unit-dev-demo-${suffix}" => {
        boundary_policy_json = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }] })
      }
    }
    broker_lambda = {
      environment_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      artifact            = { object_arn = "arn:aws:s3:::unit-artifacts/broker.zip", version_id = "v1" }
    }
    broker_completion_delivery = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-alarms" }
    scheduler_infrastructure   = { schedule_keys = ["report"], alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-alarms" }
    ecs_task_infrastructure    = { job_keys = ["report"] }
  }
  override_resource {
    target          = aws_iam_policy.runtime_policy_reads[0]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-runtime-policy-reads" }
  }

  assert {
    condition = (
      alltrue([for mode in ["plan", "apply"] : (
        aws_iam_role_policy_attachment.runtime_policy_reads[mode].role == aws_iam_role.deployment[mode].name &&
        aws_iam_role_policy_attachment.runtime_policy_reads[mode].policy_arn == aws_iam_policy.runtime_policy_reads[0].arn
      )]) &&
      aws_iam_role_policy_attachment.retirement_plan["runtime_policy_reads"].role == aws_iam_role.retirement_plan[0].name &&
      aws_iam_role_policy_attachment.retirement_plan["runtime_policy_reads"].policy_arn == aws_iam_policy.runtime_policy_reads[0].arn &&
      aws_iam_role_policy_attachment.retirement["runtime_policy_reads"].role == aws_iam_role.retirement[0].name &&
      aws_iam_role_policy_attachment.retirement["runtime_policy_reads"].policy_arn == aws_iam_policy.runtime_policy_reads[0].arn &&
      toset(keys(aws_iam_role_policy_attachment.retirement_plan)) == toset(["deployment", "runtime_iam", "runtime_policy_reads", "broker_lambda", "completion", "scheduler", "ecs_task"])
    )
    error_message = "Deployment and retirement must share the runtime policy reads, with no Apply-only role management on the retirement planner."
  }
  assert {
    condition = (
      toset(keys(aws_iam_role_policy_attachment.retirement)) == toset(["deployment", "runtime_iam", "runtime_policy_reads", "runtime_roles/0", "runtime_roles/1", "broker_lambda", "completion", "scheduler", "ecs_task"]) &&
      aws_iam_role_policy_attachment.retirement["deployment"].policy_arn == aws_iam_role_policy_attachment.deployment["apply"].policy_arn &&
      aws_iam_role_policy_attachment.retirement["runtime_iam"].policy_arn == aws_iam_role_policy_attachment.runtime_iam["apply"].policy_arn &&
      alltrue([for group in ["0", "1"] : aws_iam_role_policy_attachment.retirement["runtime_roles/${group}"].policy_arn == aws_iam_role_policy_attachment.runtime_role_management[group].policy_arn]) &&
      aws_iam_role_policy_attachment.retirement["broker_lambda"].policy_arn == aws_iam_role_policy_attachment.broker_lambda["apply"].policy_arn &&
      aws_iam_role_policy_attachment.retirement["completion"].policy_arn == aws_iam_role_policy_attachment.broker_completion_delivery["apply"].policy_arn &&
      aws_iam_role_policy_attachment.retirement["scheduler"].policy_arn == aws_iam_role_policy_attachment.scheduler_infrastructure["apply"].policy_arn &&
      aws_iam_role_policy_attachment.retirement["ecs_task"].policy_arn == aws_iam_role_policy_attachment.ecs_task_infrastructure["apply"].policy_arn
    )
    error_message = "Retirement must inherit exactly the configured Apply grants, including every runtime-role group."
  }
  assert {
    condition     = aws_iam_role.retirement[0].permissions_boundary == aws_iam_role.deployment["apply"].permissions_boundary
    error_message = "The new executor must reuse the existing account-owned ceiling."
  }
}
run "reject_shared_apply_subject" {
  command = plan
  variables { retirement_environment = "DEMO-DEV-APPLY" }
  expect_failures = [var.retirement_environment]
}
run "reject_wildcard_subject" {
  command = plan
  variables { retirement_environment = "demo-*" }
  expect_failures = [var.retirement_environment]
}
run "reject_equivalent_encoded_subject" {
  command = plan
  variables {
    github                 = { repository = "example/platform", plan_environment = "demo:plan", apply_environment = "demo-apply" }
    retirement_environment = "demo%3Aplan"
  }
  expect_failures = [var.retirement_environment]
}

override_resource {
  target          = aws_iam_policy.deployment_boundary["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-deployment_boundary" }
}

override_resource {
  target          = aws_iam_policy.runtime_iam["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-runtime_iam" }
}

override_resource {
  target          = aws_iam_policy.broker_lambda["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-broker_lambda" }
}

override_resource {
  target          = aws_iam_policy.broker_completion_delivery["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-broker_completion_delivery" }
}

override_resource {
  target          = aws_iam_policy.scheduler_infrastructure["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-scheduler_infrastructure" }
}

override_resource {
  target          = aws_iam_policy.ecs_task_infrastructure["apply"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-ecs_task_infrastructure" }
}

override_resource {
  target          = aws_iam_policy.runtime_role_management["0"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-runtime-0" }
}

override_resource {
  target          = aws_iam_policy.runtime_role_management["1"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-runtime-1" }
}
