# Anchorplane bootstrap

Start in the [control plane](control_plane/README.md), configure [security operations](security_operations/README.md), then bootstrap each workload. Each link below opens an independent Terraform root. Run local commands from the repository root.

| AWS account | Backend storage | GitHub access | Other bootstrap roots |
| --- | --- | --- | --- |
| Management | [State](control_plane/state/README.md) | [Account](control_plane/account/README.md) | [Organizations](control_plane/organizations/README.md), [Identity Center](control_plane/identity_center/README.md) |
| Security operations | [State](security_operations/state/README.md) | [Account](security_operations/account/README.md) | [Security services](security_operations/security_services/README.md) |
| Dev | [State](dev/state/README.md) | [Account](dev/account/README.md) | — |
| Staging | [State](staging/state/README.md) | [Account](staging/account/README.md) | — |
| Prod | [State](prod/state/README.md) | [Account](prod/account/README.md) | — |

## Before you start

**Initial bootstrap.** Use an existing, approved administrative role in each target account. Keep independent administrative access while configuring and verifying [Identity Center assignments](control_plane/identity_center/README.md). Anchorplane leaves management account access and group membership to your organization. Workload administrator assignments are optional and default to disabled.

**Routine access.** [Sign in through IAM Identity Center](../docs/quickstart.md#sign-in-with-iam-identity-center) using the profile for the account and permission set you need. Use a separate shell per account and clear conflicting credentials. Export `AWS_PROFILE` and the intended `AWS_REGION`. Set `EXPECTED_ACCOUNT_ID` from an independent record. Confirm the account and assumed role before initialization and again before applying.

```bash
(
  set -euo pipefail
  : "${AWS_PROFILE:?Select the target profile}" "${AWS_REGION:?Set the target Region}"
  : "${EXPECTED_ACCOUNT_ID:?Set the reviewed account ID}"
  [[ "$EXPECTED_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || exit 1
  caller="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --region "$AWS_REGION" --output json)"
  jq -e --arg id "$EXPECTED_ACCOUNT_ID" 'select(.Account == $id) | {Account,Arn}' <<< "$caller"
)
```

**Stop on any mismatch.** Review each root's tracked backend or template and private `terraform.tfvars`. Replace sample IDs, ARNs and repository details without overwriting existing inputs. Keep credentials, state, backups and saved plans private. All 13 roots pin Terraform `1.17.3` and AWS provider `6.75.0`. Use the committed lockfiles.

## State setup

Each account has its own versioned bucket and KMS key. The [state module](../modules/state/README.md) protects both with `prevent_destroy`. State roots use `state_region`. The migration helper uses that backend Region for `AWS_REGION`. For service roots and validators, switch `AWS_REGION` back to the service Region.

### New state root

1. Confirm this is a new deployment. Check `cloud_name`, `environment`, `state_region` and `bucket_admin_principals`. Match the derived bucket to `backend.tf.migrated.example`. For a role, supply its full [IAM role ARN](https://docs.aws.amazon.com/singlesignon/latest/userguide/referencingpermissionsets.html), including the path. The STS session ARN printed above is temporary and will not match the [bucket policy](../modules/state/README.md#bucket-policy-controls). Admin exceptions grant no access by themselves.
2. Leave `backend.tf` absent. Follow the [local bootstrap and migration procedure](../scripts/bootstrap/README.md#state-stack-migration) for the selected account. Review the local plan and obtain approval before creating the bucket and key.
3. Record `account_id`, `tf_state_bucket_name`, `tf_state_bucket_arn` and `tf_state_bucket_cmk_arn`. The helper backs up local state, creates the ignored `backend.tf` and migrates to `bootstrap/backend.tfstate`. If interrupted, establish which state is authoritative before retrying.

### Existing state and dependent roots

- On a fresh checkout, confirm migration independently before restoring the ignored `backend.tf` from its reviewed template. Export the verified key ARN as `TF_VAR_tf_state_bucket_cmk_arn` and [verify the migration](../scripts/bootstrap/README.md#verify-an-existing-migration) with `--verify-only`.
- [Initialize each root](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) with the full key ARN as `kms_key_id`, including when OIDC is disabled. Each backend uses a distinct object key and `use_lockfile = true`. Check the account, bucket, Region, key and default workspace. Stop if initialization requests an unexpected migration or an existing deployment shows empty state.
- Verify [state and lock encryption](../docs/terraform-state-encryption.md#verify-an-existing-backend). `noncurrent_version_retention_days` defaults to `null`. Enabling or shortening it can permanently expire older versions across every root in the bucket. Review [recovery needs](../docs/terraform-state-encryption.md#state-version-retention) first.

## Review a remote root

After the account and backend checks, set `ROOT_DIR` to the selected root, such as `bootstrap/control_plane/organizations`. Use its private inputs and verified state key ARN.

```bash
(
  set -euo pipefail
  umask 077
  : "${AWS_PROFILE:?Select the verified profile}" "${AWS_REGION:?Set the target Region}"
  : "${TF_VAR_tf_state_bucket_cmk_arn:?Set the state key ARN}"
  [[ -f "${ROOT_DIR:?Select a bootstrap root}/backend.tf" ]] || exit 1
  export AWS_DEFAULT_REGION="$AWS_REGION"
  terraform -chdir="$ROOT_DIR" init -input=false -lockfile=readonly \
    -backend-config="kms_key_id=$TF_VAR_tf_state_bucket_cmk_arn"
  [[ "$(terraform -chdir="$ROOT_DIR" workspace show)" == default ]] || exit 1
  plan_dir="$(mktemp -d)"
  terraform -chdir="$ROOT_DIR" plan -input=false -out="$plan_dir/review.tfplan"
)
```

Stop on unexpected resources, replacements or deletions. Keep the saved plan private. Apply only the approved plan from the same revision, account and workspace. Use the dedicated [reconciliation procedure](#reconciliation-and-evidence) for workload key grants.

## Account setup

The account root uses `bootstrap/account.tfstate`. Set `cloud_name`, `environment` and service `primary_region`. Review existing provider and role ownership before enabling GitHub access. Keep an independent administrative path.

1. `enable_github_oidc` defaults to `false`. Enabling it creates the GitHub provider and Plan role. Supply the [owner and repository names and numeric IDs](../docs/quickstart.md#github-oidc-prerequisites) plus both state ARNs. Use the same key ARN for backend initialization and IAM.
2. Review [trust and permissions](../modules/platform_github_iam/README.md#oidc-trust-selection). Plan reads state throughout the account bucket and can write and delete `*.tflock` files. Setting `enable_apply_role_github = true` grants **AdministratorAccess** to Apply. Set `environment_apply_github` for Environment trust. A null value selects branch trust instead.
3. Review the full account plan before applying any approved changes. Configure GitHub Environments, branch restrictions, reviewers and role variables separately. Disabling OIDC or clearing an enabled role can remove access.

## Workload accounts

For `dev`, `staging` and `prod`, keep `TF_STATE_BUCKET_CMK_ARN` identical in `<env>-plan` and `<env>`. Use `PLAN_ROLE_GITHUB_ARN` in the former and `APPLY_ROLE_GITHUB_ARN` in the latter. Set both roles up before relying on the protected workflows.

For image publishing, enable `enable_image_publisher_role_github` and set `branches_image_publisher_github`. Store `IMAGE_PUBLISHER_ROLE_GITHUB_ARN` and the same approved branches as a JSON array in `BRANCHES_IMAGE_PUBLISHER_GITHUB` in `<env>-plan`. The [publisher job](../.github/workflows/deploy-application.yml) uses an exact branch subject without a GitHub Environment.

### Reconciliation and evidence

Choose [account reconciliation](../scripts/bootstrap/README.md#workload-account-reconciliation) by foundation state. Application deployments and removals have independent state.

| Foundation | Account policy review |
| --- | --- |
| Deployed or rebuilt | Reconcile `lambda_cmk_arn` and `secrets_manager_cmk_arn` against current outputs in both Plan and Apply policies. |
| Successfully destroyed | Use [destroyed mode](../scripts/bootstrap/README.md#after-a-foundation-destroy) to remove only obsolete workload key grants. Preserve state access, bootstrap roles and the provider. |
| Partial or uncertain destruction | Stop and confirm ownership, state version and the last operation. Missing outputs alone cannot establish destruction. |

Follow the [bootstrap input checklist](../docs/validation-checklist.md#control-plane-and-workload-bootstrap-inputs). Set `REQUIRE_STATE_STACK_REMOTE=true` and `STRICT_WORKLOAD_CMK_POLICY_CHECKS=true`. Use [strict publisher validation](../scripts/validation/README.md#strict-publisher-enabled-release-validation) when enabled.

The [evidence workflow](../.github/workflows/export-bootstrap-evidence.yml) assumes a deployed foundation. After confirmed destruction, use `EXPECTED_WORKLOAD_STATE=destroyed` and retain the [direct validator or reconciliation result](../scripts/validation/README.md#verify-a-destroyed-foundation).

[Workload retirement](../docs/production-retirement.md) leaves bootstrap roots in place. Never retire a bucket that still holds active state, including its own.
