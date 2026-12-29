###############
# STATE MODULE
###############

data "aws_region" "current" {}
data "aws_partition" "current" {}

# KMS KEY FOR STATE S3 BUCKET
resource "aws_kms_key" "state" {
  description             = "CMK for the the State S3 bucket"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      # ALLOW FULL ACCESS FOR ROOT ACCOUNT
      {
        Sid    = "EnableRootPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:${data.aws_partition.current.partition}:iam::${var.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      # ALLOW S3
      {
        Sid    = "AllowS3UseOfKeyForThisAccount"
        Effect = "Allow"
        Principal = {
          Service = "s3.amazonaws.com"
        }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:DescribeKey",
          "kms:CreateGrant",
          "kms:ListGrants"
        ]
        Resource = "*"
        Condition = {
          StringEquals = {
            "kms:CallerAccount" = var.account_id
            "kms:ViaService"    = "s3.${data.aws_region.current.region}.amazonaws.com"
          }
        }
      },
    ]
  })

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name        = "${var.name_prefix}-state"
    Environment = var.environment
    Terraform   = "true"
  }
}

## ALIAS FOR STATE CMK / KMS KEY
resource "aws_kms_alias" "state" {
  name          = "alias/${var.name_prefix}/state-cmk"
  target_key_id = aws_kms_key.state.key_id
}

# CREATE STATE S3 BUCKET
resource "aws_s3_bucket" "state" {
  bucket = "${var.name_prefix}-state"

  lifecycle {
    prevent_destroy = true
  }

  tags = {
    Name        = "${var.name_prefix}-state"
    Environment = var.environment
    Terraform   = "true"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  dynamic "rule" {
    for_each = var.noncurrent_version_retention_days == null ? [] : [var.noncurrent_version_retention_days]
    iterator = retention

    content {
      id     = "expire-noncurrent-versions"
      status = "Enabled"

      filter {}

      noncurrent_version_expiration {
        noncurrent_days = retention.value
      }

      expiration {
        expired_object_delete_marker = true
      }
    }
  }
}

# BLOCK PUBLIC ACCESS TO THE STATE BUCKET
resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# ENABLE SSE FOR THE STATE S3 BUCKET
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.state.arn
    }
    bucket_key_enabled = true
  }
}

# ENABLE VERSIONING FOR THE STATE S3 BUCKET
resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

## ENSURE BUCKET OWNER ALWAYS OWNS ALL OBJECTS, REGARDLESS OF UPLOADER.
## THIS DISABLES ACLs AND AVOIDS CROSS-ACCOUNT WRITE PERMISSION ISSUES.
resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# STATE S3 BUCKET POLICY
data "aws_iam_policy_document" "state_bucket" {

  # DENY CHANGING BUCKET POLICY UNLESS BUCKET ADMIN PRINCIPAL
  statement {
    sid    = "DenyBucketPolicyChanges"
    effect = "Deny"

    actions = [
      "s3:PutBucketPolicy",
      "s3:DeleteBucketPolicy"
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "ForAnyValue:ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = var.bucket_admin_principals
    }
  }

  # DENY DISABLING VERSIONING UNLESS BUCKET ADMIN PRINCIPAL
  statement {
    sid     = "DenyVersioningChanges"
    effect  = "Deny"
    actions = ["s3:PutBucketVersioning"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "ForAnyValue:ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = var.bucket_admin_principals
    }
  }

  # DENY CHANGES TO THE BUCKET ENCRYPTION CONFIG UNLESS ADMIN PRINCIPAL
  statement {
    sid     = "DenyEncryptionConfigChanges"
    effect  = "Deny"
    actions = ["s3:PutEncryptionConfiguration"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "ForAnyValue:ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = var.bucket_admin_principals
    }
  }

  # REQUIRE SSE-KMS FOR ALL STATE BUCKET WRITES
  statement {
    sid       = "DenyNonKmsObjectWrites"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption"
      values   = ["aws:kms"]
    }
  }

  # REQUIRE THE DEDICATED STATE CMK
  statement {
    sid       = "DenyIncorrectStateKmsKey"
    effect    = "Deny"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "ArnNotEqualsIfExists"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = [aws_kms_key.state.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = data.aws_iam_policy_document.state_bucket.json
}