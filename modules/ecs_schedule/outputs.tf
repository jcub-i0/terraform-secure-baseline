output "schedule" {
  description = "Schedule identity, configured state and target revision."

  value = {
    arn                 = aws_scheduler_schedule.job.arn
    name                = aws_scheduler_schedule.job.name
    group_name          = aws_scheduler_schedule_group.job.name
    state               = aws_scheduler_schedule.job.state
    task_definition_arn = var.task_definition.arn
    scheduler_role_arn  = aws_iam_role.scheduler.arn
    dlq_arn             = aws_sqs_queue.dlq.arn
    dlq_url             = aws_sqs_queue.dlq.url
  }
}