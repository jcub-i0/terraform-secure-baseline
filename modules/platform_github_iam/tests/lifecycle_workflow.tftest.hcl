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
run "retirement_planner_reads_and_locks_only" {
  command = plan
  variables {
    foundation_retirement = {
      github_environment = "dev-retire"
      plan_environment   = "dev-retire-plan"
      resources          = { network = ["arn:aws:ec2:us-east-1:123456789012:vpc/vpc-owned"] }
    }
  }
  assert {
    condition     = alltrue([for s in data.aws_iam_policy_document.foundation_retirement_plan[0].statement : alltrue([for a in s.actions : can(regex(":(Get|Describe|List)", a)) || contains(["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"], a) || (contains(["s3:PutObject", "s3:DeleteObject"], a) && s.resources == toset(["arn:aws:s3:::unit-dev-state/baseline/dev.tfstate.tflock"]))])]) && length(jsonencode(jsondecode(data.aws_iam_policy_document.foundation_retirement_plan[0].json))) <= 6144
    error_message = "Planner grants must not include state writes or teardown, and must fit the boundary limit."
  }
  assert {
    condition     = one([for c in one(data.aws_iam_policy_document.foundation_retirement_plan_trust[0].statement).condition : one(c.values) if c.variable == "token.actions.githubusercontent.com:sub"]) == "repo:example/platform:environment:dev-retire-plan"
    error_message = "Planner trust must be separate and exact."
  }
}
run "retirement_planner_rejects_apply_subject" {
  command = plan
  variables { foundation_retirement = { github_environment = "dev-retire", plan_environment = "dev-plan" } }
  expect_failures = [var.foundation_retirement]
}

run "retirement_planner_all_capability_groups" {
  command = plan
  variables {
    foundation_retirement = {
      plan_environment = "retirement-plan"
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
