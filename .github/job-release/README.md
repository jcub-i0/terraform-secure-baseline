# Job conditions for protected releases

Application and foundation releases require a reviewed job snapshot before Plan.
Reservation and execution claim each condition-check the live gate/accounting
records in the same transaction as coordinator ownership. AWS jobs and runtime
delivery remain disabled; this integration does not activate them.

## Protected registration

Use the same target IDs as `.github/application-release/targets.json`. Register
each application's controller/key references in `.github/job-admission/targets.json`
and its matching account-bootstrap `job_admission_controllers` entry first.
This directory's `targets.json` supplies release policy only; it creates no IAM,
storage, records or dispatch override. It ships empty.

For initialized infrastructure, the entry is:

```json
{
  "schema_version": 1,
  "targets": {
    "reports-dev": { "mode": "DRAINED" }
  }
}
```

The application release checks its own scope. Foundation checks every registered
application in its environment. Its explicit `job_admission_applications` input
must match that inventory. The saved plan's old and proposed foundation gates
must be covered, including gates removed from configuration. Ordinary releases
cannot delete or replace job tables; retirement/recovery needs its protected path.
Foundation never reads application Terraform state.

Application, foundation and lifecycle workflows restrict coordinator sessions
for inspection, execution claims and outcome recording. These sessions deny
reads and condition checks on `catalog:v1:current` across all gate tables.
The [admission workflow](../job-admission/README.md#independent-catalog-approval)
uses a separate session for opening a gate. Keep the session policies attached
to their respective credential steps.

## Established releases

1. Close admission; independently fence outstanding launch authority, resolve
   unresolved launches, and let tracked tasks complete.
2. Use `mark-fenced`, then `mark-drained` under that same closure.
3. Read `next_admission_generation` from controller status. Use it in application
   inputs, the reviewed catalog and producer configuration.
4. Create and approve the saved plan. The manifest binds the complete affected
   inventory, table incarnations, initialization/closure identity and gate digest.
5. Reserve and claim: the reviewed gate must remain CLOSED/DRAINED, with matching
   initialization and both accounting counters zero. Failed or unknown outcomes
   grant no execution. A retry requires fresh dispatch and review.
6. The claim transaction supersedes the prior deployment for each affected
   application. After successful deployment, opening requires separate
   [catalog approval](../job-admission/README.md#independent-catalog-approval).
   Completion never automatically opens a gate or enables delivery.

Generations are SHA-256 of the canonical object containing `schema_version: 1`,
`purpose: "job-admission-generation"`, application scope, `initialization_id` and
`closure_id`. Status exposes the value; operators need not calculate it manually.
An already-closed `close` preserves the closure. Reopening after a new closure
requires its new generation and a successful DRAINED-path application deployment
bound to that exact gate snapshot. Request identity/accounting keys remain stable.

New release manifests and bindings use schema v2; existing ENVIRONMENT/OPERATION
storage records retain their format. Legacy bindings remain readable and available
for cancellation/recovery, but cannot reserve, claim or authorize gate opening.

## First installation

Both tables must exist before the controller can atomically initialize gate and
accounting. An explicit, reviewed `FIRST_INSTALL` policy allows their creation:

```json
{
  "mode": "FIRST_INSTALL",
  "evidence": {
    "first_use": true,
    "history_intact": true,
    "writers_fenced": true,
    "provenance": "Describe independently retained creation/history and writer-fencing evidence.",
    "valid_until": "2026-12-06T12:00:00Z",
    "references": [
      { "uri": "protected://replace-with-reviewed-evidence", "sha256": "replace-with-actual-content-sha256" }
    ]
  }
}
```

The example is a shape, not usable authorization. Commit real non-secret evidence
in protected platform source. The saved manifest and release approval bind it to
that workflow execution; expiration is rechecked at reserve and claim. Referenced
URIs are not fetched, and neither hashes nor an empty scan prove intact history.

Foundation may precede both tables. Application first installation requires an
existing empty, non-restored gate and an absent ledger. Existing tables receive
bounded, consistent, unfiltered key-only scans. Access errors are never absence.
The first application plan must create the ledger, keep delivery disabled, and
contain no broker Lambda/package. A ledger that already exists requires record
initialization or protected recovery, even when empty.

Missing tables cannot participate in the same atomic proof as existing records:
reviewed first-use provenance and independent writer fencing must persist through
provisioning. Where the gate exists, its key must still be absent in the ownership
transaction. Existing/restored/deleted history never silently selects bootstrap.

After initial foundation/application provisioning, run `initialize-closed`,
`mark-fenced`, and `mark-drained`; change release policy to `DRAINED` and use the
status generation. Deploy the disabled application to establish the resource
inventory under that closure, publish/promote its broker package, then deploy the
promoted package under the same closure. Follow the [package reuse rules](../broker-artifacts/README.md#reusing-a-promoted-zip)
for later releases. Schema-v2 packages must remain closed pending independent
catalog authorization. Bootstrap success alone cannot approve publication/opening.

These conditions cover tracked job obligations. Independent fencing, drift,
service quiescence, effective IAM and runtime behavior still need live qualification.
All affected conditions stay in one transaction; service limits fail the whole
operation rather than causing partial batches. Keep this workflow single-account,
single-Region and preserve history/evidence through failures.
