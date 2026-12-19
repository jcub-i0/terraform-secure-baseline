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


run "runtime_boundaries_and_exact_role_authority" {
  command = plan

  assert {
    condition = (
      length(aws_iam_policy.runtime_policy_reads) == 1 &&
      length(jsondecode(aws_iam_policy.runtime_policy_reads[0].policy).Statement) == 1 &&
      alltrue([for s in jsondecode(aws_iam_policy.runtime_policy_reads[0].policy).Statement : (
        s.Sid == "ReadApprovedRuntimePolicies" && s.Effect == "Allow" &&
        toset(s.Action) == toset(["iam:GetPolicy", "iam:GetPolicyVersion", "iam:ListPolicyVersions"]) &&
        toset(s.Resource) == setunion(
          toset([for name in keys(var.runtime_roles) : "arn:aws:iam::123456789012:policy/application-runtime/${name}-boundary"]),
          toset(["arn:aws:iam::123456789012:policy/application/archive-data"])
        )
      )]) &&
      alltrue([for policy in values(aws_iam_policy.runtime_iam) : alltrue([
        for s in jsondecode(policy.policy).Statement : try(s.Sid, "") != "ReadApprovedRuntimePolicies"
      ])])
    )
    error_message = "Only the shared read grant may list the exact runtime boundaries and approved managed policies, without any write access."
  }

  assert {
    condition = (
      toset(keys(aws_iam_policy.runtime_boundary)) == toset(keys(var.runtime_roles)) &&
      alltrue([for name, policy in aws_iam_policy.runtime_boundary : (
        policy.path == "/application-runtime/" && policy.name == "${name}-boundary" &&
        jsondecode(policy.policy).Statement[0].Effect == "Deny"
      )])
    )
    error_message = "Every approved runtime role needs its own independently owned ceiling policy."
  }

  assert {
    condition = (
      { for s in flatten([for doc in values(data.aws_iam_policy_document.runtime_role_management) : jsondecode(doc.json).Statement]) : s.Resource => s.Condition.ArnEquals["iam:PermissionsBoundary"] if contains(flatten([s.Action]), "iam:CreateRole") } == {
        for name in keys(var.runtime_roles) :
        "arn:aws:iam::123456789012:role/${name}" => "arn:aws:iam::123456789012:policy/application-runtime/${name}-boundary"
      } &&
      alltrue([for s in flatten([for doc in values(data.aws_iam_policy_document.runtime_role_management) : jsondecode(doc.json).Statement]) : (
        s.Condition.ArnEquals["iam:PermissionsBoundary"] == "arn:aws:iam::123456789012:policy/application-runtime/${split("/", s.Resource)[1]}-boundary"
      ) if s.Effect == "Allow" && (contains(flatten([s.Action]), "iam:PutRolePolicy") || contains(flatten([s.Action]), "iam:UpdateAssumeRolePolicy"))]) &&
      alltrue([for s in jsondecode(data.aws_iam_policy_document.runtime_iam["plan"].json).Statement : alltrue([for action in flatten([s.Action]) : startswith(action, "iam:Get") || startswith(action, "iam:List")]) if s.Effect == "Allow"])
    )
    error_message = "Apply must pair exact roles with their own boundaries; Plan must remain read-only."
  }

  assert {
    condition = (
      { for s in jsondecode(data.aws_iam_policy_document.runtime_iam["apply"].json).Statement : s.Condition.StringEquals["iam:PassedToService"] => toset(flatten([s.Resource])) if s.Action == "iam:PassRole" } == {
        "lambda.amazonaws.com" = toset(["arn:aws:iam::123456789012:role/unit-dev-demo-job-broker-execution"])
        "ecs-tasks.amazonaws.com" = toset([
          "arn:aws:iam::123456789012:role/unit-dev-demo-archive-ecs-execution", "arn:aws:iam::123456789012:role/unit-dev-demo-archive-ecs-task",
        ])
        "scheduler.amazonaws.com" = toset(["arn:aws:iam::123456789012:role/unit-dev-demo-archive-scheduler-execution"])
      } &&
      alltrue([for s in flatten([for doc in values(data.aws_iam_policy_document.runtime_role_management) : jsondecode(doc.json).Statement]) : (
        s.Resource == "arn:aws:iam::123456789012:role/unit-dev-demo-archive-ecs-task" &&
        s.Condition.ArnEquals["iam:PolicyARN"] == "arn:aws:iam::123456789012:policy/application/archive-data"
      ) if contains(flatten([s.Action]), "iam:AttachRolePolicy")])
    )
    error_message = "PassRole must select the correct service, exclude launchers, and managed-policy attachments must stay approved and role-specific."
  }
}

run "scoped_lambda_artifact_and_encryption" {
  command = plan

  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Sid => s }["BrokerFunctionConfiguration"].Resource == "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Sid => s }["BrokerMappingConfiguration"].Condition.ArnEquals["lambda:FunctionArn"] == "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Sid => s }["ReadApprovedArtifactVersion"].Condition.StringEquals["s3:VersionId"] == "approved-version-1" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Sid => s }["ReadApprovedArtifactVersion"].Resource == "arn:aws:s3:::unit-protected-artifacts/broker/release.zip" &&
      !contains(flatten([for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Action]), "lambda:AddPermission") &&
      !contains(flatten([for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Action]), "lambda:InvokeFunction") &&
      !contains(flatten([for s in jsondecode(data.aws_iam_policy_document.broker_lambda[mode].json).Statement : s.Action]), "s3:PutObject")
    )])
    error_message = "Lambda grants must stay on the broker and its mappings, pin the read-only artifact, and omit invocation or resource-policy grants."
  }

  assert {
    condition = (
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda["apply"].json).Statement : s.Sid => s }["CreateBrokerMappings"].Resource == "*" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda["apply"].json).Statement : s.Sid => s }["CreateBrokerMappings"].Condition.ArnEquals["lambda:FunctionArn"] == "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda["apply"].json).Statement : s.Sid => s }["LambdaEnvironmentServiceGrant"].Condition.Bool["kms:GrantIsForAWSResource"] == "true" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda["apply"].json).Statement : s.Sid => s }["LambdaEnvironmentServiceGrant"].Condition.StringEquals["kms:ViaService"] == "lambda.us-east-1.amazonaws.com" &&
      { for s in jsondecode(data.aws_iam_policy_document.broker_lambda["apply"].json).Statement : s.Sid => s }["DecryptApprovedArtifactThroughS3"].Condition.StringEquals["kms:ViaService"] == "s3.us-east-1.amazonaws.com"
    )
    error_message = "Mapping creation needs the exact function condition; KMS access must remain service-mediated."
  }
}

run "deployment_ceiling_and_grants_remain_separate" {
  command = plan
  override_resource {
    target          = aws_iam_policy.deployment_boundary["apply"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-apply-boundary" }
  }
  override_resource {
    target          = aws_iam_policy.deployment_boundary["plan"]
    override_during = plan
    values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/unit-dev-demo-plan-boundary" }
  }
  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment_boundary[mode].arn &&
      aws_iam_role_policy_attachment.deployment[mode].policy_arn == aws_iam_policy.deployment[mode].arn &&
      aws_iam_role_policy_attachment.deployment[mode].policy_arn != aws_iam_policy.deployment_boundary[mode].arn &&
      aws_iam_role_policy_attachment.runtime_iam[mode].role == aws_iam_role.deployment[mode].name &&
      aws_iam_role_policy_attachment.broker_lambda[mode].role == aws_iam_role.deployment[mode].name &&
      length(aws_iam_role_policy_attachment.runtime_role_management) == length(aws_iam_policy.runtime_role_management) &&
      alltrue([for attachment in values(aws_iam_role_policy_attachment.runtime_role_management) : attachment.role == aws_iam_role.deployment["apply"].name]) &&
      alltrue([for policy in values(aws_iam_policy.runtime_role_management) : length(jsonencode(jsondecode(policy.policy))) <= 6144]) &&
      alltrue([for policy in [aws_iam_policy.deployment[mode].policy, aws_iam_policy.deployment_boundary[mode].policy, aws_iam_policy.runtime_iam[mode].policy, aws_iam_policy.runtime_policy_reads[0].policy, aws_iam_policy.broker_lambda[mode].policy] : length(jsonencode(jsondecode(policy))) <= 6144]) &&
      alltrue([for action in ["iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy*", "sts:AssumeRole", "ecs:RunTask", "lambda:Invoke*"] : contains(flatten([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement : s.Action if s.Effect == "Deny"]), action)])
    )])
    error_message = "The ceiling must not become an identity grant; all exact grants/denials must survive within policy limits. Ceiling sizes: ${length(aws_iam_policy.deployment_boundary["plan"].policy)}/${length(aws_iam_policy.deployment_boundary["apply"].policy)}."
  }
}

run "reject_foreign_role_namespace" {
  command = plan
  variables {
    broker_lambda = null
    runtime_roles = { "other-app-archive-ecs-task" = var.runtime_roles["unit-dev-demo-archive-ecs-task"] }
  }
  expect_failures = [var.runtime_roles]
}

run "multiple_jobs_with_longer_names_fit_policy_limits" {
  command = plan
  variables {
    foundation_contract_parameter_name = "/tf-secure-baseline/staging/contracts/foundation/v1"
    ecs_task_infrastructure            = { job_keys = ["a", "b"] }
    broker_completion_delivery         = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms" }
    scheduler_infrastructure = {
      schedule_keys   = ["a", "b"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }
    name_prefix = "tf-secure-baseline-staging-customer-one"
    runtime_roles = {
      for suffix in [
        "job-broker-execution", "a-launcher", "a-ecs-execution", "a-ecs-task", "a-scheduler-execution",
        "b-launcher", "b-ecs-execution", "b-ecs-task", "b-scheduler-execution",
      ] : "tf-secure-baseline-staging-customer-one-${suffix}" => var.runtime_roles["unit-dev-demo-archive-ecs-task"]
    }
  }
  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 9 && length(aws_iam_policy.runtime_role_management) == 3 &&
      length([for s in jsondecode(aws_iam_policy.deployment_boundary["plan"].policy).Statement : s if s.Action == "ssm:GetParameter" && s.Resource == "arn:aws:ssm:us-east-1:123456789012:parameter/tf-secure-baseline/staging/contracts/foundation/v1"]) == 1 &&
      !strcontains(aws_iam_policy.deployment_boundary["apply"].policy, "ssm:") &&
      alltrue([for policy in concat(values(aws_iam_policy.deployment), values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.runtime_boundary), values(aws_iam_policy.runtime_iam), aws_iam_policy.runtime_policy_reads, values(aws_iam_policy.runtime_role_management), values(aws_iam_policy.broker_lambda), values(aws_iam_policy.broker_completion_delivery), values(aws_iam_policy.scheduler_infrastructure), values(aws_iam_policy.ecs_task_infrastructure)) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    )
    error_message = "Multiple independently bounded jobs must retain exact grants while fitting managed-policy size limits. Apply ceiling: ${length(aws_iam_policy.deployment_boundary["apply"].policy)}."
  }
}

run "reject_wildcard_role_namespace" {
  command = plan
  variables {
    broker_lambda = null
    runtime_roles = { "unit-dev-demo-*-ecs-task" = var.runtime_roles["unit-dev-demo-archive-ecs-task"] }
  }
  expect_failures = [var.runtime_roles]
}

run "reject_unapproved_managed_policy_scope" {
  command = plan
  variables {
    runtime_roles = merge(var.runtime_roles, {
      "unit-dev-demo-archive-ecs-task" = merge(var.runtime_roles["unit-dev-demo-archive-ecs-task"], { managed_policy_arns = ["arn:aws:iam::123456789012:policy/*"] })
    })
  }
  expect_failures = [var.runtime_roles]
}

run "reject_lambda_without_broker_identity" {
  command = plan
  variables {
    runtime_roles = { "unit-dev-demo-archive-ecs-task" = var.runtime_roles["unit-dev-demo-archive-ecs-task"] }
  }
  expect_failures = [var.broker_lambda]
}

run "reject_unversioned_artifact" {
  command = plan
  variables {
    broker_lambda = merge(var.broker_lambda, { artifact = merge(var.broker_lambda.artifact, { version_id = "null" }) })
  }
  expect_failures = [var.broker_lambda]
}

run "reject_backend_key_for_lambda" {
  command = plan
  variables {
    broker_lambda = merge(var.broker_lambda, { environment_cmk_arn = var.backend.cmk_arn })
  }
  expect_failures = [var.broker_lambda]
}

run "runtime_boundaries_restrict_invocation_and_launcher_assumption" {
  command = plan

  variables {
    # Deliberately permissive fixtures prove the mandatory Deny statements
    # survive alongside an Allow. These are not deployment recommendations.
    runtime_roles = {
      for name, role in merge(var.runtime_roles, {
        "unit-dev-demo-report-launcher" = var.runtime_roles["unit-dev-demo-archive-launcher"]
        }) : name => merge(role, {
        boundary_policy_json = jsonencode({
          Version = "2012-10-17"
          Statement = [{
            Sid      = "ApprovedApplicationPermissions"
            Effect   = "Allow"
            Action   = ["s3:GetObject", "sts:AssumeRole", "lambda:InvokeFunction"]
            Resource = "*"
          }]
        })
      })
    }
  }

  assert {
    condition = alltrue([for policy in values(aws_iam_policy.runtime_boundary) : (
      length(jsondecode(policy.policy).Statement) == 3 &&
      length([for s in jsondecode(policy.policy).Statement : s if(
        try(s.Sid, "") == "ApprovedApplicationPermissions" && s.Effect == "Allow" &&
        toset(flatten([s.Action])) == toset(["s3:GetObject", "sts:AssumeRole", "lambda:InvokeFunction"]) &&
        s.Resource == "*"
      )]) == 1 &&
      length([for s in jsondecode(policy.policy).Statement : s if(
        s.Effect == "Deny" && toset(flatten([s.Action])) == toset(["lambda:Invoke*"]) &&
        toset(flatten([s.Resource])) == toset([
          "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker",
          "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker:*",
        ]) && !can(s.Condition)
      )]) == 1
    )])
    error_message = "Every registered runtime boundary must preserve the approved Allow and deny direct broker invocation, including versions and aliases."
  }

  assert {
    condition = alltrue([for name, policy in aws_iam_policy.runtime_boundary : (
      length([for s in jsondecode(policy.policy).Statement : s if(
        s.Effect == "Deny" && toset(flatten([s.Action])) == toset(["sts:AssumeRole"]) &&
        toset(flatten([s.Resource])) == toset([
          "arn:aws:iam::123456789012:role/unit-dev-demo-archive-launcher",
          "arn:aws:iam::123456789012:role/unit-dev-demo-report-launcher",
        ]) &&
        try(jsonencode(s.Condition), "{}") == (name == "unit-dev-demo-job-broker-execution" ? jsonencode({
          ArnNotEqualsIfExists = {
            "lambda:SourceFunctionArn" = "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker"
          }
        }) : "{}")
      )]) == 1
    )])
    error_message = "Only the broker may escape the launcher-assumption Deny, using its exact unqualified function ARN; missing or different source context is denied."
  }
}

run "runtime_boundary_composition_preserves_caller_statement_ids" {
  command = plan

  variables {
    runtime_roles = {
      for name, role in var.runtime_roles : name => merge(role, {
        boundary_policy_json = jsonencode({
          Version = "2012-10-17"
          Statement = [
            {
              Sid      = "DenyDirectBrokerInvocation"
              Effect   = "Allow"
              Action   = ["lambda:Invoke*", "sts:AssumeRole"]
              Resource = "*"
            },
            {
              Sid      = "DenyUnauthorizedLauncherAssumption"
              Effect   = "Deny"
              Action   = "s3:DeleteObject"
              Resource = "arn:aws:s3:::unit-approved-data/*"
            },
          ]
        })
      })
    }
  }

  assert {
    condition = alltrue([for policy in values(aws_iam_policy.runtime_boundary) : (
      length(jsondecode(policy.policy).Statement) == 4 &&
      length([for s in jsondecode(policy.policy).Statement : s if(
        try(s.Sid, "") == "DenyDirectBrokerInvocation" && s.Effect == "Allow" &&
        toset(flatten([s.Action])) == toset(["lambda:Invoke*", "sts:AssumeRole"]) && s.Resource == "*"
      )]) == 1 &&
      length([for s in jsondecode(policy.policy).Statement : s if(
        try(s.Sid, "") == "DenyUnauthorizedLauncherAssumption" && s.Effect == "Deny" &&
        s.Action == "s3:DeleteObject" && s.Resource == "arn:aws:s3:::unit-approved-data/*"
      )]) == 1 &&
      toset(flatten([for s in jsondecode(policy.policy).Statement : s.Action if try(s.Sid, "") == "" && s.Effect == "Deny"])) == toset(["lambda:Invoke*", "sts:AssumeRole"])
    )])
    error_message = "Composition must retain both caller Allow and Deny statements while adding mandatory restrictions that cannot collide with caller statement IDs."
  }
}

run "oversized_task_boundary_fails_without_protected_deployment" {
  command = plan
  variables {
    runtime_roles = merge(var.runtime_roles, {
      "unit-dev-demo-archive-ecs-task" = merge(var.runtime_roles["unit-dev-demo-archive-ecs-task"], {
        boundary_policy_json = jsonencode({
          Version = "2012-10-17"
          Statement = [{
            Effect   = "Deny"
            Action   = "s3:GetObject"
            Resource = [for i in range(108) : "arn:aws:s3:::extra-denied-bucket/blocked-document-${i}"]
          }]
        })
      })
    })
  }
  expect_failures = [aws_iam_policy.runtime_boundary["unit-dev-demo-archive-ecs-task"]]
}

run "runtime_boundary_without_launchers" {
  command = plan

  variables {
    broker_lambda = null
    runtime_roles = {
      "unit-dev-demo-archive-ecs-task" = var.runtime_roles["unit-dev-demo-archive-ecs-task"]
    }
  }

  assert {
    condition = alltrue([for policy in values(aws_iam_policy.runtime_boundary) : (
      length(jsondecode(policy.policy).Statement) == 2 &&
      length([for s in jsondecode(policy.policy).Statement : s if s.Effect == "Deny" && s.Action == "*" && s.Resource == "*"]) == 1 &&
      length([for s in jsondecode(policy.policy).Statement : s if(
        s.Effect == "Deny" && s.Action == "lambda:Invoke*" &&
        toset(flatten([s.Resource])) == toset([
          "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker",
          "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker:*",
        ])
      )]) == 1
    )])
    error_message = "Without registered launchers, preserve the caller ceiling and broker invocation restriction without emitting an empty launcher-resource statement."
  }
}

run "empty_runtime_roles_preserve_backend_only_deployment" {
  command = plan

  variables {
    runtime_roles         = {}
    broker_lambda         = null
    broker_infrastructure = null
  }

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 0 &&
      length(data.aws_iam_policy_document.runtime_boundary) == 0 &&
      length(aws_iam_policy.runtime_policy_reads) == 0 &&
      length(aws_iam_role_policy_attachment.runtime_policy_reads) == 0 &&
      length(aws_iam_policy.deployment_boundary) == 0 &&
      length(aws_iam_policy.ecs_task_infrastructure) == 0 &&
      length(aws_iam_role_policy_attachment.ecs_task_infrastructure) == 0 &&
      length(aws_iam_policy.scheduler_infrastructure) == 0 &&
      length(aws_iam_role_policy_attachment.scheduler_infrastructure) == 0 &&
      length(output.runtime_permissions_boundary_arns) == 0 &&
      alltrue([for mode in ["plan", "apply"] : aws_iam_role.deployment[mode].permissions_boundary == aws_iam_policy.deployment[mode].arn])
    )
    error_message = "Backend-only deployments must retain their existing boundaries and create no runtime policies."
  }
}

run "compact_boundary_preserves_sensitive_conditions" {
  command = plan
  variables {
    ecs_task_infrastructure    = { job_keys = ["archive"] }
    broker_completion_delivery = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms" }
    scheduler_infrastructure = {
      schedule_keys   = ["archive"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }
  }

  assert {
    condition = alltrue([for mode in ["plan", "apply"] : (
      alltrue([for s in jsondecode(data.aws_iam_policy_document.backend_permissions[mode].json).Statement :
        contains(jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement, { for k, v in s : k => v if k != "Sid" })
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement :
        alltrue([for a in flatten([s.Action]) : a != "*" && !can(regex("^[^:]+:\\*$", a))]) if s.Effect == "Allow"
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement :
        toset(flatten([s.Action])) == toset(["lambda:ListTags"]) if s.Effect == "Allow" && contains(flatten([s.Resource]), "arn:aws:lambda:us-east-1:123456789012:event-source-mapping:*")
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary[mode].policy).Statement :
        try(s.Condition.ArnEquals["lambda:FunctionArn"], "") == "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-demo-job-broker" if contains(flatten([s.Action]), mode == "apply" ? "lambda:*EventSourceMapping" : "lambda:GetEventSourceMapping")
      ])
    )])
    error_message = "Compaction must preserve exact backend statements and function-bound mapping operations without adding broad service permissions or mapping tag writes."
  }

  assert {
    condition = (
      length([for s in jsondecode(aws_iam_policy.deployment_boundary["apply"].policy).Statement : s if contains(flatten([s.Action]), "iam:PassRole")]) == 3 &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary["apply"].policy).Statement :
        contains(["lambda.amazonaws.com", "ecs-tasks.amazonaws.com", "scheduler.amazonaws.com"], try(s.Condition.StringEquals["iam:PassedToService"], "")) if contains(flatten([s.Action]), "iam:PassRole")
      ]) &&
      alltrue([for s in jsondecode(aws_iam_policy.deployment_boundary["apply"].policy).Statement :
        try(s.Condition.ArnLike["iam:PermissionsBoundary"], "") == "arn:aws:iam::123456789012:policy/application-runtime/unit-dev-demo-*-boundary" if contains(flatten([s.Action]), "iam:CreateRole") || contains(flatten([s.Action]), "iam:PutRolePermissionsBoundary")
      ])
    )
    error_message = "Service-specific PassRole and required runtime-boundary conditions must stay separate from unconditional configuration operations."
  }
}

run "seven_jobs_and_five_schedules_fit_managed_policy_limits" {
  command = plan

  variables {
    name_prefix                        = "demo-staging-application"
    environment                        = "staging"
    foundation_contract_parameter_name = "/demo/staging/contracts/foundation/v1"
    retirement_environment             = "application-staging-retire"
    retirement_plan_environment        = "application-staging-retire-plan"
    broker_completion_delivery         = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms" }
    ecs_task_infrastructure = {
      job_keys = ["scan", "parse", "relay", "cleanup", "extract", "migrate", "operator"]
    }
    scheduler_infrastructure = {
      schedule_keys   = ["scan", "parse", "relay", "cleanup", "extract"]
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:unit-approved-alarms"
    }

    # Mirror application_jobs role names. Reuse the deny-all fixture with no
    # extra managed policies to isolate the cost of the role inventory alone.
    runtime_roles = {
      for suffix in concat(
        ["job-broker-execution"],
        flatten([for job in ["scan", "parse", "relay", "cleanup", "extract", "migrate", "operator"] : [
          "${job}-ecs-execution", "${job}-ecs-task", "${job}-launcher"
        ]]),
        [for schedule in ["scan", "parse", "relay", "cleanup", "extract"] : "${schedule}-scheduler-execution"]
      ) : "demo-staging-application-${suffix}" => var.runtime_roles["unit-dev-demo-archive-launcher"]
    }
  }

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 27 &&
      { for s in jsondecode(aws_iam_policy.runtime_iam["apply"].policy).Statement :
        s.Condition.StringEquals["iam:PassedToService"] => toset(flatten([s.Resource])) if s.Action == "iam:PassRole"
        } == {
        "lambda.amazonaws.com" = toset(["arn:aws:iam::123456789012:role/${var.name_prefix}-job-broker-execution"])
        "ecs-tasks.amazonaws.com" = toset(flatten([for job in var.ecs_task_infrastructure.job_keys : [
          "arn:aws:iam::123456789012:role/${var.name_prefix}-${job}-ecs-execution",
          "arn:aws:iam::123456789012:role/${var.name_prefix}-${job}-ecs-task"
        ]]))
        "scheduler.amazonaws.com" = toset([for key in var.scheduler_infrastructure.schedule_keys :
          "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-scheduler-execution"
        ])
      }
    )
    error_message = "Keep 27 runtime boundaries and pass only the exact broker, ECS and Scheduler roles to their respective services."
  }

  assert {
    condition = alltrue([for policy in concat(
      values(aws_iam_policy.deployment), values(aws_iam_policy.deployment_boundary),
      values(aws_iam_policy.runtime_boundary), values(aws_iam_policy.runtime_role_management),
      values(aws_iam_policy.broker_lambda), values(aws_iam_policy.broker_completion_delivery),
      values(aws_iam_policy.scheduler_infrastructure), values(aws_iam_policy.ecs_task_infrastructure)
    ) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = "Every supporting managed policy and permissions boundary must fit within 6,144 characters."
  }

  assert {
    condition = alltrue([for policy in concat(values(aws_iam_policy.runtime_iam), aws_iam_policy.runtime_policy_reads) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = format(
      "Runtime IAM managed policy limit is 6,144 characters. Plan/Apply grants: %d/%d. Shared reads: %d. Separate Plan/Apply permissions boundaries: %d/%d.",
      length(jsonencode(jsondecode(aws_iam_policy.runtime_iam["plan"].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.runtime_iam["apply"].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.runtime_policy_reads[0].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["plan"].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["apply"].policy)))
    )
  }
}
