locals {
  name_prefix = "${var.cloud_name}-${var.environment}-${var.application_id}"

  job_repository_keys = {
    for job_key, job in var.jobs : job_key => toset(concat(
      [job.repository_key],
      [for sidecar in values(job.sidecars) : sidecar.repository_key]
    ))
  }

  repository_keys = toset(flatten([
    for keys in values(local.job_repository_keys) : tolist(keys)
  ]))

  runtime_role_names = toset(concat(
    ["${local.name_prefix}-job-broker-execution"],
    flatten([
      for job_key in keys(var.jobs) : [
        "${local.name_prefix}-${job_key}-ecs-execution",
        "${local.name_prefix}-${job_key}-ecs-task",
        "${local.name_prefix}-${job_key}-launcher"
      ]
    ]),
    [for schedule_key in keys(var.schedules) : "${local.name_prefix}-${schedule_key}-scheduler-execution"]
  ))

  # IAM needs these exact log scopes before task roles exist. Derive the names
  # used by ecs_task instead of feeding its role-dependent outputs back to IAM.
  job_log_group_arns = {
    for job_key in keys(var.jobs) : job_key =>
    "arn:${data.aws_partition.current.partition}:logs:${var.primary_region}:${var.account_id}:log-group:/aws/ecs/${local.name_prefix}/jobs/${job_key}"
  }

  completion_family_arns = setunion(
    toset([
      for task in values(module.ecs_task.task_definitions) :
      replace(task.arn, "/:[0-9]+$/", "")
    ]),
    toset([
      for job_key in var.retained_completion_job_keys :
      "arn:${data.aws_partition.current.partition}:ecs:${var.primary_region}:${var.account_id}:task-definition/${local.name_prefix}-job-${job_key}"
    ])
  )
}
