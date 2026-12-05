# Protected release operator

This workflow initializes and recovers the existing foundation/application release coordinator. It runs no Terraform and performs no credential revocation or infrastructure repair. AWS jobs are disabled and `targets.json` is empty pending qualification.

## Configuration and authority

Register the foundation/application inventories first. Operator target IDs reuse the foundation inventory's exact table, publication, artifact store and account/Region. The current workflow runs in the same protected platform repository and branch as the foundation workflow. Account bootstrap creates the optional `release_coordination.operator_github` identity; its Environment must differ from coordinator and deployment Environments.

An operator inventory entry has this shape (synthetic values, not an active registration):

```json
{
  "environment": "dev-operator",
  "role_arn": "arn:aws:iam::123456789012:role/release-coordination/unit-dev-release-operator",
  "authorized_user_ids": [44, 55],
  "require_independent_operator_approval": true
}
```

`authorized_user_ids` contains stable GitHub numeric user IDs authorized to attest and approve decisions. Independent approval defaults to true. Explicit false allows an authorized requester to approve their own decision; the retained record identifies the mode and reviewer. This does not establish separation of duties. Configure the matching GitHub Environment with required reviewers, protected deployment refs and `prevent_self_review` matching this setting. Administrator bypass stays disabled. GitHub feature availability depends on repository visibility and subscription. This configuration is protected source, never a dispatch override; this AWS module does not manage GitHub settings.

The inspection job uses a read-only coordinator session. The mutation job uses the separate operator role after Environment approval. Bootstrap/recovery administrators perform fencing and reconciliation under separate credentials. No Terraform, application code or providers run with operator credentials. IAM bounds resources/actions; trusted workflow/controller code enforces transitions. Administrators able to rewrite these policies or protected code remain trusted.

## Commands

| Command | Required behavior |
| --- | --- |
| `status` | Read-only observation; omit `evidence_id`. An optional operation ID selects a record, otherwise inspect the active owner. |
| `initialize-blocked` | No operation ID. Require approved first-use provenance, an absent environment, a non-restored table and a bounded consistent empty scan. Create only `BLOCKED`. |
| `cancel-before-execution` | Exact active operation ID. Only an unclaimed `RESERVED` operation can close. A concurrent execution claim wins or causes rejection. |
| `resolve` | Exact claimed/recovery operation ID and reviewed evidence of fencing plus reconciled effects. Foundation recovery always uses `BLOCK`. Application `PRESERVE` additionally rereads the matching current publication/epoch. |

Every mutation requires a fresh workflow dispatch. The approval covers the exact table incarnation and record snapshot. Changed records reject the decision; a conditional transaction protects the subsequent write race. No TTL, timeout, cancellation or approval expiry releases ownership. Recovery returns no execution authority. Future deployments need a fresh normal release.

## Evidence and recovery procedure

After activation is separately authorized, start with `status`. Prepare a non-secret JSON attestation at `.github/release-operator/evidence/<evidence_id>.json` on the protected platform branch. Its exact commit becomes part of the decision. Do not put credentials, raw state, plan contents, logs containing PII, or other application data in this repository or workflow summary.

The evidence fields are `schema_version` (1), `scope` (table ARN/account/Region/environment), `table_id`, `command`, `operation_id` (null for initialization), `snapshot_sha256`, `attestor_user_id`, `valid_until` (timezone-qualified timestamp), `assessment`, and nonempty `references` (each `{uri, sha256}`). Obtain the table ID and snapshot digest from status. The attestor must be the authenticated dispatch actor and an authorized operator. Approval binds the protected file, decision digest and reviewer. Reference URIs are never fetched automatically.

Assessments depend on the operation:

- **Initialization:** `first_use`, `history_intact`, `table_empty` must be true; `provenance` explains independently retained creation/history evidence. A bounded consistent scan rejects any existing item, including orphan operation history. An empty scan cannot prove that records were never deleted; history loss or restoration needs separately authorized reconciliation.
- **Cancellation:** `reason` explains why this unclaimed operation should close.
- **Recovery:** `executor_fenced`, `effects_reconciled`, `fence_maintained` must be true; `fencing` and `reconciliation` explain the supporting evidence; `foundation_disposition` is `BLOCK` or `PRESERVE` as allowed above. Identify the exact stored executor/claim, affected roles, current sessions and ability to obtain new authority. Account for downstream operations already accepted by AWS, resource/state/lock reconciliation and unresolved effects. For `PRESERVE`, establish that foundation eligibility remains valid.

These are authenticated, reviewed attestations, not automated proof of live AWS behavior. An authorized administrator must assess the supporting AWS/GitHub records; independent mode adds another authorized reviewer. Single-operator mode permits the same person to perform that assessment and approve. In either mode the fence must be outside the stale executor's control and persist through reconciliation and the coordination write. `valid_until` limits evidence acceptance; it never schedules removal of the fence. The workflow never automatically removes it.

Dispatch the selected command and evidence ID, review the inspection packet, then approve its exact mutation. The workflow retains the approved decision before writing records and records the result under `operator-evidence/<target>/<run>/1/` using S3 object versions and digests. Retention and usable KMS keys must preserve unresolved operations and audit requirements; versioning alone is not immutability against storage administrators.

If the transaction acknowledgement is lost, inspect status and retained evidence. Do not rerun the job or infer an unlocked environment. If the result upload fails after a committed transition, the workflow reports the actual result and fails without resubmitting it; preserve/reconcile the missing receipt under protected administration.

## Qualification boundary

Before activation, qualify effective OIDC, IAM/KMS/S3 restrictions, approval evidence/API permissions, snapshot/cancellation races, credential fencing (including future sessions), downstream-operation settlement, evidence retention and recovery. Inventory/configuration must agree with deployed bootstrap outputs. Closing a release operation does not close broker admission gates or drain running jobs. Coordinated retirement and lost-history recovery remain separate work.

References: [GitHub Environment protections](https://docs.github.com/en/actions/how-tos/deploy/configure-and-manage-deployments/manage-environments), [role-session revocation](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_use_revoke-sessions.html), and [DynamoDB table identity](https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DescribeTable.html).
