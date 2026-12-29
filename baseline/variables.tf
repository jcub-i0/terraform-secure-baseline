variable "cloud_name" {
  description = "The name of this cloud environment"
  type        = string
  default     = "tf-secure-baseline"
}

variable "environment" {
  description = "Environment name"
  type        = string
  default     = "dev"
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
  nullable    = false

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
  nullable    = false

  validation {
    condition = (
      !var.production_retirement_mode ||
      var.deployment_profile == "production"
    )

    error_message = "production_retirement_mode may only be enabled when deployment_profile is production."
  }
}

variable "allowed_egress_domains" {
  description = "Environment-approved application egress domains added to the platform-required Network Firewall allowlist. Use exact domains or an initial dot for AWS Network Firewall suffix matching."
  type        = set(string)
  default     = []
  nullable    = false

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

variable "cloudwatch_retention_days" {
  description = "CloudWatch log retention in days. Set to null to use the deployment_profile default."
  type        = number
  default     = null

  validation {
    condition = (
      var.cloudwatch_retention_days == null ||
      contains([
        1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180,
        365, 400, 545, 731, 1096, 1827, 2192, 2557,
        3653
      ], var.cloudwatch_retention_days)
    )

    error_message = "cloudwatch_retention_days must be null or a valid CLoudWatch Logs retention value."
  }
}

variable "primary_region" {
  description = "Primary Region used"
  type        = string
  default     = "us-east-1"
}

variable "account_id" {
  description = "ID of the AWS account where infrastructure is deployed"
  type        = string
}

variable "random_id" {
  description = "Random 4-digit string"
  type        = string
}

variable "main_vpc_cidr" {
  description = "Canonical IPv4 /16 CIDR block for the workload VPC. Default subnet families are derived from this CIDR."
  type        = string
  default     = "10.0.0.0/16"
  nullable    = false

  validation {
    condition = try(
      var.main_vpc_cidr == trimspace(var.main_vpc_cidr) &&
      tonumber(split("/", var.main_vpc_cidr)[1]) == 16 &&
      length(regexall("\\.", split("/", var.main_vpc_cidr)[0])) == 3 &&
      cidrhost(var.main_vpc_cidr, 0) == split("/", var.main_vpc_cidr)[0],
      false
    )

    error_message = "main_vpc_cidr must be a canonical IPv4 /16 CIDR such as 10.0.0.0/16 or 172.16.0.0/16."
  }
}

variable "azs" {
  description = "Availability Zones for the workload. Set to null to use the deployment_profile default."
  type        = list(string)
  default     = null

  validation {
    condition = (
      var.azs == null ||
      length(distinct(var.azs)) == length(var.azs)
    )

    error_message = "azs must not contain duplicate Availability Zones."
  }

  validation {
    condition = (
      var.azs == null ||
      length(var.azs) >= (
        var.deployment_profile == "production" ? 3 : 2
      )
    )

    error_message = "production requires at least three Availability Zones; development and minimal require at least two."
  }
}

variable "subnet_cidrs" {
  description = "Optional /24 CIDR blocks for each workload subnet family. Null derives the profile-default topology from main_vpc_cidr."
  type        = map(list(string))
  default     = null

  validation {
    condition = (
      var.subnet_cidrs != null ||
      var.azs == null ||
      length(var.azs) == (
        var.deployment_profile == "production" ? 3 : 2
      )
    )

    error_message = "When subnet_cidrs is null, azs must contain exactly three Availability Zones for production or exactly two for development/minimal. Supply subnet_cidrs explicitly to use additional Availability Zones."
  }

  validation {
    condition = var.subnet_cidrs == null ? true : (
      sort(keys(var.subnet_cidrs)) == sort([
        "egress_public",
        "ingress_public",
        "compute_private",
        "data_private",
        "serverless_private",
        "firewall_private",
        "endpoint_private",
      ])
    )

    error_message = "subnet_cidrs must contain exactly these seven families: egress_public, ingress_public, compute_private, data_private, serverless_private, firewall_private, and endpoint_private."
  }

  validation {
    condition = var.subnet_cidrs == null ? true : try(
      alltrue([
        for family in [
          "egress_public",
          "ingress_public",
          "compute_private",
          "data_private",
          "serverless_private",
          "firewall_private",
          "endpoint_private",
        ] :
        length(var.subnet_cidrs[family]) == (
          var.azs != null
          ? length(var.azs)
          : (
            var.deployment_profile == "production"
            ? 3
            : 2
          )
        )
      ]),
      false
    )

    error_message = "Each subnet_cidrs family must contain exactly one CIDR for every effective Availability Zone."
  }

  validation {
    condition = var.subnet_cidrs == null ? true : alltrue([
      for cidr in flatten(values(var.subnet_cidrs)) :
      try(
        tonumber(split("/", cidr)[1]) == 24 &&
        cidrhost(cidr, 0) == split("/", cidr)[0] &&
        contains(
          [
            for netnum in range(256) :
            cidrsubnet(var.main_vpc_cidr, 8, netnum)
          ],
          cidr
        ),
        false
      )
    ])

    error_message = "Every subnet_cidrs entry must be a canonical IPv4 /24 contained within main_vpc_cidr."
  }

  validation {
    condition = var.subnet_cidrs == null ? true : (
      length(distinct(flatten(values(var.subnet_cidrs)))) ==
      length(flatten(values(var.subnet_cidrs)))
    )

    error_message = "subnet_cidrs must not contain duplicate or overlapping /24 CIDRs."
  }
}

variable "db_port" {
  description = "Optional PostgreSQL listener port override."
  type        = string
  default     = null
}

variable "db_username" {
  description = "The username for the RDS database"
  type        = string
  default     = "dbadmin"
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

variable "guardduty_features" {
  description = "List of GuardDuty features that dictate what data GuardDuty analyzes"
  type        = list(string)
  default = [
    "S3_DATA_EVENTS",
    "EBS_MALWARE_PROTECTION",
    "LAMBDA_NETWORK_LOGS",
    "RUNTIME_MONITORING"
  ]
}

variable "bucket_admin_principals" {
  description = "IAM principal ARNs allowed to administer protected S3 bucket settings."
  type        = list(string)

  validation {
    condition     = length(var.bucket_admin_principals) > 0
    error_message = "bucket_admin_principals must contain at least one IAM principal ARN."
  }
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
  nullable = false
}

variable "enable_config" {
  description = "Whether to enable AWS Config. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "backup_enabled" {
  description = "Whether to enable AWS Backup. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "restore_testing_enabled" {
  description = "Override RDS Restore Testing enablement; null uses the production-profile default when AWS Backup is enabled."
  type        = bool
  default     = null

  validation {
    condition = (
      var.restore_testing_enabled != true ||
      (
        var.backup_enabled != null
        ? var.backup_enabled
        : var.deployment_profile == "production"
      )
    )

    error_message = "restore_testing_enabled=true requires AWS Backup to be enabled."
  }
}

variable "restore_testing_schedule" {
  description = "Optional RDS Restore Testing cron expression (UTC); null uses the existing weekly default when enabled."
  type        = string
  default     = null

  validation {
    condition = (
      var.restore_testing_schedule == null ||
      can(regex(
        "(?i)^cron\\([0-9*,/-]+\\s+[0-9*,/-]+\\s+[0-9?LW*,/-]+\\s+[0-9A-Z*,/-]+\\s+[0-9A-Z?#L*,/-]+\\s+[0-9*,/-]+\\)$",
        var.restore_testing_schedule
      ))
    )

    error_message = "restore_testing_schedule must use a six-field AWS cron expression: cron(minutes hours day-of-month month day-of-week year)."
  }

  validation {
    condition = (
      var.restore_testing_schedule == null ||
      (
        var.restore_testing_enabled != null
        ? var.restore_testing_enabled
        : (
          var.deployment_profile == "production" &&
          var.backup_enabled != false
        )
      )
    )

    error_message = "restore_testing_schedule may only be specified when Restore Testing is enabled."
  }
}

variable "restore_validation_enabled" {
  description = "Enable automated SQL validation for AWS Backup RDS Restore Testing."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition = (
      !var.restore_validation_enabled ||
      (
        (
          var.backup_enabled != null
          ? var.backup_enabled
          : var.deployment_profile == "production"
        ) &&
        (
          var.restore_testing_enabled != null
          ? var.restore_testing_enabled
          : var.deployment_profile == "production"
        )
      )
    )

    error_message = "Restore validation requires AWS Backup and Restore Testing to be enabled."
  }
}

variable "restore_validation_secret_arn" {
  description = "ARN of the Secrets Manager secret containing read-only PostgreSQL validation credentials."
  type        = string
  default     = null

  validation {
    condition = (
      !var.restore_validation_enabled ||
      (
        var.restore_validation_secret_arn != null &&
        can(regex(
          "^arn:[^:]+:secretsmanager:[^:]+:[0-9]{12}:secret:.+",
          var.restore_validation_secret_arn
        ))
      )
    )

    error_message = "Enabled restore validation requires a Secrets Manager credential ARN."
  }
}

variable "backup_schedule" {
  description = "CRON expression for when backups are performed"
  type        = string
  default     = null

  validation {
    condition = (
      var.backup_schedule == null ||
      (
        var.backup_enabled != null
        ? var.backup_enabled
        : var.deployment_profile == "production"
      )
    )

    error_message = "backup_schedule must be null when AWS Backup is disabled by backup_enabled or deployment_profile."
  }
}

variable "delete_backups_after_days" {
  description = "Override for backup retention in days. Set to null to use the deployment_profile default when backups are enabled."
  type        = number
  default     = null

  validation {
    condition = (
      var.delete_backups_after_days == null ||
      (
        var.backup_enabled != null
        ? var.backup_enabled
        : var.deployment_profile == "production"
      )
    )

    error_message = "delete_backups_after_days must be null when AWS Backup is disabled by backup_enabled or deployment_profile."
  }

  validation {
    condition = (
      var.delete_backups_after_days == null ||
      var.delete_backups_after_days >= 1
    )

    error_message = "delete_backups_after_days must be at least 1 when configured."
  }
}

variable "rds_engine_version" {
  description = "Optional PostgreSQL engine version override."
  type        = string
  default     = null
}

variable "rds_multi_az" {
  description = "Whether the RDS DB instance uses a Multi-AZ deployment. Set to null to use the deployment_profile default"
  type        = bool
  default     = null

  validation {
    condition = (
      var.deployment_profile != "production" ||
      var.rds_multi_az != false
    )

    error_message = "rds_multi_az cannot be false when deployment_profile is production."
  }
}

variable "rds_instance_class" {
  description = "RDS DB instance class."
  type        = string
  default     = "db.t4g.micro"
  nullable    = false
}

variable "inspector_enabled" {
  description = "Whether to enable Amazon Inspector. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "enable_fargate_runtime_monitoring" {
  description = "Whether the shared ECS cluster participates in GuardDuty Fargate Runtime Monitoring. Set to null to use the deployment_profile default."
  type        = bool
  default     = null
}

variable "inspector_resource_types" {
  description = "Amazon Inspector resource types to enable. Lambda scan types are disabled by default because this baseline encrypts Lambda resources with customer-managed KMS keys, which Inspector Lambda scanning does not support."
  type        = list(string)
  default     = ["EC2"]
  nullable    = false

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

variable "ip_enrichment_write_to_securityhub" {
  description = "Define whether you want the IP Enrichment Lambda function to write its enrichments to SecurityHub findings"
  type        = bool
  default     = true
}

variable "abuseipdb_api_key" {
  description = "AbuseIPDB API key for IP Enrichment Lamba"
  type        = string
  sensitive   = true
}

variable "ip_enrich_max_ips_per_event" {
  description = "The MAX_IPS_PER_EVENT environment variable for the IP Enrichment Lambda function"
  type        = string
  default     = "25"
}

variable "ip_enrich_abuseipdb_max_age" {
  description = "The ABUSEIPDB_MAX_AGE_DAYS environment variable for the IP Enrichment Lambda function"
  type        = string
  default     = "90"
}

variable "ip_enrich_max_ips_extracted" {
  description = "The MAX_IPS_EXTRACTED environment variable for the IP Enrichment Lambda function"
  type        = string
  default     = "200"
}

variable "patch_tag_value" {
  description = "Tag value used to target patchable instances (the key is 'PatchGroup' by default)"
  type        = string
  default     = "weekly-linux"
}

variable "break_glass_trusted_principal_arns" {
  description = "ARNs allowed to assume the break-glass admin role. Keep this list extremely small."
  type        = list(string)
  default     = []
}

variable "isolation_allowed" {
  description = "Whether EC2 instances may be automatically isolated by the incident-response Lambda"
  type        = bool
  default     = false
}

variable "ec2_auto_isolation_severities" {
  description = "GuardDuty severity labels eligible for automatic EC2 isolation."
  type        = set(string)
  default     = ["CRITICAL"]
  nullable    = false

  validation {
    condition = (
      length(var.ec2_auto_isolation_severities) > 0 &&
      alltrue([
        for severity in var.ec2_auto_isolation_severities :
        contains(["HIGH", "CRITICAL"], severity)
      ])
    )

    error_message = "ec2_auto_isolation_severities may contain only HIGH and/or CRITICAL."
  }
}

variable "manage_securityhub_cspm_locally" {
  description = "Whether this workload account manages its own Security Hub CSPM enablement and standards. Set to false when CSPM is centrally managed from the security-operations account."
  type        = bool
  default     = true
}

variable "manage_securityhub_v2_locally" {
  description = "Whether this module manages Security Hub V2 directly in the workload account"
  type        = bool
  default     = true
}

variable "manage_guardduty_locally" {
  description = "Whether this workload account manages its own GuardDuty detector and detector features. Set to false when GuardDuty is centrally managed from the security-operations account."
  type        = bool
  default     = true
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
  nullable    = false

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

  validation {
    condition = (
      var.alb_certificate_arn == null || can(regex(
        "^arn:(aws|aws-us-gov|aws-cn):acm:[a-z0-9-]+:[0-9]{12}:certificate/[A-Za-z0-9-]+$",
        var.alb_certificate_arn
      ))
    )

    error_message = "alb_certificate_arn must be a valid ACM certificate ARN."
  }

  validation {
    condition = (
      alltrue([
        for service in values(var.ecs_services) :
        service.image_digest == null || service.ingress == null
      ]) || var.alb_certificate_arn != null
    )

    error_message = "alb_certificate_arn must be provided when any deployable ECS service configures ingress."
  }

  validation {
    condition = (
      var.alb_certificate_arn == null ||
      try(
        split(":", var.alb_certificate_arn)[3] == var.primary_region,
        false
      )
    )

    error_message = "alb_certificate_arn must reference an ACM certificate in primary_region."
  }
}

variable "alb_ingress_cidrs" {
  description = "IPv4 CIDR blocks allowed to reach the shared ECS Application Load Balancer over HTTPS."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition = (
      alltrue([
        for service in values(var.ecs_services) :
        service.image_digest == null || service.ingress == null
      ]) || length(var.alb_ingress_cidrs) > 0
    )

    error_message = "alb_ingress_cidrs must contain at least one CIDR when any deployable ECS service configures ingress."
  }
}

variable "alb_ssl_policy" {
  description = "TLS security policy used by the shared ECS Application Load Balancer HTTPS listener. Null uses the application_load_balancer module default."
  type        = string
  default     = null
}

variable "alb_access_logs_enabled" {
  description = "Whether to enable ALB access logging. Null uses the deployment_profile default"
  type        = bool
  default     = null
}

variable "alb_access_logs_retention_days" {
  description = "S3 Lifecycle expiration period for ALB access logs. Null uses the deployment profile default"
  type        = number
  default     = null

  validation {
    condition = var.alb_access_logs_retention_days == null ? true : (
      var.alb_access_logs_retention_days >= 1 &&
      var.alb_access_logs_retention_days == floor(var.alb_access_logs_retention_days)
    )

    error_message = "alb_access_logs_retention_days must be null or a positive whole number."
  }
}

variable "waf_enabled" {
  description = "Enable AWS WAF for the shared Application Load Balancer. Null leaves WAF disabled. Changing true to null requests removal of the managed web ACL and its association."
  type        = bool
  default     = null
}

variable "waf_mode" {
  description = "AWS WAF operating mode, either count or enforce. When WAF is enabled, null selects count mode."
  type        = string
  default     = null

  validation {
    condition = var.waf_mode == null ? true : contains(
      ["count", "enforce"],
      var.waf_mode
    )

    error_message = "waf_mode must be null, count, or enforce."
  }
}

variable "waf_rate_limit_requests" {
  description = "Optional per-IP request limit over 300 seconds. Null disables rate limiting."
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
  description = "Whether AWS WAF request sampling is enabled. Null uses the application_load_balancer module default."
  type        = bool
  default     = null
}

variable "ecs_services" {
  description = "ECS/Fargate workload services keyed by stable service name"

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

  validation {
    condition = alltrue([
      for service in values(var.ecs_services) :
      service.scaling == null ? true : (
        service.scaling.min_capacity >= (
          var.production_retirement_mode ? 0 : 1
        ) &&
        service.scaling.max_capacity >= service.scaling.min_capacity &&
        service.desired_count >= service.scaling.min_capacity &&
        service.desired_count <= service.scaling.max_capacity
      )
    ])

    error_message = "When ECS scaling is configured and production_retirement_mode is false, min_capacity must be at least 1, max_capacity must be greater than or equal to min_capacity, and desired_count must fall within the configured capacity range."
  }

  validation {
    condition = alltrue([
      for service in values(var.ecs_services) :
      service.scaling == null ? true : (
        service.scaling.cpu_target_percent != null ||
        service.scaling.memory_target_percent != null ||
        service.scaling.alb_requests_per_target != null
      )
    ])

    error_message = "When ECS scaling is configured, at least one target-tracking metric must be configured: cpu_target_percent, memory_target_percent, or alb_requests_per_target."
  }

  validation {
    condition = alltrue([
      for service in values(var.ecs_services) :
      service.scaling == null ? true : (
        service.scaling.alb_requests_per_target == null
        ? true
        : service.ingress != null
      )
    ])

    error_message = "alb_requests_per_target requires ECS service ingress to be configured."
  }

  validation {
    condition = alltrue([
      for service in values(var.ecs_services) :
      service.deployment.maximum_percent >= 100 &&
      service.deployment.maximum_percent >= service.deployment.minimum_healthy_percent
    ])

    error_message = "ECS deployment maximum_percent must be at least 100 and greater than or equal to minimum_healthy_percent."
  }

  validation {
    condition = (
      var.deployment_profile != "production" ||
      var.production_retirement_mode ||
      alltrue([
        for service in values(var.ecs_services) :
        service.image_digest == null ||
        (
          service.scaling == null
          ? service.desired_count >= 2
          : service.scaling.min_capacity >= 2
        )
      ])
    )

    error_message = "Deployable production ECS services require desired_count >= 2 for fixed-count services or min_capacity >= 2 for autoscaled services unless production_retirement_mode is enabled."
  }

  validation {
    condition = alltrue([
      for service in values(var.ecs_services) :
      service.image_digest == null ? true : alltrue([
        for sidecar in values(service.sidecars) :
        sidecar.image_digest != null
      ])
    ])

    error_message = "Every sidecar must have an image digest before its parent ECS service can be deployed."
  }

  validation {
    condition = alltrue(flatten([
      for service in values(var.ecs_services) : [
        for container in concat([service], values(service.sidecars)) :
        length(setintersection(
          toset(keys(container.secrets_manager_secrets)),
          toset(keys(container.ssm_parameters))
        )) == 0 &&

        length(setintersection(
          toset(keys(container.environment_variables)),
          setunion(
            toset(keys(container.secrets_manager_secrets)),
            toset(keys(container.ssm_parameters))
          )
        )) == 0
      ]
    ]))

    error_message = "Container environment variables, Secrets Manager references, and SSM parameters must use distinct names."
  }
}

variable "ecs_job_networks" {
  description = "Private network connectivity for standalone ECS jobs keyed by stable workload name."

  type = map(object({
    database_access = optional(bool, false)
  }))

  default  = {}
  nullable = false
}

variable "ecs_job_handoff" {
  description = "Standalone ECS job and ECR repository selected for the application foundation handoff."

  type = object({
    job_name       = string
    repository_key = string
  })

  default = null
}

variable "ecs_job_handoffs" {
  description = "ECR repository keys selected for standalone ECS job foundation handoffs, keyed by stable job name."

  type     = map(string)
  default  = {}
  nullable = false

  validation {
    condition = var.ecs_job_handoff == null ? true : (
      lookup(
        var.ecs_job_handoffs,
        var.ecs_job_handoff.job_name,
        var.ecs_job_handoff.repository_key
      ) == var.ecs_job_handoff.repository_key
    )

    error_message = "A job selected by both ecs_job_handoff and ecs_job_handoffs must reference the same ECR repository."
  }
}

variable "fargate_platform_version" {
  description = "AWS Fargate platform version. Null uses the ecs_service module default."
  type        = string
  default     = null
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
