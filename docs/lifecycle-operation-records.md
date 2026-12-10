# Lifecycle operation records

The retirement controller keeps ownership of an environment across preparation,
application teardown, foundation teardown and protected closeout. It uses the
existing bootstrap-owned coordination table. Completing one Terraform operation
does not let an ordinary deployment start between retirement steps.

This checkpoint supplies offline transitions and regression coverage. It does not
provide a live retirement workflow, authenticate approvals, establish AWS
quiescence or execute Terraform. AWS jobs and runtime delivery remain disabled.

## Three record types

| Record | Responsibility |
| --- | --- |
| `ENVIRONMENT` | Holds the active lifecycle and current operation pointers. Foundation eligibility stays `BLOCKED` while a lifecycle owns it. |
| `LIFECYCLE#<id>` | Freezes the approved target inventory, backends, retirement authorities, configuration revision and evidence location; retains progress and retirement receipts. |
| `OPERATION#<id>` | Binds one preparation Apply or Destroy to its approved saved plan, executor, execution claim and outcome. |

`begin-lifecycle` explicitly upgrades the environment record from schema 1 to
schema 2; ordinary reads do not migrate it. Existing operation history remains
schema 1. Lifecycle operations use record schema 2 and binding schema 3. Older
controllers reject the new environment schema; rollback must not erase its fields
to make older code accept an active retirement.

The lifecycle binding identifies one account/Region/environment and the physical
coordination-table ID. It freezes every registered application, each exact backend,
job gate/ledger ARNs, execution role/workflow and saved-plan prefix. Changed
inventory or approval under the same lifecycle identity conflicts. Missing,
replaced or restored coordination history requires protected investigation.

## Commands and ownership

| Command | Effect |
| --- | --- |
| `begin-lifecycle` | Requires an idle environment and the approved snapshot. Blocks eligibility, creates the lifecycle and acquires ownership atomically. Grants no execution. |
| `status` | Reads environment, lifecycle and selected/current operation consistently. Grants no execution. |
| `reserve` | Creates a child preparation or Destroy operation under the same lifecycle. Checks the frozen target and current prerequisites. |
| `claim-execution` | Rechecks prerequisites and conditionally records one execution claim. Only a fresh acknowledged claim grants execution. |
| `record-outcome` | Records the exact claim's accepted result. Success releases the child operation but keeps lifecycle ownership; failure or uncertainty requires recovery. |
| `cancel-before-execution` | Cancels an unclaimed child reservation without releasing the lifecycle. |
| `resolve` | Requires a reviewed snapshot and protected reconciliation evidence. Records either `VERIFIED_COMPLETED` or `RETRY_REQUIRED`; neither grants another execution. |
| `cancel-lifecycle` | Closes an idle lifecycle only if no child has ever claimed execution. Keeps eligibility blocked and leaves fences in place. |
| `complete-lifecycle` | Requires accepted retirement receipts for every application and the foundation, plus approved closeout evidence. Clears lifecycle ownership but keeps eligibility blocked. |

Preparation Apply does not restore foundation eligibility. Foundation Destroy
requires a verified retirement receipt for every application in the frozen
inventory. A generic recovered outcome, Terraform exit code alone, missing table
or empty state is insufficient. An explicitly approved never-installed application
still needs an accepted no-op Destroy result recorded as `VERIFIED_ABSENT`.

## Partial teardown and retained evidence

Before an operation can claim execution, its approved binding must reference
versioned, digest-bound evidence that writers are fenced and effective quiescence
has been established. For live applications, the existing job checks also verify
the closed/drained gate and ledger in the coordinator transaction. An IAM fence
installation receipt alone does not establish effective quiescence.

Destroy may delete the application ledger before failing. Its operation record and
pre-teardown evidence remain in bootstrap-owned storage. Recovery must reconcile
the exact claim and preserve fencing. `VERIFIED_COMPLETED` produces a retirement
receipt only when the protected decision accepts completion. `RETRY_REQUIRED`
permits a new approved plan under a fresh dispatch, explicitly linked to that
operation. This continuation can use retained proof without rereading a deleted
ledger. Missing predecessor history blocks continuation and later foundation
retirement. The original execution claim is never resumed.

Closeout evidence must cover the approved retained assets, evidence and state
ownership handoff. The controller records that protected decision; it does not
remove fences, delete coordination history, purge retained data or schedule key
deletion. Those actions retain their separate authorities and approval requirements.

## Integration boundary

[`release_coordinator.py`](../scripts/deployment/release_coordinator.py) dispatches
lifecycle commands to [`lifecycle_records.py`](../scripts/deployment/lifecycle_records.py).
The existing [`release_operator.py`](../scripts/deployment/release_operator.py)
rejects lifecycle-owned environments because its ordinary two-record decision
packets do not verify lifecycle recovery or closeout.

`TrustedContext` must come from a protected adapter that verifies the registered
inventory and authority, approval policy, immutable artifact versions/digests,
effective fencing/quiescence, result acceptance and retained-asset handoff. Matching
caller-supplied booleans or a valid S3 URI is not authentication. This checkpoint
checks their bindings and conditional record transitions; it does not fetch or
authenticate evidence objects. The approved configurable single-operator policy
is unchanged.

Synthetic tests and SDK stubs establish transition behavior, replay protection,
ordering and transaction construction. They do not establish effective IAM,
cross-service fencing, S3 retention, successful teardown or zero live drift.
Protected workflow integration and live AWS qualification remain required.

The protected [lifecycle workflow adapter](../.github/lifecycle/README.md) connects
these transitions to registration, exact evidence versions, human review and saved
plans. Its reference implementation remains disabled pending owner implementation
review and live AWS qualification. The controller itself remains independent of
GitHub, S3 transport and Terraform execution.
