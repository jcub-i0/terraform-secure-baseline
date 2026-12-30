# Bootstrap scripts

Run from the repository root in a dedicated Bash shell. Use the [bootstrap guide](../../bootstrap/README.md#before-you-start) to select the account, export `AWS_PROFILE` and an independently verified `EXPECTED_ACCOUNT_ID`, and check the caller ARN. Use Terraform `1.17.3`, the committed lockfiles and the `default` workspace. Keep state, backups, plans and logs private.

| Task | Command | `AWS_REGION` |
| --- | --- | --- |
| Move a new local state root to S3 | [migrate-state-stack.sh](migrate-state-stack.sh) | Backend Region from the template. An explicit value must match. |
| Check an existing migration | Same script with [`--verify-only`](#verify-an-existing-migration) | Backend Region |
| Update GitHub Plan and Apply key permissions | [reconcile-workload-account.sh](reconcile-workload-account.sh) | Workload service Region matching `primary_region` |

## State-stack migration

Use this procedure **once per new state root**. A missing `backend.tf` on a fresh checkout is normal even after migration. For an existing deployment, [verify the migration](#verify-an-existing-migration) instead.

| Script target | State root |
| --- | --- |
| `control-plane` | `bootstrap/control_plane/state` |
| `security-operations` | `bootstrap/security_operations/state` |
| `dev`, `staging`, `prod` | `bootstrap/<env>/state` |

### Create the bucket and key locally

Review the private inputs and `backend.tf.migrated.example`. Match the bucket and `state_region`, check `key = "bootstrap/backend.tfstate"` and require `use_lockfile = true`. Confirm there is no existing state to recover. For dev, set `STATE_REGION` to the reviewed backend Region and create a private plan.

```bash
set -euo pipefail
umask 077
export AWS_REGION="${STATE_REGION:?Set the backend Region}"
export AWS_DEFAULT_REGION="$AWS_REGION"
: "${AWS_PROFILE:?Select the dev profile}"
caller=$(aws sts get-caller-identity --query Account --output text)
[[ "$caller" == "${EXPECTED_ACCOUNT_ID:?Set the approved dev account ID}" ]] || exit 1
root=bootstrap/dev/state
[[ ! -e "$root/backend.tf" && ! -L "$root/backend.tf" && ! -e "$root/terraform.tfstate" ]] || exit 1
terraform -chdir="$root" init -input=false -lockfile=readonly
[[ "$(terraform -chdir="$root" workspace show)" == default ]] || exit 1
plans=$(mktemp -d)
terraform -chdir="$root" plan -input=false -out="$plans/state.tfplan"
```

After approval, recheck the caller and apply only that plan. Record the account ID, bucket name, bucket ARN and full KMS key ARN.

```bash
terraform -chdir="$root" apply "$plans/state.tfplan"
terraform -chdir="$root" output
```

### Migrate the state

After the initial local Apply, confirm the destination object key is unused. The helper refuses a readable existing object. An access error leaves its existence uncertain. Resolve any ambiguity before proceeding.

```bash
./scripts/bootstrap/migrate-state-stack.sh dev
```

The helper reads `tf_state_bucket_name` and `tf_state_bucket_cmk_arn` from local state, backs it up, copies the template to the ignored `backend.tf` and runs interactive `terraform init -migrate-state`. Confirm the exact S3 destination at the prompt. It checks the remote object, pulls state and compares resource addresses.

Keep the pre- and post-migration files under `$HOME/.anchorplane/state-backups/<target>/<timestamp>` or your private `BACKUP_DIR` base. **If interrupted**, establish whether the copy succeeded before retrying or changing `backend.tf`. Preserve both copies until verified.

## Initialize an existing S3 backend

Check the account, bucket, object key, Region and workspace. Export `TF_VAR_tf_state_bucket_cmk_arn` from the verified state-root output or trusted deployment record for that account. Pass the full key ARN to the backend explicitly. Terraform variable files cannot configure backend encryption.

```bash
terraform -chdir=environments/dev init -input=false -lockfile=readonly \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Set the dev state key ARN}"
```

Use the same key for the account root's IAM input. The [synthetic application](../../applications/synthetic/dev/README.md#initialize-the-application-backend) also needs the bucket at initialization.

If adding only `kms_key_id` to an unchanged S3 location, use `-reconfigure` once and regenerate saved plans. Stop if Terraform proposes moving state or an existing root unexpectedly appears empty.

## Verify an existing migration

Confirm the migration independently. On a fresh checkout, restore a missing state-root `backend.tf` from its reviewed template. Stop if an existing file differs. Export the verified key ARN as above.

```bash
AWS_REGION="${STATE_REGION:?Set the backend Region}" \
  ./scripts/bootstrap/migrate-state-stack.sh dev --verify-only
```

Verification compares `backend.tf` with the template byte for byte, runs `terraform init`, checks the default workspace and S3 object, pulls state and compares the bucket output. It writes local files. Check [object and lock encryption](../../docs/terraform-state-encryption.md#verify-an-existing-backend) separately. Existing object versions keep their original encryption.

## Workload account reconciliation

Use this for `dev`, `staging` or `prod` with GitHub OIDC and the Apply role enabled. It plans changes in `bootstrap/<env>/account`. Choose the mode from the **foundation's** state, independent of application releases or removal.

| Foundation | Mode | Expected change in both Plan and Apply policies |
| --- | --- | --- |
| Created or rebuilt | `deployed` (default) | Match `lambda_cmk_arn` and `secrets_manager_cmk_arn` to current foundation outputs. |
| Confirmed destroyed | `destroyed` | Remove only obsolete workload decrypt grants. |
| Partial or uncertain teardown | Stop | Confirm the state version, last operation and remaining resources. |

### GitHub Actions

[Reconcile Workload Account](../../.github/workflows/reconcile-workload-account.yml) takes `environment`, `workload_state` and `operation`. Choose `plan-only` for inspection. `plan-and-apply` generates a new plan for separate approval in the protected workload Environment. Set `reconcile_workload_account=true` on a normal workload Apply or final Destroy to request reconciliation after success. Leave it off during production retirement preparation.

- Match `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME`, `TF_STATE_BUCKET_ARN` and `TF_STATE_BUCKET_CMK_ARN` across `<env>-plan` and `<env>`. Check the state template's key and Region.
- The workflow uses the runner's repository identity and enables Image Publisher. Check `BRANCHES_IMAGE_PUBLISHER_GITHUB` in `<env>-plan` against the approved JSON list. Reconciliation defaults to `["main"]`.
- Review the entire account plan. The protected job verifies the saved artifact and run context, applies that plan and runs strict validation. The plan artifact expires after one day.

### After a foundation destroy

Keep bootstrap roles and state available. Accept only in-place removal of `LambdaKmsDecrypt` and `SecretsManagerKmsDecrypt` from both GitHub policies, or no changes. Reject changes to trust, publisher access, state permissions or unrelated resources. The [state bucket and key](../../modules/state/README.md) retain their `prevent_destroy` guards.

Cleanup requires versioned, KMS-encrypted `foundation.tfstate` and `bootstrap/account.tfstate` objects in `<cloud_name>-<env>-state`. The foundation state must contain no managed resources or workload key outputs. Data sources may remain. The helper binds the saved plan to the foundation state version in `<plan>.workload.json`. Keep both files together through [strict validation](../validation/README.md#verify-a-destroyed-foundation).

### Local saved-plan procedure

First verify the migrated state root. Switch `AWS_REGION` and `AWS_DEFAULT_REGION` back to the service Region and keep the same account, profile and state key ARN. The helper initializes the foundation and account backends.

Review the [account inputs](../../bootstrap/dev/account/terraform.tfvars.example), including both state ARNs, the target `environment_apply_github` and publisher settings. Export the three [repository identity values](../validation/README.md#github-oidc-identity) and, for a publisher, the approved `EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES`.

The example targets a deployed dev foundation. For confirmed teardown, change `mode` to `destroyed` **before planning**. Supply `--var` or `--var-file` only during planning. Relative variable-file paths start at the account root.

```bash
umask 077
mode=deployed
plans=$(mktemp -d) || exit 1
plan="$plans/account.tfplan"
./scripts/bootstrap/reconcile-workload-account.sh dev \
  --workload-state="$mode" --plan-file="$plan"
```

After review and separate approval, use the same shell and confirm the displayed plan at the prompt.

```bash
./scripts/bootstrap/reconcile-workload-account.sh dev \
  --workload-state="$mode" --apply-plan="$plan"
```

`--apply` generates a fresh plan. Destroyed mode requires strict validation and permits noninteractive approval only with a saved plan.

### Recover an incomplete reconciliation

- **Cleanup omitted or declined.** Run standalone `destroyed` reconciliation when authorized. Do not repeat Destroy to trigger cleanup.
- **Expired plan, changed state or missing context.** Verify the target and generate a fresh plan. After a rebuild, use `deployed`.
- **Apply uncertain or validation failed.** Inspect the result and [check both policies](../validation/README.md#workload-cmk-policy-validation) before replanning. IAM changes may already be live.
- **Partial Destroy.** Follow [retirement recovery](../../docs/production-retirement.md#abort--recovery). Preserve state and access until ownership is clear.
