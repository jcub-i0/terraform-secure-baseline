variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
}

variable "environment" {
  description = "Environment name"
  type        = string
  default     = "staging"
}

variable "main_vpc_cidr" {
  description = "Optional workload VPC CIDR override. Null defers to the baseline-owned 10.0.0.0/16 default."
  type        = string
  default     = null
}

variable "azs" {
  description = "Optional Availability Zone override. Null uses the deployment_profile default."
  type        = list(string)
  default     = null
}

variable "subnet_cidrs" {
  description = "Optional subnet CIDR override. Null uses the deployment_profile default."
  type        = map(list(string))
  default     = null
}

variable "deployment_profile" {
  description = "Deployment profile controlling cost/security defaults. Valid values: production, development, minimal."
  type        = string
  default     = "production"

  validation {
    condition = contains([
      "production",
      "development",
      "minimal"
    ], var.deployment_profile)

    error_message = "deployment_profile must be one of: production, development, minimal."
  }
}

variable "egress_mode" {
  description = "Private subnet egress mode. Valid values: network_firewall, nat_only, vpc_endpoints_only, or auto."
  type        = string
  default     = "auto"

  validation {
    condition = contains([
      "auto",
      "network_firewall",
      "nat_only",
      "vpc_endpoints_only"
    ], var.egress_mode)

    error_message = "egress_mode must be one of: auto, network_firewall, nat_only, vpc_endpoints_only."
  }
}

variable "production_retirement_mode" {
  description = "Whether production lifecycle protections are intentionally relaxed for a staged environment retirement"
  type        = bool
  default     = false
}

variable "allowed_egress_domains" {
  description = "Environment-approved application egress domains added to the platform-required Network Firewall allowlist. Use exact domains or an initial dot for AWS Network Firewall suffix matching."
  type        = set(string)
  default     = []

  validation {
    condition = alltrue([
      for domain in var.allowed_egress_domains :
      length(domain) > 0 &&
      domain == trimspace(domain) &&
      length(regexall("\\s", domain)) == 0 &&
      !strcontains(domain, "://") &&
      !strcontains(domain, "/") &&
      !strcontains(domain, "?") &&
      !strcontains(domain, "#") &&
      !strcontains(domain, "@") &&
      !strcontains(domain, ":") &&
      !strcontains(domain, "*") &&
      !strcontains(domain, "..") &&
      trim(domain, ".") != "" &&
      length(regexall("^\\.?[0-9]+(\\.[0-9]+){3}\\.?$", domain)) == 0
    ])

    error_message = "allowed_egress_domains entries must be exact domains or initial-dot suffix domains, not empty values, URLs, paths, wildcard expressions, IP addresses, or CIDRs."
  }
}

variable "primary_region" {
  description = "Primary Region used"
  type        = string
  default     = "us-east-1"
}

variable "bucket_admin_principals" {
  description = "IAM principal ARNs allowed to administer protected S3 bucket settings."
  type        = list(string)

  validation {
    condition     = length(var.bucket_admin_principals) > 0
    error_message = "bucket_admin_principals must contain at least one IAM principal ARN."
  }
}

variable "abuseipdb_api_key" {
  description = "AbuseIPDB API key for IP Enrichment Lamba"
  type        = string
  sensitive   = true
  default     = null
}

variable "enable_config" {
  description = "Whether to enable AWS Config. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "enable_rules" {
  description = "Rules to be enabled in the 'config_baseline' module"
  type = object({
    s3_baseline         = bool
    cloudtrail_baseline = bool
    rds_baseline        = bool
    ebs_baseline        = bool
    sg_baseline         = bool
    iam_baseline        = bool
    ec2_baseline        = bool
    kms_baseline        = bool
  })

  default = {
    s3_baseline         = true
    cloudtrail_baseline = true
    rds_baseline        = true
    ebs_baseline        = true
    sg_baseline         = true
    iam_baseline        = false
    ec2_baseline        = true
    kms_baseline        = true
  }
}

variable "backup_enabled" {
  description = "Whether to enable AWS Backup. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "restore_testing_enabled" {
  description = "Override RDS Restore Testing; null uses the baseline deployment_profile default."
  type        = bool
  default     = null
}

variable "restore_testing_schedule" {
  description = "Optional RDS Restore Testing cron schedule (UTC); null uses the existing weekly default."
  type        = string
  default     = null
}

variable "restore_validation_enabled" {
  description = "Enable automated SQL validation for AWS Backup RDS Restore Testing"
  type        = bool
  default     = false
  nullable    = false
}

variable "restore_validation_secret_arn" {
  description = "ARN of the Secrets Manager secret containing read-only PostgreSQL validation credentials"
  type        = string
  default     = null
}

variable "rds_multi_az" {
  description = "Whether the RDS DB instance uses a Multi-AZ deployment. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "rds_instance_class" {
  description = "Optional RDS DB instance class override."
  type        = string
  default     = "db.t4g.micro"
}

variable "inspector_enabled" {
  description = "Whether to enable Amazon Inspector. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "inspector_resource_types" {
  description = "Amazon Inspector resource types to enable. Lambda scan types are disabled by default because this baseline encrypts Lambda resources with customer-managed KMS keys, which Inspector Lambda scanning does not support."
  type        = list(string)
  default     = ["EC2"]

  validation {
    condition = alltrue([
      for resource_type in var.inspector_resource_types :
      contains(["EC2", "ECR", "LAMBDA", "LAMBDA_CODE", "CODE_REPOSITORY"], resource_type)
    ])
    error_message = "inspector_resource_types must contain only EC2, ECR, LAMBDA, LAMBDA_CODE, or CODE_REPOSITORY."
  }

  validation {
    condition = (
      !contains(var.inspector_resource_types, "LAMBDA_CODE") ||
      contains(var.inspector_resource_types, "LAMBDA")
    )
    error_message = "inspector_resource_types cannot include LAMBDA_CODE unless LAMBDA is also included."
  }
}

variable "break_glass_trusted_principal_arns" {
  description = "ARNs allowed to assume the break-glass admin role. Keep this list extremely small."
  type        = list(string)
  default     = []
}

variable "secops_emails" {
  description = "List of emails to send security-related notifications to"
  type        = list(string)
  default     = []

  # VALIDATE EMAIL FORMATS
  validation {
    condition     = alltrue([for e in var.secops_emails : can(regex("^.+@.+\\..+$", e))])
    error_message = "Each entry in secops_emails must be a valid email address."
  }
}

variable "isolation_allowed" {
  description = "Whether EC2 instances may be automatically isolated by the incident-response Lambda"
  type        = bool
  default     = true
}

variable "ec2_auto_isolation_severities" {
  description = "GuardDuty severity labels eligible for automatic EC2 isolation."
  type        = set(string)
  default     = ["CRITICAL"]
}

variable "manage_securityhub_cspm_locally" {
  description = "Whether this workload account manages its own Security Hub CSPM enablement and standards. Set to false when CSPM is centrally managed from the security-operations account."
  type        = bool
  default     = false
}

variable "manage_securityhub_v2_locally" {
  description = "Whether Security Hub V2 is managed locally instead of through centralized organization policy"
  type        = bool
  default     = false
}

variable "manage_guardduty_locally" {
  description = "Whether this workload account manages its own GuardDuty detector and detector features. Set to false when GuardDuty is centrally managed from the security-operations account."
  type        = bool
  default     = false
}

variable "repositories" {
  description = "Private ECR repositories keyed by repository name."
  type        = map(object({}))
  default     = {}

  validation {
    condition = alltrue([
      for repository_name in keys(var.repositories) :
      can(regex("^[a-z0-9]+([._-][a-z0-9]+)*$", repository_name))
    ])

    error_message = "Repository names must use lowercase ECR repository-name syntax."
  }
}

variable "container_insights" {
  description = "CloudWatch Container Insights mode for the ECS cluster"
  type        = string
  default     = "enhanced"

  validation {
    condition = contains([
      "enhanced",
      "enabled",
      "disabled",
    ], var.container_insights)

    error_message = "container_insights must be enhanced, enabled, or disabled."
  }
}

variable "alb_certificate_arn" {
  description = "ACM certificate ARN used by the shared ECS Application Load Balancer."
  type        = string
  default     = null
}

variable "alb_ingress_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the shared ECS Application Load Balancer over HTTPS."
  type        = set(string)
  default     = []
}

variable "alb_ssl_policy" {
  description = "TLS security policy used by the shared ECS Application Load Balancer HTTPS listener."
  type        = string
  default     = "ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09"
}

variable "alb_access_logs_enabled" {
  description = "Whether to enable ALB access logging. Null uses the deployment_profile default."
  type        = bool
  default     = null
}

variable "alb_access_logs_retention_days" {
  description = "ALB access-log retention in days. Null uses the deployment profile default."
  type        = number
  default     = null
}

variable "waf_enabled" {
  description = "Whether to enable AWS WAF protection for the shared Application Load Balancer."
  type        = bool
  default     = false
}

variable "waf_mode" {
  description = "AWS WAF operating mode: count or enforce."
  type        = string
  default     = "count"
}

variable "waf_rate_limit_requests" {
  description = "Optional per-IP request limit over 300 seconds. Null disables rate limiting."
  type        = number
  default     = null
}

variable "waf_sampled_requests_enabled" {
  description = "Whether AWS WAF request sampling is enabled."
  type        = bool
  default     = false
}

variable "ecs_services" {
  description = "ECS/Fargate workload services keyed by stable service name."

  type = map(object({
    repository_name = string
    image_digest    = optional(string)

    container_port = number
    cpu            = number
    memory         = number
    desired_count  = optional(number, 1)

    scaling = optional(object({
      min_capacity               = number
      max_capacity               = number
      cpu_target_percent         = optional(number)
      memory_target_percent      = optional(number)
      alb_requests_per_target    = optional(number)
      scale_in_cooldown_seconds  = optional(number, 300)
      scale_out_cooldown_seconds = optional(number, 300)
    }), null)

    deployment = optional(object({
      minimum_healthy_percent           = optional(number, 100)
      maximum_percent                   = optional(number, 200)
      health_check_grace_period_seconds = optional(number, 0)
    }), {})

    health_check = optional(object({
      command      = list(string)
      interval     = optional(number, 30)
      timeout      = optional(number, 5)
      retries      = optional(number, 3)
      start_period = optional(number, 0)
    }), null)

    cpu_architecture = optional(string, "X86_64")

    database_access = optional(bool, false)

    environment_variables = optional(map(string), {})

    secrets_manager_secrets       = optional(map(string), {})
    ssm_parameters                = optional(map(string), {})
    task_execution_kms_key_arns   = optional(set(string), [])
    task_role_managed_policy_arns = optional(set(string), [])

    ingress = optional(object({
      priority          = number
      host_headers      = optional(set(string), [])
      path_patterns     = optional(set(string), [])
      health_check_path = optional(string, "/health")
    }), null)

    task_volumes = optional(set(string), [])

    ephemeral_storage_gib = optional(number)

    mount_points = optional(list(object({
      source_volume  = string
      container_path = string
      read_only      = optional(bool, false)
    })), [])

    depends_on = optional(list(object({
      container_name = string
      condition      = string
    })), [])

    start_timeout_seconds = optional(number)
    stop_timeout_seconds  = optional(number)

    sidecars = optional(map(object({
      repository_name = string
      image_digest    = optional(string)

      essential = optional(bool, true)

      cpu_units              = optional(number)
      memory_limit_mib       = optional(number)
      memory_reservation_mib = optional(number)

      environment_variables   = optional(map(string), {})
      secrets_manager_secrets = optional(map(string), {})
      ssm_parameters          = optional(map(string), {})

      command     = optional(list(string))
      entry_point = optional(list(string))

      port_mappings = optional(list(object({
        container_port = number
        protocol       = optional(string, "tcp")
      })), [])

      read_only_root_filesystem = optional(bool)

      health_check = optional(object({
        command      = list(string)
        interval     = optional(number, 30)
        timeout      = optional(number, 5)
        retries      = optional(number, 3)
        start_period = optional(number, 0)
      }), null)

      start_timeout_seconds = optional(number)
      stop_timeout_seconds  = optional(number)

      dependency_rank = optional(number, 0)

      depends_on = optional(list(object({
        container_name = string
        condition      = string
      })), [])

      mount_points = optional(list(object({
        source_volume  = string
        container_path = string
        read_only      = optional(bool, false)
      })), [])
    })), {})
  }))

  default = {}
}

variable "fargate_platform_version" {
  description = "AWS Fargate platform version. Defaults to the latest available platform."
  type        = string
  default     = "LATEST"
}

variable "additional_interface_endpoint_services" {
  description = "Approved additional AWS Interface VPC Endpoint services. Empty by default."

  type    = set(string)
  default = []

  validation {
    condition = length(setsubtract(
      var.additional_interface_endpoint_services,
      toset(["bedrock-runtime"])
    )) == 0

    error_message = "Only bedrock-runtime is currently supported as an additional Interface VPC Endpoint."
  }
}

variable "job_admission_applications" {
  description = "Stable application IDs requiring foundation-owned job admission gates. Empty creates no gates or keys."
  type        = set(string)
  default     = []
  nullable    = false
}

variable "foundation_application_contract" {
  description = "Opt-in foundation publication. Select only the ECR repositories, admission gates, and job keys required by approved application consumers."
  type = object({
    foundation_revision         = string
    ecr_repository_keys         = optional(set(string), [])
    job_admission_applications  = optional(set(string), [])
    job_encryption_applications = optional(set(string), [])
  })
  default = null
}

variable "job_encryption_applications" {
  description = "Stable application IDs requiring foundation-owned request, completion, ledger, and log CMKs. Empty creates no job keys."
  type        = set(string)
  default     = []
  nullable    = false
}

variable "job_scheduler_dlq_schedule_keys" {
  description = "Approved Scheduler schedule keys by application ID, used only to scope request-key access to exact Scheduler DLQs."
  type        = map(set(string))
  default     = {}
  nullable    = false
}

variable "job_retirement_mode" {
  description = "Protected lifecycle preparation; defaults keep gate deletion protection enabled."
  type        = bool
  default     = false
  nullable    = false
}
