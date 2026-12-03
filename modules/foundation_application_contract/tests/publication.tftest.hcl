mock_provider "aws" {
  override_during = plan
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name          = "tf-secure-baseline"
  environment         = "staging"
  foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  foundation = {
    "network" : {
      "vpc_id" : "vpc-0123456789abcdef0",
      "compute_private_subnet_ids_by_az" : {
        "us-east-1a" : "subnet-00000000000000001",
        "us-east-1b" : "subnet-00000000000000002",
        "us-east-1c" : "subnet-00000000000000003"
      },
      "ingress_public_subnet_ids_by_az" : {
        "us-east-1a" : "subnet-00000000000000004",
        "us-east-1b" : "subnet-00000000000000005",
        "us-east-1c" : "subnet-00000000000000006"
      },
      "endpoint_security_group_id" : "sg-0123456789abcdef0",
      "s3_prefix_list_id" : "pl-12345678",
      "effective_egress_mode" : "network_firewall"
    },
    "database" : {
      "identifier" : "tf-secure-baseline-staging-customer-one-saas-db",
      "arn" : "arn:aws:rds:us-east-1:123456789012:db:tf-secure-baseline-staging-customer-one-saas-db",
      "address" : "tf-secure-baseline-staging-customer-one-saas-db.abcdefghijkl.us-east-1.rds.amazonaws.com",
      "port" : 5432,
      "database_name" : "application",
      "security_group_id" : "sg-0123456789abcdef1",
      "engine" : "postgres",
      "engine_version" : "17.10"
    },
    "ecs" : {
      "cluster_name" : "tf-secure-baseline-staging-customer-one-ecs",
      "cluster_arn" : "arn:aws:ecs:us-east-1:123456789012:cluster/tf-secure-baseline-staging-customer-one-ecs",
      "guardduty_runtime_monitoring_expected" : false,
      "guardduty_agent_ecr_repository_arn" : null
    },
    "ecr_repositories" : {
      "api" : {
        "name" : "tf-secure-baseline-staging-customer-one-api",
        "arn" : "arn:aws:ecr:us-east-1:123456789012:repository/tf-secure-baseline-staging-customer-one-api",
        "repository_url" : "123456789012.dkr.ecr.us-east-1.amazonaws.com/tf-secure-baseline-staging-customer-one-api"
      },
      "worker" : {
        "name" : "tf-secure-baseline-staging-customer-one-worker",
        "arn" : "arn:aws:ecr:us-east-1:123456789012:repository/tf-secure-baseline-staging-customer-one-worker",
        "repository_url" : "123456789012.dkr.ecr.us-east-1.amazonaws.com/tf-secure-baseline-staging-customer-one-worker"
      }
    },
    "security" : {
      "logs_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111",
      "secrets_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222",
      "lambda_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    },
    "logging" : {
      "cloudwatch_retention_days" : 30
    },
    "monitoring" : {
      "alarm_topic_arn" : "arn:aws:sns:us-east-1:123456789012:tf-secure-baseline-staging-customer-one-secops"
    },
    "job_admission_gates" : {
      "billing" : {
        "table_arn" : "arn:aws:dynamodb:us-east-1:123456789012:table/tf-secure-baseline-staging-customer-one-billing-job-admission-gate",
        "cmk_arn" : "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      },
      "reports" : {
        "table_arn" : "arn:aws:dynamodb:us-east-1:123456789012:table/tf-secure-baseline-staging-customer-one-reports-job-admission-gate",
        "cmk_arn" : "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
      }
    }
  }
}

run "publishes_only_versioned_non_secret_contract" {
  command = plan
  variables { foundation = {
    "network" : {
      "vpc_id" : "vpc-0123456789abcdef0",
      "compute_private_subnet_ids_by_az" : {
        "us-east-1a" : "subnet-00000000000000001",
        "us-east-1b" : "subnet-00000000000000002",
        "us-east-1c" : "subnet-00000000000000003"
      },
      "ingress_public_subnet_ids_by_az" : {
        "us-east-1a" : "subnet-00000000000000004",
        "us-east-1b" : "subnet-00000000000000005",
        "us-east-1c" : "subnet-00000000000000006"
      },
      "endpoint_security_group_id" : "sg-0123456789abcdef0",
      "s3_prefix_list_id" : "pl-12345678",
      "effective_egress_mode" : "network_firewall"
    },
    "database" : {
      "identifier" : "tf-secure-baseline-staging-customer-one-saas-db",
      "arn" : "arn:aws:rds:us-east-1:123456789012:db:tf-secure-baseline-staging-customer-one-saas-db",
      "address" : "tf-secure-baseline-staging-customer-one-saas-db.abcdefghijkl.us-east-1.rds.amazonaws.com",
      "port" : 5432,
      "database_name" : "application",
      "security_group_id" : "sg-0123456789abcdef1",
      "engine" : "postgres",
      "engine_version" : "17.10",
      "master_username" : "FORBIDDEN-SECRET-SENTINEL"
    },
    "ecs" : {
      "cluster_name" : "tf-secure-baseline-staging-customer-one-ecs",
      "cluster_arn" : "arn:aws:ecs:us-east-1:123456789012:cluster/tf-secure-baseline-staging-customer-one-ecs",
      "guardduty_runtime_monitoring_expected" : false,
      "guardduty_agent_ecr_repository_arn" : null
    },
    "ecr_repositories" : {
      "api" : {
        "name" : "tf-secure-baseline-staging-customer-one-api",
        "arn" : "arn:aws:ecr:us-east-1:123456789012:repository/tf-secure-baseline-staging-customer-one-api",
        "repository_url" : "123456789012.dkr.ecr.us-east-1.amazonaws.com/tf-secure-baseline-staging-customer-one-api"
      },
      "worker" : {
        "name" : "tf-secure-baseline-staging-customer-one-worker",
        "arn" : "arn:aws:ecr:us-east-1:123456789012:repository/tf-secure-baseline-staging-customer-one-worker",
        "repository_url" : "123456789012.dkr.ecr.us-east-1.amazonaws.com/tf-secure-baseline-staging-customer-one-worker"
      }
    },
    "security" : {
      "logs_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111",
      "secrets_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222",
      "lambda_kms_key_arn" : "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    },
    "logging" : {
      "cloudwatch_retention_days" : 30
    },
    "monitoring" : {
      "alarm_topic_arn" : "arn:aws:sns:us-east-1:123456789012:tf-secure-baseline-staging-customer-one-secops"
    },
    "job_admission_gates" : {
      "billing" : {
        "table_arn" : "arn:aws:dynamodb:us-east-1:123456789012:table/tf-secure-baseline-staging-customer-one-billing-job-admission-gate",
        "cmk_arn" : "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      },
      "reports" : {
        "table_arn" : "arn:aws:dynamodb:us-east-1:123456789012:table/tf-secure-baseline-staging-customer-one-reports-job-admission-gate",
        "cmk_arn" : "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
      }
    },
    "master_secret_arn" : "FORBIDDEN-SECRET-SENTINEL"
  } }
  assert {
    condition = (
      aws_ssm_parameter.foundation.name == "/tf-secure-baseline/staging/contracts/foundation/v1" &&
      aws_ssm_parameter.foundation.type == "String" &&
      aws_ssm_parameter.foundation.tier == "Standard" &&
      aws_ssm_parameter.foundation.data_type == "text" &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).schema_version == 1 &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).account_id == "123456789012" &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).region == "us-east-1" &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).foundation_revision == var.foundation_revision &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).ecr_repositories.worker.owner == "foundation" &&
      tomap(jsondecode(aws_ssm_parameter.foundation.insecure_value).network.compute_private_subnet_ids_by_az) == var.foundation.network.compute_private_subnet_ids_by_az &&
      jsondecode(aws_ssm_parameter.foundation.insecure_value).job_admission_gates.reports == var.foundation.job_admission_gates.reports &&
      !strcontains(aws_ssm_parameter.foundation.insecure_value, "FORBIDDEN-SECRET-SENTINEL") &&
      !jsondecode(aws_ssm_parameter.foundation.insecure_value).capabilities.database_staging_run_state_eligible &&
      !jsondecode(aws_ssm_parameter.foundation.insecure_value).capabilities.database_dedicated_to_application &&
      output.publication.value_sha256 == sha256(aws_ssm_parameter.foundation.insecure_value) &&
      !contains(keys(jsondecode(aws_ssm_parameter.foundation.insecure_value)), "version") &&
      !contains(keys(jsondecode(aws_ssm_parameter.foundation.insecure_value)), "value_sha256")
    )
    error_message = "Publish only the allowlisted, non-secret schema and keep publication identity outside the payload."
  }
}
run "guardduty_uses_exact_published_repository" {
  command = plan
  variables {
    foundation = merge(var.foundation, { ecs = merge(var.foundation.ecs, {
      guardduty_runtime_monitoring_expected = true
      guardduty_agent_ecr_repository_arn    = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate"
    }) })
  }
  assert {
    condition     = jsondecode(aws_ssm_parameter.foundation.insecure_value).ecs.guardduty_agent_ecr_repository_arn == var.foundation.ecs.guardduty_agent_ecr_repository_arn
    error_message = "Publish the supplied exact GuardDuty repository."
  }
}
run "reject_abbreviated_source_revision" {
  command = plan
  variables { foundation_revision = "abcdef1" }
  expect_failures = [var.foundation_revision]
}
run "reject_missing_guardduty_repository" {
  command = plan
  variables { foundation = merge(var.foundation, { ecs = merge(var.foundation.ecs, { guardduty_runtime_monitoring_expected = true }) }) }
  expect_failures = [var.foundation]
}
run "reject_repository_when_guardduty_disabled" {
  command = plan
  variables { foundation = merge(var.foundation, { ecs = merge(var.foundation.ecs, { guardduty_agent_ecr_repository_arn = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" }) }) }
  expect_failures = [var.foundation]
}

run "exact_limit_is_supported" {
  command = plan
  variables { foundation = merge(var.foundation, { database = merge(var.foundation.database, { database_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) }) }
  assert {
    condition     = local.contract_bytes == 4096
    error_message = "The full Standard-tier byte budget must be usable."
  }
}

run "reject_one_byte_over_limit" {
  command = plan
  variables { foundation = merge(var.foundation, { database = merge(var.foundation.database, { database_name = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) }) }
  expect_failures = [aws_ssm_parameter.foundation]
}

run "reject_multibyte_payload_even_when_character_count_fits" {
  command = plan
  variables { foundation = merge(var.foundation, { database = merge(var.foundation.database, { database_name = "éééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé" }) }) }
  expect_failures = [aws_ssm_parameter.foundation]
}

run "publishes_optional_application_job_keys" {
  command = plan
  variables { foundation = merge(var.foundation, { application_job_keys = { reports = {
    request_queue_cmk_arn    = "arn:aws:kms:us-east-1:123456789012:key/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    completion_queue_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/cccccccc-cccc-cccc-cccc-cccccccccccc"
    logs_cmk_arn             = "arn:aws:kms:us-east-1:123456789012:key/dddddddd-dddd-dddd-dddd-dddddddddddd"
  } } }) }
  assert {
    condition     = jsonencode(jsondecode(aws_ssm_parameter.foundation.insecure_value).application_job_keys) == jsonencode(var.foundation.application_job_keys)
    error_message = "The optional job-key inventory must be published exactly."
  }
}
run "job_key_inventory_cannot_bypass_byte_limit" {
  command = plan
  variables { foundation = merge(var.foundation, { application_job_keys = { for app in ["one", "two", "three", "four"] : app => {
    request_queue_cmk_arn    = "arn:aws:kms:us-east-1:123456789012:key/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
    completion_queue_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
    execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/cccccccc-cccc-cccc-cccc-cccccccccccc"
    logs_cmk_arn             = "arn:aws:kms:us-east-1:123456789012:key/dddddddd-dddd-dddd-dddd-dddddddddddd"
  } } }) }
  expect_failures = [aws_ssm_parameter.foundation]
}
