#!/usr/bin/env bash
set -euo pipefail

# Run from the checkout root in each Apply or Destroy planning job.
# An absent override leaves the choice to Terraform's deployment profile.
for name in BACKUP_ENABLED RESTORE_TESTING_ENABLED; do
  value="${!name:-}"
  [[ -n "$value" ]] || continue
  if [[ ! "$value" =~ ^(true|false)$ ]]; then
    echo "::error::${name} must be exactly true or false when set."
    exit 1
  fi
  printf 'TF_VAR_%s=%s\n' "${name,,}" "$value" >> "$GITHUB_ENV"
done

if [[ ! "${TF_VAR_restore_validation_enabled:-}" =~ ^(true|false)$ ]]; then
  echo "::error::restore_validation_enabled must be exactly true or false."
  exit 1
fi

# Bind enabled SQL validation to its inputs without putting the secret ARN
# in job outputs or saved-plan metadata. Never retrieve the credential here.
validation_inputs_sha256=""
if [[ "$TF_VAR_restore_validation_enabled" == true ]]; then
  : "${TF_VAR_restore_validation_secret_arn:?Configure RESTORE_VALIDATION_SECRET_ARN for SQL restore validation}"
  if [[ ! "${RDS_CA_SHA256:-}" =~ ^[a-f0-9]{64}$ ]]; then
    echo "::error::Set RDS_CA_SHA256 to the reviewed lowercase SHA-256 of the regional RDS CA bundle."
    exit 1
  fi
  validation_inputs_sha256="$(printf '%s\0%s' "$TF_VAR_restore_validation_secret_arn" "$RDS_CA_SHA256" | sha256sum | cut -d' ' -f1)"
fi

context="$(jq -cn \
  --argjson backup_enabled "${BACKUP_ENABLED:-null}" \
  --argjson restore_testing_enabled "${RESTORE_TESTING_ENABLED:-null}" \
  --argjson restore_validation_enabled "$TF_VAR_restore_validation_enabled" \
  --arg validation_inputs_sha256 "$validation_inputs_sha256" \
  '{backup_enabled: $backup_enabled, restore_testing_enabled: $restore_testing_enabled,
    restore_validation_enabled: $restore_validation_enabled, validation_inputs_sha256: $validation_inputs_sha256}')"

if [[ -v EXPECTED_RECOVERY_CONTEXT && "$EXPECTED_RECOVERY_CONTEXT" != "$context" ]]; then
  echo "::error::Backup or restore settings differ from Destroy preflight. Review the deployment inputs before continuing."
  exit 1
fi

if [[ "$TF_VAR_restore_validation_enabled" == true ]]; then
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
fi

printf 'context=%s\n' "$context" >> "$GITHUB_OUTPUT"
