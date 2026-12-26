data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  ecs_prefix  = "arn:${data.aws_partition.current.partition}:ecs:${data.aws_region.current.region}:${var.account_id}:"
  role_prefix = "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:role/"

  tags = {
    Name        = var.name
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_scheduler_schedule_group" "job" {
  name = var.name
  tags = local.tags
}

resource "aws_sqs_queue" "dlq" {
  name                      = "${var.name}-dlq"
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true

  tags = merge(local.tags, { Name = "${var.name}-dlq" })
}

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }

    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_scheduler_schedule_group.job.arn]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = var.name
  assume_role_policy = data.aws_iam_policy_document.trust.json
  tags               = local.tags
}

data "aws_iam_policy_document" "invoke" {
  statement {
    sid       = "RunJobRevision"
    actions   = ["ecs:RunTask"]
    resources = [var.task_definition.arn]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.cluster_arn]
    }
  }

  statement {
    sid     = "PassJobRoles"
    actions = ["iam:PassRole"]
    resources = [
      var.task_definition.execution_role_arn,
      var.task_definition.task_role_arn,
    ]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    sid       = "SendFailedInvocations"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dlq.arn]
  }
}

resource "aws_iam_role_policy" "invoke" {
  name   = "invoke-ecs-job"
  role   = aws_iam_role.scheduler.name
  policy = data.aws_iam_policy_document.invoke.json
}

resource "aws_scheduler_schedule" "job" {
  name                         = var.name
  group_name                   = aws_scheduler_schedule_group.job.name
  schedule_expression          = var.schedule_expression
  schedule_expression_timezone = "UTC"
  state                        = var.enabled ? "ENABLED" : "DISABLED"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = var.cluster_arn
    role_arn = aws_iam_role.scheduler.arn

    ecs_parameters {
      task_definition_arn = var.task_definition.arn
      launch_type         = "FARGATE"
      platform_version    = var.platform_version
      task_count          = 1

      network_configuration {
        subnets          = var.network.compute_private_subnet_ids
        security_groups  = [var.network.security_group_id]
        assign_public_ip = false
      }
    }

    retry_policy {
      maximum_event_age_in_seconds = 300
      maximum_retry_attempts       = 0
    }

    dead_letter_config {
      arn = aws_sqs_queue.dlq.arn
    }
  }

  depends_on = [aws_iam_role_policy.invoke]
}