# Protected writer fencing and evidence

This procedure installs a role-wide quarantine and produces retained inputs for
existing recovery commands. It does not prove effective AWS quiescence, repair
records, release slots, open admission, deploy Terraform or stop running tasks.
The shipped registry is empty and both AWS workflow jobs remain explicitly disabled.

## Ownership and scope

Account bootstrap owns `release_coordination.job_fencing`, three distinct protected
OIDC roles and the existing evidence bucket/key. Ordinary foundation/application
state does not own fence attachments. Terraform creates no `AWSDenyAll` attachment;
only the reviewed operational command installs it.

The registered inventory lists exact role ARNs **and IAM role IDs**, their credential
paths and affected resources. Include foundation/application Apply, Plan backend-lock
writers, the broker and every launcher session, Scheduler/on-demand producers,
artifact writers, and control-record writers. Foundation Apply currently has
administrative authority and cannot remain active while its writes are claimed
fenced. The adapter requires registered deployment and upload roles; completeness
of all other writer paths remains a protected inventory/reviewer responsibility.

Retained authorities have their own role IDs and explicit recovery purposes. Account
bootstrap remains trusted; this mechanism does not contain an administrator who
rewrites its governing IAM or evidence controls. Running tasks and accepted service
operations are assessed separately. Blocking a role does not terminate an ECS task.
IAM role quarantine also affects other Regions using that role: enumerate that
impact even though the registered coordination scope remains regional.

## Commands

| Command | Behavior |
| --- | --- |
| `inspect` | Reads role incarnations, deny-policy attachments and control snapshots; returns inventory/control hashes without mutation. |
| `fence` | Requires reviewed closed/absent control state, retains intent, attaches only AWS `AWSDenyAll` to exact writers, and retains per-role outcomes. Foundation Apply is processed first. |
| `publish-source` | Requires current installation observations and reviewed evidence; reads an original capture version or describes an exact known task, then publishes a recovery source version. |

The workflow uses separate inspection, fence and publication roles. The publisher
cannot attach IAM policies; the fencer cannot write source objects. Neither can
change job records, deploy infrastructure, detach a policy or stop/launch tasks.
Runtime brokers can write captures but cannot publish sources or read evidence.

The fencer's identity policy and matching permissions boundary allow attachment
only to exact registered writers. A global explicit deny rejects any policy ARN
other than AWS `AWSDenyAll`, including a missing policy ARN. The fencer can inspect
retained authorities but cannot attach policies to them. Sharing the writer list
between inspection and attachment reduces policy size without widening the grant.

Use a fresh workflow dispatch for retries. Mutation requires the completed inspection
job and approval in the exact protected Environment. Independent review is the
default. Explicit `require_independent_operator_approval: false` permits the
registered single operator to approve their own operation; administrator bypass
remains disabled. OIDC Environment subjects do not authenticate a workflow, so the
protected repository/ref and Environment controls remain prerequisites.

## Protected registration

`targets.json` maps each selector to:

- `foundation_target`: existing foundation release registry selector. All application
  targets sharing its coordination table are included.
- `roles`: `inspect`, `fence`, `publish` ARNs from bootstrap's `job_fencing` output.
- `environments`: the matching three protected GitHub Environment names.
- `authorized_user_ids`, optional `require_independent_operator_approval`, and
  a protected `qualification: {uri, sha256}` reference.
- `inventory.writers`: entries with `arn`, `role_id`, `kind`, `credential_paths`
  and `resources`; all writers must be authorized by bootstrap's exact role list.
- `inventory.retained_authorities`: `{arn, role_id, purpose}` entries matching the
  bootstrap read scope; no retained identity can also be a fenced writer.
- `inventory.downstream_operations`: reviewed descriptions of accepted operations
  and running workloads that role fencing alone does not settle.

Do not register wildcards, STS session ARNs, free-form workflow input destinations
or deployment-shared OIDC environments. Qualification references are recorded
claims; they do not replace live qualification.

## Decision packets

Add reviewed metadata under `evidence/<id>.json` in protected platform source. Each
file contains `schema_version: 1`, `command`, `scope` (environment/account/Region),
`inventory_sha256`, `control_sha256`, `valid_until`, nonempty `references` of
`{uri, sha256}`, and `source` (`null` for `fence`). Inspection supplies the hashes.
Raw SDK responses, task observations and application payloads do not belong in Git.

The candidate also binds the protected configuration digest, workflow revision,
requester, run/attempt, role IDs and current table IDs/control records. Source
publication additionally binds the request snapshot and source-content digest.
Expired, replaced or substituted inputs cannot authorize a new operation.

A `publish-source` specification contains:

```json
{
  "application_target": "<registered application selector>",
  "request_pk": "<exact request:v1 key>",
  "kind": "RUN_TASK_RESPONSE",
  "capture": {"bucket": "<approved bucket>", "key": "<capture key>", "version_id": "<exact version>", "sha256": "<digest>"},
  "fence_receipt": {"bucket": "<approved bucket>", "key": "<fencing result key>", "version_id": "<exact version>", "sha256": "<digest>"},
  "executor_termination": {"uri": "<reviewed proof>", "sha256": "<digest>"},
  "dispatch_resolution": {"uri": "<reviewed proof>", "sha256": "<digest>"}
}
```

`RUN_TASK_REJECTION` and `NOT_DISPATCHED` also require an original capture version
bound to the exact attempt/invocation/dispatch and launch digest. A `TASK_STOPPED`
publication uses `capture: null` and an authenticated `DescribeTasks` observation
of the request's known task; `executor_termination` and `dispatch_resolution` may
be null for this kind. Missing tasks or API errors do not become STOPPED evidence.
Existing recovery code still decides whether a retained outcome is conclusive.

## Installation is not quiescence

`INSTALLATION_COMPLETE` means attachments were observed on the same role identities.
Every result keeps `effective_quiescence_established: false`. IAM propagation,
existing and future credential paths, retained operators and already accepted
service operations require the independently qualified procedure and review.
No timeout, missing log, empty task search or credential expiry proves non-launch.

`PARTIAL_OR_UNKNOWN` stops further installation and leaves every installed fence
in place. Failed intent storage prevents mutation; lost attachment replies or failed
result storage require inspection. There is no automatic unwind or unfence command.
Even a reviewed absent table is not evidence of first use or intact history.

Removing a fence requires separate bootstrap review of old sessions, reacquisition
and downstream operations. Neither evidence expiry nor a successful recovery removes
it. Coordinated lifecycle handoff remains the next M2 integration work.

## Evidence storage and privacy

Use the existing account-owned encrypted, versioned artifact bucket:

- `job-fencing-evidence/<environment>/<run>/1/`: decisions and installation/publication receipts.
- `job-recovery-evidence/<application>/captures/`: write-only broker captures.
- `job-recovery-evidence/<application>/sources/`: protected publisher output consumed by recovery.

Consumers retrieve exact versions and verify KMS encryption and hashes. Captures
and sources are bounded to 1 MiB. Original SDK contents can be sensitive and are
kept out of workflow summaries and broker logs. Metadata, references and digests
establish binding, not the truth of an external attestation.

There is no automatic expiration or ordinary-role deletion, and bootstrap retains
both the bucket and usable keys through normal workload retirement. Versioning is
not administrator-proof immutability; permanent bootstrap teardown still requires
an approved retention/export plan with decryption access.

## Offline verification and activation

Focused regressions cover authority separation, exact identities, partial/lost
responses, stale packets, capture failures and version/source binding. Native tests
check exact writer/retained inspection scope, attachment restrictions for other or
missing policy ARNs, and policy size with 15 writers and 18 retained authorities.
They also exercise root wiring without AWS resource mutation. Review actual
rendered policy sizes when changing inventory; the managed-policy limit is 6,144
characters excluding whitespace, and optional control/evidence scope also consumes
that budget. Live qualification must establish policy propagation, bucket/key
permissions, original capture provenance and recovery/lifecycle races before
removing workflow guards or enabling runtime delivery. Lambda timeout and SQS
visibility remain 60/360 seconds.
