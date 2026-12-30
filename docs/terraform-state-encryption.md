# Terraform state encryption

Each account uses its own S3 bucket and dedicated customer-managed KMS key (CMK).
Use the full `tf_state_bucket_cmk_arn` from that account's state root for both
the state object and its native S3 lock. With `encrypt = true` alone, Terraform
can explicitly request SSE-S3 (`AES256`) even when the bucket defaults to SSE-KMS.

## Prepare the writers

For a new state root, start locally and follow the [initial migration procedure](../scripts/bootstrap/README.md#state-stack-migration).
The helper reads the key ARN from local state. For an existing S3 backend, keep
the account, bucket, Region, object key and workspace unchanged.

1. Confirm the caller and the recorded state-root outputs. Use the backend Region, which can differ from the workload Region. Check the exact object key in the selected root's backend file (for example, the [dev state template](../bootstrap/dev/state/backend.tf.migrated.example)). Confirm that the expected state exists before initializing. The documented paths use the `default` workspace.
2. [Initialize each remote root](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) with `-backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"`. Use `-reconfigure` for an existing checkout when only this setting changes. The [synthetic application](../applications/synthetic/dev/README.md#initialize-the-application-backend) also takes its bucket at initialization. Stop if Terraform proposes moving state.
3. Set [GitHub Environment variables](quickstart.md#phase-9---configure-github-environment-variables-skip-if-not-using-github-oidc) for the same account. Check every writer, including evidence and reconciliation jobs, older workflow refs and local checkouts. Discard stale saved plans and review newly generated plans after a backend change.
4. Verify reads and a normal locked plan before enabling the [bucket write policy](../modules/state/README.md#bucket-policy-controls). Review the state-root plan separately. If the only intended change is enforcement, expect one in-place bucket policy update. After an approved apply, verify the resulting state version, a clean state-root plan and lock release. Never deploy a workload just to rewrite its state.

## Verify an existing backend

The bucket identifies the account and the object key identifies the Terraform root. In the `default` workspace, all five accounts use `bootstrap/backend.tfstate` for the migrated state root and `bootstrap/account.tfstate` for the account root. The table lists the additional keys for each bucket.

| Account | Configured bucket | Additional object keys |
| --- | --- | --- |
| Dev | `anchorplane-dev-state` | `foundation.tfstate`, `applications/synthetic.tfstate` |
| Staging | `anchorplane-staging-state` | `foundation.tfstate` |
| Prod | `anchorplane-prod-state` | `foundation.tfstate` |
| Control plane | `anchorplane-control-plane-state` | `bootstrap/organizations.tfstate`, `bootstrap/identity-center.tfstate` |
| Security operations | `anchorplane-security-operations-state` | `bootstrap/security-services.tfstate` |

These are the [tracked backend locations](architecture-overview.md#remote-state-layout). The [synthetic application](../applications/synthetic/dev/README.md#initialize-the-application-backend) receives the dev bucket during initialization. Its state and lock are independent of the foundation.

**Before initializing an existing deployment**, confirm the actual bucket, Region, object key and workspace with the state owner. Changing a template or running `init -reconfigure` does not move state. Stop if the recorded location differs from the configuration. An unused key can make an existing deployment appear empty.

In an authenticated shell, set `EXPECTED_ACCOUNT_ID`, `STATE_BUCKET`, `STATE_REGION` and `TF_VAR_tf_state_bucket_cmk_arn` from the verified target. Set `STATE_KEY` to the exact S3 object key for one root. The following command reads metadata only.

```bash
(
  set -eu
  cmk=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}
  caller=$(aws sts get-caller-identity --region "${STATE_REGION:?}" --query Account --output text)
  [[ "$caller" == "${EXPECTED_ACCOUNT_ID:?}" ]] || { echo "Wrong AWS account" >&2; exit 1; }
  aws s3api head-object --region "$STATE_REGION" --bucket "${STATE_BUCKET:?}" \
    --expected-bucket-owner "$EXPECTED_ACCOUNT_ID" --key "${STATE_KEY:?}" \
    --query "{Version:VersionId,Encryption:ServerSideEncryption,CorrectCMK:SSEKMSKeyId == '$cmk'}" --output table
)
```

Record the version ID privately and require **`aws:kms` and `True`**. A successful
HEAD request alone does not exercise Terraform's decryption or write permissions.
Confirm that Terraform can read the expected state. An empty resource list can
be correct after teardown.

For lock evidence, record the newest version ID for the exact `<STATE_KEY>.tflock`
key before an authorized plan. Run with locking enabled and no competing writers.
Afterward, verify there is no current lock. Use `list-object-versions` to find the
new lock version and repeat the HEAD check with the lock key and `--version-id`.
Compare with the previous ID so an older lock cannot stand in for this run.
Keep state, lock bodies, raw plans and cached backend metadata out of shared logs.

## State version retention

The [state module](../modules/state/README.md#noncurrent-version-retention) always
aborts incomplete multipart uploads after seven days. By default,
`noncurrent_version_retention_days = null` leaves completed versions alone.
The owner selected **seven days** for the five qualification accounts in
[#1069](https://github.com/jcub-i0/terraform-secure-baseline/issues/1069).
Each account must opt in separately. Choose a window that meets your own
recovery needs.

The optional rule covers **every key in the bucket**, including independent
application backends, former paths and native locks. It never expires current
state or active locks by age. S3 removes an expired delete marker only when
it is the sole remaining version of a key.

[S3 counts days](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html)
from the write or delete marker that made a version noncurrent and rounds
eligibility up to midnight UTC. **Older versions can qualify immediately**
when you enable or shorten the window. [Expiration is asynchronous and permanent](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-expire-general-considerations.html).
Do not rely on a processing delay for recovery.

Before opting in, confirm the bucket contents and recovery needs with the
owners of all affected backends. Set the approved number of days in that
account's local state-root `terraform.tfvars`. For a retention-only change,
expect one in-place update to `module.state.aws_s3_bucket_lifecycle_configuration.state`.
After applying, verify both lifecycle rules and repeat the [CMK, read and
locking checks](#verify-an-existing-backend) for every active backend.

### Retire a former backend key

1. Check the exact account, bucket and key against active roots, workspaces
   and external consumers. Preserve empty active states. Get owner approval for
   the exact retirement list.
2. Confirm versioning is enabled and no writers still use the key. Leave keys
   with a current delete marker alone. For each approved current object, use
   an [ordinary delete without a version ID](https://docs.aws.amazon.com/AmazonS3/latest/userguide/DeletingObjectVersions.html).
   Avoid bulk or permanent version deletion.
3. Confirm that a delete marker became current. The preceding version becomes
   noncurrent at deletion and follows the bucket's retention policy.

## Troubleshooting and recovery

| Finding | Operator action |
| --- | --- |
| Missing object, wrong account or unexpected resource addresses | Stop. Check the literal backend coordinates, workspace and state owner. A 403 can hide a missing key. Confirm existence with authorized listing and version history before any initialization or recovery. |
| Lock creation or state write denied | Check the full key ARN and both required request headers. Verify the [S3 and KMS permissions](https://developer.hashicorp.com/terraform/language/backend/s3) and key policy. The [GitHub Plan role](../modules/platform_github_iam/README.md#plan-authority) needs state reads and lock read, write and delete access. Bucket administrators are also subject to the write denies. Do not disable locking or weaken the policy. |
| Current lock remains | Confirm the owner and operation status before recovery. A retained noncurrent lock version is normal. Never delete an active lock or use force-unlock to bypass another writer. |
| Wrong CMK or unavailable key | Stop writes. Confirm the intended account and key, access to the original key, and the key's enabled state. Restore authorized access before attempting recovery. |
| Failed state persistence or suspected corruption | Pause writers, secure any local recovery state and follow the [state version recovery procedure](#restore-a-previous-state-version). |

### Restore a previous state version

1. Pause all writers and confirm there is no active lock. Verify the account, bucket, exact state key and workspace. An S3 copy does not acquire a Terraform lock.
2. Identify a known-good version while it is still available. Privately compare lineage, serial, resource ownership and intervening infrastructure changes with the state owner.
3. With approval, [copy that specific version to the same key](https://docs.aws.amazon.com/AmazonS3/latest/userguide/RestoringPreviousVersions.html) as a new current version. Specify `aws:kms` and the full ARN of the intended state CMK. Preserve the prior version and never restore a `.tflock` object.
4. [Verify encryption, readability and locking](#verify-an-existing-backend). Review the resulting plan before resuming normal operations. Restoring state does not reverse infrastructure changes.

Once S3 permanently deletes a version, extending or disabling retention cannot
bring it back. Recovery of that version requires an independent copy.

### Correct an existing SSE-S3 object

Initialization and policy changes leave existing versions untouched. If a
current object still reports `AES256`, review the correction separately.

1. Pause writers and verify the exact key, versioning, absence of an active lock, current version ID and intended state CMK. The S3 operation does not acquire a Terraform lock.
2. With explicit approval, use [S3 UpdateObjectEncryption](https://docs.aws.amazon.com/AmazonS3/latest/userguide/update-sse-encryption.html) for that version ID with the full CMK ARN and S3 Bucket Keys enabled. This updates encryption in place. The operator needs `s3:UpdateObjectEncryption` and the documented KMS permissions, including `kms:ReEncrypt*`. Normal backend grants alone may be insufficient.
3. Check the **current** object again. Require the same version ID, `aws:kms` and the exact intended CMK. Stop on a version change or any ambiguous result. Verify Terraform readability and lock handling. An ordinary Terraform state write creates a new version in a versioned bucket.

## Qualification record for #979

The 2026-12-24 read-only inventory for [#979](https://github.com/jcub-i0/terraform-secure-baseline/issues/979)
covered five accounts. All 17 configured current objects and the newest retained
lock for each used the intended account CMK. All five buckets had versioning,
the expected encryption defaults and both write denies. No current locks remained.

Applying the approved bucket policy in each account created a new version
of that account's bootstrap state object. Operators updated 11 other current
state objects in place and verified that their version IDs stayed the same.
The dev synthetic application object already used the intended CMK.

| Account | Current objects on intended CMK | Older versions of those keys on SSE-S3 | Older versions on intended CMK |
| --- | ---: | ---: | ---: |
| Dev | 4 | 3,203 | 1 |
| Staging | 3 | 642 | 0 |
| Prod | 3 | 718 | 0 |
| Control plane | 4 | 146 | 0 |
| Security operations | 3 | 26 | 0 |
| **Total** | **17** | **4,735** | **1** |

The permissions review covered local operators and GitHub roles. GitHub Plan
at `4fc2d495` authenticated through OIDC, initialized the backend,
validated and planned with locking enabled for all six workflow targets.
Dev, staging and prod planned additions only. Organizations, Identity Center and
security services had clean plans. No workload was deployed. Qualification
did not exercise GitHub Apply or Destroy, concurrent lock contention or a fresh
synthetic application plan after teardown. Object metadata alone cannot
establish state lineage or resource ownership.

Separate from those 17 paths, former backend keys held **11 current objects**
and **381 noncurrent versions** on SSE-S3. Of 10,372 retained lock versions,
10,329 used SSE-S3 and 43 used the intended CMKs. Delete markers are excluded.
To reproduce the encryption inventory, paginate `list-object-versions`, separate
exact keys and current versions from older ones, and check each data version by
ID. Listing only the configured keys misses former locations.

At the time of #979, the only lifecycle rule aborted incomplete multipart
uploads after seven days. No historical cleanup or bulk re-encryption was
performed for #979. [State version retention](#state-version-retention) and
retirement of former keys are separate operations.
