# Terraform State Storage

Creates one versioned S3 bucket and a dedicated KMS key per account. The control plane, security operations, dev, staging and prod each have a [state root](../../docs/architecture-overview.md#terraform-state-architecture). Each consuming root configures its own backend, distinct object key and native S3 locking with `use_lockfile = true`.

**Protect active state.** The bucket and key both set `prevent_destroy = true`. Workload retirement leaves these guards in place. Before any separately approved state retirement, move every dependent root, including the state root itself, to independent storage. Preserve recoverable backups and key access. Moving state does not remove the guards.

## Inputs and outputs

The [state roots](../../bootstrap/dev/state/main.tf) supply the [module inputs](variables.tf) and configure their AWS provider with `state_region`. Changing that Region does not migrate an existing backend.

| Input | Use |
| --- | --- |
| `name_prefix` | Required. Roots derive `<cloud_name>-<environment>` for the bucket `<name_prefix>-state` and alias `alias/<name_prefix>/state-cmk`. |
| `cloud_name`, `environment` | Module defaults are `"anchorplane"` and `"dev"`. Resources use the supplied prefix for names and `environment` for tags. |
| `account_id` | Required by the key policy. Roots use `data.aws_caller_identity.current.account_id`. |
| `bucket_admin_principals` | Required list of IAM principal ARNs. The roots require at least one. |
| `noncurrent_version_retention_days` | Defaults to `null`. Set a positive whole number to expire older versions. |

[Outputs](outputs.tf) are `tf_state_bucket_name`, `tf_state_bucket_arn` and `tf_state_bucket_cmk_arn`. The roots also export `account_id`.

## Storage safeguards

[Terraform](main.tf) enables all four public access blocks, `BucketOwnerEnforced` ownership, SSE-KMS and S3 Bucket Keys. The key rotates automatically and has a 30-day deletion window. Its policy grants the account principal `kms:*` and restricts the S3 service grant by caller account and regional `kms:ViaService`.

### Bucket policy controls

The bucket policy restricts changes to the policy itself, versioning and default encryption. `bucket_admin_principals` exempts listed principals from those denies without granting access.

**Every object write**, including state and `.tflock` files, must request `aws:kms` and the full ARN of this bucket's state key. These denies also apply to administrators. Bucket defaults and `encrypt = true` alone are insufficient. [Prepare every writer](../../docs/terraform-state-encryption.md#prepare-the-writers) before enforcing the policy. Existing versions retain their original encryption.

### Noncurrent version retention

The bucket always aborts incomplete multipart uploads after seven days. With `noncurrent_version_retention_days = null`, completed versions have no lifecycle expiration.

Enabling retention permanently deletes eligible noncurrent versions across **all keys**, including application state, locks and former paths. It also removes expired delete markers. These rules leave current state and active locks intact. Older versions can qualify immediately when you enable or shorten the window. Review [recovery needs](../../docs/terraform-state-encryption.md#state-version-retention) for every root first.

## Bootstrap and verification

1. **New state root** — Start with local state. After creating the bucket and key, follow the [migration procedure](../../scripts/bootstrap/README.md#state-stack-migration). The helper reads the key ARN from local state and generates the ignored `backend.tf` from the tracked template.
2. **Existing backend** — [Initialize each root](../../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) with the verified state key ARN as `kms_key_id`. Confirm the account, bucket, object key, workspace and backend Region before initialization.
3. **Verification** — The migration helper's [`--verify-only` mode](../../scripts/bootstrap/README.md#verify-an-existing-migration) uses the backend Region for `AWS_REGION` and requires `TF_VAR_tf_state_bucket_cmk_arn`. It initializes Terraform locally. Check [object encryption and lock handling](../../docs/terraform-state-encryption.md#verify-an-existing-backend) separately.
