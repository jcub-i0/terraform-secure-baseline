# The boundary is a compact API ceiling, not an identity-policy grant. Exact
# resources/actions stay in the grant policies; explicit guards protect authority.
data "aws_iam_policy_document" "foundation_retirement_boundary" {
  count = var.foundation_retirement == null ? 0 : 1

  statement {
    effect = "Allow"
    actions = [
      "ec2:Describe*",
      "ec2:Delete*",
      "ec2:DisassociateRouteTable",
      "ec2:ReleaseAddress",
      "ec2:DetachInternetGateway",
      "ec2:RevokeSecurityGroup*",
      "ec2:TerminateInstances",
      "ecs:Describe*",
      "ecs:List*",
      "ecs:Delete*",
      "ecs:UpdateService",
      "application-autoscaling:Describe*",
      "application-autoscaling:ListTagsForResource",
      "application-autoscaling:*ScalableTarget",
      "application-autoscaling:DeleteScalingPolicy",
      "application-autoscaling:DeleteScheduledAction",
      "rds:Describe*",
      "rds:ListTagsForResource",
      "rds:DeleteDB*",
      "rds:ModifyDBInstance",
      "elasticloadbalancing:Describe*",
      "elasticloadbalancing:Delete*",
      "elasticloadbalancing:ModifyLoadBalancerAttributes",
      "network-firewall:Describe*",
      "network-firewall:List*",
      "network-firewall:Delete*",
      "network-firewall:Update*Protection",
      "network-firewall:UpdateLoggingConfiguration",
      "wafv2:GetWebACL*",
      "wafv2:List*",
      "wafv2:DeleteWebACL",
      "wafv2:DisassociateWebACL",
      "lambda:Get*",
      "lambda:List*",
      "lambda:Delete*",
      "lambda:RemovePermission",
      "events:Describe*",
      "events:List*",
      "events:Delete*",
      "events:DisableRule",
      "events:Remove*",
      "sqs:GetQueue*",
      "sqs:ListQueueTags",
      "sqs:DeleteQueue",
      "sqs:SetQueueAttributes",
      "sns:Get*Attributes",
      "sns:List*",
      "sns:DeleteTopic",
      "sns:SetTopicAttributes",
      "sns:Unsubscribe",
      "logs:Describe*",
      "logs:ListTags*",
      "logs:Delete*",
      "cloudwatch:DescribeAlarms",
      "cloudwatch:ListTagsForResource",
      "cloudwatch:DeleteAlarms",
      "cloudtrail:DescribeTrails",
      "cloudtrail:Get*",
      "cloudtrail:ListTags",
      "cloudtrail:StopLogging",
      "cloudtrail:DeleteTrail",
      "firehose:DescribeDeliveryStream",
      "firehose:ListTagsForDeliveryStream",
      "firehose:DeleteDeliveryStream",
      "ecr:DescribeRepositories",
      "ecr:GetLifecyclePolicy",
      "ecr:ListTagsForResource",
      "ecr:DeleteRepository",
      "ecr:DeleteLifecyclePolicy",
      "backup:DescribeBackupVault",
      "backup:Get*",
      "backup:ListTags",
      "backup:DeleteBackupPlan",
      "backup:DeleteBackupSelection",
      "backup:DeleteBackupVault",
      "backup:DeleteRestoreTesting*",
      "ssm:DescribeMaintenance*",
      "ssm:GetMaintenance*",
      "ssm:ListTagsForResource",
      "ssm:GetServiceSetting",
      "ssm:ResetServiceSetting",
      "ssm:DeleteMaintenanceWindow",
      "ssm:Deregister*FromMaintenanceWindow",
      "ssm:GetParameter",
      "ssm:DeleteParameter",
      "guardduty:GetDetector",
      "guardduty:ListTagsForResource",
      "guardduty:DeleteDetector",
      "guardduty:UpdateDetector",
      "access-analyzer:GetAnalyzer",
      "access-analyzer:DeleteAnalyzer",
      "securityhub:Describe*",
      "securityhub:Get*",
      "securityhub:List*",
      "securityhub:DeleteInsight",
      "securityhub:BatchDisableStandards",
      "securityhub:DisableImportFindingsForProduct",
      "securityhub:DisableSecurityHub*",
      "config:Describe*",
      "config:ListTagsForResource",
      "config:DeleteConfig*",
      "config:DeleteDeliveryChannel",
      "config:DeleteRemediationConfiguration",
      "config:StopConfigurationRecorder",
      "inspector2:BatchGetAccountStatus",
      "inspector2:Disable",
      "dynamodb:Describe*",
      "dynamodb:ListTagsOfResource",
      "dynamodb:UpdateTable",
      "dynamodb:DeleteTable",
      "secretsmanager:DescribeSecret",
      "secretsmanager:Get*",
      "secretsmanager:ListSecretVersionIds",
      "secretsmanager:DeleteSecret",
      "iam:Get*",
      "iam:List*",
      "iam:DeleteRole",
      "iam:DeleteRolePolicy",
      "iam:DeletePolicy",
      "iam:DeletePolicyVersion",
      "iam:DeleteInstanceProfile",
      "iam:DetachRolePolicy",
      "iam:RemoveRoleFromInstanceProfile",
      "kms:DescribeKey",
      "kms:Get*",
      "kms:List*",
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:ScheduleKeyDeletion",
      "kms:DeleteAlias",
      "s3:GetBucket*",
      "s3:GetEncryptionConfiguration",
      "s3:GetLifecycleConfiguration",
      "s3:GetAccelerateConfiguration",
      "s3:ListBucket*",
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject*",
      "s3:DeleteBucket*",
      "s3:PutBucketOwnershipControls",
      "s3:PutBucketPublicAccessBlock",
      "s3:PutEncryptionConfiguration",
      "s3:PutLifecycleConfiguration",
    ]

    resources = ["*"]
  }

  statement {
    sid    = "DenyAuthorityExpansionAndExecution"
    effect = "Deny"
    actions = [
      "iam:Create*", "iam:Put*", "iam:Update*", "iam:Attach*", "iam:Add*", "iam:Set*", "iam:Tag*", "iam:Untag*",
      "iam:PassRole", "iam:DeleteRolePermissionsBoundary", "sts:AssumeRole*", "sts:GetFederationToken",
      "kms:PutKeyPolicy", "kms:CreateGrant", "kms:DisableKey", "kms:Update*",
      "ec2:RunInstances", "ec2:StartInstances", "ecs:RunTask", "ecs:StartTask", "ecs:ExecuteCommand", "lambda:Invoke*",
      "ssm:SendCommand", "ssm:StartAutomationExecution", "events:PutEvents", "sqs:*Message*", "sqs:PurgeQueue", "sns:Publish",
      "dynamodb:*Item", "dynamodb:Query", "dynamodb:Scan", "dynamodb:GetRecords", "dynamodb:PartiQL*",
      "s3:PutBucketPolicy", "s3:PutBucketVersioning", "s3:GetObjectVersion",
    ]

    resources = ["*"]
  }

  statement {
    sid         = "ProtectRetirementAuthority"
    effect      = "Deny"
    not_actions = ["iam:Get*", "iam:List*"]

    resources = [
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:role/foundation-retirement/*",
      "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:policy/foundation-retirement/*",
    ]
  }

  statement {
    sid       = "PreserveQuarantine"
    effect    = "Deny"
    actions   = ["iam:DetachRolePolicy"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values   = ["arn:${data.aws_partition.current.partition}:iam::aws:policy/AWSDenyAll"]
    }
  }
}

data "aws_iam_policy_document" "foundation_retirement_guard" {
  count = var.foundation_retirement == null ? 0 : 1

  # S3 ARNs omit account IDs; name matching alone cannot establish ownership.
  statement {
    sid       = "KeepBucketsInAccount"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "aws:ResourceAccount"
      values   = [var.account_id]
    }
  }

  statement {
    sid         = "KeepRegionalOperationsInScope"
    effect      = "Deny"
    not_actions = ["iam:*", "s3:*", "sts:GetCallerIdentity"]
    resources   = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = [var.primary_region]
    }
  }

  dynamic "statement" {
    for_each = {
      iam_roles    = ["iam:DeleteRole", "iam:DeleteRolePolicy", "iam:DetachRolePolicy"]
      iam_profiles = ["iam:DeleteInstanceProfile", "iam:RemoveRoleFromInstanceProfile"]
      iam_policies = ["iam:DeletePolicy", "iam:DeletePolicyVersion"]
    }

    content {
      effect        = "Deny"
      actions       = statement.value
      resources     = length(lookup(var.foundation_retirement.resources, statement.key, [])) == 0 ? ["*"] : null
      not_resources = length(lookup(var.foundation_retirement.resources, statement.key, [])) == 0 ? null : sort(tolist(var.foundation_retirement.resources[statement.key]))
    }
  }

  statement {
    sid    = "LimitDisposableBucketAdministration"
    effect = "Deny"
    actions = [
      "s3:DeleteBucket*",
      "s3:PutBucketOwnershipControls",
      "s3:PutBucketPublicAccessBlock",
      "s3:PutEncryptionConfiguration",
      "s3:PutLifecycleConfiguration",
    ]

    resources     = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? ["*"] : null
    not_resources = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? null : sort(tolist(var.foundation_retirement.disposable_bucket_arns))
  }

  statement {
    sid         = "ProtectRetainedResources"
    effect      = "Deny"
    not_actions = ["iam:Get*", "iam:List*", "dynamodb:Describe*", "s3:GetBucket*", "s3:ListBucket*", "kms:DescribeKey", "kms:Get*", "kms:List*"]
    resources   = local.retirement_protected
  }

  statement {
    sid         = "ProtectBackendAdministration"
    effect      = "Deny"
    not_actions = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources   = [var.tf_state_bucket_arn, "${var.tf_state_bucket_arn}/*"]
  }

  statement {
    sid           = "ReadOnlySelectedStateObjects"
    effect        = "Deny"
    actions       = ["s3:GetObject", "s3:PutObject"]
    not_resources = [local.retirement_state_arn, local.retirement_lock_arn]
  }

  statement {
    sid           = "DeleteOnlyLockAndApprovedObjects"
    effect        = "Deny"
    actions       = ["s3:DeleteObject"]
    not_resources = concat([local.retirement_lock_arn], [for arn in var.foundation_retirement.disposable_bucket_arns : "${arn}/*"])
  }

  statement {
    sid           = "PreserveUnapprovedObjectVersions"
    effect        = "Deny"
    actions       = ["s3:DeleteObjectVersion"]
    resources     = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? ["*"] : null
    not_resources = length(var.foundation_retirement.disposable_bucket_arns) == 0 ? null : [for arn in var.foundation_retirement.disposable_bucket_arns : "${arn}/*"]
  }

  statement {
    sid           = "PreserveUnapprovedKeys"
    effect        = "Deny"
    actions       = ["kms:ScheduleKeyDeletion"]
    resources     = length(var.foundation_retirement.deletable_key_arns) == 0 ? ["*"] : null
    not_resources = length(var.foundation_retirement.deletable_key_arns) == 0 ? null : sort(tolist(var.foundation_retirement.deletable_key_arns))
  }
}
