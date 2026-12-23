# SECURITY GROUP RULES

## INTERFACE VPC ENDPOINT SG RULES
resource "aws_security_group_rule" "endpoints_ingress_from_compute" {
  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.compute_sg_id
  description              = "Compute to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "endpoints_ingress_from_lambda_isolation" {
  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.lambda_ec2_isolation_sg_id
  description              = "Lambda EC2 Isolation to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "endpoints_ingress_from_lambda_rollback" {
  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.lambda_ec2_rollback_sg_id
  description              = "Lambda EC2 Rollback to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "endpoints_egress_any" {
  type              = "egress"
  security_group_id = var.interface_endpoints_sg_id
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Endpoint ENIs to AWS services 443"
}

## COMPUTE SG RULES
resource "aws_security_group_rule" "compute_egress_to_endpoints" {
  type                     = "egress"
  security_group_id        = var.compute_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "Compute to VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "compute_egress_to_db" {
  type                     = "egress"
  security_group_id        = var.compute_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = var.data_sg_id
  description              = "Compute to DB"
}

resource "aws_security_group_rule" "compute_egress_to_internet_https" {
  count = var.egress_mode == "vpc_endpoints_only" ? 0 : 1

  type              = "egress"
  security_group_id = var.compute_sg_id
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "Compute HTTPS egress through configured egress path"
}

resource "aws_security_group_rule" "endpoints_ingress_from_quarantine" {
  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.quarantine_sg_id
  description              = "Quarantined EC2 instances to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "quarantine_egress_to_endpoints" {
  type                     = "egress"
  security_group_id        = var.quarantine_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "Quarantined EC2 instances to Interface VPC Endpoints over HTTPS"
}

## DATA SG RULES
resource "aws_security_group_rule" "db_ingress_from_compute" {
  type                     = "ingress"
  security_group_id        = var.data_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = var.compute_sg_id
  description              = "Compute to DB"
}

## LAMBDA EC2 ISOLATION SG RULES
resource "aws_security_group_rule" "lambda_isolation_egress_to_endpoints" {
  type                     = "egress"
  security_group_id        = var.lambda_ec2_isolation_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "Lambda EC2 Isolation to VPC Endpoints over HTTPS"
}

## LAMBDA EC2 ROLLBACK SG RULES
resource "aws_security_group_rule" "lambda_rollback_egress_to_endpoints" {
  type                     = "egress"
  security_group_id        = var.lambda_ec2_rollback_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "Lambda EC2 Rollback to VPC Endpoints over HTTPS"
}

## ECS TASK SG RULES
resource "aws_security_group_rule" "ecs_tasks_egress_to_endpoints" {
  for_each = var.ecs_security_policy_services

  type                     = "egress"
  security_group_id        = each.value.task_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "ECS tasks to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "endpoints_ingress_from_ecs_tasks" {
  for_each = var.ecs_security_policy_services

  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = each.value.task_sg_id
  description              = "ECS tasks to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "ecs_tasks_egress_to_s3" {
  for_each = var.ecs_security_policy_services

  type              = "egress"
  security_group_id = each.value.task_sg_id
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  prefix_list_ids   = [var.s3_prefix_list_id]
  description       = "ECS tasks to S3 over HTTPS"
}

resource "aws_security_group_rule" "ecs_tasks_egress_to_internet_https" {
  for_each = {
    for service_name, service in var.ecs_security_policy_services :
    service_name => service
    if var.egress_mode != "vpc_endpoints_only"
  }

  type              = "egress"
  security_group_id = each.value.task_sg_id
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "ECS task HTTPS egress through configured egress path"
}

resource "aws_security_group_rule" "ecs_tasks_egress_to_db" {
  for_each = {
    for service_name, service in var.ecs_security_policy_services :
    service_name => service
    if service.database_access
  }

  type                     = "egress"
  security_group_id        = each.value.task_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = var.data_sg_id
  description              = "ECS tasks to DB"
}

resource "aws_security_group_rule" "db_ingress_from_ecs_tasks" {
  for_each = {
    for service_name, service in var.ecs_security_policy_services :
    service_name => service
    if service.database_access
  }

  type                     = "ingress"
  security_group_id        = var.data_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = each.value.task_sg_id
  description              = "ECS tasks to DB"
}

resource "aws_security_group_rule" "ecs_tasks_ingress_from_alb" {
  for_each = {
    for service_name, service in var.ecs_security_policy_services :
    service_name => service
    if service.alb_access
  }

  type                     = "ingress"
  security_group_id        = each.value.task_sg_id
  from_port                = each.value.container_port
  to_port                  = each.value.container_port
  protocol                 = "tcp"
  source_security_group_id = each.value.alb_sg_id
  description              = "ALB to ECS tasks"
}

resource "aws_security_group_rule" "alb_egress_to_ecs_tasks" {
  for_each = {
    for service_name, service in var.ecs_security_policy_services :
    service_name => service
    if service.alb_access
  }

  type                     = "egress"
  security_group_id        = each.value.alb_sg_id
  from_port                = each.value.container_port
  to_port                  = each.value.container_port
  protocol                 = "tcp"
  source_security_group_id = each.value.task_sg_id
  description              = "ALB to ECS tasks"
}

###############################################
# STANDALONE ECS JOB SECURITY GROUP RULES
###############################################

locals {
  ecs_jobs_with_database_access = {
    for job_name, job in var.ecs_security_policy_jobs :
    job_name => job
    if job.database_access
  }
}

resource "aws_security_group_rule" "ecs_jobs_egress_to_endpoints" {
  for_each = var.ecs_security_policy_jobs

  type                     = "egress"
  security_group_id        = each.value.task_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "ECS jobs to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "endpoints_ingress_from_ecs_jobs" {
  for_each = var.ecs_security_policy_jobs

  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = each.value.task_sg_id
  description              = "ECS jobs to Interface VPC Endpoints over HTTPS"
}

resource "aws_security_group_rule" "ecs_jobs_egress_to_s3" {
  for_each = var.ecs_security_policy_jobs

  type              = "egress"
  security_group_id = each.value.task_sg_id
  from_port         = 443
  to_port           = 443
  protocol          = "tcp"
  prefix_list_ids   = [var.s3_prefix_list_id]
  description       = "ECS jobs to S3 over HTTPS"
}

resource "aws_security_group_rule" "ecs_jobs_egress_to_db" {
  for_each = local.ecs_jobs_with_database_access

  type                     = "egress"
  security_group_id        = each.value.task_sg_id
  from_port                = each.value.db_port
  to_port                  = each.value.db_port
  protocol                 = "tcp"
  source_security_group_id = var.data_sg_id
  description              = "ECS jobs to PostgreSQL"
}

resource "aws_security_group_rule" "db_ingress_from_ecs_jobs" {
  for_each = local.ecs_jobs_with_database_access

  type                     = "ingress"
  security_group_id        = var.data_sg_id
  from_port                = each.value.db_port
  to_port                  = each.value.db_port
  protocol                 = "tcp"
  source_security_group_id = each.value.task_sg_id
  description              = "PostgreSQL access from ECS jobs"
}

###############################################
# RDS RESTORE TESTING SECURITY GROUP RULES
###############################################

# RESTORE VALIDATION WORKER -> RESTORED RDS
resource "aws_security_group_rule" "restore_worker_to_db" {
  count = var.restore_validation_enabled ? 1 : 0

  type                     = "egress"
  security_group_id        = var.restore_validation_worker_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = var.restore_test_db_sg_id
  description              = "Allow validation worker to connect to restored PostgreSQL"
}

# RESTORED RDS <- RESTORE VALIDATION WORKER
resource "aws_security_group_rule" "restore_db_from_worker" {
  count = var.restore_validation_enabled ? 1 : 0

  type                     = "ingress"
  security_group_id        = var.restore_test_db_sg_id
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  source_security_group_id = var.restore_validation_worker_sg_id
  description              = "Allow PostgreSQL access from restore validation worker"
}

# RESTORE VALIDATION WORKER -> VPC INTERFACE ENDPOINTS
resource "aws_security_group_rule" "restore_worker_to_endpoints" {
  count = var.restore_validation_enabled ? 1 : 0

  type                     = "egress"
  security_group_id        = var.restore_validation_worker_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.interface_endpoints_sg_id
  description              = "Allow validation worker to reach AWS PrivateLink endpoints"
}

# VPC INTERFACE ENDPOINTS <- RESTORE VALIDATION WORKER
resource "aws_security_group_rule" "endpoints_from_restore_worker" {
  count = var.restore_validation_enabled ? 1 : 0

  type                     = "ingress"
  security_group_id        = var.interface_endpoints_sg_id
  from_port                = 443
  to_port                  = 443
  protocol                 = "tcp"
  source_security_group_id = var.restore_validation_worker_sg_id
  description              = "Allow restore validation worker to access interface endpoints"
}
