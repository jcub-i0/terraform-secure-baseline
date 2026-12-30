# Account Substack

## Overview

The `account` substack at `bootstrap/control_plane/account` provisions the **GitHub OIDC execution plane** for the `control-plane` AWS account.

This is an account-specific reference, not a workload deployment root.

It deploys:

- GitHub OIDC provider and `GitHub-Plan` role when `enable_github_oidc = true`
- Optional `GitHub-Apply` role when both OIDC and Apply are enabled
- Supporting IAM policies for Terraform state access and CI/CD operations

This stack is intentionally separated from workload and governance resource states so their normal lifecycle does not include the CI/CD roles. That separation is not a permissions boundary and does not prevent an explicit change or destroy against this account root.

---

## Why This Exists

Without this separation, a Terraform apply or destroy workflow could remove the IAM roles required to continue running the workflow.

That can result in:

- Failed applies
- Failed destroys
- Broken GitHub Actions authentication
- Terraform state inconsistencies
- CI/CD pipelines that can no longer assume AWS roles

This stack addresses that dependency by keeping CI/CD execution resources in a separate Terraform graph and state. Keep independent administrative access available before changing the roles or their trust.

---

## Architecture

```text
GitHub Actions
    |
    | OIDC token
    v
AWS IAM OIDC Provider
    |
    | sts:AssumeRoleWithWebIdentity
    v
GitHub-Plan / GitHub-Apply IAM Roles
    |
    | Terraform permissions
    v
Target Terraform Stack
```

The roles created by this stack are used by GitHub Actions to run Terraform workflows without long-lived AWS credentials.

### Role Responsibilities

#### `GitHub-Plan` Role

Used by the Terraform Plan and evidence workflows. Planning requires write access to the state lock file.

Typical responsibilities:

- Read Terraform state
- Acquire and release Terraform state locks
- Read AWS resources needed for planning
- Generate Terraform execution plans

#### `GitHub-Apply` Role

Intended for approved write operations. The shared module attaches `AdministratorAccess`; do not infer narrow resource authority from the role name.

Typical responsibilities:

- Read and write Terraform state
- Acquire and release Terraform state locks
- Create, update, and destroy AWS resources
- Access required KMS keys for encrypted Terraform-managed resources

---

### Trust subjects and actual permissions

This root does **not** expose Image Publisher inputs or output; the shared module's publisher capability remains disabled here.

The shared [platform GitHub IAM module](../../../modules/platform_github_iam/README.md) builds each subject from the GitHub owner login, owner ID, repository name and repository ID. Verify all four against the intended repository before applying. The job must present the matching immutable subject.

| Role | Subject used in IAM trust | Configuration boundary |
|---|---|---|
| Plan | `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<environment>-plan` | `StringLike`. Plan always uses the Environment subject. |
| Apply (Environment) | `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<environment_apply_github>` | `StringLike`. When Apply is enabled, a non-null `environment_apply_github` replaces all branch subjects. |
| Apply (branch) | `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/<branch>` | `StringLike`. Used per configured branch only when Apply is enabled and `environment_apply_github` is null. |

Plan and Apply require the `sts.amazonaws.com` audience and the account's GitHub OIDC provider. Use literal repository/environment names; Plan and Apply use `StringLike`. These policies do not select a particular workflow filename.

Configure deployment-branch restrictions and required reviewers in GitHub separately. This AWS Terraform stack does not create those GitHub controls. A job declaring a GitHub Environment is not proof that reviewers or branch restrictions have been configured.

**Plan** has AWS-managed `ReadOnlyAccess` plus a custom policy that grants `s3:ListBucket` on the state bucket and `s3:GetObject` on all its objects. The custom policy grants `s3:PutObject` and `s3:DeleteObject` only on `*.tflock` objects. It also grants `secretsmanager:GetSecretValue` for secrets under the configured prefix and `secretsmanager:GetRandomPassword` on `*`.

**Apply**, when enabled, has a custom policy that allows reads, writes and deletions across the state bucket. Its AWS-managed `AdministratorAccess` attachment grants broader authority. Workflow approvals control when jobs run. The module sets no IAM permissions boundary on either role.

Both custom policies grant `kms:Decrypt`, `kms:DescribeKey`, `kms:Encrypt` and `kms:GenerateDataKey` on the dedicated state CMK. Plan uses the key to read encrypted state and create encrypted locks. Lambda and Secrets Manager key grants remain optional.

---

## Deployment Order

### Initial Setup

1. Complete `control_plane/state` creation and S3 migration using the [state guide](../state/README.md). The path from the repository root is `bootstrap/control_plane/state`.
2. Review this account root's backend and example inputs, then plan/apply it locally with the intended `control-plane` account identity and repository trust.
3. Record `plan_role_github_arn` and, if enabled, `apply_role_github_arn`. Configure GitHub variables and protections separately; creating an IAM role does not create a supported workflow target.
4. Continue with the account's governance/service roots, not `baseline/`. The control-plane follow-on roots are `organizations` and `identity_center`; use the [platform quickstart](../../../docs/quickstart.md) for their prerequisites and ordering.
5. Keep this account root and its state independent from routine workload retirement/destruction.

There is no workload baseline in this administrative account. Do not apply `baseline/` as a standalone root, copy a workload's Lambda/Secrets Manager CMKs here as a generic bootstrap step, or run the workload-only reconciliation helper with an administrative environment name. Leave the optional Lambda and Secrets Manager CMK inputs null unless this account needs those grants.

Review any `bucket_admin_principals` changes in the separate state root; that input is not declared here. Retain approved administrative principals rather than replacing their list with only a newly created role.

### Local account plan and apply

Run from the repository root with an authorized **local named profile**. Review the existing [backend.tf](backend.tf), complete [state bootstrap/migration](../state/README.md), and populate `bootstrap/control_plane/account/terraform.tfvars` from its example without overwriting an existing configuration. Confirm `environment = "control-plane"`, the intended `primary_region`, GitHub names and IDs, enablement flags, and real state-bucket/CMK ARNs. Example account IDs and key IDs are not deployment values.

The account root pins Terraform **1.17.3** and AWS provider **6.75.0**. Retain its tracked lockfile; do not use an upgrade initialization as part of routine release documentation validation.

Use the full ARN from this account's `tf_state_bucket_cmk_arn` state output for [S3 backend initialization](../../../scripts/bootstrap/README.md#initialize-an-existing-s3-backend), even with OIDC disabled. When OIDC is enabled, supply the same ARN to the account root for IAM. The backend cannot read `terraform.tfvars`.

```bash
export AWS_PROFILE="control-plane"
export AWS_REGION="us-east-1" # Replace with this account stack's service Region.
export AWS_DEFAULT_REGION="$AWS_REGION"
export EXPECTED_ACCOUNT_ID="<EXPECTED-CONTROL-PLANE-ACCOUNT-ID>"
export TF_VAR_tf_state_bucket_cmk_arn="<CONTROL-PLANE-STATE-CMK-ARN>"

(
  set -euo pipefail
  umask 077
  [[ "$EXPECTED_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || {
    echo "Set the expected 12-digit account ID first." >&2
    exit 1
  }
  ACTUAL_ACCOUNT_ID="$(aws sts get-caller-identity \
    --profile "$AWS_PROFILE" --region "$AWS_REGION" \
    --query Account --output text)"
  [[ "$ACTUAL_ACCOUNT_ID" == "$EXPECTED_ACCOUNT_ID" ]] || {
    echo "Wrong AWS account; do not initialize or apply this stack." >&2
    exit 1
  }

  ACCOUNT_DIR="bootstrap/control_plane/account"
  PLAN_FILE="$PWD/${ACCOUNT_DIR}/account-reviewed.tfplan"
  [[ ! -e "$PLAN_FILE" ]] || {
    echo "A saved plan already exists; review it before creating another." >&2
    exit 1
  }
  terraform -chdir="$ACCOUNT_DIR" init -input=false \
    -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
  terraform -chdir="$ACCOUNT_DIR" plan -out="$PLAN_FILE"
  terraform -chdir="$ACCOUNT_DIR" show -no-color "$PLAN_FILE"
)
```

This creates a local review artifact, not a GitHub approval or a checksum-verified workflow artifact. `AWS_REGION` does not override `primary_region` in an account root's Terraform variable files: confirm the resolved Terraform input and environment settings agree before approval. Stop on unexpected creation/deletion, a wrong backend, or a failed command.

Only after reviewing that exact plan, while the same authorized credential context and checkout remain selected:

```bash
terraform -chdir="bootstrap/control_plane/account" apply \
  "$PWD/bootstrap/control_plane/account/account-reviewed.tfplan"
```

Applying a saved plan is a mutating operation and does not ask for a second interactive approval. Do not add new `-var` overrides to the saved-plan apply. Keep plans out of source control and shared logs; securely retain or remove them after the approved operation according to the evidence policy. A changed state or configuration may require a newly reviewed plan.

## Usage

The following is the existing composition inside this root, not an additional module block to paste alongside it. `locals` and data sources are defined in [main.tf](main.tf).

```hcl
module "platform_github_iam" {
  source = "../../../modules/platform_github_iam"
  count  = var.enable_github_oidc ? 1 : 0

  cloud_name      = var.cloud_name
  environment     = var.environment
  owner_github    = var.owner_github
  owner_id_github = var.owner_id_github
  repo_github     = var.repo_github
  repo_id_github  = var.repo_id_github
  name_prefix     = local.name_prefix

  tf_state_bucket_arn     = var.tf_state_bucket_arn
  tf_state_bucket_cmk_arn = var.tf_state_bucket_cmk_arn

  primary_region           = var.primary_region
  account_id               = data.aws_caller_identity.current.account_id
  enable_apply_role_github = var.enable_apply_role_github
  branches_apply_github    = var.branches_apply_github
  environment_apply_github = var.environment_apply_github

  lambda_cmk_arn          = var.lambda_cmk_arn
  secrets_manager_cmk_arn = var.secrets_manager_cmk_arn
}
```

## Inputs

All defaults below are from this root's [variables.tf](variables.tf), not from the example variable file. `cloud_name`, `environment`, and `primary_region` are required even when OIDC is disabled.

| Name | Type | Default | Required | Behavior |
|---|---|---|---|---|
| `cloud_name` | `string` | none | Yes | Naming component; the root derives `name_prefix` as `${cloud_name}-${environment}`. |
| `environment` | `string` | none | Yes | Explicit logical environment; not inferred from the directory. Use `control-plane` for this root and its standard workflow trust. |
| `primary_region` | `string` | none | Yes | Account provider/service Region. Passed to the module from `var.primary_region`. |
| `enable_github_oidc` | `bool` | `false` | No | Controls the entire module instance. False omits the OIDC provider and both roles; changing true to false can plan their deletion. |
| `owner_github` | `string` | `null` | When OIDC enabled | Exact GitHub owner login (organization or user). |
| `owner_id_github` | `string` | `null` | When OIDC enabled | Immutable GitHub owner ID. The IAM module requires a positive decimal string without leading zeros. |
| `repo_github` | `string` | `null` | When OIDC enabled | Exact repository name without the owner. |
| `repo_id_github` | `string` | `null` | When OIDC enabled | Immutable GitHub repository ID. The IAM module requires a positive decimal string without leading zeros. |
| `tf_state_bucket_arn` | `string` | `null` | When OIDC enabled | State-bucket ARN used in IAM permission statements. It does not configure or migrate the Terraform backend. |
| `tf_state_bucket_cmk_arn` | `string` | `null` | When OIDC enabled | The IAM module requires the dedicated state key ARN for Plan and any enabled Apply role. |
| `enable_apply_role_github` | `bool` | `null` | No | Set this flag and `enable_github_oidc` to `true` for the Apply role. The [IAM module](../../../modules/platform_github_iam/variables.tf) treats omission or `null` as `false`. Clearing this flag plans removal of the role, its custom policy and its policy attachments. |
| `branches_apply_github` | `list(string)` | `["main"]` | No | Used for Apply trust only when `environment_apply_github` is null. |
| `environment_apply_github` | `string` | `null` | No | When non-null, becomes the sole Apply environment subject instead of branch subjects. Standard configuration here uses `control-plane`. |
| `lambda_cmk_arn` | `string` | `null` | No | Optional pass-through CMK ARN retained in this account interface. This administrative account has no corresponding workload-baseline reconciliation cycle; leave null unless an actual local requirement exists. |
| `secrets_manager_cmk_arn` | `string` | `null` | No | Optional pass-through CMK ARN retained in this account interface. This administrative account has no corresponding workload-baseline reconciliation cycle; leave null unless an actual local requirement exists. |

The [example variable file](terraform.tfvars.example) is a starting configuration, not an additional defaults layer. Review it before copying; it deliberately enables OIDC and Apply. The root obtains the account ID from `aws_caller_identity`; it does not accept an `account_id` input or infer an expected account from the directory. Use explicit caller verification before any apply.

## Outputs

| Name | Description |
|---|---|
| `plan_role_github_arn` | Plan role ARN when OIDC is enabled; otherwise null. |
| `apply_role_github_arn` | Apply role ARN when both OIDC and Apply are enabled; otherwise null. |

These outputs come from [outputs.tf](outputs.tf). Null root outputs can be absent from `terraform output -json`; absence is not proof that old IAM resources have actually been removed until the relevant plan has been applied and live state checked.

---

## Important Notes

- This stack should **NOT** be destroyed during normal operations
- This is long-lived administrative infrastructure; trust, permissions, and dependencies still need periodic review
- This stack creates the roles GitHub Actions uses to manage Terraform
- Destroying or misconfiguring this stack can break CI/CD access
- Normal infrastructure destroy workflows should target environment stacks (i.e., `baseline`), **NOT** this stack

Do not disable OIDC or its role flags as a substitute for workload retirement. These toggles affect the identities used to manage infrastructure, not workload deletion protection.

---

## CI/CD Behavior

The standalone Terraform Plan supports `control-plane-identity-center` and `control-plane-organizations` through `control-plane-plan`. Export Control Plane Evidence also uses that Plan environment. The account root itself is not in that Plan matrix.

The standard workload Destroy workflow no longer assumes a control-plane role or performs Identity Center cleanup. Legacy persona migrations and customer-owned access cleanup require separate review before retiring dependent workload policies. Keep Identity Center and this account's roles available while shared administrative operations need them; this account root is not a generic workload Apply/Destroy target.

The example account configuration uses environment-based Apply trust. A GitHub job must present the corresponding subject to assume that role. The AWS stack does not configure GitHub Environment reviewers, branch restrictions, repository variables, or workflow permissions.

Set `TF_STATE_BUCKET_CMK_ARN` in `control-plane-plan` to the same state key ARN used by this account root.

---

## State Management

This root has its own saved state, separate from the infrastructure it manages. The tracked [backend.tf](backend.tf) contains:

| Backend setting | Configured value |
|---|---|
| Bucket | `anchorplane-control-plane-state` |
| Key | `control-plane/account.tfstate` |
| Region | `us-east-1` |
| Encryption | `true` |
| Native lockfile | `use_lockfile = true` |

These are the repository's example deployment coordinates, not values derived from `cloud_name`, `environment`, `primary_region`, or `tf_state_bucket_arn`. Review the committed backend for an adopter's actual bucket/key/Region before initializing. Changing an IAM ARN input does not migrate state. A changed backend identity requires a deliberately reviewed migration, not an unreviewed apply into empty state.

The sibling state root provisions its bucket/CMK using `state_region`; this account root's provider uses `primary_region`; the S3 backend independently uses its literal `region`. The Regions may differ intentionally. Keep state IAM permissions and backend identity aligned without treating those Region settings as synonyms.

Each root has its own state and lock file. The custom Plan and Apply policies allow reads across the bucket, so separate keys alone do not isolate access. Moving state away from its own bucket also does not remove the state module's literal `prevent_destroy` guards. See the [state reference](../state/README.md).

---

## When to Modify

Only update this stack when changing:

- Changes to the GitHub owner login, repository name or either numeric ID
- GitHub OIDC trust conditions
- Plan or apply role permissions
- Terraform state access permissions
- GitHub environment names
- Optional KMS permissions required by baseline-created resources

---

## When NOT to Modify

Do not bundle unrelated account/role changes with routine workload edits. This root is not part of workload infrastructure retirement.

Examples of changes that should not require this stack:

- Adding application infrastructure
- Updating networking resources
- Updating security services
- Updating Lambda automation logic
- Ordinary application releases or workload changes that do not alter the account-policy inputs

---

## Validation boundary

Use [control-plane validation](../../../scripts/validation/README.md) with explicit service `AWS_REGION`, expected AWS account, GitHub owner/repository names and IDs, reviewed Identity Center JSON inputs, and `REQUIRE_STATE_STACK_REMOTE=true`. It checks selected state/OIDC and governance foundations after their roots are initialized and applied. It does not prove GitHub reviewer settings, end-user access, or exclusive least-privilege permissions.

An IAM role output is an identifier, not proof that an actual workflow can assume it. Retain the relevant workflow caller identity, trust/policy inspection, exact source revision, and applicable generated evidence separately.

## Summary

The `account` substack represents the Terraform execution plane for GitHub Actions.

It must remain **stable, isolated, and separate** from the infrastructure it manages.

This state boundary keeps normal workload resource graphs separate from their CI/CD identities. Safe operation still depends on reviewed IAM authority, correct backend/account selection, configured GitHub protections, and the lifecycle of each dependent stack.
