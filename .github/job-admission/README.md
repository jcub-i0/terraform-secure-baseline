# Protected job-admission control

This workflow manages one application's existing admission gate and accounting
record. It runs no Terraform, changes no runtime delivery settings, and starts or
stops no ECS tasks. AWS jobs are disabled and `targets.json` is empty.

## Ownership and configuration

Foundation state retains the gate and its key. Application state retains the
execution ledger; foundation retains its dedicated job key. Account bootstrap
owns controller IAM in `release_coordination`. Existing bootstrap artifact storage
holds audit evidence under `job-admission-evidence/<application>/`.

Register an application in the protected application release inventory first.
Add `release_coordination.job_admission_controllers[application_id]` in account
bootstrap with exact `github = { repository, environment }`, `gate_cmk_arn` and
`ledger_cmk_arn`. Use the approved foundation key references. The controller
Environment must differ from coordinator, operator, publisher, other controllers
and all application/foundation Plan/Apply Environments. Registration defaults to
absent and initializes nothing.

A future entry in this directory's `targets.json` reuses the application target ID:

```json
{
  "schema_version": 1,
  "targets": {
    "reports-dev": {
      "environment": "reports-dev-admission",
      "role_arn": "arn:aws:iam::123456789012:role/job-admission/unit-dev-reports-job-admission",
      "gate_cmk_arn": "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333",
      "ledger_cmk_arn": "arn:aws:kms:us-east-1:123456789012:key/44444444-4444-4444-4444-444444444444",
      "authorized_user_ids": [44, 55],
      "require_independent_operator_approval": true
    }
  }
}
```

This is an illustrative registration, not activation configuration. The workflow
uses the application's protected platform repository/ref and account/Region.
Inspection uses the existing coordinator role with a read-only session restricted
to this command's resources. Mutation uses a separate application-specific
controller role after GitHub Environment approval. Neither runs application code.

Independent review defaults to true. Explicit false permits an authorized requester
to approve their own decision, with the mode and reviewer retained. Configure
required reviewers, protected deployment refs and matching `prevent_self_review`.
Administrator bypass must remain disabled in both modes. GitHub configuration is
managed independently of the Terraform module; OIDC subject trust alone cannot
identify the workflow file. Dispatch inputs cannot change approval policy.

## Commands and records

| Command | Behavior |
| --- | --- |
| `status` | Read-only gate/accounting observation, including absent or invalid history. Omit `evidence_id`. |
| `initialize-closed` | First-use evidence plus non-restored, empty gate and ledger tables. Atomically create an unbound CLOSED gate and zero accounting only if both keys are absent. |
| `close` | Close the gate without modifying accounting. Existing CLOSED closures keep their identity and phase. Ledger availability and current foundation eligibility are not required. |
| `mark-fenced` | Under the same closure, require no unresolved launches. Running tracked tasks may still occupy slots. |
| `mark-drained` | Require that closure's FENCED phase and zero unresolved launches and occupied slots. |
| `open` | Require DRAINED, zero counters, the latest accepted deployment, independent catalog approval, current eligible/unowned release coordination, and reviewed qualification/fencing evidence. |

Gate and accounting keys remain broker format v1, derived from application ID and
environment, independent of release generation. The gate adds scope, table
incarnations, initialization identity, revision, closure phase, approval binding
and retained decision reference. Accounting adds scope and initialization identity;
only initialization creates its counters. Normal mutations deny `PutItem` in their
session, and the role has no ledger `UpdateItem` or `DeleteItem` permission.

The gate snapshot/revision is approval-bound. Counter observations are informational:
completions may reduce them while review is pending. Fence/drain/open test the live
counter predicates in the same transaction as the conditional gate update. Opening
also condition-checks the referenced release ENVIRONMENT, OPERATION and approved
catalog records. Closing needs only the gate, even after catalog withdrawal.
SSM publication is reread separately; independent writer fencing must cover the
publication race. These are observations of tracked job obligations, not general
service quiescence or permission to deploy/destroy. `mark-fenced` does not revoke
credentials or stop downstream operations.

## Evidence and execution

After separate activation approval, obtain status and prepare non-secret evidence
at `.github/job-admission/evidence/<evidence_id>.json` on the protected platform
branch. Select only the target, command and evidence filename at dispatch. Use a
fresh dispatch for every mutation and any retry; never rerun an old job.

Evidence fields are:

- `schema_version`: 1; `scope`: `{application_id, environment, account_id, region}`.
- `tables`: `gate` and `ledger`, each `{table_arn, table_id}` from status. `close`
  includes only `gate`, so a ledger outage cannot block closure.
- `command`, `expected_gate_sha256`, `closure_id` (null when absent/open),
  `attestor_user_id`, and timezone-qualified `valid_until`.
- `assessment` below and nonempty `references`, each `{uri, sha256}`.

The gate digest is returned by status. The attestor must be the authenticated
requester and an authorized numeric GitHub user ID. Evidence is committed protected
source; do not include raw state, plans, credentials or PII. Reference digests bind
content; the workflow does not fetch supporting URIs or establish their truth.

| Assessment | Required fields |
| --- | --- |
| Initialize | `first_use`, `history_intact`, `writers_fenced` all true; `provenance` describes independently retained creation/history evidence. |
| Close/fence/drain | Nonempty `reason` explaining the reviewed transition. |
| Open | `deployment_operation_id`; `deployment_current`, `runtime_qualified`, `independent_fencing_established` all true; `qualification_reference` as `{uri, sha256}`. |

Initialization scans only partition keys with a bounded consistent unfiltered
empty-table check. Missing records or an empty scan cannot prove history was never
deleted. Recreated/restored tables, lost history or orphan records require separate
protected recovery; this controller does not zero or reconstruct accounting.
Independent writer fencing must persist through the checks and transaction.

## Independent catalog approval

Every new opening requires a separately approved item at `catalog:v1:current`
in the application's existing gate table. Neither the coordinator nor the gate
controller can write it. The broker verifies this same approval during admission.
The independent writer and its fencing remain separate work. Keep workflows
and delivery disabled pending live qualification.

1. Establish the current deployment. The coordinator records the latest execution
   claim for each affected application in `ENVIRONMENT.job_execution_claims`.
   A new claim supersedes the previous one even under the same drained closure.
   Only a successful, accepted application Apply can qualify. An earlier record
   without this claim remains readable and closable. Run a fresh protected
   deployment before opening. Do not backfill a claim from historical success.
2. Review the exact catalog bytes. For v2, start from the protected build
   catalog and replace only the closure-derived generation and each job's
   [approved launcher revision](../broker-artifacts/README.md#selecting-launcher-revisions).
   Use canonical UTF-8 JSON. Roles, producer permissions, networking and other
   execution settings remain fixed. For v1, the bytes must match the promoted
   embedded catalog digest and the original source and generation must match.
3. The independent approval must cover the exact deployment, qualification
   reference and job proofs. The protected review code reconstructs the binding
   in `reviewed_deployment`. The [expected item](../../scripts/deployment/job_admission.py)
   has schema version 1, record type `APPROVED_CATALOG`, state `APPROVED`, the
   initialization ID, ledger ARN, **next** gate revision, admission generation,
   `catalog_json` and its SHA-256. The `approval_sha256` and `proof_sha256`
   fields hash the canonical approval binding and deployment's full `jobs` list.
   The binding itself includes `proof_sha256` so the broker can verify it against
   the open gate without access to release history.
4. Inspection and mutation independently read and verify the approval. The final
   gate transaction compares the entire expected item, including the catalog
   bytes. Missing, withdrawn, stale or substituted approvals block opening.
   A bare manifest, prepared record or review packet grants no admission.
5. The [broker](../../modules/ecs_job_broker/README.md#admission-transaction-preparation)
   checks the gate and catalog again in the reservation transaction and in any
   duplicate lookup. Older bindings without a proof digest can still be inspected
   and closed. The updated broker requires a fresh reviewed opening before use.
   Withdrawal blocks new reservations. Use the existing closure and fencing
   procedure to address any already admitted attempts.

Opening reads the completed successful application OPERATION and verifies its
GitHub Apply/outcome provenance. The protected application target configuration at
that deployment's exact workflow SHA must equal the currently approved target,
including package promotion and launcher selection. Foundation publication/epoch,
generation and package/catalog digests must agree. A successful deployment before
package promotion does not qualify. Current AWS deployment/fencing/qualification
facts still require reviewed evidence; hashes and workflow success cannot prove
absence of drift or effective runtime behavior.

The inspection packet is revalidated after approval. An encrypted, versioned
`decision.json` is retained and read-verified before mutation; `result.json` records
the outcome separately. Result statuses are `OBSERVED`, `COMMITTED`, `REJECTED`,
`UNCERTAIN` and `ERROR`; every result has `execution_allowed: false`. `open` changes
admission eligibility only and never enables a mapping, schedule or Lambda capacity.

A lost write acknowledgement is UNCERTAIN and is never automatically retried.
Inspect records and retained evidence before a fresh decision. If receipt retention
fails after an acknowledged commit, the job fails while preserving the known result;
it does not undo or resubmit the transaction. Preserve evidence versions and usable
keys. Versioning is not immutability against storage administrators.

## Qualification boundary

Before enabling AWS jobs or delivery, qualify effective OIDC/session/boundary,
DynamoDB/KMS, encrypted retention, approval API access, admission/closure/completion
races, independent writer fencing and recovery. IAM limits keys/resources/actions;
protected controller code enforces conditional creation and valid transitions.
IAM `PutItem` alone cannot enforce `attribute_not_exists`. Bootstrap administrators
and administrators who can rewrite trusted policies/workflows remain trusted.

No new runtime activation, lifecycle automation, lost-history repair, monitoring
or retirement authority is supplied by this checkpoint.

References: [DynamoDB transaction authorization](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis-iam.html),
[DynamoDB fine-grained conditions](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/specifying-conditions.html),
and [encryption usage notes](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/encryption.usagenotes.html).

## Release handoff and generations

Status on a closed gate exposes `next_admission_generation`, derived from its
scope, initialization and closure identities. Use it for the catalog and producer
configuration. Opening requires a schema-v2 successful application release with
DRAINED evidence for that exact closure and gate snapshot; bootstrap/legacy releases
cannot qualify. Closing and reopening cannot reuse an earlier generation.
See the [release conditions and first-install sequence](../job-release/README.md).
