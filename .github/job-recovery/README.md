# Protected job recovery

This disabled workflow repairs one application's execution records after a lost
launch result or missed completion. It never launches/stops tasks, opens admission,
initializes counters, or approves a deployment. `targets.json` ships empty. Keep
both AWS jobs disabled until the platform's evidence and fencing procedure has
been qualified and activation separately approved.

## Commands

| Command | Effect |
| --- | --- |
| `status` | Read accounting and an exact request, or discover outstanding requests across all retained generations. |
| `cancel-unclaimed` | Cancel only `REGISTERED` without a dispatch claim; release its slot and decrement both counters atomically. |
| `record-launch` | Record a positively identified task and immutable lookup; decrement unresolved launches, retaining the slot. |
| `resolve-no-launch` | Record positively established rejection/non-dispatch after safe fencing; decrement both counters and release the slot. |
| `record-stopped` | Record trustworthy STOPPED evidence for an already recorded task and release its slot once. |

All mutations require the same CLOSED gate/closure, matching table incarnations,
exact request/attempt/intent, matching slot, valid accounting, and an unowned
release-coordination ENVIRONMENT. Conditions are in the same transaction as the
request/slot/counter changes. Neither a changed generation nor a new release can
bypass an older obligation. Cancellation and dispatch compete on the request
state; only one wins. Resolved requests remain retained for replay protection.

`status` returns `snapshot_sha256`, table identities, the closure and accounting.
Request inspection returns only identifiers, status and recovery references.
Discovery scans at most ten 100-item pages per invocation with a safe attribute
projection. Pass its `next_cursor` JSON in another status dispatch to continue.
`scan_complete` describes pagination, **not proof of drain**; counters remain the
authoritative obligations. A scan is not a transactionally consistent snapshot.

## Protected selection and approval

Register a target under the existing application-release target ID, with:

- `inspection_environment`, `inspection_role_arn`: separate read-only recovery
  identity, not the release coordinator.
- `environment`, `role_arn`: protected recovery mutation identity.
- `gate_cmk_arn`, `ledger_cmk_arn`, `cluster_arn`: exact approved resources in the
  application's account/Region. Table names follow the existing naming contract.
- `authorized_user_ids`: stable GitHub user IDs permitted to request/review recovery.
- `require_independent_operator_approval`: defaults to `true`; `false` permits the
  authorized requester to review. Administrator bypass must remain disabled.
- `qualification`: `{ "uri": "...", "sha256": "..." }` identifying the reviewed
  platform recovery/evidence/fencing procedure. Registration does not qualify it.

Both role ARNs use `/job-recovery/<cloud>-<environment>-<application>-job-recovery-`
with `inspect` and `mutate` suffixes. Trust subjects must be distinct from each
other, other recovery targets, coordinator, admission, publisher, release operator,
and application/foundation Terraform execution. Protect every trusted Environment;
OIDC Environment subjects alone do not identify a particular workflow file.

Dispatch accepts only target, command, optional `request_pk`, `evidence_id`, and a
status-only discovery cursor. Credentials use exact protected target selection,
pinned workflow code, and reduced sessions. Reruns are rejected; retry requires a
fresh workflow dispatch. Inspection cannot mutate records or upload evidence.

## Evidence and source provenance

Place a reviewed decision file under `evidence/<evidence_id>.json`. Its fields are:

```json
{
  "schema_version": 1,
  "scope": {"application_id": "reports", "environment": "dev", "account_id": "123456789012", "region": "us-east-1"},
  "tables": {
    "gate": {"table_arn": "...", "table_id": "..."},
    "ledger": {"table_arn": "...", "table_id": "..."},
    "coordination": {"table_arn": "...", "table_id": "..."}
  },
  "command": "cancel-unclaimed",
  "request_pk": "request:v1:<digest>",
  "expected_snapshot_sha256": "<status snapshot digest>",
  "closure_id": "<current closure>",
  "attestor_user_id": 123,
  "valid_until": "<UTC expiry>",
  "qualification": {"uri": "<qualified procedure>", "sha256": "<digest>"},
  "source": null,
  "references": [{"uri": "<reviewed supporting evidence>", "sha256": "<digest>"}]
}
```

These placeholders are documentation, not a usable registration. Use synthetic
information for offline testing; keep application data and raw evidence out of
GitHub, workflow outputs and summaries.

Cancellation needs no external outcome source: its conditional transaction
prevents the unclaimed attempt from dispatching. Other commands require a source
reference `{bucket, key, version_id, sha256}` in the existing encrypted artifact
bucket under `job-recovery-evidence/<application>/sources/`. Protected platform
administrators retain and verify these sources under the qualified procedure.
The [protected fencing/evidence publisher](../job-fencing/README.md) can retain
original broker captures and authenticated task observations as version-pinned
sources. Recovery roles cannot write sources. The adapter retrieves the exact
version, verifies encryption and its digest, and limits the document to 1 MiB.

Each source contains `schema_version: 1`, `scope`, `request_pk`, `attempt_id`,
`owner_invocation_id`, `dispatch_id`, `launcher_role_arn`, `launch_sha256` (the
canonical JSON digest of the exact original RunTask request), and the registered
`qualification` reference. Outcome forms are:

- `kind: RUN_TASK_RESPONSE` with `response`: the retained original SDK response,
  including ResponseMetadata request ID, HTTP status, retry count, tasks/failures.
  Exactly one accepted task supports `record-launch`; conclusive no-task failures
  support `resolve-no-launch`.
- `kind: RUN_TASK_REJECTION` with `response`: the original explicit service error
  and ResponseMetadata. Only the broker's existing conclusive rejection classes
  with zero retries and no task resource IDs qualify.
- `kind: NOT_DISPATCHED`, `launch_outcome: NOT_ATTEMPTED`, and `reason` equal to
  `CLAIM_NOT_CONFIRMED` or `INVOCATION_ENDED_BEFORE_LAUNCH`: positive retained
  executor evidence of non-dispatch, not absence of a log entry.
- `kind: TASK_STOPPED` with `task`: a retained authenticated task observation with
  exact task/cluster/revision, STOPPED, and `startedBy` for new-format requests.
  Optional container exit codes are diagnostics, not proof of job success.

Launch/no-launch sources also require `fence` with the exact `owner_invocation_id`
and `dispatch_id`, plus `executor_termination` and `dispatch_resolution` references
(each `{uri, sha256}`). The source producer and reviewer must establish the original
outcome and absence of any remaining dispatch under the qualified procedure.
References and hashes bind that assessment; they do not independently prove it.
Timeouts, expired credentials, missing tasks/logs and DLQ arrival are insufficient.
When adequate evidence is unavailable, keep the obligation unresolved.

Task recovery checks a direct DescribeTasks observation. An exact MISSING response
may use the positively bound retained task evidence; missing alone never authorizes
release. Arbitrary API failures cannot take that path. `startedBy` correlates new
attempts but does not authenticate a caller; retained source provenance remains
required. Legacy requests keep their original parameters and require other trusted
launch evidence. Recover an unrecorded stopped task by recording its launch first,
then inspecting and separately approving `record-stopped`.

## Retention, results and limitations

The workflow verifies approval, stores/read-verifies its encrypted decision under
`job-recovery-evidence/<application>/decisions/<run>/1/`, rechecks evidence expiry
and table identities, then submits one conditional transaction. The retained
snapshot includes original observations; GitHub receives only safe digests and
identifiers. A request's `recovery_decision` references that retained decision.
Result receipts use a separate object version.

Results distinguish OBSERVED, COMMITTED, ALREADY_RESOLVED, REJECTED, UNCERTAIN and
ERROR. Lost acknowledgement or failed receipt retention requires inspection; no
automatic retry, unlock, counter reset or second launch occurs. Inspect the request
and its retained decision to resolve uncertainty. Another completed decision is
not silently adopted as this command's success.

IAM bounds identities, resources and item-operation classes. Protected code and
review enforce specific state transitions; IAM cannot prove the contents of a
conditional expression. Administrators remain trusted recovery authorities. Restore,
missing history, independent writer fencing, evidence production/retention and
live AWS enforcement require their existing qualification/lifecycle work. Recovery
never treats task termination as successful application execution.
