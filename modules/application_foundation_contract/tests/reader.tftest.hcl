# All runs are mocked and plan-only. Changing a document also changes the
# expected digest, so schema/selection tests cannot pass only on hash rejection.
mock_provider "aws" {
  override_during = plan
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}

variables {
  account_id     = "123456789012"
  primary_region = "us-east-1"
  environment    = "staging"
  expected_publication = {
    name                = "/unit/staging/contracts/foundation/v1"
    arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    version             = 12
    value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
    foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  }
  ecr_repository_keys = ["worker"]
  job_application_id  = "reports"
}

override_data {
  target = data.aws_ssm_parameter.foundation
  values = {
    arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
    type           = "String"
    version        = 12
    insecure_value = file("tests/fixtures/foundation-v1.json")
  }
}


run "reads_exact_publication" {
  command = plan
  assert {
    condition = (output.publication.name == var.expected_publication.name &&
      output.publication.arn == var.expected_publication.arn &&
      output.publication.version == 12 && output.publication.schema_version == 1 &&
      output.publication.foundation_revision == var.expected_publication.foundation_revision &&
      output.publication.terraform_value_sha256 == var.expected_publication.value_sha256 &&
      output.publication.terraform_value_sha256 != sha256(jsonencode(jsondecode(file("tests/fixtures/foundation-v1.json")))) &&
      data.aws_ssm_parameter.foundation.with_decryption == false &&
      keys(output.ecr_repositories) == ["worker"] &&
      output.ecr_repositories.worker.owner == "foundation" &&
      output.job_infrastructure.application_id == "reports" &&
      output.job_infrastructure.admission_gate == jsondecode(file("tests/fixtures/foundation-v1.json")).job_admission_gates.reports &&
      output.job_infrastructure.keys == jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports &&
    output.foundation.network.compute_private_subnet_ids_by_az == jsondecode(file("tests/fixtures/foundation-v1.json")).network.compute_private_subnet_ids_by_az)
    error_message = "The reader must bind the original Terraform string and preserve only the selected references and AZ keys."
  }
}


run "shared_only_accepts_legacy_v1" {
  command = plan
  variables {
    ecr_repository_keys = []
    job_application_id  = null
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "application_job_keys" }))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "application_job_keys" })
    }
  }
  assert {
    condition     = (output.job_infrastructure == null && length(output.ecr_repositories) == 0)
    error_message = "Legacy v1 documents must remain usable without selecting jobs."
  }
}


run "accepts_empty_inventories" {
  command = plan
  variables {
    ecr_repository_keys = []
    job_application_id  = null
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = {}, job_admission_gates = {}, application_job_keys = {} })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = {}, job_admission_gates = {}, application_job_keys = {} }))
    }
  }
  assert {
    condition     = (output.job_infrastructure == null && length(output.ecr_repositories) == 0)
    error_message = "Empty inventories must not create implicit selections."
  }
}


run "accepts_exact_guardduty_repository" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = true, guardduty_agent_ecr_repository_arn = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = true, guardduty_agent_ecr_repository_arn = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" }) }))
    }
  }
  assert {
    condition     = (output.foundation.ecs.guardduty_agent_ecr_repository_arn == "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" && length(output.ecr_repositories) == 1)
    error_message = "The exact regional AWS-owned agent repository must remain separate from application repositories."
  }
}


run "publisher_fixture" {
  command = plan
  module { source = "../foundation_application_contract" }
  variables {
    cloud_name          = "unit"
    foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    foundation          = jsondecode(file("tests/fixtures/foundation-v1.json"))
  }
  override_resource {
    target          = aws_ssm_parameter.foundation
    override_during = plan
    values          = { arn = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1", version = 12 }
  }
}


run "reads_current_publisher_document" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = run.publisher_fixture.publication.value_sha256
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(jsondecode(file("tests/fixtures/foundation-v1.json")))
    }
  }
  assert {
    condition     = (output.publication.terraform_value_sha256 == run.publisher_fixture.publication.value_sha256)
    error_message = "The reader must accept the existing publisher projection, including optional job keys."
  }
}


run "rejects_wrong_provider_account" {
  command = plan
  override_data {
    target = data.aws_caller_identity.current
    values = { account_id = "999999999999" }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_wrong_provider_region" {
  command = plan
  override_data {
    target = data.aws_region.current
    values = { region = "us-west-2" }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_expected_arn_outside_target" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:999999999999:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_returned_arn_mismatch" {
  command = plan
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/other/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = file("tests/fixtures/foundation-v1.json")
    }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_changed_version" {
  command = plan
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 13
      insecure_value = file("tests/fixtures/foundation-v1.json")
    }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_digest_mismatch" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = "0000000000000000000000000000000000000000000000000000000000000000"
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_secure_string" {
  command = plan
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "SecureString"
      version        = 12
      insecure_value = null
    }
  }
  expect_failures = [data.aws_ssm_parameter.foundation]
}


run "rejects_historical_selector" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1:12"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1:12"
      version             = 12
      value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  expect_failures = [var.expected_publication]
}


run "rejects_wildcard_path" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/*/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/*/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(file("tests/fixtures/foundation-v1.json"))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  expect_failures = [var.expected_publication]
}


run "rejects_malformed_json" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256("{broken")
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = "{broken"
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_non_object" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256("[]")
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = "[]"
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_unknown_schema" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { schema_version = 2 })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { schema_version = 2 }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_string_schema_version" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { schema_version = "1" })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { schema_version = "1" }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_unknown_root_field" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { future_permission = true })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { future_permission = true }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_unknown_nested_field" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { network = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).network, { future_scope = "*" }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { network = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).network, { future_scope = "*" }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_missing_shared_field" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "security" }))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "security" })
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_null_required_string" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { database = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).database, { address = null }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { database = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).database, { address = null }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_primitive_type_coercion" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { network = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).network, { vpc_id = 123 }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { network = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).network, { vpc_id = 123 }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_list_valued_repository_name" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = { worker = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecr_repositories.worker, { name = ["unexpected-list"] }) } })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = { worker = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecr_repositories.worker, { name = ["unexpected-list"] }) } }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_string_boolean" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = "false" }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = "false" }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_wrong_document_environment" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { environment = "prod" })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { environment = "prod" }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_wrong_document_account" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { account_id = "999999999999" })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { account_id = "999999999999" }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_wrong_document_region" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { region = "us-west-2" })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { region = "us-west-2" }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_wrong_foundation_revision" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { foundation_revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { foundation_revision = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_missing_selected_gate" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { job_admission_gates = {} })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { job_admission_gates = {} }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_missing_job_key_inventory" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "application_job_keys" }))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode({ for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")) : key => value if key != "application_job_keys" })
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_incomplete_job_keys" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = { for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports : key => value if key != "logs_cmk_arn" } } })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = { for key, value in jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports : key => value if key != "logs_cmk_arn" } } }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_unpublished_application_selection" {
  command = plan
  variables {
    job_application_id = "unknown"
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_missing_agent_when_guardduty_enabled" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = true }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_runtime_monitoring_expected = true }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_agent_when_guardduty_disabled" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_agent_ecr_repository_arn = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecs = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecs, { guardduty_agent_ecr_repository_arn = "arn:aws:ecr:us-east-1:593207742271:repository/aws-guardduty-agent-fargate" }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_staging_lifecycle_eligibility" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { capabilities = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).capabilities, { database_staging_run_state_eligible = true }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { capabilities = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).capabilities, { database_staging_run_state_eligible = true }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_dedicated_database_eligibility" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { capabilities = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).capabilities, { database_dedicated_to_application = true }) })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { capabilities = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).capabilities, { database_dedicated_to_application = true }) }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_foreign_account_key" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports, { logs_cmk_arn = "arn:aws:kms:us-east-1:999999999999:key/99999999-9999-9999-9999-999999999999" }) } })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports, { logs_cmk_arn = "arn:aws:kms:us-east-1:999999999999:key/99999999-9999-9999-9999-999999999999" }) } }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_wildcard_key_reference" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports, { logs_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/*" }) } })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { application_job_keys = { reports = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).application_job_keys.reports, { logs_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/*" }) } }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_repository_ownership_change" {
  command = plan
  variables {
    expected_publication = {
      name                = "/unit/staging/contracts/foundation/v1"
      arn                 = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      version             = 12
      value_sha256        = sha256(jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = { worker = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecr_repositories.worker, { owner = "application" }) } })))
      foundation_revision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    }
  }
  override_data {
    target = data.aws_ssm_parameter.foundation
    values = {
      arn            = "arn:aws:ssm:us-east-1:123456789012:parameter/unit/staging/contracts/foundation/v1"
      type           = "String"
      version        = 12
      insecure_value = jsonencode(merge(jsondecode(file("tests/fixtures/foundation-v1.json")), { ecr_repositories = { worker = merge(jsondecode(file("tests/fixtures/foundation-v1.json")).ecr_repositories.worker, { owner = "application" }) } }))
    }
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}


run "rejects_missing_requested_repository" {
  command = plan
  variables {
    ecr_repository_keys = ["worker", "missing"]
  }
  expect_failures = [output.foundation, output.ecr_repositories, output.job_infrastructure, output.publication]
}
