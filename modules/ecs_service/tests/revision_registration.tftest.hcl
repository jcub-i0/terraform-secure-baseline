# These plans model registration before the release has authorized an API rollout.
# The first plan supplies the approved serving ARNs. No state is carried over.
mock_provider "aws" {}

variables {
  name_prefix                = "unit-test"
  environment                = "dev"
  primary_region             = "us-east-1"
  cluster_name               = "unit-test-cluster"
  cluster_arn                = "arn:aws:ecs:us-east-1:123456789012:cluster/unit-test-cluster"
  vpc_id                     = "vpc-0123456789abcdef0"
  compute_private_subnet_ids = ["subnet-0123456789abcdef0"]
  cloudwatch_retention_days  = 14
  logs_cmk_arn               = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"
  force_delete               = false
  retain_task_definitions    = true
  execution_policy_ids       = { api = "api-execution", web = "web-execution" }
  security_policy_rule_ids   = { api = ["sgr-0123456789abcdef0"], web = ["sgr-0123456789abcdef1"] }
  services = {
    for key in ["api", "web"] : key => {
      image              = "repo/${key}@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      container_port     = 8080
      cpu                = 512
      memory             = 1024
      execution_role_arn = "arn:aws:iam::123456789012:role/${key}-execution"
      task_role_arn      = "arn:aws:iam::123456789012:role/${key}-task"
      scaling            = key == "web" ? { min_capacity = 1, max_capacity = 4, cpu_target_percent = 50 } : null
    }
  }
}

# Use the same replacement identities for registration, promotion and rollback.
override_resource {
  target          = aws_ecs_task_definition.task_definitions["api"]
  override_during = plan
  values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:21", revision = 21 }
}
override_resource {
  target          = aws_ecs_task_definition.task_definitions["web"]
  override_during = plan
  values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-web:31", revision = 31 }
}

run "approved_services" {
  command = plan

  variables {
    services = {
      for key, service in var.services : key => merge(service, {
        image = "repo/${key}@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      })
    }
  }

  override_resource {
    target          = aws_ecs_task_definition.task_definitions["api"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:20", revision = 20 }
  }
  override_resource {
    target          = aws_ecs_task_definition.task_definitions["web"]
    override_during = plan
    values          = { arn = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-web:30", revision = 30 }
  }

  assert {
    condition = (
      output.task_definition_arns.api == "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:20" &&
      output.task_definition_arns.web == "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-web:30" &&
      output.service_task_definition_arns == tomap(output.task_definition_arns) &&
      aws_ecs_service.services["api"].task_definition == output.task_definition_arns.api &&
      aws_ecs_service.autoscaled_services["web"].task_definition == output.task_definition_arns.web
    )
    error_message = "Both services must start on their own approved revisions."
  }
}

run "pending_service_registration" {
  command = plan

  # Defer the fixture values so the plan sees unknown replacement ARNs.
  override_resource {
    target          = aws_ecs_task_definition.task_definitions["api"]
    override_during = apply
  }
  override_resource {
    target          = aws_ecs_task_definition.task_definitions["web"]
    override_during = apply
  }

  variables { approved_service_task_definition_arns = run.approved_services.task_definition_arns }

  assert {
    condition = (
      aws_ecs_service.services["api"].task_definition == run.approved_services.task_definition_arns.api &&
      aws_ecs_service.autoscaled_services["web"].task_definition == run.approved_services.task_definition_arns.web
    )
    error_message = "Both serving revisions must remain known while ECS registration is pending."
  }
}

run "register_services_before_promotion" {
  command = plan

  variables {
    approved_service_task_definition_arns = run.approved_services.task_definition_arns
  }

  assert {
    condition = (
      output.task_definition_arns.api == "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:21" &&
      output.task_definition_arns.web == "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-web:31" &&
      output.service_task_definition_arns == tomap(run.approved_services.task_definition_arns) &&
      alltrue([
        for key, task in aws_ecs_task_definition.task_definitions :
        task.skip_destroy && jsondecode(task.container_definitions)[0].image == var.services[key].image
      ])
    )
    error_message = "Registration must expose both new images and revisions while retaining the old revisions."
  }

  assert {
    condition     = aws_ecs_service.services["api"].task_definition == run.approved_services.task_definition_arns.api
    error_message = "Registering API revision 21 must leave the fixed-count service on approved revision 20 until promotion."
  }

  assert {
    condition     = aws_ecs_service.autoscaled_services["web"].task_definition == run.approved_services.task_definition_arns.web
    error_message = "Registering web revision 31 must leave the autoscaled service on approved revision 30 until promotion."
  }
}

run "promote_services" {
  command = plan
  variables { approved_service_task_definition_arns = run.register_services_before_promotion.task_definition_arns }
  assert {
    condition = (
      output.task_definition_arns == run.register_services_before_promotion.task_definition_arns &&
      aws_ecs_service.services["api"].task_definition == output.task_definition_arns.api &&
      aws_ecs_service.autoscaled_services["web"].task_definition == output.task_definition_arns.web
    )
    error_message = "Promotion must select the registered revisions on both service paths."
  }
}

run "rollback_api_only" {
  command = plan
  variables {
    approved_service_task_definition_arns = {
      api = run.approved_services.task_definition_arns.api
      web = run.promote_services.task_definition_arns.web
    }
  }
  assert {
    condition = (
      output.task_definition_arns == run.promote_services.task_definition_arns &&
      aws_ecs_service.services["api"].task_definition == run.approved_services.task_definition_arns.api &&
      aws_ecs_service.autoscaled_services["web"].task_definition == run.promote_services.task_definition_arns.web
    )
    error_message = "Rolling back the API must preserve the web service and registered revisions."
  }
}

run "legacy_null_service_selection" {
  command = plan
  variables {
    approved_service_task_definition_arns = null
    retain_task_definitions               = false
  }
  assert {
    condition = (
      aws_ecs_service.services["api"].task_definition == output.task_definition_arns.api &&
      aws_ecs_service.autoscaled_services["web"].task_definition == output.task_definition_arns.web &&
      alltrue([for task in aws_ecs_task_definition.task_definitions : !task.skip_destroy])
    )
    error_message = "An explicit null must preserve automatic selection without requiring retention."
  }
}

run "reject_selection_without_retention" {
  command = plan
  variables {
    approved_service_task_definition_arns = run.approved_services.task_definition_arns
    retain_task_definitions               = false
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_empty_selection" {
  command = plan
  variables { approved_service_task_definition_arns = {} }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_partial_selection" {
  command = plan
  variables { approved_service_task_definition_arns = { api = run.approved_services.task_definition_arns.api } }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_undeclared_service" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      other = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-other:1"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_other_service_family" {
  command = plan
  variables {
    approved_service_task_definition_arns = {
      api = run.approved_services.task_definition_arns.web
      web = run.approved_services.task_definition_arns.api
    }
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_foreign_service_account" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws:ecs:us-east-1:222222222222:task-definition/unit-test-api:20"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_other_environment_service" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-prod-api:20"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_foreign_service_region" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      web = "arn:aws:ecs:us-west-2:123456789012:task-definition/unit-test-web:30"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_foreign_service_partition" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws-cn:ecs:us-east-1:123456789012:task-definition/unit-test-api:20"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_cluster_region_mismatch" {
  command = plan
  variables {
    primary_region                        = "us-west-2"
    approved_service_task_definition_arns = run.approved_services.task_definition_arns
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_null_service_entry" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, { api = null })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_unqualified_service_family" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_wildcard_service_revision" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:*"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}

run "reject_zero_service_revision" {
  command = plan
  variables {
    approved_service_task_definition_arns = merge(run.approved_services.task_definition_arns, {
      api = "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-test-api:0"
    })
  }
  expect_failures = [var.approved_service_task_definition_arns]
}
