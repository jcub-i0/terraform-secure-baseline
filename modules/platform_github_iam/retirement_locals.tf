locals {
  retirement_role_name  = "${var.name_prefix}-foundation-retire"
  retirement_state_arn  = "${var.tf_state_bucket_arn}/baseline/${var.environment}.tfstate"
  retirement_lock_arn   = "${local.retirement_state_arn}.tflock"
  retirement_s3_service = "s3.${var.primary_region}.${data.aws_partition.current.dns_suffix}"

  # Reviewed API capabilities. Callers select exact resources, never IAM actions.
  # Some teardown resources use setters to remove configuration (SQS/SNS policy,
  # autoscaling and deletion protection). Saved-plan checks constrain their values.
  retirement_capabilities = {
    network = {
      service = "ec2"
      actions = [
        "ec2:DeleteVpc",
        "ec2:DeleteSubnet",
        "ec2:DeleteRouteTable",
        "ec2:DeleteRoute",
        "ec2:DisassociateRouteTable",
        "ec2:DeleteNatGateway",
        "ec2:ReleaseAddress",
        "ec2:DetachInternetGateway",
        "ec2:DeleteInternetGateway",
        "ec2:DeleteVpcEndpoints",
        "ec2:DeleteSecurityGroup",
        "ec2:RevokeSecurityGroupIngress",
        "ec2:RevokeSecurityGroupEgress",
        "ec2:TerminateInstances",
        "ec2:DeleteNetworkInterface",
        "ec2:DeleteFlowLogs",
      ]
    }
    ecs = {
      service = "ecs"
      actions = ["ecs:UpdateService", "ecs:DeleteService", "ecs:DeleteCluster"]
    }
    scaling = {
      service = "application-autoscaling"
      actions = [
        "application-autoscaling:RegisterScalableTarget",
        "application-autoscaling:DeregisterScalableTarget",
        "application-autoscaling:DeleteScalingPolicy",
        "application-autoscaling:DeleteScheduledAction",
      ]
    }
    database = {
      service = "rds"
      actions = ["rds:ModifyDBInstance", "rds:DeleteDBInstance", "rds:DeleteDBSubnetGroup"]
    }
    load_balancing = {
      service = "elasticloadbalancing"
      actions = [
        "elasticloadbalancing:ModifyLoadBalancerAttributes",
        "elasticloadbalancing:DeleteLoadBalancer",
        "elasticloadbalancing:DeleteListener",
        "elasticloadbalancing:DeleteRule",
        "elasticloadbalancing:DeleteTargetGroup",
        "wafv2:DisassociateWebACL",
      ]
    }
    firewall = {
      service = "network-firewall"
      actions = [
        "network-firewall:UpdateFirewallDeleteProtection",
        "network-firewall:UpdateSubnetChangeProtection",
        "network-firewall:UpdateFirewallPolicyChangeProtection",
        "network-firewall:UpdateLoggingConfiguration",
        "network-firewall:DeleteFirewall",
        "network-firewall:DeleteFirewallPolicy",
        "network-firewall:DeleteRuleGroup",
      ]
    }
    waf = {
      service = "wafv2"
      actions = ["wafv2:DeleteWebACL"]
    }
    functions = {
      service = "lambda"
      actions = [
        "lambda:DeleteFunction",
        "lambda:DeleteFunctionEventInvokeConfig",
        "lambda:DeleteFunctionConcurrency",
        "lambda:RemovePermission",
      ]
    }
    event_delivery = {
      service = "events"
      actions = ["events:DisableRule", "events:RemoveTargets", "events:DeleteRule", "events:DeleteEventBus"]
    }
    queues = {
      service = "sqs"
      actions = ["sqs:DeleteQueue", "sqs:SetQueueAttributes"]
    }
    topics = {
      service = "sns"
      actions = ["sns:DeleteTopic", "sns:SetTopicAttributes", "sns:Unsubscribe"]
    }
    logs = {
      service = "logs"
      actions = ["logs:DeleteLogGroup", "logs:DeleteMetricFilter", "logs:DeleteSubscriptionFilter"]
    }
    alarms = {
      service = "cloudwatch"
      actions = ["cloudwatch:DeleteAlarms"]
    }
    trails = {
      service = "cloudtrail"
      actions = ["cloudtrail:StopLogging", "cloudtrail:DeleteTrail"]
    }
    delivery_streams = {
      service = "firehose"
      actions = ["firehose:DeleteDeliveryStream"]
    }
    repositories = {
      service = "ecr"
      actions = ["ecr:DeleteLifecyclePolicy", "ecr:DeleteRepository"]
    }
    backup = {
      service = "backup"
      actions = [
        "backup:DeleteBackupPlan",
        "backup:DeleteBackupSelection",
        "backup:DeleteBackupVault",
        "backup:DeleteRestoreTestingPlan",
        "backup:DeleteRestoreTestingSelection",
      ]
    }
    parameters = {
      service = "ssm"
      actions = ["ssm:GetParameter", "ssm:DeleteParameter"]
    }
    maintenance = {
      service = "ssm"
      actions = [
        "ssm:DeleteMaintenanceWindow",
        "ssm:DeregisterTaskFromMaintenanceWindow",
        "ssm:DeregisterTargetFromMaintenanceWindow",
      ]
    }
    service_settings = {
      service = "ssm"
      actions = ["ssm:ResetServiceSetting"]
    }
    detectors = {
      service = "guardduty"
      actions = ["guardduty:DeleteDetector", "guardduty:UpdateDetector"]
    }
    analyzers = {
      service = "access-analyzer"
      actions = ["access-analyzer:DeleteAnalyzer"]
    }
    insights = {
      service = "securityhub"
      actions = ["securityhub:DeleteInsight"]
    }
    gates = {
      service = "dynamodb"
      actions = ["dynamodb:UpdateTable", "dynamodb:DeleteTable"]
    }
    secrets = {
      service = "secretsmanager"
      actions = ["secretsmanager:GetSecretValue", "secretsmanager:DeleteSecret"]
    }
    iam_roles = {
      service = "iam"
      actions = ["iam:DeleteRole", "iam:DeleteRolePolicy", "iam:DetachRolePolicy", "iam:RemoveRoleFromInstanceProfile"]
    }
    iam_profiles = {
      service = "iam"
      actions = ["iam:DeleteInstanceProfile", "iam:RemoveRoleFromInstanceProfile"]
    }
    iam_policies = {
      service = "iam"
      actions = ["iam:DeletePolicy", "iam:DeletePolicyVersion"]
    }
    key_aliases = {
      service = "kms"
      actions = ["kms:DeleteAlias"]
    }
  }
  retirement_reads = [
    "ec2:Describe*",
    "ecs:Describe*",
    "ecs:List*",
    "application-autoscaling:Describe*",
    "application-autoscaling:ListTagsForResource",
    "rds:Describe*",
    "rds:ListTagsForResource",
    "elasticloadbalancing:Describe*",
    "network-firewall:Describe*",
    "network-firewall:List*",
    "wafv2:GetWebACL",
    "wafv2:GetWebACLForResource",
    "wafv2:ListTagsForResource",
    "wafv2:ListResourcesForWebACL",
    "lambda:GetFunction",
    "lambda:GetFunctionConfiguration",
    "lambda:GetFunctionConcurrency",
    "lambda:GetFunctionCodeSigningConfig",
    "lambda:GetFunctionEventInvokeConfig",
    "lambda:GetPolicy",
    "lambda:ListVersionsByFunction",
    "lambda:ListTags",
    "events:Describe*",
    "events:List*",
    "sqs:GetQueueAttributes",
    "sqs:GetQueueUrl",
    "sqs:ListQueueTags",
    "sns:GetTopicAttributes",
    "sns:GetSubscriptionAttributes",
    "sns:ListTagsForResource",
    "sns:ListSubscriptionsByTopic",
    "logs:Describe*",
    "logs:ListTagsForResource",
    "logs:ListTagsLogGroup",
    "cloudwatch:DescribeAlarms",
    "cloudwatch:ListTagsForResource",
    "cloudtrail:DescribeTrails",
    "cloudtrail:GetTrail",
    "cloudtrail:GetTrailStatus",
    "cloudtrail:ListTags",
    "cloudtrail:GetEventSelectors",
    "cloudtrail:GetInsightSelectors",
    "firehose:DescribeDeliveryStream",
    "firehose:ListTagsForDeliveryStream",
    "ecr:DescribeRepositories",
    "ecr:GetLifecyclePolicy",
    "ecr:ListTagsForResource",
    "backup:DescribeBackupVault",
    "backup:GetBackupPlan",
    "backup:GetBackupSelection",
    "backup:GetRestoreTestingPlan",
    "backup:GetRestoreTestingSelection",
    "backup:ListTags",
    "ssm:DescribeMaintenanceWindows",
    "ssm:GetMaintenanceWindow",
    "ssm:GetMaintenanceWindowTask",
    "ssm:DescribeMaintenanceWindowTargets",
    "ssm:ListTagsForResource",
    "ssm:GetServiceSetting",
    "guardduty:GetDetector",
    "guardduty:ListTagsForResource",
    "access-analyzer:GetAnalyzer",
    "securityhub:DescribeHub",
    "securityhub:GetEnabledStandards",
    "securityhub:GetInsights",
    "securityhub:ListTagsForResource",
    "dynamodb:DescribeTable",
    "dynamodb:DescribeContinuousBackups",
    "dynamodb:DescribeTimeToLive",
    "dynamodb:ListTagsOfResource",
    "secretsmanager:DescribeSecret",
    "secretsmanager:GetResourcePolicy",
    "secretsmanager:ListSecretVersionIds",
    "kms:DescribeKey",
    "kms:GetKeyPolicy",
    "kms:GetKeyRotationStatus",
    "kms:ListResourceTags",
    "kms:ListAliases",
  ]
  retirement_account_capabilities = {
    event_bus_policy = ["events:RemovePermission"]
    config           = ["config:DescribeConfigurationRecorders", "config:DescribeConfigurationRecorderStatus", "config:DescribeDeliveryChannels", "config:DescribeConfigRules", "config:DescribeRemediationConfigurations", "config:ListTagsForResource", "config:StopConfigurationRecorder", "config:DeleteConfigurationRecorder", "config:DeleteDeliveryChannel", "config:DeleteConfigRule", "config:DeleteRemediationConfiguration"]
    securityhub      = ["securityhub:DescribeHub", "securityhub:GetEnabledStandards", "securityhub:ListEnabledProductsForImport", "securityhub:BatchDisableStandards", "securityhub:DisableImportFindingsForProduct", "securityhub:DisableSecurityHub", "securityhub:DescribeSecurityHubV2", "securityhub:DisableSecurityHubV2"]
    inspector        = ["inspector2:BatchGetAccountStatus", "inspector2:Disable"]
  }
  retirement_scopes = var.foundation_retirement == null ? {} : {
    for name, arns in var.foundation_retirement.resources : name => {
      actions = try(local.retirement_capabilities[name].actions, [])
      arns    = sort(distinct(concat(tolist(arns), name == "logs" ? [for arn in arns : "${arn}:*"] : [])))
    } if contains(keys(local.retirement_capabilities), name) && length(arns) > 0
  }
  retirement_account_actions = var.foundation_retirement == null ? [] : distinct(flatten([
    for name in var.foundation_retirement.account_controls : lookup(local.retirement_account_capabilities, name, [])
  ]))
  retirement_protected = var.foundation_retirement == null ? [] : sort(distinct(concat(
    tolist(var.foundation_retirement.protected_resource_arns),
    [
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:role/foundation-retirement/*",
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:policy/foundation-retirement/*",
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:oidc-provider/*",
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:role/${var.name_prefix}-github-*",
    ],
  )))
  # Eight stable groups plus support stay below the default attachment quota.
  retirement_policy_groups = {
    network       = ["network", "firewall"]
    workload      = ["ecs", "scaling", "functions"]
    data          = ["database", "gates", "secrets", "backup"]
    ingress       = ["load_balancing", "waf"]
    delivery      = ["event_delivery", "queues", "topics", "repositories"]
    observability = ["logs", "alarms", "trails", "delivery_streams"]
    security      = ["parameters", "maintenance", "service_settings", "detectors", "analyzers", "insights"]
    identity      = ["iam_roles", "iam_profiles", "iam_policies", "key_aliases"]
  }
  retirement_grant_groups = {
    for group, capabilities in local.retirement_policy_groups : group => {
      for name, scope in local.retirement_scopes : name => scope if contains(capabilities, name)
    } if length(setintersection(toset(capabilities), toset(keys(local.retirement_scopes)))) > 0
  }
}
