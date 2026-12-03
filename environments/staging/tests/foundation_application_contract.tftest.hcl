mock_provider "random" { override_during = plan }

mock_provider "aws" {
  override_during = plan

  # Provide only the computed attributes consumed by the publication.
  mock_resource "aws_vpc" {
    defaults = { "id" : "vpc-0123456789abcdef0" }
  }
  mock_resource "aws_subnet" {
    defaults = { "id" : "subnet-0123456789abcdef0" }
  }
  mock_resource "aws_security_group" {
    defaults = { "id" : "sg-0123456789abcdef0" }
  }
  mock_resource "aws_vpc_endpoint" {
    defaults = { "prefix_list_id" : "pl-12345678" }
  }
  mock_resource "aws_db_instance" {
    defaults = { "arn" : "arn:aws:rds:us-east-1:123456789012:db:unit-test", "address" : "unit-test.example.us-east-1.rds.amazonaws.com", "port" : 5432, "engine_version_actual" : "17.10" }
  }
  mock_resource "aws_ecs_cluster" {
    defaults = { "arn" : "arn:aws:ecs:us-east-1:123456789012:cluster/unit-test" }
  }
  mock_resource "aws_kms_key" {
    defaults = { "arn" : "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111", "key_id" : "11111111-1111-1111-1111-111111111111" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { "arn" : "arn:aws:sns:us-east-1:123456789012:unit-test-secops" }
  }
  mock_resource "aws_dynamodb_table" {
    defaults = { "arn" : "arn:aws:dynamodb:us-east-1:123456789012:table/unit-test-reports-job-admission-gate" }
  }


  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }

  mock_data "aws_partition" {
    defaults = {
      partition = "aws"
    }
  }

  mock_data "aws_region" {
    defaults = {
      region = "us-east-1"
    }
  }

  mock_data "aws_availability_zones" {
    defaults = {
      names = [
        "us-east-1a",
        "us-east-1b",
        "us-east-1c"
      ]
    }
  }

  mock_ephemeral "aws_secretsmanager_random_password" {
    defaults = {
      random_password = "TestOnlyMockPassword123!"
    }
  }

  # Test-only policy JSON for unrelated baseline resources.
  # Actual ECS IAM policy generation is tested separately in modules/ecs_workload_iam.
  mock_data "aws_iam_policy_document" {
    defaults = {
      json = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"sts:AssumeRole\",\"Principal\":{\"AWS\":\"arn:aws:iam::123456789012:root\"},\"Resource\":\"*\"}]}"
    }
  }
}

# Supply deterministic ECR outputs without testing ECR itself.
override_module {
  override_during = plan
  target          = module.baseline.module.ecr

  outputs = {
    repositories = {
      for name in ["api", "scanner", "worker"] :
      name => {
        name           = "unit-test-dev-${name}"
        arn            = "arn:aws:ecr:us-east-1:123456789012:repository/unit-test-dev-${name}"
        repository_url = "123456789012.dkr.ecr.us-east-1.amazonaws.com/unit-test-dev-${name}"
      }
    }
  }
}

variables {
  ecs_services       = {}
  cloud_name         = "unit-test"
  environment        = "staging"
  deployment_profile = "minimal"
  primary_region     = "us-east-1"
  abuseipdb_api_key  = "dummy"

  bucket_admin_principals            = ["arn:aws:iam::123456789012:role/test-admin"]
  break_glass_trusted_principal_arns = ["arn:aws:iam::123456789012:role/test-admin"]
}


run "publication_is_disabled_by_default" {
  command = plan
  assert {
    condition     = output.foundation_application_contract == null
    error_message = "Existing deployments must publish no contract by default."
  }
}
run "publishes_selected_foundation_inventory" {
  command = plan
  variables {
    repositories               = { worker = {}, api = {} }
    job_admission_applications = ["reports", "billing"]
    foundation_application_contract = {
      foundation_revision        = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      ecr_repository_keys        = ["worker"]
      job_admission_applications = ["reports"]
    }
  }
  assert {
    condition = (
      output.foundation_application_contract.name == "/unit-test/staging/contracts/foundation/v1" &&
      output.foundation_application_contract.schema_version == 1 &&
      length(output.foundation_application_contract.value_sha256) == 64
    )
    error_message = "Foundation must publish schema v1 in its own namespace."
  }
}

override_resource {
  target          = module.baseline.module.security.aws_kms_key.application_job_requests["reports"]
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000001-0000-0000-0000-000000000000", key_id = "00000001-0000-0000-0000-000000000000" }
}
override_resource {
  target          = module.baseline.module.security.aws_kms_key.application_job_completion["reports"]
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000002-0000-0000-0000-000000000000", key_id = "00000002-0000-0000-0000-000000000000" }
}
override_resource {
  target          = module.baseline.module.security.aws_kms_key.application_job_ledger["reports"]
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000003-0000-0000-0000-000000000000", key_id = "00000003-0000-0000-0000-000000000000" }
}
override_resource {
  target          = module.baseline.module.security.aws_kms_key.application_job_logs["reports"]
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/00000004-0000-0000-0000-000000000000", key_id = "00000004-0000-0000-0000-000000000000" }
}
run "job_keys_created_but_not_published_without_selection" {
  command = plan
  variables {
    job_encryption_applications     = ["reports", "billing"]
    foundation_application_contract = { foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
  }
  assert {
    condition     = toset(keys(output.application_job_cmk_arns)) == toset(["reports", "billing"]) && length(toset(values(output.application_job_cmk_arns.reports))) == 4
    error_message = "Environment/baseline wiring must return independent job keys for the requested applications."
  }
}
run "selected_job_keys_change_publication" {
  command = plan
  variables {
    job_encryption_applications = ["reports", "billing"]
    foundation_application_contract = {
      foundation_revision         = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      job_encryption_applications = ["reports"]
    }
  }
  assert {
    condition     = output.foundation_application_contract.value_sha256 != run.job_keys_created_but_not_published_without_selection.foundation_application_contract.value_sha256
    error_message = "Selecting job keys must affect the publication through every calling layer."
  }
}
