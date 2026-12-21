# Local policy rendering only. All AWS identity reads are overridden.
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
override_resource {
  target          = aws_kms_key.coordination
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
}
override_resource {
  target          = aws_kms_key.artifacts
  override_during = plan
  values          = { arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222" }
}
override_resource {
  target          = aws_iam_policy.coordinator
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/release-coordination/unit-dev-release-coordinator" }
}
variables {
  name_prefix                        = "unit-dev"
  environment                        = "dev"
  oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  github                             = { repository = "example/platform", environment = "dev:coordinator" }
  administrator_role_arns            = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
  foundation_contract_parameter_name = "/unit/dev/contracts/foundation/v1"
  artifact_bucket_name               = "unit-dev-release-plans"
  applications = {
    reports = { repository = "example/platform", plan_environment = "reports-dev-plan", apply_environment = "reports-dev-apply" }
    billing = { repository = "example/platform", plan_environment = "billing-dev-plan", apply_environment = "billing-dev-apply" }
  }
}


override_resource {
  target          = aws_iam_policy.job_admission["reports"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/job-admission/unit-dev-reports-job-admission" }
}
run "absent_by_default" {
  command = plan
  assert {
    condition     = length(aws_iam_role.job_admission) == 0 && output.job_admission_controllers == {}
    error_message = "Admission control remains opt-in and creates no default identity."
  }
}
run "scoped_controller_and_inspection" {
  command = plan
  variables { job_admission_controllers = {
    reports = {
      github         = { repository = "example/platform", environment = "reports:admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    }
  } }
  assert {
    condition = (
      aws_iam_role.job_admission["reports"].permissions_boundary == aws_iam_role_policy_attachment.job_admission["reports"].policy_arn &&
      jsondecode(data.aws_iam_policy_document.job_admission_trust["reports"].json).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == "repo:example/platform:environment:reports%3Aadmission" &&
      output.job_admission_controllers["reports"].evidence_key_prefix == "job-admission-evidence/reports/" &&
      local.job_controllers["reports"].gate_pk == "gate:v1:${sha256(jsonencode(["reports", "dev"]))}"
    )
    error_message = "Trust, boundary, evidence prefix and gate identity must match the selected application."
  }
  assert {
    condition = (alltrue([for s in data.aws_iam_policy_document.job_admission["reports"].statement : (
      toset(s.actions) == toset(["dynamodb:PutItem", "dynamodb:UpdateItem"]) &&
      toset(s.resources) == toset([local.job_controllers["reports"].gate_arn]) ||
      toset(s.actions) == toset(["dynamodb:PutItem"]) &&
      toset(s.resources) == toset([local.job_controllers["reports"].ledger_arn])
      ) && length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "ForAllValues:StringEquals" && one(c.values) == (one(s.resources) == local.job_controllers["reports"].gate_arn ? local.job_controllers["reports"].gate_pk : local.job_controllers["reports"].accounting_pk)]) == 1 && length([for c in s.condition : c if c.variable == "dynamodb:EnclosingOperation" && one(c.values) == "TransactWriteItems"]) == 1 &&
      length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "Null" && one(c.values) == "false"]) == 1
      if length(setintersection(toset(s.actions), toset(["dynamodb:PutItem", "dynamodb:UpdateItem"]))) > 0]) &&
      length([for s in data.aws_iam_policy_document.job_admission["reports"].statement : s if contains(s.actions, "dynamodb:PutItem")]) == 2 &&
    !contains(flatten([for s in data.aws_iam_policy_document.job_admission["reports"].statement : tolist(s.actions)]), "dynamodb:DeleteItem"))
    error_message = "Only gate updates and conditional initialization belong to controller write authority."
  }
  assert {
    condition = (
      toset(flatten([for s in data.aws_iam_policy_document.job_admission_read["application/reports"].statement : tolist(s.actions)])) == toset(["dynamodb:GetItem", "dynamodb:ConditionCheckItem", "dynamodb:DescribeTable", "dynamodb:Scan", "kms:Decrypt"]) &&
      alltrue([for s in data.aws_iam_policy_document.job_admission_read["application/reports"].statement :
        length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "ForAllValues:StringEquals" && toset(c.values) == (
          one(s.resources) == local.job_controllers["reports"].gate_arn ?
          toset([local.job_controllers["reports"].gate_pk, "catalog:v1:current"]) :
          toset([local.job_controllers["reports"].accounting_pk])
        )]) == 1
      if contains(s.actions, "dynamodb:GetItem")]) &&
      length([for s in data.aws_iam_policy_document.job_admission_read["application/reports"].statement : s if contains(s.actions, "dynamodb:Scan") && length([for c in s.condition : c if c.variable == "dynamodb:Attributes" && c.test == "ForAllValues:StringEquals" && one(c.values) == "pk"]) == 1]) == 1
    )
    error_message = "Inspection has no record writes, request-body access or unrestricted scans."
  }
  assert {
    condition = (
      contains(local.record_principals, local.job_controllers["reports"].arn) &&
      contains(local.artifact_writers, local.job_controllers["reports"].arn) &&
      !contains(local.administrators, local.job_controllers["reports"].arn) &&
      one([for s in data.aws_iam_policy_document.artifact_bucket.statement : one(s.not_resources) if length([for c in s.condition : c if c.variable == "aws:PrincipalArn" && c.test == "ArnEquals" && try(one(c.values), "") == local.job_controllers["reports"].arn]) == 1]) == local.job_controllers["reports"].prefix_arn
    )
    error_message = "Reader and evidence exceptions must remain scoped and non-administrative."
  }
}

run "reject_unregistered" {
  command = plan
  variables {
    job_admission_controllers = {
      unregistered = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }

  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_wildcard" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports-*" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }

  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_coordinator" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "dev:coordinator" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }

  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_application" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports-dev-apply" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }

  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_operator" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }
    operator_github = { repository = "example/platform", environment = "reports:admission" }
  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_foundation" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }
    foundation = { repository = "example/platform", plan_environment = "foundation-plan", apply_environment = "reports:admission" }
  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_publisher" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }
    broker_artifacts = { reports = { github = { repository = "example/platform", environment = "reports:admission" }, deployment_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-plan", "arn:aws:iam::123456789012:role/application-deployment/unit-dev-reports-apply"] } }
  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_foreign_key" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-west-2:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-west-2:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }

  }
  expect_failures = [var.job_admission_controllers]
}

run "reject_controller_administrator" {
  command = plan
  variables {
    job_admission_controllers = {
      reports = {
        github         = { repository = "example/platform", environment = "reports:admission" }
        gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
        ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
      }
    }
    administrator_role_arns = ["arn:aws:iam::123456789012:role/job-admission/unit-dev-reports-job-admission"]
  }
  expect_failures = [var.administrator_role_arns]
}

run "two_applications_remain_isolated" {
  command = plan
  variables { job_admission_controllers = {
    reports = {
      github         = { repository = "example/platform", environment = "reports:admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    }

    billing = {
      github         = { repository = "example/platform", environment = "billing:admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/66666666-6666-6666-6666-666666666666"
    }
  } }
  assert {
    condition     = length(aws_iam_role.job_admission) == 2 && local.job_controllers["reports"].gate_pk != local.job_controllers["billing"].gate_pk && local.job_controllers["reports"].prefix_arn != local.job_controllers["billing"].prefix_arn
    error_message = "Multiple registered controllers must remain independently scoped."
  }
}
run "reject_shared_controller_subject" {
  command = plan
  variables { job_admission_controllers = {
    reports = {
      github         = { repository = "example/platform", environment = "reports:admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    }

    billing = {
      github         = { repository = "example/platform", environment = "reports:admission" }
      gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
      ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    }
  } }
  expect_failures = [var.job_admission_controllers]
}

run "catalog_inspection_is_scoped_and_separate_from_gate_writes" {
  command = plan
  variables {
    job_admission_controllers = {
      for app in ["reports", "billing"] : app => {
        github         = { repository = "example/platform", environment = "${app}:admission" }
        gate_cmk_arn   = app == "reports" ? "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333" : "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
        ledger_cmk_arn = app == "reports" ? "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444" : "arn:aws:kms:us-east-1:123456789012:key/66666666-6666-6666-6666-666666666666"
      }
    }
  }
  assert {
    condition = alltrue([
      for reader, policy in merge(
        { coordinator = data.aws_iam_policy_document.coordinator_permissions.statement },
        { for app, doc in data.aws_iam_policy_document.job_admission : app => doc.statement }
        ) : one([for s in policy :
          toset(s.actions) == toset(["kms:DescribeKey"]) &&
          toset(s.resources) == toset(concat([aws_kms_key.coordination.arn], flatten([
            for app, cfg in var.job_admission_controllers : [cfg.gate_cmk_arn, cfg.ledger_cmk_arn] if reader == "coordinator" || reader == app
          ]))) &&
          { for c in s.condition : c.variable => one(c.values) if c.test == "StringEquals" } == {
            "kms:ViaService"    = "dynamodb.us-east-1.amazonaws.com"
            "kms:CallerAccount" = "123456789012"
          } if contains(s.actions, "kms:DescribeKey")
      ])
    ])
    error_message = "Consolidated DescribeKey grants must preserve exact key scope and DynamoDB/account conditions."
  }
  # Compare table/key pairs. A shared catalog key must never create a
  # cross-product of per-application gate keys, gate tables and ledgers.
  assert {
    condition = alltrue([
      for reader, apps in {
        "application/reports" = ["reports"]
        "application/billing" = ["billing"]
        coordinator           = ["reports", "billing"]
        } : toset(flatten([
          for s in data.aws_iam_policy_document.job_admission_read[reader].statement : [
            for c in s.condition : [
              for pk in c.values : "${one(s.resources)}|${pk}"
            ] if c.variable == "dynamodb:LeadingKeys" && c.test == "ForAllValues:StringEquals"
          ] if s.effect == "Allow" && toset(s.actions) == toset(["dynamodb:GetItem", "dynamodb:ConditionCheckItem"])
          ])) == toset(flatten([
          for app in apps : [
            "${local.job_controllers[app].gate_arn}|${local.job_controllers[app].gate_pk}",
            "${local.job_controllers[app].gate_arn}|catalog:v1:current",
            "${local.job_controllers[app].ledger_arn}|${local.job_controllers[app].accounting_pk}",
          ]
      ]))
    ])
    error_message = "Controllers and coordinator must read and condition-check the current catalog only on their own gate tables."
  }
  assert {
    condition = alltrue(flatten([
      for policy in data.aws_iam_policy_document.job_admission_read : [
        for s in policy.statement : length(setsubtract(toset(s.actions), toset([
          "dynamodb:GetItem", "dynamodb:ConditionCheckItem", "dynamodb:DescribeTable",
          "dynamodb:Scan", "kms:Decrypt", "kms:DescribeKey",
        ]))) == 0
      ]
      ])) && alltrue(flatten([
      for policy in data.aws_iam_policy_document.job_admission_read : [
        for s in policy.statement :
        toset(s.actions) == toset(["dynamodb:GetItem", "dynamodb:ConditionCheckItem"]) &&
        length(s.resources) == 1 &&
        length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "ForAllValues:StringEquals"]) == 1 &&
        length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "Null" && one(c.values) == "false"]) == 1
        if contains(s.actions, "dynamodb:GetItem") || contains(s.actions, "dynamodb:ConditionCheckItem")
      ]
    ]))
    error_message = "Catalog inspection must reject missing partition keys and must grant no write actions."
  }
  assert {
    condition = alltrue([
      for s in data.aws_iam_policy_document.coordinator_permissions.statement :
      toset(s.resources) == toset([local.table_arn])
      if contains(s.actions, "dynamodb:UpdateItem") || contains(s.actions, "dynamodb:PutItem")
      ]) && alltrue(flatten([
        for app, policy in data.aws_iam_policy_document.job_admission : [
          for s in policy.statement :
          toset(s.resources) == toset([local.job_controllers[app].gate_arn]) &&
          length([for c in s.condition : c if c.variable == "dynamodb:LeadingKeys" && c.test == "ForAllValues:StringEquals" &&
          toset(c.values) == toset([local.job_controllers[app].gate_pk])]) == 1
          if contains(s.actions, "dynamodb:UpdateItem") || (contains(s.actions, "dynamodb:PutItem") && !contains(s.resources, local.job_controllers[app].ledger_arn))
        ]
    ]))
    error_message = "Neither the coordinator nor a gate controller may publish catalogs."
  }
}
