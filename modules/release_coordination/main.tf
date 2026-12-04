resource "aws_kms_key" "coordination" {
  description             = "Protected release coordination for ${var.name_prefix}"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.coordination_key.json
  tags                    = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "coordination" {
  name          = "alias/${var.name_prefix}/release-coordination"
  target_key_id = aws_kms_key.coordination.key_id
}

resource "aws_dynamodb_table" "coordination" {
  name         = local.table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled     = true
    kms_key_arn = aws_kms_key.coordination.arn
  }

  ttl {
    attribute_name = "expires_at"
    enabled        = false
  }

  deletion_protection_enabled = true
  # The controller owns records. Missing records authorize nothing; no TTL can
  # release a reservation while an earlier executor may still be mutating AWS.
  tags = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_dynamodb_resource_policy" "coordination" {
  resource_arn = aws_dynamodb_table.coordination.arn
  policy       = data.aws_iam_policy_document.coordination_table.json
}

resource "aws_iam_role" "coordinator" {
  name                 = local.coordinator_role_name
  path                 = "/release-coordination/"
  assume_role_policy   = data.aws_iam_policy_document.coordinator_trust.json
  permissions_boundary = aws_iam_policy.coordinator.arn
  tags                 = local.tags
}

resource "aws_iam_policy" "coordinator" {
  name   = local.coordinator_role_name
  path   = "/release-coordination/"
  policy = data.aws_iam_policy_document.coordinator_permissions.json
  tags   = local.tags
}

resource "aws_iam_role_policy_attachment" "coordinator" {
  role       = aws_iam_role.coordinator.name
  policy_arn = aws_iam_policy.coordinator.arn
}
