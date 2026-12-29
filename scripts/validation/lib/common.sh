#!/usr/bin/env bash

# Common helper functions for tf-secure-baseline validation scripts.
#
# This file is intended to be sourced by validation scripts, not executed directly.

set -euo pipefail

export AWS_PAGER=""

# -----------------------------------------------------------------------------
# Output helpers
# -----------------------------------------------------------------------------

info() {
  echo "[INFO] $*"
}

success() {
  echo "[PASS] $*"
}

warn() {
  echo "[WARN] $*"
}

fail() {
  echo "[FAIL] $*" >&2
  exit 1
}

section() {
  echo
  echo "================================================================================"
  echo "$*"
  echo "================================================================================"
}

# -----------------------------------------------------------------------------
# Basic command / input validation
# -----------------------------------------------------------------------------

require_command() {
  local cmd="$1"

  if ! command -v "$cmd" >/dev/null 2>&1; then
    fail "Required command not found: $cmd"
  fi
}

require_env_name() {
  local env_name="$1"

  case "$env_name" in
    dev|staging|prod)
      return 0
      ;;
    *)
      fail "Invalid environment: $env_name. Expected one of: dev, staging, prod."
      ;;
  esac
}

require_directory() {
  local dir="$1"

  if [[ ! -d "$dir" ]]; then
    fail "Required directory not found: $dir"
  fi
}

require_file() {
  local file="$1"

  if [[ ! -f "$file" ]]; then
    fail "Required file not found: $file"
  fi
}

# -----------------------------------------------------------------------------
# Repo / path helpers
# -----------------------------------------------------------------------------

get_repo_root() {
  git rev-parse --show-toplevel 2>/dev/null || pwd
}

get_environment_dir() {
  local repo_root="$1"
  local env_name="$2"

  echo "${repo_root}/environments/${env_name}"
}

# -----------------------------------------------------------------------------
# GitHub OIDC expectations shared by validators and evidence exports
# -----------------------------------------------------------------------------

github_oidc_repo_prefix() {
  local repository="$1" owner_id="$2" repo_id="$3"

  [[ "$repository" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] ||
    fail "EXPECTED_GITHUB_REPOSITORY must be owner/repo."
  [[ "$owner_id" =~ ^[1-9][0-9]*$ ]] ||
    fail "EXPECTED_GITHUB_REPOSITORY_OWNER_ID must be a positive decimal ID."
  [[ "$repo_id" =~ ^[1-9][0-9]*$ ]] ||
    fail "EXPECTED_GITHUB_REPOSITORY_ID must be a positive decimal ID."

  printf 'repo:%s@%s/%s@%s\n' "${repository%/*}" "$owner_id" "${repository#*/}" "$repo_id"
}

resolve_github_oidc_expectations() {
  local environment="$1" required="$2" plan_override="${3:-}" apply_override="${4:-}"

  EXPECTED_GITHUB_REPOSITORY="${EXPECTED_GITHUB_REPOSITORY:-${GITHUB_REPOSITORY:-}}"
  EXPECTED_GITHUB_REPOSITORY_OWNER_ID="${EXPECTED_GITHUB_REPOSITORY_OWNER_ID:-${GITHUB_REPOSITORY_OWNER_ID:-}}"
  EXPECTED_GITHUB_REPOSITORY_ID="${EXPECTED_GITHUB_REPOSITORY_ID:-${GITHUB_REPOSITORY_ID:-}}"
  GITHUB_OIDC_REPO_PREFIX=""
  EXPECTED_GITHUB_PLAN_SUBJECT=""
  EXPECTED_GITHUB_APPLY_SUBJECT=""

  # Optional deployments may have no roles. A present role still needs an identity.
  if [[ "$required" == false && ( -z "$EXPECTED_GITHUB_REPOSITORY" ||
        -z "$EXPECTED_GITHUB_REPOSITORY_OWNER_ID" || -z "$EXPECTED_GITHUB_REPOSITORY_ID" ) ]]; then
    return 0
  fi

  if [[ "${GITHUB_ACTIONS:-false}" == true && (
        "$EXPECTED_GITHUB_REPOSITORY" != "${GITHUB_REPOSITORY:-}" ||
        "$EXPECTED_GITHUB_REPOSITORY_OWNER_ID" != "${GITHUB_REPOSITORY_OWNER_ID:-}" ||
        "$EXPECTED_GITHUB_REPOSITORY_ID" != "${GITHUB_REPOSITORY_ID:-}" ) ]]; then
    fail "Expected GitHub repository and IDs must match the Actions runner identity."
  fi

  GITHUB_OIDC_REPO_PREFIX="$(github_oidc_repo_prefix \
    "$EXPECTED_GITHUB_REPOSITORY" "$EXPECTED_GITHUB_REPOSITORY_OWNER_ID" "$EXPECTED_GITHUB_REPOSITORY_ID")"
  EXPECTED_GITHUB_PLAN_SUBJECT="${plan_override:-${GITHUB_OIDC_REPO_PREFIX}:environment:${environment}-plan}"
  EXPECTED_GITHUB_APPLY_SUBJECT="${apply_override:-${GITHUB_OIDC_REPO_PREFIX}:environment:${environment}}"

  local subject
  for subject in "$EXPECTED_GITHUB_PLAN_SUBJECT" "$EXPECTED_GITHUB_APPLY_SUBJECT"; do
    [[ "$subject" == "${GITHUB_OIDC_REPO_PREFIX}:"?* && "$subject" != *[\*\?]* ]] ||
      fail "Expected GitHub subjects must be exact and use the immutable repository identity."
  done
}

# Each Allow must bind the GitHub provider, audience and subjects together.
# An unscoped Allow must not disappear when collecting the subject set.
get_github_subjects_from_trust_json() {
  local trust_json="$1" role_arn="$2"
  local provider="${role_arn%%:role/*}:oidc-provider/token.actions.githubusercontent.com"

  jq -ce --arg provider "$provider" '
    def list: if type == "array" then . else [.] end;
    def subjects:
      [(.Condition.StringLike, .Condition.StringEquals)
       | .["token.actions.githubusercontent.com:sub"]
       | select(. != null) | list[]];
    [.Statement[] | select(.Effect == "Allow")]
    | select(length > 0 and all(.[];
        (.Action | list) == ["sts:AssumeRoleWithWebIdentity"] and
        (.Principal | keys) == ["Federated"] and
        (.Principal.Federated | list) == [$provider] and
        (.Condition.StringEquals["token.actions.githubusercontent.com:aud"] | list) == ["sts.amazonaws.com"] and
        (subjects | length > 0)))
    | map(subjects[]) | unique
  ' <<< "$trust_json"
}

check_github_trust_subjects() {
  local trust_json="$1" role_arn="$2" description="$3" expected="$4" strict="$5"
  local actual

  [[ -n "$GITHUB_OIDC_REPO_PREFIX" ]] ||
    fail "Checking ${description} requires the GitHub repository, owner ID and repository ID."
  actual="$(get_github_subjects_from_trust_json "$trust_json" "$role_arn")" ||
    fail "${description} requires GitHub web identity, the STS audience and a subject on every Allow."
  jq -e --arg prefix "${GITHUB_OIDC_REPO_PREFIX}:" \
    'all(.[]; type == "string" and startswith($prefix))' <<< "$actual" >/dev/null ||
    fail "${description} trust includes a subject outside the expected immutable GitHub repository."

  if [[ "$actual" == "$expected" ]]; then
    success "${description} trust subjects exactly match ${expected}"
  elif [[ "$strict" == false ]]; then
    warn "${description} trust subject mismatch. Expected ${expected}, got ${actual}."
  else
    fail "${description} trust subject mismatch. Expected ${expected}, got ${actual}."
  fi
}

# -----------------------------------------------------------------------------
# AWS helpers
# -----------------------------------------------------------------------------

aws_cli_base_args() {
  local aws_profile="$1"
  local aws_region="$2"

  local args=()

  if [[ -n "$aws_profile" ]]; then
    args+=(--profile "$aws_profile")
  fi

  if [[ -n "$aws_region" ]]; then
    args+=(--region "$aws_region")
  fi

  printf '%q ' "${args[@]}"
}

get_aws_account_id() {
  local aws_profile="$1"
  local aws_region="$2"

  if [[ -n "$aws_profile" && -n "$aws_region" ]]; then
    aws sts get-caller-identity \
      --profile "$aws_profile" \
      --region "$aws_region" \
      --query Account \
      --output text
  elif [[ -n "$aws_profile" ]]; then
    aws sts get-caller-identity \
      --profile "$aws_profile" \
      --query Account \
      --output text
  elif [[ -n "$aws_region" ]]; then
    aws sts get-caller-identity \
      --region "$aws_region" \
      --query Account \
      --output text
  else
    aws sts get-caller-identity \
      --query Account \
      --output text
  fi
}

get_aws_caller_arn() {
  local aws_profile="$1"
  local aws_region="$2"

  if [[ -n "$aws_profile" && -n "$aws_region" ]]; then
    aws sts get-caller-identity \
      --profile "$aws_profile" \
      --region "$aws_region" \
      --query Arn \
      --output text
  elif [[ -n "$aws_profile" ]]; then
    aws sts get-caller-identity \
      --profile "$aws_profile" \
      --query Arn \
      --output text
  elif [[ -n "$aws_region" ]]; then
    aws sts get-caller-identity \
      --region "$aws_region" \
      --query Arn \
      --output text
  else
    aws sts get-caller-identity \
      --query Arn \
      --output text
  fi
}

get_aws_partition_from_caller_arn() {
  local caller_arn="$1"

  if [[ "$caller_arn" =~ ^arn:([a-z0-9-]+):(iam|sts)::[0-9]{12}:.+ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    fail "Unable to determine AWS partition from caller ARN: ${caller_arn}"
  fi
}

# Resolve against deployed state, never the AWS profile or backend region.
# An optional output snapshot avoids reading state twice in standalone validators.
# Diagnostics go to stderr; stdout contains only the region.
resolve_workload_region() {
  local env_dir="$1"
  local outputs_json="${2:-}"
  local terraform_region

  require_command terraform
  require_command jq
  require_directory "$env_dir"

  if [[ -z "$outputs_json" ]]; then
    if ! outputs_json="$(terraform_output_json "$env_dir")"; then
      fail "Unable to resolve Terraform primary_region from ${env_dir}."
    fi
  fi

  if ! terraform_region="$(
    jq -ers 'select(length == 1) | .[0].primary_region.value | select(type == "string" and test("\\A[a-z0-9]+(-[a-z0-9]+)+-[0-9]+\\z"))' <<< "$outputs_json"
  )"; then
    fail "Unable to resolve Terraform primary_region from ${env_dir}: expected a non-empty AWS region string."
  fi

  if [[ "${AWS_REGION+x}" == "x" && "$AWS_REGION" != "$terraform_region" ]]; then
    fail "AWS_REGION mismatch. Terraform primary_region is ${terraform_region}, but AWS_REGION is ${AWS_REGION:-<empty>}."
  fi

  printf '%s\n' "$terraform_region"
}

# -----------------------------------------------------------------------------
# Terraform helpers
# -----------------------------------------------------------------------------

terraform_output_json() {
  local env_dir="$1"

  terraform -chdir="$env_dir" output -json
}

terraform_output_raw() {
  local env_dir="$1"
  local output_name="$2"

  terraform -chdir="$env_dir" output -raw "$output_name"
}

terraform_output_exists() {
  local outputs_json="$1"
  local output_name="$2"

  echo "$outputs_json" | jq -e --arg name "$output_name" 'has($name)' >/dev/null
}

get_terraform_output_value() {
  local outputs_json="$1"
  local output_name="$2"

  echo "$outputs_json" | jq -r --arg name "$output_name" '.[$name].value'
}

# -----------------------------------------------------------------------------
# Value validation helpers
# -----------------------------------------------------------------------------

require_value_in_list() {
  local value="$1"
  local allowed_values="$2"
  local description="$3"

  for allowed in $allowed_values; do
    if [[ "$value" == "$allowed" ]]; then
      return 0
    fi
  done

  fail "Invalid ${description}: ${value}. Expected one of: ${allowed_values}"
}