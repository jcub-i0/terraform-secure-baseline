locals {
  # Normal administrators and backend roles use account delegation and need
  # identity-policy permissions. Existing recovery roles receive direct grants.
  key_policy = {
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "DelegateAdministrationToPlatformRoles"
        Effect    = "Allow"
        Principal = { AWS = local.account_arn }
        Action    = "kms:*"
        Resource  = "*"
        Condition = { ArnEquals = { "aws:PrincipalArn" = local.admin_roles } }
      },
      {
        Sid       = "DelegateBackendEncryptionThroughS3"
        Effect    = "Allow"
        Principal = { AWS = local.account_arn }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:GenerateDataKey"]
        Resource  = "*"
        Condition = {
          ArnEquals = { "aws:PrincipalArn" = local.backend_roles }
          StringEquals = {
            "kms:CallerAccount"                = data.aws_caller_identity.current.account_id
            "kms:ViaService"                   = "s3.${data.aws_region.current.region}.${data.aws_partition.current.dns_suffix}"
            "kms:EncryptionContext:aws:s3:arn" = local.bucket_arn
          }
        }
      },
      {
        Sid       = "DelegateBackendKeyDescription"
        Effect    = "Allow"
        Principal = { AWS = local.account_arn }
        Action    = "kms:DescribeKey"
        Resource  = "*"
        Condition = { ArnEquals = { "aws:PrincipalArn" = local.backend_roles } }
      }
      ], length(local.recovery_roles) == 0 ? [] : [{
        Sid       = "AllowRetainedKeyPolicyRecovery"
        Effect    = "Allow"
        Principal = { AWS = local.recovery_roles }
        Action    = ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:PutKeyPolicy"]
        Resource  = "*"
    }])
  }

  # Normal backend access is deny-only; recovery grants policy repair only.
  bucket_policy = {
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "DenyUnapprovedBackendPrincipals"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { ArnNotEqualsIfExists = { "aws:PrincipalArn" = local.all_roles } }
      },
      {
        Sid       = "DenyNonBackendOperationsExceptAdministrators"
        Effect    = "Deny"
        Principal = "*"
        NotAction = [
          "s3:ListBucket", "s3:GetBucketLocation",
          "s3:GetObject", "s3:PutObject", "s3:DeleteObject"
        ]
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { ArnNotEqualsIfExists = { "aws:PrincipalArn" = local.policy_admin_roles } }
      },
      {
        Sid         = "DenyOtherObjectsExceptAdministrators"
        Effect      = "Deny"
        Principal   = "*"
        Action      = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        NotResource = [local.state_object_arn, local.lock_object_arn]
        Condition   = { ArnNotEqualsIfExists = { "aws:PrincipalArn" = local.admin_roles } }
      },
      {
        Sid       = "DenyStateWritesExceptApplyAndAdministrators"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = local.state_object_arn
        Condition = {
          ArnNotEqualsIfExists = {
            "aws:PrincipalArn" = sort(concat(local.admin_roles, local.state_writer_roles))
          }
        }
      },
      {
        Sid       = "DenyStateDeletionExceptAdministrators"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:DeleteObject"
        Resource  = local.state_object_arn
        Condition = { ArnNotEqualsIfExists = { "aws:PrincipalArn" = local.admin_roles } }
      },
      {
        Sid       = "RequireKmsEncryption"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${local.bucket_arn}/*"
        Condition = { StringNotEquals = { "s3:x-amz-server-side-encryption" = "aws:kms" } }
      },
      {
        Sid       = "RequireBackendKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${local.bucket_arn}/*"
        Condition = { StringNotEquals = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.state.arn } }
      }
      ], length(local.recovery_roles) == 0 ? [] : [
      {
        Sid       = "AllowRetainedBucketPolicyRecovery"
        Effect    = "Allow"
        Principal = { AWS = local.recovery_roles }
        Action    = ["s3:GetBucketPolicy", "s3:PutBucketPolicy"]
        Resource  = local.bucket_arn
        }], length(local.recovery_roles) == 0 ? [] : [{
        Sid       = "DenyOtherOperationsForAccessRecovery"
        Effect    = "Deny"
        Principal = "*"
        NotAction = ["s3:GetBucketPolicy", "s3:PutBucketPolicy"]
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { ArnEquals = { "aws:PrincipalArn" = local.recovery_roles } }
      }
    ])
  }
}
