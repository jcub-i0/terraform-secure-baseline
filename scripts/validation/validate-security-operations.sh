#!/usr/bin/env bash

# validate-security-operations.sh
#
# Validates centralized security governance for Anchorplane from the
# security-operations delegated administrator account.
#
# Checks:
# - security_operations/security_services Terraform outputs and applied state
# - AWS caller identity matches the security-operations account
# - AWS Organizations prerequisites required by centralized security
# - trusted service access and delegated-administrator registration
# - Security Hub CSPM administrator state, finding aggregation, CENTRAL
#   organization configuration, configuration policies, and associations
# - GuardDuty administrator detector, organization enrollment, protection plans,
#   and Runtime Monitoring additional configuration
# - Security Hub V2 administrator state, SECURITYHUB_POLICY attachment, and
#   effective workload policies
#
# Example (AWS_REGION is required; use the deployed Security Hub home region):
#   AWS_PROFILE=security-operations AWS_REGION=us-east-1 \
#     ./scripts/validation/validate-security-operations.sh
#
# Optional centralized-security target overrides:
#   WORKLOADS_OU_NAME=Workloads
#   WORKLOAD_ACCOUNT_NAMES="dev staging prod"
#
# For a complete PASS, every workload account represented by the centrally
# managed CSPM policy associations must have its workload-local prerequisites
# deployed and healthy. In this architecture that includes AWS Config, which is
# required for centrally enabled Security Hub CSPM standards.
#
# shellcheck source-path=SCRIPTDIR

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

CLOUD_NAME="${CLOUD_NAME:-anchorplane}"
AWS_PROFILE="${AWS_PROFILE:-}"
# This layer has its own regional scope; do not infer it from workload state.
[[ -n "${AWS_REGION:-}" ]] || fail "AWS_REGION must be explicitly set for security-operations validation."
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

WORKLOADS_OU_NAME="${WORKLOADS_OU_NAME:-Workloads}"
WORKLOAD_ACCOUNT_NAMES="${WORKLOAD_ACCOUNT_NAMES:-dev staging prod}"

read -r -a WORKLOAD_ACCOUNTS <<< "$WORKLOAD_ACCOUNT_NAMES"

export AWS_PAGER=""

aws_profile_args=()
if [[ -n "$AWS_PROFILE" ]]; then
  aws_profile_args+=(--profile "$AWS_PROFILE")
fi

aws_region_args=("${aws_profile_args[@]}" --region "$AWS_REGION")

section "${CLOUD_NAME} Security Operations Validation"

section "Checking required local commands"

require_command aws
success "aws CLI found"

require_command terraform
success "terraform found"

require_command jq
success "jq found"

require_command git
success "git found"

section "Resolving repository paths and Terraform state"

REPO_ROOT="$(get_repo_root)"
SECURITY_SERVICES_DIR="${REPO_ROOT}/bootstrap/security_operations/security_services"

info "Repository root: $REPO_ROOT"
info "Security services dir: $SECURITY_SERVICES_DIR"
info "AWS_PROFILE: ${AWS_PROFILE:-<default>}"
info "AWS_REGION: $AWS_REGION"

require_directory "$SECURITY_SERVICES_DIR"
success "Security services directory exists"

OUTPUTS_JSON="$(terraform_output_json "$SECURITY_SERVICES_DIR")"

if [[ -z "$OUTPUTS_JSON" || "$OUTPUTS_JSON" == "{}" ]]; then
  fail "No Terraform outputs found for ${SECURITY_SERVICES_DIR}. Has the stack been applied?"
fi

success "Security services Terraform outputs are readable"

STATE_JSON="$(
  terraform -chdir="$SECURITY_SERVICES_DIR" show -json 2>/dev/null
)"

if [[ -z "$STATE_JSON" || "$STATE_JSON" == "null" ]]; then
  fail "Unable to read applied Terraform state for ${SECURITY_SERVICES_DIR}."
fi

if ! echo "$STATE_JSON" | jq -e '.values.root_module' >/dev/null; then
  fail "Terraform state JSON does not contain root module values."
fi

success "Security services Terraform state is readable"

REQUIRED_OUTPUTS=(
  security_operations_account_id
  securityhub_home_region
  central_security_features_enabled
  securityhub_finding_aggregator_arn
  securityhub_cspm_configuration_policy_ids
  securityhub_cspm_policy_association_target_ids
  guardduty_detector_id
  guardduty_organization_features
)

for output_name in "${REQUIRED_OUTPUTS[@]}"; do
  if terraform_output_exists "$OUTPUTS_JSON" "$output_name"; then
    success "Required output exists: $output_name"
  else
    fail "Missing required Terraform output: $output_name"
  fi
done

EXPECTED_SECURITY_OPERATIONS_ACCOUNT_ID="$(
  get_terraform_output_value "$OUTPUTS_JSON" security_operations_account_id
)"

SECURITYHUB_HOME_REGION="$(
  get_terraform_output_value "$OUTPUTS_JSON" securityhub_home_region
)"

SECURITYHUB_FINDING_AGGREGATOR_ARN="$(
  get_terraform_output_value "$OUTPUTS_JSON" securityhub_finding_aggregator_arn
)"

GUARDDUTY_DETECTOR_ID="$(
  get_terraform_output_value "$OUTPUTS_JSON" guardduty_detector_id
)"

CENTRAL_SECURITY_FEATURES_JSON="$(
  echo "$OUTPUTS_JSON" |
    jq -c '.central_security_features_enabled.value // {}'
)"

SECURITYHUB_CSPM_ENABLED="$(
  echo "$CENTRAL_SECURITY_FEATURES_JSON" |
    jq -r '.securityhub_cspm // false'
)"

GUARDDUTY_ORGANIZATION_ENABLED="$(
  echo "$CENTRAL_SECURITY_FEATURES_JSON" |
    jq -r '.guardduty // false'
)"

SECURITYHUB_V2_POLICY_ENABLED="$(
  echo "$CENTRAL_SECURITY_FEATURES_JSON" |
    jq -r '.securityhub_v2 | booleans'
)"

GUARDDUTY_ORGANIZATION_FEATURES_OUTPUT_JSON="$(
  echo "$OUTPUTS_JSON" |
    jq -c '.guardduty_organization_features.value // {}'
)"

require_value_in_list "$SECURITYHUB_CSPM_ENABLED" "true false" "central_security_features_enabled.securityhub_cspm"
require_value_in_list "$GUARDDUTY_ORGANIZATION_ENABLED" "true false" "central_security_features_enabled.guardduty"
require_value_in_list "$SECURITYHUB_V2_POLICY_ENABLED" "true false" "central_security_features_enabled.securityhub_v2"

# Terraform omits the null policy ID when organization policy management is off.
SECURITYHUB_V2_ORGANIZATION_POLICY_ID=""
if [[ "$SECURITYHUB_V2_POLICY_ENABLED" == "true" ]]; then
  SECURITYHUB_V2_ORGANIZATION_POLICY_ID="$(
    jq -er '.securityhub_v2_organization_policy_id.value | strings | select(test("\\S"))' <<< "$OUTPUTS_JSON"
  )" || fail "Security Hub V2 organization policy is enabled but Terraform output securityhub_v2_organization_policy_id is missing or empty."
fi

if [[ "$SECURITYHUB_HOME_REGION" != "$AWS_REGION" ]]; then
  fail "AWS_REGION (${AWS_REGION}) does not match the Security Hub home Region from Terraform (${SECURITYHUB_HOME_REGION})."
fi

success "AWS_REGION matches the Terraform Security Hub home Region"

CSPM_POLICY_IDS_JSON="$(
  echo "$OUTPUTS_JSON" |
    jq -c '.securityhub_cspm_configuration_policy_ids.value // {}'
)"

CSPM_ASSOCIATION_TARGET_IDS_JSON="$(
  echo "$OUTPUTS_JSON" |
    jq -c '.securityhub_cspm_policy_association_target_ids.value // {}'
)"

if ! echo "$CSPM_POLICY_IDS_JSON" | jq -e 'type == "object"' >/dev/null; then
  fail "securityhub_cspm_configuration_policy_ids is not a map/object."
fi

if ! echo "$CSPM_ASSOCIATION_TARGET_IDS_JSON" | jq -e 'type == "object"' >/dev/null; then
  fail "securityhub_cspm_policy_association_target_ids is not a map/object."
fi

EXPECTED_GUARDDUTY_ORG_JSON="$(
  echo "$STATE_JSON" |
    jq -c '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_guardduty_organization_configuration"
          )
        | .values
      ][0] // {}
    '
)"

EXPECTED_GUARDDUTY_FEATURES_JSON="$(
  echo "$STATE_JSON" |
    jq -c '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_guardduty_organization_configuration_feature"
          )
        | {
            name: .values.name,
            auto_enable: .values.auto_enable,
            additional_configuration: (.values.additional_configuration // [])
          }
      ]
    '
)"

if ! echo "$GUARDDUTY_ORGANIZATION_FEATURES_OUTPUT_JSON" |
  jq -e 'type == "object"' >/dev/null; then
  fail "guardduty_organization_features output must be a map/object."
fi

GUARDDUTY_FEATURES_OUTPUT_NORMALIZED="$(
  echo "$GUARDDUTY_ORGANIZATION_FEATURES_OUTPUT_JSON" |
    jq -c '
      to_entries
      | map({
          name: .key,
          auto_enable: .value.auto_enable,
          additional_configuration: (
            (.value.additional_configuration // [])
            | map({
                name: .name,
                auto_enable: .auto_enable
              })
            | sort_by(.name)
          )
        })
      | sort_by(.name)
    '
)"

EXPECTED_GUARDDUTY_FEATURES_NORMALIZED="$(
  echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
    jq -c '
      map({
        name: .name,
        auto_enable: .auto_enable,
        additional_configuration: (
          (.additional_configuration // [])
          | map({
              name: .name,
              auto_enable: .auto_enable
            })
          | sort_by(.name)
        )
      })
      | sort_by(.name)
    '
)"

if [[ "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" != "$EXPECTED_GUARDDUTY_FEATURES_NORMALIZED" ]]; then
  jq -n \
    --argjson output "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" \
    --argjson state "$EXPECTED_GUARDDUTY_FEATURES_NORMALIZED" \
    '{
      terraform_output: $output,
      terraform_state: $state
    }'

  fail "GuardDuty organization feature output does not match Terraform state."
fi

success "GuardDuty organization feature output matches Terraform state"

if [[ "$GUARDDUTY_ORGANIZATION_ENABLED" == "true" ]]; then
  if ! echo "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" |
    jq -e '
      [
        .[]
        | select(.name == "RUNTIME_MONITORING")
      ] == [
        {
          name: "RUNTIME_MONITORING",
          auto_enable: "ALL",
          additional_configuration: [
            {
              name: "EC2_AGENT_MANAGEMENT",
              auto_enable: "ALL"
            },
            {
              name: "ECS_FARGATE_AGENT_MANAGEMENT",
              auto_enable: "ALL"
            },
            {
              name: "EKS_ADDON_MANAGEMENT",
              auto_enable: "NONE"
            }
          ]
        }
      ]
    ' >/dev/null; then
    echo "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" | jq .
    fail "GuardDuty Runtime Monitoring organization configuration does not match the v1.10 baseline contract."
  fi

  success "GuardDuty Runtime Monitoring organization configuration matches the v1.10 baseline contract"
else
  if [[ "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" != "[]" ]]; then
    echo "$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED" | jq .
    fail "GuardDuty organization configuration is disabled, but managed organization features remain in Terraform state."
  fi

  success "GuardDuty organization features are absent as expected when centralized GuardDuty configuration is disabled"
fi

# The resource-backed output matches Terraform state and is the canonical
# expected feature contract for live AWS validation.
EXPECTED_GUARDDUTY_FEATURES_JSON="$GUARDDUTY_FEATURES_OUTPUT_NORMALIZED"

EXPECTED_SECURITYHUB_ORG_JSON="$(
  echo "$STATE_JSON" |
    jq -c '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_securityhub_organization_configuration"
          )
        | .values
      ][0] // {}
    '
)"

EXPECTED_FINDING_AGGREGATOR_JSON="$(
  echo "$STATE_JSON" |
    jq -c '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_securityhub_finding_aggregator"
          )
        | .values
      ][0] // {}
    '
)"

EXPECTED_CSPM_POLICIES_JSON="$(
  echo "$STATE_JSON" |
    jq -c '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_securityhub_configuration_policy"
          )
        | {
            account_name: (.index | tostring),
            id: .values.id,
            name: .values.name,
            service_enabled: (.values.configuration_policy[0].service_enabled // false),
            enabled_standard_arns: (.values.configuration_policy[0].enabled_standard_arns // []),
            disabled_control_identifiers: (
              .values.configuration_policy[0].security_controls_configuration[0].disabled_control_identifiers // []
            )
          }
      ]
    '
)"

EXPECTED_V2_POLICY_CONTENT="$(
  echo "$STATE_JSON" |
    jq -r '
      [
        .values.root_module.resources[]?
        | select(
            .mode == "managed"
            and .type == "aws_organizations_policy"
            and .values.type == "SECURITYHUB_POLICY"
          )
        | .values.content
      ][0] // empty
    '
)"

section "Checking AWS caller identity"

CALLER_ACCOUNT_ID="$(get_aws_account_id "$AWS_PROFILE" "$AWS_REGION")"
CALLER_ARN="$(get_aws_caller_arn "$AWS_PROFILE" "$AWS_REGION")"

if [[ -z "$CALLER_ACCOUNT_ID" || "$CALLER_ACCOUNT_ID" == "None" ]]; then
  fail "Unable to resolve AWS account ID."
fi

if [[ "$CALLER_ACCOUNT_ID" != "$EXPECTED_SECURITY_OPERATIONS_ACCOUNT_ID" ]]; then
  fail "AWS account mismatch. Terraform expects security-operations account ${EXPECTED_SECURITY_OPERATIONS_ACCOUNT_ID}, but current credentials belong to ${CALLER_ACCOUNT_ID}."
fi

success "AWS credentials belong to the Terraform security-operations account"
info "AWS account ID: $CALLER_ACCOUNT_ID"
info "AWS caller ARN: $CALLER_ARN"

section "Checking centralized-security Organizations prerequisites"

# The control-plane validator owns the complete Organizations topology:
# Organization FeatureSet, root/OU hierarchy, and account placement.
#
# This validator intentionally resolves only the Organizations state required
# to prove centralized security itself:
# - SECURITYHUB_POLICY policy-type enablement
# - the Workloads OU used by the Security Hub V2 policy attachment
# - workload account IDs used by CSPM associations and effective-policy checks
# - trusted service access and delegated-administrator registrations

ROOTS_JSON="$(
  aws organizations list-roots \
    "${aws_profile_args[@]}" \
    --output json
)"

ROOT_COUNT="$(
  echo "$ROOTS_JSON" |
    jq '.Roots | length'
)"

if [[ "$ROOT_COUNT" -ne 1 ]]; then
  fail "Expected exactly one AWS Organizations root while resolving centralized-security prerequisites; found ${ROOT_COUNT}."
fi

ROOT_ID="$(
  echo "$ROOTS_JSON" |
    jq -r '.Roots[0].Id // empty'
)"

if [[ -z "$ROOT_ID" ]]; then
  fail "Unable to resolve AWS Organizations root ID required for centralized-security validation."
fi

success "AWS Organizations root resolved for centralized-security prerequisites: $ROOT_ID"

if [[ "$SECURITYHUB_V2_POLICY_ENABLED" == "true" ]]; then
  SECURITYHUB_POLICY_TYPE_STATUS="$(
    echo "$ROOTS_JSON" |
      jq -r '
        [
          .Roots[0].PolicyTypes[]?
          | select(.Type == "SECURITYHUB_POLICY")
          | .Status
        ][0] // "NOT_ENABLED"
      '
  )"

  if [[ "$SECURITYHUB_POLICY_TYPE_STATUS" != "ENABLED" ]]; then
    fail "SECURITYHUB_POLICY must be enabled for centralized Security Hub V2 governance. Current status: ${SECURITYHUB_POLICY_TYPE_STATUS}"
  fi

  success "SECURITYHUB_POLICY is enabled"
else
  warn "central_security_features_enabled.securityhub_v2=false. Skipping SECURITYHUB_POLICY enablement requirement."
fi

resolve_unique_ou_id() {
  local parent_id="$1"
  local ou_name="$2"
  local json=""
  local count="0"

  json="$(
    aws organizations list-organizational-units-for-parent \
      "${aws_profile_args[@]}" \
      --parent-id "$parent_id" \
      --output json
  )"

  count="$(
    echo "$json" |
      jq --arg name "$ou_name" '[.OrganizationalUnits[]? | select(.Name == $name)] | length'
  )"

  if [[ "$count" -ne 1 ]]; then
    fail "Expected exactly one OU named '${ou_name}' under parent ${parent_id}; found ${count}."
  fi

  echo "$json" |
    jq -r --arg name "$ou_name" '.OrganizationalUnits[] | select(.Name == $name) | .Id'
}

WORKLOADS_OU_ID="<not managed>"
if [[ "$SECURITYHUB_V2_POLICY_ENABLED" == "true" ]]; then
  WORKLOADS_OU_ID="$(resolve_unique_ou_id "$ROOT_ID" "$WORKLOADS_OU_NAME")"
  success "Resolved ${WORKLOADS_OU_NAME} OU for Security Hub V2 policy validation"
  info "${WORKLOADS_OU_NAME} OU ID: ${WORKLOADS_OU_ID}"
fi

ORGANIZATION_ACCOUNTS_JSON="$(
  aws organizations list-accounts \
    "${aws_profile_args[@]}" \
    --output json
)"

resolve_active_account_id() {
  local account_name="$1"
  local count="0"

  count="$(
    echo "$ORGANIZATION_ACCOUNTS_JSON" |
      jq --arg name "$account_name" '
        [
          .Accounts[]?
          | select(
              .Name == $name
              and (.State // .Status) == "ACTIVE"
            )
        ]
        | length
      '
  )"

  if [[ "$count" -ne 1 ]]; then
    fail "Expected exactly one active Organizations account named '${account_name}'; found ${count}."
  fi

  echo "$ORGANIZATION_ACCOUNTS_JSON" |
    jq -r --arg name "$account_name" '
      .Accounts[]
      | select(
          .Name == $name
          and (.State // .Status) == "ACTIVE"
        )
      | .Id
    '
}

declare -A WORKLOAD_ACCOUNT_IDS=()

for account_name in "${WORKLOAD_ACCOUNTS[@]}"; do
  [[ -z "$account_name" ]] && continue

  account_id="$(resolve_active_account_id "$account_name")"
  WORKLOAD_ACCOUNT_IDS["$account_name"]="$account_id"

  success "Resolved workload account '${account_name}' for centralized-security validation"
  info "${account_name} account ID: ${account_id}"
done

section "Checking centralized-security Organizations integration"

AWS_SERVICE_ACCESS_JSON="$(
  aws organizations list-aws-service-access-for-organization \
    "${aws_profile_args[@]}" \
    --output json
)"

require_trusted_service_access() {
  local service_principal="$1"
  local label="$2"

  if echo "$AWS_SERVICE_ACCESS_JSON" |
    jq -e --arg principal "$service_principal" '
      any(.EnabledServicePrincipals[]?; .ServicePrincipal == $principal)
    ' >/dev/null; then
    success "${label} trusted service access is enabled"
  else
    fail "${label} trusted service access is not enabled (${service_principal})."
  fi
}

require_trusted_service_access \
  "securityhub.amazonaws.com" \
  "Security Hub"

require_trusted_service_access \
  "guardduty.amazonaws.com" \
  "GuardDuty"

if echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
  jq -e 'any(.[]; .name == "EBS_MALWARE_PROTECTION")' >/dev/null; then
  require_trusted_service_access \
    "malware-protection.guardduty.amazonaws.com" \
    "GuardDuty malware protection"
fi

validate_delegated_administrator() {
  local service_principal="$1"
  local label="$2"
  local json=""
  local matching_count="0"

  json="$(
    aws organizations list-delegated-administrators \
      "${aws_profile_args[@]}" \
      --service-principal "$service_principal" \
      --output json
  )"

  matching_count="$(
    echo "$json" |
      jq --arg account_id "$EXPECTED_SECURITY_OPERATIONS_ACCOUNT_ID" '
        [
          .DelegatedAdministrators[]?
          | select(
              .Id == $account_id
              and (.State // .Status) == "ACTIVE"
            )
        ]
        | length
      '
  )"

  if [[ "$matching_count" -ne 1 ]]; then
    echo "$json" | jq .
    fail "${label} delegated administrator is not the expected security-operations account."
  fi

  success "${label} delegated administrator is the security-operations account"
}

validate_delegated_administrator \
  "securityhub.amazonaws.com" \
  "Security Hub"

validate_delegated_administrator \
  "guardduty.amazonaws.com" \
  "GuardDuty"

section "Checking Security Hub CSPM administrator state"

SECURITY_HUB_JSON="$(
  aws securityhub describe-hub \
    "${aws_region_args[@]}" \
    --output json
)"

SECURITY_HUB_ARN="$(
  echo "$SECURITY_HUB_JSON" |
    jq -r '.HubArn // empty'
)"

if [[ -z "$SECURITY_HUB_ARN" ]]; then
  echo "$SECURITY_HUB_JSON" | jq .
  fail "Security Hub CSPM is not enabled in the security-operations account."
fi

success "Security Hub CSPM is enabled"
info "Security Hub ARN: $SECURITY_HUB_ARN"

FINDING_AGGREGATOR_JSON="$(
  aws securityhub get-finding-aggregator \
    "${aws_region_args[@]}" \
    --finding-aggregator-arn "$SECURITYHUB_FINDING_AGGREGATOR_ARN" \
    --output json
)"

ACTUAL_FINDING_AGGREGATOR_ARN="$(
  echo "$FINDING_AGGREGATOR_JSON" |
    jq -r '.FindingAggregatorArn // empty'
)"

ACTUAL_FINDING_HOME_REGION="$(
  echo "$FINDING_AGGREGATOR_JSON" |
    jq -r '.FindingAggregationRegion // empty'
)"

ACTUAL_FINDING_LINKING_MODE="$(
  echo "$FINDING_AGGREGATOR_JSON" |
    jq -r '.RegionLinkingMode // empty'
)"

EXPECTED_FINDING_LINKING_MODE="$(
  echo "$EXPECTED_FINDING_AGGREGATOR_JSON" |
    jq -r '.linking_mode // "NO_REGIONS"'
)"

if [[ "$ACTUAL_FINDING_AGGREGATOR_ARN" != "$SECURITYHUB_FINDING_AGGREGATOR_ARN" ]]; then
  fail "Security Hub finding aggregator ARN does not match Terraform output."
fi

if [[ "$ACTUAL_FINDING_HOME_REGION" != "$SECURITYHUB_HOME_REGION" ]]; then
  fail "Security Hub finding aggregator home Region is ${ACTUAL_FINDING_HOME_REGION}; expected ${SECURITYHUB_HOME_REGION}."
fi

if [[ "$ACTUAL_FINDING_LINKING_MODE" != "$EXPECTED_FINDING_LINKING_MODE" ]]; then
  fail "Security Hub finding aggregator linking mode is ${ACTUAL_FINDING_LINKING_MODE}; expected ${EXPECTED_FINDING_LINKING_MODE}."
fi

success "Security Hub finding aggregator matches Terraform state"

CSPM_POLICY_COUNT="$(
  echo "$CSPM_POLICY_IDS_JSON" |
    jq 'length'
)"

CSPM_ASSOCIATION_COUNT="$(
  echo "$CSPM_ASSOCIATION_TARGET_IDS_JSON" |
    jq 'length'
)"

if [[ "$SECURITYHUB_CSPM_ENABLED" == "true" ]]; then
  SECURITY_HUB_ORG_JSON="$(
    aws securityhub describe-organization-configuration \
      "${aws_region_args[@]}" \
      --output json
  )"

  ACTUAL_CSPM_CONFIGURATION_TYPE="$(
    echo "$SECURITY_HUB_ORG_JSON" |
      jq -r '.OrganizationConfiguration.ConfigurationType // empty'
  )"

  ACTUAL_CSPM_CONFIGURATION_STATUS="$(
    echo "$SECURITY_HUB_ORG_JSON" |
      jq -r '.OrganizationConfiguration.Status // empty'
  )"

  ACTUAL_CSPM_AUTO_ENABLE="$(
    echo "$SECURITY_HUB_ORG_JSON" |
      jq -r '.AutoEnable | tostring'
  )"

  ACTUAL_CSPM_AUTO_ENABLE_STANDARDS="$(
    echo "$SECURITY_HUB_ORG_JSON" |
      jq -r '.AutoEnableStandards // empty'
  )"

  EXPECTED_CSPM_CONFIGURATION_TYPE="$(
    echo "$EXPECTED_SECURITYHUB_ORG_JSON" |
      jq -r '.organization_configuration[0].configuration_type // "CENTRAL"'
  )"

  EXPECTED_CSPM_AUTO_ENABLE="$(
    echo "$EXPECTED_SECURITYHUB_ORG_JSON" |
      jq -r '(.auto_enable // false) | tostring'
  )"

  EXPECTED_CSPM_AUTO_ENABLE_STANDARDS="$(
    echo "$EXPECTED_SECURITYHUB_ORG_JSON" |
      jq -r '.auto_enable_standards // "NONE"'
  )"

  if [[ "$ACTUAL_CSPM_CONFIGURATION_TYPE" != "$EXPECTED_CSPM_CONFIGURATION_TYPE" ]]; then
    fail "Security Hub CSPM organization configuration type is ${ACTUAL_CSPM_CONFIGURATION_TYPE}; expected ${EXPECTED_CSPM_CONFIGURATION_TYPE}."
  fi

  if [[ "$ACTUAL_CSPM_CONFIGURATION_STATUS" != "ENABLED" ]]; then
    echo "$SECURITY_HUB_ORG_JSON" | jq .
    fail "Security Hub CSPM central configuration is not enabled. Current status: ${ACTUAL_CSPM_CONFIGURATION_STATUS}"
  fi

  if [[ "$ACTUAL_CSPM_AUTO_ENABLE" != "$EXPECTED_CSPM_AUTO_ENABLE" ]]; then
    fail "Security Hub CSPM AutoEnable is ${ACTUAL_CSPM_AUTO_ENABLE}; expected ${EXPECTED_CSPM_AUTO_ENABLE}."
  fi

  if [[ "$ACTUAL_CSPM_AUTO_ENABLE_STANDARDS" != "$EXPECTED_CSPM_AUTO_ENABLE_STANDARDS" ]]; then
    fail "Security Hub CSPM AutoEnableStandards is ${ACTUAL_CSPM_AUTO_ENABLE_STANDARDS}; expected ${EXPECTED_CSPM_AUTO_ENABLE_STANDARDS}."
  fi

  success "Security Hub CSPM CENTRAL organization configuration matches Terraform state"

  while IFS= read -r account_name; do
    [[ -z "$account_name" ]] && continue

    policy_id="$(
      echo "$CSPM_POLICY_IDS_JSON" |
        jq -r --arg account_name "$account_name" '.[$account_name]'
    )"

    expected_policy_json="$(
      echo "$EXPECTED_CSPM_POLICIES_JSON" |
        jq -c --arg account_name "$account_name" '
          [
            .[]
            | select(.account_name == $account_name)
          ][0] // {}
        '
    )"

    if [[ "$expected_policy_json" == "{}" ]]; then
      fail "Terraform state does not contain the expected CSPM configuration policy for '${account_name}'."
    fi

    policy_json="$(
      aws securityhub get-configuration-policy \
        "${aws_region_args[@]}" \
        --identifier "$policy_id" \
        --output json
    )"

    actual_policy_id="$(
      echo "$policy_json" |
        jq -r '.Id // empty'
    )"

    actual_policy_name="$(
      echo "$policy_json" |
        jq -r '.Name // empty'
    )"

    actual_service_enabled="$(
      echo "$policy_json" |
        jq -r '(.ConfigurationPolicy.SecurityHub.ServiceEnabled // false) | tostring'
    )"

    expected_policy_name="$(
      echo "$expected_policy_json" |
        jq -r '.name'
    )"

    expected_service_enabled="$(
      echo "$expected_policy_json" |
        jq -r '.service_enabled | tostring'
    )"

    actual_standard_arns="$(
      echo "$policy_json" |
        jq -c '.ConfigurationPolicy.SecurityHub.EnabledStandardIdentifiers // [] | sort'
    )"

    expected_standard_arns="$(
      echo "$expected_policy_json" |
        jq -c '.enabled_standard_arns // [] | sort'
    )"

    actual_disabled_controls="$(
      echo "$policy_json" |
        jq -c '.ConfigurationPolicy.SecurityHub.SecurityControlsConfiguration.DisabledSecurityControlIdentifiers // [] | sort'
    )"

    expected_disabled_controls="$(
      echo "$expected_policy_json" |
        jq -c '.disabled_control_identifiers // [] | sort'
    )"

    if [[ "$actual_policy_id" != "$policy_id" ]]; then
      fail "Security Hub CSPM policy '${account_name}' ID does not match Terraform output."
    fi

    if [[ "$actual_policy_name" != "$expected_policy_name" ]]; then
      fail "Security Hub CSPM policy '${account_name}' name is '${actual_policy_name}'; expected '${expected_policy_name}'."
    fi

    if [[ "$actual_service_enabled" != "$expected_service_enabled" ]]; then
      fail "Security Hub CSPM policy '${account_name}' ServiceEnabled=${actual_service_enabled}; expected ${expected_service_enabled}."
    fi

    if [[ "$actual_standard_arns" != "$expected_standard_arns" ]]; then
      echo "Expected standards: $expected_standard_arns"
      echo "Actual standards:   $actual_standard_arns"
      fail "Security Hub CSPM policy '${account_name}' enabled standards do not match Terraform state."
    fi

    if [[ "$actual_disabled_controls" != "$expected_disabled_controls" ]]; then
      echo "Expected disabled controls: $expected_disabled_controls"
      echo "Actual disabled controls:   $actual_disabled_controls"
      fail "Security Hub CSPM policy '${account_name}' disabled controls do not match Terraform state."
    fi

    success "Security Hub CSPM policy '${account_name}' matches Terraform state"
  done < <(echo "$CSPM_POLICY_IDS_JSON" | jq -r 'keys[]')

  while IFS= read -r account_name; do
    [[ -z "$account_name" ]] && continue

    target_account_id="$(
      echo "$CSPM_ASSOCIATION_TARGET_IDS_JSON" |
        jq -r --arg account_name "$account_name" '.[$account_name]'
    )"

    policy_id="$(
      echo "$CSPM_POLICY_IDS_JSON" |
        jq -r --arg account_name "$account_name" '.[$account_name] // empty'
    )"

    if [[ -z "$policy_id" ]]; then
      fail "CSPM association '${account_name}' has no corresponding Terraform policy ID."
    fi

    organization_account_id="$(resolve_active_account_id "$account_name")"

    if [[ "$target_account_id" != "$organization_account_id" ]]; then
      fail "CSPM association target for '${account_name}' is ${target_account_id}; Organizations resolves the account to ${organization_account_id}."
    fi

    association_json="$(
      aws securityhub get-configuration-policy-association \
        "${aws_region_args[@]}" \
        --target "AccountId=${target_account_id}" \
        --output json
    )"

    actual_association_policy_id="$(
      echo "$association_json" |
        jq -r '.ConfigurationPolicyId // empty'
    )"

    actual_association_target_id="$(
      echo "$association_json" |
        jq -r '.TargetId // empty'
    )"

    actual_association_target_type="$(
      echo "$association_json" |
        jq -r '.TargetType // empty'
    )"

    actual_association_type="$(
      echo "$association_json" |
        jq -r '.AssociationType // empty'
    )"

    actual_association_status="$(
      echo "$association_json" |
        jq -r '.AssociationStatus // empty'
    )"

    if [[ "$actual_association_policy_id" != "$policy_id" ]]; then
      fail "CSPM association '${account_name}' references policy ${actual_association_policy_id}; expected ${policy_id}."
    fi

    if [[ "$actual_association_target_id" != "$target_account_id" ]]; then
      fail "CSPM association '${account_name}' target ID does not match Terraform output."
    fi

    if [[ "$actual_association_target_type" != "ACCOUNT" ]]; then
      fail "CSPM association '${account_name}' target type is ${actual_association_target_type}; expected ACCOUNT."
    fi

    if [[ "$actual_association_type" != "APPLIED" ]]; then
      fail "CSPM association '${account_name}' association type is ${actual_association_type}; expected APPLIED."
    fi

    if [[ "$actual_association_status" != "SUCCESS" ]]; then
      echo "$association_json" | jq .
      fail "CSPM association '${account_name}' status is ${actual_association_status}; expected SUCCESS."
    fi

    success "Security Hub CSPM policy association '${account_name}' is applied successfully"
  done < <(echo "$CSPM_ASSOCIATION_TARGET_IDS_JSON" | jq -r 'keys[]')
else
  warn "central_security_features_enabled.securityhub_cspm=false. Skipping central CSPM organization-policy validation."
fi

section "Checking GuardDuty centralized administration"

GUARDDUTY_DETECTORS_JSON="$(
  aws guardduty list-detectors \
    "${aws_region_args[@]}" \
    --output json
)"

if ! echo "$GUARDDUTY_DETECTORS_JSON" |
  jq -e --arg detector_id "$GUARDDUTY_DETECTOR_ID" '
    any(.DetectorIds[]?; . == $detector_id)
  ' >/dev/null; then
  echo "$GUARDDUTY_DETECTORS_JSON" | jq .
  fail "Terraform GuardDuty detector ID was not found in the security-operations account."
fi

GUARDDUTY_DETECTOR_JSON="$(
  aws guardduty get-detector \
    "${aws_region_args[@]}" \
    --detector-id "$GUARDDUTY_DETECTOR_ID" \
    --output json
)"

GUARDDUTY_STATUS="$(
  echo "$GUARDDUTY_DETECTOR_JSON" |
    jq -r '.Status // empty'
)"

if [[ "$GUARDDUTY_STATUS" != "ENABLED" ]]; then
  echo "$GUARDDUTY_DETECTOR_JSON" | jq .
  fail "GuardDuty administrator detector is not enabled. Current status: ${GUARDDUTY_STATUS}"
fi

success "GuardDuty administrator detector exists and is enabled"

GUARDDUTY_FEATURE_COUNT="$(
  echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
    jq 'length'
)"

if [[ "$GUARDDUTY_ORGANIZATION_ENABLED" == "true" ]]; then
  if [[ "$EXPECTED_GUARDDUTY_ORG_JSON" == "{}" ]]; then
    fail "GuardDuty organization configuration is enabled in Terraform outputs, but no managed organization configuration exists in Terraform state."
  fi

  GUARDDUTY_ORG_JSON="$(
    aws guardduty describe-organization-configuration \
      "${aws_region_args[@]}" \
      --detector-id "$GUARDDUTY_DETECTOR_ID" \
      --output json
  )"

  ACTUAL_GUARDDUTY_MEMBER_MODE="$(
    echo "$GUARDDUTY_ORG_JSON" |
      jq -r '.AutoEnableOrganizationMembers // empty'
  )"

  EXPECTED_GUARDDUTY_MEMBER_MODE="$(
    echo "$EXPECTED_GUARDDUTY_ORG_JSON" |
      jq -r '.auto_enable_organization_members // empty'
  )"

  if [[ "$ACTUAL_GUARDDUTY_MEMBER_MODE" != "$EXPECTED_GUARDDUTY_MEMBER_MODE" ]]; then
    fail "GuardDuty organization member auto-enrollment is ${ACTUAL_GUARDDUTY_MEMBER_MODE}; expected ${EXPECTED_GUARDDUTY_MEMBER_MODE}."
  fi

  success "GuardDuty organization member auto-enrollment matches Terraform state"

  ACTUAL_GUARDDUTY_FEATURES_NORMALIZED="$(
    echo "$GUARDDUTY_ORG_JSON" |
      jq -c '
        [
          .Features[]?
          | {
              name: .Name,
              auto_enable: .AutoEnable,
              additional_configuration: (
                (.AdditionalConfiguration // [])
                | map({
                    name: .Name,
                    auto_enable: .AutoEnable
                  })
                | sort_by(.name)
              )
            }
        ]
        | sort_by(.name)
      '
  )"

  ACTUAL_MANAGED_GUARDDUTY_FEATURES_NORMALIZED="$(
    echo "$ACTUAL_GUARDDUTY_FEATURES_NORMALIZED" |
      jq -c \
        --argjson expected "$EXPECTED_GUARDDUTY_FEATURES_JSON" '
          ($expected | map(.name)) as $managed_names
          | [
              .[]
              | . as $feature
              | select(($managed_names | index($feature.name)) != null)
            ]
          | sort_by(.name)
        '
  )"

  if [[ "$ACTUAL_MANAGED_GUARDDUTY_FEATURES_NORMALIZED" != "$EXPECTED_GUARDDUTY_FEATURES_JSON" ]]; then
    jq -n \
      --argjson expected "$EXPECTED_GUARDDUTY_FEATURES_JSON" \
      --argjson actual "$ACTUAL_MANAGED_GUARDDUTY_FEATURES_NORMALIZED" \
      '{
        terraform_expected: $expected,
        aws_managed_subset: $actual
      }'

    fail "Live Terraform-managed GuardDuty organization features do not exactly match Terraform."
  fi

  success "Live Terraform-managed GuardDuty organization features exactly match Terraform"

  UNMANAGED_ENABLED_GUARDDUTY_FEATURES_JSON="$(
    echo "$ACTUAL_GUARDDUTY_FEATURES_NORMALIZED" |
      jq -c \
        --argjson expected "$EXPECTED_GUARDDUTY_FEATURES_JSON" '
          ($expected | map(.name)) as $managed_names
          | [
              .[]
              | . as $feature
              | select(($managed_names | index($feature.name)) == null)
              | select(
                  .auto_enable != "NONE"
                  or any(
                    .additional_configuration[]?;
                    .auto_enable != "NONE"
                  )
                )
            ]
          | sort_by(.name)
        '
  )"

  if [[ "$(echo "$UNMANAGED_ENABLED_GUARDDUTY_FEATURES_JSON" | jq 'length')" -ne 0 ]]; then
    echo "$UNMANAGED_ENABLED_GUARDDUTY_FEATURES_JSON" | jq .
    fail "AWS has GuardDuty organization features enabled outside the Terraform-managed feature contract."
  fi

  success "AWS-returned GuardDuty features outside the Terraform-managed contract are disabled"
else
  warn "central_security_features_enabled.guardduty=false. Skipping GuardDuty organization configuration validation."
fi

section "Checking Security Hub V2 centralized governance"

SECURITY_HUB_V2_JSON="$(
  aws securityhub describe-security-hub-v2 \
    "${aws_region_args[@]}" \
    --output json
)"

SECURITY_HUB_V2_ARN="$(
  echo "$SECURITY_HUB_V2_JSON" |
    jq -r '.HubV2Arn // empty'
)"

if [[ -z "$SECURITY_HUB_V2_ARN" ]]; then
  echo "$SECURITY_HUB_V2_JSON" | jq .
  fail "Security Hub V2 is not enabled in the security-operations account."
fi

success "Security Hub V2 is enabled in the security-operations account"
info "Security Hub V2 ARN: $SECURITY_HUB_V2_ARN"

if [[ "$SECURITYHUB_V2_POLICY_ENABLED" == "true" ]]; then
  SECURITYHUB_POLICIES_JSON="$(
    aws organizations list-policies \
      "${aws_profile_args[@]}" \
      --filter SECURITYHUB_POLICY \
      --output json
  )"

  if ! echo "$SECURITYHUB_POLICIES_JSON" |
    jq -e --arg policy_id "$SECURITYHUB_V2_ORGANIZATION_POLICY_ID" '
      any(.Policies[]?; .Id == $policy_id)
    ' >/dev/null; then
    echo "$SECURITYHUB_POLICIES_JSON" | jq .
    fail "Terraform Security Hub V2 organization policy ID was not found in AWS Organizations."
  fi

  V2_POLICY_JSON="$(
    aws organizations describe-policy \
      "${aws_profile_args[@]}" \
      --policy-id "$SECURITYHUB_V2_ORGANIZATION_POLICY_ID" \
      --output json
  )"

  ACTUAL_V2_POLICY_TYPE="$(
    echo "$V2_POLICY_JSON" |
      jq -r '.Policy.PolicySummary.Type // empty'
  )"

  ACTUAL_V2_POLICY_CONTENT="$(
    echo "$V2_POLICY_JSON" |
      jq -r '.Policy.Content // empty'
  )"

  if [[ "$ACTUAL_V2_POLICY_TYPE" != "SECURITYHUB_POLICY" ]]; then
    fail "Security Hub V2 policy type is ${ACTUAL_V2_POLICY_TYPE}; expected SECURITYHUB_POLICY."
  fi

  if [[ -n "$EXPECTED_V2_POLICY_CONTENT" ]]; then
    EXPECTED_V2_POLICY_NORMALIZED="$(
      printf '%s' "$EXPECTED_V2_POLICY_CONTENT" |
        jq -S -c .
    )"

    ACTUAL_V2_POLICY_NORMALIZED="$(
      printf '%s' "$ACTUAL_V2_POLICY_CONTENT" |
        jq -S -c .
    )"

    if [[ "$ACTUAL_V2_POLICY_NORMALIZED" != "$EXPECTED_V2_POLICY_NORMALIZED" ]]; then
      echo "Expected policy: $EXPECTED_V2_POLICY_NORMALIZED"
      echo "Actual policy:   $ACTUAL_V2_POLICY_NORMALIZED"
      fail "Security Hub V2 organization policy content does not match Terraform state."
    fi
  fi

  success "Security Hub V2 organization policy matches Terraform state"

  WORKLOADS_POLICY_ATTACHMENTS_JSON="$(
    aws organizations list-policies-for-target \
      "${aws_profile_args[@]}" \
      --target-id "$WORKLOADS_OU_ID" \
      --filter SECURITYHUB_POLICY \
      --output json
  )"

  if ! echo "$WORKLOADS_POLICY_ATTACHMENTS_JSON" |
    jq -e --arg policy_id "$SECURITYHUB_V2_ORGANIZATION_POLICY_ID" '
      any(.Policies[]?; .Id == $policy_id)
    ' >/dev/null; then
    echo "$WORKLOADS_POLICY_ATTACHMENTS_JSON" | jq .
    fail "Security Hub V2 organization policy is not directly attached to the ${WORKLOADS_OU_NAME} OU."
  fi

  success "Security Hub V2 organization policy is attached to the ${WORKLOADS_OU_NAME} OU"

  for account_name in "${WORKLOAD_ACCOUNTS[@]}"; do
    [[ -z "$account_name" ]] && continue

    account_id="${WORKLOAD_ACCOUNT_IDS[$account_name]:-}"

    if [[ -z "$account_id" ]]; then
      account_id="$(resolve_active_account_id "$account_name")"
      WORKLOAD_ACCOUNT_IDS["$account_name"]="$account_id"
    fi

    EFFECTIVE_POLICY_JSON="$(
      aws organizations describe-effective-policy \
        "${aws_profile_args[@]}" \
        --policy-type SECURITYHUB_POLICY \
        --target-id "$account_id" \
        --output json
    )"

    EFFECTIVE_POLICY_CONTENT="$(
      echo "$EFFECTIVE_POLICY_JSON" |
        jq -r '.EffectivePolicy.PolicyContent // empty'
    )"

    if [[ -z "$EFFECTIVE_POLICY_CONTENT" ]]; then
      echo "$EFFECTIVE_POLICY_JSON" | jq .
      fail "No effective SECURITYHUB_POLICY was returned for workload account '${account_name}'."
    fi

    if ! printf '%s' "$EFFECTIVE_POLICY_CONTENT" |
      jq -e --arg region "$SECURITYHUB_HOME_REGION" '
        (.securityhub.enable_in_regions // []) as $enabled
        | ($enabled | index($region) != null)
          or ($enabled | index("ALL_SUPPORTED") != null)
      ' >/dev/null; then
      echo "$EFFECTIVE_POLICY_CONTENT" | jq .
      fail "Effective Security Hub V2 policy for '${account_name}' does not enable ${SECURITYHUB_HOME_REGION}."
    fi

    if ! printf '%s' "$EFFECTIVE_POLICY_CONTENT" |
      jq -e --arg region "$SECURITYHUB_HOME_REGION" '
        (.securityhub.disable_in_regions // []) as $disabled
        | ($disabled | index($region) == null)
          and ($disabled | index("ALL_SUPPORTED") == null)
      ' >/dev/null; then
      echo "$EFFECTIVE_POLICY_CONTENT" | jq .
      fail "Effective Security Hub V2 policy for '${account_name}' disables ${SECURITYHUB_HOME_REGION}."
    fi

    success "Effective Security Hub V2 policy is correct for workload account '${account_name}'"
  done
else
  warn "central_security_features_enabled.securityhub_v2=false. Skipping Security Hub V2 organization-policy validation."
fi

GUARDDUTY_RUNTIME_MONITORING_MODE="<not managed>"
GUARDDUTY_ECS_FARGATE_AGENT_MANAGEMENT_MODE="<not managed>"
GUARDDUTY_EC2_AGENT_MANAGEMENT_MODE="<not managed>"
GUARDDUTY_EKS_ADDON_MANAGEMENT_MODE="<not managed>"

if [[ "$GUARDDUTY_ORGANIZATION_ENABLED" == "true" ]]; then
  GUARDDUTY_RUNTIME_MONITORING_MODE="$(
    echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
      jq -r '
        [
          .[]
          | select(.name == "RUNTIME_MONITORING")
          | .auto_enable
        ][0] // "<missing>"
      '
  )"

  GUARDDUTY_ECS_FARGATE_AGENT_MANAGEMENT_MODE="$(
    echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
      jq -r '
        [
          .[]
          | select(.name == "RUNTIME_MONITORING")
          | .additional_configuration[]?
          | select(.name == "ECS_FARGATE_AGENT_MANAGEMENT")
          | .auto_enable
        ][0] // "<missing>"
      '
  )"

  GUARDDUTY_EC2_AGENT_MANAGEMENT_MODE="$(
    echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
      jq -r '
        [
          .[]
          | select(.name == "RUNTIME_MONITORING")
          | .additional_configuration[]?
          | select(.name == "EC2_AGENT_MANAGEMENT")
          | .auto_enable
        ][0] // "<missing>"
      '
  )"

  GUARDDUTY_EKS_ADDON_MANAGEMENT_MODE="$(
    echo "$EXPECTED_GUARDDUTY_FEATURES_JSON" |
      jq -r '
        [
          .[]
          | select(.name == "RUNTIME_MONITORING")
          | .additional_configuration[]?
          | select(.name == "EKS_ADDON_MANAGEMENT")
          | .auto_enable
        ][0] // "<missing>"
      '
  )"
fi

section "Security Operations Summary"

cat <<SUMMARY
Security-operations account:            ${EXPECTED_SECURITY_OPERATIONS_ACCOUNT_ID}
AWS profile:                            ${AWS_PROFILE:-<default>}
AWS region:                             ${AWS_REGION}
Organizations root dependency:          ${ROOT_ID}
Workloads OU policy target:             ${WORKLOADS_OU_ID}
Workload accounts:                      ${WORKLOAD_ACCOUNT_NAMES}

Central Security Hub CSPM enabled:      ${SECURITYHUB_CSPM_ENABLED}
CSPM configuration policy count:        ${CSPM_POLICY_COUNT}
CSPM policy association count:          ${CSPM_ASSOCIATION_COUNT}
Security Hub finding aggregator:        ${SECURITYHUB_FINDING_AGGREGATOR_ARN}

Central GuardDuty enabled:              ${GUARDDUTY_ORGANIZATION_ENABLED}
GuardDuty detector ID:                  ${GUARDDUTY_DETECTOR_ID}
GuardDuty organization feature count:   ${GUARDDUTY_FEATURE_COUNT}
GuardDuty Runtime Monitoring:           ${GUARDDUTY_RUNTIME_MONITORING_MODE}
GuardDuty ECS Fargate agent mgmt:       ${GUARDDUTY_ECS_FARGATE_AGENT_MANAGEMENT_MODE}
GuardDuty EC2 agent management:         ${GUARDDUTY_EC2_AGENT_MANAGEMENT_MODE}
GuardDuty EKS addon management:         ${GUARDDUTY_EKS_ADDON_MANAGEMENT_MODE}

Security Hub V2 policy enabled:         ${SECURITYHUB_V2_POLICY_ENABLED}
Security Hub V2 organization policy:    ${SECURITYHUB_V2_ORGANIZATION_POLICY_ID:-<not managed>}
SUMMARY

section "Validation Result"

success "Security operations validation completed successfully"
