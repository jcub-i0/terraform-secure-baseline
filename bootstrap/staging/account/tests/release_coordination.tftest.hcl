mock_provider "aws" {
  mock_data "aws_iam_policy_document" { defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" } }
  mock_data "aws_caller_identity" { defaults = { account_id = "123456789012" } }
  mock_data "aws_partition" { defaults = { partition = "aws", dns_suffix = "amazonaws.com" } }
  mock_data "aws_region" { defaults = { region = "us-east-1" } }
}
variables {
  cloud_name          = "unit"
  environment         = "staging"
  primary_region      = "us-east-1"
  enable_github_oidc  = true
  owner_github        = "example"
  repo_github         = "platform"
  tf_state_bucket_arn = "arn:aws:s3:::unit-foundation-state"
}
override_resource {
  target          = module.platform_github_iam[0].aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
run "absent_by_default" {
  command = plan
  assert {
    condition     = length(module.release_coordination) == 0 && output.release_coordination == null && output.release_plan_artifacts == null && output.release_operator == null && output.job_admission_controllers == {} && output.job_recovery == {}
    error_message = "Existing roots must not gain coordination infrastructure by default."
  }
}
run "configured_bootstrap_ownership" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  assert {
    condition     = length(module.release_coordination) == 1 && output.release_coordination.table_name == "unit-staging-release-coordination" && output.release_coordination.foundation_contract_parameter_name == "/unit/staging/contracts/foundation/v1" && keys(output.release_plan_artifacts.applications) == ["reports"]
    error_message = "Bootstrap must forward its own environment scope and registered application trust to the coordinator."
  }
}
run "reject_missing_account_provider" {
  command = plan
  variables {
    enable_github_oidc   = false
    release_coordination = { github = { repository = "example/platform", environment = "staging-coordinator" }, administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"] }
  }
  expect_failures = [var.release_coordination]
}
run "reject_foundation_execution_subject" {
  command = plan
  variables {
    release_coordination = { github = { repository = "example/platform", environment = "staging-plan" }, administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"] }
  }
  expect_failures = [var.release_coordination]
}
run "reject_state_bucket_reuse" {
  command = plan
  variables {
    release_coordination = { github = { repository = "example/platform", environment = "staging-coordinator" }, administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"], artifact_bucket_name = "unit-foundation-state" }
  }
  expect_failures = [var.release_coordination]
}

run "foundation_artifact_opt_in" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                       = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns      = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      foundation_artifacts_enabled = true
    }
  }
  assert {
    condition     = output.release_plan_artifacts.foundation.key_prefix == "foundation-plans/"
    error_message = "Account bootstrap must opt into the existing foundation Plan/Apply subjects and separate artifact prefix."
  }
}

run "foundation_artifacts_require_protected_apply_environment" {
  command = plan
  variables {
    environment_apply_github = null
    release_coordination = {
      github                       = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns      = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      foundation_artifacts_enabled = true
    }
  }
  expect_failures = [var.release_coordination]
}

run "optional_operator_wiring" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      operator_github         = { repository = "example/platform", environment = "staging-operator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
  }
  assert {
    condition     = output.release_operator.github.environment == "staging-operator" && output.release_operator.evidence_key_prefix == "operator-evidence/"
    error_message = "The account root must forward optional operator trust and expose its scoped evidence prefix."
  }
}

run "reject_operator_foundation_plan_subject_without_transport" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      operator_github         = { repository = "example/platform", environment = "staging-plan" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_operator_foundation_apply_subject_without_transport" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      operator_github         = { repository = "example/platform", environment = "staging" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
  }
  expect_failures = [var.release_coordination]
}

run "optional_broker_publisher_wiring" {
  command = plan
  variables {
    release_coordination = {
      github                     = { repository = "example/platform", environment = "staging-coordinator" }
      broker_artifact_publishers = { reports = { repository = "example/platform", environment = "reports-staging-publish" } }
      administrator_role_arns    = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  assert {
    condition     = output.broker_artifact_publishers["reports"].key_prefix == "broker-artifacts/reports/" && output.broker_artifact_publishers["reports"].approved_package == null
    error_message = "The root must register a candidate publisher without promoting any package."
  }
}

run "reject_publisher_foundation_plan_subject" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                     = { repository = "example/platform", environment = "staging-coordinator" }
      broker_artifact_publishers = { reports = { repository = "example/platform", environment = "staging-plan" } }
      administrator_role_arns    = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_publisher_foundation_apply_subject" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                     = { repository = "example/platform", environment = "staging-coordinator" }
      broker_artifact_publishers = { reports = { repository = "example/platform", environment = "staging" } }
      administrator_role_arns    = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "job_admission_wiring" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "reports-staging-admission" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  assert {
    condition     = output.job_admission_controllers["reports"].evidence_key_prefix == "job-admission-evidence/reports/" && output.job_admission_controllers["reports"].gate_table_arn == "arn:aws:dynamodb:us-east-1:123456789012:table/unit-staging-reports-job-admission-gate"
    error_message = "Account bootstrap must forward controller ownership and application-specific table references."
  }
}

run "reject_controller_foundation_plan_subject" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "staging-plan" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_controller_foundation_apply_subject" {
  command = plan
  variables {
    environment_apply_github = "staging"
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "staging" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "job_recovery_wiring" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_recovery = {
        reports = {
          github      = { repository = "example/platform", inspection_environment = "reports-recovery-inspect", mutation_environment = "reports-recovery-mutate" }
          cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
        }
      }
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "reports-staging-admission" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  assert {
    condition     = output.job_recovery["reports"].evidence_key_prefix == "job-recovery-evidence/reports/" && output.job_recovery["reports"].github.inspection_environment != output.job_recovery["reports"].github.mutation_environment
    error_message = "Account roots must forward distinct recovery identities without activation."
  }
}

run "reject_recovery_inspection_foundation_subject" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_recovery = {
        reports = {
          github      = { repository = "example/platform", inspection_environment = "staging-plan", mutation_environment = "reports-recovery-mutate" }
          cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
        }
      }
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "reports-staging-admission" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_recovery_mutation_foundation_subject" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "staging-coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/BootstrapAdministrator"]
      job_recovery = {
        reports = {
          github      = { repository = "example/platform", inspection_environment = "reports-recovery-inspect", mutation_environment = "staging-plan" }
          cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/shared"
        }
      }
      job_admission_controllers = {
        reports = {
          github         = { repository = "example/platform", environment = "reports-staging-admission" }
          gate_cmk_arn   = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
          ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
        }
      }
    }
    application_deployments = {
      reports = {
        github  = { repository = "example/platform", plan_environment = "reports-staging-plan", apply_environment = "reports-staging-apply" }
        backend = { bucket_arn = "arn:aws:s3:::reports-state", state_object_arn = "arn:aws:s3:::reports-state/application.tfstate", lock_object_arn = "arn:aws:s3:::reports-state/application.tfstate.tflock", cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111" }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "coordination_recovery_defaults_empty" {
  command = plan
  variables {
    release_coordination = {
      github                  = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns = ["arn:aws:iam::123456789012:role/Administrator"]
    }
  }
  assert {
    condition     = length(output.release_coordination.access_recovery_role_arns) == 0
    error_message = "Existing callers must not receive recovery grants implicitly."
  }
}

run "coordination_recovery_forwarded_and_protected" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/ExistingRecovery"]
    }
  }
  assert {
    condition = (
      output.release_coordination.access_recovery_role_arns == toset(["arn:aws:iam::123456789012:role/ExistingRecovery"]) &&
      contains(local.foundation_retirement_protected, "arn:aws:iam::123456789012:role/ExistingRecovery") &&
      length(module.access_recovery) == 0 &&
      alltrue([for subject in local.retirement_existing_subjects : startswith(subject, "repo:")])
    )
    error_message = "The root must forward and protect an externally supplied recovery role without creating it or mixing ARNs into OIDC subjects."
  }
}

run "reject_platform_execution_as_access_recovery" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/${var.cloud_name}-${var.environment}-github-apply-role"]
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_image_publisher_as_access_recovery" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/${var.cloud_name}-${var.environment}-github-image-publisher-role"]
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_foundation_retirement_as_access_recovery" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/foundation-retirement/${var.cloud_name}-${var.environment}-foundation-retire"]
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_application_execution_as_access_recovery" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/${var.cloud_name}-${var.environment}-reports-apply"]
    }
    application_deployments = {
      reports = {
        github = { repository = "example/platform", plan_environment = "reports-plan", apply_environment = "reports-apply" }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-reports-state"
          state_object_arn = "arn:aws:s3:::unit-reports-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-reports-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  expect_failures = [var.release_coordination]
}

run "reject_application_retirement_as_access_recovery" {
  command = plan
  variables {
    release_coordination = {
      github                    = { repository = "example/platform", environment = "coordinator" }
      administrator_role_arns   = ["arn:aws:iam::123456789012:role/Administrator"]
      access_recovery_role_arns = ["arn:aws:iam::123456789012:role/application-deployment/${var.cloud_name}-${var.environment}-reports-retire-plan"]
    }
    application_deployments = {
      reports = {
        github = { repository = "example/platform", plan_environment = "reports-plan", apply_environment = "reports-apply" }
        backend = {
          bucket_arn       = "arn:aws:s3:::unit-reports-state"
          state_object_arn = "arn:aws:s3:::unit-reports-state/application.tfstate"
          lock_object_arn  = "arn:aws:s3:::unit-reports-state/application.tfstate.tflock"
          cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
        }
      }
    }
  }
  expect_failures = [var.release_coordination]
}
