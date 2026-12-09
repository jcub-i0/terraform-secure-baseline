# Real local IAM rendering; no AWS calls. All tests are plan-only.
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "test"
  secret_key                  = "test"
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
}
override_data {
  target = data.aws_partition.current
  values = { partition = "aws", dns_suffix = "amazonaws.com" }
}
override_resource {
  target          = aws_iam_openid_connect_provider.github
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com" }
}
override_resource {
  target          = aws_iam_policy.foundation_retirement_boundary[0]
  override_during = plan
  values          = { arn = "arn:aws:iam::123456789012:policy/foundation-retirement/unit-dev-foundation-retire-boundary" }
}
variables {
  cloud_name              = "unit"
  environment             = "dev"
  name_prefix             = "unit-dev"
  primary_region          = "us-east-1"
  account_id              = "123456789012"
  owner_github            = "example"
  repo_github             = "platform"
  tf_state_bucket_arn     = "arn:aws:s3:::unit-dev-state"
  tf_state_bucket_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
}
run "legacy_defaults" {
  command = plan
  assert {
    condition     = (output.foundation_retirement == null && length(aws_iam_role.foundation_retirement) == 0 && length(aws_iam_policy.foundation_retirement_grants) == 0 && aws_iam_role.github_plan.name == "unit-dev-github-plan-role")
    error_message = "Retirement contract changed."
  }
}

run "legacy_wildcard_trust_unchanged" {
  command = plan
  variables {
    owner_github             = "ex*"
    environment_apply_github = "dev-*"
    enable_apply_role_github = true
  }
  assert {
    condition     = (length(aws_iam_role.foundation_retirement) == 0 && length(aws_iam_role.github_apply) == 1)
    error_message = "Retirement contract changed."
  }
}

run "exact_retirement_identity" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  assert {
    condition = (
      aws_iam_role.foundation_retirement[0].path == "/foundation-retirement/" &&
      aws_iam_role.foundation_retirement[0].permissions_boundary == "arn:aws:iam::123456789012:policy/foundation-retirement/unit-dev-foundation-retire-boundary" &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_trust[0].statement : s if
      length([for c in s.condition : c if c.test == "StringEquals" && c.variable == "token.actions.githubusercontent.com:sub" && one(c.values) == "repo:example/platform:environment:dev%3Aretire"]) == 1]) == 1 &&
      alltrue([for s in data.aws_iam_policy_document.foundation_retirement_support[0].statement : !contains(s.actions, "*")])
    )
    error_message = "Retirement contract changed."
  }
}

run "exact_scopes_and_parameter_refresh" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  assert {
    condition = (
      one(data.aws_iam_policy_document.foundation_retirement_group["network"].statement).resources == toset(["arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"]) &&
      contains(one(data.aws_iam_policy_document.foundation_retirement_group["network"].statement).actions, "ec2:DeleteVpc") &&
      !contains(one(data.aws_iam_policy_document.foundation_retirement_group["network"].statement).actions, "ec2:RunInstances") &&
      contains(one(data.aws_iam_policy_document.foundation_retirement_group["security"].statement).actions, "ssm:GetParameter") &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_support[0].statement : s if s.sid == "RetireOptedInAccountControls"]) == 0
    )
    error_message = "Retirement contract changed."
  }
}

run "backend_and_quarantine_guards" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.foundation_retirement_support[0].statement : s if s.sid == "WriteFoundationState" && s.resources == toset(["arn:aws:s3:::unit-dev-state/baseline/dev.tfstate", "arn:aws:s3:::unit-dev-state/baseline/dev.tfstate.tflock"]) && !contains(s.actions, "s3:DeleteObject")]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if s.sid == "ReadOnlySelectedStateObjects" && !contains(s.not_resources, "arn:aws:s3:::unit-dev-state/*")]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_boundary[0].statement : s if s.sid == "PreserveQuarantine" && s.effect == "Deny" && contains(s.actions, "iam:DetachRolePolicy") && one(one(s.condition).values) == "arn:aws:iam::aws:policy/AWSDenyAll"]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_boundary[0].statement : s if s.sid == "ProtectRetirementAuthority" && s.effect == "Deny" && contains(s.resources, "arn:aws:iam::123456789012:role/foundation-retirement/*")]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_boundary[0].statement : s if s.sid == "DenyAuthorityExpansionAndExecution" && contains(s.actions, "iam:PassRole") && contains(s.actions, "kms:CreateGrant") && contains(s.actions, "dynamodb:*Item") && contains(s.actions, "s3:PutBucketPolicy")]) == 1
    )
    error_message = "Retirement contract changed."
  }
}

run "key_disposition_and_storage_isolation" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if s.sid == "PreserveUnapprovedKeys" && s.effect == "Deny" && s.not_resources == toset(["arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"])]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if s.sid == "ProtectRetainedResources" && contains(s.resources, "arn:aws:iam::123456789012:role/Bootstrap")]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_support[0].statement : s if s.sid == "UseBackendKeyThroughS3" && length([for c in s.condition : c if c.variable == "kms:ViaService" && one(c.values) == "s3.us-east-1.amazonaws.com"]) == 1]) == 1
    )
    error_message = "Retirement contract changed."
  }
}

run "account_controls_are_explicit_and_regional" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ],
      "account_controls" : [
        "config",
        "securityhub",
        "inspector",
        "event_bus_policy"
      ]
    }
  }
  assert {
    condition = (
      length([for s in data.aws_iam_policy_document.foundation_retirement_support[0].statement : s if s.sid == "RetireOptedInAccountControls" && contains(s.actions, "inspector2:Disable") && contains(s.actions, "events:RemovePermission") && s.resources == toset(["*"]) && one(one(s.condition).values) == "us-east-1"]) == 1 &&
      length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_boundary[0].json))) <= 6144 &&
      alltrue([for p in aws_iam_policy.foundation_retirement_grants : length(jsonencode(jsondecode(p.policy))) <= 6144]) &&
      length(aws_iam_role_policy_attachment.foundation_retirement) <= 10
    )
    error_message = "Retirement contract changed."
  }
}

run "reject_wildcard_subject" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev-*",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_shared_plan_subject" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev-plan",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_foundation_wildcard_overlap" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
    environment_apply_github = "dev-*"
    enable_apply_role_github = true
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_foreign_account" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:999999999999:vpc/vpc-other"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_foreign_region" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-west-2:123456789012:vpc/vpc-other"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_resource_wildcard" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/*"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_unknown_capability" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "admin" : [
          "arn:aws:iam::123456789012:role/Administrator"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_retained_key_deletion" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_backend_purge" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-state"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_protected_role_deletion" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/Bootstrap"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
  }
  expect_failures = [var.foundation_retirement]
}

run "reject_missing_backend_key" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev:retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ]
      },
      "deletable_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      ],
      "retained_key_arns" : [
        "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
      ],
      "protected_resource_arns" : [
        "arn:aws:iam::123456789012:role/Bootstrap"
      ],
      "disposable_bucket_arns" : [
        "arn:aws:s3:::unit-dev-disposable-logs"
      ]
    }
    tf_state_bucket_cmk_arn = null
  }
  expect_failures = [var.foundation_retirement]
}

run "all_capability_groups_preserve_limits_and_guards" {
  command = plan
  variables {
    foundation_retirement = {
      "github_environment" : "dev-retire",
      "resources" : {
        "network" : [
          "arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"
        ],
        "ecs" : [
          "arn:aws:ecs:us-east-1:123456789012:service/unit-dev/api"
        ],
        "scaling" : [
          "arn:aws:application-autoscaling:us-east-1:123456789012:scalable-target/11111111-1111-1111-1111-111111111111"
        ],
        "database" : [
          "arn:aws:rds:us-east-1:123456789012:db:unit-dev"
        ],
        "load_balancing" : [
          "arn:aws:elasticloadbalancing:us-east-1:123456789012:loadbalancer/app/unit-dev/1234567890123456"
        ],
        "firewall" : [
          "arn:aws:network-firewall:us-east-1:123456789012:firewall/unit-dev/11111111-1111-1111-1111-111111111111"
        ],
        "waf" : [
          "arn:aws:wafv2:us-east-1:123456789012:regional/webacl/unit-dev/11111111-1111-1111-1111-111111111111"
        ],
        "functions" : [
          "arn:aws:lambda:us-east-1:123456789012:function:unit-dev-automation"
        ],
        "event_delivery" : [
          "arn:aws:events:us-east-1:123456789012:rule/unit-dev-rule"
        ],
        "queues" : [
          "arn:aws:sqs:us-east-1:123456789012:unit-dev-dlq"
        ],
        "topics" : [
          "arn:aws:sns:us-east-1:123456789012:unit-dev-alerts"
        ],
        "logs" : [
          "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev"
        ],
        "alarms" : [
          "arn:aws:cloudwatch:us-east-1:123456789012:alarm:unit-dev-alarm"
        ],
        "trails" : [
          "arn:aws:cloudtrail:us-east-1:123456789012:trail/unit-dev"
        ],
        "delivery_streams" : [
          "arn:aws:firehose:us-east-1:123456789012:deliverystream/unit-dev"
        ],
        "repositories" : [
          "arn:aws:ecr:us-east-1:123456789012:repository/unit-dev-api"
        ],
        "backup" : [
          "arn:aws:backup:us-east-1:123456789012:backup-plan:11111111-1111-1111-1111-111111111111"
        ],
        "parameters" : [
          "arn:aws:ssm:us-east-1:123456789012:parameter/unit/dev/contracts/foundation/v1"
        ],
        "maintenance" : [
          "arn:aws:ssm:us-east-1:123456789012:maintenancewindow/mw-12345678901234567"
        ],
        "service_settings" : [
          "arn:aws:ssm:us-east-1:123456789012:servicesetting/ssm/documents/console/public-sharing-permission"
        ],
        "detectors" : [
          "arn:aws:guardduty:us-east-1:123456789012:detector/12345678901234567890123456789012ab"
        ],
        "analyzers" : [
          "arn:aws:access-analyzer:us-east-1:123456789012:analyzer/unit-dev"
        ],
        "insights" : [
          "arn:aws:securityhub:us-east-1:123456789012:insight/123456789012/custom/unit-dev"
        ],
        "gates" : [
          "arn:aws:dynamodb:us-east-1:123456789012:table/unit-dev-demo-job-admission-gate"
        ],
        "secrets" : [
          "arn:aws:secretsmanager:us-east-1:123456789012:secret:unit/dev/database-AbCdEf"
        ],
        "iam_roles" : [
          "arn:aws:iam::123456789012:role/unit-dev-runtime"
        ],
        "iam_profiles" : [
          "arn:aws:iam::123456789012:instance-profile/unit-dev-runtime"
        ],
        "iam_policies" : [
          "arn:aws:iam::123456789012:policy/unit-dev-runtime"
        ],
        "key_aliases" : [
          "arn:aws:kms:us-east-1:123456789012:alias/unit-dev/disposable"
        ]
      },
      "account_controls" : [
        "config",
        "securityhub",
        "inspector",
        "event_bus_policy"
      ]
    }
  }
  assert {
    condition = (
      length(aws_iam_role_policy_attachment.foundation_retirement) == 9 &&
      alltrue([for policy in aws_iam_policy.foundation_retirement_grants : length(jsonencode(jsondecode(policy.policy))) <= 6144]) &&
      length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_boundary[0].json))) <= 6144 &&
      length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_guard[0].json))) <= 10240 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if s.sid == "KeepBucketsInAccount" && s.effect == "Deny" && one(s.condition).variable == "aws:ResourceAccount" && one(one(s.condition).values) == "123456789012"]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if s.sid == "KeepRegionalOperationsInScope" && s.effect == "Deny" && one(s.condition).variable == "aws:RequestedRegion" && one(one(s.condition).values) == "us-east-1"]) == 1 &&
      length([for s in data.aws_iam_policy_document.foundation_retirement_guard[0].statement : s if contains(s.actions, "iam:DeleteRole") && s.effect == "Deny" && s.not_resources == toset(["arn:aws:iam::123456789012:role/unit-dev-runtime"])]) == 1 &&
      contains(local.retirement_scopes.logs.arns, "arn:aws:logs:us-east-1:123456789012:log-group:/aws/ecs/unit-dev:*")
    )
    error_message = "Full capability selection must preserve policy budgets, account/Region restrictions and exact IAM/log scopes."
  }
}
