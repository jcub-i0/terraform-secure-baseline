# Protected lifecycle workflow

This workflow connects the existing lifecycle records to reviewed preparation and
saved-plan retirement. It handles one registered workload per dispatch while the
lifecycle keeps ownership of the environment across dispatches. **The registry is
empty and every AWS job is disabled in source pending qualification.**

The first integration uses one protected execution repository per environment.
Application source repositories can differ. Account-bootstrap OIDC subjects must
name the repository where these jobs actually execute; this workflow does not
widen trust or impersonate a source repository.

## Registration

Reuse the foundation/application release, coordinator, operator, job-admission,
job-release and writer-fencing registries. `targets.json` keys are foundation
selectors, and each entry has this shape:

```json
{
  "foundation": {
    "plan_environment": "dev-retire-plan",
    "execution_environment": "dev-retire",
    "plan_role_arn": "<foundation retirement planner output>",
    "execution_role_arn": "<foundation retirement executor output>",
    "upload_role_arn": "<foundation retirement upload output>",
    "download_role_arn": "<foundation retirement download output>"
  },
  "applications": {
    "<application release target selector>": {
      "plan_environment": "reports-dev-retire-plan",
      "execution_environment": "reports-dev-retire",
      "plan_role_arn": "<application retirement planner output>",
      "execution_role_arn": "<application retirement executor output>",
      "upload_role_arn": "<application retirement upload output>",
      "download_role_arn": "<application retirement download output>"
    }
  }
}
```

Include every registered application in the environment. Preserve the same scope,
backend, authority and inventory throughout a lifecycle. Register retirement
planners, executors and transports as retained authorities with current IAM role
IDs in the fencing inventory. Ordinary Plan/Apply roles and ordinary uploaders
remain fenced. Review other retained administrators, writers and downstream
operations explicitly.

The operator Environment requires approved users and administrator bypass disabled.
Independent review is the default. The existing protected
`require_independent_operator_approval: false` setting permits a registered single
operator to approve their own decision; dispatch cannot change this policy.

## Dispatch and execution

| Command | Inputs and effect |
| --- | --- |
| `status` | Target, optionally lifecycle ID. Reads the current snapshot and prints its digest; writes nothing. |
| `begin-lifecycle` | Evidence ID. Acquires ownership and prints a derived lifecycle ID; eligibility stays blocked. |
| `prepare` | Lifecycle ID, workload selector, allowed source ref and evidence ID. Applies a reviewed preparation plan; cannot create, replace or destroy resources. |
| `destroy` | Same selectors. Executes the reviewed binary destroy plan. Foundation destruction requires accepted retirement receipts for every application. |
| `cancel-before-execution` | Lifecycle, operation and evidence IDs. Cancels only an unclaimed reservation. |
| `resolve` | Lifecycle, operation and evidence IDs. Records verified completion or a reviewed retry requirement. |
| `cancel-lifecycle` | Lifecycle/evidence IDs. Available only before any execution claim. |
| `complete-lifecycle` | Lifecycle/evidence IDs. Requires all accepted retirement results and the retained-assets/state handoff. |

A continuation uses a **fresh dispatch**, a new plan/review and the exact
`predecessor_operation_id` of a reconciled retry requirement. It can use retained
proof when the preceding teardown removed an application ledger. Missing live
state alone never establishes successful retirement or permits a retry.

Jobs separate inspection, Plan, review, admission, execution and recording.
Plan uses a retirement read/lock role, then a separate uploader. Execution uses a
version-only downloader, then the retirement executor. Neither Terraform job can
write coordination records. The coordinator verifies retained decision/plan
versions before reserving and granting one fresh execution claim. The operator
retains the observed result and the controller accepts it or holds recovery.
Lost acknowledgements, failed uploads and missing results never trigger a replay
or automatic unlock.

Source reads use the existing optional `APPLICATION_SOURCE_APP_CLIENT_ID` and
`APPLICATION_SOURCE_APP_PRIVATE_KEY`, limited to contents-read for the selected
repository. Tokens are revoked before Terraform. Foundation source must match the
protected workflow dispatch revision. Application refs resolve to immutable commits.
Terraform receives a sanitized environment and exact backend/lockfile inputs.
Private logs, plan text and state JSON are not printed or uploaded to Actions.
The encrypted, versioned S3 plan bundle includes readable `plan.txt`; review its
exact logged object version and digests using an authorized read identity before
approving. The runner executes the same binary plan without replanning.

## Protected evidence

Commit each reviewed attestation as `evidence/<evidence_id>.json` on the protected
platform ref. Dispatch accepts its name only. Its fields are:

- `schema_version: 1`, `scope` (environment, account, Region and table ARN), physical
  `table_id`, and the exact `request` returned by the selector, including null fields.
- `snapshot_sha256` from status; `attestor_user_id` must match the authorized human
  requesting the run; `valid_until` is a timezone-aware timestamp.
- `references`: exact S3 version URIs and SHA256 digests, restricted to this artifact
  bucket's `operator-evidence/` or `job-fencing-evidence/<environment>/` prefixes.
  The adapter downloads and hashes these versions before admission. Other service
  records can be assessed and retained in those prefixes by protected administration.
- `assessment`: reviewed facts described below. A fence-installation receipt whose
  effective-quiescence field is false does **not** establish quiescence.

Beginning, preparing, destroying and recovering require `writers_fenced: true`,
`effective_quiescence_established: true`, the registered `writer_inventory_sha256`
and a substantive `quiescence_assessment`. Review credentials, IAM propagation,
accepted operations, running tasks and other writers; the adapter does not infer
these facts merely from a role-policy attachment.

Preparation/destruction also require `applications`, keyed by every prerequisite
application. Each value contains `mode` (`LIVE`, `RETIRED`, `CONTINUATION` or
`ABSENT`) and `source_operation_id` (null for LIVE/ABSENT). LIVE uses fresh drained
gate/accounting checks in the admission transaction. RETIRED and CONTINUATION
must match controller history. ABSENT additionally needs `absence_verified: true`
and an `absence_assessment`; it is restricted to a never-executed application's
no-op Destroy. Application steps include an independently reviewed
`expected_publication` in the reader's existing input format.

Recovery adds `executor_fenced`, `effects_reconciled`, `fence_maintained`,
`disposition` (`VERIFIED_COMPLETED` or `RETRY_REQUIRED`) and
`retirement_disposition` (PREPARED/RETIRED/VERIFIED_ABSENT for accepted completion;
null for retry). Cancellation before execution requires a `reason`. Lifecycle
closeout requires `fence_maintained: true` and `retained_assets_and_state_handoff`.

## Preparation and retained ownership

Retirement inputs default to false. The protected runner sets application
`retirement_mode` or foundation `job_retirement_mode` to prepare job table deletion;
PITR and encryption remain configured. Foundation preparation must keep ECS desired counts and serving floors at zero. Production foundation preparation also uses
the existing production retirement mode. Job admission records remain closed and
unchanged; delivery remains disabled. Apply preparation before planning Destroy.

Account/state bootstrap, coordination history, plan/evidence storage and their keys
remain separate from workload teardown. Retained task-definition revisions, durable
data/backups, state histories and key disposition need an explicit handoff. This
workflow does not purge them, remove writer fences or delete coordination history.
An IAM role with `AWSDenyAll` attached cannot be deleted by an executor that is
forbidden to detach that fence. Its safe retirement remains a separate protected
bootstrap cleanup/handoff; use reviewed continuation after any partial teardown.
Do not bypass this restriction by reopening ordinary deployment or runtime access.

Offline tests establish handoffs and conditional behavior. Activation still requires
owner-approved qualification of effective IAM/KMS, OIDC review, fencing/quiescence,
application-first teardown, partial-failure continuation, retained evidence and
cleanup/ownership handoff. Passing tests establish neither zero drift nor live
retirement success.
