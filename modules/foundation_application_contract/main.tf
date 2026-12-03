data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

resource "aws_ssm_parameter" "foundation" {
  name           = local.parameter_name
  description    = "Non-secret foundation references; deployment eligibility requires independent protected approval."
  type           = "String"
  tier           = "Standard"
  data_type      = "text"
  insecure_value = local.contract_value

  tags = {
    Environment = var.environment
    Terraform   = "true"
  }

  lifecycle {
    precondition {
      condition     = local.contract_bytes <= 4096
      error_message = "The foundation contract exceeds the 4096-byte Standard parameter limit. Review the published inventory; do not truncate it or silently upgrade the tier."
    }
  }
}