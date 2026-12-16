# Workload Environment State Stack

## Overview

The `bootstrap/<env>/state` stack provisions the Terraform backend resources for one workload AWS account. The same stack pattern is used for `dev`, `staging`, and `prod`.

Each workload account owns its own state backend. The state stack creates:

- an Amazon S3 bucket for Terraform state storage; and
- a dedicated AWS KMS customer-managed key (CMK) used to encrypt that bucket.

Terraform state locking uses the S3 backend's native lockfile support:

```hcl
use_lockfile = true
```

DynamoDB state locking is not part of the current architecture.

After the initial bootstrap, the state stack itself is migrated into the S3 backend that it created. The same bucket is then used by the environment's other Terraform roots with distinct state object keys.

Conceptually:

```text
bootstrap/<env>/state
    |
    | creates
    v
S3 state bucket + state CMK
    |
    +--> state-stack state object
    +--> bootstrap/<env>/account state object
    +--> environments/<env> state object
```

The state, account, and workload roots share the environment's state bucket, but each root must use a unique backend key.

---

## Why This Stack Exists

Terraform cannot use an S3 backend before that backend exists. The state stack therefore has a deliberate two-phase lifecycle:

```text
Phase 1
local Terraform state
    |
    v
create S3 state bucket + KMS CMK

Phase 2
scripts/bootstrap/migrate-state-stack.sh <env>
    |
    v
migrate the state stack into its own S3 backend
```

This is expected behavior. Long-lived local state is not the intended steady state.

---

## Security Model

The state backend is treated as critical infrastructure because corruption, deletion, or unauthorized modification of Terraform state can prevent safe infrastructure management.

The current state architecture expects the S3 bucket to use:

- versioning;
- S3 Block Public Access;
- SSE-KMS encryption with a customer-managed KMS key; and
- S3 native state locking with `use_lockfile = true`.

The state CMK has rotation enabled. The S3 bucket and the state CMK each have a literal `lifecycle { prevent_destroy = true }` guard in `modules/state/main.tf`. These guards are not controlled by the workload's `production_retirement_mode`.

S3 lockfile behavior is configured in each Terraform root's backend; creating the bucket alone does not enable locking for a consumer.

The state module also uses `bucket_admin_principals` to identify principals that are allowed to modify protected state-bucket controls. Include the administrative Terraform principal that must manage the state resources. The exception to a bucket-policy deny is not an IAM permission grant; the principal still needs the necessary AWS permissions. A root-principal ARN in a recovery policy does not require using root credentials for routine CLI operations.

A typical value is:

```hcl
bucket_admin_principals = [
  "arn:aws:iam::<account-id>:role/<terraform-admin-role>",
  "arn:aws:iam::<account-id>:root",
]
```

Use the actual administrative principal for the target account. Do not copy example ARNs unchanged.

---

## Repository Layout

Each workload state stack follows this structure:

```text
bootstrap/<env>/state/
├── .terraform.lock.hcl
├── backend.tf.migrated.example
├── main.tf
├── outputs.tf
├── providers.tf
├── README.md
├── terraform.tfvars.example
└── variables.tf
```

After migration, a local active backend file may also exist:

```text
bootstrap/<env>/state/backend.tf
```

The active `backend.tf` is intentionally ignored by Git. The tracked `backend.tf.migrated.example` remains the source template for the intended migrated backend configuration and for clean-runner materialization.

---

## Inputs

The workload state stack is parameterized by the environment-specific values declared in its `variables.tf`, including:

| Input | Type | Default | Purpose |
|---|---|---|---|
| `cloud_name` | `string` | Required | Cloud/project name used in resource naming |
| `environment` | `string` | Required | Workload environment name |
| `state_region` | `string` | `"us-east-1"` | AWS Region hosting the state bucket and CMK; cannot be null |
| `bucket_admin_principals` | `list(string)` | Required | Non-empty list of principal ARNs exempted from the protected bucket-control denies |
| `application_state_backends` | `map(object)` | `{}` | Dedicated application backend definitions, including access roles and optional retained recovery roles |

The root derives the account ID from `data.aws_caller_identity.account_id`; `account_id` is an output, not a root input. The root passes that account ID to the reusable state module.

### State Region versus service Region

`providers.tf` sets the state root's AWS provider to `var.state_region`. Other roots use their own service `primary_region`. The S3 backend's `region` is a separate, explicit setting that must identify the Region of the existing state bucket.

For migration, `migrate-state-stack.sh` derives the Region from `backend.tf.migrated.example`. An explicitly supplied `AWS_REGION` must match that backend Region. For workload bootstrap validation, by contrast, `AWS_REGION` identifies the account/workload service Region; the validator resolves a separate state Region from the backend files.

Changing `state_region` or `primary_region` does not migrate existing state or relocate existing AWS resources. Do not change either as a substitute for a reviewed migration.

Use the tracked `terraform.tfvars.example` as the starting point for local configuration:

```bash
# Choose the workload whose state stack is being bootstrapped.
export ENV_NAME="dev"
test ! -e "bootstrap/${ENV_NAME}/state/terraform.tfvars" &&
  cp "bootstrap/${ENV_NAME}/state/terraform.tfvars.example" \
    "bootstrap/${ENV_NAME}/state/terraform.tfvars"
```

Review every value before applying. Runtime `terraform.tfvars` files are ignored by Git and must not be committed.

---

## Outputs

The state stack exposes the backend values required by the environment's other Terraform roots:

| Output | Description |
|---|---|
| `account_id` | AWS account ID resolved from the active provider identity |
| `tf_state_bucket_name` | Name of the environment's Terraform state S3 bucket |
| `tf_state_bucket_arn` | ARN of the environment's Terraform state S3 bucket |
| `tf_state_bucket_cmk_arn` | ARN of the KMS CMK used to encrypt the state bucket |
| `application_state_backends` | Per-application backend settings, exact IAM resources, optional retirement writer, and configured recovery role ARNs |

These values are consumed by the workload account/bootstrap and environment deployment configuration.

---

## Backend Template

Before the initial apply, review:

```text
bootstrap/<env>/state/backend.tf.migrated.example
```

The template defines the intended post-migration S3 backend.

It must use:

```hcl
terraform {
  backend "s3" {
    bucket       = "<environment-state-bucket>"
    key          = "<state-stack-specific-key>"
    region       = "<state-region>"
    encrypt      = true
    use_lockfile = true
  }
}
```

The exact bucket name, object key, and backend Region must match the intended existing backend. Review the tracked template before migration; do not copy its original account/project values into a different deployment unchanged. The active `backend.tf` must match the template byte-for-byte for the migration helper's verification.

Do not add a DynamoDB lock table or `dynamodb_table` setting. The project uses native S3 lockfiles.

---

## Initial Deployment

Run the initial state-stack deployment from the repository root.

Set the target environment and AWS identity explicitly:

```bash
export ENV_NAME="dev" # Choose dev, staging, or prod.
export AWS_PROFILE="<aws-cli-profile>"
export EXPECTED_ACCOUNT_ID="<12-digit-account-id>"
export STATE_REGION="us-east-1" # Must match state_region and the backend template.
```

Confirm the active AWS account before running Terraform:

```bash
aws sts get-caller-identity \
  --profile "${AWS_PROFILE}" \
  --region "${STATE_REGION}"
```

The returned account ID must match `EXPECTED_ACCOUNT_ID`.

### 1. Review local configuration

Confirm:

```text
bootstrap/${ENV_NAME}/state/terraform.tfvars
bootstrap/${ENV_NAME}/state/backend.tf.migrated.example
```

Use a correctly scoped `bucket_admin_principals` value. Confirm that `state_region` in the effective Terraform inputs matches `STATE_REGION` and the intended backend Region. Retain the committed `.terraform.lock.hcl`; use the tool/provider versions required by `providers.tf`, without an incidental `init -upgrade`.

### 2. Ensure the initial backend is local

The first apply must occur before the S3 backend exists.

For a new deployment, do not create an active migrated `backend.tf` before the initial local apply.

### 3. Initialize

```bash
terraform -chdir="bootstrap/${ENV_NAME}/state" init
```

### 4. Review the plan

```bash
terraform -chdir="bootstrap/${ENV_NAME}/state" plan
```

Confirm that the plan targets the expected AWS account and creates only the intended state-backend resources.

### 5. Apply

```bash
terraform -chdir="bootstrap/${ENV_NAME}/state" apply
```

Record:

```text
tf_state_bucket_name
tf_state_bucket_arn
tf_state_bucket_cmk_arn
```

For example:

```bash
terraform -chdir="bootstrap/${ENV_NAME}/state" output
```

At this point, the backend resources exist but the state stack is still using its bootstrap/local state.

---

## Migrate the State Stack

After the initial apply, migrate the state stack into the S3 backend it created.

Use the repository helper rather than manually constructing the migration sequence:

```bash
AWS_PROFILE="${AWS_PROFILE}" \
AWS_REGION="${STATE_REGION}" \
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID}" \
./scripts/bootstrap/migrate-state-stack.sh "${ENV_NAME}"
```

The migration helper performs guarded checks around the migration, including:

- validating required local commands;
- resolving the repository and target state-stack paths;
- reading `backend.tf.migrated.example`;
- requiring `use_lockfile = true`;
- validating AWS credentials;
- validating `EXPECTED_ACCOUNT_ID` when supplied;
- validating the backend Region;
- requiring the default Terraform workspace;
- checking the configured backend bucket against the state stack output;
- creating external state backups;
- refusing migration when active `backend.tf` exists or the destination state object can already be read;
- materializing the active `backend.tf`;
- running Terraform backend migration; and
- verifying the resulting remote state.

The migration is intentionally guarded because the state stack is moving into a backend that it owns.

Keep the external migration backups until post-migration validation succeeds. Ensure the caller can determine whether the destination key exists: an access error is not independent proof that a key is unused. If migration fails, follow the helper's diagnostic guidance before removing the active backend file or retrying.

---

## Verify an Existing Migration

An already-migrated state stack can be checked without repeating the migration:

```bash
AWS_PROFILE="${AWS_PROFILE}" \
AWS_REGION="${STATE_REGION}" \
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID}" \
./scripts/bootstrap/migrate-state-stack.sh "${ENV_NAME}" --verify-only
```

Verification should establish that the configured backend and remote state are usable before dependent stacks are treated as ready. `--verify-only` does not perform another migration, but it does run `terraform init` and creates temporary local files; it is not a no-local-write operation.

---

## Downstream Backend Model

After migration, the workload environment uses the same S3 state bucket for three Terraform roots:

```text
bootstrap/<env>/state
bootstrap/<env>/account
environments/<env>
```

Each root must use:

- the same environment state bucket;
- the same backend Region;
- `use_lockfile = true`; and
- a distinct state object key.

The backend relationship is conceptually:

```text
Environment S3 state bucket
├── state stack key
├── account stack key
└── workload baseline key
```

Never reuse one root's backend key for another Terraform root.

---

## Deploy Dependent Stacks

After the state-stack migration is verified, continue with:

```text
bootstrap/<env>/account
    |
    v
environments/<env>
```

The account stack creates the workload GitHub OIDC roles when that integration is enabled.

The workload environment root deploys the actual environment infrastructure.

For the full deployment sequence, see:

```text
docs/quickstart.md
scripts/bootstrap/README.md
```

---

## Validation

Workload bootstrap validation covers the state backend as part of the broader account/bootstrap validation layer.

Run:

```bash
AWS_PROFILE="${AWS_PROFILE}" \
AWS_REGION="<workload-service-region>" \
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID}" \
EXPECTED_GITHUB_REPOSITORY="<owner>/<repo>" \
REQUIRE_STATE_STACK_REMOTE=true \
./scripts/validation/validate-bootstrap.sh "${ENV_NAME}"
```

Run this broader validator after the account root is deployed and its Terraform outputs are readable. Its default checks also cover GitHub OIDC and, when workload outputs exist, current workload-created CMK permissions. An initially created state stack alone does not satisfy the complete bootstrap layer.

Relevant state checks include:

- migrated state-stack backend configuration;
- S3 native locking with `use_lockfile = true`;
- distinct backend keys across state/account/workload roots;
- remote state object existence and readability;
- successful `terraform state pull`;
- state bucket identity;
- S3 versioning;
- S3 public-access-block configuration;
- SSE-KMS encryption;
- customer-managed state CMK status; and
- consistency between backend configuration and Terraform state outputs.

For client-facing or release evidence, strict remote-state validation should remain enabled.

---

## Operational Safety

### Do

- Verify the active AWS account before every state-stack operation.
- Keep `bucket_admin_principals` deliberately scoped and recoverable.
- Keep S3 versioning and SSE-KMS protection enabled.
- Use `use_lockfile = true` on every remote-backed Terraform root.
- Keep distinct backend keys for the state, account, and workload roots.
- Use `migrate-state-stack.sh` for the supported migration and verification flow.
- Keep external state backups during migration and teardown operations.
- Treat state changes as high-impact infrastructure changes.

### Do not

- Reintroduce DynamoDB state locking.
- Point multiple Terraform roots at the same S3 object key.
- Manually overwrite an existing remote state object during migration.
- Commit active `backend.tf`, runtime `terraform.tfvars`, local state, or backup files.
- Modify state-bucket encryption, versioning, or access controls casually outside Terraform.
- Destroy the state stack while it is still storing its own active Terraform state.
- Destroy the state stack before its dependent account/workload roots have been handled.

---

## Teardown and Destroy Safety

The state stack is not an ordinary workload stack and must be destroyed last.

A safe intentional teardown requires this order:

```text
1. Destroy dependent workload/account roots as appropriate.
2. Retain an external backup of the state-stack state.
3. Migrate the state stack away from the S3 bucket it manages.
4. Verify the state from the independent backend or local state.
5. Separately review the state module's literal prevent_destroy guards.
6. Resolve any approved lifecycle-guard and retained-object disposition changes.
7. Only then plan/review any state-resource destruction from independent state.
```

The key rule is:

> A Terraform stack must not destroy the bucket that contains its own active state.

Do not use a routine `terraform destroy` against the state stack while its backend still points at the bucket being destroyed. Moving the state is necessary but not sufficient: the bucket and CMK remain protected by `prevent_destroy = true`. This state root has no state-retirement input or turnkey helper to remove those guards. The workload Destroy workflow and `production_retirement_mode` do not retire this state root. Any lifecycle exception is a separate, explicitly reviewed operation, not a step to bypass automatically.

---

## Recovery Considerations

S3 versioning provides recovery options for state objects, but it is not a substitute for external backups or careful backend management.

If state or backend configuration appears inconsistent:

1. stop before applying;
2. identify the intended S3 bucket and object key;
3. inspect available state versions/backups;
4. confirm the active AWS account;
5. use `terraform state pull` against the intended backend; and
6. repair backend configuration before making infrastructure changes.

Do not solve an apparent state mismatch by blindly running `terraform apply`.

---

## Environment-Neutral Usage

This README is intentionally environment-neutral and can be used unchanged in:

```text
bootstrap/dev/state/README.md
bootstrap/staging/state/README.md
bootstrap/prod/state/README.md
```

Examples use:

```text
<env>
ENV_NAME
AWS_PROFILE
EXPECTED_ACCOUNT_ID
```

so the same lifecycle and safety guidance applies consistently to every workload environment.

---

## Summary

The workload environment state stack creates and protects the S3/KMS backend used by the environment's Terraform roots.

Its expected lifecycle is:

```text
initial local apply
    -> create state bucket + CMK
    -> guarded migration into S3
    -> native S3 lockfiles
    -> verify remote state
    -> deploy account/workload roots
```

The state backend is critical infrastructure. Intentional retirement requires independent state and external backups, deliberate retained-object handling, and a separately reviewed decision about the module's literal destruction guards. Successful workload retirement is not authorization to delete its state bucket or CMK.

## Implementation References

This page describes the checked-in implementation, not a new live qualification result.

- [Root inputs](variables.tf), [provider requirements](providers.tf), [module call](main.tf), and [outputs](outputs.tf)
- [Tracked backend template](backend.tf.migrated.example)
- [State module](../../../modules/state/README.md)
- [Migration and reconciliation tooling](../../../scripts/bootstrap/README.md)
- [Workload bootstrap validator](../../../scripts/validation/validate-bootstrap.sh)

## Optional application retirement writer

`application_state_backends.<application>.access.retirement_role_arn` may admit
one separate account-owned retirement executor. It can use the same state object
and lock as Apply, subject to its own identity grants. It receives no backend
administration or state-history deletion exception. The field defaults to `null`;
use the exact ARN from account bootstrap's `application_retirement_roles` output.

## Application backend access recovery

Set `application_state_backends.<application>.access.access_recovery_role_arns`
to the exact retained IAM role ARNs allowed to repair that application's key and
bucket policies. The optional set defaults to empty. Create and verify the
account-bootstrap recovery role before applying these resource policies. Use the
`access_recovery_role_arn` output from the corresponding account root.

Keep `administrator_role_arns` unchanged and separate from recovery. The shared
[application state backend module](../../../modules/application_state_backend/README.md#retained-access-recovery)
owns role validation and the narrow recovery grants. This input affects only the
selected application backend; it does not alter the existing platform state
bucket's `bucket_admin_principals`.

Keep account-specific role ARNs in private inputs. Preserve both the existing
platform bucket administrator inputs and all application backend definitions when
planning this root. The `application_state_backends` output includes each backend's
configured `access_recovery_role_arns`. Review a fresh saved plan after changing
these inputs; an earlier saved plan does not contain the new recovery grants.
