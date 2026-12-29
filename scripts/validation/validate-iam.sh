#!/usr/bin/env bash

# validate-iam.sh
#
# Validates IAM roles and trust policies for a deployed tf-secure-baseline
# environment.
#
# Checks:
# - Expected IAM roles exist
# - Service roles trust the expected AWS service principals
# - Break-glass role exists
# - Break-glass trust policy includes MFA protection when detectable
# - Optional GitHub OIDC roles are detected if present
# - Shared IAM policies from Terraform outputs exist if available
# - Per-service ECS task/execution-role trust and least-privilege policy scope
# - GuardDuty agent ECR pull authority matches the cluster's effective Fargate Runtime Monitoring setting
# - No broad or unexpected ECR authority is present on ECS execution roles
# - Exact configured application task-role managed policy ARN inventory
#
# Usage:
#   ./scripts/validation/validate-iam.sh dev
#
# Optional (AWS_REGION must match Terraform primary_region):
#   AWS_PROFILE=tf-secure-baseline-dev AWS_REGION=us-east-1 ./scripts/validation/validate-iam.sh dev
#
# Optional override:
#   NAME_PREFIX=tf-secure-baseline-dev ./scripts/validation/validate-iam.sh dev
#
# shellcheck source-path=SCRIPTDIR

set -euo pipefail

export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/ecs-task-role-managed-policies.sh
source "${SCRIPT_DIR}/lib/ecs-task-role-managed-policies.sh"
# shellcheck source=lib/shared-log-reader-policy.sh
source "${SCRIPT_DIR}/lib/shared-log-reader-policy.sh"

ENV_NAME="${1:-}"
CLOUD_NAME="${CLOUD_NAME:-tf-secure-baseline}"
NAME_PREFIX="${NAME_PREFIX:-${CLOUD_NAME}-${ENV_NAME}}"
AWS_PROFILE="${AWS_PROFILE:-}"

if [[ -z "$ENV_NAME" ]]; then
  fail "Usage: $0 <dev|staging|prod>"
fi

require_env_name "$ENV_NAME"

section "${CLOUD_NAME} IAM Validation"

section "Checking required local commands"

require_command aws
success "aws CLI found"

require_command terraform
success "terraform found"

require_command jq
success "jq found"

require_command git
success "git found"

section "Resolving repository paths and Terraform outputs"

REPO_ROOT="$(get_repo_root)"
ENV_DIR="$(get_environment_dir "$REPO_ROOT" "$ENV_NAME")"

info "Repository root: $REPO_ROOT"
info "Environment: $ENV_NAME"
info "Environment dir: $ENV_DIR"
info "Name prefix: $NAME_PREFIX"
info "AWS_PROFILE: ${AWS_PROFILE:-<default>}"

require_directory "$ENV_DIR"
success "Environment directory exists"

if ! OUTPUTS_JSON="$(terraform_output_json "$ENV_DIR")"; then
  fail "Unable to resolve Terraform outputs (including primary_region) from ${ENV_DIR}."
fi

AWS_REGION="$(resolve_workload_region "$ENV_DIR" "$OUTPUTS_JSON")"
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"
info "AWS_REGION: $AWS_REGION"

aws_args=()
if [[ -n "$AWS_PROFILE" ]]; then
  aws_args+=(--profile "$AWS_PROFILE")
fi

# IAM is global, but keeping region in AWS CLI calls is harmless and helps
# profiles that rely on a configured region.
if [[ -n "$AWS_REGION" ]]; then
  aws_args+=(--region "$AWS_REGION")
fi

if [[ -z "$OUTPUTS_JSON" || "$OUTPUTS_JSON" == "{}" ]]; then
  fail "No Terraform outputs found for ${ENV_DIR}. Has this environment been applied?"
fi

success "Terraform outputs are readable"

section "Checking AWS caller identity"

ACCOUNT_ID="$(get_aws_account_id "$AWS_PROFILE" "$AWS_REGION")"
CALLER_ARN="$(get_aws_caller_arn "$AWS_PROFILE" "$AWS_REGION")"

if [[ -z "$ACCOUNT_ID" || "$ACCOUNT_ID" == "None" ]]; then
  fail "Unable to resolve AWS account ID."
fi

success "AWS credentials are valid"
info "AWS account ID: $ACCOUNT_ID"
info "AWS caller ARN: $CALLER_ARN"

# -----------------------------------------------------------------------------
# IAM helper functions
# -----------------------------------------------------------------------------

get_role_json() {
    local role_name="$1"

    aws iam get-role \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --output json
}

role_exists() {
    local role_name="$1"

    aws iam get-role \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --query 'Role.RoleName' \
      --output text >/dev/null 2>&1
}

validate_role_exists() {
    local role_name="$1"

    if role_exists "$role_name"; then
      success "IAM role exists: $role_name"
    else
      fail "Expected IAM role not found: $role_name"
    fi
}

validate_optional_role_exists() {
    local role_name="$1"

    if role_exists "$role_name"; then
      success "Optional IAM role exists: $role_name"
      return 0
    else
      warn "Optional IAM role not found: $role_name"
      return 1
    fi
}

trust_has_service_principal() {
    local role_json="$1"
    local expected_service="$2"

    echo "$role_json" |
      jq -e --arg expected "$expected_service" '
        .Role.AssumeRolePolicyDocument.Statement
        | if type == "array" then . else [.] end
        | any(
          .Principal.Service? as $svc
          | (
              ($svc == $expected)
              or
              (($svc | type) == "array" and ($svc | index($expected)))
            )
        )
    ' >/dev/null
}

validate_service_trust() {
    local role_name="$1"
    local expected_service="$2"

    local role_json
    role_json="$(get_role_json "$role_name")"

    if trust_has_service_principal "$role_json" "$expected_service"; then
      success "Trust policy for ${role_name} includes service principal: ${expected_service}"
    else
      echo "$role_json" | jq '.Role.AssumeRolePolicyDocument'
      fail "Trust policy for ${role_name} does not include expected service principal: ${expected_service}."
    fi
}

trust_has_aws_principal() {
    local role_json="$1"

    echo "$role_json" |
      jq -e '
        .Role.AssumeRolePolicyDocument.Statement
        | if type == "array" then . else [.] end
        | any(.Principal.AWS? != null)
      ' >/dev/null
}

trust_has_mfa_condition() {
    local role_json="$1"

    echo "$role_json" |
      jq -e '
        .Role.AssumeRolePolicyDocument.Statement
        | if type == "array" then . else [.] end
        | any(
          .Condition? != null
          and (
            tostring
            | contains("aws:MultiFactorAuthPresent")
          )
        )
      ' >/dev/null
}

policy_statement_allows_exact_resources() {
    local policy_json="$1"
    local expected_actions_json="$2"
    local expected_resources_json="$3"

    echo "$policy_json" |
      jq -e \
        --argjson expected_actions "$expected_actions_json" \
        --argjson expected_resources "$expected_resources_json" '
          .Statement
          | if type == "array" then . else [.] end
          | any(
              .Effect == "Allow"
              and ((.Action | if type == "array" then . else [.] end) | sort) == ($expected_actions | sort)
              and ((.Resource | if type == "array" then . else [.] end) | sort) == ($expected_resources | sort)
            )
        ' >/dev/null
}

policy_contains_action() {
    local policy_json="$1"
    local action="$2"

    echo "$policy_json" |
      jq -e --arg action "$action" '
        .Statement
        | if type == "array" then . else [.] end
        | any((.Action | if type == "array" then . else [.] end) | index($action) != null)
      ' >/dev/null
}

policy_has_allow_not_action() {
    local policy_json="$1"

    echo "$policy_json" |
      jq -e '
        .Statement
        | if type == "array" then . else [.] end
        | any(
            .Effect == "Allow"
            and has("NotAction")
          )
      ' >/dev/null
}

policy_ecr_statements_json() {
    local policy_json="$1"

    echo "$policy_json" |
      jq -c '
        .Statement
        | if type == "array" then . else [.] end
        | [
            .[]
            | (.Action // [] | if type == "array" then . else [.] end) as $actions
            | select(
                any(
                  $actions[]?;
                  (. | ascii_downcase) == "*"
                  or ((. | ascii_downcase) | startswith("ecr:"))
                )
              )
            | {
                effect: .Effect,
                actions: ($actions | map(ascii_downcase) | sort | unique),
                resources: (
                  (.Resource // [])
                  | if type == "array" then . else [.] end
                  | sort
                  | unique
                ),
                condition: (.Condition // null),
                not_resource: (.NotResource // null)
              }
          ]
        | sort_by(
            .effect,
            (.actions | join(",")),
            (.resources | join(","))
          )
      '
}

validate_ecs_task_trust() {
    local role_json="$1"
    local role_name="$2"
    local expected_source_arn="$3"

    if ! echo "$role_json" |
      jq -e \
        --arg account_id "$ACCOUNT_ID" \
        --arg source_arn "$expected_source_arn" '
          .Role.AssumeRolePolicyDocument.Statement
          | if type == "array" then . else [.] end
          | any(
              .Effect == "Allow"
              and ((.Action | if type == "array" then . else [.] end) | index("sts:AssumeRole") != null)
              and (
                .Principal.Service == "ecs-tasks.amazonaws.com"
                or ((.Principal.Service | type) == "array" and (.Principal.Service | index("ecs-tasks.amazonaws.com") != null))
              )
              and .Condition.StringEquals["aws:SourceAccount"] == $account_id
              and .Condition.ArnLike["aws:SourceArn"] == $source_arn
            )
        ' >/dev/null; then
      echo "$role_json" | jq '.Role.AssumeRolePolicyDocument'
      fail "ECS role trust is missing its service, SourceAccount, or SourceArn restriction: ${role_name}"
    fi
}

managed_policy_exists_by_name() {
    local policy_name="$1"

    aws iam list-policies \
      "${aws_args[@]}" \
      --scope Local \
      --query "Policies[?PolicyName=='${policy_name}'].Arn | [0]" \
      --output text
}

validate_role_has_some_policy() {
    local role_name="$1"

    local attached_count
    local inline_count

    attached_count="$(
      aws iam list-attached-role-policies \
        "${aws_args[@]}" \
        --role-name "$role_name" \
        --query 'AttachedPolicies | length(@)' \
        --output text
    )"

    inline_count="$(
      aws iam list-role-policies \
        "${aws_args[@]}" \
        --role-name "$role_name" \
        --query 'PolicyNames | length(@)' \
        --output text
    )"

    if [[ "$attached_count" -gt 0 || "$inline_count" -gt 0 ]]; then
      success "IAM role has attached or inline policies: ${role_name} attached=${attached_count} inline=${inline_count}"
    else
      warn "IAM role has no attached or inline policies: ${role_name}"
    fi
}

section "Validating expected IAM roles"

# Core compute
EC2_ROLE="${NAME_PREFIX}-ec2_compute_role"

# Lambda automation
LAMBDA_ISOLATION_ROLE="${NAME_PREFIX}-lambda-ec2-isolation"
LAMBDA_ROLLBACK_ROLE="${NAME_PREFIX}-lambda-ec2-rollback"
LAMBDA_IP_ENRICHMENT_ROLE="${NAME_PREFIX}-lambda-ip-enrichment"

# Logging
CLOUDTRAIL_CW_ROLE="${NAME_PREFIX}-cloudtrail-cloudwatch-role"
VPC_FLOW_LOGS_ROLE="${NAME_PREFIX}-VpcFlowLogsRole"
CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE="${NAME_PREFIX}-CloudWatchLogsToFirehose"
FIREHOSE_FLOW_LOGS_ROLE="${NAME_PREFIX}-FirehoseFlowLogsRole"

# Security / operations
CONFIG_REMEDIATION_ROLE="${NAME_PREFIX}-ConfigRemediationRole"
BACKUP_ROLE="${NAME_PREFIX}-backup-role"
PATCH_MW_ROLE="${NAME_PREFIX}-patch-mw-role"
EVENTBRIDGE_SECOPS_ROLE="${NAME_PREFIX}-EventBridgePutEventsToSecopsBus"
BREAK_GLASS_ROLE="${NAME_PREFIX}-BreakGlass-Admin"

EXPECTED_ROLES=(
  "$EC2_ROLE"
  "$LAMBDA_ISOLATION_ROLE"
  "$LAMBDA_ROLLBACK_ROLE"
  "$LAMBDA_IP_ENRICHMENT_ROLE"
  "$CLOUDTRAIL_CW_ROLE"
  "$VPC_FLOW_LOGS_ROLE"
  "$CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE"
  "$FIREHOSE_FLOW_LOGS_ROLE"
  "$CONFIG_REMEDIATION_ROLE"
  "$BACKUP_ROLE"
  "$PATCH_MW_ROLE"
  "$EVENTBRIDGE_SECOPS_ROLE"
  "$BREAK_GLASS_ROLE"
)

VALIDATED_ROLE_COUNT=0

for role_name in "${EXPECTED_ROLES[@]}"; do
  validate_role_exists "$role_name"
  VALIDATED_ROLE_COUNT=$((VALIDATED_ROLE_COUNT + 1))
done

section "Validating service trust policies"

validate_service_trust "$EC2_ROLE" "ec2.amazonaws.com"

validate_service_trust "$LAMBDA_ISOLATION_ROLE" "lambda.amazonaws.com"
validate_service_trust "$LAMBDA_ROLLBACK_ROLE" "lambda.amazonaws.com"
validate_service_trust "$LAMBDA_IP_ENRICHMENT_ROLE" "lambda.amazonaws.com"

validate_service_trust "$CLOUDTRAIL_CW_ROLE" "cloudtrail.amazonaws.com"
validate_service_trust "$VPC_FLOW_LOGS_ROLE" "vpc-flow-logs.amazonaws.com"
validate_service_trust "$FIREHOSE_FLOW_LOGS_ROLE" "firehose.amazonaws.com"

# CloudWatch Logs service principals are often regional, i.e.
# logs.us-east-1.amazonaws.com. Validate the regional form first.
if trust_has_service_principal "$(get_role_json "$CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE")" "logs.${AWS_REGION}.amazonaws.com"; then
  success "Trust policy for ${CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE} includes service principal: logs.${AWS_REGION}.amazonaws.com"
elif trust_has_service_principal "$(get_role_json "$CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE")" "logs.amazonaws.com"; then
  success "Trust policy for ${CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE} includes service principal: logs.amazonaws.com"
else
  get_role_json "$CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE" | jq '.Role.AssumeRolePolicyDocument'
  fail "Trust policy for ${CLOUDWATCH_LOGS_TO_FIREHOSE_ROLE} does not include expected CloudWatch Logs service principal."
fi

# Depending on implementation, Config remediation may be assumed by SSM Automation
# or by Config. Accept either to avoid false negatives.
CONFIG_REMEDIATION_ROLE_JSON="$(get_role_json "$CONFIG_REMEDIATION_ROLE")"
if trust_has_service_principal "$CONFIG_REMEDIATION_ROLE_JSON" "ssm.amazonaws.com"; then
  success "Trust policy for ${CONFIG_REMEDIATION_ROLE} includes service principal: ssm.amazonaws.com"
elif trust_has_service_principal "$CONFIG_REMEDIATION_ROLE_JSON" "config.amazonaws.com"; then
  success "Trust policy for ${CONFIG_REMEDIATION_ROLE} includes service principal: config.amazonaws.com"
else
  echo "$CONFIG_REMEDIATION_ROLE_JSON" | jq '.Role.AssumeRolePolicyDocument'
  fail "Trust policy for ${CONFIG_REMEDIATION_ROLE} does not include ssm.amazonaws.com or config.amazonaws.com."
fi

validate_service_trust "$BACKUP_ROLE" "backup.amazonaws.com"
validate_service_trust "$PATCH_MW_ROLE" "ssm.amazonaws.com"
validate_service_trust "$EVENTBRIDGE_SECOPS_ROLE" "events.amazonaws.com"

section "Validating break-glass role trust policy"

BREAK_GLASS_ROLE_JSON="$(get_role_json "$BREAK_GLASS_ROLE")"

if trust_has_aws_principal "$BREAK_GLASS_ROLE_JSON"; then
  success "Break-glass role trust policy includes an AWS principal"
else
  echo "$BREAK_GLASS_ROLE_JSON" | jq '.Role.AssumeRolePolicyDocument'
  fail "Break-glass role trust policy does not include an AWS principal."
fi

if trust_has_mfa_condition "$BREAK_GLASS_ROLE_JSON"; then
  success "Break-glass role trust policy includes MFA condition"
else
  echo "$BREAK_GLASS_ROLE_JSON" | jq '.Role.AssumeRolePolicyDocument'
  warn "Break-glass role trust policy does not appear to include aws:MultiFactorAuthPresent. Review manually if MFA is enforced elsewhere."
fi

section "Checking role policy attachments"

for role_name in "${EXPECTED_ROLES[@]}"; do
  validate_role_has_some_policy "$role_name"
done

section "Checking optional GitHub OIDC roles"

GITHUB_PLAN_ROLE="${NAME_PREFIX}-github-plan-role"
GITHUB_APPLY_ROLE="${NAME_PREFIX}-github-apply-role"

GITHUB_PLAN_PRESENT="false"
GITHUB_APPLY_PRESENT="false"

if validate_optional_role_exists "$GITHUB_PLAN_ROLE"; then
  GITHUB_PLAN_PRESENT="true"
fi

if validate_optional_role_exists "$GITHUB_APPLY_ROLE"; then
  GITHUB_APPLY_PRESENT="true"
fi

if [[ "$GITHUB_PLAN_PRESENT" == "true" ]]; then
  GITHUB_PLAN_ROLE_JSON="$(get_role_json "$GITHUB_PLAN_ROLE")"

  if echo "$GITHUB_PLAN_ROLE_JSON" | jq -e '.Role.AssumeRolePolicyDocument.Statement | tostring | contains("token.actions.githubusercontent.com")' >/dev/null; then
    success "GitHub plan role trust references GitHub OIDC provider"

  else
    echo "$GITHUB_PLAN_ROLE_JSON" | jq '.Role.AssumeRolePolicyDocument'
    warn "GitHub plan role exists but trust policy does not appear to reference token.actions.githubusercontent.com"
  fi
fi

if [[ "$GITHUB_APPLY_PRESENT" == "true" ]]; then
  GITHUB_APPLY_ROLE_JSON="$(get_role_json "$GITHUB_APPLY_ROLE")"

  if echo "$GITHUB_APPLY_ROLE_JSON" | jq -e '.Role.AssumeRolePolicyDocument.Statement | tostring | contains("token.actions.githubusercontent.com")' >/dev/null; then
    success "GitHub apply role trust references GitHub OIDC provider"

  else
    echo "$GITHUB_APPLY_ROLE_JSON" | jq '.Role.AssumeRolePolicyDocument'
    warn "GitHub apply role exists but trust policy does not appear to reference token.actions.githubusercontent.com"
  fi
fi

section "Checking shared IAM policies from Terraform outputs"

LOGS_S3_READONLY_POLICY_NAME=""
LOGS_CMK_DECRYPT_POLICY_NAME=""

if terraform_output_exists "$OUTPUTS_JSON" logs_s3_readonly_policy_name; then
  LOGS_S3_READONLY_POLICY_NAME="$(get_terraform_output_value "$OUTPUTS_JSON" logs_s3_readonly_policy_name)"
  info "Resolved logs_s3_readonly_policy_name: $LOGS_S3_READONLY_POLICY_NAME"

  LOGS_S3_POLICY_ARN="$(managed_policy_exists_by_name "$LOGS_S3_READONLY_POLICY_NAME")"

  if [[ -n "$LOGS_S3_POLICY_ARN" && "$LOGS_S3_POLICY_ARN" != "None" ]]; then
    success "Shared IAM policy exists: $LOGS_S3_READONLY_POLICY_NAME"
    info "Policy ARN: $LOGS_S3_POLICY_ARN"

    # Centralized logs are mandatory; the ALB output may be absent when no
    # service has deployable ingress. Never relax the exact IAM policy comparison.
    terraform_output_exists "$OUTPUTS_JSON" centralized_logs_bucket_name ||
      fail "Missing Terraform output for shared S3 reader validation: centralized_logs_bucket_name"

    policy_partition="$(get_aws_partition_from_caller_arn "$CALLER_ARN")"
    expected_log_scopes_json="$(
      shared_log_reader_expected_scopes "$OUTPUTS_JSON" "$policy_partition"
    )" || fail "Unable to resolve centralized and conditional ALB logging scopes."

    policy_version_id="$(aws iam get-policy \
      "${aws_args[@]}" \
      --policy-arn "$LOGS_S3_POLICY_ARN" \
      --query 'Policy.DefaultVersionId' --output text)" ||
      fail "Cannot resolve default shared log-reader IAM policy version."

    log_reader_policy_json="$(
      aws iam get-policy-version \
        "${aws_args[@]}" \
        --policy-arn "$LOGS_S3_POLICY_ARN" \
        --version-id "$policy_version_id" --output json |
        jq -c '.PolicyVersion.Document'
    )" || fail "Cannot read deployed shared log-reader IAM policy."

    if ! shared_log_reader_policy_matches "$log_reader_policy_json" "$expected_log_scopes_json"; then
      echo "$log_reader_policy_json" | jq .
      fail "Shared S3 log-reader IAM policy does not match centralized and conditional ALB logging scope."
    fi

    success "Shared S3 read-only IAM policy exactly matches deployed logging buckets"


  else
    fail "Terraform output logs_s3_readonly_policy_name exists, but IAM policy was not found: $LOGS_S3_READONLY_POLICY_NAME"
  fi

else
  warn "Terraform output logs_s3_readonly_policy_name not found. Skipping shared logs S3 policy check."
fi

if terraform_output_exists "$OUTPUTS_JSON" logs_cmk_decrypt_policy_name; then
  LOGS_CMK_DECRYPT_POLICY_NAME="$(get_terraform_output_value "$OUTPUTS_JSON" logs_cmk_decrypt_policy_name)"
  info "Resolved logs_cmk_decrypt_policy_name: $LOGS_CMK_DECRYPT_POLICY_NAME"

  LOGS_CMK_POLICY_ARN="$(managed_policy_exists_by_name "$LOGS_CMK_DECRYPT_POLICY_NAME")"

  if [[ -n "$LOGS_CMK_POLICY_ARN" && "$LOGS_CMK_POLICY_ARN" != "None" ]]; then
    success "Shared IAM policy exists: $LOGS_CMK_DECRYPT_POLICY_NAME"
    info "Policy ARN: $LOGS_CMK_POLICY_ARN"

  else
    fail "Terraform output logs_cmk_decrypt_policy_name exists, but IAM policy was not found: $LOGS_CMK_DECRYPT_POLICY_NAME"
  fi

else
  warn "Terraform output logs_cmk_decrypt_policy_name not found. Skipping shared logs CMK decrypt policy check."
fi

section "Validating per-service ECS IAM roles and policies"

for output_name in deployment_profile ecs_cluster ecs_services ecs_service_configuration ecs_task_definition_arns ecs_log_groups ecs_task_execution_roles ecs_task_roles ecr_repositories; do
  if ! terraform_output_exists "$OUTPUTS_JSON" "$output_name"; then
    fail "Missing required Terraform output for ECS IAM validation: ${output_name}"
  fi
done

DEPLOYMENT_PROFILE="$(get_terraform_output_value "$OUTPUTS_JSON" deployment_profile)"
require_value_in_list "$DEPLOYMENT_PROFILE" "production development minimal" "deployment_profile"

if ! GUARDDUTY_RUNTIME_IAM_EXPECTED="$(
  jq -er '
    .ecs_cluster.value.guardduty_fargate_runtime_monitoring_enabled
    | select(type == "boolean")
    | if . then "enabled" else "disabled" end
  ' <<< "$OUTPUTS_JSON"
)"; then
  fail "ecs_cluster.guardduty_fargate_runtime_monitoring_enabled must be a boolean."
fi

success "GuardDuty agent IAM expectation from the ECS cluster's effective Fargate Runtime Monitoring setting: ${GUARDDUTY_RUNTIME_IAM_EXPECTED}"

ECS_SERVICES_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecs_services.value')"

ECS_SERVICE_CONFIGURATION_JSON="$(
  echo "$OUTPUTS_JSON" |
    jq -c '.ecs_service_configuration.value'
)"

ECS_TASK_DEFINITION_ARNS_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecs_task_definition_arns.value')"
ECS_LOG_GROUPS_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecs_log_groups.value')"
ECS_EXECUTION_ROLES_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecs_task_execution_roles.value')"
ECS_TASK_ROLES_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecs_task_roles.value')"
ECR_REPOSITORIES_JSON="$(echo "$OUTPUTS_JSON" | jq -c '.ecr_repositories.value')"

for output_name in \
  ECS_SERVICES_JSON \
  ECS_SERVICE_CONFIGURATION_JSON \
  ECS_TASK_DEFINITION_ARNS_JSON \
  ECS_LOG_GROUPS_JSON \
  ECS_EXECUTION_ROLES_JSON \
  ECS_TASK_ROLES_JSON \
  ECR_REPOSITORIES_JSON; do
  
  if ! echo "${!output_name}" | jq -e 'type == "object"' >/dev/null; then
    fail "Terraform ECS IAM output is not an object: ${output_name}"
  fi
done

ECS_SERVICE_KEYS_JSON="$(echo "$ECS_SERVICES_JSON" | jq -c 'keys | sort')"

for output_name in \
  ECS_SERVICE_CONFIGURATION_JSON \
  ECS_TASK_DEFINITION_ARNS_JSON \
  ECS_LOG_GROUPS_JSON \
  ECS_EXECUTION_ROLES_JSON \
  ECS_TASK_ROLES_JSON; do
  actual_keys_json="$(echo "${!output_name}" | jq -c 'keys | sort')"

  if [[ "$actual_keys_json" != "$ECS_SERVICE_KEYS_JSON" ]]; then
    jq -n \
      --arg output "$output_name" \
      --argjson expected "$ECS_SERVICE_KEYS_JSON" \
      --argjson actual "$actual_keys_json" \
      '{output: $output, expected_service_keys: $expected, actual_keys: $actual}'
    fail "ECS IAM-related Terraform output keys do not match ecs_services"
  fi
done

if ! echo "$ECS_SERVICE_CONFIGURATION_JSON" |
  jq -e '
    all(.[];
      type == "object"
      and has("task_execution_kms_key_arns")
      and (.task_execution_kms_key_arns | type) == "array"
      and has("guardduty_agent_ecr_repository_arns")
      and (.guardduty_agent_ecr_repository_arns | type) == "array"
    )
  ' >/dev/null; then
  echo "$ECS_SERVICE_CONFIGURATION_JSON" | jq .
  fail "ecs_service_configuration is missing required ECS IAM validator metadata"
fi

ECS_IAM_SERVICE_COUNT="$(echo "$ECS_SERVICES_JSON" | jq 'length')"
GUARDDUTY_ECR_SCOPE_SERVICE_COUNT=0

if [[ "$ECS_IAM_SERVICE_COUNT" -eq 0 ]]; then
  success "No foundation-managed ECS services are configured. Per-service ECS IAM validation is skipped."

else
  while IFS= read -r service_name; do
    execution_role_json="$(echo "$ECS_EXECUTION_ROLES_JSON" | jq -c --arg service "$service_name" '.[$service]')"
    task_role_json="$(echo "$ECS_TASK_ROLES_JSON" | jq -c --arg service "$service_name" '.[$service]')"
    execution_role_name="$(echo "$execution_role_json" | jq -r '.name')"
    execution_role_arn="$(echo "$execution_role_json" | jq -r '.arn')"
    task_role_name="$(echo "$task_role_json" | jq -r '.name')"
    task_role_arn="$(echo "$task_role_json" | jq -r '.arn')"
    partition="$(echo "$execution_role_arn" | cut -d: -f2)"
    expected_source_arn="arn:${partition}:ecs:${AWS_REGION}:${ACCOUNT_ID}:*"

    live_execution_role_json="$(get_role_json "$execution_role_name")"
    live_task_role_json="$(get_role_json "$task_role_name")"

    if [[ "$(echo "$live_execution_role_json" | jq -r '.Role.Arn')" != "$execution_role_arn" ]]; then
      fail "ECS task execution role ARN does not match Terraform output: ${service_name}"
    fi
    
    if [[ "$(echo "$live_task_role_json" | jq -r '.Role.Arn')" != "$task_role_arn" ]]; then
      fail "ECS task role ARN does not match Terraform output: ${service_name}"
    fi

    validate_ecs_task_trust "$live_execution_role_json" "$execution_role_name" "$expected_source_arn"
    validate_ecs_task_trust "$live_task_role_json" "$task_role_name" "$expected_source_arn"

    execution_managed_json="$(aws iam list-attached-role-policies "${aws_args[@]}" --role-name "$execution_role_name" --output json)"
    task_managed_json="$(aws iam list-attached-role-policies "${aws_args[@]}" --role-name "$task_role_name" --output json)"
    execution_managed_count="$(echo "$execution_managed_json" | jq '.AttachedPolicies | length')"
    execution_policy_names_json="$(aws iam list-role-policies "${aws_args[@]}" --role-name "$execution_role_name" --output json | jq -c '.PolicyNames | sort')"
    task_policy_names_json="$(aws iam list-role-policies "${aws_args[@]}" --role-name "$task_role_name" --output json | jq -c '.PolicyNames | sort')"

    if [[ "$execution_managed_count" -ne 0 ]]; then
      fail "ECS execution role must not have managed policy attachments: ${service_name}"
    fi
    if [[ "$execution_policy_names_json" != "[\"${execution_role_name}\"]" ]]; then
      fail "ECS task execution role must have exactly its custom inline execution policy: ${service_name}"
    fi
    if [[ "$task_policy_names_json" != "[]" ]]; then
      fail "ECS application task role must have no inline policies: ${service_name}"
    fi

    expected_task_managed_arns_json="$(
      echo "$ECS_SERVICE_CONFIGURATION_JSON" |
        jq -c --arg service "$service_name" '.[$service].task_role_managed_policy_arns // []'
    )"
    validate_task_role_managed_policy_inventory \
      "$service_name" "$expected_task_managed_arns_json" "$task_managed_json" \
      "$partition" "$ACCOUNT_ID"

    execution_policy_json="$(
      aws iam get-role-policy \
        "${aws_args[@]}" \
        --role-name "$execution_role_name" \
        --policy-name "$execution_role_name" \
        --output json |
        jq -c '.PolicyDocument'
    )"

    if policy_contains_action "$execution_policy_json" "iam:PassRole"; then
      fail "ECS task execution role grants iam:PassRole: ${service_name}"
    fi

    if policy_has_allow_not_action "$execution_policy_json"; then
      echo "$execution_policy_json" |
        jq '.Statement | if type == "array" then . else [.] end | map(select(.Effect == "Allow" and has("NotAction")))'
      fail "ECS task execution role contains an Allow statement using NotAction, which prevents exact least-privilege validation: ${service_name}"
    fi

    task_definition_arn="$(echo "$ECS_TASK_DEFINITION_ARNS_JSON" | jq -r --arg service "$service_name" '.[$service]')"
    task_definition_json="$(aws ecs describe-task-definition "${aws_args[@]}" --task-definition "$task_definition_arn" --output json)"
    primary_container_json="$(echo "$task_definition_json" | jq -c --arg service "$service_name" '[.taskDefinition.containerDefinitions[] | select(.name == $service)] | if length == 1 then .[0] else null end')"
  
    if [[ "$primary_container_json" == "null" ]]; then
      fail "Cannot resolve the primary ECS container for IAM scope validation: ${service_name}"
    fi

    # Validate every container image, not only the primary container.
    all_containers_json="$(
      echo "$task_definition_json" |
        jq -c '.taskDefinition.containerDefinitions // null'
    )"

    if ! jq -e '
      type == "array" and
      length > 0 and
      all(.[];
        type == "object" and
        (.name | type == "string" and length > 0) and
        (.image | type == "string" and test("^.+@sha256:[0-9a-f]{64}$"))
      ) and
      ([.[].name] | unique | length) == length
    ' <<< "$all_containers_json" >/dev/null; then
      fail "ECS task contains invalid, unpinned, or duplicate container definitions: ${service_name}"
    fi

    if ! expected_ecr_arns_json="$(
      jq -c \
        --argjson repos "$ECR_REPOSITORIES_JSON" '
          [
            .[] |
            (.image | sub("@sha256:[0-9a-f]{64}$"; "")) as $url |

            ([
              $repos |
              to_entries[] |
              select(.value.repository_url == $url) |
              .value.arn
            ]) as $matches |

            if ($matches | length) == 1 then
              $matches[0]
            else
              error("Image does not resolve to exactly one managed ECR repository")
            end
          ] | sort | unique
        ' <<< "$all_containers_json"
    )"; then
      fail "Cannot resolve exact ECR repositories for every ECS container: ${service_name}"
    fi

    expected_guardduty_ecr_arns_json="$(
      echo "$ECS_SERVICE_CONFIGURATION_JSON" |
        jq -c \
          --arg service "$service_name" \
          '.[$service].guardduty_agent_ecr_repository_arns | sort | unique'
    )"

    if ! echo "$expected_guardduty_ecr_arns_json" |
      jq -e \
        --arg region "$AWS_REGION" \
        --arg partition "$partition" '
          type == "array"
          and all(.[];
            if type != "string" then
              false
            else
              split(":") as $parts
              | (($parts | length) == 6
                and $parts[0] == "arn"
                and $parts[1] == $partition
                and $parts[2] == "ecr"
                and $parts[3] == $region
                and ($parts[4] | test("^[0-9]{12}$"))
                and $parts[5] == "repository/aws-guardduty-agent-fargate")
            end
          )
        ' >/dev/null; then
      echo "$expected_guardduty_ecr_arns_json" | jq .
      fail "guardduty_agent_ecr_repository_arns output is invalid: ${service_name}"
    fi

    if [[ "$GUARDDUTY_RUNTIME_IAM_EXPECTED" == "enabled" ]]; then
      if [[ "$(echo "$expected_guardduty_ecr_arns_json" | jq 'length')" -ne 1 ]]; then
        echo "$expected_guardduty_ecr_arns_json" | jq .
        fail "Fargate Runtime Monitoring is enabled. Expected exactly one GuardDuty agent ECR repository ARN for ${service_name}."
      fi

      GUARDDUTY_ECR_SCOPE_SERVICE_COUNT=$((GUARDDUTY_ECR_SCOPE_SERVICE_COUNT + 1))

    elif [[ "$(echo "$expected_guardduty_ecr_arns_json" | jq 'length')" -ne 0 ]]; then
      echo "$expected_guardduty_ecr_arns_json" | jq .
      fail "Fargate Runtime Monitoring is disabled. Expected no GuardDuty agent ECR repository authority for ${service_name}."
    fi

    expected_log_group_arn="$(echo "$ECS_LOG_GROUPS_JSON" | jq -r --arg service "$service_name" '.[$service].arn | rtrimstr(":*")')"
    expected_log_resources_json="$(jq -nc --arg arn "${expected_log_group_arn}:*" '[$arn]')"

    if ! policy_statement_allows_exact_resources "$execution_policy_json" '["ecr:GetAuthorizationToken"]' '["*"]'; then
      fail "ECS execution policy lacks exact ecr:GetAuthorizationToken wildcard-resource permission: ${service_name}"
    fi

    if ! policy_statement_allows_exact_resources \
      "$execution_policy_json" \
      '["ecr:BatchCheckLayerAvailability","ecr:GetDownloadUrlForLayer","ecr:BatchGetImage"]' \
      "$expected_ecr_arns_json"; then
      fail "ECS execution policy ECR pull permissions are not scoped to the task image repository: ${service_name}"
    fi

    if [[ "$GUARDDUTY_RUNTIME_IAM_EXPECTED" == "enabled" ]]; then
      if ! policy_statement_allows_exact_resources \
        "$execution_policy_json" \
        '["ecr:BatchCheckLayerAvailability","ecr:GetDownloadUrlForLayer","ecr:BatchGetImage"]' \
        "$expected_guardduty_ecr_arns_json"; then
        fail "ECS execution policy GuardDuty agent image-pull permissions do not exactly match Terraform: ${service_name}"
      fi

      success "GuardDuty agent ECR pull permissions exactly match Terraform: ${service_name}"
    fi

    actual_ecr_policy_statements_json="$(
      policy_ecr_statements_json "$execution_policy_json"
    )"

    expected_ecr_policy_statements_json="$(
      jq -nc \
        --argjson application_resources "$expected_ecr_arns_json" \
        --argjson guardduty_resources "$expected_guardduty_ecr_arns_json" '
          [
            {
              effect: "Allow",
              actions: ["ecr:getauthorizationtoken"],
              resources: ["*"],
              condition: null,
              not_resource: null
            },
            {
              effect: "Allow",
              actions: [
                "ecr:batchchecklayeravailability",
                "ecr:batchgetimage",
                "ecr:getdownloadurlforlayer"
              ],
              resources: ($application_resources | sort | unique),
              condition: null,
              not_resource: null
            }
          ]
          + (
              if ($guardduty_resources | length) > 0 then
                [
                  {
                    effect: "Allow",
                    actions: [
                      "ecr:batchchecklayeravailability",
                      "ecr:batchgetimage",
                      "ecr:getdownloadurlforlayer"
                    ],
                    resources: ($guardduty_resources | sort | unique),
                    condition: null,
                    not_resource: null
                  }
                ]
              else
                []
              end
            )
          | sort_by(
              .effect,
              (.actions | join(",")),
              (.resources | join(","))
            )
        '
    )"

    if [[ "$actual_ecr_policy_statements_json" != "$expected_ecr_policy_statements_json" ]]; then
      jq -n \
        --argjson expected "$expected_ecr_policy_statements_json" \
        --argjson actual "$actual_ecr_policy_statements_json" \
        '{
          expected_ecr_statements: $expected,
          actual_ecr_statements: $actual
        }'

      fail "ECS execution policy ECR authority does not exactly match application and GuardDuty repository requirements: ${service_name}"
    fi

    success "ECS execution policy ECR statements exactly match application and GuardDuty requirements: ${service_name}"

    if ! policy_statement_allows_exact_resources \
      "$execution_policy_json" \
      '["logs:CreateLogStream","logs:PutLogEvents"]' \
      "$expected_log_resources_json"; then
      fail "ECS execution policy log permissions are not scoped to the service log group: ${service_name}"
    fi

    # Derive startup-secret permissions from every container in the task.
    # Secrets Manager ECS selectors are removed for IAM resource matching.
    if ! expected_secret_scopes_json="$(
      jq -cer '
        def valid_sm:
          test("^arn:(aws|aws-us-gov|aws-cn):secretsmanager:[a-z0-9-]+:[0-9]{12}:secret:[A-Za-z0-9/_+=.@-]+-[A-Za-z0-9]{6}(:[^:*?]*:([^:*?]+:|:[^:*?]+|:))?$");

        def valid_ssm:
          test("^arn:(aws|aws-us-gov|aws-cn):ssm:[a-z0-9-]+:[0-9]{12}:parameter/[A-Za-z0-9_./-]+$");

        [
          .[] |
          (.secrets // []) as $entries |

          if ($entries | type) != "array" then
            error("Container secrets must be an array")
          else
            $entries[] |

            if (
              type == "object" and
              (.name | type) == "string" and
              (.name | length) > 0 and
              (.valueFrom | type) == "string"
            ) then
              .valueFrom |

              if valid_sm then
                {
                  kind: "secretsmanager",
                  arn: (split(":")[:7] | join(":"))
                }
              elif valid_ssm then
                {
                  kind: "ssm",
                  arn: .
                }
              else
                error("Unsupported or malformed ECS secret reference")
              end
            else
              error("Invalid ECS secret entry")
            end
          end
        ] |
        {
          secrets: (
            [.[] | select(.kind == "secretsmanager") | .arn] |
            unique
          ),
          ssm: (
            [.[] | select(.kind == "ssm") | .arn] |
            unique
          )
        }
      ' <<< "$all_containers_json"
    )"; then
      fail "Cannot derive exact ECS startup-secret permissions for every container: ${service_name}"
    fi

    expected_secret_arns_json="$(
      jq -c '.secrets' <<< "$expected_secret_scopes_json"
    )"

    expected_ssm_arns_json="$(
      jq -c '.ssm' <<< "$expected_secret_scopes_json"
    )"

    if [[ "$(echo "$expected_secret_arns_json" | jq 'length')" -gt 0 ]] &&
      ! policy_statement_allows_exact_resources "$execution_policy_json" '["secretsmanager:GetSecretValue"]' "$expected_secret_arns_json"; then
      fail "ECS execution policy Secrets Manager permissions do not match task-definition references: ${service_name}"
    fi

    if [[ "$(echo "$expected_ssm_arns_json" | jq 'length')" -gt 0 ]] &&
      ! policy_statement_allows_exact_resources "$execution_policy_json" '["ssm:GetParameters"]' "$expected_ssm_arns_json"; then
      fail "ECS execution policy SSM permissions do not match task-definition references: ${service_name}"
    fi

    expected_kms_key_arns_json="$(
      echo "$ECS_SERVICE_CONFIGURATION_JSON" |
        jq -c \
          --arg service "$service_name" \
          '.[$service].task_execution_kms_key_arns | sort | unique'
    )"

    if ! echo "$expected_kms_key_arns_json" |
      jq -e '
        type == "array"
        and all(.[];
          type == "string"
          and test("^arn:[^:]+:kms:[^:]+:[0-9]{12}:key/.+$")
        )
      ' >/dev/null; then
      echo "$expected_kms_key_arns_json" | jq .
      fail "task_execution_kms_key_arns output is invalid: ${service_name}"
    fi

    if [[ "$(echo "$expected_kms_key_arns_json" | jq 'length')" -gt 0 ]]; then
      if ! policy_statement_allows_exact_resources \
        "$execution_policy_json" \
        '["kms:Decrypt"]' \
        "$expected_kms_key_arns_json"; then

        echo "$execution_policy_json" |
          jq '.Statement[]? | select(
            (.Action | if type == "array" then . else [.] end)
            | index("kms:Decrypt") != null
          )'

        fail "ECS execution-policy kms:Decrypt resources do not exactly match task_execution_kms_key_arns: ${service_name}"
      fi
      
    else
      if policy_contains_action "$execution_policy_json" "kms:Decrypt"; then
        fail "ECS execution policy grants kms:Decrypt when task_execution_kms_key_arns is empty: ${service_name}"
      fi
    fi

    # The checks above require individual grants and preserve exact ECR scope.
    # Also compare the entire inline policy: finding an expected statement does
    # not rule out additional grants (for example iam:* or undeclared secrets).
    # This is the existing modules/ecs_workload_iam/main.tf contract, not effective IAM evaluation.
    if ! jq -e \
      --argjson ecr "$expected_ecr_policy_statements_json" \
      --argjson logs "$expected_log_resources_json" \
      --argjson secrets "$expected_secret_arns_json" \
      --argjson ssm "$expected_ssm_arns_json" \
      --argjson kms "$expected_kms_key_arns_json" '
        def as_list: if type == "array" then . else [.] end;
        def statement($actions; $resources): {
          effect: "Allow", actions: ($actions | sort),
          resources: ($resources | sort | unique),
          condition: null, not_resource: null
        };
        def ordered: sort_by(.effect, (.actions | join(",")), (.resources | join(",")));
        ($ecr
          + [statement(["logs:createlogstream", "logs:putlogevents"]; $logs)]
          + (if ($secrets | length) > 0 then
              [statement(["secretsmanager:getsecretvalue"]; $secrets)] else [] end)
          + (if ($ssm | length) > 0 then
              [statement(["ssm:getparameters"]; $ssm)] else [] end)
          + (if ($kms | length) > 0 then
              [statement(["kms:decrypt"]; $kms)] else [] end)
          | ordered) as $expected
        # Only ECR authorization and the exact service log-stream suffix need
        # wildcard resources. Startup-secret and KMS inputs must be literal ARNs.
        | (($secrets + $ssm + $kms) | all(.[];
            type == "string" and startswith("arn:") and (test("[*?]") | not)))
          and (
            .Statement | as_list | map(
              if type != "object"
                or ((keys - ["Sid", "Effect", "Action", "Resource"]) | length) != 0
                or .Effect != "Allow"
                or (.Action | as_list | all(.[]; type == "string" and length > 0) | not)
                or (.Resource | as_list | all(.[]; type == "string" and length > 0) | not)
              then error("Unexpected execution-policy statement")
              else {
                effect: .Effect,
                actions: (.Action | as_list | map(ascii_downcase) | sort | unique),
                resources: (.Resource | as_list | sort | unique),
                condition: null, not_resource: null
              } end
            ) | ordered | . == $expected
          )
      ' <<< "$execution_policy_json" >/dev/null; then
      fail "ECS execution inline policy does not exactly match the generated permission contract: ${service_name}"
    fi

    success "ECS execution inline policy matches the generated contract; required trust conditions and declared task-role attachments checked (not effective IAM permissions): ${service_name}"
  done < <(echo "$ECS_SERVICES_JSON" | jq -r 'keys[]')
fi

section "IAM Summary"

cat <<SUMMARY
Environment:                    ${ENV_NAME}
AWS profile:                    ${AWS_PROFILE:-<default>}
AWS region:                     ${AWS_REGION}
AWS account ID:                 ${ACCOUNT_ID}
Name prefix:                    ${NAME_PREFIX}

Baseline roles validated:       ${VALIDATED_ROLE_COUNT}
GitHub plan role present:       ${GITHUB_PLAN_PRESENT}
GitHub apply role present:      ${GITHUB_APPLY_PRESENT}

Logs S3 policy output:              ${LOGS_S3_READONLY_POLICY_NAME:-<missing>}
Logs CMK policy output:             ${LOGS_CMK_DECRYPT_POLICY_NAME:-<missing>}
Foundation ECS services validated:  ${ECS_IAM_SERVICE_COUNT}
Deployment profile:                 ${DEPLOYMENT_PROFILE}
GuardDuty Runtime IAM:              ${GUARDDUTY_RUNTIME_IAM_EXPECTED}
GuardDuty ECR-scoped services:      ${GUARDDUTY_ECR_SCOPE_SERVICE_COUNT}
SUMMARY

section "Validation Result"

success "IAM validation completed successfully for: ${ENV_NAME}"
