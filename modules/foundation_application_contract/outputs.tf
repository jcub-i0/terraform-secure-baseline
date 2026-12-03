output "publication" {
  description = "Terraform publication metadata, not release eligibility. Protected approval must re-read and hash the exact SSM Value bytes after a successful full Apply."
  value = {
    name           = aws_ssm_parameter.foundation.name
    arn            = aws_ssm_parameter.foundation.arn
    version        = aws_ssm_parameter.foundation.version
    schema_version = 1
    value_sha256   = sha256(local.contract_value)
  }
}
