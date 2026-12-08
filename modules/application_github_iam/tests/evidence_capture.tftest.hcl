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
  broker_infrastructure = {
    execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
    broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
  }
  # Deliberately deny-all test ceilings: these fixtures test authority wiring,
  # not an application's approved runtime permissions.
  runtime_roles = {
    for suffix in ["job-broker-execution", "archive-launcher", "archive-ecs-execution", "archive-ecs-task", "archive-scheduler-execution"] : "unit-dev-demo-${suffix}" => {
      boundary_policy_json = jsonencode({
        Version   = "2012-10-17"
        Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }]
      })
      managed_policy_arns = suffix == "archive-ecs-task" ? ["arn:aws:iam::123456789012:policy/application/archive-data"] : []
    }
  }
  broker_lambda = {
    environment_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    artifact = {
      object_arn = "arn:aws:s3:::unit-protected-artifacts/broker/release.zip"
      version_id = "approved-version-1"
      cmk_arn    = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
    }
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


run "capture_ceiling_is_broker_only" {
  command = plan
  variables { evidence_capture = { bucket = "protected-evidence", kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555", prefix = "job-recovery-evidence/demo/captures/" } }
  assert {
    condition = alltrue([for name, p in data.aws_iam_policy_document.runtime_boundary :
      length([for s in p.statement : s if contains(s.actions, "s3:PutObject") && contains(s.resources, "arn:aws:s3:::protected-evidence/job-recovery-evidence/demo/captures/*")]) == (name == "unit-dev-demo-job-broker-execution" ? 1 : 0)
    ])
    error_message = "Only the broker ceiling may gain capture writes; task and launcher ceilings must not."
  }
  assert {
    condition     = alltrue([for p in data.aws_iam_policy_document.runtime_boundary : alltrue([for s in p.statement : !contains(s.actions, "s3:GetObjectVersion")])])
    error_message = "Capture adds no source read authority."
  }
}
run "capture_ceiling_absent_by_default" {
  command = plan
  assert {
    condition     = alltrue([for p in data.aws_iam_policy_document.runtime_boundary : alltrue([for s in p.statement : !contains(s.actions, "s3:PutObject")])])
    error_message = "Existing runtime ceilings must not gain capture authority by default."
  }
}
