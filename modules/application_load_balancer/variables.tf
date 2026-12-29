variable "name_prefix" {
  description = "Baseline naming prefix used to construct the ECS cluster name"
  type        = string
}

variable "environment" {
  description = "Workload environment identity used for ECS cluster tagging"
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "ingress_public_subnet_ids" {
  description = "Ingress-public subnet IDs used by the Internet-facing Application Load Balancer"
  type        = set(string)

  validation {
    condition     = length(var.ingress_public_subnet_ids) >= 2
    error_message = "ingress_public_subnet_ids must contain at least two public subnet IDs"
  }
}

variable "certificate_arn" {
  description = "ACM certificate ARN used by the HTTPS listener"
  type        = string
}

variable "ingress_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the HTTPS listener"
  type        = set(string)
}

variable "ssl_policy" {
  description = "TLS security policy used by the HTTPS listener"
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
  nullable    = false
}

variable "services" {
  description = "ALB target groups and HTTPS routing rules keyed by ECS service name."

  type = map(object({
    container_port    = number
    priority          = number
    host_headers      = optional(set(string), [])
    path_patterns     = optional(set(string), [])
    health_check_path = optional(string, "/health")
  }))

  default = {}

  validation {
    condition = alltrue([
      for service in values(var.services) :
      service.container_port >= 1 && service.container_port <= 65535
    ])

    error_message = "Each service container_port must be between 1 and 65535."
  }

  validation {
    condition = alltrue([
      for service in values(var.services) :
      service.priority >= 1 && service.priority <= 50000
    ])

    error_message = "Each service listener-rule priority must be between 1 and 50000."
  }

  validation {
    condition = length(distinct([
      for service in values(var.services) : service.priority
    ])) == length(var.services)

    error_message = "Each service must use a unique listener-rule priority."
  }

  validation {
    condition = alltrue([
      for service in values(var.services) :
      length(service.host_headers) > 0 || length(service.path_patterns) > 0
    ])

    error_message = "Each ALB service must define at least one host_headers or path_patterns routing condition."
  }
}

variable "enable_deletion_protection" {
  description = "Whether deletion protection is enabled on the Application Load Balancer."
  type        = bool
}

variable "random_id" {
  description = "Existing workload random suffix used for globally unique S3 bucket naming"
  type        = string
}

variable "access_logs_enabled" {
  description = "Whether to enable ALB access logging"
  type        = bool
  default     = false
}

variable "access_logs_retention_days" {
  description = "S3 Lifecycle expiration period for ALB access logs"
  type        = number
  default     = 14

  validation {
    condition = (
      var.access_logs_retention_days >= 1 &&
      var.access_logs_retention_days == floor(var.access_logs_retention_days)
    )

    error_message = "access_logs_retention_days must be a positive whole number."
  }
}

variable "access_logs_force_destroy" {
  description = "Whether the ALB access-log bucket may be force-destroyed during Terraform destruction"
  type        = bool
  default     = true
}

variable "account_id" {
  description = "AWS account ID owning the Application Load Balancer"
  type        = string
}

variable "bucket_admin_principals" {
  description = "Approved principals permitted to administer the access-log bucket policy and versioning"
  type        = list(string)
}

variable "waf_enabled" {
  description = "Whether to create and associate a regional AWS WAF Web ACL."
  type        = bool
  default     = false
  nullable    = false
}

variable "waf_mode" {
  description = "WAF operating mode, either count or enforce."
  type        = string
  default     = "count"
  nullable    = false

  validation {
    condition     = contains(["count", "enforce"], var.waf_mode)
    error_message = "waf_mode must be count or enforce."
  }
}

variable "waf_rate_limit_requests" {
  description = "Optional requests per IP per 300 seconds. Null disables rate limiting."
  type        = number
  default     = null

  validation {
    condition = var.waf_rate_limit_requests == null ? true : (
      var.waf_rate_limit_requests >= 10 &&
      var.waf_rate_limit_requests <= 2000000000 &&
      var.waf_rate_limit_requests == floor(var.waf_rate_limit_requests)
    )

    error_message = "waf_rate_limit_requests must be null or an integer between 10 and 2000000000."
  }
}

variable "waf_sampled_requests_enabled" {
  description = "Whether AWS WAF request sampling is enabled."
  type        = bool
  default     = false
  nullable    = false
}