# Plans use the real provider for policy rendering, with all AWS reads overridden.
# Resource ARNs stay unknown unless a run explicitly overrides them.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}

variables {
  cloud_name     = "unit"
  environment    = "staging"
  application_id = "reports"
  account_id     = "123456789012"
  primary_region = "us-east-1"
  expected_publication = {
    name                = "/unit/staging/contracts/foundation/v1"
    arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    version             = 12
    value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
    foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }
  runtime_permissions_boundary_arns = {
    "unit-staging-reports-job-broker-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-job-broker-execution-boundary"
    "unit-staging-reports-report-ecs-execution"        = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-execution-boundary"
    "unit-staging-reports-report-ecs-task"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-ecs-task-boundary"
    "unit-staging-reports-report-launcher"             = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-report-launcher-boundary"
    "unit-staging-reports-archive-ecs-execution"       = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-execution-boundary"
    "unit-staging-reports-archive-ecs-task"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-ecs-task-boundary"
    "unit-staging-reports-archive-launcher"            = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-archive-launcher-boundary"
    "unit-staging-reports-nightly-scheduler-execution" = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-nightly-scheduler-execution-boundary"
    "unit-staging-reports-weekly-scheduler-execution"  = "arn:aws:iam::123456789012:policy/application-runtime/unit-staging-reports-weekly-scheduler-execution-boundary"
  }
  jobs = {
    report = {
      repository_key                = "worker"
      image_digest                  = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      cpu                           = 256
      memory                        = 512
      command                       = ["generate-report"]
      environment_variables         = { MODE = "report" }
      secrets                       = { TOKEN = "arn:aws:secretsmanager:us-east-1:123456789012:secret:reports-token-abcdef:token::" }
      execution_secret_arns         = ["arn:aws:secretsmanager:us-east-1:123456789012:secret:reports-token-abcdef"]
      execution_ssm_parameter_arns  = ["arn:aws:ssm:us-east-1:123456789012:parameter/reports/config"]
      task_execution_kms_key_arns   = ["arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"]
      task_role_managed_policy_arns = ["arn:aws:iam::123456789012:policy/reports-data"]
      task_volumes                  = ["scratch"]
      ephemeral_storage_gib         = 30
      mount_points                  = [{ source_volume = "scratch", container_path = "/scratch", read_only = false }]
      sidecars = {
        prepare = {
          repository_key        = "api"
          image_digest          = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
          command               = ["prepare"]
          environment_variables = { MODE = "prepare" }
        }
      }
      depends_on = [{ container_name = "prepare", condition = "SUCCESS" }]
    }
    archive = {
      repository_key = "worker"
      image_digest   = "sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
      cpu            = 256
      memory         = 512
    }
  }
}

override_data {
  target = module.application_foundation_contract.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.ecs_job_scheduler.data.aws_caller_identity.current
  values = { account_id = "123456789012" }
}

override_data {
  target = module.application_foundation_contract.data.aws_ssm_parameter.foundation
  values = {
    arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    type           = "String"
    version        = 12
    insecure_value = file("tests/fixtures/foundation-v1.json")
  }
}

run "capture_destination_reaches_broker" {
  command = plan
  variables { evidence_capture = { bucket = "protected-evidence", kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555", prefix = "job-recovery-evidence/reports/captures/" } }
  assert {
    condition     = output.broker.evidence_capture == var.evidence_capture && output.evidence_capture == var.evidence_capture
    error_message = "Application composition must carry the bootstrap-approved capture destination."
  }
}
