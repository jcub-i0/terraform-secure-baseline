# These documents come from protected account-bootstrap configuration, never
# application state or ordinary application CI. Use aws_iam_policy_document in
# the calling configuration to describe each independently approved ceiling.
data "aws_iam_policy_document" "runtime_boundary" {
  for_each = var.runtime_roles

  source_policy_documents = [each.value.boundary_policy_json]

  dynamic "statement" {
    for_each = var.evidence_capture == null || each.key != "${var.name_prefix}-job-broker-execution" ? [] : [var.evidence_capture]

    content {
      effect    = "Allow"
      actions   = ["s3:PutObject"]
      resources = ["arn:${data.aws_partition.current.partition}:s3:::${statement.value.bucket}/${statement.value.prefix}*"]
    }
  }

  dynamic "statement" {
    for_each = var.evidence_capture == null || each.key != "${var.name_prefix}-job-broker-execution" ? [] : [var.evidence_capture]

    content {
      effect    = "Allow"
      actions   = ["kms:Encrypt", "kms:GenerateDataKey", "kms:Decrypt"]
      resources = [statement.value.kms_key_id]

      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${split(":", statement.value.kms_key_id)[3]}.${data.aws_partition.current.dns_suffix}"]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:CallerAccount"
        values   = [split(":", statement.value.kms_key_id)[4]]
      }

      condition {
        test     = "StringEquals"
        variable = "kms:EncryptionContext:aws:s3:arn"
        values   = ["arn:${data.aws_partition.current.partition}:s3:::${statement.value.bucket}"]
      }
    }
  }

  # Omit Sids so these mandatory restrictions cannot replace or be replaced by
  # caller-supplied statements with matching IDs during document composition.
  statement {
    effect    = "Deny"
    actions   = ["lambda:Invoke*"]
    resources = [local.broker_function_arn, "${local.broker_function_arn}:*"]
  }

  dynamic "statement" {
    for_each = length(local.runtime_launcher_role_arns) > 0 ? [true] : []

    content {
      effect    = "Deny"
      actions   = ["sts:AssumeRole"]
      resources = local.runtime_launcher_role_arns

      # Other runtime roles are denied unconditionally. The broker must use
      # credentials from its own function; missing context also triggers Deny.
      dynamic "condition" {
        for_each = each.key == "${var.name_prefix}-job-broker-execution" ? [true] : []

        content {
          test     = "ArnNotEqualsIfExists"
          variable = "lambda:SourceFunctionArn"
          values   = [local.broker_function_arn]
        }
      }
    }
  }
}

locals {
  # Compact only the protected broker, after the provider has composed the
  # approved input, evidence access and mandatory denials. Preserve policy
  # metadata and every statement field other than its optional label.
  runtime_boundary_json = {
    for name, doc in data.aws_iam_policy_document.runtime_boundary :
    name => local.split_deployment && name == "${var.name_prefix}-job-broker-execution" ? jsonencode(merge(
      jsondecode(doc.json),
      { Statement = [
        for s in jsondecode(doc.json).Statement : { for k, v in s : k => v if k != "Sid" }
      ] }
    )) : jsonencode(jsondecode(doc.json))
  }
}

resource "aws_iam_policy" "runtime_boundary" {
  for_each = var.runtime_roles

  name   = "${each.key}-boundary"
  path   = "/application-runtime/"
  policy = local.runtime_boundary_json[each.key]
  tags   = local.tags

  lifecycle {
    precondition {
      condition     = length(local.runtime_boundary_json[each.key]) <= 6144
      error_message = "Runtime boundary for ${each.key} uses ${length(local.runtime_boundary_json[each.key])} characters after composition. The managed policy limit is 6,144."
    }
  }
}
