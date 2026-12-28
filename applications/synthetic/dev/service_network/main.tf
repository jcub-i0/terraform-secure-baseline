resource "aws_vpc_security_group_egress_rule" "task_to_endpoints" {
  security_group_id            = var.task_security_group_id
  referenced_security_group_id = var.interface_endpoints_sg_id

  ip_protocol = "tcp"
  from_port   = 443
  to_port     = 443

  description = "ECS service to interface VPC endpoints over HTTPS"
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_task" {
  security_group_id            = var.interface_endpoints_sg_id
  referenced_security_group_id = var.task_security_group_id

  ip_protocol = "tcp"
  from_port   = 443
  to_port     = 443

  description = "Interface VPC endpoints from ECS service over HTTPS"
}

resource "aws_vpc_security_group_egress_rule" "task_to_s3" {
  security_group_id = var.task_security_group_id
  prefix_list_id    = var.s3_prefix_list_id

  ip_protocol = "tcp"
  from_port   = 443
  to_port     = 443

  description = "ECS service to Amazon S3 over HTTPS"
}