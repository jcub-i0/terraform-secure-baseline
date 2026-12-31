#!/usr/bin/env bash
set -euo pipefail

# Standalone Plan supplies the environment setting. Apply and Destroy supply
# their dispatch choice. Only Backup and Restore Testing inherit profile defaults.
: "${RESTORE_VALIDATION_ENABLED:?Set RESTORE_VALIDATION_ENABLED to true or false}"
terraform_inputs=()
for name in BACKUP_ENABLED RESTORE_TESTING_ENABLED RESTORE_VALIDATION_ENABLED; do
  value="${!name:-}"
  [[ -n "$value" ]] || continue
  if [[ ! "$value" =~ ^(true|false)$ ]]; then
    echo "::error::${name} must be exactly true or false when set."
    exit 1
  fi
  terraform_inputs+=("TF_VAR_${name,,}=${value}")
done

# Bind enabled SQL validation to its inputs without putting the secret ARN
# in job outputs or saved-plan metadata. Never retrieve the credential here.
validation_inputs_sha256=""
if [[ "$RESTORE_VALIDATION_ENABLED" == true ]]; then
  : "${RESTORE_VALIDATION_SECRET_ARN:?Configure RESTORE_VALIDATION_SECRET_ARN for SQL restore validation}"
  if [[ "$RESTORE_VALIDATION_SECRET_ARN" == *$'\n'* || "$RESTORE_VALIDATION_SECRET_ARN" == *$'\r'* ]]; then
    echo "::error::RESTORE_VALIDATION_SECRET_ARN must be a single line."
    exit 1
  fi
  if [[ ! "${RDS_CA_SHA256:-}" =~ ^[a-f0-9]{64}$ ]]; then
    echo "::error::Set RDS_CA_SHA256 to the reviewed lowercase SHA-256 of the regional RDS CA bundle."
    exit 1
  fi
  validation_inputs_sha256="$(printf '%s\0%s' "$RESTORE_VALIDATION_SECRET_ARN" "$RDS_CA_SHA256" | sha256sum | cut -d' ' -f1)"
fi

context="$(jq -cn \
  --argjson backup_enabled "${BACKUP_ENABLED:-null}" \
  --argjson restore_testing_enabled "${RESTORE_TESTING_ENABLED:-null}" \
  --argjson restore_validation_enabled "$RESTORE_VALIDATION_ENABLED" \
  --arg validation_inputs_sha256 "$validation_inputs_sha256" \
  '{backup_enabled: $backup_enabled, restore_testing_enabled: $restore_testing_enabled,
    restore_validation_enabled: $restore_validation_enabled, validation_inputs_sha256: $validation_inputs_sha256}')"

if [[ -v EXPECTED_RECOVERY_CONTEXT && "$EXPECTED_RECOVERY_CONTEXT" != "$context" ]]; then
  echo "::error::Backup or restore settings differ from Destroy preflight. Review the deployment inputs before continuing."
  exit 1
fi

if [[ "$RESTORE_VALIDATION_ENABLED" == true ]]; then
  [[ "$AWS_REGION" =~ ^[a-z0-9-]+$ ]] || exit 2
  ca_file="${RUNNER_TEMP}/rds-ca-bundle.pem"
  curl --fail --silent --show-error --location \
    "https://truststore.pki.rds.amazonaws.com/${AWS_REGION}/${AWS_REGION}-bundle.pem" \
    --output "$ca_file"
  if ! echo "$RDS_CA_SHA256  $ca_file" | sha256sum --check --status; then
    echo "::error::Regional RDS CA bundle does not match RDS_CA_SHA256."
    exit 1
  fi
  python3 modules/restore_validation/prepare.py --rds-ca-bundle "$ca_file"
  terraform_inputs+=("TF_VAR_restore_validation_secret_arn=${RESTORE_VALIDATION_SECRET_ARN}")
fi

printf '%s\n' "${terraform_inputs[@]}" >> "$GITHUB_ENV"
printf 'context=%s\n' "$context" >> "$GITHUB_OUTPUT"
