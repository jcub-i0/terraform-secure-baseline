#!/usr/bin/env bash
set -euo pipefail

export AWS_PAGER=""

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

usage() {
  cat <<'USAGE'
This script requires GitHub OIDC and the GitHub Apply role to be enabled.
It reconciles workload key permissions in the GitHub Plan and Apply policies.

Usage:
  reconcile-workload-account.sh <dev|staging|prod> [options]

Backend initialization requirements:
  Export TF_VAR_tf_state_bucket_cmk_arn with the state CMK ARN for
  the selected workload account. The script initializes both backends
  with this key in every mode. Regenerate and review saved plans after
  a backend configuration change.

  Terraform variable files, --var and --var-file cannot supply
  backend configuration during initialization.

Terraform input requirements:
  This script uses Terraform's normal input-loading behavior for
  bootstrap/<env>/account.

  Inputs may be supplied through:
    terraform.tfvars or terraform.tfvars.json
    *.auto.tfvars or *.auto.tfvars.json
    exported TF_VAR_* environment variables
    Terraform variable defaults
    --var or --var-file options accepted by this script

  Relative --var-file paths are resolved from bootstrap/<env>/account.

  The resolved account-stack configuration must include:
    cloud_name
    environment
    primary_region
    enable_github_oidc = true
    owner_github
    owner_id_github
    repo_github
    repo_id_github
    tf_state_bucket_arn
    tf_state_bucket_cmk_arn
    enable_apply_role_github = true
    environment_apply_github

  The resolved environment and environment_apply_github values must match
  the target passed to this script. AWS_REGION must be set to the workload
  service region; Terraform backend region is resolved independently from
  the workload/account backend files.

  In Actions, the resolved owner/repo and both IDs must match the runner.
  Locally, set EXPECTED_GITHUB_REPOSITORY, EXPECTED_GITHUB_REPOSITORY_OWNER_ID
  and EXPECTED_GITHUB_REPOSITORY_ID for independent checks against the plan.

  See bootstrap/<env>/account/terraform.tfvars.example for the complete
  account-stack configuration.

  The script automatically resolves and overrides:
    lambda_cmk_arn
    secrets_manager_cmk_arn

Options:
  --workload-state <deployed|destroyed>
                        Default: deployed. Cleanup requires EXPECTED_ACCOUNT_ID
                        and verified empty workload state. Keep the saved plan
                        and its .workload.json file together. Cleanup forbids
                        --skip-validation and unattended fresh applies.
  --apply               Apply the generated Terraform plan.
                        Without this option, the script is plan-only.
  --plan-file <path>    Save the generated Terraform plan at this path.
                        The plan is retained after the script exits.
  --apply-plan <path>   Apply an existing saved Terraform plan.
                        Implies --apply and does not generate a new plan.
  --auto-approve        Skip the interactive confirmation before apply.
                        Requires --apply or --apply-plan.
  --skip-validation     Skip strict bootstrap validation after apply.
  --var <name=value>    Pass an explicit Terraform variable.
                        May be specified more than once.
  --var-file <path>     Pass an additional Terraform variable file.
                        May be specified more than once.
  -h, --help            Show this help message.

Examples:
  # Required for all examples below.
  export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"

  # Use terraform.tfvars, *.auto.tfvars, TF_VAR_* values, and defaults.
  AWS_PROFILE=dev \
  AWS_REGION="<WORKLOAD-SERVICE-REGION>" \
  EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
  ./scripts/bootstrap/reconcile-workload-account.sh dev

  # Generate and apply a plan using an explicit variable file.
  AWS_PROFILE=dev \
  AWS_REGION="<WORKLOAD-SERVICE-REGION>" \
  EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
  ./scripts/bootstrap/reconcile-workload-account.sh dev \
    --var-file=terraform.tfvars \
    --apply

  # Save a plan for later review and application.
  AWS_PROFILE=dev \
  AWS_REGION="<WORKLOAD-SERVICE-REGION>" \
  EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
  ./scripts/bootstrap/reconcile-workload-account.sh dev \
    --plan-file=/tmp/dev-account-reconciliation.tfplan

  # Apply an existing reviewed plan.
  AWS_PROFILE=dev \
  AWS_REGION="<WORKLOAD-SERVICE-REGION>" \
  EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
  ./scripts/bootstrap/reconcile-workload-account.sh dev \
    --apply-plan=/tmp/dev-account-reconciliation.tfplan

  # Pass an individual variable explicitly.
  AWS_PROFILE=dev \
  AWS_REGION="<WORKLOAD-SERVICE-REGION>" \
  EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
  ./scripts/bootstrap/reconcile-workload-account.sh dev \
    --var='branches_apply_github=["main"]'
USAGE
}

get_plan_variable() {
  local plan_json="$1"
  local variable_name="$2"
  local variable_value

  if ! jq -e \
    --arg variable_name "$variable_name" \
    '((.variables | type) == "object") and (.variables | has($variable_name))' \
    "$plan_json" >/dev/null; then
    fail "Resolved Terraform plan does not contain variable '${variable_name}'"
  fi

  if jq -e \
    --arg variable_name "$variable_name" \
    '.variables[$variable_name].value == null' \
    "$plan_json" >/dev/null; then
    fail "Resolved Terraform variable '${variable_name}' is null"
  fi

  variable_value="$(
    jq -r \
      --arg variable_name "$variable_name" \
      '.variables[$variable_name].value |
        if type == "string" then . else tojson end' \
      "$plan_json"
  )"

  require_non_empty \
    "$variable_value" \
    "resolved Terraform variable '${variable_name}'"

  printf '%s\n' "$variable_value"
}

check_github_plan_value() {
  local field="$1" planned="$2" runner="$3" expected="${4:-$3}"

  # Explicit expectations cannot replace the runner's identity in Actions.
  if [[ "${GITHUB_ACTIONS:-false}" == true && "$planned" != "$runner" ]]; then
    fail "Planned GitHub ${field} does not match the Actions runner identity"
  fi
  if [[ -n "$expected" && "$planned" != "$expected" ]]; then
    fail "Planned GitHub ${field} does not match the expected value"
  fi
}

validate_kms_arn() {
  local kms_arn="$1"
  local description="$2"

  if [[ ! "$kms_arn" =~ ^arn:([^:]+):kms:([^:]+):([0-9]{12}):key/(.+)$ ]]; then
    fail "${description} is not a valid KMS key ARN: ${kms_arn}"
  fi

  local arn_region="${BASH_REMATCH[2]}"
  local arn_account_id="${BASH_REMATCH[3]}"

  if [[ "$arn_region" != "$AWS_REGION" ]]; then
    fail \
      "${description} region mismatch. Expected ${AWS_REGION}, got ${arn_region}"
  fi

  if [[ "$arn_account_id" != "$ACTIVE_ACCOUNT_ID" ]]; then
    fail \
      "${description} account mismatch. Expected ${ACTIVE_ACCOUNT_ID}, got ${arn_account_id}"
  fi

  local key_state
  local key_manager

  key_state="$(
    aws kms describe-key \
      "${AWS_ARGS[@]}" \
      --key-id "$kms_arn" \
      --query 'KeyMetadata.KeyState' \
      --output text
  )"

  key_manager="$(
    aws kms describe-key \
      "${AWS_ARGS[@]}" \
      --key-id "$kms_arn" \
      --query 'KeyMetadata.KeyManager' \
      --output text
  )"

  if [[ "$key_state" != "Enabled" ]]; then
    fail "${description} is not enabled. Current state: ${key_state}"
  fi

  if [[ "$key_manager" != "CUSTOMER" ]]; then
    fail \
      "${description} is not customer-managed. Key manager: ${key_manager}"
  fi

  success "${description} is a valid, enabled customer-managed KMS key"
}

check_cleanup_state_backend() {
  local file="$1"

  require_file "$file"
  [[ "$(get_backend_string_value "$file" bucket)" == "$STATE_BUCKET" &&
     "$(get_backend_string_value "$file" region)" == "$STATE_REGION" &&
     "$(get_backend_string_value "$file" key)" == "bootstrap/backend.tfstate" ]] ||
    fail "Unexpected state-stack bucket, Region or key in $file"
}

state_version() {
  aws s3api head-object --region "$STATE_REGION" \
    --expected-bucket-owner "$ACTIVE_ACCOUNT_ID" \
    --bucket "$STATE_BUCKET" --key "$1" --output json |
    jq -ers --arg key "$BACKEND_CMK_ARN" '
      select(length == 1) | .[0] |
      select(.ServerSideEncryption == "aws:kms" and .SSEKMSKeyId == $key)
      | .VersionId | strings | select(length > 0 and . != "null")
    '
}

verify_destroyed_workload() {
  local dir current workspace

  for dir in "$ENV_DIR" "$ACCOUNT_DIR"; do
    workspace=$(terraform -chdir="$dir" workspace show) ||
      fail "Cannot read workspace in $dir"
    [[ "$workspace" == default ]] ||
      fail "Expected the default workspace in $dir"
  done

  terraform -chdir="$ENV_DIR" state pull |
    jq -es '
      length == 1 and (.[0] |
        .version == 4 and
        (.lineage | type == "string" and length > 0) and
        (.resources | type == "array" and all(.[]; .mode == "data")) and
        (.outputs | type == "object" and
          ((has("lambda_cmk_arn") or has("secrets_manager_cmk_arn")) | not))
      )
    ' >/dev/null || fail "Cannot confirm workload teardown"

  current=$(state_version "$WORKLOAD_KEY") ||
    fail "Cannot verify workload state version"

  [[ "$current" == "$WORKLOAD_VERSION" ]] ||
    fail "Workload state changed. Discard the plan."
}

validate_cleanup_plan() {
  jq -e --arg key "$BACKEND_CMK_ARN" \
    --arg prefix "arn:$PARTITION:kms:$AWS_REGION:$ACTIVE_ACCOUNT_ID:key/" '
    def list:
      if type == "array" then . else [.] end;

    def workload:
      .Sid == "LambdaKmsDecrypt" or
      .Sid == "SecretsManagerKmsDecrypt";

    def normalized:
      .Statement |= (
        map(
          .Action |= (list | sort) |
          .Resource |= (list | sort)
        ) |
        sort_by(.Sid)
      );

    def safe_policy:
      .change as $c |
      ($c.before.policy | fromjson | normalized) as $old |
      ($c.after.policy | fromjson | normalized) as $new |

      ($c.actions == ["update"] or $c.actions == ["no-op"]) and
      (($c.before | del(.policy)) == ($c.after | del(.policy))) and
      ([$c.after_unknown | .. | select(. == true)] == []) and

      all($old.Statement[] | select(workload);
        .Effect == "Allow" and
        .Action == ["kms:Decrypt","kms:DescribeKey"] and
        (.Resource | length) == 1 and
        .Resource[0] != $key and
        (.Resource[0] |
          startswith($prefix) and (test("[*?]") | not))
      ) and

      any($new.Statement[];
        .Sid == "TerraformStateBucketKmsAccess" and
        .Effect == "Allow" and
        .Resource == [$key]
      ) and

      ($old | .Statement |= map(select(workload | not))) == $new;

    [
      "module.platform_github_iam[0].aws_iam_policy.github_plan",
      "module.platform_github_iam[0].aws_iam_policy.github_apply[0]"
    ] as $allowed |

    def target:
      .address as $a | ($allowed | index($a)) != null;

    .complete == true and
    .errored == false and

    (.variables.lambda_cmk_arn == {"value":null}) and
    (.variables.secrets_manager_cmk_arn == {"value":null}) and

    ((.deferred_changes // []) == []) and
    ((.action_invocations // []) == []) and

    all(.resource_drift[]?; .mode == "data") and
    all(.output_changes[]?; .actions == ["no-op"]) and

    ([.resource_changes[] | select(target) | .address] | sort)
      == ($allowed | sort) and

    all(.resource_changes[];
      .previous_address == null and
      .change.importing == null and

      (if target then
         safe_policy
       elif .mode == "data" then
         .change.actions == ["read"] or
         .change.actions == ["no-op"]
       else
         .change.actions == ["no-op"]
       end)
    )
  ' "$PLAN_JSON" >/dev/null ||
    fail "Plan exceeds the permitted workload CMK cleanup"
}

cleanup_context() {
  local digest

  digest=$(sha256sum < "$PLAN_FILE") ||
    fail "Cannot hash the account plan"

  jq -cnS \
    --arg env "$TARGET" \
    --arg account "$ACTIVE_ACCOUNT_ID" \
    --arg bucket "$STATE_BUCKET" \
    --arg key "$WORKLOAD_KEY" \
    --arg version "$WORKLOAD_VERSION" \
    --arg sha "${digest%% *}" '
      {
        workload_state: "destroyed",
        environment: $env,
        account: $account,
        bucket: $bucket,
        key: $key,
        version_id: $version,
        plan_sha256: $sha
      }
    '
}

TARGET="${1:-}"

if [[ -z "$TARGET" ]]; then
  usage
  exit 1
fi

case "$TARGET" in
  -h|--help)
    usage
    exit 0
    ;;
esac

require_env_name "$TARGET"
shift

WORKLOAD_STATE=deployed
APPLY=false
AUTO_APPROVE=false
SKIP_VALIDATION=false
PLAN_OUTPUT_PATH=""
APPLY_PLAN_PATH=""
TERRAFORM_INPUT_ARGS=()
VAR_FILE_PATHS=()

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --workload-state)
      [[ $# -ge 2 ]] || fail "--workload-state requires deployed or destroyed"
      WORKLOAD_STATE="$2"
      shift 2
      ;;
    --workload-state=*)
      WORKLOAD_STATE="${1#*=}"
      shift
      ;;
    --apply)
      APPLY=true
      shift
      ;;
    --plan-file)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        fail "$1 requires a path"
      fi

      PLAN_OUTPUT_PATH="$2"
      shift 2
      ;;
    --plan-file=*)
      PLAN_OUTPUT_PATH="${1#*=}"

      if [[ -z "$PLAN_OUTPUT_PATH" ]]; then
        fail "--plan-file requires a non-empty path"
      fi

      shift
      ;;
    --apply-plan)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        fail "$1 requires a path"
      fi

      APPLY_PLAN_PATH="$2"
      APPLY=true
      shift 2
      ;;
    --apply-plan=*)
      APPLY_PLAN_PATH="${1#*=}"

      if [[ -z "$APPLY_PLAN_PATH" ]]; then
        fail "--apply-plan requires a non-empty path"
      fi

      APPLY=true
      shift
      ;;
    --auto-approve)
      AUTO_APPROVE=true
      shift
      ;;
    --skip-validation)
      SKIP_VALIDATION=true
      shift
      ;;
    --var|-var)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        fail "$1 requires a name=value argument"
      fi

      TERRAFORM_INPUT_ARGS+=("-var=$2")
      shift 2
      ;;
    --var=*|-var=*)
      variable_assignment="${1#*=}"

      if [[ -z "$variable_assignment" ]]; then
        fail "${1%%=*} requires a non-empty name=value argument"
      fi

      TERRAFORM_INPUT_ARGS+=("-var=${variable_assignment}")
      shift
      ;;
    --var-file|-var-file)
      if [[ "$#" -lt 2 || -z "${2:-}" ]]; then
        fail "$1 requires a path"
      fi

      VAR_FILE_PATHS+=("$2")
      TERRAFORM_INPUT_ARGS+=("-var-file=$2")
      shift 2
      ;;
    --var-file=*|-var-file=*)
      var_file_path="${1#*=}"

      if [[ -z "$var_file_path" ]]; then
        fail "${1%%=*} requires a non-empty path"
      fi

      VAR_FILE_PATHS+=("$var_file_path")
      TERRAFORM_INPUT_ARGS+=("-var-file=${var_file_path}")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage
      fail "Unknown option: $1"
      ;;
  esac
done

if [[ "$AUTO_APPROVE" == "true" && "$APPLY" != "true" ]]; then
  fail "--auto-approve requires --apply or --apply-plan"
fi

if [[ -n "$APPLY_PLAN_PATH" && -n "$PLAN_OUTPUT_PATH" ]]; then
  fail "--apply-plan cannot be combined with --plan-file"
fi

if [[ -n "$APPLY_PLAN_PATH" && "${#TERRAFORM_INPUT_ARGS[@]}" -gt 0 ]]; then
  fail "--apply-plan cannot be combined with --var or --var-file"
fi

case "$WORKLOAD_STATE" in
  deployed) ;;
  destroyed)
    require_command sha256sum
    umask 077
    require_non_empty "${EXPECTED_ACCOUNT_ID:-}" "EXPECTED_ACCOUNT_ID"
    [[ "${TF_WORKSPACE:-default}" == default ]] || fail "Use the default workspace"
    [[ "$SKIP_VALIDATION" == false ]] || fail "Cleanup requires strict validation"

    if [[ "$AUTO_APPROVE" == true && -z "$APPLY_PLAN_PATH" ]]; then
      fail "Noninteractive cleanup requires a reviewed saved plan"
    fi
    ;;
  *) fail "Expected --workload-state deployed or destroyed" ;;
esac

info "Expected workload state: $WORKLOAD_STATE"

section "Workload account reconciliation: ${TARGET}"

section "Checking prerequisites and Terraform roots"

for command_name in terraform aws git sed jq mktemp rm mkdir dirname; do
  require_command "$command_name"
done

REPO_ROOT="$(get_repo_root "$SCRIPT_DIR")" ||
  fail "Unable to resolve repository root"

ENV_DIR="$(get_environment_dir "$REPO_ROOT" "$TARGET")"
ACCOUNT_DIR="$(get_bootstrap_account_dir "$REPO_ROOT" "$TARGET")"
VALIDATION_SCRIPT="${REPO_ROOT}/scripts/validation/validate-bootstrap.sh"

ENV_BACKEND="${ENV_DIR}/backend.tf"
ACCOUNT_BACKEND="${ACCOUNT_DIR}/backend.tf"

require_directory "$ENV_DIR"
success "Workload environment directory exists: ${ENV_DIR}"

require_directory "$ACCOUNT_DIR"
success "Bootstrap account directory exists: ${ACCOUNT_DIR}"

require_file "$ENV_BACKEND"
success "Workload backend file exists: ${ENV_BACKEND}"

require_file "$ACCOUNT_BACKEND"
success "Bootstrap account backend file exists: ${ACCOUNT_BACKEND}"

require_executable_file "$VALIDATION_SCRIPT"
success "Bootstrap validation script is available: ${VALIDATION_SCRIPT}"

for var_file_path in "${VAR_FILE_PATHS[@]}"; do
  resolved_var_file_path="$var_file_path"

  if [[ "$resolved_var_file_path" != /* ]]; then
    resolved_var_file_path="${ACCOUNT_DIR}/${resolved_var_file_path}"
  fi

  require_file "$resolved_var_file_path"
  success "Terraform variable file exists: ${resolved_var_file_path}"
done

ENV_BACKEND_REGION="$(
  get_backend_string_value \
    "$ENV_BACKEND" \
    region
)"

ACCOUNT_BACKEND_REGION="$(
  get_backend_string_value \
    "$ACCOUNT_BACKEND" \
    region
)"

require_non_empty \
  "$ENV_BACKEND_REGION" \
  "workload backend region"

require_non_empty \
  "$ACCOUNT_BACKEND_REGION" \
  "bootstrap account backend region"

if [[ "$ENV_BACKEND_REGION" != "$ACCOUNT_BACKEND_REGION" ]]; then
  fail \
    "Backend region mismatch. Workload: ${ENV_BACKEND_REGION}; account: ${ACCOUNT_BACKEND_REGION}"
fi

success \
  "Workload and account backends use the same state region: ${ENV_BACKEND_REGION}"

STATE_REGION="$ENV_BACKEND_REGION"

BACKEND_CMK_ARN="${TF_VAR_tf_state_bucket_cmk_arn:-}"

require_non_empty \
  "$BACKEND_CMK_ARN" \
  "TF_VAR_tf_state_bucket_cmk_arn"

[[ -n "${AWS_REGION:-}" ]] ||
  fail "AWS_REGION must be explicitly set to the workload service region for account reconciliation."

export AWS_REGION
export AWS_DEFAULT_REGION="$AWS_REGION"

AWS_PROFILE="${AWS_PROFILE:-}"
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:-}"

AWS_ARGS=(--region "$AWS_REGION")

if [[ -n "$AWS_PROFILE" ]]; then
  AWS_ARGS+=(--profile "$AWS_PROFILE")
fi

EXECUTION_MODE="plan-only"

if [[ -n "$APPLY_PLAN_PATH" ]]; then
  EXECUTION_MODE="apply-saved-plan"
elif [[ "$APPLY" == "true" ]]; then
  EXECUTION_MODE="apply"
fi

info "Repository root: ${REPO_ROOT}"
info "Target environment: ${TARGET}"
info "Workload stack: ${ENV_DIR}"
info "Bootstrap account stack: ${ACCOUNT_DIR}"
info "AWS service region: ${AWS_REGION}"
info "State backend region: ${STATE_REGION}"
info "AWS profile: ${AWS_PROFILE:-default credential chain}"
info "Execution mode: ${EXECUTION_MODE}"

section "Checking AWS caller identity"

ACTIVE_ACCOUNT_ID="$(get_aws_account_id "$AWS_PROFILE" "$AWS_REGION")"
CALLER_ARN="$(get_aws_caller_arn "$AWS_PROFILE" "$AWS_REGION")"

require_non_empty "$ACTIVE_ACCOUNT_ID" "AWS account ID"
require_non_empty "$CALLER_ARN" "AWS caller ARN"

success "AWS credentials are valid"
info "AWS account ID: ${ACTIVE_ACCOUNT_ID}"
info "AWS caller ARN: ${CALLER_ARN}"

if [[ -n "$EXPECTED_ACCOUNT_ID" ]]; then
  if [[ "$ACTIVE_ACCOUNT_ID" != "$EXPECTED_ACCOUNT_ID" ]]; then
    fail \
      "AWS account mismatch. Expected ${EXPECTED_ACCOUNT_ID}, got ${ACTIVE_ACCOUNT_ID}"
  fi

  success "AWS account matches EXPECTED_ACCOUNT_ID: ${EXPECTED_ACCOUNT_ID}"
else
  warn \
    "EXPECTED_ACCOUNT_ID is not set. The active account will still be checked against both CMK ARNs."
fi

if [[ "$WORKLOAD_STATE" == destroyed ]]; then
  [[ "$BACKEND_CMK_ARN" =~ ^arn:([^:]+):kms:([^:]+):([0-9]{12}):key/.+$ ]] ||
    fail "Expected a full state key ARN"

  PARTITION="${BASH_REMATCH[1]}"

  [[ "${BASH_REMATCH[2]}" == "$STATE_REGION" &&
     "${BASH_REMATCH[3]}" == "$ACTIVE_ACCOUNT_ID" ]] ||
    fail "State key account or Region mismatch"

  STATE_BUCKET=$(get_backend_string_value "$ENV_BACKEND" bucket)
  WORKLOAD_KEY=$(get_backend_string_value "$ENV_BACKEND" key)
  ACCOUNT_KEY=$(get_backend_string_value "$ACCOUNT_BACKEND" key)

  require_non_empty "$STATE_BUCKET" "workload state bucket"

  # The bucket now identifies the environment. Local cloud_name may only be
  # available from the resolved Terraform plan, so check it again below.
  [[ "$STATE_BUCKET" == ?*"-${TARGET}-state" &&
     "$STATE_BUCKET" == "$(get_backend_string_value "$ACCOUNT_BACKEND" bucket)" &&
     "$WORKLOAD_KEY" == "foundation.tfstate" &&
     "$ACCOUNT_KEY" == "bootstrap/account.tfstate" ]] ||
    fail "Unexpected workload or account backend"

  if [[ -n "${CLOUD_NAME:-}" && "$STATE_BUCKET" != "${CLOUD_NAME}-${TARGET}-state" ]]; then
    fail "State bucket does not match CLOUD_NAME and the target environment"
  fi

  # Actions materializes the active state backend only in the Apply job.
  STATE_DIR="${REPO_ROOT}/bootstrap/${TARGET}/state"
  check_cleanup_state_backend "$STATE_DIR/backend.tf.migrated.example"
  if [[ "$APPLY" == true || -f "$STATE_DIR/backend.tf" ]]; then
    check_cleanup_state_backend "$STATE_DIR/backend.tf"
  fi

  WORKLOAD_VERSION=$(state_version "$WORKLOAD_KEY") ||
    fail "Cannot verify existing workload state"

  state_version "$ACCOUNT_KEY" >/dev/null ||
    fail "Cannot verify existing account state"
fi

section "Initializing Terraform roots"

info "Initializing workload Terraform root"

if ! terraform -chdir="$ENV_DIR" init \
  -backend-config="kms_key_id=$BACKEND_CMK_ARN" \
  -input=false \
  -no-color; then
  fail "Unable to initialize workload Terraform root: ${ENV_DIR}"
fi

success "Workload Terraform root initialized"

info "Initializing bootstrap account Terraform root"

if ! terraform -chdir="$ACCOUNT_DIR" init \
  -backend-config="kms_key_id=$BACKEND_CMK_ARN" \
  -input=false \
  -no-color; then
  fail "Unable to initialize bootstrap account Terraform root: ${ACCOUNT_DIR}"
fi

success "Bootstrap account Terraform root initialized"

if [[ "$WORKLOAD_STATE" == destroyed ]]; then
  verify_destroyed_workload

  LAMBDA_CMK_ARN="<removed>"
  SECRETS_MANAGER_CMK_ARN="<removed>"
else
  section "Resolving workload-created CMK outputs"

  LAMBDA_CMK_ARN=$(
    get_required_terraform_output "$ENV_DIR" lambda_cmk_arn
  )

  SECRETS_MANAGER_CMK_ARN=$(
    get_required_terraform_output "$ENV_DIR" secrets_manager_cmk_arn
  )

  validate_kms_arn "$LAMBDA_CMK_ARN" "Lambda CMK"
  validate_kms_arn "$SECRETS_MANAGER_CMK_ARN" "Secrets Manager CMK"
fi

TEMP_DIR="$(mktemp -d)"
PLAN_JSON="${TEMP_DIR}/${TARGET}-account-reconciliation.json"

cleanup() {
  rm -rf "$TEMP_DIR"
}

trap cleanup EXIT

if [[ -n "$APPLY_PLAN_PATH" ]]; then
  if [[ "$APPLY_PLAN_PATH" != /* ]]; then
    APPLY_PLAN_PATH="${PWD}/${APPLY_PLAN_PATH}"
  fi

  PLAN_FILE="$APPLY_PLAN_PATH"
  require_file "$PLAN_FILE"
  success "Using existing saved Terraform plan: ${PLAN_FILE}"
else
  if [[ -n "$PLAN_OUTPUT_PATH" ]]; then
    if [[ "$PLAN_OUTPUT_PATH" != /* ]]; then
      PLAN_OUTPUT_PATH="${PWD}/${PLAN_OUTPUT_PATH}"
    fi

    mkdir -p "$(dirname "$PLAN_OUTPUT_PATH")"
    PLAN_FILE="$PLAN_OUTPUT_PATH"
  else
    PLAN_FILE="${TEMP_DIR}/${TARGET}-account-reconciliation.tfplan"
  fi

  section "Generating bootstrap account reconciliation plan"

  if [[ "$WORKLOAD_STATE" == destroyed ]]; then
    printf '%s\n' \
      '{"lambda_cmk_arn":null,"secrets_manager_cmk_arn":null}' \
      > "$TEMP_DIR/cleanup.tfvars.json"

    TERRAFORM_INPUT_ARGS+=("-var-file=$TEMP_DIR/cleanup.tfvars.json")
  else
    TERRAFORM_INPUT_ARGS+=(
      "-var=lambda_cmk_arn=$LAMBDA_CMK_ARN"
      "-var=secrets_manager_cmk_arn=$SECRETS_MANAGER_CMK_ARN"
    )
  fi

  terraform -chdir="$ACCOUNT_DIR" plan \
    -input=false \
    -no-color \
    -lock-timeout=5m \
    "${TERRAFORM_INPUT_ARGS[@]}" \
    -out="$PLAN_FILE"

  success "Terraform reconciliation plan generated: ${PLAN_FILE}"
fi

if [[ "$WORKLOAD_STATE" == destroyed ]]; then
  CLEANUP_CONTEXT=$(cleanup_context)
fi

terraform -chdir="$ACCOUNT_DIR" show \
  -json \
  "$PLAN_FILE" > "$PLAN_JSON"

if [[ ! -s "$PLAN_JSON" ]]; then
  fail "Unable to render the saved Terraform plan as JSON"
fi

section "Validating resolved account-stack Terraform inputs"

RESOLVED_CLOUD_NAME="$(
  get_plan_variable \
    "$PLAN_JSON" \
    cloud_name
)"

RESOLVED_ENVIRONMENT="$(
  get_plan_variable \
    "$PLAN_JSON" \
    environment
)"

RESOLVED_PRIMARY_REGION="$(
  get_plan_variable \
    "$PLAN_JSON" \
    primary_region
)"

RESOLVED_ENABLE_GITHUB_OIDC="$(
  get_plan_variable \
    "$PLAN_JSON" \
    enable_github_oidc
)"

RESOLVED_OWNER_GITHUB="$(
  get_plan_variable \
    "$PLAN_JSON" \
    owner_github
)"

RESOLVED_OWNER_ID_GITHUB="$(get_plan_variable "$PLAN_JSON" owner_id_github)"

RESOLVED_REPO_GITHUB="$(
  get_plan_variable \
    "$PLAN_JSON" \
    repo_github
)"

RESOLVED_REPO_ID_GITHUB="$(get_plan_variable "$PLAN_JSON" repo_id_github)"

RESOLVED_TF_STATE_BUCKET_ARN="$(
  get_plan_variable \
    "$PLAN_JSON" \
    tf_state_bucket_arn
)"

RESOLVED_TF_STATE_BUCKET_CMK_ARN="$(
  get_plan_variable \
    "$PLAN_JSON" \
    tf_state_bucket_cmk_arn
)"

RESOLVED_ENABLE_APPLY_ROLE_GITHUB="$(
  get_plan_variable \
    "$PLAN_JSON" \
    enable_apply_role_github
)"

RESOLVED_ENVIRONMENT_APPLY_GITHUB="$(
  get_plan_variable \
    "$PLAN_JSON" \
    environment_apply_github
)"

RESOLVED_PUBLISHER_ENABLED="$(
  get_plan_variable "$PLAN_JSON" enable_image_publisher_role_github
)"

if [[ "$RESOLVED_PUBLISHER_ENABLED" == true ]]; then
  RESOLVED_PUBLISHER_BRANCHES="$(
    get_plan_variable "$PLAN_JSON" branches_image_publisher_github
  )"

  EXPECTED_PUBLISHER_BRANCHES_INPUT="${EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES:-${BRANCHES_IMAGE_PUBLISHER_GITHUB:-}}"

  if [[ -n "$EXPECTED_PUBLISHER_BRANCHES_INPUT" ]]; then
    jq -en \
      --argjson expected "$EXPECTED_PUBLISHER_BRANCHES_INPUT" \
      --argjson planned "$RESOLVED_PUBLISHER_BRANCHES" \
      '($expected | type == "array") and
       (($expected | unique) == ($planned | unique))' >/dev/null ||
      fail "Planned Image Publisher branches do not match the expected branch list"
  fi
elif [[ "${REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE:-false}" == true ]]; then
  fail "The account plan disables the required Image Publisher role"
fi

if [[ "$RESOLVED_ENVIRONMENT" != "$TARGET" ]]; then
  fail \
    "Resolved environment (${RESOLVED_ENVIRONMENT}) must match target (${TARGET})"
fi

if [[ "$RESOLVED_PRIMARY_REGION" != "$AWS_REGION" ]]; then
  fail \
    "Resolved primary_region (${RESOLVED_PRIMARY_REGION}) does not match AWS_REGION (${AWS_REGION})"
fi

if [[ "$RESOLVED_ENABLE_GITHUB_OIDC" != "true" ]]; then
  fail "Resolved enable_github_oidc must be true for account reconciliation"
fi

if [[ "$RESOLVED_ENABLE_APPLY_ROLE_GITHUB" != "true" ]]; then
  fail \
    "Resolved enable_apply_role_github must be true for account reconciliation"
fi

if [[ "$RESOLVED_ENVIRONMENT_APPLY_GITHUB" != "$TARGET" ]]; then
  fail \
    "Resolved environment_apply_github (${RESOLVED_ENVIRONMENT_APPLY_GITHUB}) must match target (${TARGET})"
fi

if [[ "$RESOLVED_TF_STATE_BUCKET_CMK_ARN" != "$BACKEND_CMK_ARN" ]]; then
  fail \
    "Resolved tf_state_bucket_cmk_arn does not match the backend state CMK ARN"
fi

if [[ "$WORKLOAD_STATE" == destroyed ]]; then
  [[ "$STATE_BUCKET" == "${RESOLVED_CLOUD_NAME}-${TARGET}-state" ]] ||
    fail "State bucket does not match the planned cloud name and target environment"
  [[ "$RESOLVED_TF_STATE_BUCKET_ARN" == "arn:$PARTITION:s3:::$STATE_BUCKET" ]] ||
    fail "Account IAM and backend buckets differ"

  validate_cleanup_plan

  if [[ -n "$APPLY_PLAN_PATH" ]]; then
    require_file "$PLAN_FILE.workload.json"

    jq -es \
      --argjson expected "$CLEANUP_CONTEXT" \
      '. == [$expected]' \
      "$PLAN_FILE.workload.json" >/dev/null ||
      fail "Saved cleanup context changed"
  fi
else
  [[ "$(get_plan_variable "$PLAN_JSON" lambda_cmk_arn)" == "$LAMBDA_CMK_ARN" ]] ||
    fail "Plan Lambda CMK differs from workload output"

  [[ "$(get_plan_variable "$PLAN_JSON" secrets_manager_cmk_arn)" == "$SECRETS_MANAGER_CMK_ARN" ]] ||
    fail "Plan Secrets Manager CMK differs from workload output"
fi

RESOLVED_GITHUB_REPOSITORY="${RESOLVED_OWNER_GITHUB}/${RESOLVED_REPO_GITHUB}"

[[ "$RESOLVED_GITHUB_REPOSITORY" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] ||
  fail "Planned GitHub repository must be owner/repo"
[[ "$RESOLVED_OWNER_ID_GITHUB" =~ ^[1-9][0-9]*$ && "$RESOLVED_REPO_ID_GITHUB" =~ ^[1-9][0-9]*$ ]] ||
  fail "Planned GitHub owner and repository IDs must be positive decimal strings"

check_github_plan_value "repository" "$RESOLVED_GITHUB_REPOSITORY" \
  "${GITHUB_REPOSITORY:-}" "${EXPECTED_GITHUB_REPOSITORY:-}"
check_github_plan_value "owner ID" "$RESOLVED_OWNER_ID_GITHUB" \
  "${GITHUB_REPOSITORY_OWNER_ID:-}" "${EXPECTED_GITHUB_REPOSITORY_OWNER_ID:-}"
check_github_plan_value "repository ID" "$RESOLVED_REPO_ID_GITHUB" \
  "${GITHUB_REPOSITORY_ID:-}" "${EXPECTED_GITHUB_REPOSITORY_ID:-}"

if [[ "$WORKLOAD_STATE" == destroyed && -z "$APPLY_PLAN_PATH" ]]; then
  printf '%s\n' "$CLEANUP_CONTEXT" > "$PLAN_FILE.workload.json"
fi

success "Resolved account-stack Terraform inputs passed reconciliation checks"
info "Cloud name: ${RESOLVED_CLOUD_NAME}"
info "Environment: ${RESOLVED_ENVIRONMENT}"
info "Primary region: ${RESOLVED_PRIMARY_REGION}"
info "GitHub repository: ${RESOLVED_GITHUB_REPOSITORY}"
info "GitHub OIDC enabled: ${RESOLVED_ENABLE_GITHUB_OIDC}"
info "GitHub Apply role enabled: ${RESOLVED_ENABLE_APPLY_ROLE_GITHUB}"
info "GitHub Apply environment: ${RESOLVED_ENVIRONMENT_APPLY_GITHUB}"
info "Terraform state bucket ARN: ${RESOLVED_TF_STATE_BUCKET_ARN}"
info "Terraform state bucket CMK ARN: ${RESOLVED_TF_STATE_BUCKET_CMK_ARN}"

cat <<PLAN_NOTICE

Terraform reconciliation plan:

  Target:               ${TARGET}
  AWS account:          ${ACTIVE_ACCOUNT_ID}
  AWS service region:   ${AWS_REGION}
  State backend region: ${STATE_REGION}
  GitHub repository:    ${RESOLVED_GITHUB_REPOSITORY}
  Lambda CMK:           ${LAMBDA_CMK_ARN}
  Secrets Manager CMK:  ${SECRETS_MANAGER_CMK_ARN}

PLAN_NOTICE

terraform -chdir="$ACCOUNT_DIR" show \
  -no-color \
  "$PLAN_FILE"

if [[ "$APPLY" != "true" ]]; then
  section "Reconciliation summary"

  cat <<SUMMARY
Environment:                        ${TARGET}
AWS profile:                        ${AWS_PROFILE:-<default>}
AWS service region:                 ${AWS_REGION}
State backend region:               ${STATE_REGION}
AWS account ID:                     ${ACTIVE_ACCOUNT_ID}
GitHub repository:                  ${RESOLVED_GITHUB_REPOSITORY}
Execution mode:                     plan-only
Lambda CMK ARN:                     ${LAMBDA_CMK_ARN}
Secrets Manager CMK ARN:            ${SECRETS_MANAGER_CMK_ARN}
Plan applied:                       false
Post-apply validation performed:    false
SUMMARY

  cat <<NEXT_STEPS

Plan-only reconciliation completed successfully.

Review the plan above before applying it.
Keep TF_VAR_tf_state_bucket_cmk_arn exported with the same state CMK
ARN used when generating this plan.
NEXT_STEPS

  if [[ -n "$PLAN_OUTPUT_PATH" ]]; then
    cat <<NEXT_STEPS
Apply the exact saved plan with:

  AWS_PROFILE=${AWS_PROFILE:-<profile>} \\
  AWS_REGION=${AWS_REGION} \\
  EXPECTED_ACCOUNT_ID=${ACTIVE_ACCOUNT_ID} \\
  ./scripts/bootstrap/reconcile-workload-account.sh ${TARGET} \\
    --workload-state="${WORKLOAD_STATE}" \\
    --apply-plan="${PLAN_FILE}"

NEXT_STEPS
  else
    cat <<NEXT_STEPS
Rerun with --apply and reuse the same --var and --var-file options, if any:

  AWS_PROFILE=${AWS_PROFILE:-<profile>} \\
  AWS_REGION=${AWS_REGION} \\
  EXPECTED_ACCOUNT_ID=${ACTIVE_ACCOUNT_ID} \\
  ./scripts/bootstrap/reconcile-workload-account.sh ${TARGET} \\
    --workload-state="${WORKLOAD_STATE}" --apply

NEXT_STEPS
  fi

  exit 0
fi

if [[ "$AUTO_APPROVE" != "true" ]]; then
  printf '\nType "apply" to apply this reconciliation plan: '
  read -r confirmation

  if [[ "$confirmation" != "apply" ]]; then
    fail "Reconciliation cancelled"
  fi
fi

section "Applying bootstrap account reconciliation plan"

if [[ "$WORKLOAD_STATE" == destroyed ]]; then
  [[ "$(cleanup_context)" == "$CLEANUP_CONTEXT" ]] ||
    fail "Account plan changed after review"

  verify_destroyed_workload
fi

terraform -chdir="$ACCOUNT_DIR" apply \
  -input=false \
  -no-color \
  "$PLAN_FILE"

success "Bootstrap account stack reconciliation applied"

VALIDATION_PERFORMED=true

if [[ "$SKIP_VALIDATION" == "true" ]]; then
  VALIDATION_PERFORMED=false
  warn "Post-apply bootstrap validation was skipped"
else
  section "Running strict workload bootstrap validation"

  VALIDATION_ENV=(
    "AWS_REGION=${AWS_REGION}"
    "EXPECTED_ACCOUNT_ID=${EXPECTED_ACCOUNT_ID}"
    "EXPECTED_GITHUB_REPOSITORY=${RESOLVED_GITHUB_REPOSITORY}"
    "EXPECTED_GITHUB_REPOSITORY_OWNER_ID=${RESOLVED_OWNER_ID_GITHUB}"
    "EXPECTED_GITHUB_REPOSITORY_ID=${RESOLVED_REPO_ID_GITHUB}"
    "REQUIRE_STATE_STACK_REMOTE=true"
    "STRICT_WORKLOAD_CMK_POLICY_CHECKS=true"
    "EXPECTED_WORKLOAD_STATE=${WORKLOAD_STATE}"
  )

  if [[ "$RESOLVED_PUBLISHER_ENABLED" == true ]]; then
    VALIDATION_ENV+=(
      "REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true"
      "EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES=${RESOLVED_PUBLISHER_BRANCHES}"
    )
  fi

  if [[ "$WORKLOAD_STATE" == destroyed ]]; then
    VALIDATION_ENV+=(
      "CLOUD_NAME=${RESOLVED_CLOUD_NAME}"
      "REQUIRE_BOOTSTRAP_GITHUB_OIDC=true"
      "REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE=true"
    )
  fi

  if [[ -n "$AWS_PROFILE" ]]; then
    VALIDATION_ENV+=("AWS_PROFILE=${AWS_PROFILE}")
  fi

  env \
    -u AWS_PROFILE \
    "${VALIDATION_ENV[@]}" \
    "$VALIDATION_SCRIPT" \
    "$TARGET"

  success "Strict workload bootstrap validation passed"
fi

section "Reconciliation summary"

cat <<SUMMARY
Environment:                         ${TARGET}
AWS profile:                         ${AWS_PROFILE:-<default>}
AWS service region:                  ${AWS_REGION}
State backend region:                ${STATE_REGION}
AWS account ID:                      ${ACTIVE_ACCOUNT_ID}
GitHub repository:                   ${RESOLVED_GITHUB_REPOSITORY}
Execution mode:                      ${EXECUTION_MODE}
Lambda CMK ARN:                      ${LAMBDA_CMK_ARN}
Secrets Manager CMK ARN:             ${SECRETS_MANAGER_CMK_ARN}
Plan applied:                        true
Post-apply validation performed:     ${VALIDATION_PERFORMED}
SUMMARY

section "Reconciliation result"

success "Workload account reconciliation completed: ${TARGET}"
