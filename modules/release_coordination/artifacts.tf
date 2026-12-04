resource "aws_kms_key" "artifacts" {
  description             = "Protected saved-plan bundles for ${var.name_prefix}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.artifact_key.json
  tags                    = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "artifacts" {
  name          = "alias/${var.name_prefix}/release-artifacts"
  target_key_id = aws_kms_key.artifacts.key_id
}

resource "aws_s3_bucket" "artifacts" {
  bucket        = var.artifact_bucket_name
  force_destroy = false
  tags          = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket                  = aws_s3_bucket.artifacts.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.artifacts.arn
    }
    bucket_key_enabled = true
  }
}

# No automatic expiry: retention/deletion must account for unresolved releases.
resource "aws_s3_bucket_policy" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id
  policy = data.aws_iam_policy_document.artifact_bucket.json
}

resource "aws_iam_role" "artifact_transport" {
  for_each = local.artifact_roles

  name                 = each.value.name
  path                 = "/release-artifacts/"
  assume_role_policy   = data.aws_iam_policy_document.artifact_trust[each.key].json
  permissions_boundary = aws_iam_policy.artifact_transport[each.key].arn
  tags                 = local.tags
}

resource "aws_iam_policy" "artifact_transport" {
  for_each = local.artifact_roles

  name   = each.value.name
  path   = "/release-artifacts/"
  policy = data.aws_iam_policy_document.artifact_transport[each.key].json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "artifact_transport" {
  for_each = local.artifact_roles

  role       = aws_iam_role.artifact_transport[each.key].name
  policy_arn = aws_iam_policy.artifact_transport[each.key].arn
}
