# Terraform state encryption

Each account has a versioned S3 bucket and a dedicated customer-managed KMS key (CMK). The [bucket policy](../modules/state/README.md#bucket-policy-controls) requires **`aws:kms` and the full state key ARN** on every write, including native `.tflock` files. This applies to bucket administrators too. With `encrypt = true` alone, Terraform can request SSE-S3 (`AES256`) even when the bucket defaults to SSE-KMS.

## Prepare the writers

| Situation | Action |
| --- | --- |
| New state root | Start locally and follow the [initial migration](../scripts/bootstrap/README.md#state-stack-migration). The helper reads `tf_state_bucket_cmk_arn` from local state. |
| Existing state root | Confirm the authoritative backend before restoring an ignored `backend.tf`. [Verify the migration](../scripts/bootstrap/README.md#verify-an-existing-migration) with the full key ARN. |
| Other remote roots | [Initialize each backend](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) with `-backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"`. The [dev application](../applications/synthetic/dev/README.md#initialize-the-application-backend) also takes its bucket at initialization. |
| GitHub Actions | Set `TF_STATE_BUCKET_CMK_ARN` in the appropriate [GitHub Environments](quickstart.md#configure-github-environments). Check Plan, Apply, Destroy, evidence and reconciliation jobs, including older workflow revisions. |

When adding only `kms_key_id` to an existing checkout, keep the same backend location and use `init -reconfigure`. Regenerate saved plans. **Stop on a migration prompt or unexpected empty state.** Reconfiguration leaves objects at their existing keys.

For an existing bucket adopting enforcement, verify reads and a locked plan from each writer first. A policy-only state-root plan should show one in-place bucket policy update. After approved Apply, verify the new state version, lock release and a clean state-root plan. Avoid deploying workloads solely to rewrite state.

## Verify an existing backend

Confirm the account, bucket, backend Region, exact key and workspace with the state owner before initialization. The [tracked backends](architecture-overview.md#remote-state-layout) use `us-east-1` and the `default` workspace. The workload service Region can differ.

Every bucket below uses `bootstrap/backend.tfstate` for migrated state storage and `bootstrap/account.tfstate` for account access. These are configured locations. A root may have no deployed resources.

| Account | Configured bucket | Additional object keys |
| --- | --- | --- |
| Dev | `anchorplane-dev-state` | `foundation.tfstate`, `applications/synthetic.tfstate` |
| Staging | `anchorplane-staging-state` | `foundation.tfstate` |
| Prod | `anchorplane-prod-state` | `foundation.tfstate` |
| Control plane | `anchorplane-control-plane-state` | `bootstrap/organizations.tfstate`, `bootstrap/identity-center.tfstate` |
| Security operations | `anchorplane-security-operations-state` | `bootstrap/security-services.tfstate` |

The dev foundation and application lock their own objects independently. Coordinate changes to shared resources and verify access to each backend separately.

### Check the current state object

Use Bash, AWS CLI and `jq`. Set `EXPECTED_ACCOUNT_ID`, `STATE_BUCKET`, `STATE_REGION` and `TF_VAR_tf_state_bucket_cmk_arn` from the verified target. Set `STATE_KEY` to the exact object key for one root. This reads metadata only.

```bash
(
  set -euo pipefail
  cmk=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}
  caller=$(aws sts get-caller-identity --region "${STATE_REGION:?}" --query Account --output text)
  [[ "$caller" == "${EXPECTED_ACCOUNT_ID:?}" ]] || { echo "Wrong AWS account" >&2; exit 1; }
  aws s3api head-object --region "$STATE_REGION" --bucket "${STATE_BUCKET:?}" \
    --expected-bucket-owner "$EXPECTED_ACCOUNT_ID" --key "${STATE_KEY:?}" --output json |
    jq -e --arg cmk "$cmk" '
      {VersionId,ServerSideEncryption,CorrectCMK:(.SSEKMSKeyId == $cmk)} |
      if (.VersionId // "") != "" and .VersionId != "null" and
         .ServerSideEncryption == "aws:kms" and .CorrectCMK
      then . else error("Unexpected state metadata: \(.)") end
    '
)
```

Require a version ID, `aws:kms` and `CorrectCMK: true`. Record the version privately. Confirm Terraform can decrypt and read the expected state. An empty resource list can be correct after teardown.

### Check the lock from this run

1. Before an authorized plan, record the newest data version ID for the exact `<STATE_KEY>.tflock` key, or its absence. Use `list-object-versions` and distinguish data versions from delete markers.
2. Run the plan with locking enabled and no competing writers. Confirm the current lock is gone afterward.
3. Find the new lock version. Repeat the metadata check using the lock key and `--version-id` for that version. An older lock cannot establish this run's encryption.

Keep state, lock contents, binary plans and cached backend metadata out of shared logs.

## State version retention

The [state module](../modules/state/README.md#noncurrent-version-retention) always aborts incomplete multipart uploads after seven days. By default, `noncurrent_version_retention_days = null` leaves completed versions in place. The owner selected **seven days** for the five qualification accounts in [#1069](https://github.com/jcub-i0/anchorplane/issues/1069). Each account opts in separately.

**Expiration covers every key in the bucket**, including application state, former paths and locks. Current state and active locks remain. S3 removes an expired delete marker only when it is the sole remaining version.

[S3 counts days](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html) from the write or deletion that made a version noncurrent and rounds up to midnight UTC. Older versions can qualify immediately when you enable or shorten retention. [Expiration is asynchronous and permanent](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-expire-general-considerations.html). Only an independent copy can recover a permanently deleted version.

1. Confirm the inventory and recovery window with every backend owner. Set the approved days in the account's private state-root `terraform.tfvars`.
2. For a retention-only plan, expect one in-place update to `module.state.aws_s3_bucket_lifecycle_configuration.state`.
3. After approved Apply, verify both lifecycle rules and repeat the [state and lock checks](#verify-an-existing-backend) for every active backend.

### Retire a former backend key

1. Check active roots, workspaces and external consumers. Preserve empty active states. Obtain approval for the exact account, bucket and keys.
2. Confirm versioning is enabled and all writers have stopped using the key. Leave current delete markers alone. For an approved current object, use an [ordinary delete without a version ID](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html). Avoid bulk or permanent deletion.
3. Confirm a delete marker became current. The preceding version now follows the noncurrent retention policy.

## Troubleshooting and recovery

| Finding | Operator action |
| --- | --- |
| Missing object, wrong account or unexpected addresses | Stop. Confirm the backend, workspace and owner. A 403 can hide a missing key. Check authorized listings and version history. |
| Lock or state write denied | Verify both encryption headers, [backend permissions](https://developer.hashicorp.com/terraform/language/backend/s3) and key policy. The [Plan role](../modules/platform_github_iam/README.md#plan-authority) needs state reads and lock reads, writes and deletes. Keep locking and encryption enforced. |
| Current lock remains | Confirm the operation and owner. Never delete an active lock or force-unlock another writer. Retained older lock versions are normal. |
| Wrong or unavailable CMK | Pause writes. Verify the account, key ARN and enabled state. Restore authorized access to the original key. |
| Failed persistence or suspected corruption | Pause writers and secure any local recovery state before choosing a version. |

### Restore a previous state version

1. Pause all writers and confirm there is no active lock. Verify the exact account, bucket, key and workspace. S3 operations bypass Terraform locking.
2. With the state owner, compare the candidate version's lineage, serial and resource ownership against intervening infrastructure changes.
3. With approval, [copy that version to the same key](https://docs.aws.amazon.com/AmazonS3/latest/userguide/RestoringPreviousVersions.html) using `aws:kms` and the full state CMK ARN. Preserve prior versions. Never restore a `.tflock` object.
4. Verify the new current version, [encryption, reads and locking](#verify-an-existing-backend). Review the plan before resuming writes. Restoring state leaves infrastructure unchanged.

### Correct an existing SSE-S3 object

Backend and policy changes leave existing versions untouched. For a current object reporting `AES256`, review the correction separately.

1. Pause writers. Confirm versioning, no active lock, the exact object and current version ID, and the intended state CMK.
2. With explicit approval, use [S3 UpdateObjectEncryption](https://docs.aws.amazon.com/AmazonS3/latest/userguide/update-sse-encryption.html) on that version with the full CMK ARN and S3 Bucket Keys enabled. This in-place update requires `s3:UpdateObjectEncryption` and the documented KMS permissions, including `kms:ReEncrypt*`.
3. Check the current object again. Require the **same version ID**, `aws:kms` and the exact intended CMK. Stop on any ambiguity. Verify Terraform reads and lock handling.

## Qualification record for #979

The 2026-12-24 read-only inventory for [#979](https://github.com/jcub-i0/anchorplane/issues/979) covered five accounts. All 17 configured current objects and the newest retained lock for each used the intended account CMK. All five buckets had versioning, the expected encryption defaults and both write denies. No current locks remained.

Applying the approved bucket policy in each account created a new version of that account's bootstrap state object. Operators updated 11 other current state objects in place and verified that their version IDs stayed the same. The dev synthetic application object already used the intended CMK.

| Account | Current objects on intended CMK | Older versions of those keys on SSE-S3 | Older versions on intended CMK |
| --- | ---: | ---: | ---: |
| Dev | 4 | 3,203 | 1 |
| Staging | 3 | 642 | 0 |
| Prod | 3 | 718 | 0 |
| Control plane | 4 | 146 | 0 |
| Security operations | 3 | 26 | 0 |
| **Total** | **17** | **4,735** | **1** |

The permissions review covered local operators and GitHub roles. GitHub Plan at `4fc2d495` authenticated through OIDC, initialized the backend, validated and planned with locking enabled for all six workflow targets. Dev, staging and prod planned additions only. Organizations, Identity Center and security services had clean plans. No workload was deployed. Qualification did not exercise GitHub Apply or Destroy, concurrent lock contention or a fresh synthetic application plan after teardown. Object metadata alone cannot establish state lineage or resource ownership.

Separate from those 17 paths, former backend keys held **11 current objects** and **381 noncurrent versions** on SSE-S3. Of 10,372 retained lock versions, 10,329 used SSE-S3 and 43 used the intended CMKs. Delete markers are excluded. To reproduce the encryption inventory, paginate `list-object-versions`, separate exact keys and current versions from older ones, and check each data version by ID. Listing only the configured keys misses former locations.

At the time of #979, the only lifecycle rule aborted incomplete multipart uploads after seven days. No historical cleanup or bulk re-encryption was performed for #979. [State version retention](#state-version-retention) and retirement of former keys are separate operations.
