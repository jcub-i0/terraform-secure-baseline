variable "task_security_group_id" {
  description = "Dedicated security group of the application-owned ECS service."
  type        = string
  nullable    = false
}

variable "interface_endpoints_sg_id" {
  description = "Foundation-managed interface VPC endpoint security group."
  type        = string
  nullable    = false
}

variable "s3_prefix_list_id" {
  description = "AWS-managed S3 prefix list associated with the foundation gateway endpoint."
  type        = string
  nullable    = false
}