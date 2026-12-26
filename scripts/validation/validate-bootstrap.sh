#!/usr/bin/env bash
#
# Validate workload bootstrap resources for tf-secure-baseline.
#
# Usage (AWS_REGION is required; us-east-1 below is only an example):
#   AWS_PROFILE=dev \
#   AWS_REGION=us-east-1 \
#   EXPECTED_ACCOUNT_ID=<dev-account-id> \
#   EXPECTED_GITHUB_REPOSITORY=<owner>/<repo> \
#   ./scripts/validation/validate-bootstrap.sh dev
#
# Optional:
#   NAME_PREFIX=tf-secure-baseline-dev ./scripts/validation/validate-bootstrap.sh dev
#   REQUIRE_BOOTSTRAP_GITHUB_OIDC=false ./scripts/validation/validate-bootstrap.sh dev
#   STRICT_GITHUB_SUBJECT_CHECKS=false ./scripts/validation/validate-bootstrap.sh dev
#   STRICT_WORKLOAD_CMK_POLICY_CHECKS=false ./scripts/validation/validate-bootstrap.sh dev
#   REQUIRE_STATE_STACK_REMOTE=true ./scripts/validation/validate-bootstrap.sh dev
#   REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true \
#     EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES='["main"]' \
#     ./scripts/validation/validate-bootstrap.sh dev
#
# Notes:
#   This script is intentionally read-only. It does not initialize Terraform
#   backends, migrate state, run GitHub workflows, assume roles, modify IAM
#   policies, or perform destroy/cleanup operations.
#
#   Expected architecture:
#   - bootstrap/<env>/state creates the S3 state bucket and state CMK, then uses
#     that bucket as an S3 backend with use_lockfile = true after migration.
#   - bootstrap/<env>/account uses an S3 backend with use_lockfile = true.
#   - environments/<env> uses an S3 backend with use_lockfile = true.
#   - Each Terraform root uses a distinct state object key.
#   - Set REQUIRE_STATE_STACK_REMOTE=true to require explicit proof that the
#     state stack backend has been migrated and is readable from S3.
#
#   EXPECTED_WORKLOAD_STATE defaults to deployed. Both GitHub policies must
#   reference the current workload CMKs. Only deployed mode permits advisory
#   workload findings with STRICT_WORKLOAD_CMK_POLICY_CHECKS=false.
#   Destroyed mode requires verified teardown and no workload CMK grants.
#   State bucket and state CMK access are always checked for each required role.
#
#   Image Publisher validation:
#   - If image_publisher_role_github_arn is present, the role is validated even
#     when REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=false.
#   - Set REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true to require the role.
#   - Publisher trust must use exact branch-based GitHub OIDC subjects.
#   - Publisher permissions must remain limited to approved ECR publication/query
#     actions, with repository-scoped actions restricted to <name_prefix>-*.
#
# shellcheck source-path=SCRIPTDIR

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

ENV_NAME="${1:-}"

if [[ -z "$ENV_NAME" ]]; then
  fail "Usage: $0 <dev|staging|prod>"
fi

require_env_name "$ENV_NAME"

AWS_PROFILE="${AWS_PROFILE:-}"
# This layer has its own regional scope; do not infer it from workload state.
[[ -n "${AWS_REGION:-}" ]] || fail "AWS_REGION must be explicitly set for bootstrap validation."
export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"
CLOUD_NAME="${CLOUD_NAME:-tf-secure-baseline}"
NAME_PREFIX="${NAME_PREFIX:-${CLOUD_NAME}-${ENV_NAME}}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-}"
EXPECTED_GITHUB_REPOSITORY="${EXPECTED_GITHUB_REPOSITORY:-}"

REQUIRE_BOOTSTRAP_GITHUB_OIDC="${REQUIRE_BOOTSTRAP_GITHUB_OIDC:-true}"
REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE="${REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE:-true}"
REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE="${REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE:-false}"
EXPECTED_WORKLOAD_STATE="${EXPECTED_WORKLOAD_STATE-deployed}"
STRICT_WORKLOAD_CMK_POLICY_CHECKS="${STRICT_WORKLOAD_CMK_POLICY_CHECKS:-true}"
REQUIRE_STATE_STACK_REMOTE="${REQUIRE_STATE_STACK_REMOTE:-false}"
STRICT_GITHUB_SUBJECT_CHECKS="${STRICT_GITHUB_SUBJECT_CHECKS:-true}"

EXPECTED_GITHUB_PLAN_SUBJECT="${EXPECTED_GITHUB_PLAN_SUBJECT:-}"
EXPECTED_GITHUB_APPLY_SUBJECT="${EXPECTED_GITHUB_APPLY_SUBJECT:-}"
EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES="${EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES:-}"
if [[ -z "$EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES" ]]; then
  EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES="${BRANCHES_IMAGE_PUBLISHER_GITHUB:-[\"main\"]}"
fi

case "$EXPECTED_WORKLOAD_STATE" in
  deployed) ;;
  destroyed)
    [[ "$EXPECTED_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] ||
      fail "Destroyed mode requires EXPECTED_ACCOUNT_ID."
    [[ "$REQUIRE_STATE_STACK_REMOTE" == true &&
       "$REQUIRE_BOOTSTRAP_GITHUB_OIDC" == true &&
       "$REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE" == true &&
       "$STRICT_WORKLOAD_CMK_POLICY_CHECKS" == true ]] ||
      fail "Destroyed mode requires remote state, OIDC, Apply and strict CMK checks."
    ;;
  *) fail "EXPECTED_WORKLOAD_STATE must be deployed or destroyed." ;;
esac

case "$STRICT_WORKLOAD_CMK_POLICY_CHECKS" in
  true|false)
    ;;
  *)
    fail "Invalid STRICT_WORKLOAD_CMK_POLICY_CHECKS: ${STRICT_WORKLOAD_CMK_POLICY_CHECKS}. Expected true or false."
    ;;
esac

case "$REQUIRE_STATE_STACK_REMOTE" in
  true|false)
    ;;
  *)
    fail "Invalid REQUIRE_STATE_STACK_REMOTE: ${REQUIRE_STATE_STACK_REMOTE}. Expected true or false."
    ;;
esac

case "$REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE" in
  true|false)
    ;;
  *)
    fail "Invalid REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE: ${REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE}. Expected true or false."
    ;;
esac

if [[ "$REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE" == "true" &&
      "$REQUIRE_BOOTSTRAP_GITHUB_OIDC" != "true" ]]; then
  fail "REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true requires REQUIRE_BOOTSTRAP_GITHUB_OIDC=true."
fi

export AWS_PAGER=""

aws_args=()
if [[ -n "$AWS_PROFILE" ]]; then
  aws_args+=(--profile "$AWS_PROFILE")
fi

if [[ -n "$AWS_REGION" ]]; then
  aws_args+=(--region "$AWS_REGION")
fi

STATE_REGION=""
state_aws_args=()

# -----------------------------------------------------------------------------
# Local helpers
# -----------------------------------------------------------------------------

get_bootstrap_dir() {
  local repo_root="$1"
  local env_name="$2"

  echo "${repo_root}/bootstrap/${env_name}"
}

get_environment_dir() {
  local repo_root="$1"
  local env_name="$2"

  echo "${repo_root}/environments/${env_name}"
}

terraform_output_json_required() {
  local stack_dir="$1"
  local stack_name="$2"

  local outputs_json
  if ! outputs_json="$(terraform_output_json "$stack_dir")"; then
    fail "Unable to read Terraform outputs for ${stack_name}: ${stack_dir}"
  fi

  if [[ -z "$outputs_json" ]]; then
    fail "No Terraform output JSON returned for ${stack_name}: ${stack_dir}"
  fi

  echo "$outputs_json"
}

terraform_output_json_optional() {
  local stack_dir="$1"

  terraform_output_json "$stack_dir" 2>/dev/null || true
}

require_terraform_output() {
  local outputs_json="$1"
  local output_name="$2"
  local stack_name="$3"

  if terraform_output_exists "$outputs_json" "$output_name"; then
    success "${stack_name} Terraform output exists: ${output_name}"
  else
    fail "Missing required Terraform output in ${stack_name}: ${output_name}"
  fi
}

get_output_string() {
  local outputs_json="$1"
  local output_name="$2"

  echo "$outputs_json" | jq -r --arg name "$output_name" '.[$name].value // empty'
}

require_non_empty() {
  local value="$1"
  local description="$2"

  if [[ -z "$value" || "$value" == "null" || "$value" == "None" ]]; then
    fail "Unable to resolve ${description}"
  fi
}

get_role_name_from_arn() {
  local role_arn="$1"
  echo "${role_arn##*/}"
}


# -----------------------------------------------------------------------------
# AWS / Terraform validation helpers
# -----------------------------------------------------------------------------

validate_aws_identity() {
  section "Checking AWS caller identity"

  local account_id
  local caller_arn

  account_id="$(get_aws_account_id "$AWS_PROFILE" "$AWS_REGION")"
  caller_arn="$(get_aws_caller_arn "$AWS_PROFILE" "$AWS_REGION")"

  require_non_empty "$account_id" "AWS account ID"
  require_non_empty "$caller_arn" "AWS caller ARN"

  AWS_PARTITION="$(get_aws_partition_from_caller_arn "$caller_arn")"
  info "AWS partition: ${AWS_PARTITION}"

  success "AWS identity resolved"
  info "AWS profile: ${AWS_PROFILE:-<default>}"
  info "AWS region: ${AWS_REGION}"
  info "Caller ARN: ${caller_arn}"
  info "Account ID: ${account_id}"

  if [[ -n "$EXPECTED_ACCOUNT_ID" ]]; then
    if [[ "$account_id" == "$EXPECTED_ACCOUNT_ID" ]]; then
      success "AWS account matches EXPECTED_ACCOUNT_ID: ${EXPECTED_ACCOUNT_ID}"
    else
      fail "AWS account mismatch. Expected ${EXPECTED_ACCOUNT_ID}, got ${account_id}"
    fi
  else
    warn "EXPECTED_ACCOUNT_ID not set. Skipping expected account check."
  fi
}

validate_directories() {
  local repo_root="$1"
  local bootstrap_dir="$2"
  local state_dir="$3"
  local account_dir="$4"
  local env_dir="$5"

  section "Checking bootstrap stack directories"

  require_directory "$bootstrap_dir"
  success "Bootstrap environment directory exists: ${bootstrap_dir}"

  require_directory "$state_dir"
  success "Bootstrap state stack directory exists: ${state_dir}"

  require_directory "$account_dir"
  success "Bootstrap account stack directory exists: ${account_dir}"

  require_directory "$env_dir"
  success "Workload environment directory exists: ${env_dir}"

  require_file "${state_dir}/main.tf"
  require_file "${state_dir}/outputs.tf"
  require_file "${state_dir}/variables.tf"
  success "State stack Terraform files exist"

  require_file "${account_dir}/main.tf"
  require_file "${account_dir}/outputs.tf"
  require_file "${account_dir}/variables.tf"
  require_file "${account_dir}/backend.tf"
  success "Account stack Terraform files exist"

  require_file "${env_dir}/backend.tf"
  success "Workload environment backend file exists"

  info "Repository root: ${repo_root}"
}

validate_backend_locking() {
  local backend_file="$1"
  local description="$2"

  section "Checking ${description} backend locking"

  require_file "$backend_file"

  if grep -Eq '^[[:space:]]*use_lockfile[[:space:]]*=[[:space:]]*true' "$backend_file"; then
    success "${description} backend uses S3 native lockfile: use_lockfile = true"
  else
    fail "${description} backend does not set use_lockfile = true"
  fi
}

get_backend_string_value() {
  local backend_file="$1"
  local attribute_name="$2"

  sed -nE "s/^[[:space:]]*${attribute_name}[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" "$backend_file" |
    head -n 1
}

validate_backend_state_config() {
  local account_backend_file="$1"
  local env_backend_file="$2"

  section "Resolving state backend configuration from backend files"

  local account_backend_bucket
  local account_backend_region
  local account_backend_key
  local env_backend_bucket
  local env_backend_region
  local env_backend_key

  account_backend_bucket="$(get_backend_string_value "$account_backend_file" bucket)"
  account_backend_region="$(get_backend_string_value "$account_backend_file" region)"
  account_backend_key="$(get_backend_string_value "$account_backend_file" key)"

  env_backend_bucket="$(get_backend_string_value "$env_backend_file" bucket)"
  env_backend_region="$(get_backend_string_value "$env_backend_file" region)"
  env_backend_key="$(get_backend_string_value "$env_backend_file" key)"

  require_non_empty "$account_backend_bucket" "bootstrap/${ENV_NAME}/account backend bucket"
  require_non_empty "$account_backend_region" "bootstrap/${ENV_NAME}/account backend region"
  require_non_empty "$account_backend_key" "bootstrap/${ENV_NAME}/account backend key"

  require_non_empty "$env_backend_bucket" "environments/${ENV_NAME} backend bucket"
  require_non_empty "$env_backend_region" "environments/${ENV_NAME} backend region"
  require_non_empty "$env_backend_key" "environments/${ENV_NAME} backend key"

  if [[ "$account_backend_bucket" == "$env_backend_bucket" ]]; then
    success "Account and workload backends use the same state bucket: ${account_backend_bucket}"
  else
    fail "Account and workload backend bucket mismatch. Account: ${account_backend_bucket}; workload: ${env_backend_bucket}"
  fi

  if [[ "$account_backend_region" == "$env_backend_region" ]]; then
    success "Account and workload backends use the same state region: ${account_backend_region}"
  else
    fail "Account and workload backend region mismatch. Account: ${account_backend_region}; workload: ${env_backend_region}"
  fi

  if [[ "$account_backend_key" != "$env_backend_key" ]]; then
    success "Account and workload backends use distinct state keys"
  else
    fail "Account and workload backends use the same state key: ${account_backend_key}"
  fi

  if [[ "$EXPECTED_WORKLOAD_STATE" == destroyed ]]; then
    [[ "$env_backend_key" == "baseline/$ENV_NAME.tfstate" &&
       "$account_backend_key" == "bootstrap/account/$ENV_NAME.tfstate" ]] ||
      fail "Unexpected workload or account backend key."
  fi

  STATE_REGION="$account_backend_region"
  state_aws_args=()

  if [[ -n "$AWS_PROFILE" ]]; then
    state_aws_args+=(--profile "$AWS_PROFILE")
  fi

  state_aws_args+=(--region "$STATE_REGION")

  if [[ "$STATE_REGION" == "$AWS_REGION" ]]; then
    success "State backend region matches bootstrap service region: ${AWS_REGION}"
  else
    info "State backend region (${STATE_REGION}) differs from bootstrap service region (${AWS_REGION}); this is supported."
  fi

  TF_STATE_BUCKET_NAME="$account_backend_bucket"
  TF_STATE_BUCKET_ARN="arn:${AWS_PARTITION}:s3:::${TF_STATE_BUCKET_NAME}"
}

handle_state_stack_remote_issue() {
  local message="$1"

  if [[ "$REQUIRE_STATE_STACK_REMOTE" == "true" ]]; then
    fail "$message"
  else
    warn "${message} REQUIRE_STATE_STACK_REMOTE=false, so this finding is advisory."
  fi
}

validate_state_stack_remote_backend() {
  local state_dir="$1"
  local account_backend_file="$2"
  local env_backend_file="$3"
  local state_backend_file="${state_dir}/backend.tf"

  section "Checking bootstrap state stack remote backend"

  if [[ ! -f "$state_backend_file" ]]; then
    handle_state_stack_remote_issue \
      "bootstrap/${ENV_NAME}/state/backend.tf was not found"
    return 0
  fi

  if grep -Eq 'backend[[:space:]]+"s3"' "$state_backend_file"; then
    success "bootstrap/${ENV_NAME}/state declares an S3 backend"
  else
    handle_state_stack_remote_issue \
      "bootstrap/${ENV_NAME}/state does not declare an S3 backend"
    return 0
  fi

  if grep -Eq '^[[:space:]]*use_lockfile[[:space:]]*=[[:space:]]*true' "$state_backend_file"; then
    success "bootstrap/${ENV_NAME}/state uses S3 native locking: use_lockfile = true"
  else
    handle_state_stack_remote_issue \
      "bootstrap/${ENV_NAME}/state does not set use_lockfile = true"
  fi

  local state_backend_bucket
  local state_backend_region
  local state_backend_key
  local account_backend_bucket
  local account_backend_region
  local account_backend_key
  local env_backend_bucket
  local env_backend_region
  local env_backend_key

  state_backend_bucket="$(get_backend_string_value "$state_backend_file" bucket)"
  state_backend_region="$(get_backend_string_value "$state_backend_file" region)"
  state_backend_key="$(get_backend_string_value "$state_backend_file" key)"

  account_backend_bucket="$(get_backend_string_value "$account_backend_file" bucket)"
  account_backend_region="$(get_backend_string_value "$account_backend_file" region)"
  account_backend_key="$(get_backend_string_value "$account_backend_file" key)"

  env_backend_bucket="$(get_backend_string_value "$env_backend_file" bucket)"
  env_backend_region="$(get_backend_string_value "$env_backend_file" region)"
  env_backend_key="$(get_backend_string_value "$env_backend_file" key)"

  if [[ -z "$state_backend_bucket" ]]; then
    handle_state_stack_remote_issue \
      "Unable to resolve bootstrap/${ENV_NAME}/state backend bucket from ${state_backend_file}"
    return 0
  fi

  if [[ -z "$state_backend_region" ]]; then
    handle_state_stack_remote_issue \
      "Unable to resolve bootstrap/${ENV_NAME}/state backend region from ${state_backend_file}"
    return 0
  fi

  if [[ -z "$state_backend_key" ]]; then
    handle_state_stack_remote_issue \
      "Unable to resolve bootstrap/${ENV_NAME}/state backend key from ${state_backend_file}"
    return 0
  fi

  info "State stack backend bucket: ${state_backend_bucket}"
  info "State stack backend region: ${state_backend_region}"
  info "State stack backend key: ${state_backend_key}"

  if [[ "$state_backend_bucket" == "$account_backend_bucket" &&
        "$state_backend_bucket" == "$env_backend_bucket" ]]; then
    success "State, account, and workload stacks use the same state bucket"
  else
    handle_state_stack_remote_issue \
      "State stack backend bucket mismatch. State: ${state_backend_bucket}; account: ${account_backend_bucket}; workload: ${env_backend_bucket}"
  fi

  if [[ "$state_backend_region" == "$account_backend_region" &&
        "$state_backend_region" == "$env_backend_region" ]]; then
    success "State, account, and workload stacks use the same backend region"
  else
    handle_state_stack_remote_issue \
      "State stack backend region mismatch. State: ${state_backend_region}; account: ${account_backend_region}; workload: ${env_backend_region}"
  fi

  if [[ "$state_backend_region" == "$STATE_REGION" ]]; then
    success "State stack backend region matches resolved state region: ${STATE_REGION}"
  else
    handle_state_stack_remote_issue \
      "State stack backend region (${state_backend_region}) differs from resolved state region (${STATE_REGION})"
  fi

  if [[ "$state_backend_key" != "$account_backend_key" &&
        "$state_backend_key" != "$env_backend_key" ]]; then
    success "State stack uses a distinct state object key"
  else
    handle_state_stack_remote_issue \
      "State stack backend key must differ from the account and workload state keys. State: ${state_backend_key}; account: ${account_backend_key}; workload: ${env_backend_key}"
  fi

  if aws s3api head-object \
    "${state_aws_args[@]}" \
    --bucket "$state_backend_bucket" \
    --key "$state_backend_key" >/dev/null 2>&1; then
    success "State stack object exists and is readable: s3://${state_backend_bucket}/${state_backend_key}"
  else
    handle_state_stack_remote_issue \
      "State stack object was not found or is not readable: s3://${state_backend_bucket}/${state_backend_key}"
    return 0
  fi

  if terraform -chdir="$state_dir" state pull >/dev/null 2>&1; then
    success "State stack state is readable through the configured remote backend"
  else
    handle_state_stack_remote_issue \
      "Unable to read bootstrap/${ENV_NAME}/state through the configured backend"
    return 0
  fi

  local state_outputs_json
  state_outputs_json="$(terraform_output_json_optional "$state_dir")"

  if [[ -z "$state_outputs_json" ]]; then
    handle_state_stack_remote_issue \
      "Unable to read Terraform outputs for bootstrap/${ENV_NAME}/state"
    return 0
  fi

  if terraform_output_exists "$state_outputs_json" tf_state_bucket_name; then
    local state_output_bucket
    state_output_bucket="$(get_output_string "$state_outputs_json" tf_state_bucket_name)"

    if [[ "$state_output_bucket" == "$state_backend_bucket" ]]; then
      success "State backend bucket matches the state stack tf_state_bucket_name output"
    else
      handle_state_stack_remote_issue \
        "State backend bucket mismatch. Backend: ${state_backend_bucket}; state output: ${state_output_bucket}"
    fi
  else
    handle_state_stack_remote_issue \
      "Missing tf_state_bucket_name output in bootstrap/${ENV_NAME}/state"
  fi
}

check_s3_state_bucket() {
  local bucket_name="$1"

  section "Checking bootstrap state S3 bucket"

  aws s3api head-bucket \
    "${state_aws_args[@]}" \
    --bucket "$bucket_name" >/dev/null
  success "State bucket exists: ${bucket_name}"

  TF_STATE_BUCKET_ARN="arn:${AWS_PARTITION}:s3:::${bucket_name}"
  success "Derived state bucket ARN from backend bucket: ${TF_STATE_BUCKET_ARN}"

  local versioning_status
  versioning_status="$(
    aws s3api get-bucket-versioning \
      "${state_aws_args[@]}" \
      --bucket "$bucket_name" \
      --query 'Status' \
      --output text
  )"

  if [[ "$versioning_status" == "Enabled" ]]; then
    success "State bucket versioning is enabled"
  else
    fail "State bucket versioning is not enabled. Current status: ${versioning_status}"
  fi

  local public_access_block_json
  public_access_block_json="$(
    aws s3api get-public-access-block \
      "${state_aws_args[@]}" \
      --bucket "$bucket_name" \
      --output json
  )"

  local public_access_block_failures
  public_access_block_failures="$(
    echo "$public_access_block_json" |
      jq '[
        .PublicAccessBlockConfiguration.BlockPublicAcls,
        .PublicAccessBlockConfiguration.IgnorePublicAcls,
        .PublicAccessBlockConfiguration.BlockPublicPolicy,
        .PublicAccessBlockConfiguration.RestrictPublicBuckets
      ] | map(select(. != true)) | length'
  )"

  if [[ "$public_access_block_failures" -eq 0 ]]; then
    success "State bucket public access block is fully enabled"
  else
    echo "$public_access_block_json" | jq .
    fail "State bucket public access block is not fully enabled"
  fi

  local encryption_json
  encryption_json="$(
    aws s3api get-bucket-encryption \
      "${state_aws_args[@]}" \
      --bucket "$bucket_name" \
      --output json
  )"

  local sse_algorithm
  sse_algorithm="$(
    echo "$encryption_json" |
      jq -r '.ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm // ""'
  )"

  local bucket_kms_key_id
  bucket_kms_key_id="$(
    echo "$encryption_json" |
      jq -r '.ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.KMSMasterKeyID // ""'
  )"

  if [[ "$sse_algorithm" == "aws:kms" ]]; then
    success "State bucket uses SSE-KMS encryption"
  else
    echo "$encryption_json" | jq .
    fail "Expected state bucket to use SSE-KMS encryption, got: ${sse_algorithm:-<empty>}"
  fi

  require_non_empty "$bucket_kms_key_id" "state bucket KMS key ID"

  TF_STATE_BUCKET_CMK_ARN="$(
    aws kms describe-key \
      "${state_aws_args[@]}" \
      --key-id "$bucket_kms_key_id" \
      --query 'KeyMetadata.Arn' \
      --output text 2>/dev/null || true
  )"

  require_non_empty "$TF_STATE_BUCKET_CMK_ARN" "state bucket CMK ARN from bucket encryption configuration"
  success "Resolved state bucket encryption CMK from bucket configuration: ${TF_STATE_BUCKET_CMK_ARN}"
}

check_kms_key() {
  local kms_key_arn="$1"

  section "Checking bootstrap state KMS key"

  local key_json
  key_json="$(
    aws kms describe-key \
      "${state_aws_args[@]}" \
      --key-id "$kms_key_arn" \
      --output json
  )"

  local key_arn
  local key_state
  local key_manager

  key_arn="$(echo "$key_json" | jq -r '.KeyMetadata.Arn')"
  key_state="$(echo "$key_json" | jq -r '.KeyMetadata.KeyState')"
  key_manager="$(echo "$key_json" | jq -r '.KeyMetadata.KeyManager')"

  if [[ "$key_arn" == "$kms_key_arn" ]]; then
    success "State CMK ARN is valid"
  else
    fail "State CMK ARN mismatch. Expected ${kms_key_arn}, got ${key_arn}"
  fi

  if [[ "$key_state" == "Enabled" ]]; then
    success "State CMK is enabled"
  else
    echo "$key_json" | jq .
    fail "State CMK is not enabled. Current state: ${key_state}"
  fi

  if [[ "$key_manager" == "CUSTOMER" ]]; then
    success "State CMK is customer-managed"
  else
    echo "$key_json" | jq .
    fail "Expected state CMK to be customer-managed, got: ${key_manager}"
  fi
}

validate_account_outputs() {
  local account_outputs_json="$1"

  section "Checking bootstrap account Terraform outputs"

  if [[ "$REQUIRE_BOOTSTRAP_GITHUB_OIDC" == "true" ]]; then
    require_terraform_output "$account_outputs_json" plan_role_github_arn "bootstrap/${ENV_NAME}/account"

    if [[ "$REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE" == "true" ]]; then
      require_terraform_output "$account_outputs_json" apply_role_github_arn "bootstrap/${ENV_NAME}/account"
    else
      warn "REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE is false. Apply role output is not required."
    fi

    if [[ "$REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE" == "true" ]]; then
      require_terraform_output "$account_outputs_json" image_publisher_role_github_arn "bootstrap/${ENV_NAME}/account"
    elif terraform_output_exists "$account_outputs_json" image_publisher_role_github_arn; then
      success "bootstrap/${ENV_NAME}/account Terraform output exists: image_publisher_role_github_arn"
    else
      warn "Image Publisher role is optional and image_publisher_role_github_arn is not exposed by this account stack."
    fi
  else
    warn "REQUIRE_BOOTSTRAP_GITHUB_OIDC is false. Account GitHub OIDC outputs are not required."
  fi
}

check_oidc_provider() {
  section "Checking GitHub OIDC provider"

  local providers_json
  providers_json="$(
    aws iam list-open-id-connect-providers \
      "${aws_args[@]}" \
      --output json
  )"

  local oidc_provider_count
  oidc_provider_count="$(
    echo "$providers_json" |
      jq '[.OpenIDConnectProviderList[]? | select(.Arn | contains("token.actions.githubusercontent.com"))] | length'
  )"

  if [[ "$oidc_provider_count" -gt 0 ]]; then
    success "GitHub OIDC provider exists"
  else
    fail "GitHub OIDC provider was not found"
  fi
}

check_trust_policy_subject() {
  local trust_json="$1"
  local role_description="$2"
  local expected_subject="$3"

  if [[ -z "$expected_subject" ]]; then
    return 0
  fi

  local subject_count
  subject_count="$(
    echo "$trust_json" |
      jq --arg subject "$expected_subject" '[.. | strings | select(. == $subject or contains($subject))] | length'
  )"

  if [[ "$subject_count" -gt 0 ]]; then
    success "${role_description} trust policy references expected GitHub subject: ${expected_subject}"
  else
    local message="${role_description} trust policy does not reference expected GitHub subject: ${expected_subject}"
    if [[ "$STRICT_GITHUB_SUBJECT_CHECKS" == "true" ]]; then
      echo "$trust_json" | jq .
      fail "$message"
    else
      warn "$message"
    fi
  fi
}

check_github_role() {
  local role_arn="$1"
  local role_description="$2"
  local expected_subject="$3"

  local role_name
  role_name="$(get_role_name_from_arn "$role_arn")"

  require_non_empty "$role_name" "${role_description} role name"

  local role_json
  role_json="$(
    aws iam get-role \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --output json
  )"

  local resolved_arn
  resolved_arn="$(echo "$role_json" | jq -r '.Role.Arn')"

  if [[ "$resolved_arn" == "$role_arn" ]]; then
    success "${role_description} role exists: ${role_name}"
  else
    echo "$role_json" | jq .
    fail "${role_description} role ARN mismatch. Expected ${role_arn}, got ${resolved_arn}"
  fi

  local trust_json
  trust_json="$(echo "$role_json" | jq '.Role.AssumeRolePolicyDocument')"

  local has_github_federated_principal
  has_github_federated_principal="$(
    echo "$trust_json" |
      jq '[.. | strings | select(contains("token.actions.githubusercontent.com"))] | length'
  )"

  local has_web_identity_action
  has_web_identity_action="$(
    echo "$trust_json" |
      jq '[.. | strings | select(. == "sts:AssumeRoleWithWebIdentity")] | length'
  )"

  if [[ "$has_github_federated_principal" -gt 0 && "$has_web_identity_action" -gt 0 ]]; then
    success "${role_description} trust policy allows GitHub OIDC web identity"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust policy does not appear to allow GitHub OIDC web identity"
  fi

  if [[ -n "$EXPECTED_GITHUB_REPOSITORY" ]]; then
    local repo_condition_count
    repo_condition_count="$(
      echo "$trust_json" |
        jq --arg repo "$EXPECTED_GITHUB_REPOSITORY" '[.. | strings | select(contains("repo:" + $repo + ":"))] | length'
    )"

    if [[ "$repo_condition_count" -gt 0 ]]; then
      success "${role_description} trust policy references expected GitHub repository: ${EXPECTED_GITHUB_REPOSITORY}"
    else
      echo "$trust_json" | jq .
      fail "${role_description} trust policy does not reference expected GitHub repository: ${EXPECTED_GITHUB_REPOSITORY}"
    fi

    check_trust_policy_subject "$trust_json" "$role_description" "$expected_subject"
  else
    warn "EXPECTED_GITHUB_REPOSITORY not set. Skipping GitHub repository and subject checks for ${role_description}."
  fi
}

validate_image_publisher_branches_json() {
  local branches_json="$1"

  if jq -e \
    'type == "array" and length > 0 and all(.[]; type == "string" and length > 0)' \
    <<< "$branches_json" >/dev/null; then
    success "Expected Image Publisher branch list is a non-empty JSON array"
  else
    echo "$branches_json" | jq . 2>/dev/null || true
    fail "EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES must be a non-empty JSON array of non-empty strings."
  fi
}

get_expected_image_publisher_subjects_json() {
  local branches_json="$1"

  jq -cn \
    --arg repo "$EXPECTED_GITHUB_REPOSITORY" \
    --argjson branches "$branches_json" \
    '$branches | map("repo:" + $repo + ":ref:refs/heads/" + .) | unique | sort'
}

get_github_subjects_from_trust_json() {
  local trust_json="$1"

  echo "$trust_json" |
    jq -c '
      [
        .Statement[]?
        | select(.Effect == "Allow")
        | .Condition? as $condition
        | (
            $condition.StringLike?["token.actions.githubusercontent.com:sub"]?,
            $condition.StringEquals?["token.actions.githubusercontent.com:sub"]?
          )
        | select(. != null)
        | if type == "array" then .[] else . end
      ]
      | unique
      | sort
    '
}

check_image_publisher_trust() {
  local role_arn="$1"
  local branches_json="$2"
  local role_description="Bootstrap GitHub Image Publisher"

  section "Checking bootstrap GitHub Image Publisher role trust"

  validate_image_publisher_branches_json "$branches_json"

  if [[ ! "$role_arn" =~ ^arn:[^:]+:iam::([0-9]{12}):role/.+ ]]; then
    fail "${role_description} ARN is not a valid IAM role ARN: ${role_arn}"
  fi

  local role_account_id="${BASH_REMATCH[1]}"
  if [[ "$role_account_id" == "$ACTIVE_ACCOUNT_ID" ]]; then
    success "${role_description} ARN belongs to the active AWS account"
  else
    fail "${role_description} ARN belongs to account ${role_account_id}; active account is ${ACTIVE_ACCOUNT_ID}"
  fi

  local role_name
  role_name="$(get_role_name_from_arn "$role_arn")"
  require_non_empty "$role_name" "${role_description} role name"

  local role_json
  role_json="$(
    aws iam get-role \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --output json
  )"

  local resolved_arn
  resolved_arn="$(echo "$role_json" | jq -r '.Role.Arn')"

  if [[ "$resolved_arn" == "$role_arn" ]]; then
    success "${role_description} role exists: ${role_name}"
  else
    echo "$role_json" | jq .
    fail "${role_description} role ARN mismatch. Expected ${role_arn}, got ${resolved_arn}"
  fi

  local trust_json
  trust_json="$(echo "$role_json" | jq '.Role.AssumeRolePolicyDocument')"

  local role_partition
  role_partition="${role_arn#arn:}"
  role_partition="${role_partition%%:*}"
  local expected_oidc_provider_arn="arn:${role_partition}:iam::${ACTIVE_ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"

  local trust_statement_count
  trust_statement_count="$(echo "$trust_json" | jq '.Statement | if type == "array" then length else 0 end')"

  if [[ "$trust_statement_count" -eq 1 ]]; then
    success "${role_description} trust policy contains exactly one statement"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust policy must contain exactly one statement; found ${trust_statement_count}"
  fi

  local trust_statement
  trust_statement="$(echo "$trust_json" | jq '.Statement[0]')"

  local trust_effect
  trust_effect="$(echo "$trust_statement" | jq -r '.Effect // ""')"
  if [[ "$trust_effect" == "Allow" ]]; then
    success "${role_description} trust statement effect is Allow"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust statement effect must be Allow"
  fi

  local actual_trust_actions_json
  actual_trust_actions_json="$(
    echo "$trust_statement" |
      jq -c '(.Action | if type == "array" then . else [.] end) | unique | sort'
  )"

  if [[ "$actual_trust_actions_json" == '["sts:AssumeRoleWithWebIdentity"]' ]]; then
    success "${role_description} trust action is exactly sts:AssumeRoleWithWebIdentity"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust actions are unexpected: ${actual_trust_actions_json}"
  fi

  local actual_federated_principals_json
  actual_federated_principals_json="$(
    echo "$trust_statement" |
      jq -c '(.Principal.Federated // []) | if type == "array" then . else [.] end | unique | sort'
  )"

  local expected_federated_principals_json
  expected_federated_principals_json="$(jq -cn --arg arn "$expected_oidc_provider_arn" '[$arn]')"

  if [[ "$actual_federated_principals_json" == "$expected_federated_principals_json" ]]; then
    success "${role_description} trust principal is exactly the workload account GitHub OIDC provider"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust federated principal mismatch. Expected ${expected_federated_principals_json}, got ${actual_federated_principals_json}"
  fi

  local unexpected_principal_keys_json
  unexpected_principal_keys_json="$(
    echo "$trust_statement" |
      jq -c '(.Principal // {}) | keys - ["Federated"] | sort'
  )"

  if [[ "$unexpected_principal_keys_json" == "[]" ]]; then
    success "${role_description} trust policy has no additional principal types"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust policy has unexpected principal types: ${unexpected_principal_keys_json}"
  fi

  local condition_operator_keys_json
  condition_operator_keys_json="$(
    echo "$trust_statement" |
      jq -c '(.Condition // {}) | keys | sort'
  )"

  if [[ "$condition_operator_keys_json" == '["StringEquals"]' ]]; then
    success "${role_description} trust conditions use only StringEquals"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust condition operators are unexpected: ${condition_operator_keys_json}"
  fi

  local string_equals_keys_json
  string_equals_keys_json="$(
    echo "$trust_statement" |
      jq -c '(.Condition.StringEquals // {}) | keys | sort'
  )"

  if [[ "$string_equals_keys_json" == '["token.actions.githubusercontent.com:aud","token.actions.githubusercontent.com:sub"]' ]]; then
    success "${role_description} trust conditions contain only the expected GitHub audience and subject keys"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust StringEquals condition keys are unexpected: ${string_equals_keys_json}"
  fi

  local actual_audiences_json
  actual_audiences_json="$(
    echo "$trust_statement" |
      jq -c '
        .Condition.StringEquals["token.actions.githubusercontent.com:aud"]
        | if type == "array" then . else [.] end
        | unique
        | sort
      '
  )"

  if [[ "$actual_audiences_json" == '["sts.amazonaws.com"]' ]]; then
    success "${role_description} trust audience is exactly sts.amazonaws.com"
  else
    echo "$trust_json" | jq .
    fail "${role_description} trust audience is not exactly sts.amazonaws.com: ${actual_audiences_json}"
  fi

  if [[ -z "$EXPECTED_GITHUB_REPOSITORY" ]]; then
    local message="EXPECTED_GITHUB_REPOSITORY is not set. Exact Image Publisher repository/branch trust cannot be validated."
    if [[ "$REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE" == "true" ||
          "$STRICT_GITHUB_SUBJECT_CHECKS" == "true" ]]; then
      fail "$message"
    fi

    warn "$message"
    return 0
  fi

  local expected_subjects_json
  local actual_subjects_json
  expected_subjects_json="$(get_expected_image_publisher_subjects_json "$branches_json")"
  actual_subjects_json="$(
    echo "$trust_statement" |
      jq -c '
        .Condition.StringEquals["token.actions.githubusercontent.com:sub"]
        | if type == "array" then . else [.] end
        | unique
        | sort
      '
  )"

  if [[ "$actual_subjects_json" == "$expected_subjects_json" ]]; then
    success "${role_description} trust subjects exactly match the configured publisher branches"
  else
    echo "$trust_json" | jq .
    info "Expected Image Publisher subjects: ${expected_subjects_json}"
    info "Actual Image Publisher subjects:   ${actual_subjects_json}"

    local message="${role_description} trust subjects do not exactly match the configured branch subjects"
    if [[ "$STRICT_GITHUB_SUBJECT_CHECKS" == "true" ]]; then
      fail "$message"
    else
      warn "$message"
    fi
  fi
}

check_image_publisher_policy() {
  local role_arn="$1"
  local role_description="Bootstrap GitHub Image Publisher"

  section "Checking bootstrap GitHub Image Publisher role policy"

  local role_name
  role_name="$(get_role_name_from_arn "$role_arn")"
  require_non_empty "$role_name" "${role_description} role name"

  local policy_documents
  policy_documents="$(get_all_policy_documents_for_role "$role_name")"

  local policies_json
  policies_json="$(echo "$policy_documents" | jq -s '.')"

  local expected_actions_json
  expected_actions_json='[
    "ecr:GetAuthorizationToken",
    "ecr:BatchCheckLayerAvailability",
    "ecr:BatchGetImage",
    "ecr:CompleteLayerUpload",
    "ecr:DescribeImages",
    "ecr:DescribeRepositories",
    "ecr:InitiateLayerUpload",
    "ecr:PutImage",
    "ecr:UploadLayerPart"
  ]'

  local present_allow_actions_json
  present_allow_actions_json="$(
    echo "$policies_json" |
      jq -c '
        [
          .[]?.Statement[]?
          | select(.Effect == "Allow")
          | .Action
          | if type == "array" then .[] else . end
        ] | unique | sort
      '
  )"

  local expected_actions_sorted_json
  expected_actions_sorted_json="$(echo "$expected_actions_json" | jq -c 'unique | sort')"

  if [[ "$present_allow_actions_json" == "$expected_actions_sorted_json" ]]; then
    success "${role_description} allowed actions exactly match the Terraform ECR publication/query contract"
  else
    echo "$policies_json" | jq .
    info "Expected Image Publisher actions: ${expected_actions_sorted_json}"
    info "Actual Image Publisher actions:   ${present_allow_actions_json}"
    fail "${role_description} allowed actions differ from the expected Terraform policy contract"
  fi

  local unsupported_statement_shapes_json
  unsupported_statement_shapes_json="$(
    echo "$policies_json" |
      jq -c '
        [
          .[]?.Statement[]?
          | select(
              .Effect != "Allow"
              or has("NotAction")
              or has("NotResource")
              or has("Condition")
            )
        ]
      '
  )"

  if [[ "$unsupported_statement_shapes_json" == "[]" ]]; then
    success "${role_description} policy contains only unconditional Allow statements using Action and Resource"
  else
    echo "$unsupported_statement_shapes_json" | jq .
    fail "${role_description} policy contains unexpected Deny, NotAction, NotResource, or Condition semantics"
  fi

  local auth_statement_failures_json
  auth_statement_failures_json="$(
    echo "$policies_json" |
      jq -c '
        [
          .[]?.Statement[]?
          | select(.Effect == "Allow")
          | (.Action | if type == "array" then . else [.] end | unique | sort) as $actions
          | select($actions | index("ecr:GetAuthorizationToken") != null)
          | (.Resource | if type == "array" then . else [.] end | unique | sort) as $resources
          | select($actions != ["ecr:GetAuthorizationToken"] or $resources != ["*"])
          | {actions: $actions, resources: $resources}
        ]
      '
  )"

  local auth_statement_count
  auth_statement_count="$(
    echo "$policies_json" |
      jq '[
        .[]?.Statement[]?
        | select(.Effect == "Allow")
        | (.Action | if type == "array" then . else [.] end) as $actions
        | select($actions | index("ecr:GetAuthorizationToken") != null)
      ] | length'
  )"

  if [[ "$auth_statement_count" -eq 1 && "$auth_statement_failures_json" == "[]" ]]; then
    success "${role_description} grants ecr:GetAuthorizationToken exactly once with Resource=*"
  else
    echo "$policies_json" | jq .
    fail "${role_description} ecr:GetAuthorizationToken statement does not match the exact expected scope"
  fi

  local role_partition
  role_partition="${role_arn#arn:}"
  role_partition="${role_partition%%:*}"
  local expected_repository_arn="arn:${role_partition}:ecr:${AWS_REGION}:${ACTIVE_ACCOUNT_ID}:repository/${NAME_PREFIX}-*"

  local repository_statement_failures_json
  repository_statement_failures_json="$(
    echo "$policies_json" |
      jq -c \
        --arg expected_resource "$expected_repository_arn" \
        '[
          .[]?.Statement[]?
          | select(.Effect == "Allow")
          | (.Action | if type == "array" then . else [.] end | unique | sort) as $actions
          | select(($actions | index("ecr:GetAuthorizationToken")) == null)
          | (.Resource | if type == "array" then . else [.] end | unique | sort) as $resources
          | select($resources != [$expected_resource])
          | {actions: $actions, resources: $resources}
        ]'
  )"

  local repository_statement_count
  repository_statement_count="$(
    echo "$policies_json" |
      jq '[
        .[]?.Statement[]?
        | select(.Effect == "Allow")
        | (.Action | if type == "array" then . else [.] end) as $actions
        | select(($actions | index("ecr:GetAuthorizationToken")) == null)
      ] | length'
  )"

  if [[ "$repository_statement_count" -gt 0 && "$repository_statement_failures_json" == "[]" ]]; then
    success "${role_description} repository permissions are scoped exactly to ${expected_repository_arn}"
  else
    echo "$policies_json" | jq .
    fail "${role_description} repository-scoped ECR permissions do not match the expected ${NAME_PREFIX}-* resource boundary"
  fi
}

get_attached_policy_documents_for_role() {
  local role_name="$1"

  local attached_policies_json
  attached_policies_json="$(
    aws iam list-attached-role-policies \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --output json
  )"

  local policy_arns
  policy_arns="$(echo "$attached_policies_json" | jq -r '.AttachedPolicies[]?.PolicyArn')"

  if [[ -z "$policy_arns" ]]; then
    fail "No managed policies attached to role: ${role_name}"
  fi

  local policy_arn
  while IFS= read -r policy_arn; do
    [[ -z "$policy_arn" ]] && continue

    local default_version_id
    default_version_id="$(
      aws iam get-policy \
        "${aws_args[@]}" \
        --policy-arn "$policy_arn" \
        --query 'Policy.DefaultVersionId' \
        --output text
    )"

    aws iam get-policy-version \
      "${aws_args[@]}" \
      --policy-arn "$policy_arn" \
      --version-id "$default_version_id" \
      --query 'PolicyVersion.Document' \
      --output json
  done <<< "$policy_arns"
}

get_inline_policy_documents_for_role() {
  local role_name="$1"

  local inline_policy_names
  inline_policy_names="$(
    aws iam list-role-policies \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --query 'PolicyNames[]' \
      --output text
  )"

  if [[ -z "$inline_policy_names" || "$inline_policy_names" == "None" ]]; then
    return 0
  fi

  local policy_name
  for policy_name in $inline_policy_names; do
    aws iam get-role-policy \
      "${aws_args[@]}" \
      --role-name "$role_name" \
      --policy-name "$policy_name" \
      --query 'PolicyDocument' \
      --output json
  done
}

get_all_policy_documents_for_role() {
  local role_name="$1"

  get_attached_policy_documents_for_role "$role_name"
  get_inline_policy_documents_for_role "$role_name"
}

workload_state_version() {
  aws s3api head-object "${state_aws_args[@]}" \
    --expected-bucket-owner "$ACTIVE_ACCOUNT_ID" \
    --bucket "$TF_STATE_BUCKET_NAME" --key "baseline/$ENV_NAME.tfstate" \
    --output json |
    jq -ers --arg key "$TF_STATE_BUCKET_CMK_ARN" '
      select(length == 1) | .[0] |
      select(.ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key) |
      .VersionId | strings | select(length > 0 and . != "null")
    '
}

verify_destroyed_workload() {
  local dir workspace state_key

  state_key=$(terraform_output_raw "$STATE_DIR" tf_state_bucket_cmk_arn) ||
    fail "Cannot read state stack CMK ARN."

  [[ "$state_key" == "$TF_STATE_BUCKET_CMK_ARN" ]] ||
    fail "State stack CMK does not match bucket encryption."

  for dir in "$STATE_DIR" "$ACCOUNT_DIR" "$ENV_DIR"; do
    workspace=$(terraform -chdir="$dir" workspace show) ||
      fail "Cannot read workspace in $dir."

    [[ "$workspace" == default ]] ||
      fail "Expected default workspace in $dir."
  done

  WORKLOAD_VERSION=$(workload_state_version) ||
    fail "Cannot verify workload state object."

  terraform -chdir="$ENV_DIR" state pull |
    jq -es '
      length == 1 and (.[0] |
        .version == 4 and
        (.lineage | type == "string" and length > 0) and
        (.resources | type == "array" and all(.[]; .mode == "data")) and
        (.outputs | type == "object" and
          ((has("lambda_cmk_arn") or has("secrets_manager_cmk_arn")) | not))
      )
    ' >/dev/null || fail "Cannot confirm workload teardown."
}

resolve_workload_keys() {
  WORKLOAD_KEYS='{}'

  if [[ "$EXPECTED_WORKLOAD_STATE" == destroyed ]]; then
    verify_destroyed_workload
    return 0
  fi

  if ! WORKLOAD_KEYS=$(
    terraform_output_json "$ENV_DIR" |
      jq -ces --arg prefix "arn:$AWS_PARTITION:kms:$AWS_REGION:$ACTIVE_ACCOUNT_ID:key/" \
        --arg state "$TF_STATE_BUCKET_CMK_ARN" '
        select(length == 1) | .[0] |
        {lambda: .lambda_cmk_arn.value, secrets: .secrets_manager_cmk_arn.value} |
        select(all(.[]; type == "string" and startswith($prefix) and
          . != $state and (ltrimstr($prefix) | test("^[a-zA-Z0-9-]+$"))))
      '
  ); then
    [[ "$STRICT_WORKLOAD_CMK_POLICY_CHECKS" == false ]] ||
      fail "Cannot resolve both current workload CMK ARNs."

    WORKLOAD_KEYS='{}'
    warn "Current workload CMK ARNs unavailable. Workload grants cannot be verified."
  fi
}

check_github_role_policies() {
  local role_arn="$1" kind="$2"
  local role_name policy_arn version result

  role_name=$(get_role_name_from_arn "$role_arn")

  [[ "$role_arn" == "arn:$AWS_PARTITION:iam::$ACTIVE_ACCOUNT_ID:role/$role_name" &&
     "$role_name" == *-"$ENV_NAME-github-$kind-role" ]] ||
    fail "Unexpected GitHub $kind role ARN."

  policy_arn="arn:$AWS_PARTITION:iam::$ACTIVE_ACCOUNT_ID:policy/${role_name%-role}-policy"

  aws iam list-attached-role-policies "${aws_args[@]}" \
    --role-name "$role_name" --output json |
    jq -es --arg arn "$policy_arn" 'length == 1 and any(.[0].AttachedPolicies[]; .PolicyArn == $arn)' \
      >/dev/null || fail "Cannot confirm attachment of $policy_arn to $role_name."

  version=$(aws iam get-policy "${aws_args[@]}" --policy-arn "$policy_arn" \
    --query 'Policy.DefaultVersionId' --output text) ||
    fail "Cannot read default version of $policy_arn."

  require_non_empty "$version" "default version of $policy_arn"

  result=$(
    aws iam get-policy-version "${aws_args[@]}" --policy-arn "$policy_arn" \
      --version-id "$version" --output json |
      jq -er --arg version "$version" --arg kind "$kind" \
        --arg bucket "$TF_STATE_BUCKET_ARN" --arg state "$TF_STATE_BUCKET_CMK_ARN" \
        --arg mode "$EXPECTED_WORKLOAD_STATE" --argjson keys "$WORKLOAD_KEYS" '
        def list: if type == "array" then . else [.] end;

        def grant($sid; $resource; $actions):
          [.[] | select(.Sid == $sid)] ==
          [{Sid: $sid, Effect: "Allow", Resource: [$resource], Action: ($actions | sort)}];

        def state_ok:
          ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"] as $rw |
          grant("TerraformStateBucketList"; $bucket; ["s3:ListBucket"]) and
          grant("TerraformStateBucketKmsAccess"; $state;
            ["kms:Decrypt", "kms:DescribeKey", "kms:Encrypt", "kms:GenerateDataKey"]) and
          (if $kind == "plan" then
             grant("TerraformStateObjectAccess"; $bucket + "/*"; ["s3:GetObject"]) and
             grant("TerraformStateLockfileAccess"; $bucket + "/*.tflock"; $rw)
           else
             grant("TerraformStateObjectAccess"; $bucket + "/*"; $rw)
           end);

        def workload_ok:
          ["kms:Decrypt", "kms:DescribeKey"] as $read |
          map(select(.Sid != "TerraformStateBucketKmsAccess")) |
          map(select(.Sid == "LambdaKmsDecrypt" or .Sid == "SecretsManagerKmsDecrypt" or
            (.Effect == "Allow" and (has("NotAction") or
              any(.Action[]; . == "*" or test("^kms:"; "i")))))) |
          if $mode == "destroyed" then length == 0
          else
            length == 2 and ($keys | length == 2) and
            grant("LambdaKmsDecrypt"; $keys.lambda; $read) and
            grant("SecretsManagerKmsDecrypt"; $keys.secrets; $read)
          end;

        .PolicyVersion |
        select(.IsDefaultVersion == true and .VersionId == $version) |
        .Document.Statement | arrays |
        map(.Action |= (list | sort) | .Resource |= list) |
        if (state_ok | not) then "state"
        elif (workload_ok | not) then "workload"
        else "ok" end
      '
  ) || fail "Cannot read or validate the default version of $policy_arn."

  case "$result" in
    ok)
      success "$role_name policy $version matches $EXPECTED_WORKLOAD_STATE."
      ;;
    workload)
      if [[ "$EXPECTED_WORKLOAD_STATE" == deployed && "$STRICT_WORKLOAD_CMK_POLICY_CHECKS" == false ]]; then
        warn "Cannot confirm current workload CMK grants on $role_name."
      else
        fail "$role_name workload CMK grants do not match $EXPECTED_WORKLOAD_STATE."
      fi
      ;;
    *) fail "$role_name is missing required state bucket or state CMK grants." ;;
  esac
}


# -----------------------------------------------------------------------------
# Main
# -----------------------------------------------------------------------------

section "${CLOUD_NAME} bootstrap validation: ${ENV_NAME}"

require_command aws
require_command terraform
require_command jq
require_command git

REPO_ROOT="$(get_repo_root)"
BOOTSTRAP_DIR="$(get_bootstrap_dir "$REPO_ROOT" "$ENV_NAME")"
STATE_DIR="${BOOTSTRAP_DIR}/state"
ACCOUNT_DIR="${BOOTSTRAP_DIR}/account"
ENV_DIR="$(get_environment_dir "$REPO_ROOT" "$ENV_NAME")"

validate_aws_identity
ACTIVE_ACCOUNT_ID="$(get_aws_account_id "$AWS_PROFILE" "$AWS_REGION")"

validate_directories "$REPO_ROOT" "$BOOTSTRAP_DIR" "$STATE_DIR" "$ACCOUNT_DIR" "$ENV_DIR"
validate_backend_locking "${ACCOUNT_DIR}/backend.tf" "bootstrap/${ENV_NAME}/account"
validate_backend_locking "${ENV_DIR}/backend.tf" "environments/${ENV_NAME}"

validate_backend_state_config "${ACCOUNT_DIR}/backend.tf" "${ENV_DIR}/backend.tf"

validate_state_stack_remote_backend \
  "$STATE_DIR" \
  "${ACCOUNT_DIR}/backend.tf" \
  "${ENV_DIR}/backend.tf"

require_non_empty "$TF_STATE_BUCKET_NAME" "Terraform state bucket name resolved from backend files"
require_non_empty "$TF_STATE_BUCKET_ARN" "Terraform state bucket ARN resolved from backend files"

check_s3_state_bucket "$TF_STATE_BUCKET_NAME"
require_non_empty "$TF_STATE_BUCKET_CMK_ARN" "Terraform state CMK ARN resolved from bucket encryption"
check_kms_key "$TF_STATE_BUCKET_CMK_ARN"

ACCOUNT_OUTPUTS_JSON="$(terraform_output_json_required "$ACCOUNT_DIR" "bootstrap/${ENV_NAME}/account")"
validate_account_outputs "$ACCOUNT_OUTPUTS_JSON"

PLAN_ROLE_ARN="$(get_output_string "$ACCOUNT_OUTPUTS_JSON" plan_role_github_arn)"
APPLY_ROLE_ARN="$(get_output_string "$ACCOUNT_OUTPUTS_JSON" apply_role_github_arn)"
IMAGE_PUBLISHER_ROLE_ARN="$(get_output_string "$ACCOUNT_OUTPUTS_JSON" image_publisher_role_github_arn)"

if [[ "$REQUIRE_BOOTSTRAP_GITHUB_OIDC" == "true" ]]; then
  require_non_empty "$PLAN_ROLE_ARN" "bootstrap GitHub plan role ARN"
  check_oidc_provider
  resolve_workload_keys

  if [[ -n "$EXPECTED_GITHUB_REPOSITORY" && -z "$EXPECTED_GITHUB_PLAN_SUBJECT" ]]; then
    EXPECTED_GITHUB_PLAN_SUBJECT="repo:${EXPECTED_GITHUB_REPOSITORY}:environment:${ENV_NAME}-plan"
  fi

  section "Checking bootstrap GitHub Plan role"
  check_github_role "$PLAN_ROLE_ARN" "Bootstrap GitHub Plan" "$EXPECTED_GITHUB_PLAN_SUBJECT"
  check_github_role_policies "$PLAN_ROLE_ARN" plan

  if [[ "$REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE" == "true" ]]; then
    require_non_empty "$APPLY_ROLE_ARN" "bootstrap GitHub apply role ARN"

    if [[ -n "$EXPECTED_GITHUB_REPOSITORY" && -z "$EXPECTED_GITHUB_APPLY_SUBJECT" ]]; then
      EXPECTED_GITHUB_APPLY_SUBJECT="repo:${EXPECTED_GITHUB_REPOSITORY}:environment:${ENV_NAME}"
    fi

    section "Checking bootstrap GitHub Apply role"
    check_github_role "$APPLY_ROLE_ARN" "Bootstrap GitHub Apply" "$EXPECTED_GITHUB_APPLY_SUBJECT"
    check_github_role_policies "$APPLY_ROLE_ARN" apply
  else
    warn "REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE is false. Skipping apply role validation."
  fi

  if [[ -n "$IMAGE_PUBLISHER_ROLE_ARN" ]]; then
    check_image_publisher_trust \
      "$IMAGE_PUBLISHER_ROLE_ARN" \
      "$EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES"
    check_image_publisher_policy "$IMAGE_PUBLISHER_ROLE_ARN"
  elif [[ "$REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE" == "true" ]]; then
    fail "Image Publisher role is required but image_publisher_role_github_arn is empty or null."
  else
    info "Image Publisher role is not enabled; skipping Image Publisher validation."
  fi
else
  warn "REQUIRE_BOOTSTRAP_GITHUB_OIDC is false. Skipping GitHub OIDC role validation."
fi

if [[ "$EXPECTED_WORKLOAD_STATE" == destroyed ]]; then
  current_version=$(workload_state_version) ||
    fail "Cannot recheck workload state object."

  [[ "$current_version" == "$WORKLOAD_VERSION" ]] ||
    fail "Workload state changed during validation."

  success "Verified destroyed workload state and both GitHub policies."
fi

section "Bootstrap validation summary"
cat <<SUMMARY
Environment:                       ${ENV_NAME}
AWS profile:                       ${AWS_PROFILE:-<default>}
AWS service region:                ${AWS_REGION}
State backend region:              ${STATE_REGION}
AWS account ID:                    ${ACTIVE_ACCOUNT_ID}
Name prefix:                       ${NAME_PREFIX}
State bucket:                      ${TF_STATE_BUCKET_NAME}
State bucket ARN:                  ${TF_STATE_BUCKET_ARN}
State CMK ARN:                     ${TF_STATE_BUCKET_CMK_ARN}
GitHub plan role ARN:              ${PLAN_ROLE_ARN:-<not validated>}
GitHub apply role ARN:             ${APPLY_ROLE_ARN:-<not validated>}
GitHub image publisher role ARN:   ${IMAGE_PUBLISHER_ROLE_ARN:-<not enabled>}
Expected GitHub repository:        ${EXPECTED_GITHUB_REPOSITORY:-<not checked>}
Expected GitHub plan subject:      ${EXPECTED_GITHUB_PLAN_SUBJECT:-<not checked>}
Expected GitHub apply subject:     ${EXPECTED_GITHUB_APPLY_SUBJECT:-<not checked>}
Expected publisher branches:       ${EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES}
Image publisher role required:     ${REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE}
Expected workload state:           ${EXPECTED_WORKLOAD_STATE}
Strict workload CMK policy checks: ${STRICT_WORKLOAD_CMK_POLICY_CHECKS}
State stack remote required:       ${REQUIRE_STATE_STACK_REMOTE}
SUMMARY

section "Validation Result"

success "Bootstrap validation completed successfully for: ${ENV_NAME}"