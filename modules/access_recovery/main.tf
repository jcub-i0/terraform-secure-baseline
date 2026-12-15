data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "aws_iam_role" "recovery" {
  name                 = "${var.name_prefix}-access-recovery"
  description          = "Retained role for explicitly delegated resource-policy recovery"
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"

    Statement = [{
      Sid    = "AllowApprovedIdentityCenterAdministrators"
      Effect = "Allow"
      Action = "sts:AssumeRole"

      Principal = {
        AWS = "arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"
      }

      Condition = {
        ArnLike = {
          "aws:PrincipalArn" = sort(tolist(var.trusted_identity_center_role_arn_patterns))
        }
      }
    }]
  })

  tags = {
    Name        = "${var.name_prefix}-access-recovery"
    Environment = var.environment
    Terraform   = "true"
    Purpose     = "AccessRecovery"
  }

  lifecycle {
    prevent_destroy = true
  }
}