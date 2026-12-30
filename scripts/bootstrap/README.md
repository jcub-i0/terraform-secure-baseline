# Bootstrap Scripts

This directory contains helper scripts for one-time or infrequent Terraform bootstrap operations.

## Region and Version Contract

State roots use `state_region` to configure the AWS provider that provisions the state bucket and CMK. Workload/account roots and the centralized security-services root use service `primary_region`; administrative workflows also supply their own service-region context. S3 backend `region` values describe the location of existing backend storage and are configured independently.

| Operation | Meaning of `AWS_REGION` |
|---|---|
| `migrate-state-stack.sh` | State backend Region, derived from the tracked template if omitted; an explicit mismatch is rejected |
| `reconcile-workload-account.sh` | Required workload/account service Region; must match the planned account `primary_region` |
| Workload/control-plane validation | Service Region; state S3/KMS operations use separately resolved backend-region arguments |

Do not treat service `primary_region` as the state location, or changing a variable as a state migration. Keep committed provider lockfiles and the root's required Terraform/provider versions. The repository pins Terraform `1.17.3` and AWS provider `6.75.0` in the inspected state roots.

## State-Stack Migration

Use `migrate-state-stack.sh` after a new state stack has been initialized and applied locally. Leave the active `backend.tf` absent for that first local initialization. The bucket and key are created during the initial apply.

Supported command targets and directories:

| Command target | State-stack directory |
|---|---|
| `dev` | `bootstrap/dev/state` |
| `staging` | `bootstrap/staging/state` |
| `prod` | `bootstrap/prod/state` |
| `control-plane` | `bootstrap/control_plane/state` |
| `security-operations` | `bootstrap/security_operations/state` |

Example:

```bash
export AWS_PROFILE=dev
export EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>"
export STATE_REGION=us-east-1 # Match state_region and the backend template.

aws sts get-caller-identity --region "${STATE_REGION}"
# Confirm the returned account before reviewing/applying the state root.
terraform -chdir=bootstrap/dev/state init
terraform -chdir=bootstrap/dev/state plan
terraform -chdir=bootstrap/dev/state apply
# Record the state key ARN for subsequent initialization in this account.
terraform -chdir=bootstrap/dev/state output -raw tf_state_bucket_cmk_arn

AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh dev
```

The script reads the tracked `backend.tf.migrated.example` from the selected state-stack directory. For example:

```text
bootstrap/dev/state/backend.tf.migrated.example
bootstrap/control_plane/state/backend.tf.migrated.example
```

It then:

- requires the default Terraform workspace and a non-empty local state
- requires `use_lockfile = true` in the template
- validates the active AWS identity
- confirms the backend bucket matches `tf_state_bucket_name` and reads `tf_state_bucket_cmk_arn` from local state
- writes pre-migration backups outside the repository
- refuses a destination state object it can already read
- creates the ignored active `backend.tf`
- supplies the state key ARN as `kms_key_id` for interactive `terraform init -migrate-state` and the immediate verification
- verifies the S3 state object and `terraform state pull`
- compares Terraform resource addresses before and after migration

The script does **not** run the initial `terraform apply`. Before migration, review the template's bucket, key, and Region and confirm that the caller can determine whether the destination key is already occupied. An access error is not independent proof that the key is unused.

Backups default to `${HOME}/.anchorplane/state-backups/<target>/<UTC timestamp>`; `BACKUP_DIR` overrides the base directory. The helper refuses to start a new migration when active `backend.tf` already exists. If a migration fails, inspect the printed guidance and determine whether state was copied before changing that file or retrying. It never uses `-force-copy`.

## Initialize an Existing S3 Backend

Use the full key ARN from the selected account's verified `tf_state_bucket_cmk_arn` state-stack output. For an existing deployment, get the recorded value from the bootstrap operator or an already initialized, trusted state root. Confirm the account and backend Region before initialization. Refresh the value whenever you switch accounts.

For a migrated state root on a fresh checkout, first confirm the migration independently. If the ignored `backend.tf` is missing, copy that root's reviewed `backend.tf.migrated.example` to `backend.tf`. Stop if an existing file differs. Other roots already have tracked backend files.

From the repository root, replace the placeholder with the verified dev key and initialize the dev workload. Use the same pattern for bootstrap and workload roots with a configured bucket. The [synthetic application](../../applications/synthetic/dev/README.md#initialize-the-application-backend) also requires the bucket at initialization.

```bash
export AWS_PROFILE=dev
export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"
terraform -chdir=environments/dev init -input=false \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
```

The shell passes the CMK ARN explicitly as `kms_key_id`. The backend's `key` identifies the S3 state object. Terraform input variables and `.tfvars` files cannot configure the backend. Where the account root also takes `tf_state_bucket_cmk_arn` as an IAM input, use the same CMK ARN. With `encrypt = true` alone, Terraform can request AES256 even when the bucket defaults to SSE-KMS.

If Terraform reports a backend configuration change in an existing checkout, verify that the AWS account, bucket, object key, backend Region, `default` workspace and state ownership are unchanged. If the only change is adding the state CMK, reinitialize that root once with `-reconfigure`. For the dev workload, run the following command.

```bash
terraform -chdir=environments/dev init -input=false -reconfigure \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
```

Stop if the state location is uncertain or Terraform proposes moving state. Do not use `-migrate-state` to add the key to an existing S3 backend. Regenerate and review saved plans after changing backend settings because plans retain their original backend configuration.

## Verify an Existing Migration

For a state stack that already has an active `backend.tf`:

```bash
AWS_PROFILE=dev \
AWS_REGION=us-east-1 \
EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>" \
./scripts/bootstrap/migrate-state-stack.sh dev --verify-only
```

Verification confirms that:

- `backend.tf` matches `backend.tf.migrated.example` byte-for-byte
- the workspace is `default`
- the remote S3 object exists and is readable
- `terraform state pull` succeeds
- the backend bucket matches the state stack output

`--verify-only` runs `terraform init` and uses temporary local files. Initializing an unchanged S3 location with the key leaves existing state objects and historical versions as they are. To verify encryption, check each object's S3 `HeadObject` metadata for `ServerSideEncryption = aws:kms` and an `SSEKMSKeyId` equal to the intended state key ARN.

Follow the [state encryption runbook](../../docs/terraform-state-encryption.md) to check the current version, verify lock handling and resolve an existing SSE-S3 object without migrating state.

## Workload Account Reconciliation

The [reconciliation helper](reconcile-workload-account.sh) plans changes in `bootstrap/<env>/account` for `dev`, `staging` or `prod`. Choose the mode from the state of the **foundation** in `environments/<env>`. Removing an application or disabling a schedule leaves the foundation deployed.

| Foundation | GitHub `workload_state` / local `--workload-state` | What to review |
| --- | --- | --- |
| Applied or rebuilt | `deployed` (default) | The Plan and Apply policies must use the current `lambda_cmk_arn` and `secrets_manager_cmk_arn` outputs. Review the whole account plan for unrelated changes. |
| Successfully destroyed, bootstrap retained | `destroyed` | Remove only obsolete workload key grants. A no-change plan is valid if both policies are already clean. |
| Failed or partial Destroy, missing state, or uncertain ownership | Stop | Resolve the failed operation or restore verified access to the correct state before selecting a mode. |

### GitHub identity for reconciliation

The [reconciliation workflow](../../.github/workflows/reconcile-workload-account.yml) sets `TF_VAR_owner_github`, `TF_VAR_owner_id_github`, `TF_VAR_repo_github` and `TF_VAR_repo_id_github` from the GitHub context in both jobs. The helper checks the planned repository and both IDs against the runner during Plan and saved-plan Apply. Explicit expectations cannot replace the runner identity.

Locally, supply the same four account inputs through Terraform. Set the three `EXPECTED_GITHUB_REPOSITORY*` values below from independently verified GitHub metadata and keep them exported through Apply. The helper checks each supplied expectation against the resolved plan. Without independent expectations, valid-looking planned values alone cannot establish the intended identity. Post-apply validation uses the repository and IDs from the reviewed plan.

### After a foundation destroy

Keep the GitHub roles and workload grants available through the final Destroy. [Post-destroy reconciliation](https://github.com/jcub-i0/terraform-secure-baseline/issues/978) leaves the account and state roots in place. It does not delete keys, retire a backend or prove all AWS resources are gone.

Use **one** of these paths to generate an account plan.

- **Planned teardown.** In [Terraform Destroy](../../.github/workflows/terraform-destroy.yml), select `reconcile_workload_account=true` (default `false`). After a successful `terraform-destroy-apply`, the workflow calls `plan-and-apply` with `workload_state=destroyed`. A failed, skipped or cancelled destruction cannot start cleanup. All [production retirement approvals](../../docs/production-retirement.md) still apply.
- **Earlier successful teardown.** Run [Reconcile Workload Account](../../.github/workflows/reconcile-workload-account.yml) directly with the same `environment` and `workload_state=destroyed`. Choose `plan-only` for inspection or `plan-and-apply` for a new plan followed by approval. A later dispatch always generates its own plan.

### Review and approve the account plan

1. Confirm the repository, commit, account and target environment for the run. Both `<env>-plan` and `<env>` must agree on `ACCOUNT_ID`, `PRIMARY_REGION`, `TF_STATE_BUCKET_ARN` and `TF_STATE_BUCKET_CMK_ARN`. Verify the [tracked state template](#repository-behavior) against the migrated backend before approval.
2. Review the account plan. The helper sets both workload key inputs to `null`. Accept only in-place removal of `LambdaKmsDecrypt` and `SecretsManagerKmsDecrypt` from `<name-prefix>-github-plan-policy` and `<name-prefix>-github-apply-policy`, or no changes. Reject unrelated drift, changes to state bucket, lockfile or state CMK permissions, changes to roles, trust or Image Publisher, and any resource creation, replacement or deletion.
3. For `plan-and-apply`, approve the account plan separately in the protected `<env>` environment. Configure required reviewers before using this path. The account Apply job verifies the saved artifact, applies that exact plan and runs [strict destroyed-mode validation](../validation/README.md#verify-a-destroyed-foundation). Record the Destroy result, account approval, Apply result and validation outcome separately.

The workflow retains the saved plan artifact for one day. Its checksum manifest covers the binary plan, metadata and, in destroyed mode, `account-reconciliation.tfplan.workload.json`. Apply verifies the manifest digest from the Plan job and checks the account, mode, environment, repository, commit, run ID and attempt, Terraform version and state CMK. Keep plans and logs private. The checksums verify file integrity. GitHub Environment protection rules control approval.

**Custom Image Publisher branches.** Set `BRANCHES_IMAGE_PUBLISHER_GITHUB` in `<env>-plan` to the approved JSON array of branch names (default `["main"]`). Reconciliation checks the planned branches against that setting before approval. After Apply, the helper validates live trust against the branches stored in the reviewed plan. For local reconciliation, set `EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES` to require an independent match. The separate bootstrap evidence workflow reads the branch list from `<env>-plan`.

### Local saved-plan procedure

Use a dedicated shell at the repository root. Supply the selected account's normal Terraform inputs, enable GitHub OIDC and the Apply role, and preserve the Image Publisher configuration and exact branch allowlist. Check `enable_image_publisher_role_github` and `branches_image_publisher_github` against the existing account. The GitHub Plan job enables the publisher explicitly. Local planning uses your account inputs.

First confirm the [existing state migration](#verify-an-existing-migration) and initialize the migrated state root for post-apply validation. Use the `default` workspace. Supply the verified full state key ARN in the backend Region and keep it exported for both commands. `AWS_REGION` is the workload service Region. The helper initializes the workload and account roots itself. Coordinate with other operators and workflows before planning.

For an already destroyed dev foundation, replace the placeholders and review the resulting plan. For a live foundation, use `--workload-state=deployed` on both commands instead.

```bash
export AWS_PROFILE=dev
export AWS_REGION=us-east-1
export EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>"
export EXPECTED_GITHUB_REPOSITORY="<owner>/<repo>"
export EXPECTED_GITHUB_REPOSITORY_OWNER_ID="<owner-id>"
export EXPECTED_GITHUB_REPOSITORY_ID="<repo-id>"
export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"
umask 077
plans="$(mktemp -d)"
plan="${plans:?Missing private plan directory}/account-reconciliation.tfplan"

./scripts/bootstrap/reconcile-workload-account.sh dev \
  --workload-state=destroyed --plan-file="$plan"
```

Cleanup requires existing versioned objects at `foundation.tfstate` and `bootstrap/account.tfstate` in `<cloud_name>-<env>-state`, encrypted with the selected state CMK. The state template must identify `bootstrap/backend.tfstate` in the same bucket and Region. The helper checks the active state backend when present and requires it for Apply.

The foundation state must be readable with no managed resources and neither workload CMK output. Data sources may remain. Keep `$plan.workload.json` beside `$plan`. It binds the plan digest to the environment, account, bucket, foundation object key and S3 version ID.

**Only after separate approval**, use the same shell, mode and saved file. Confirm the displayed plan at the prompt.

```bash
./scripts/bootstrap/reconcile-workload-account.sh dev \
  --workload-state=destroyed --apply-plan="$plan"
```

Pass `--var` or `--var-file` only when generating the plan. Relative variable-file paths resolve from `bootstrap/<env>/account`. `--apply` creates a fresh plan. Cleanup rejects `--skip-validation` and requires `--apply-plan` for noninteractive `--auto-approve`. The helper rechecks the cleanup context and teardown before applying. Dispose of private plan files together under your retention policy.

### Recover an incomplete reconciliation

| Last confirmed result | Next operator action |
| --- | --- |
| Destroy succeeded and cleanup was omitted, declined or cancelled before account Apply | Record cleanup as outstanding. Use standalone `destroyed` reconciliation when authorized. Do not rerun Destroy to trigger cleanup. |
| Plan expired, the context file is missing, a checksum failed or the state version changed | Stop and verify the target and current foundation state. Discard the stale bundle and generate a fresh plan for review. Never edit the context or reuse a plan across attempts. |
| Cleanup plan shows unrelated drift | Recheck account inputs, roles and branch allowlists. Resolve unrelated changes separately before replanning. |
| Account Apply started but its outcome is uncertain, or strict validation failed | Inspect the Apply result. Run [read-only validation](../validation/README.md#workload-cmk-policy-validation) against the confirmed state before deciding whether another plan is necessary. An IAM change may already have taken effect. |
| The foundation has been rebuilt | Discard any cleanup plan. Use `deployed` with the new workload outputs and review both policies again. |

If Destroy failed part-way, follow the [retirement recovery procedure](../../docs/production-retirement.md#abort--recovery) where applicable. Missing outputs alone never establish teardown.

## Repository Behavior

The post-migration template is tracked:

```text
backend.tf.migrated.example
```

For state roots only, the active runtime file is ignored by Git:

```text
backend.tf
```

GitHub evidence workflows copy the tracked state template before initialization. The [reconciliation Apply job](../../.github/workflows/reconcile-workload-account.yml) builds the state backend on the runner for strict post-apply validation.

| Backend setting | Source during reconciliation Apply |
| --- | --- |
| `key` and `region` | `bootstrap/<env>/state/backend.tf.migrated.example` |
| `bucket` | Bucket name from the protected environment's `TF_STATE_BUCKET_ARN` |
| `kms_key_id` | Protected environment's `TF_STATE_BUCKET_CMK_ARN` |

Verify that these settings match the migrated state root. The workflow enables encryption and native S3 locking. `PRIMARY_REGION` selects the service Region independently.

Git tracks the backend files for the account, Organizations, Identity Center, security services, foundation and synthetic application roots.

## Safety Notes

Always set `EXPECTED_ACCOUNT_ID` for first-time migrations.

Retain the generated backup directory until the deployment and validation workflows have been independently verified. Do not use this script to move state onto a destination key that already contains unrelated Terraform state.

The state module's bucket and CMK retain literal `prevent_destroy = true` guards. Neither of these bootstrap scripts removes them, and workload retirement does not retire state resources. Moving active state away from a bucket is a prerequisite, not a complete state-destruction procedure.

## Implementation References

- [Migration implementation](migrate-state-stack.sh)
- [Account reconciliation implementation](reconcile-workload-account.sh)
- [Workload bootstrap validator](../validation/validate-bootstrap.sh)
- [Reconciliation workflow](../../.github/workflows/reconcile-workload-account.yml)
- [State module](../../modules/state/README.md)
