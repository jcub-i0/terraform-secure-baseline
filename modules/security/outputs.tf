output "logs_cmk_arn" {
  description = "The ARN of the KMS CMK"
  value       = aws_kms_key.logs.arn
}

output "rds_performance_insights_cmk_arn" {
  description = "Customer-managed KMS key ARN for RDS Performance/Database Insights."
  value       = aws_kms_key.rds_performance_insights.arn
}

output "ebs_cmk_arn" {
  description = "The ARN of the EBS KMS CMK"
  value       = aws_kms_key.ebs.arn
}

output "ebs_cmk_alias_arn" {
  description = "The EBS KMS CMK alias"
  value       = aws_kms_alias.ebs.arn
}

output "lambda_cmk_arn" {
  description = "ARN of the Lambda CMK KMS key used to encrypt environment variables"
  value       = aws_kms_key.lambda.arn
}

output "secrets_manager_cmk_arn" {
  description = "ARN of the SecretsManager CMK"
  value       = aws_kms_key.secrets_manager.arn
}

output "secrets_manager_cmk_alias_arn" {
  description = "ARN of the SecretsManager CMK's alias"
  value       = aws_kms_alias.secrets_manager.arn
}

output "backup_vault_cmk_arn" {
  description = "ARN of the Backup Vault CMK"
  value       = aws_kms_key.backup_vault.arn
}

output "backup_vault_cmk_alias_arn" {
  description = "ARN of the Backup Vault CMK's alias"
  value       = aws_kms_alias.backup_vault.arn
}

output "ecr_cmk_arn" {
  description = "ARN of the CMK used for ECR encryption"
  value       = aws_kms_key.ecr.arn
}

output "ecr_cmk_alias_arn" {
  description = "ARN of the CMK used for ECR encryption's alias"
  value       = aws_kms_alias.ecr.arn
}

##################################
# TAMPER DETECTION MODULE OUTPUTS
##################################

output "tamper_detection_rule_name" {
  value = module.tamper_detection.tamper_detection_rule_name
}

output "tamper_detection_rule_arn" {
  value = module.tamper_detection.tamper_detection_rule_arn
}

output "job_admission_gate_cmk_arns" {
  description = "Foundation-owned job admission CMK ARNs keyed by application ID."

  value = {
    for application, key in aws_kms_key.job_admission_gate :
    application => key.arn
  }
}

output "application_job_cmk_arns" {
  description = "Foundation-owned, application-dedicated job key ARNs keyed by application ID."
  value = {
    for application in var.job_encryption_applications : application => {
      request_queue_cmk_arn    = aws_kms_key.application_job_requests[application].arn
      completion_queue_cmk_arn = aws_kms_key.application_job_completion[application].arn
      execution_ledger_cmk_arn = aws_kms_key.application_job_ledger[application].arn
      logs_cmk_arn             = aws_kms_key.application_job_logs[application].arn
    }
  }
}
