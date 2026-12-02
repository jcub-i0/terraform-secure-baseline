#############################
# PLATFORM GITHUB IAM MODULE
#############################

data "aws_partition" "current" {}

## Build GitHub OIDC subject strings dynamically
locals {
  # GitHub-Plan role
  plan_oidc_subjects_github = [
    "repo:${var.owner_github}/${var.repo_github}:environment:${var.environment}-plan"
  ]

  # GitHub-Apply role
  apply_branch_subjects_github = [
    for branch in var.branches_apply_github :
    "repo:${var.owner_github}/${var.repo_github}:ref:refs/heads/${branch}"
  ]

  apply_environment_subjects_github = var.environment_apply_github != null ? [
    "repo:${var.owner_github}/${var.repo_github}:environment:${var.environment_apply_github}"
  ] : []

  apply_oidc_subjects_github = (
    var.environment_apply_github != null
    ? local.apply_environment_subjects_github
    : local.apply_branch_subjects_github
  )

  # GitHub-Image-Publisher role
  image_publisher_oidc_subjects_github = [
    for branch in var.branches_image_publisher_github :
    "repo:${var.owner_github}/${var.repo_github}:ref:refs/heads/${branch}"
  ]
}

# GitHub OIDC provider
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  client_id_list = [
    "sts.amazonaws.com"
  ]

  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1"
  ]
}

# GitHub-Plan resources
## GitHub-Plan trust policy
data "aws_iam_policy_document" "plan_oidc_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.plan_oidc_subjects_github
    }
  }
}

# GitHub-Plan permissions policy
resource "aws_iam_role" "github_plan" {
  name               = "${var.name_prefix}-github-plan-role"
  assume_role_policy = data.aws_iam_policy_document.plan_oidc_assume_role.json
}

data "aws_iam_policy_document" "github_plan" {
  statement {
    sid       = "TerraformStateBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [var.tf_state_bucket_arn]
  }

  statement {
    sid       = "TerraformStateObjectAccess"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["${var.tf_state_bucket_arn}/*"]
  }

  statement {
    sid    = "TerraformStateLockfileAccess"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject"
    ]
    resources = ["${var.tf_state_bucket_arn}/*.tflock"]
  }

  statement {
    sid     = "SecretsManagerRead"
    effect  = "Allow"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      "arn:${data.aws_partition.current.partition}:secretsmanager:${var.primary_region}:${var.account_id}:secret:${var.name_prefix}/*"
    ]
  }

  statement {
    sid       = "SecretsManagerRandomPassword"
    effect    = "Allow"
    actions   = ["secretsmanager:GetRandomPassword"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = var.tf_state_bucket_cmk_arn != null ? [var.tf_state_bucket_cmk_arn] : []

    content {
      sid    = "TerraformStateBucketKmsAccess"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey",
        "kms:Encrypt",
        "kms:GenerateDataKey"
      ]
      resources = [statement.value]
    }
  }

  dynamic "statement" {
    for_each = var.lambda_cmk_arn != null ? [var.lambda_cmk_arn] : []

    content {
      sid    = "LambdaKmsDecrypt"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey"
      ]
      resources = [statement.value]
    }
  }

  dynamic "statement" {
    for_each = var.secrets_manager_cmk_arn != null ? [var.secrets_manager_cmk_arn] : []
    content {
      sid    = "SecretsManagerKmsDecrypt"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey"
      ]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_policy" "github_plan" {
  name   = "${var.name_prefix}-github-plan-policy"
  policy = data.aws_iam_policy_document.github_plan.json
}

resource "aws_iam_role_policy_attachment" "github_plan_attach" {
  role       = aws_iam_role.github_plan.name
  policy_arn = aws_iam_policy.github_plan.arn
}

resource "aws_iam_role_policy_attachment" "readonly_github_plan_attach" {
  role       = aws_iam_role.github_plan.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/ReadOnlyAccess"
}

# GitHub-Apply resources
## GitHub-Apply trust policy
data "aws_iam_policy_document" "apply_oidc_assume_role" {
  count = var.enable_apply_role_github ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.apply_oidc_subjects_github
    }
  }
}

## GitHub-Apply role
resource "aws_iam_role" "github_apply" {
  count = var.enable_apply_role_github ? 1 : 0

  name               = "${var.name_prefix}-github-apply-role"
  assume_role_policy = data.aws_iam_policy_document.apply_oidc_assume_role[0].json
}

## GitHub-Apply role policy
data "aws_iam_policy_document" "github_apply" {
  count = var.enable_apply_role_github ? 1 : 0

  statement {
    sid       = "TerraformStateBucketList"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [var.tf_state_bucket_arn]
  }

  statement {
    sid    = "TerraformStateObjectAccess"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject"
    ]
    resources = ["${var.tf_state_bucket_arn}/*"]
  }

  statement {
    sid     = "SecretsManagerRead"
    effect  = "Allow"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      "arn:${data.aws_partition.current.partition}:secretsmanager:${var.primary_region}:${var.account_id}:secret:${var.name_prefix}/*"
    ]
  }

  statement {
    sid       = "SecretsManagerRandomPassword"
    effect    = "Allow"
    actions   = ["secretsmanager:GetRandomPassword"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = var.tf_state_bucket_cmk_arn != null ? [var.tf_state_bucket_cmk_arn] : []

    content {
      sid    = "TerraformStateBucketKmsAccess"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey",
        "kms:Encrypt",
        "kms:GenerateDataKey"
      ]
      resources = [statement.value]
    }
  }

  dynamic "statement" {
    for_each = var.lambda_cmk_arn != null ? [var.lambda_cmk_arn] : []

    content {
      sid    = "LambdaKmsDecrypt"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey"
      ]
      resources = [statement.value]
    }
  }

  dynamic "statement" {
    for_each = var.secrets_manager_cmk_arn != null ? [var.secrets_manager_cmk_arn] : []
    content {
      sid    = "SecretsManagerKmsDecrypt"
      effect = "Allow"
      actions = [
        "kms:Decrypt",
        "kms:DescribeKey"
      ]
      resources = [statement.value]
    }
  }
}

resource "aws_iam_policy" "github_apply" {
  count  = var.enable_apply_role_github ? 1 : 0
  name   = "${var.name_prefix}-github-apply-policy"
  policy = data.aws_iam_policy_document.github_apply[0].json
}

resource "aws_iam_role_policy_attachment" "github_apply_attach" {
  count = var.enable_apply_role_github ? 1 : 0

  role       = aws_iam_role.github_apply[0].name
  policy_arn = aws_iam_policy.github_apply[0].arn
}

## AWS-managed AdministratorAccessRole policy
resource "aws_iam_role_policy_attachment" "admin_github_apply_attach" {
  count = var.enable_apply_role_github ? 1 : 0

  role       = aws_iam_role.github_apply[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AdministratorAccess"
}

# GitHub-Image-Publisher resources
## GitHub-Image-Publisher trust policy
data "aws_iam_policy_document" "image_publisher_oidc_assume_role" {
  count = var.enable_image_publisher_role_github ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.image_publisher_oidc_subjects_github
    }
  }
}

data "aws_iam_policy_document" "github_image_publisher" {
  count = var.enable_image_publisher_role_github ? 1 : 0

  statement {
    sid       = "EcrAuthorization"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrImagePublication"
    effect = "Allow"

    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart"
    ]

    resources = [
      "arn:${data.aws_partition.current.partition}:ecr:${var.primary_region}:${var.account_id}:repository/${var.name_prefix}-*"
    ]
  }
}

resource "aws_iam_policy" "github_image_publisher" {
  count = var.enable_image_publisher_role_github ? 1 : 0

  name   = "${var.name_prefix}-github-image-publisher-policy"
  policy = data.aws_iam_policy_document.github_image_publisher[0].json
}

## GitHub-Image-Publisher role
resource "aws_iam_role" "github_image_publisher" {
  count = var.enable_image_publisher_role_github ? 1 : 0

  name               = "${var.name_prefix}-github-image-publisher-role"
  assume_role_policy = data.aws_iam_policy_document.image_publisher_oidc_assume_role[0].json
}

resource "aws_iam_role_policy_attachment" "github_image_publisher_attachment" {
  count = var.enable_image_publisher_role_github ? 1 : 0

  role       = aws_iam_role.github_image_publisher[0].name
  policy_arn = aws_iam_policy.github_image_publisher[0].arn
}