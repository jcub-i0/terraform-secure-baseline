# Application-dedicated keys are administered in foundation state. Runtime roles
# use independently approved IAM grants and boundaries through account delegation.
# Keep old keys available while encrypted messages, logs, or backups remain.

resource "aws_kms_key" "application_job_requests" {
  for_each = var.job_encryption_applications

  description             = "Application request delivery CMK for ${var.name_prefix}-${each.key}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.application_job_requests[each.key].json

  tags = {
    Name        = "${var.name_prefix}-${each.key}-job-requests-cmk"
    Environment = var.environment
    Application = each.key
    Terraform   = "true"
  }
}

resource "aws_kms_alias" "application_job_requests" {
  for_each = var.job_encryption_applications

  name          = "alias/${var.name_prefix}/${each.key}/job-requests"
  target_key_id = aws_kms_key.application_job_requests[each.key].key_id
}

resource "aws_kms_key" "application_job_completion" {
  for_each = var.job_encryption_applications

  description             = "Application completion delivery CMK for ${var.name_prefix}-${each.key}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.application_job_completion[each.key].json

  tags = {
    Name        = "${var.name_prefix}-${each.key}-job-completion-cmk"
    Environment = var.environment
    Application = each.key
    Terraform   = "true"
  }
}

resource "aws_kms_alias" "application_job_completion" {
  for_each = var.job_encryption_applications

  name          = "alias/${var.name_prefix}/${each.key}/job-completion"
  target_key_id = aws_kms_key.application_job_completion[each.key].key_id
}

resource "aws_kms_key" "application_job_ledger" {
  for_each = var.job_encryption_applications

  description             = "Application execution ledger CMK for ${var.name_prefix}-${each.key}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.application_job_account[0].json

  tags = {
    Name        = "${var.name_prefix}-${each.key}-job-ledger-cmk"
    Environment = var.environment
    Application = each.key
    Terraform   = "true"
  }
}

resource "aws_kms_alias" "application_job_ledger" {
  for_each = var.job_encryption_applications

  name          = "alias/${var.name_prefix}/${each.key}/job-ledger"
  target_key_id = aws_kms_key.application_job_ledger[each.key].key_id
}

resource "aws_kms_key" "application_job_logs" {
  for_each = var.job_encryption_applications

  description             = "Application job logs CMK for ${var.name_prefix}-${each.key}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.application_job_logs[each.key].json

  tags = {
    Name        = "${var.name_prefix}-${each.key}-job-logs-cmk"
    Environment = var.environment
    Application = each.key
    Terraform   = "true"
  }
}

resource "aws_kms_alias" "application_job_logs" {
  for_each = var.job_encryption_applications

  name          = "alias/${var.name_prefix}/${each.key}/job-logs"
  target_key_id = aws_kms_key.application_job_logs[each.key].key_id
}
