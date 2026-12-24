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

Use an authenticated shell. Set `EXPECTED_ACCOUNT_ID`, `STATE_BUCKET`, `STATE_REGION`
and `TF_VAR_tf_state_bucket_cmk_arn` from the verified target. Set `STATE_KEY` to
the exact object key for one root. The example below reads metadata only.

| Account | Default-workspace state keys |
| --- | --- |
| Each of `dev`, `staging`, `prod` | `bootstrap/state/<env>.tfstate`, `bootstrap/account/<env>.tfstate`, `baseline/<env>.tfstate` |
| Dev application | `applications/synthetic/dev.tfstate` |
| Control plane | `control-plane/state.tfstate`, `control-plane/account.tfstate`, `control-plane/organizations.tfstate`, `control-plane/identity-center.tfstate` |
| Security operations | `security-operations/state.tfstate`, `security-operations/account.tfstate`, `security-operation/security-services.tfstate` |

The singular `security-operation/` prefix is intentional for the existing
[security services backend](../bootstrap/security_operations/security_services/backend.tf).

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

## Troubleshooting and recovery

| Finding | Operator action |
| --- | --- |
| Missing object, wrong account or unexpected resource addresses | Stop. Check the literal backend coordinates, workspace and state owner. A 403 can hide a missing key. Confirm existence with authorized listing and version history before any initialization or recovery. |
| Lock creation or state write denied | Check the full key ARN and both required request headers. Verify the [S3 and KMS permissions](https://developer.hashicorp.com/terraform/language/backend/s3) and key policy. The [GitHub Plan role](../modules/platform_github_iam/README.md#plan-authority) needs state reads and lock read, write and delete access. Bucket administrators are also subject to the write denies. Do not disable locking or weaken the policy. |
| Current lock remains | Confirm the owner and operation status before recovery. A retained noncurrent lock version is normal. Never delete an active lock or use force-unlock to bypass another writer. |
| Wrong CMK or unavailable key | Stop writes. Confirm the intended account and key, access to the original key, and the key's enabled state. Restore authorized access before attempting recovery. |
| Failed state persistence or suspected corruption | Pause other writers. Secure any local recovery state and identify the last good S3 version. Compare lineage, serial and resource ownership in a private session. Review intervening AWS changes before an approved restore. Preserve the current version, use the intended CMK on the recovered write, then repeat the object, read and plan checks. |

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
For a fresh inventory, paginate `list-object-versions`, separate exact keys and
current versions from older ones, and check each data version by ID. Listing
only the configured keys misses former locations.

The existing seven-day lifecycle rule aborts incomplete multipart uploads only.
Completed versions can persist indefinitely. [#1069](https://github.com/jcub-i0/terraform-secure-baseline/issues/1069)
tracks configurable retention and separately approved retirement of former keys.
The proposed seven-day recovery window for these accounts is not active.
No historical cleanup or bulk re-encryption was performed for #979.
