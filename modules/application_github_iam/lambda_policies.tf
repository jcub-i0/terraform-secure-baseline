locals {
  broker_function_arn = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:function:${var.name_prefix}-job-broker"
  broker_mapping_arn  = "arn:${data.aws_partition.current.partition}:lambda:${local.regional_account}:event-source-mapping:*"
}

data "aws_iam_policy_document" "broker_lambda" {
  for_each = var.broker_lambda == null ? {} : local.deployment_environments

  statement {
    sid    = "BrokerFunctionConfiguration"
    effect = "Allow"
    actions = concat([
      "lambda:GetFunction", "lambda:GetFunctionConfiguration",
      "lambda:GetFunctionCodeSigningConfig", "lambda:GetFunctionConcurrency",
      "lambda:ListVersionsByFunction", "lambda:ListTags",
      ], each.key == "apply" ? [
      "lambda:CreateFunction", "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration",
      "lambda:DeleteFunction", "lambda:PutFunctionConcurrency", "lambda:TagResource", "lambda:UntagResource",
    ] : [])
    resources = [local.broker_function_arn]
  }

  # UUIDs are assigned by Lambda. FunctionArn restricts mapping operations to
  # this function; CreateEventSourceMapping has no resource-level ARN support.
  statement {
    sid    = "BrokerMappingConfiguration"
    effect = "Allow"
    actions = concat(["lambda:GetEventSourceMapping"], each.key == "apply" ? [
      "lambda:UpdateEventSourceMapping", "lambda:DeleteEventSourceMapping",
    ] : [])
    resources = [local.broker_mapping_arn]
    condition {
      test     = "ArnEquals"
      variable = "lambda:FunctionArn"
      values   = [local.broker_function_arn]
    }
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "CreateBrokerMappings"
      effect    = "Allow"
      actions   = ["lambda:CreateEventSourceMapping"]
      resources = ["*"]
      condition {
        test     = "ArnEquals"
        variable = "lambda:FunctionArn"
        values   = [local.broker_function_arn]
      }
    }
  }

  # The current mappings have no tags. Do not grant account-wide mapping tag
  # writes: TagResource does not support lambda:FunctionArn conditions.
  statement {
    sid       = "ReadMappingTags"
    effect    = "Allow"
    actions   = ["lambda:ListTags"]
    resources = [local.broker_mapping_arn]
  }

  statement {
    sid       = "ReadApprovedArtifactVersion"
    effect    = "Allow"
    actions   = ["s3:GetObjectVersion"]
    resources = [var.broker_lambda.artifact.object_arn]
    condition {
      test     = "StringEquals"
      variable = "s3:VersionId"
      values   = [var.broker_lambda.artifact.version_id]
    }
  }

  statement {
    sid       = "DescribeLambdaKeys"
    effect    = "Allow"
    actions   = ["kms:DescribeKey"]
    resources = compact([var.broker_lambda.environment_cmk_arn, var.broker_lambda.artifact.cmk_arn])
  }

  statement {
    sid       = "LambdaEnvironmentEncryption"
    effect    = "Allow"
    actions   = each.key == "apply" ? ["kms:Decrypt", "kms:Encrypt"] : ["kms:Decrypt"]
    resources = [var.broker_lambda.environment_cmk_arn]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["lambda.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
    }
    condition {
      test     = "StringEquals"
      variable = "kms:CallerAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  dynamic "statement" {
    for_each = each.key == "apply" ? [true] : []
    content {
      sid       = "LambdaEnvironmentServiceGrant"
      effect    = "Allow"
      actions   = ["kms:CreateGrant"]
      resources = [var.broker_lambda.environment_cmk_arn]
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["lambda.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
      condition {
        test     = "Bool"
        variable = "kms:GrantIsForAWSResource"
        values   = ["true"]
      }
    }
  }

  dynamic "statement" {
    for_each = var.broker_lambda.artifact.cmk_arn == null ? [] : [var.broker_lambda.artifact.cmk_arn]
    content {
      sid       = "DecryptApprovedArtifactThroughS3"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = [statement.value]
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [data.aws_caller_identity.current.account_id]
      }
      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:s3:arn"
        values = [
          var.broker_lambda.artifact.object_arn,
          split("/", var.broker_lambda.artifact.object_arn)[0],
        ]
      }
    }
  }
}

resource "aws_iam_policy" "broker_lambda" {
  for_each = var.broker_lambda == null ? {} : local.deployment_environments

  name   = "${var.name_prefix}-${each.key}-broker-lambda"
  path   = "/application-deployment/"
  policy = data.aws_iam_policy_document.broker_lambda[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "broker_lambda" {
  for_each = aws_iam_policy.broker_lambda

  role       = aws_iam_role.deployment[each.key].name
  policy_arn = each.value.arn
}
