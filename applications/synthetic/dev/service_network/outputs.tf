output "rule_ids" {
  description = "Security group rule IDs required before the ECS service launches."

  value = toset([
    aws_vpc_security_group_egress_rule.task_to_endpoints.id,
    aws_vpc_security_group_ingress_rule.endpoints_from_task.id,
    aws_vpc_security_group_egress_rule.task_to_s3.id,
  ])
}