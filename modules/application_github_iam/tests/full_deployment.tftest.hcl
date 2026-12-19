# Exercise all protected scopes together. The API has its own ECS role pair,
# service and family. No job, ingress or service creation authority is implied.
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

# Make the boundary bindings observable in a plan without applying anything.
override_resource {
  target          = aws_iam_policy.protected_boundary["security"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/demo-staging-application-security-boundary" }
}
override_resource {
  target          = aws_iam_policy.protected_boundary["release"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/demo-staging-application-release-boundary" }
}
override_resource {
  target          = aws_iam_policy.protected_boundary["promotion"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/demo-staging-application-promotion-boundary" }
}
override_resource {
  target          = aws_iam_policy.protected_boundary["retire"]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/application-deployment/demo-staging-application-retire-boundary" }
}

variables {
  name_prefix                        = "demo-staging-application"
  environment                        = "staging"
  oidc_provider_arn                  = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  foundation_contract_parameter_name = "/demo/staging/contracts/foundation/v1"
  retirement_environment             = "application-staging-retire"
  retirement_plan_environment        = "application-staging-retire-plan"
  github = {
    repository        = "example/platform"
    plan_environment  = "application-staging-plan"
    apply_environment = "application-staging-apply"
  }

  protected_deployment = {
    security  = { environment = "staging-security", workflow_ref = "example/platform/.github/workflows/security.yml@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }
    release   = { environment = "staging-release", workflow_ref = "example/platform/.github/workflows/release.yml@bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }
    promotion = { environment = "staging-promotion", workflow_ref = "example/platform/.github/workflows/promotion.yml@cccccccccccccccccccccccccccccccccccccccc" }
    service = {
      key         = "api"
      cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/demo-staging-ecs"
      subnet_ids  = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
    }
  }

  # Use the dedicated state bucket and versioned publication path shapes.
  # Both contribute to the serialized deployment boundaries.
  backend = {
    bucket_arn       = "arn:aws:s3:::demo-staging-application-123456789012-state"
    state_object_arn = "arn:aws:s3:::demo-staging-application-123456789012-state/application.tfstate"
    lock_object_arn  = "arn:aws:s3:::demo-staging-application-123456789012-state/application.tfstate.tflock"
    cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
  }
  broker_infrastructure = {
    execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
    broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
  }
  broker_lambda = {
    environment_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444"
    artifact = {
      object_arn = "arn:aws:s3:::demo-staging-123456789012-release-plans/broker-artifacts/application/12345678901/1/broker.zip"
      version_id = "0123456789abcdef0123456789abcdef"
      cmk_arn    = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
    }
  }
  evidence_capture = {
    bucket     = "demo-staging-123456789012-release-plans"
    prefix     = "job-recovery-evidence/application/captures/"
    kms_key_id = "arn:aws:kms:us-east-1:123456789012:key/55555555-5555-5555-5555-555555555555"
  }
  broker_completion_delivery = { alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:demo-staging-secops" }
  ecs_task_infrastructure = {
    job_keys = ["scan", "parse", "relay", "cleanup", "extract", "migrate", "operator"]
  }
  scheduler_infrastructure = {
    schedule_keys   = ["scan", "parse", "relay", "cleanup", "extract"]
    alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:demo-staging-secops"
  }

  # Most runs isolate deployment policy sizing with deny-only runtime inputs.
  # The capacity tests below also exercise a representative broker ceiling.
  runtime_roles = {
    for suffix in concat(
      ["job-broker-execution", "api-ecs-execution", "api-ecs-task"],
      flatten([for job in ["scan", "parse", "relay", "cleanup", "extract", "migrate", "operator"] : [
        "${job}-ecs-execution", "${job}-ecs-task", "${job}-launcher"
      ]]),
      [for key in ["scan", "parse", "relay", "cleanup", "extract"] : "${key}-scheduler-execution"]
      ) : "demo-staging-application-${suffix}" => {
      boundary_policy_json = jsonencode({
        Version   = "2012-10-17"
        Statement = [{ Effect = "Deny", Action = "*", Resource = "*" }]
      })
      managed_policy_arns = contains([
        "api-ecs-task", "scan-ecs-task", "parse-ecs-task", "relay-ecs-task", "cleanup-ecs-task", "extract-ecs-task"
        ], suffix) ? [
        "arn:aws:iam::123456789012:policy/application/demo-staging-application-${trimsuffix(suffix, "-ecs-task")}-data"
      ] : []
    }
  }
}

run "shared_worker_policy_fits_deployment_boundaries" {
  command = plan

  # Only the four ordinary workers share a policy. The API and extraction
  # grants stay separate, and migration and operator have no data policies.
  variables {
    runtime_roles = {
      for name, role in var.runtime_roles : name => merge(role, {
        managed_policy_arns = contains([
          for job in ["scan", "parse", "relay", "cleanup"] : "${var.name_prefix}-${job}-ecs-task"
          ], name) ? [
          "arn:aws:iam::123456789012:policy/application/${var.name_prefix}-worker-data"
        ] : role.managed_policy_arns
      })
    }
  }

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 29 &&
      toset(jsondecode(aws_iam_policy.runtime_policy_reads[0].policy).Statement[0].Resource) == setunion(
        toset([for name in keys(var.runtime_roles) : "arn:aws:iam::123456789012:policy/application-runtime/${name}-boundary"]),
        toset([for key in ["api", "worker", "extract"] : "arn:aws:iam::123456789012:policy/application/${var.name_prefix}-${key}-data"])
      )
    )
    error_message = "Shared workers must retain 29 runtime boundaries and exactly three distinct workload policy ARNs."
  }

  assert {
    condition = alltrue([for policy in concat(values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.protected_boundary), values(aws_iam_policy.protected_grant)) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = format(
      "With three workload policies the deployment boundaries must each fit 6,144 characters. Plan uses %d and Apply uses %d.",
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["plan"].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["apply"].policy)))
    )
  }
}

run "per_workload_policies_fit_deployment_boundaries" {
  command = plan

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 29 &&
      toset(jsondecode(aws_iam_policy.runtime_policy_reads[0].policy).Statement[0].Resource) == setunion(
        toset([for name in keys(var.runtime_roles) : "arn:aws:iam::123456789012:policy/application-runtime/${name}-boundary"]),
        toset([for key in ["api", "scan", "parse", "relay", "cleanup", "extract"] : "arn:aws:iam::123456789012:policy/application/${var.name_prefix}-${key}-data"])
      )
    )
    error_message = "Per-workload grants must retain 29 runtime boundaries and exactly six distinct workload policy ARNs."
  }

  assert {
    condition = toset(flatten([
      for s in jsondecode(aws_iam_policy.protected_grant["release"].policy).Statement : s.Resource
      if s.Action == "iam:PassRole" && try(s.Condition.StringEquals["iam:PassedToService"], "") == "ecs-tasks.amazonaws.com"
      ])) == toset(flatten([for key in setunion(var.ecs_task_infrastructure.job_keys, toset(["api"])) : [
        "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-ecs-execution",
        "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-ecs-task"
    ]]))
    error_message = "Release must pass exactly the API and seven job role pairs to ECS tasks."
  }

  assert {
    condition = toset(keys(aws_iam_role.protected)) == toset(["security", "release", "promotion"]) && alltrue([
      for mode, role in aws_iam_role.protected : (
        role.name == "${var.name_prefix}-${mode}" && role.path == "/application-deployment/" &&
        role.permissions_boundary == "arn:aws:iam::123456789012:policy/application-deployment/${var.name_prefix}-${mode}-boundary" &&
        jsondecode(role.assume_role_policy).Statement == [{
          Effect    = "Allow"
          Action    = "sts:AssumeRoleWithWebIdentity"
          Principal = { Federated = var.oidc_provider_arn }
          Condition = { StringEquals = {
            "token.actions.githubusercontent.com:aud"              = "sts.amazonaws.com"
            "token.actions.githubusercontent.com:sub"              = "repo:example/platform:environment:staging-${mode}"
            "token.actions.githubusercontent.com:job_workflow_ref" = var.protected_deployment[mode].workflow_ref
          } }
        }]
      )
    ])
    error_message = "Each protected role must trust only the pinned workflow in its own GitHub Environment."
  }

  assert {
    condition = (
      alltrue([for a in concat(values(aws_iam_role_policy_attachment.runtime_role_management), [
        aws_iam_role_policy_attachment.runtime_iam["apply"], aws_iam_role_policy_attachment.runtime_policy_reads["apply"],
        aws_iam_role_policy_attachment.broker_lambda["apply"]
      ]) : a.role == "${var.name_prefix}-security"]) &&
      alltrue([for a in [
        aws_iam_role_policy_attachment.deployment["apply"], aws_iam_role_policy_attachment.broker_completion_delivery["apply"],
        aws_iam_role_policy_attachment.scheduler_infrastructure["apply"], aws_iam_role_policy_attachment.ecs_task_infrastructure["apply"],
        aws_iam_role_policy_attachment.protected["infrastructure-pass"]
      ] : a.role == "${var.name_prefix}-apply"]) &&
      alltrue([for mode in ["release", "promotion"] : aws_iam_role_policy_attachment.protected[mode].role == "${var.name_prefix}-${mode}"])
    )
    error_message = "IAM and broker code belong to Security, infrastructure to Apply, and each specialist grant to its own role."
  }

  assert {
    condition = (
      toset(keys(aws_iam_role_policy.protected_guard)) == toset(["apply", "security", "release", "promotion"]) &&
      alltrue([for mode, guard in aws_iam_role_policy.protected_guard : (
        guard.role == "${var.name_prefix}-${mode}" &&
        length(jsondecode(guard.policy).Statement) == lookup({ security = 4, promotion = 2 }, mode, 1) &&
        alltrue([for s in jsondecode(guard.policy).Statement : s.Effect == "Deny" && !can(s.Condition)])
      )])
    )
    error_message = "Each writer needs its own unconditional deny-only guard. Only Security and Promotion receive the additional backend denial."
  }

  assert {
    condition = alltrue([for p in [aws_iam_policy.protected_boundary["security"], aws_iam_role_policy.protected_guard["security"]] : (
      anytrue([for s in jsondecode(p.policy).Statement :
        s.Effect == "Deny" && !can(s.Condition) && s.Resource == "*" &&
        toset(flatten([s.Action])) == toset(["iam:DeleteRole", "iam:UpdateAssumeRolePolicy"])
      ]) &&
      anytrue([for s in jsondecode(p.policy).Statement :
        s.Effect == "Deny" && !can(s.Condition) && s.Resource == "arn:aws:iam::123456789012:role/${var.name_prefix}-*-launcher" &&
        toset(flatten([s.Action])) == toset(["iam:PutRolePolicy", "iam:DeleteRolePolicy"])
      ])
    )])
    error_message = "Security's boundary and guard must each deny role deletion, trust changes and launcher inline policy writes and deletes."
  }

  assert {
    condition = (
      alltrue([for s in jsondecode(aws_iam_policy.protected_boundary["security"].policy).Statement :
        !contains(flatten([s.Action]), "iam:DeleteRole") if s.Effect == "Allow"
      ]) &&
      anytrue([for s in jsondecode(aws_iam_policy.protected_boundary["security"].policy).Statement :
        s.Effect == "Allow" && contains(flatten([s.Action]), "iam:CreateRole") &&
        s.Resource == "arn:aws:iam::123456789012:role/${var.name_prefix}-*" &&
        try(s.Condition.ArnLike["iam:PermissionsBoundary"], "") == "arn:aws:iam::123456789012:policy/application-runtime/${var.name_prefix}-*-boundary"
      ]) &&
      anytrue([for s in jsondecode(aws_iam_policy.protected_boundary["security"].policy).Statement :
        s.Effect == "Allow" && contains(flatten([s.Resource]), "arn:aws:iam::123456789012:role/${var.name_prefix}-*") &&
        contains(flatten([s.Action]), "iam:PutRolePolicy") && contains(flatten([s.Action]), "iam:DeleteRolePolicy")
      ])
    )
    error_message = "Security must retain bounded creation and non-launcher policy management without a role deletion Allow."
  }

  assert {
    condition = alltrue([for p in concat(
      values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.protected_boundary), values(aws_iam_role_policy.protected_guard)
      ) : anytrue([for s in jsondecode(p.policy).Statement : s.Effect == "Deny" && s.Resource == "*" &&
        toset(flatten([s.Action])) == toset([
          "ecs:RunTask", "ecs:StartTask", "ecs:ExecuteCommand", "lambda:Invoke*", "sts:AssumeRole",
          "sqs:*Message*", "sqs:PurgeQueue", "dynamodb:*Item", "dynamodb:Query", "dynamodb:Scan", "dynamodb:GetRecords", "dynamodb:PartiQL*",
          "iam:DeleteRolePermissionsBoundary", "iam:CreatePolicy*", "iam:DeletePolicy*", "iam:SetDefaultPolicyVersion",
          "events:PutEvents", "cloudwatch:PutMetricData", "cloudwatch:SetAlarmState"
        ])
    ])])
    error_message = "The split must preserve every explicit deployment denial."
  }

  assert {
    condition = alltrue([for mode in ["security", "promotion"] :
      !strcontains(aws_iam_policy.protected_boundary[mode].policy, var.backend.bucket_arn) &&
      !strcontains(aws_iam_policy.protected_boundary[mode].policy, var.backend.cmk_arn) &&
      anytrue([for s in jsondecode(aws_iam_role_policy.protected_guard[mode].policy).Statement :
        s.Effect == "Deny" && toset(flatten([s.Action])) == toset(["s3:*", "kms:*"]) &&
        toset(flatten([s.Resource])) == toset([var.backend.bucket_arn, "${var.backend.bucket_arn}/*", var.backend.cmk_arn])
      ])
      ]) && alltrue([for s in jsondecode(aws_iam_policy.protected_grant["release"].policy).Statement :
      s.Resource == var.backend.lock_object_arn if contains(flatten([s.Action]), "s3:DeleteObject")
    ])
    error_message = "Security and Promotion must be denied the backend. Release can delete only the lock."
  }

  assert {
    condition = alltrue([for p in [aws_iam_policy.protected_grant["promotion"], aws_iam_policy.protected_boundary["promotion"]] :
      length([for s in jsondecode(p.policy).Statement : s if s.Effect == "Allow"]) == 8 &&
      one([for s in jsondecode(p.policy).Statement : toset(s.Resource) if toset(flatten([s.Action])) == toset(["iam:GetRole", "iam:GetRolePolicy"])]) ==
      toset([for key in var.ecs_task_infrastructure.job_keys : "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-launcher"]) &&
      alltrue([for key in var.ecs_task_infrastructure.job_keys : length([
        for s in jsondecode(p.policy).Statement : s if s.Effect == "Allow" && s.Action == "iam:PutRolePolicy" &&
        s.Resource == "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-launcher" &&
        try(s.Condition.ArnEquals["iam:PermissionsBoundary"], "") == "arn:aws:iam::123456789012:policy/application-runtime/${var.name_prefix}-${key}-launcher-boundary"
      ]) == 1])
    ])
    error_message = "Promotion must pair each of seven exact launchers with only its own boundary, with no other write."
  }

  assert {
    condition = (
      alltrue(flatten([for p in values(aws_iam_policy.runtime_role_management) : [
        for s in jsondecode(p.policy).Statement : !contains(flatten([s.Action]), "iam:UpdateAssumeRolePolicy") &&
        (!endswith(s.Resource, "-launcher") || !contains(flatten([s.Action]), "iam:PutRolePolicy"))
      ]])) &&
      one([for s in jsondecode(aws_iam_policy.runtime_iam["apply"].policy).Statement : s if s.Action == "iam:PassRole"]).Resource == "arn:aws:iam::123456789012:role/${var.name_prefix}-job-broker-execution" &&
      anytrue([for s in jsondecode(aws_iam_policy.protected_boundary["security"].policy).Statement :
        s.Action == "s3:GetObjectVersion" && s.Resource == var.broker_lambda.artifact.object_arn && try(s.Condition.StringEquals["s3:VersionId"], "") == var.broker_lambda.artifact.version_id
      ])
    )
    error_message = "Security cannot update trust or promote launchers. Only the broker execution role and approved artifact version are available."
  }

  assert {
    condition = alltrue([for p in [aws_iam_policy.protected_grant["release"], aws_iam_policy.protected_boundary["release"]] : (
      one([for s in jsondecode(p.policy).Statement : s if s.Action == "ecs:UpdateService"]) == {
        Action   = "ecs:UpdateService"
        Effect   = "Allow"
        Resource = "arn:aws:ecs:us-east-1:123456789012:service/demo-staging-ecs/${var.name_prefix}-api"
        Condition = {
          ArnEquals                   = { "ecs:cluster" = var.protected_deployment.service.cluster_arn }
          ArnLike                     = { "ecs:task-definition" = "arn:aws:ecs:us-east-1:123456789012:task-definition/${var.name_prefix}-api:*" }
          "ForAllValues:StringEquals" = { "ecs:subnet" = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"] }
          BoolIfExists                = { "ecs:auto-assign-public-ip" = "false", "ecs:enable-execute-command" = "false" }
        }
      } &&
      toset(one([for s in jsondecode(p.policy).Statement : s.Resource if contains(flatten([s.Action]), "scheduler:UpdateSchedule")])) ==
      toset([for key in var.scheduler_infrastructure.schedule_keys : "arn:aws:scheduler:us-east-1:123456789012:schedule/${var.name_prefix}-job-schedules/${var.name_prefix}-${key}"]) &&
      toset(one([for s in jsondecode(p.policy).Statement : s.Resource if contains(flatten([s.Action]), "ecs:RegisterTaskDefinition")])) ==
      toset([for suffix in concat(["api"], [for key in var.ecs_task_infrastructure.job_keys : "job-${key}"]) : "arn:aws:ecs:us-east-1:123456789012:task-definition/${var.name_prefix}-${suffix}:*"])
    )])
    error_message = "Release must target only the approved API service and network, eight families and five schedules."
  }

  assert {
    condition = alltrue([for p in concat(values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.protected_boundary)) :
      !strcontains(p.policy, "ecs:DeregisterTaskDefinition") && !strcontains(p.policy, "ecs:DeleteTaskDefinitions")
      ]) && alltrue(flatten([for s in jsondecode(aws_iam_policy.protected_boundary["retire"].policy).Statement : [
        for a in flatten([s.Action]) : can(regex("^[^:]+:(Get|List|Describe|Delete)", a)) ||
        contains(["iam:DetachRolePolicy", "events:RemoveTargets", "sqs:SetQueueAttributes", "dynamodb:UpdateTable", "s3:PutObject", "kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"], a)
    ] if s.Effect == "Allow"]))
    error_message = "Retirement is limited to inspection, state, preparation and removal. Deployment must retain task revisions."
  }

  assert {
    condition = (
      alltrue([for action in ["iam:CreateRole", "iam:DeleteRole", "iam:DeleteRolePolicy"] : {
        for s in flatten([for p in values(aws_iam_policy.runtime_role_management) : jsondecode(p.policy).Statement]) :
        s.Resource => s.Condition.ArnEquals["iam:PermissionsBoundary"] if s.Effect == "Allow" && contains(flatten([s.Action]), action)
        } == {
        for name in keys(var.runtime_roles) :
        "arn:aws:iam::123456789012:role/${name}" => "arn:aws:iam::123456789012:policy/application-runtime/${name}-boundary"
      }]) &&
      alltrue([for group in keys(aws_iam_policy.runtime_role_management) :
        aws_iam_role_policy_attachment.retirement["runtime_roles/${group}"].role == "${var.name_prefix}-retire"
      ]) &&
      anytrue([for s in jsondecode(aws_iam_policy.protected_boundary["retire"].policy).Statement :
        s.Effect == "Allow" && contains(flatten([s.Resource]), "arn:aws:iam::123456789012:role/${var.name_prefix}-*") &&
        contains(flatten([s.Action]), "iam:DeleteRole") && contains(flatten([s.Action]), "iam:DeleteRolePolicy")
      ])
    )
    error_message = "Shared grants must pair every role with its own boundary. Retirement must retain role and inline policy deletion."
  }

  assert {
    condition = (
      anytrue([for s in jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement :
        s.Effect == "Deny" && try(s.Condition.ArnEquals["iam:PolicyARN"], "") == "arn:aws:iam::aws:policy/AWSDenyAll"
      ]) &&
      anytrue([for s in jsondecode(aws_iam_role_policy.retirement_fence[0].policy).Statement :
        s.Effect == "Deny" && s.Resource == "*" && try(contains(s.NotAction, "iam:DeleteRole") && contains(s.NotAction, "iam:DeleteRolePolicy") &&
          contains(s.NotAction, "dynamodb:UpdateTable") && !contains(s.NotAction, "iam:PutRolePolicy") &&
        !contains(s.NotAction, "iam:PassRole") && !contains(s.NotAction, "ecs:RegisterTaskDefinition"), false)
      ])
    )
    error_message = "Retirement must independently deny ordinary writes and removal of the writer quarantine."
  }

  # Reserve one attachment for AWSDenyAll under the reviewed 20-policy ceiling.
  assert {
    condition = (
      length(aws_iam_role.retirement_plan) == 1 && length(aws_iam_role.retirement) == 1 &&
      aws_iam_role.retirement[0].permissions_boundary == "arn:aws:iam::123456789012:policy/application-deployment/${var.name_prefix}-retire-boundary" &&
      length(aws_iam_role_policy_attachment.runtime_role_management) + 3 + 1 <= 20 &&
      length(aws_iam_role_policy_attachment.retirement_plan) + 1 <= 20 &&
      length(aws_iam_role_policy_attachment.retirement) + 1 <= 20
    )
    error_message = "Retirement must have its own boundary. Security and both retirement roles must have room for quarantine within 20 attachments."
  }

  assert {
    condition = alltrue([for policy in concat(
      values(aws_iam_policy.deployment), values(aws_iam_policy.runtime_iam), aws_iam_policy.runtime_policy_reads,
      values(aws_iam_policy.runtime_boundary), values(aws_iam_policy.runtime_role_management),
      values(aws_iam_policy.broker_lambda), values(aws_iam_policy.broker_completion_delivery),
      values(aws_iam_policy.scheduler_infrastructure), values(aws_iam_policy.ecs_task_infrastructure)
    ) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = "Each supporting managed policy and runtime permissions boundary must fit within 6,144 characters."
  }

  assert {
    condition = alltrue([for policy in concat(values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.protected_boundary), values(aws_iam_policy.protected_grant)) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = format(
      "With six workload policies the deployment boundaries must each fit 6,144 characters. Plan uses %d and Apply uses %d.",
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["plan"].policy))),
      length(jsonencode(jsondecode(aws_iam_policy.deployment_boundary["apply"].policy)))
    )
  }
}


run "oversized_shared_apply_fails_closed" {
  command = plan
  variables {
    protected_deployment = null
    runtime_roles = {
      for name, role in var.runtime_roles : name => merge(role, {
        managed_policy_arns = contains([
          for job in ["scan", "parse", "relay", "cleanup"] : "${var.name_prefix}-${job}-ecs-task"
          ], name) ? [
          "arn:aws:iam::123456789012:policy/application/${var.name_prefix}-worker-data"
        ] : role.managed_policy_arns
      })
    }
  }

  expect_failures = [aws_iam_policy.deployment_boundary["apply"]]
}

run "oversized_combined_apply_fails_closed" {
  command = plan
  variables { protected_deployment = null }
  expect_failures = [aws_iam_policy.deployment_boundary["apply"]]
}


run "job_only_deployment_omits_unconfigured_authority" {
  command = plan
  variables {
    protected_deployment        = merge(var.protected_deployment, { service = null })
    broker_lambda               = null
    broker_completion_delivery  = null
    scheduler_infrastructure    = null
    retirement_plan_environment = null
    retirement_environment      = null
  }
  assert {
    condition = (
      !contains(keys(aws_iam_policy.protected_boundary), "retire") &&
      !strcontains(aws_iam_policy.protected_boundary["security"].policy, "iam:PassRole") &&
      alltrue([for marker in ["ecs:UpdateService", "ecs:DescribeServices", "-api", "scheduler:"] : !strcontains(aws_iam_policy.protected_grant["release"].policy, marker)])
    )
    error_message = "A job-only application must receive no service, scheduler, broker-pass or retirement grants."
  }
}

# Keep all runtime roles in the registry, but authorize just one job and schedule.
# IAM may render a single resource or condition value as a scalar.
run "single_job_keeps_pass_role_and_launcher_scope" {
  command = plan

  variables {
    ecs_task_infrastructure  = { job_keys = ["scan"] }
    scheduler_infrastructure = merge(var.scheduler_infrastructure, { schedule_keys = ["scan"] })
    protected_deployment = merge(var.protected_deployment, {
      service = merge(var.protected_deployment.service, { subnet_ids = ["subnet-0123456789abcdef0"] })
    })
  }

  assert {
    condition = length(jsondecode(aws_iam_policy.protected_grant["infrastructure-pass"].policy).Statement) == 2 && alltrue([
      for mode in ["infrastructure-pass", "release"] : (
        length([for s in jsondecode(aws_iam_policy.protected_grant[mode].policy).Statement : s if contains(flatten([s.Action]), "iam:PassRole")]) == 2 &&
        toset(flatten([for s in jsondecode(aws_iam_policy.protected_grant[mode].policy).Statement : s.Resource
          if s.Action == "iam:PassRole" && s.Effect == "Allow" && try(s.Condition.StringEquals["iam:PassedToService"], "") == "ecs-tasks.amazonaws.com"
          ])) == toset(flatten([for key in concat(["scan"], mode == "release" ? ["api"] : []) : [
            "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-ecs-execution",
            "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-ecs-task"
        ]])) &&
        flatten([for s in jsondecode(aws_iam_policy.protected_grant[mode].policy).Statement : s.Resource
          if s.Action == "iam:PassRole" && s.Effect == "Allow" && try(s.Condition.StringEquals["iam:PassedToService"], "") == "scheduler.amazonaws.com"
        ]) == ["arn:aws:iam::123456789012:role/${var.name_prefix}-scan-scheduler-execution"]
      )
    ])
    error_message = "PassRole must exclude unregistered jobs and schedules. Only Release can pass the API roles."
  }

  assert {
    condition = (
      alltrue([for s in jsondecode(aws_iam_policy.protected_grant["promotion"].policy).Statement :
        flatten([s.Resource]) == ["arn:aws:iam::123456789012:role/${var.name_prefix}-scan-launcher"]
      ]) &&
      alltrue([for p in [aws_iam_policy.protected_grant["release"], aws_iam_policy.protected_boundary["release"]] :
        flatten([for s in jsondecode(p.policy).Statement : s.Condition["ForAllValues:StringEquals"]["ecs:subnet"] if s.Action == "ecs:UpdateService"]) == ["subnet-0123456789abcdef0"]
      ])
    )
    error_message = "Singleton resources must retain the exact launcher and the required subnet condition."
  }
}

run "reject_mutable_workflow" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { security = merge(var.protected_deployment.security, { workflow_ref = "example/platform/.github/workflows/security.yml@refs/heads/main" }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_foreign_workflow" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { release = merge(var.protected_deployment.release, { workflow_ref = replace(var.protected_deployment.release.workflow_ref, "example/platform", "example/other") }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_shared_environment" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { promotion = merge(var.protected_deployment.promotion, { environment = upper(var.github.apply_environment) }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_foreign_cluster" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { service = merge(var.protected_deployment.service, { cluster_arn = "arn:aws:ecs:us-east-1:999999999999:cluster/another" }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_wildcard_subnet" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { service = merge(var.protected_deployment.service, { subnet_ids = ["subnet-*"] }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_job_as_service" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { service = merge(var.protected_deployment.service, { key = "scan" }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_missing_service_roles" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, { service = merge(var.protected_deployment.service, { key = "absent" }) })
  }
  expect_failures = [var.protected_deployment]
}

run "reject_unregistered_launcher" {
  command = plan
  variables {
    runtime_roles = { for name, role in var.runtime_roles : name => role if name != "${var.name_prefix}-scan-launcher" }
  }
  expect_failures = [var.protected_deployment]
}

run "reject_managed_policy_on_launcher" {
  command = plan
  variables {
    runtime_roles = merge(var.runtime_roles, {
      ("${var.name_prefix}-scan-launcher") = merge(var.runtime_roles["${var.name_prefix}-scan-launcher"], {
        managed_policy_arns = ["arn:aws:iam::123456789012:policy/application/${var.name_prefix}-scan-data"]
      })
    })
  }
  expect_failures = [var.protected_deployment]
}

run "longer_prefix_fits_six_workload_policies" {
  command = plan
  variables {
    name_prefix                        = "customer-staging-application"
    foundation_contract_parameter_name = "/customer/staging/contracts/foundation/v1"
    backend                            = { for k, v in var.backend : k => replace(v, "demo-staging-", "customer-staging-") }
    broker_lambda = merge(var.broker_lambda, {
      artifact = merge(var.broker_lambda.artifact, {
        object_arn = replace(var.broker_lambda.artifact.object_arn, "demo-staging-", "customer-staging-")
      })
    })
    evidence_capture = merge(var.evidence_capture, { bucket = "customer-staging-123456789012-release-plans" })
    protected_deployment = merge(var.protected_deployment, {
      service = merge(var.protected_deployment.service, { cluster_arn = "arn:aws:ecs:us-east-1:123456789012:cluster/customer-staging-ecs" })
    })
    runtime_roles = { for name, role in var.runtime_roles : replace(name, "demo-staging-", "customer-staging-") => merge(role, {
      boundary_policy_json = endswith(name, "-job-broker-execution") ? templatefile("tests/fixtures/broker-boundary.json.tftpl", {
        name_prefix = "customer-staging-application"
        job_keys    = var.ecs_task_infrastructure.job_keys
      }) : role.boundary_policy_json
      managed_policy_arns = [for arn in role.managed_policy_arns : replace(arn, "demo-staging-", "customer-staging-")]
    }) }
  }
  assert {
    condition = length(aws_iam_policy.runtime_boundary) == 29 && alltrue([for policy in concat(
      values(aws_iam_policy.deployment_boundary), values(aws_iam_policy.protected_boundary), values(aws_iam_policy.protected_grant),
      values(aws_iam_policy.deployment), values(aws_iam_policy.runtime_iam), aws_iam_policy.runtime_policy_reads,
      values(aws_iam_policy.runtime_boundary), values(aws_iam_policy.runtime_role_management),
      values(aws_iam_policy.broker_lambda), values(aws_iam_policy.broker_completion_delivery),
      values(aws_iam_policy.scheduler_infrastructure), values(aws_iam_policy.ecs_task_infrastructure)
    ) : length(jsonencode(jsondecode(policy.policy))) <= 6144])
    error_message = "The customer prefix must fit without dropping any workload."
  }

  assert {
    condition = (
      length(aws_iam_policy.protected_boundary["release"].policy) <= 5998 &&
      length(aws_iam_policy.runtime_boundary["${var.name_prefix}-job-broker-execution"].policy) <= 5641 &&
      alltrue([for name, doc in data.aws_iam_policy_document.runtime_boundary :
        jsondecode(aws_iam_policy.runtime_boundary[name].policy).Statement == [
          for s in jsondecode(doc.json).Statement : { for k, v in s : k => v if k != "Sid" }
        ] if name == "${var.name_prefix}-job-broker-execution"
      ])
    )
    error_message = "Review any growth beyond the measured seven-job sizes. Only broker statement IDs may be removed after composition."
  }
}

run "retirement_does_not_inherit_plan_statements" {
  command = plan

  # Replace the finished Plan document with unrelated reads, including a
  # SID-less statement and a label that would have bypassed the old filter.
  override_data {
    target = data.aws_iam_policy_document.deployment_boundary["plan"]
    values = {
      json = <<-JSON
        {"Version":"2012-10-17","Statement":[
          {"Effect":"Allow","Action":"ssm:GetParameter","Resource":"arn:aws:ssm:us-east-1:123456789012:parameter/plan-only"},
          {"Sid":"ApplicationBackendLock","Effect":"Allow","Action":"s3:GetObject","Resource":"arn:aws:s3:::plan-only/lock"}
        ]}
      JSON
    }
  }

  assert {
    condition = (
      strcontains(aws_iam_policy.deployment_boundary["plan"].policy, "plan-only") &&
      !strcontains(aws_iam_policy.protected_boundary["retire"].policy, "plan-only") &&
      !strcontains(aws_iam_policy.protected_boundary["retire"].policy, "ssm:") &&
      !strcontains(aws_iam_policy.protected_boundary["retire"].policy, ":service/demo-staging-ecs/") &&
      !strcontains(aws_iam_policy.protected_boundary["retire"].policy, ":task-definition/${var.name_prefix}-api:") &&
      alltrue([for s in concat(
        jsondecode(data.aws_iam_policy_document.backend_permissions["apply"].json).Statement,
        jsondecode(data.aws_iam_policy_document.deployment_denials.json).Statement,
        jsondecode(data.aws_iam_policy_document.application_boundary_support["plan"].json).Statement,
        ) : length([for actual in jsondecode(aws_iam_policy.protected_boundary["retire"].policy).Statement :
          actual if actual == { for k, v in s : k => v if k != "Sid" }
      ]) == 1])
    )
    error_message = "Retirement must independently include the exact writer backend, denials and reviewed reads once, without Plan-only resources."
  }
}

run "eighth_unscheduled_job_fits_demo_prefix" {
  command = plan
  variables {
    ecs_task_infrastructure = { job_keys = setunion(var.ecs_task_infrastructure.job_keys, ["audit"]) }
    runtime_roles = merge(var.runtime_roles, {
      for suffix in ["ecs-task", "ecs-execution", "launcher"] :
      "${var.name_prefix}-audit-${suffix}" => var.runtime_roles["${var.name_prefix}-migrate-${suffix}"]
      }, {
      ("${var.name_prefix}-job-broker-execution") = {
        boundary_policy_json = templatefile("tests/fixtures/broker-boundary.json.tftpl", {
          name_prefix = var.name_prefix
          job_keys    = setunion(var.ecs_task_infrastructure.job_keys, ["audit"])
        })
        managed_policy_arns = []
      }
    })
  }

  assert {
    condition = (
      length(aws_iam_policy.runtime_boundary) == 32 &&
      length(aws_iam_policy.protected_boundary["release"].policy) <= 6144 &&
      alltrue([for effect in ["Allow", "Deny"] :
        one([for s in jsondecode(aws_iam_policy.runtime_boundary["${var.name_prefix}-job-broker-execution"].policy).Statement :
          toset(s.Resource) if s.Action == "sts:AssumeRole" && s.Effect == effect
        ]) == toset([for key in var.ecs_task_infrastructure.job_keys : "arn:aws:iam::123456789012:role/${var.name_prefix}-${key}-launcher"])
      ])
    )
    error_message = "The eight-job broker must retain both launcher lists and the complete Release boundary must fit."
  }
}

run "oversized_composed_broker_fails_closed" {
  command = plan
  variables {
    # The supplied document alone fits. Evidence access and mandatory
    # restrictions push the final boundary over the managed policy limit.
    runtime_roles = merge(var.runtime_roles, {
      ("${var.name_prefix}-job-broker-execution") = {
        boundary_policy_json = jsonencode({
          Version = "2012-10-17"
          Statement = [{
            Effect   = "Deny"
            Action   = "s3:GetObject"
            Resource = [for i in range(100) : "arn:aws:s3:::extra-denied-bucket/blocked-document-${i}"]
          }]
        })
        managed_policy_arns = []
      }
    })
  }
  expect_failures = [aws_iam_policy.runtime_boundary["demo-staging-application-job-broker-execution"]]
}

run "oversized_protected_release_fails_closed" {
  command = plan
  variables {
    protected_deployment = merge(var.protected_deployment, {
      service = merge(var.protected_deployment.service, {
        subnet_ids = [for id in range(16) : format("subnet-%017x", id)]
      })
    })
  }
  expect_failures = [aws_iam_policy.protected_boundary["release"]]
}
