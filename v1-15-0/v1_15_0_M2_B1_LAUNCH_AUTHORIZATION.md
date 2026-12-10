# ECS Job Launch Authorization

## Purpose

This document defines the reusable M2-B1a authorization contract for launching standalone ECS Fargate jobs.

The reusable `ecs_task` module registers job task definitions and log groups. The `ecs_workload_iam` module provides their task execution and application roles.

Neither module grants permission to invoke jobs.

Launch authorization belongs to a separately controlled application-owned identity, with IAM policies managed in application Terraform state.

This example demonstrates two independent synthetic jobs, `archive` and `report`. It is an illustrative application composition fragment, not a standalone deployable Terraform root.

## Authorization model

Each job receives a dedicated launcher identity.

The launcher's IAM policy permits:

- `ecs:RunTask` on the exact approved task-definition revision, restricted to the approved ECS cluster.
- `iam:PassRole` on the job's exact task execution and application task roles, restricted to `ecs-tasks.amazonaws.com`.

The launcher must not inherit unrelated administrative or task-role permissions.

## Terraform composition example

The example assumes that the application-owned composition already defines:

- `module.jobs` using `ecs_task`, with `archive` and `report` task definitions.
- `module.job_iam` using `ecs_workload_iam`, with corresponding execution and task roles.
- `aws_iam_role.launcher`, containing separately approved application-owned launcher roles for both jobs.
- `var.approved_cluster_arn`, identifying the permitted foundation ECS cluster.
- `var.name_prefix`, for application-owned IAM resource naming.

Launcher role trust policies, mandatory permission boundaries and protected execution identities must be independently approved. This example does not define or authorize their creation.

```hcl
locals {
  launcher_jobs = toset(["archive", "report"])
}

data "aws_iam_policy_document" "job_launch" {
  for_each = local.launcher_jobs

  statement {
    sid       = "RunApprovedTaskRevision"
    effect    = "Allow"
    actions   = ["ecs:RunTask"]
    resources = [module.jobs.task_definitions[each.key].arn]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.approved_cluster_arn]
    }
  }

  statement {
    sid     = "PassOnlyApprovedJobRoles"
    effect  = "Allow"
    actions = ["iam:PassRole"]

    resources = [
      module.job_iam.execution_roles[each.key].arn,
      module.job_iam.task_roles[each.key].arn
    ]

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "job_launch" {
  for_each = local.launcher_jobs

  name   = "${var.name_prefix}-${each.key}-job-launch"
  role   = aws_iam_role.launcher[each.key].name
  policy = data.aws_iam_policy_document.job_launch[each.key].json
}
```

Each launcher role must have distinct, appropriately restricted trust and effective permissions. A caller able to assume both launcher roles can exercise both grants.

The example derives task-definition revision ARNs and task/execution-role ARNs from the existing module outputs, avoiding broad IAM resource patterns.

## Runtime admission boundary

IAM authorization is necessary but insufficient for secure standalone execution.

The independently protected application launcher must also enforce:

- Explicit approved private subnet IDs.
- Explicit approved security-group IDs and rules.
- `assignPublicIp = DISABLED`.
- Approved Fargate launch configuration.
- Bounded task counts, concurrency and retries.
- No unapproved task, execution-role, command, environment, CPU/memory or storage overrides.
- Correct job-to-cluster and job-to-role associations.
- Recorded launch results and failures.

`iam:PassRole` restrictions do not themselves bind an allowed role to a particular role-override field. The launcher must reject role overrides and use the roles registered in the approved task definition.

The AWS authorization for `ecs:RunTask` does not guarantee private networking. Callers must be unable to bypass protected launch admission using the launcher's credentials.

These runtime admission protections remain M2-B2 and M0 security requirements. They are not implemented by this example.

## M2-B2 — Protected Runtime Admission Contract

**Status:** Protected runtime admission contract accepted.
The owner approved AWS Lambda + Amazon SQS + DynamoDB
as the M2-B2 implementation direction on November 21, 2026.

Concrete IAM trust, protected deployment authority,
producer authentication, lifecycle fencing, and runtime
qualification remain outstanding. This decision does not
authorize Terraform Apply or AWS deployment.

### Caller interface

Authorized callers request a job using:

- An approved job key.
- An idempotency identifier.
- An authenticated caller identity.

Callers must not supply arbitrary ECS task definitions, IAM roles,
subnets, security groups, commands, environment variables, or
resource overrides.

### Protected launch broker

An independently protected launcher resolves each job key to
approved configuration containing:

- Exact task-definition revision ARN.
- Approved ECS cluster ARN.
- Expected task and execution roles.
- Private subnet IDs and approved security-group IDs.
- Fargate platform configuration.
- Execution, concurrency, and retry limits.

The broker constructs the ECS RunTask request with:

- Count = 1.
- Approved task definition and cluster.
- Explicit private networking.
- assignPublicIp = DISABLED.
- No caller-controlled role or container overrides.

The initial concurrency policy permits one active execution per
job. Concurrency and idempotency decisions must be enforced
atomically using durable, protected state.

### Identity and bypass prevention

The broker uses a dedicated runtime identity with narrowly scoped
RunTask and PassRole permissions.

Ordinary application callers, image-publishing identities, and
Scheduler execution roles must not be able to bypass protected
admission by directly assuming the broker identity or invoking ECS
with unrestricted permissions.

Platform-controlled IAM ceilings, trust policies, and security-group
mutation authority remain independent of ordinary application CI.

### Lifecycle coordination

New launches and retries must be blocked by the protected lifecycle
fence before workload draining, database parking, or teardown.

Scheduler-triggered and on-demand requests follow the same
admission rules.

An expired lease or interrupted executor must not automatically
restore launch authority without reconciliation.

### Results and qualification

The broker records the caller, job, approved revision, request
identity, AWS request ID, returned task ARN, and launch outcome.

RunTask acceptance is not equivalent to successful task completion.
Runtime completion and failure reporting require separate ECS task
state monitoring.

M2-B2 is not qualified until authorized launches and denied bypass
attempts are demonstrated against the actual protected identity.

No deployment or AWS mutation is authorized by this contract.

### M2-B2-D1 — Approved Broker Platform Direction

**Decision date:** 2026-11-21
**Status:** Owner-approved architecture direction; implementation pending.

#### Selected architecture

The protected job-launch broker uses:

- Amazon SQS as the encrypted application-owned request transport.
- AWS Lambda as the independently protected request processor.
- Amazon DynamoDB for durable request deduplication, atomic
  admission reservations, concurrency tracking, and execution state.
- Dedicated per-job launcher IAM roles for narrowly authorized
  ECS RunTask and iam:PassRole operations.

EventBridge Scheduler and authorized on-demand producers submit
requests through the same broker-request queue. Scheduler does
not directly invoke ECS.

The application Terraform state owns the broker's application
resources. Foundation state retains ownership of the ECS cluster,
shared networking, and foundation-managed security infrastructure.
Platform/bootstrap authority independently governs mandatory IAM
ceilings and protected coordination.

No third workload Terraform state is introduced.

#### Authorization and trust boundaries

The broker resolves an approved job key to protected configuration:
exact task-definition revision, cluster, task/execution roles,
private subnets, security groups, Fargate configuration, and
execution limits.

Caller-provided ECS configuration and role/network overrides
are prohibited. Initial RunTask count is one.

SQS message-body fields, including schedule identifiers and
caller claims, are not authentication evidence. The mechanism
for verified producer attribution and job-level authorization
must be finalized and qualified before implementation.

The broker's runtime identity may assume only the approved
job-launch identities. It must not receive unrestricted
RunTask, PassRole, or application administrative permissions.

Ordinary application CI must not be able to bypass protected
admission by modifying broker code, approved configuration,
IAM trust, permission ceilings, or protected eligibility state.

These controls require independently enforced deployment and
mutation authority; repository review alone is insufficient.

#### Idempotency, concurrency, and lifecycle

The initial policy permits one active execution per job.

DynamoDB must atomically enforce durable request uniqueness,
job concurrency reservations, and the required protected
admission conditions.

Repeated SQS deliveries must not create additional launches.
ECS client-token idempotency supplements, but does not replace,
the durable execution ledger.

Ambiguous RunTask results remain subject to protected
reconciliation. Expired leases, execution timeouts, and
record expiration must not independently authorize retries
or release potentially active execution slots.

The protected lifecycle coordinator must block new admission
before maintenance, database parking, or teardown.

Previously admitted but unfinished launches must be reconciled
before lifecycle operations proceed. Checking eligibility during
reservation does not by itself prevent a previously authorized
RunTask call from occurring afterward.

Actual ECS task completion and failure reporting require
separate runtime state monitoring.

#### Outstanding implementation decisions

The following list records the platform-selection boundary. The C4-A
section below records subsequent design approvals and offline
implementation. Platform selection alone did not settle:

- Exact broker execution-role trust and protected deployment identity.
- Producer authentication and queue authorization policies.
- Approved job-catalog representation and modification authority.
- DynamoDB item schema, transitions, retention, and reconciliation.
- Coordinator eligibility, fencing, and in-flight launch handling.
- Network admission across direct and service-managed ECS launch paths.
- Runtime observability, encrypted failure delivery, and live
  positive/negative security qualification.

These decisions require focused implementation design and
appropriate owner approval before their controls are deployed.

This checkpoint records platform selection only. It does not
constitute completed M2-B2 implementation or live qualification.

### C4-A Runtime Admission Design and Offline Implementation

**Status:** The owner approved the four-record admission model, admission
executor, dispatch ownership and result recording, and the immutable task
lookup and protected ECS `STOPPED` event contract for offline implementation,
followed by integrated broker orchestration and acknowledgement/retry decisions,
and the authority split and disabled runtime bootstrap.
Catalog loading, request resolution, admission preparation and execution,
conditional dispatch claims, ECS outcome classification, launch-result
transactions, task lookup creation, atomic terminal recording/slot release,
connected request/completion flows, the configured handler, scoped SDK clients,
and invocation-budget guards are implemented with a 204-test offline suite.
Terraform now defines foundation-owned admission gates and keys, scoped broker
gate permissions, schema-v2 Scheduler requests, request-queue producer restrictions,
and disabled completion-event transport with scoped consumer permissions,
separate delivery/processing DLQs,
and failure alarms. PR #1009 also implements dedicated application backend
storage in the existing environment state-bootstrap roots. The
`application_github_iam` checkpoint adds account-owned Plan/Apply identities,
exact backend grants, optional scoped broker infrastructure, runtime-role and
Lambda deployment permissions, scoped completion, Scheduler and ECS task
infrastructure grants, Plan-only foundation-contract reads,
independently owned runtime boundaries with broker
invocation/launcher-assumption restrictions, and deployment-role runtime/data
denials, with 70 offline Terraform cases across the module and account roots.
The foundation now has opt-in, non-secret SSM contract publication; protected
application deployments must retain task-definition revisions for platform retirement.
PR #1020 adds foundation-owned application job keys, scoped service key policies,
consumer encryption permissions, and optional publication of selected job keys.
PR #1021 adds the application-side foundation-contract reader with 42 mocked,
plan-only Terraform runs, including publisher compatibility coverage.
PR #1022 adds the reusable `application_jobs` composition and independent
Scheduler producer-identity output. The generic application reference root adds
backend/provider/input wiring with offline coverage. Broader deployment/invocation
protections, protected deployment and delivery integration, gate initialization,
lifecycle coordination, runtime monitoring, recovery, and live qualification remain open.

**Scope:** Request-schema-v2 parsing, producer-to-job policy evaluation,
durable request-key derivation, complete schema-v1 catalog loading,
catalog source digests, four-record admission transaction preparation,
duplicate/conflict classification, executor result and cancellation
handling, DynamoDB client configuration, dispatch ownership, one-attempt
ECS calls, immutable task lookups, conditional launch and terminal-state
result/accounting updates, integrated single-message orchestration,
fixed packaged runtime configuration, queue-based attribution under independently
enforced delivery controls, scoped SDK construction, invocation-budget guards,
acknowledgement/retry decisions, and offline regression coverage. Terraform
configures a 60-second Lambda timeout and 360-second request/completion queue
visibility; it also defines per-application foundation gates, their keys, scoped
broker access, Scheduler generation inputs, request-queue producer restrictions,
the ECS EventBridge-to-SQS completion path, and foundation-owned application job
encryption with approved Scheduler DLQ scopes. Invocation, consumption, and the
completion rule remain disabled.
C4-A is a working subdivision, not a newly approved roadmap milestone.

This work preserves the accepted two-state architecture,
application-owned broker resources, independently protected platform
authority, and Lambda + SQS + DynamoDB direction.

The helpers load supplied catalog text and prepare the conditional
transaction payload. The executor submits that payload through a supplied
DynamoDB client, classifies responses and SDK failures, and reads the gate
and original request after an established collision. The dispatcher uses
supplied clients to claim an admitted request, call ECS, and record the
observed launch outcome with a task lookup for accepted launches. The
completion helper reads that lookup and original request, then conditionally
records supplied trusted terminal evidence and releases the matching slot.
`broker.py` connects these helpers, classifies durable duplicates, and returns
acknowledgement/retry decisions. Its configured `lambda_handler` loads fixed
package files, attributes request/completion records, constructs scoped clients,
and checks remaining invocation time before operations. Real clients would
perform AWS operations; tests use scripted clients and pinned SDK stubs without
network access. This implementation does not establish artifact provenance,
authenticate a forged direct invocation, establish effective protected delivery,
or perform protected recovery. Budget guards do not cancel in-flight calls or
prove an uncertain attempt resolved. AWS operations and broker activation remain
outside the completed offline increment.

**Current coverage:** 204 offline Python tests, including nine admission
tests for transaction shape and conditions, persistent key formats,
launch snapshots, exact catalog-text digests, stable retry payloads,
fresh attempts on redelivery, duplicate/conflict classification,
generation/role-replacement behavior, slot/accounting scope, resolution
denials, and unexpected-record rejection. Sixteen executor tests cover
exact submission payloads, owner checks, client settings, acknowledgments
after SDK retries, collision lookups, current gate eligibility, cancellation
reasons, known rejections, preserved uncertainty, lookup failures, malformed
responses/records, and result representations that exclude sensitive record
contents and service messages. Twenty-seven dispatcher tests cover conditional
claims and result writes, exact launcher/launch inputs, the ECS retry-policy
check, repeated and competing entries, claim uncertainty, accepted/refused/
unknown launches, slot and counter changes, recording failures, retained
task identifiers, response binding checks, immutable task-lookup creation and
conflicts, and selective diagnostic evidence. Twenty-six completion tests cover
consistent reads, task/attempt/snapshot binding, atomic slot release and occupied
accounting, catalog changes, nonterminal events, early or missing records,
duplicates and competing writes, lost acknowledgements and redelivery, read
failures, and minimal terminal evidence. Twenty-two broker tests connect the
actual helpers with scripted clients and simulated authenticated delivery,
covering request/duplicate/completion flows, acknowledgement/retry decisions,
authentication and configuration failures, unresolved and inconsistent duplicates,
admission/claim/result uncertainty, fresh conditional admission on redelivery,
early completion, lost acknowledgements, and restricted diagnostics. Sixteen
additional runtime tests bring `test_broker.py` to 38 tests: fixed package and
function/resource scope bindings, role-ID attribution independent of session/body
claims, queue separation, completion without request configuration or launcher
credentials, exact catalog bytes and independent approvals, bootstrap error
redaction, exact role/Region/temporary credential use without fallback, budget
loss between stages, and pinned SDK request-model compatibility. The SDK test
constructs real Boto3 clients with fake credentials and Botocore `Stubber`, blocks
network access, and fails rather than skips if dependencies are missing.
These tests inspect generated operations, supplied records, client construction,
and scripted or SDK-stubbed responses. They do not execute DynamoDB conditions or
actual HTTP retries, launch ECS tasks, or prove AWS concurrency, authentication,
effective IAM, or fencing. Twenty-four plan-only broker Terraform tests cover the
infrastructure contract, including scoped gate access, 60/360-second timing,
and disabled activation. Seven completion-delivery tests cover optional creation,
family routing across revisions, exact-rule queue submission policies, failure
routing/alarms, scoped consumer permissions, and rejected scope/family inputs.
Five request-delivery tests cover the unconditional submission deny by default,
exact role allowlisting without grants or activation, preserved TLS protection,
and rejection of wildcard, cross-account, and STS session ARNs.
Three gate tests, eight Scheduler tests, and four admission-specific baseline
tests cover storage, key ownership, foundation
wiring, and schema-v2 request envelopes.

**Initial increment validation (historical):** Implementation commit
`97dbda7f6dc1defd19cab4b565d3e9fc0d53398a` passed Terraform Module Tests
run #105: 26 broker tests under Python 3.12.16, 64 Terraform native tests,
and 19 IAM regression tests.

[CI evidence](https://github.com/jcub-i0/terraform-secure-baseline/actions/runs/45492053955)

That historical run covers the initial 26-test helper increment, not the
current 204-test suite. Offline results do not establish live AWS
qualification or proof of zero drift.

#### Producer identity and authorization

The initial supported category is trusted infrastructure-level job
requests authorized by AWS producer-role identity.

The broker verifies the producer and its permission to request a job.
A trusted application producer remains responsible for required
application-user and tenant authorization. Jobs requiring the broker
to independently verify delegated authorization need a separately
approved contract.

The runtime bootstrap implements attribution using the SQS system `SenderId`
in assumed-role `role-id:session-name` form. It extracts the role ID and maps
it through the protected catalog to a stable logical producer identity and
its permitted jobs. This attribution is trustworthy only under the independently
enforced delivery and invocation controls below.

The request queue now restricts submission through `request_producer_role_arns`,
a set of exact IAM role ARNs in the approved cluster's account and partition.
The default empty set produces an unconditional `sqs:SendMessage` deny; existing
compositions must configure approved producers before submissions can succeed.
A nonempty set uses `ArnNotEqualsIfExists` on `aws:PrincipalArn` to deny other
or missing principal identities. The existing insecure-transport deny remains,
and the policy adds no Allow grants. Scheduler producers use their execution-role
ARNs; wildcard, STS session, and schedule ARNs are not accepted.

Queue admission by role ARN remains separate from catalog job authorization by
role ID. A replacement role with the same ARN still needs its new role ID mapped
in the protected catalog. Producers also require separate SQS/KMS permissions
and protected role trust. Changing the allowlist does not remove already queued
messages, close the admission gate, or establish a lifecycle fence.

Role-session names, request keys, schedule identifiers, message-body
claims, and custom message attributes are not authentication evidence.
A recreated IAM role must not inherit authorization solely because its
name matches a previously approved role.

This mechanism requires an independently protected SQS delivery path.
A direct Lambda caller can fabricate an SQS-shaped event; inspecting
its apparent queue ARN, event source, or SenderId cannot authenticate
that invocation.

The request submission policy is now defined. Required independent controls
include protected producer-role trust, Scheduler mutation and role-passing
restrictions, protected Lambda invocation and deployment, protected event-source
mappings, and prevention of alternate ECS launch paths.

Preserve Scheduler's schedule-group-scoped trust condition. Per-schedule
authorization also depends on controlling schedule changes and
execution-role passing.

Actual Scheduler/on-demand attribution, role replacement, and bypass
prevention require AWS qualification. Operator redrive and replay
remain unavailable until an approved workflow preserves or
independently re-establishes authorization and durable request identity.

#### Protected job catalog and deployment sequence

The initial representation is immutable schema-v1 JSON packaged as `catalog.json`
beside `broker.py` in the approved Lambda ZIP. The complete loader and fixed-file
runtime loading are implemented. A separate packaged `runtime.json` supplies
protected scope and resource approvals. Protected artifact packaging, approval,
and deployment remain outstanding.

The catalog defines producer authorization and complete approved
execution configuration: exact task-definition revision, cluster,
launcher role, task/execution roles, private subnets, approved security
groups and their effective rule union, Fargate configuration, and
execution/concurrency limits.

RunTask uses count one, public IP assignment disabled, and no
caller-controlled execution overrides.

The loaded `JobCatalog.source_sha256` identifies the exact supplied
catalog string encoded as UTF-8, including whitespace. Admission
preparation uses it for the gate comparison and request provenance.
Computing this digest does not establish approval. The runtime decodes the
packaged UTF-8 bytes directly without newline translation or JSON rewriting.
The coordinator must bind the independently approved digest to the admission
generation. Runtime cluster/network approval values must come from independent
review, not from copying the catalog's selections into its own approval inputs.

The proposed staged deployment sequence is:

1. Establish application-owned task definitions and IAM identities
   while the broker remains inactive.
2. Resolve and verify the exact identities and approved configuration.
3. Build and approve the runtime/catalog artifact.
4. Record artifact/catalog digests, S3 object version, and association
   with the approved application release and foundation publication.
5. Update the protected application deployment configuration.
6. Qualify the complete controls before activation.

The module's existing null package option permits Lambda creation to
remain omitted during initial resource establishment.

The sequence must preserve one application state, one Terraform writer,
and no reverse foundation dependency. Actual dependency-cycle and
deployment-authority checks remain required.

S3 object-version pinning alone does not prove approval or provenance.
Ordinary application CI must not substitute unauthorized code or catalog
configuration.

#### Admission generations and durable request identity

The implemented schema-v2 request envelope includes an admission generation.
The protected gate binds that generation to an approved catalog.
The caller-supplied generation is only a claim to validate.

Rotate the generation when activating a changed catalog or reopening
admission after lifecycle closure. Older-generation requests fail
closed. This intentionally rejects delayed work across those transitions
and requires coordinated producer configuration.

Scheduler now emits schema v2 and requires `admission_generation` whenever
schedules are configured. It preserves the schedule ARN and scheduled-time
request key; generation changes do not create a new request identity. Schedules
remain disabled by default and must stay disabled pending qualification.

Durable request uniqueness is scoped to:

`(application/environment, logical_producer_id, request_key)`

Do not include job key, admission generation, release version, IAM role
ID, or session name in that uniqueness key.

The original record retains the approved job and immutable execution
intent. A matching duplicate cannot launch again. Reuse of the identity
with a different job or execution intent is a conflict. A generation
change cannot create another execution opportunity or rebind an
existing request to the current catalog.

An approved role replacement may update the mapping to the same logical
producer without resetting request history. Producer authentication and
job authorization remain independent of the producer-supplied request key.

Initially retain durable request identities without automatic expiry or
cleanup. Use opaque identifiers and the minimum non-secret metadata
necessary for authorization, correlation, and recovery.

Future archival, deletion, restore, and recreation require an approved
protocol preserving replay protection. Point-in-time recovery alone does
not establish consistency with protected admission state. Do not add
automatic TTL-based deletion during C4.

#### Protected admission authority and atomic reservation

The approved model uses a separate DynamoDB gate table in the same account
and Region as the application execution ledger. The owner subsequently approved
the following authority split for the disabled runtime bootstrap checkpoint:

- A platform-controlled deployment workflow is the sole privileged writer of
  application state, including protected broker code, configuration, IAM, and
  delivery resources. Ordinary application CI cannot substitute unapproved
  artifacts or acquire this authority.
- A separate independently protected gate controller owns mutable eligibility,
  generation, catalog-binding, initialization, and lifecycle transitions.
- The application broker reads/condition-checks the gate and maintains execution
  records; it cannot mutate gate authority or its own deployment controls.

The existing `dev`, `staging`, and `prod` foundation roots now accept
`job_admission_applications`, defaulting to an empty set. `modules/security`
creates a dedicated CMK and alias per application; `baseline/main.tf` calls
`modules/ecs_job_admission_gate` with the corresponding key ARN. Each table uses
on-demand capacity, CMK encryption, point-in-time recovery, and deletion protection,
with no TTL or Terraform-managed items. The `job_admission_gates` output exposes
table/key references by application ID. The opt-in foundation contract now
publishes explicitly selected gate references; protected publication eligibility
remains separate.

Broker resources remain in application state. The optional `admission_gate`
input grants exact-table `GetItem`/`ConditionCheckItem` access and exact-key
`kms:Decrypt`, restricted to DynamoDB and the gate table/account encryption
context. Gate and key ARNs must match the approved cluster's partition, account,
and Region, and the gate must be distinct from the ledger. No gate-write grant
is added; omitting the input adds no gate access.

These are Terraform implementations, not deployed qualification. Protected
publication approval, complete deployment/invocation controls, the gate controller,
and initialization remain pending. An empty gate table authorizes no jobs.
The existing broad foundation administrative role is not an ordinary application
deployment identity; foundation ownership alone does not establish independent
protection.

Foundation Terraform must not consume application outputs or continuously
manage the coordinator's mutable eligibility records. No third workload
Terraform state is introduced.

The broker and ordinary application deployment identities must not
modify protected eligibility, generations, catalog associations, or
their protective infrastructure. The execution ledger must also be
protected against unauthorized record or infrastructure changes.

One admission transaction must check the authoritative gate and approved
generation/catalog, establish request uniqueness, acquire the job slot,
and durably register exclusive launch-attempt ownership.

Gate closure and admission must be ordered against the same authoritative
eligibility item. Foundation publication eligibility alone does not
authorize job admission.

DynamoDB transactions require the same account and Region and cannot
perform multiple actions against one item. Preparation defines schema-v1
records and admission expressions as described below. Submission and error
handling are implemented in the executor, with client construction supplied by
the runtime bootstrap; protected initialization, deployment/invocation controls,
and effective AWS permission qualification remain outstanding.

Transactional permissions derive from the underlying item actions.
Do not introduce a speculative standalone `dynamodb:TransactWriteItems`
IAM permission.

#### Approved four-record admission model

One admission operation targets a protected gate and three records in
the existing `pk`-only execution ledger. The launch attempt is embedded
in the request record for the initial one-attempt policy.

| Record | Key scope | Admission action |
| --- | --- | --- |
| Gate | `gate:v1:<sha256>` over `(application_id, environment)` | Condition-check schema/type, `OPEN` state, admission generation, catalog digest, and execution-ledger ARN. |
| Request | Existing `request:v1:<sha256>` over `(application_id, environment, logical_producer_id, request_key)` | Put the original intent and proposed attempt ownership only if the key does not exist. |
| Job slot | `slot:v1:<sha256>` over `(application_id, environment, job_key)` | Acquire an absent slot or an existing schema-v1 `SLOT` in state `FREE`; set it to `OCCUPIED` by this request and attempt. |
| Accounting | `accounting:v1:<sha256>` over `(application_id, environment)` | Require initialized accounting and atomically increment unresolved launch attempts and occupied slots. |

All key hashes use ordered, compact ASCII-escaped JSON arrays and SHA-256.
Prefixes, tuple field order, and encoding are persistent storage format
v1. Slot and accounting identities exclude producer, request, release,
and admission generation. Changing a catalog cannot create a fresh slot
or reset accounting for an existing job or application scope.

Admission uses `schema_version = 1` and `record_type` values
`GATE`, `REQUEST`, `SLOT`, and `ACCOUNTING`. The request has initial
`status = REGISTERED`. It retains application/environment, logical
producer and request identity, job, original generation/catalog digest,
attempt ID, owning invocation ID, canonical `intent_json`, and exact
`run_task_request_json`. Optional schedule metadata is retained for
correlation only.

Accepted-launch recording subsequently adds a schema-v1 `TASK_LOOKUP` in the
same ledger. It is not part of the four-record admission transaction; its
identity and terminal-recording contract are specified below.

Execution intent includes the job, launcher/task/execution roles,
approved RunTask parameters, and execution policy. Generation, catalog
provenance, invocation/attempt IDs, generated tokens, and schedule
correlation metadata are excluded from intent comparison. Therefore:

- A current-generation request with unchanged original execution intent
  is a duplicate even if the generation or catalog digest has changed.
- Reusing the durable identity with a different job or execution intent
  is a conflict.
- A stale-generation request remains ineligible; duplicate classification
  does not bypass current authentication, authorization, or gate checks.
- The original record is retained without rebinding it to the new catalog.

`prepare_admission` first resolves the request against the supplied
catalog and authenticated producer context. It produces a frozen
`PreparedAdmission`, containing four actions in this order:

1. Check the protected gate: schema v1, type `GATE`, state `OPEN`, and
   exact generation, catalog digest, and execution-ledger ARN matches.
2. Put the new request using `attribute_not_exists(pk)`.
3. Update the slot only if absent or explicitly free with the expected
   schema/type; bind it to the request key and attempt ID.
4. Update an existing schema-v1 `ACCOUNTING` record only when
   `unresolved_launches >= 0` and
   `occupied_slots >= unresolved_launches`; add one to both counters.

The transaction must succeed as a unit for admission to acquire ownership.
The accounting record requires protected initialization before admission
opens. Missing accounting must fail closed; neither admission nor a new
release may silently initialize or reset counters over existing history.

Each preparation generates a fresh attempt ID used as the DynamoDB
`ClientRequestToken` and the stored ECS `clientToken`. The frozen
transaction retains its exact parameters; `transaction_request()` returns
a fresh payload copy. Retries of that operation must retain the same
preparation. A new delivery gets a new attempt, and must not replay a
previous invocation's token to acquire its launch authority. Service
idempotency tokens supplement the durable request record.

`classify_existing_request` accepts a supplied low-level DynamoDB item
or `None` and returns `ABSENT`, `DUPLICATE`, or `CONFLICT`. Unexpected
record identity or schema raises `InvalidLedgerRecord`. No result grants
launch authority, including a duplicate whose stored owner matches the
current invocation. Absence is not a reservation, and the helper does not
read the ledger, modify the original record, or resolve concurrent writes.

Only the invocation that successfully acquires the new reservation may
progress toward dispatch. A request already present in the ledger cannot
grant a new launch opportunity. Transaction contention or infrastructure
errors must not be automatically labeled as duplicates or busy jobs.
If the transaction outcome remains uncertain, do not dispatch or release
reservations based on that uncertainty. The executor contract below
preserves that distinction; protected recovery remains unimplemented.

#### Admission executor result and retry contract

`execute_admission` accepts a frozen `PreparedAdmission`, a trusted
low-level DynamoDB client, and the current invocation ID. A mismatched
owner raises `ValueError` before client I/O. This is a local ownership
check, not authentication: runtime must freshly authenticate delivery
and prepare the request from protected context.

The executor makes one `transact_write_items` call with the original
payload and token. It performs no preflight read and has no outer retry
or cross-invocation recovery loop. Only the configured SDK retries that
submission. A result must not be treated as permission to repeat a write,
take over an original attempt, dispatch a task, or release reservations.

The frozen `AdmissionResult` separates submission certainty from its
diagnostic `reason`:

| Outcome | Contract |
| --- | --- |
| `CONFIRMED` | HTTP 200 acknowledges the exact operation, potentially an idempotent SDK replay of an earlier commit. It does not confer a new dispatch permit. |
| `DUPLICATE` | A conclusively rejected submission collides with an original request whose intent matches, and the collision lookup confirms current gate eligibility. Ownership remains with the original record. |
| `CONFLICT` | A conclusively rejected submission collides with an original request whose intent differs, and the collision lookup confirms current gate eligibility. No original record is changed. |
| `REJECTED` | The evidence establishes no commit for this submission, not for the request's lifetime. Existing reservations remain untouched. |
| `UNKNOWN` | A commit or outstanding write remains possible. End the current invocation without resubmission, dispatch, state release, or ownership transfer. Later authenticated redelivery follows the conditional admission contract below. |

Recognized service rejections establish `REJECTED` only with an HTTP
400/403 response and an explicit integer `RetryAttempts = 0`. Missing
retry metadata or a positive retry count leaves a final rejection
`UNKNOWN`: the count does not establish outcomes of earlier SDK attempts.
Timeouts, unclassified client failures, server errors, transactions still
in progress, token mismatches, and unexpected success responses also
preserve uncertainty. A successful SDK retry may confirm an earlier
commit; neither the acknowledgment nor a cached success is a fresh check
of current eligibility or authorization for another launch.

Cancellation codes retain the transaction's gate/request/slot/accounting
order. Reasons distinguish failed accounting conditions, gate ineligibility,
slot unavailability, configuration/permission faults, transient service
failures, and unclassified cancellations. `SLOT_UNAVAILABLE` is not proof
of normal contention: the condition also rejects malformed slot records.
Known faults are not hidden by a simultaneous request collision, and
missing or unfamiliar cancellation details never imply a duplicate.

Only a conclusively rejected request collision, with no gate or accounting
failure and at most a simultaneous slot-condition failure, triggers
`transact_get_items`. The executor reads the gate and original request in
one snapshot, checks the gate's schema/type, open state, generation,
catalog digest, and ledger binding, and then calls
`classify_existing_request`. A failed lookup, ineligible gate, or
missing/malformed original record preserves the known rejection of the
submission without returning an original record or acquiring ownership.
This lookup is not a dispatch claim or a replacement for lifecycle fencing.

Results retain the candidate request key and attempt ID, write/lookup AWS
request IDs, the write's SDK retry count, error codes, and cancellation
codes when available. Duplicate/conflict results include an immutable JSON
snapshot of the original request, retaining its original owner and attempt
even when they match the submitted candidate. The snapshot is internal
runtime data and must not be logged or exposed to producers. Service error messages and
cancellation items are excluded from diagnostic fields, and the original
snapshot is excluded from `repr`. Explicit serialization still requires
care to avoid exposing that snapshot.

`admission_client_config()` returns fresh Botocore `Config` arguments:
`retries = {"mode": "standard", "total_max_attempts": 3}`,
`connect_timeout = 1`, and `read_timeout = 2` seconds. The three-attempt
limit includes the initial request and applies separately to each API
call, including a collision lookup. This is a DynamoDB policy; it does
not change the separate one-attempt ECS `RunTask` policy.

The helper creates no client, and the executor trusts its supplied client.
The runtime bootstrap uses these `Config` arguments with
`ignore_configured_endpoint_urls = true`. It checks the invocation budget before
admission submission and collision lookup. Socket timeouts are not an end-to-end
deadline, and actual SDK retry/timing behavior still requires AWS qualification.
No wrapper retry may discard an earlier `UNKNOWN`
result or substitute a fresh token within the invocation to resolve uncertainty.
Later authenticated redelivery may prepare a new candidate under the same durable
request key, as described in the integrated broker contract below; it cannot
adopt an existing attempt. The protected recovery protocol remains a later
checkpoint.

#### Dispatch ownership and launch-result recording

The approved dispatcher contract is implemented in
[dispatch.py](../modules/ecs_job_broker/lambda/dispatch.py), with offline scripted
and SDK-stubbed coverage. `dispatch_admitted` receives the original `PreparedAdmission`,
its `admission_result`, the current invocation ID, a ledger client, and a
trusted `launcher_client_factory`. Request/attempt evidence and the prepared
owner must match before client I/O. A nonconfirmed admission does not enter
the dispatch protocol. Neither a caller-supplied invocation ID nor an
admission receipt is independently an authentication or launch credential.

The factory receives the stored launcher-role ARN and must return an ECS
client using that job's launcher identity and approved Region. Client setup
must not launch tasks. The dispatcher checks an effective integer
`total_max_attempts = 1` before acquiring the claim. Factory failure or an
invalid retry policy leaves existing reservations untouched. The runtime bootstrap
implements exact-role assumption, explicit Region and temporary ECS credentials,
connection/read timeouts, and invocation-budget guards. Effective IAM and actual
timing behavior remain qualification requirements. The ledger client uses the
existing bounded DynamoDB configuration.

One dispatch claim transaction targets three existing ledger records:

1. Update the request from `REGISTERED` to `DISPATCHING`, requiring schema/type,
   the original invocation owner, attempt, execution intent, and exact launch
   snapshot, plus absence of a prior `dispatch_id`. Store the new dispatch ID.
2. Condition-check the schema-v1 `SLOT` in `OCCUPIED` state, bound to the same
   request, attempt, and job.
3. Condition-check schema-v1 `ACCOUNTING` with `unresolved_launches >= 1`
   and `occupied_slots >= unresolved_launches`.

The claim changes neither counter and creates no additional record. The dispatcher
generates a fresh `dispatch_id` for each entry, using it as the claim's
`ClientRequestToken`. SDK retries within that entry retain the same token and
parameters. A new entry receives a new token, so it cannot replay an earlier
claim's cached success; its conditional write must acquire a still-unclaimed
request. The claim ID is never accepted as a caller-supplied reusable permit.

Only a confirmed claim proceeds to one `run_task` call with the stored
parameters and original ECS client token. A rejected or uncertain claim
stops before ECS and performs no cleanup or ownership-recovering read.
The claim does not recheck an open gate: the original admission registered
an obligation that remains accounted for after closure. Fence completion
must wait for that obligation to be resolved or safely fenced.

`DispatchResult` separates `claim` and `recording` write evidence from the
`launch` observation. Write outcomes are `NOT_ATTEMPTED`, `CONFIRMED`,
`REJECTED`, and `UNKNOWN`; launch outcomes are `NOT_ATTEMPTED`, `ACCEPTED`,
`REJECTED`, and `UNKNOWN`. Claim and recording writes preserve uncertainty
after unobserved SDK attempts, following the same conservative response
contract as admission submission.

The initial ECS classifier requires explicit `RetryAttempts = 0` for a
conclusive observation. An HTTP 200 response with exactly one task ARN and
no failures can be `ACCEPTED`. The task ARN must match the admitted partition,
account, and Region; a cluster-qualified ARN must identify the expected
cluster. Returned cluster/revision fields, when present, must match the
stored request. Optional task fields are not required to be present.

An HTTP 200 response with an empty tasks list and nonempty failures carrying
reason codes can be `REJECTED` when no failure identifies a task that may
need tracking. The supported exception refusals are `AccessDeniedException`,
`BlockedException`, `ClusterNotFoundException`, `InvalidParameterException`,
`PlatformTaskDefinitionIncompatibilityException`, `PlatformUnknownException`,
and `UnsupportedFeatureException`. They require HTTP 400/403, zero SDK
retries, and absent or empty `resourceIds` before they can resolve the launch
as rejected.

Timeouts, server errors, generic `ClientException`, `ConflictException`,
unfamiliar errors, missing/positive retry metadata, and contradictory or
unexpected responses remain `UNKNOWN`. Available task identifiers from
task responses, failure resources, and token conflicts are retained for
reconciliation. HTTP success alone does not establish an accepted task,
and acceptance does not establish application completion.

After observing ECS, the dispatcher attempts a separate recording transaction
with a fresh token distinct from admission and claim tokens. It targets the
three records below, plus an immutable task-lookup put for an accepted launch.
Every request update requires the same owner, attempt, `dispatch_id`,
execution intent, launch snapshot, and prior `DISPATCHING` state. Every
transaction checks matching slot ownership and positive valid accounting:

| Observed launch outcome | Request update | Slot operation | Accounting operation |
| --- | --- | --- | --- |
| `ACCEPTED` | Set `LAUNCH_ACCEPTED`, `task_arn`, and `launch_observation_json`. | Check the occupied slot; retain its owner. | Subtract one unresolved launch; leave occupied slots unchanged. |
| `REJECTED` | Set `LAUNCH_REJECTED` and `launch_observation_json`. | Set the matching slot to `FREE`; remove its request and attempt bindings. | Subtract one from both counters. |
| `UNKNOWN` | Set `LAUNCH_UNKNOWN` and `launch_observation_json`. | Check the occupied slot without changing it. | Check accounting without decrementing either counter. |

Only an `ACCEPTED` result adds the fourth action: create a `TASK_LOOKUP`
requiring `attribute_not_exists(pk)`. A lookup conflict rejects the entire
recording transaction and cannot reassign the task. Accepted recording thus
has four cancellation-reason positions: request, slot, accounting, and lookup.
Claims and rejected/unknown result transactions retain three positions.

These changes commit together or not at all. Expected-state/attempt/claim
conditions prevent repeated result processing from decrementing counters
again. The original request identity, intent, and provenance are retained.
`launch_observation_json` contains structured outcome/reason data, AWS request
ID and retry count, error/failure codes, and available task/resource ARNs;
it excludes full task payloads, service messages, and failure-detail text.

An accepted task remains an accepted in-memory observation even if recording
is rejected or uncertain. A failed recording may leave `DISPATCHING` or an
already-committed result; no additional ECS call or cleanup follows. Likewise,
a confirmed write of `LAUNCH_UNKNOWN` records uncertainty without resolving
the obligation. `NOT_ATTEMPTED` describes this dispatcher entry and does not
release an existing reservation. The completion contract below handles tasks
whose acceptance was durably recorded. Uncertain launches and failed launch
recording remain obligations for protected recovery.

#### Task lookup and terminal-state recording

The owner approved an immutable task lookup and protected ECS `STOPPED` event
contract for offline implementation. [completion.py](../modules/ecs_job_broker/lambda/completion.py)
implements `record_task_completion` through a supplied low-level DynamoDB client.
The caller supplies protected application/environment identifiers, the ledger
table ARN, and one decoded event whose delivery origin it has authenticated.

Each accepted launch creates a schema-v1 `TASK_LOOKUP` in the existing `pk`-only
ledger, atomically with `LAUNCH_ACCEPTED` and its accounting update:

- Key: `task:v1:<sha256>` over `(application_id, environment, task_arn)`, using
  the same ordered compact ASCII-escaped JSON-array encoding as other keys.
- Fields: schema/type, application/environment, `task_arn`, `request_pk`,
  `attempt_id`, and `dispatch_id`.
- Creation requires an absent key. The lookup is retained after completion;
  this checkpoint introduces no expiry, reassignment, deletion, or backfill.

The lookup enables direct strongly consistent reads without a secondary index
or a ledger scan. It identifies the candidate request; the original request and
conditional transaction still establish the exact launch binding. The admission
model, launch attempt token, and approved ECS parameters remain unchanged.

The delivery path is ECS Task State Change events through an EventBridge rule
and encrypted completion queue to the broker. Terraform now defines this path,
queue submission restrictions, scoped consumer IAM, and failure handling as
described below. Protected deployment/invocation controls, key-policy wiring,
and deployed delivery qualification remain pending. The handler can route a
distinct configured completion queue, or reject completion routing when its ARN
is `null`. Ordinary application producers and direct Lambda callers must not be
able to inject trusted completion evidence.
Checking event `source`, type, account, or Region alone does not authenticate delivery.

The helper requires task-level `lastStatus = STOPPED`. A desired stop,
individual container exit, or missing task observation cannot release capacity.
It checks event account/Region and ECS ARN scope against the protected ledger
context, then consistently reads the lookup and original request. Schema/type,
application/environment, request, attempt, dispatch, and task bindings must
agree. The event cluster and exact task-definition revision must match the
original stored launch; the attempt token, job, and execution-intent snapshot
must also be consistent.

For an accepted launch, one three-item transaction performs:

1. Update the original request from `LAUNCH_ACCEPTED` to `TASK_STOPPED` and
   store `completion_observation_json`. Require the same schema/type, scope,
   job, original owner, attempt, dispatch, task ARN, intent, and launch snapshot,
   with no prior completion evidence.
2. Set the schema-v1 job slot from `OCCUPIED` to `FREE` and remove its request
   and attempt bindings, requiring the exact request/attempt/job ownership.
3. Decrement only `occupied_slots`, requiring schema-v1 `ACCOUNTING`,
   `unresolved_launches >= 0`, and `occupied_slots > unresolved_launches`.

The strict accounting comparison preserves the unresolved-launch count and
prevents occupied capacity from falling below it. All three changes commit
together. A fresh completion transaction token is distinct from admission and
dispatch tokens; SDK retries retain that completion payload and token. Durable
prior-state and ownership conditions prevent double release on later delivery.
Completion requires neither an open gate nor the current catalog generation:
previously recorded tasks must remain drainable after closure and across releases.

`CompletionResult` separates the outcome/reason from recording `WriteEvidence`
and structured read-failure diagnostics. `RECORDED` means the transaction was
acknowledged; `ALREADY_RECORDED` means a consistent original `TASK_STOPPED` record
already contains matching terminal evidence and no new write occurs. An old
notification therefore cannot release a subsequently acquired slot. A consistent
nonterminal event is `IGNORED` before ledger I/O. Invalid event/record bindings or
a conclusively rejected transaction return `REJECTED`, with distinct reasons.
Read failures, unexpected read responses, and uncertain writes return `UNKNOWN`.

A missing lookup/request or a still-unresolved launch returns `DEFERRED`. This
includes an event arriving before accepted-launch recording, an untracked task,
or an older accepted record without a lookup; absence cannot distinguish these
cases. The caller must retain evidence for later processing or protected recovery.
This helper does not create missing lookups, resolve unknown launches, or release
their reservations. Queue acknowledgement, retry/failure routing, and retained
delivery evidence require deployed runtime integration; the broker adapter below
implements the offline acknowledgement/retry decisions.

A lost completion acknowledgement may hide a committed transaction. The helper
performs no separate cleanup or outer retry; a later delivery can consistently
observe the original terminal record. Competing conditional writes cannot both
release the same reservation. Scripted tests model these responses; AWS
transaction execution, event authenticity, and delivery behavior require
qualification.

`TASK_STOPPED` establishes termination, not application success. Nonzero exits
and startup failures may release capacity after the task stops. Retained evidence
includes task/cluster/revision identifiers, event ID/time/resource version,
stopped time/code, and available container names and exit codes. Optional
diagnostics do not determine release eligibility; full task payloads, overrides,
and free-form stop/container reasons are excluded.

#### Completion-event infrastructure

The application-owned `ecs_job_broker` module accepts optional
`completion_delivery = { queue_cmk_arn, task_definition_family_arns }`.
The default `null` creates no completion resources or consumer grants. Configured
delivery requires jobs, an exact CMK ARN, and revision-free family ARNs in the
approved cluster's partition, account, and Region, covering every current job.

[events.tf](../modules/ecs_job_broker/events.tf) defines a default-bus rule for
`aws.ecs` / `ECS Task State Change`, the exact account/Region/cluster, and task-level
`lastStatus = STOPPED`. Each family uses an ARN prefix ending in `:` so older
revisions still match without admitting similarly named families. Routing does
not depend on successful exit codes or the current catalog revision. Retired
families and broker infrastructure must remain until tasks and pending events
have drained; Terraform cannot establish that historical drain condition.

The target preserves the complete original event. [queue.tf](../modules/ecs_job_broker/queue.tf)
defines the distinct encrypted standard completion queue with 360-second
visibility, four-day retention, and `maxReceiveCount = 5`. Its processing DLQ
accepts redrive only from that queue. EventBridge uses a separate delivery DLQ
with a retry policy bounded at 86,400 seconds and 185 attempts. Both DLQs use the
supplied CMK and 14-day retention. [alarms.tf](../modules/ecs_job_broker/alarms.tf)
routes either DLQ's visible-message alarm and EventBridge's
`InvocationsFailedToBeSentToDlq` alarm to the existing `alarm_topic_arn`.

All completion queues deny insecure transport. The completion queue and delivery
DLQ allow `events.amazonaws.com` to send only for the exact rule and source account;
separate explicit denies reject non-EventBridge senders and other or absent source
rule ARNs, including callers with independent same-account IAM send grants.
The processing DLQ retains SQS-managed redrive and has no EventBridge send grant.
The broker receives only receive/delete/attribute access to the completion queue
and decrypt access to its exact CMK through regional SQS with that queue's
encryption context. No send, DLQ-consumption, or replay grants are added.

The externally supplied application-dedicated CMK policy must separately authorize
EventBridge's `kms:GenerateDataKey` and `kms:Decrypt` operations. The module neither creates that
key nor manages its policy. The `broker_completion_delivery` output groups `queue`,
`dlqs.delivery`, `dlqs.processing`, `rule`, and `event_source_mapping_uuid`;
the protected runtime package must bind its `completion_queue_arn` to `queue.arn`.
The mapping exists only when a Lambda package is configured.

The rule is `DISABLED`, both SQS mappings have `enabled = false`, and Lambda
reserved concurrency stays zero. A disabled rule captures no events. Queue policy
restrictions do not protect against unauthorized deployment/policy changes or
forged direct Lambda invocation; independent authority controls and effective
IAM/KMS/delivery qualification remain required. Finite DLQ retention is not
automatic recovery or proof permitting slot release, replay, or fence completion.

#### Integrated broker orchestration and delivery disposition

The owner approved the integrated offline contract implemented by
[broker.py](../modules/ecs_job_broker/lambda/broker.py). `process_delivery`
connects the existing catalog, admission, dispatch, and completion helpers.
`handle_sqs_event` accepts exactly one record and uses the current invocation ID
with supplied protected configuration, clients, and an authentication adapter.
The configured `broker.lambda_handler` now bootstraps this adapter as described below.

The injected `authenticate_delivery(record)` must establish protected delivery
provenance and return `AuthenticatedDelivery` with a trusted request/completion
kind and producer attribution. Body fields cannot select that trusted route or
identity. Creating this object, matching queue ARN or `SenderId`, or checking
event shape does not authenticate an invocation. Tests simulate the trusted
boundary. The production bootstrap checks queue and sender metadata. Request and
completion queue restrictions and invocation/launcher restrictions for registered
runtime roles are now defined. Protection against other identities, deployment
controls and remaining bypass prevention still require integration and qualification.

Requests load the supplied protected catalog and require its application/environment
to match runtime scope before admission. Completion uses the original launch
snapshot and does not load the current catalog, evaluate the admission gate, or
construct a launcher client. Gate closure and catalog replacement must not prevent
terminal recording for an already-recorded task.

`DeliveryResult` contains `ACK` or `RETRY`, a diagnostic reason, and available
request/attempt/dispatch/task identifiers and error code. `ACK` establishes that
message handling is complete; it does not establish application-job success.

| Condition | Disposition and authority |
| --- | --- |
| ECS `ACCEPTED` or conclusive `REJECTED`, with result recording `CONFIRMED` | `ACK`; the launch outcome is durably recorded. |
| Eligible matching duplicate with consistent original `LAUNCH_ACCEPTED`, `LAUNCH_REJECTED`, or `TASK_STOPPED` evidence | `ACK`; no dispatch or ownership transfer. |
| Duplicate `REGISTERED`, `DISPATCHING`, or `LAUNCH_UNKNOWN`; malformed or inconsistent resolved record | `RETRY`; preserve the original attempt. |
| Invalid, unauthorized, stale, or conflicting request; gate/slot/accounting denial; authentication or infrastructure failure | `RETRY`; retain the reason for bounded failure handling. |
| Admission `UNKNOWN`, launcher setup failure, unconfirmed dispatch claim, launch `UNKNOWN`, or unconfirmed result recording | `RETRY`; no further dispatch, takeover, or reservation cleanup in this invocation. |
| Completion `RECORDED`, `ALREADY_RECORDED`, or `IGNORED` | `ACK`; a consistent nonterminal event requires no terminal write. |
| Completion `DEFERRED`, `REJECTED`, or `UNKNOWN` | `RETRY`; preserve delivery for later processing or investigation. |

A recorded `LAUNCH_UNKNOWN` remains unresolved. Duplicate classification requires
current producer authorization plus the executor's gate and intent checks. Resolved
duplicates additionally require original owner/attempt/dispatch identity,
consistent stored launch parameters and launch observation, and matching terminal
evidence for `TASK_STOPPED`. The returned duplicate identifiers belong to the
original attempt. A duplicate never passes to dispatch.

Uncertainty ends the current invocation without an outer retry or replacement
token. On a later authenticated request delivery, preparation creates a fresh
candidate attempt under the same durable request key. Conditional creation
arbitrates admission. If the earlier uncertain operation committed, the original
record remains owned by its original attempt; unresolved work is retried without
takeover. If it did not commit and the fresh candidate wins all admission
conditions, that candidate may proceed through the normal dispatch claim.
Neither SQS delivery identity nor receive count grants execution authority.

`handle_sqs_event` returns a serializable result only for `ACK` and raises
`RetryDelivery` otherwise. Authentication failures and unexpected processing
exceptions fail the invocation with diagnostic codes rather than raw exception
messages. Results exclude message bodies, catalog contents, and internal ledger
snapshots; unbound completion-event task fields are not echoed into results.

The adapter follows the existing batch-size-one contract without partial-batch
responses, manual SQS deletion, or manual failure forwarding. Request delivery
uses the configured bounded queue-to-DLQ path once integrated and activated.
Completion transport and its separate failure paths are also defined in Terraform
but remain disabled pending protected integration and qualification. A DLQ
arrival does not resolve an execution, release capacity, or complete a lifecycle
fence; queue retention is finite and protected recovery remains required.

#### Runtime bootstrap, SDK, and invocation-budget contract

The owner approved implementation of the runtime bootstrap with activation
disabled. The configured `broker.lambda_handler` lives in the existing
[broker.py](../modules/ecs_job_broker/lambda/broker.py); this checkpoint adds no
Python modules. It composes the existing helpers rather than creating a second
execution path.

The handler accepts exactly one SQS record and reads fixed `runtime.json` beside
its own source. The schema-v1 configuration contains stable `application_id` and
`environment`, the unqualified `function_arn`, `ledger_table_arn`,
`request_queue_arn`, and `completion_queue_arn` (a distinct queue or `null`).
The function ARN must match Lambda context; an alias/version qualifier on the
invoked ARN may refer to the same configured function. Resource ARNs must match
the function's partition, account, Region, and expected service. Neither event
fields nor custom message attributes select configuration files or trusted scope.

Request processing additionally requires `requests.gate_table_arn` and
`requests.catalog_approvals`, containing `approved_cluster_arn`,
`approved_private_subnet_ids`, and `approved_security_groups_by_job`. The gate
must be distinct from the ledger, and the cluster must match function scope.
The handler reads the fixed `catalog.json` bytes without rewriting them, then
uses the existing catalog validators with these independently approved values.
Completion processing needs only common configuration and a ledger client;
it does not load the catalog or request-specific configuration, inspect gate
eligibility, or construct STS/ECS clients.

The adapter requires SQS source/Region consistency and exact configured queue
ARNs. Requests use the system `SenderId` role ID for catalog authorization;
session names and body/custom-attribute identity claims confer no authority.
Only the distinct configured completion queue can select completion processing.
These are consistency and attribution checks under an independently protected
transport, not proof that a direct invocation came from SQS. Platform controls
must prevent ordinary direct invocation, unauthorized queue submission/mutation,
and unauthorized event-source-mapping or Lambda deployment changes before activation.

All SDK clients use the Region derived from the verified function ARN,
standard retry mode, and `ignore_configured_endpoint_urls = true`:

| Client | Credential authority | Total attempts per API call | Connect/read timeouts |
| --- | --- | --- | --- |
| DynamoDB | Broker execution role | 3, including the initial request | 1 / 2 seconds |
| STS | Broker execution role | 1 | 1 / 2 seconds |
| ECS | Explicit credentials returned for the exact stored launcher role | 1 | 1 / 3 seconds |

After confirmed admission, the launcher factory requests an STS session for
the stored job-specific role, with `DurationSeconds = 900` and session name
`broker-<Lambda aws_request_id>`. It requires all three temporary credential
fields and an expiration more than 65 seconds ahead. Missing, incomplete,
or expiring credentials fail setup without using broker credentials for ECS.
There is no cached launcher session or fallback. This establishes client
construction behavior; live qualification must verify effective role identity,
permissions, and session behavior.

The deployment package must include the Python 3.12 dependencies in
[requirements-sdk.txt](../modules/ecs_job_broker/lambda/requirements-sdk.txt):
Boto3 `1.43.118`, Botocore `1.43.118`, s3transfer `0.19.0`, jmespath `1.1.0`,
python-dateutil `2.9.0.post0`, six `1.17.0`, and urllib3 `2.7.0`. Package the
complete pinned set with the source and configuration; review and refresh pins
before release. The Terraform Module Tests workflow installs this same set
before the 204-test suite. SDK coverage uses request models and `Stubber` with
fake credentials and network access blocked; it does not exercise actual HTTP
retries or prove deployed SDK behavior. Packaging does not establish provenance,
and the protected artifact publishing/approval pipeline remains unimplemented.

Terraform now configures a **60-second Lambda timeout** and **360-second request
and completion queue visibility timeout**, six times the function timeout. Batch
size remains one with a zero-second batching window. The handler uses Lambda context's
`get_remaining_time_in_millis()` to guard operation starts:

| Stage about to start | Minimum remaining invocation time |
| --- | --- |
| Bootstrap | 15 seconds |
| New request admission after catalog resolution/preparation | 50 seconds |
| Admission submission or collision lookup | 15 seconds |
| Launcher setup, including STS | 35 seconds |
| Dispatch ownership claim | 32 seconds |
| Single ECS launch call | 20 seconds |
| Launch-result recording | 15 seconds |
| Completion task-lookup read | 45 seconds |
| Completion original-request read | 30 seconds |
| Terminal-state transaction | 15 seconds |

The production handler supplies budget callbacks to admission, dispatch, and
completion; injected/offline callers may omit them. A failed guard stops further
operations and causes retry handling without releasing state or granting another
launch. Budget exhaustion after admission can leave `REGISTERED`; after the
claim or ECS call it can leave `DISPATCHING` with unresolved/occupied accounting.
Completion budget loss never authorizes speculative release. Guards reserve time
for subsequent work but cannot cancel in-flight calls or establish that an
uncertain operation has finished. Actual SDK backoff, network timing, and late
execution behavior require AWS qualification and protected recovery.

Bootstrap faults return retry diagnostics without raw configuration, credentials,
message bodies, or service exception text. The handler does not initialize
gate/accounting records, mutate its deployment/IAM, implement the gate controller,
or recover uncertain attempts. Existing Terraform environment variables
`BROKER_QUEUE_URL` and `EXECUTION_LEDGER_NAME` remain present; this bootstrap uses
the packaged configuration instead. Terraform does not generate the package files.
Reserved concurrency stays zero, both SQS mappings and the completion-event rule
stay disabled, and schedules must remain disabled.

#### Launch ownership and lifecycle fencing

Every launch attempt must be durably registered before dispatch.
Only the invocation acquiring exclusive launch ownership may dispatch.
Duplicate delivery must not grant another launch opportunity.

The required lifecycle sequence is:

1. Close admission.
2. Resolve or safely fence every outstanding launch attempt.
3. Complete the launch fence.
4. Drain tracked tasks.
5. Authorize operations requiring quiescence, including database
   parking or teardown.

If closure precedes admission, the admission transaction fails.
If admission precedes closure, the registered attempt remains an
outstanding obligation.

An already-admitted attempt may complete after admission closes.
The fence remains incomplete, and draining cannot begin while a late
launch remains possible.

Discovery must account for every outstanding attempt across relevant
releases and catalog generations, including interrupted invocations,
uncertain ECS outcomes, and failed result writes. An empty incomplete
or eventually consistent result does not establish fence completion.

The approved model uses the application/environment accounting record
across every release and generation. `unresolved_launches` counts attempts
whose launch outcome is not conclusively recorded or that may still
produce a task. `occupied_slots` also includes slots held by known tasks.
The counters establish whether obligations remain; retained request
records identify those obligations for investigation and recovery.

The following counter transitions are approved requirements for execution
and reconciliation code. Admission increments, dispatch launch-result updates,
and terminal-state slot release have scripted-client coverage. Protected event
delivery integration, deployed coordination, and recovery remain outstanding:

| Transition | `unresolved_launches` | `occupied_slots` |
| --- | --- | --- |
| New admission | Add one | Add one |
| Launch conclusively recorded with a task | Subtract one | Unchanged |
| Conclusive failure with no remaining launch possibility | Subtract one | Subtract one |
| Previously recorded task conclusively terminates | Unchanged | Subtract one |
| Timeout, lost response, or interrupted executor | Unchanged | Unchanged |

Result and terminal-state transitions must update the request, relevant
slot state, and counters transactionally, conditioning on the expected
attempt and prior state. Duplicate processing must not decrement counters
twice. A known running task must retain its occupied slot after its launch
attempt is resolved.

Fence completion requires the same gate to remain closed for the same
closure operation and `unresolved_launches == 0`. Subsequent workload
quiescence additionally requires `occupied_slots == 0`. The coordinator
must establish these conditions transactionally when recording the
corresponding lifecycle transition. Concrete coordinator operations and
the closure-operation binding remain unimplemented.

An empty scan cannot replace these conditions. The later implementation
must demonstrate complete accounting, trustworthy outcome resolution,
and protected initialization and restore behavior. Counters must not be
reset on catalog changes, releases, or role replacement. The shared
accounting item introduces contention across jobs in the same application;
that tradeoff is accepted for this initial model.

A resolved launch attempt is distinct from a released job slot.
A known running task retains its slot until trustworthy terminal
resolution. Task lookups and terminal recording implement the offline
correlation/update contract; authenticated event delivery and operational
monitoring remain required for deployed behavior.

#### Initial dispatch policy and protected recovery

Before dispatch, persist an explicitly chosen ECS clientToken and
immutable ECS request parameters.

The approved initial RunTask policy is one Botocore attempt using
`total_max_attempts = 1`. The dispatcher checks the supplied client's retry
configuration; the bootstrap sets explicit connection/read timeouts and checks
remaining invocation time as specified above.

Scope this configuration to the ECS launch client. It is a conservative
initial implementation policy, not an immutable architectural requirement
or a guarantee of exactly-once ECS execution.

An initial request can create a task even if its response is lost.
Multiple invocations must still be prevented from independently
obtaining launch ownership.

ECS client-token protection is time-limited and supplements the durable
ledger. Do not rely on an SDK-generated token for cross-invocation
request identity.

No further RunTask call is permitted after an attempt is conclusively
resolved. SQS redelivery, executor timeout, or lease expiry cannot
automatically transfer ownership or authorize another dispatch.

A crash after ownership registration but before transmission may leave
the attempt unresolved. This availability tradeoff requires protected
recovery; it does not justify automatic reservation release.

Recovery must establish the original outcome and that no remaining
executor or outstanding dispatch can produce a late launch. A single
negative task observation, expired credentials, changed epoch, DLQ
arrival, or elapsed timeout is insufficient on its own.

If safe reconciliation cannot be established, retain the unresolved
attempt and block fence completion. The dispatcher implements the initial
conclusive ECS classifier described above; effective behavior requires AWS
qualification. The configured timeout values and budget guards do not replace
protected completion-event delivery or the outstanding recovery procedure.

#### Implementation and activation boundaries

The owner accepted the request schema, producer mapping, catalog,
generation, uniqueness/conflict, and override-rejection contracts for
the offline helper work, and subsequently approved the four-record
admission model, executor design, dispatch ownership and result recording,
the immutable task lookup and protected ECS `STOPPED` event contract,
integrated orchestration with acknowledgement/retry decisions, and the authority
split and disabled runtime bootstrap for offline implementation. These contracts
preserve explicit outcome certainty,
operational diagnostics, bounded SDK retries, conditional dispatch ownership,
and atomic launch/terminal result and accounting transitions.

Offline fixtures may supply simulated authenticated identity context.
They do not prove AWS attribution or effective lifecycle fencing.

Approval covers admission, dispatch, task lookup, completion, orchestration,
and runtime bootstrap source with scripted and SDK-stubbed coverage and simulated
protected delivery. Terraform implementation also covers the 60/360-second
settings, foundation gates and keys, scoped broker gate permissions, schema-v2
Scheduler payloads, request-queue producer restrictions, and completion-event
transport, consumer IAM, failure queues, alarms, and application-job encryption
keys/service policies while activation remains disabled. It does not authorize AWS
execution, completion-event infrastructure deployment, or ECS task launches.
Before actual AWS execution, implement and approve the concrete policies and
provisioning for the accepted deployment/invocation authority split, gate controller
and initialization, coordinator lifecycle operations, and protected request/completion
delivery. The bootstrap supplies
role-scoped SDK clients and budget guards, whose effective behavior still requires
qualification. These controls must preserve the approved admission/accounting
contract and independent protection. Actual SDK retries, transaction races, ECS
outcomes, and runtime recovery require AWS qualification.

Before activation, implement and qualify producer authentication,
protected artifact deployment, IAM ceilings, network admission,
alternate-path prevention, lifecycle fencing, execution monitoring,
and protected recovery.

The cohesive offline execution path and runtime bootstrap are implemented.
Remaining implementation includes enforcing the approved deployment/invocation
authority split, protected artifact publication and foundation-release eligibility,
gate initialization and lifecycle
operations, protected application deployment and request/completion delivery integration,
runtime monitoring beyond the defined failure alarms, and protected recovery.
Artifact approval and live positive/negative qualification also remain required.
The approved authority split does
not by itself provision or qualify these controls, or activate the broker.

Keep Lambda reserved concurrency at zero, both SQS mappings and the completion
rule disabled, and schedules disabled throughout unqualified development.

#### Application backend and deployment authority

PR #1009 implements `modules/application_state_backend`, called through the
default-empty `application_state_backends` map in `bootstrap/<env>/state`.
Each configured application/environment gets a dedicated bucket and CMK,
versioning, native locking, and resource policies separating state access from
backend administration. The backend uses `application.tfstate`; its infrastructure
belongs to state-bootstrap, while the application state owns workload resources.
The module and three bootstrap roots have 14 mocked Terraform cases included in
CI. This is implementation coverage, not AWS authorization or runtime evidence.

**Implemented deployment identities and scoped application authority:**
[`modules/application_github_iam`](../modules/application_github_iam/README.md)
creates separate Plan/Apply roles through the default-empty
`application_deployments` map in the `dev`, `staging` and `prod` account roots.
Account-bootstrap owns these roles and policies, reusing the provider exported
by `platform_github_iam`; state-bootstrap retains the backend bucket and CMK.
The account output `application_deployment_roles` exposes each application's
identities. The existing image-publisher role receives no new authority.

Trust and permissions use `aws_iam_policy_document` data sources. Trust requires
the exact GitHub audience and repository/environment subject, with distinct
Plan/Apply environments after colon encoding and case folding. Plan can read
the exact state object; Apply can also write it. Both can manage the exact lock
object and use the backend CMK through regional S3 with the account/bucket
conditions required by S3 Bucket Keys. Neither receives state-deletion or backend
administration grants. When runtime authority, completion delivery, Scheduler and
ECS task infrastructure scope are all absent, each existing managed policy is attached to
its role and used as its permissions boundary. Any of these scopes selects a
separate deployment ceiling; the exact grants stay attached and the broader
ceiling is never attached as a permission grant.
Backend-only access remains the default.
GitHub repository/environment protections and trusted workflow code remain
separately governed prerequisites; IAM trust alone does not establish them.

The optional `broker_infrastructure` object is forwarded through all three
account roots and supplies approved ledger/log CMK ARNs. Its default `null`
preserves existing backend-only behavior. The policy document in
[`broker_infrastructure_policies.tf`](../modules/application_github_iam/broker_infrastructure_policies.tf)
uses exact ARNs for the broker's five queues, execution ledger and log group,
derived from the shared `name_prefix` in
[`locals.tf`](../modules/application_github_iam/locals.tf).
This allows account-bootstrap to establish permissions
before application resources exist. Plan receives configuration reads; Apply also
receives infrastructure-management permissions, including queue-policy changes
and deletion. Within this infrastructure document, regional log-group metadata
discovery is the only Allow with `Resource = "*"`.

Both roles may describe the approved ledger/log CMKs. Apply may use the ledger
key only through regional DynamoDB with the table/account encryption context;
grant creation is limited to service-mediated AWS-resource grants on that key.
The keys must belong to the same account and Region and differ from the backend
CMK. This adds no key-policy administration; application-job service key policies
are foundation-owned under PR #1020, with composition and effective authorization
still requiring qualification. The infrastructure document contributes to each
role's exact grant and deployment ceiling, preserving backend permissions and
account-bootstrap ownership.

When enabled, explicit denials on both deployment roles cover direct ECS launches
and ECS Exec, Lambda invocation, role assumption, SQS message operations, and
DynamoDB item/transactional/PartiQL access. These are deployment-role protections,
not completed controls for every caller. Infrastructure deletion remains possible
under the Apply grant and requires protected lifecycle sequencing.

**Implemented runtime boundaries and IAM/Lambda deployment permissions:**
The default-empty `runtime_roles` map and optional `broker_lambda` object are
forwarded through all three account roots. Protected account-bootstrap configuration
supplies each exact role name, independently approved ceiling JSON and optional
managed-policy allowlist. The module renders those ceilings with
`aws_iam_policy_document` and owns the resulting policies under
`/application-runtime/`; application state continues to own the runtime roles.
Account roots expose `application_runtime_permissions_boundary_arns`, keyed by
application and exact role name, for application composition to consume.

Plan receives role/policy reads. Apply may create and manage the approved roles;
creation, trust and inline-policy changes require each role's exact paired
boundary. Managed-policy attachments are limited to the approved list for that
role. Apply's `PassRole` grants select Lambda, ECS tasks or Scheduler as appropriate
and exclude launchers. Both the exact Apply grant and deployment ceiling include
`iam:ListInstanceProfilesForRole`, needed by the provider's role-deletion path.
Boundary removal and managed-policy administration are explicitly denied.
Role-management grants retain exact pairings in groups of four roles to stay
within managed-policy size limits.

The workload module accepts separate task/execution boundaries, the broker accepts
separate broker and per-job launcher boundaries, and Scheduler accepts per-schedule
boundaries. Valid legacy optional behavior and the broker's shared-boundary fallback
are preserved; explicit broker/launcher values take precedence. These attachment
interfaces do not themselves wire the protected application composition.

The generated runtime ceilings now add mandatory restrictions alongside the
supplied policy. All registered runtime roles, including the broker and launchers,
receive a `lambda:Invoke*` Deny on this application's broker ARN and its qualified
versions/aliases. A second Deny covers `sts:AssumeRole` on the exact registered
launcher ARNs. It is unconditional for other runtime roles; for the broker role,
`ArnNotEqualsIfExists` on `lambda:SourceFunctionArn` denies missing or different
function context. The expected ARN is unqualified, so it does not pin a version.
Matching context only avoids this Deny; the existing grant, approved ceiling and
launcher trust must still authorize assumption.

The source-function condition applies only to launcher assumption, preserving
service-side SQS polling that does not carry this context. It does not authenticate
an incoming SQS-shaped event. The added statements omit Sids so composition
preserves caller-supplied Allow and Deny statements without ID collisions. With
no registered launchers, the launcher statement is omitted; an empty
`runtime_roles` map adds no runtime-role authority. These runtime restrictions
preserve the existing role interfaces, resource addresses, state ownership and
activation settings. These controls apply to registered roles with their generated
boundaries attached; other
identities and effective delivery still require separate protection and qualification.

`broker_lambda` requires the approved broker role and grants deployment access to
the named function and its mappings, plus read-only access to one S3 artifact
version outside the state bucket. Mapping creation uses `Resource = "*"` with an
exact `lambda:FunctionArn` condition; mapping tag reads cover regional account
mapping ARNs. Environment/artifact key use remains service-mediated, with no
artifact-publishing, Lambda invocation or Lambda resource-policy grants. The
version-pinned S3 read does not by itself enforce which code deployment APIs receive;
protected publication and workflow approval remain required. Apply can change
concurrency and mapping configuration, so the disabled state remains a protected
deployment requirement, not an IAM-enforced activation lock.

**Implemented completion-delivery deployment permissions:** the optional
`broker_completion_delivery = { alarm_topic_arn }` input is forwarded through all
three account roots. It requires `broker_infrastructure` and an exact SNS topic
in the same account and Region, but does not require runtime roles or Lambda
deployment scope. Its default `null` adds no delivery policies or attachments.

The account-owned policies in
[`broker_completion_delivery_policies.tf`](../modules/application_github_iam/broker_completion_delivery_policies.tf)
grant Plan configuration/tag reads for the exact default-bus completion rule,
its targets and the four broker failure alarms. Apply additionally receives rule,
target and alarm lifecycle permissions. The alarms cover the request processing
DLQ, both completion DLQs and EventBridge failure to deliver to its DLQ.
`events:PutTargets` requires every target ARN to match the exact completion queue;
`cloudwatch:PutMetricAlarm` requires the approved SNS destination through
`cloudwatch:AlarmActions`. Both conditions reject missing context. Both roles
explicitly deny `events:PutEvents`, `cloudwatch:PutMetricData` and
`cloudwatch:SetAlarmState`.

The target condition does not cover `DeadLetterConfigArn` or input transformation.
The complete ECS event, event pattern, DLQ, alarm settings and activation state
remain protected deployment responsibilities. This checkpoint adds no event
infrastructure or runtime activation: concurrency stays zero, both mappings and
the completion rule remain disabled, and effective delivery/key-policy behavior
still requires qualification.

**Implemented scoped Scheduler deployment permissions:** the optional
`scheduler_infrastructure = { schedule_keys, alarm_topic_arn }` input is forwarded
through all three account roots. It requires broker infrastructure scope, nonempty
exact schedule keys with registered `<name_prefix>-<key>-scheduler-execution`
roles, and one exact SNS topic in the same account and Region. Keys identify the
Scheduler module's `schedules` entries, not necessarily their payload job keys.
The default `null` adds no policies or attachments; completion scope is not required.

The account-owned policies in
[`scheduler_infrastructure_policies.tf`](../modules/application_github_iam/scheduler_infrastructure_policies.tf)
give Plan configuration reads on the exact application schedule group, approved
schedules, per-schedule DLQs and alarms. Apply receives their lifecycle permissions;
alarm writes require every action destination to match the approved SNS topic,
with missing context rejected. Both roles deny `cloudwatch:PutMetricData` and
`cloudwatch:SetAlarmState`. Existing role-management and service-scoped `PassRole`
grants are reused; the new policy adds no queue message or runtime execution grants.

Scheduler exposes no IAM condition for target ARN, payload or disabled state.
Protected configuration must preserve those settings and the intended execution
role. Registered execution-role ceilings must constrain broker/DLQ delivery and
encryption access; `PassRole` alone does not bind each schedule to one role.
The group remains application-dedicated, and group deletion requires protected
lifecycle sequencing and live authorization qualification. Deployment policies and
boundaries remain account-bootstrap-owned; application resource ownership and
existing outputs are unchanged. This checkpoint does not activate schedules.

**Implemented scoped ECS task deployment permissions (PR #1018):** the optional
`ecs_task_infrastructure = { job_keys }` input is forwarded through all three
account roots. It requires broker infrastructure and a nonempty literal job
inventory, with registered `<name_prefix>-<key>-ecs-execution` and
`<name_prefix>-<key>-ecs-task` roles for every key. Its default `null` adds no
policies or attachments.

Both roles can describe task definitions in the configured Region and read tags
for the selected task families and job log groups. `DescribeTaskDefinition`
requires `Resource = "*"` with `aws:RequestedRegion`; this can expose other
regional task definitions, including literal environment values. Secrets must be
references. Apply can register and tag revisions of
`<name_prefix>-job-<key>:*` and manage the corresponding
`/aws/ecs/<name_prefix>/jobs/<key>` log groups, retention and KMS associations.
Existing ECS service-scoped `PassRole` grants are reused. They do not enforce a
per-family role pair; protected composition and the catalog must bind each job
to its reviewed execution/task roles. This scope adds no task launch, log-data,
KMS cryptographic, deregistration or task-definition deletion grants.

Protected applications must use `ecs_task.retain_task_definitions = true` from
their first deployment. This maps to the provider's `skip_destroy`, retaining
revisions on replacement or removal. Retained revisions remain registered/ACTIVE
and leave Terraform management; they are not launched by retention itself.
Ordinary module behavior remains unchanged with the default `false`. AWS does
not support family-scoped `DeregisterTaskDefinition` authority, so the application
Apply role receives none. Retirement belongs to separate protected platform
cleanup after reconciliation; no cleanup implementation is added here. Retaining
definitions does not change job-log-group deletion behavior.

**Implemented foundation publication and Plan read (PR #1019):**
[`foundation_application_contract`](../modules/foundation_application_contract/README.md)
implements the publisher and reader-permission portions of the
[C1 publication design](v1_15_0_M0_C_REUSABLE_MODULE_INTERFACES.md).
The baseline and all three environment roots accept the optional
`foundation_application_contract = { foundation_revision, ecr_repository_keys,
job_admission_applications }` input. It defaults to `null`; both selection sets
default to empty. The foundation is the sole Terraform writer of one Standard-tier
SSM `String` parameter at `/<cloud_name>/<environment>/contracts/foundation/v1`.
Exact map lookups reject nonexistent repository/gate selections; no application
outputs or foundation remote-state access are introduced.
PR #1020 extends this inventory with optional application-job keys, as recorded below.

The implemented schema fixes `schema_version = 1`, records provider account and
Region, environment and the full lowercase 40-character source SHA, and preserves
AZ-keyed network maps. It projects individual database attributes, including
observed `engine_version_actual`, ECS/GuardDuty metadata and selected ECR entries
with `owner = "foundation"`. Compared with the C1 illustration, it also publishes
the Lambda key ARN, CloudWatch retention, alarm-topic ARN and selected admission
gate table/key pairs. Both database lifecycle capability flags remain `false`.
GuardDuty participation requires an exact agent repository ARN; disabled
participation publishes `null`. Master credentials/master-secret ARN and arbitrary
output objects are excluded. Values must remain non-secret; typed projection
does not sanitize secrets inserted into otherwise permitted strings. Every reader
can see the whole document, including all selected application gate references.

Serialization has a hard 4,096-byte UTF-8 limit with no truncation or automatic
tier upgrade. The byte check uses Base64 length, including padding adjustment,
instead of counting Unicode characters. The `publication` output contains name,
ARN, AWS version, schema version and the Terraform-generated value digest;
version/digest remain outside the JSON. Unknown resource references can defer
value/size checks until Apply. A full source SHA is provenance, not approval or
a unique publication identity.

Account-bootstrap forwards optional `foundation_contract_parameter_name` to
`application_github_iam`. It adds only `ssm:GetParameter` on that exact parameter
in the current account/Region to Plan's grant and active boundary. Wildcards, IAM
policy variables and label/version selectors are rejected in the configured path.
The default `null` adds no SSM access. Apply gains no read permission; recursive
reads, parameter mutation, foundation backend access and KMS decryption are not
granted. The namespace is the foundation's cloud/environment, not the application's
resource prefix. SSM selection during retrieval does not replace independent
version/approval checks.

Publication can precede a failed Foundation Apply. Only protected validation
after a successful full Apply may approve the exact AWS-returned name/ARN,
version and digest of the retrieved Value bytes, bound to the source revision,
eligibility epoch and saved application-plan digest. Terraform outputs alone
cannot establish that approval. The application must resolve the contract during
Plan; an independently authorized coordinator must recheck the current publication
under the shared environment lease before Apply and hold the lease through
acceptance. Changed or missing publication/version evidence requires a fresh
plan and approval. PR #1021 implements the Terraform reader checks described below;
approval storage and that coordinator/lease remain unimplemented. No publication
field activates the broker or proves live connectivity, authorization or health.

**Deployment-boundary compaction:** the combined configuration statement now
translates actions through separate Plan/Apply maps before deduplication. Shared
read families include `lambda:GetFunction*`, `lambda:List*`, `iam:GetRole*`,
`iam:List*`, `sqs:GetQueue*` and `dynamodb:Describe*`. Apply additionally uses
lifecycle/tagging families including `scheduler:*Schedule`,
`scheduler:*ScheduleGroup`, `scheduler:*TagResource`, `ecs:*TagResource`,
`logs:*LogGroup` and `events:*Rule`.
Some read families match additional metadata APIs. Existing identity grants retain
explicit actions, exact resources and conditions; the ceiling itself grants no
permissions. Additional or future matching actions still need a separate grant.

The ceiling adds the exact schedule group and application-scoped schedule/DLQ
namespaces, and includes the alarm namespace when either delivery scope is present.
Exact grants select individual schedules, queues and alarms and enforce alarm
destinations. Completion scope still works without runtime roles. Backend statements
remain shared through `aws_iam_policy_document.backend_permissions`, and final
serialization removes optional Sids. Backend conditions and exact KMS grant
restrictions are preserved, alongside the separate service-scoped `PassRole`,
required runtime-boundary, function-bound mapping and artifact-version statements.
Mapping ARNs remain outside the
general configuration statement, preserving the restriction on mapping tag writes.

PR #1018 adds task-family and job-log namespaces to the ceiling. Its broker SQS
namespace is compacted to `<name_prefix>-job-*`, and the broker log-group ceiling
uses a trailing `*` that can also match suffixed names. Exact identity grants still
select individual resources. These ceiling patterns can match additional or future
actions/resources; they do not themselves grant permissions, and effective IAM
and resource-policy behavior still requires qualification.

The longer-name, two-job fixture with all deployment scopes rendered
**4,303/6,117 characters for Plan/Apply** after PR #1018. PR #1019's exact
Plan-only SSM statement changes that to **4,459/6,117 characters**, leaving
**27 characters** under the 6,144-character Apply boundary limit, excluding
whitespace. The Apply boundary is unchanged by the contract-read scope.
These are fixture measurements, not capacity guarantees for other names, policy
lists or scopes; future extensions must retain policy-size checks. Compaction
preserves the existing exact identity grants and sensitive conditions. Broker
concurrency, mappings and completion-rule activation settings remain unchanged.

**Current offline coverage:** application authority comprises **70 Terraform
cases**: 52 module cases and six wiring cases per account root, separate from the
backend's 14 cases above. Coverage includes exact role/boundary pairings, service-scoped
`PassRole`, Lambda/artifact/KMS restrictions, separation of ceilings from grants,
policy size and rejected inputs, alongside the existing trust/backend/broker cases.
Four runtime-boundary cases cover invocation and launcher restrictions with permissive caller
ceilings, preservation of caller Allow/Deny statement IDs, no-launcher configurations
and backend-only compatibility. Five completion cases cover exact resources and
destination conditions, completion-only authority, missing broker scope and
foreign/wildcard topic rejection. Seven Scheduler cases cover Plan reads, exact
resources and role passing, alarm destinations, unregistered/wildcard/empty schedule
keys and foreign/wildcard topic rejection. Seven task-deployment cases cover
regional reads, exact families/log groups, absent launch/retirement grants, missing
role pairs and invalid job inventories. Five contract-read cases cover default
opt-out, exact Plan-only access and wildcard/selector/policy-variable rejection.
A further case checks sensitive conditions after boundary compaction; the
multi-job size case includes completion, Scheduler, task deployment and SSM reads.
The backend assertion checks all statements in the shared document without filtering
by Sid prefix. Account tests mock AWS to check defaults, provider/role wiring,
boundary outputs, completion scope without runtime roles and configured Scheduler
and task scopes with registered execution roles. Root inputs forward the exact
contract parameter name; detailed policy rendering is tested in the IAM module.

The PR #1019 reference passed **105 offline cases**: the 70 authority cases above,
eight publication-module cases, 12 baseline cases and five cases per environment
root. Publication tests cover the allowlisted schema, full source SHA, GuardDuty
metadata, the exact 4,096-byte boundary and multibyte overflow; wiring tests cover
default opt-out and selected inventory. The `ecs_task` suite separately has
**nine cases**, including legacy retention defaults and explicit revision retention.
These totals overlap existing suites and must not be added as independent evidence.
The earlier boundary-attachment checkpoint covered **51 cases** across
`ecs_workload_iam` (12), `ecs_job_broker` (29) and `ecs_job_scheduler` (10).
All runs are plan-only. This records offline coverage, not effective AWS
authorization or runtime qualification.

The naming cleanup replaces `github_oidc` with `platform_github_iam` and
`application_deployment_iam` with `application_github_iam` in module paths/calls.
AWS resource names, policy definitions, inputs and outputs are preserved.
Per owner instruction, no `moved` blocks were added. The naming change does not
move resource ownership between states or authorize an AWS deployment.

Policy filenames now describe their scope, and shared expressions and naming
comments reside in `locals.tf`. This file organization preserves expressions,
Terraform resource addresses and policy behavior.

**Remaining deployment-authority work:** supply independently approved runtime
ceilings for each actual application and integrate the composition/reference root
into protected deployment workflows. Complete any remaining application
infrastructure grants and protect broker invocation, launcher assumption,
direct launches, gate writes and deployment-control changes from other identities.
The scoped deployment-role permissions do not complete these controls or the
broader protected-writer contract; broker activation remains disabled.
The composition now wires the foundation-contract reader and account-owned
boundaries, and the reference root supplies backend/provider configuration.
Protected artifact publication and privileged workflow integration remain open.
The independently authorized
release coordinator/shared lease also remains required, as do protected retirement
of retained task revisions and its live qualification. No ordinary
image-publishing identity becomes the privileged application-state writer.

Resolve administrative-operation integration during this design. Applications
may need per-operation inputs and trustworthy operator attribution; the current
broker request schema still accepts only the approved job/request/generation
and optional scheduling metadata. A fixed application runner consuming
independently authorized operation requests is a candidate, not an implemented
or approved schema extension. Any selected path must preserve admission,
accounting and lifecycle fencing without granting arbitrary ECS overrides.
Application-specific CLI commands and tenant-operation semantics stay outside
the broker. See the [generic interface reconciliation](./v1_15_0_M0_C2_C4_CONSOLIDATED_INTERFACE_DESIGN.md#9-current-generic-requirements-and-adopter-boundary).

#### Application-job encryption (PR #1020)

**Implemented offline:** `modules/security` creates four dedicated keys and aliases
per application selected by `job_encryption_applications`. The keys remain in
foundation state; application state owns the broker, queues, ledger, Scheduler,
and job log groups. This preserves the approved state/authority split without
application-state reads or direct application-role principals in key policies.

| Output field in `application_job_cmk_arns[application]` | Intended resources |
|---|---|
| `request_queue_cmk_arn` | Broker request queue, processing DLQ, and approved Scheduler DLQs |
| `completion_queue_cmk_arn` | Completion queue and its delivery/processing DLQs |
| `execution_ledger_cmk_arn` | Broker execution ledger |
| `logs_cmk_arn` | Broker and application ECS job log groups |

All four keys have rotation enabled and a 30-day deletion window, with no
`prevent_destroy` guard. Preserve old keys while retained ciphertext or backups
need them. The approved composition reuses the existing foundation Lambda key
for broker Lambda configuration; admission-gate and state-backend keys remain
independently owned and scoped.

The baseline and all three environment roots forward the default-empty
`job_encryption_applications` set and `job_scheduler_dlq_schedule_keys` map and
expose the key map. The latter maps registered application IDs to literal schedule
keys. It authorizes `scheduler.amazonaws.com` for `GenerateDataKey`/`Decrypt` only
with the exact approved DLQ encryption contexts; absent or empty entries add no
Scheduler service grant. Application and schedule identifiers reject wildcard
authorization scopes. New schedules need foundation approval before activation.

Policies retain account IAM delegation. Completion service access is limited to
the exact completion and delivery-DLQ contexts, with rule/account checks retained
in queue policies. Regional CloudWatch Logs access covers the broker group and
`/aws/ecs/<foundation-prefix>-<application>/jobs/*`;
key-description access is separate from cryptographic context conditions.
The application broker/Scheduler prefix must be
`<foundation-prefix>-<application>`, matching the names derived by foundation.

Broker request/ledger/log permissions now bind cryptographic use to the intended
service, caller account, and resource context, with separate metadata grants.
Scheduler role policies pair each queue with its key, omit the request-key grant
when its optional CMK input is null, and use the execution-role account for
`kms:CallerAccount`, including cross-account request queues. Destination resource
policies remain separate requirements. `ecs_workload_iam.workloads[*].log_cmk_arn`
adds optional log-key grants for exact same-account/Region groups; startup-secret
decryption inputs retain their existing meaning. These grants do not bypass the
account-owned runtime boundaries or add application key-administration authority.

The publication selector `foundation_application_contract.job_encryption_applications`
publishes only selected applications under optional schema-v1 `application_job_keys`.
Missing selections fail. An empty selection omits the field and preserves the
previous JSON bytes; selected keys remain subject to the existing 4,096-byte UTF-8
limit. The Scheduler approval inventory is foundation policy configuration, not a
new publication field. Consumer approval and protected application composition
remain separate implementation work.

**Focused validation for the corrected implementation:** 35 plan-only Terraform
cases passed: 13 Scheduler cases, six security-key cases plus four publication
wiring cases through the baseline, and four publication cases per environment
root. They cover exact service scopes and key separation, absent Scheduler grants,
wildcard scopes and unknown-application rejection, optional request keys,
cross-account caller conditions, and selected key publication. Validation of all five roots,
formatting, and whitespace checks also passed. These are overlapping focused
suites, not a new aggregate milestone total. The unchanged broker encryption,
workload log-key, and publication-module suites provide additional offline contracts.

Validation changed no AWS resources and did not qualify runtime delivery. Lambda
concurrency remains zero, both mappings and the completion rule remain disabled, and schedules
default to disabled. Activation requires live positive/negative qualification of
the actual KMS service/encryption contexts, queue delivery, ledger access, and logs,
including failed Scheduler deliveries reaching the approved encrypted DLQs.

#### Application foundation-contract reader (PR #1021)

**Implemented offline:**
[`application_foundation_contract`](../modules/application_foundation_contract/README.md)
reads the current, unqualified SSM parameter through the existing exact Plan-only
permission, with decryption disabled. It creates no AWS resources or IAM grants
and does not read foundation state. Required inputs bind the expected account,
Region and environment to independently supplied publication name, ARN, AWS
version, digest and foundation source revision. A changed publication fails;
the reader does not retrieve history or labels to reuse an obsolete approval.

The reader accepts the reviewed schema-v1 fields, including omission of
`application_job_keys` when jobs are not selected. It rejects unknown fields,
malformed values, target/revision mismatches, missing selections and invalid
foundation ARN scopes. GuardDuty participation requires the exact regional agent
repository reference; disabled participation requires `null`. Both database
lifecycle eligibility flags must remain `false` for this reader version.

The four guarded outputs are `foundation`, `ecr_repositories`,
`job_infrastructure` and `publication`. Shared references are explicitly projected
and subnet maps preserve AZ keys. Repository selection defaults to empty;
`job_application_id = null` returns no job infrastructure. Selecting an application
requires its admission gate and all four dedicated job keys, without fallback.
Every output enforces the document checks. Output filtering does not conceal
fields from the SSM reader or application Terraform state.

The publication output includes `terraform_value_sha256`, computed before JSON
decoding or reserialization. Terraform normalizes Unicode strings; the protected
release process must independently verify the exact UTF-8 Value bytes. Expected
metadata must not be derived from the same parameter being checked. All inputs
must be known during Plan; the protected workflow must reject deferred reads and
unknown publication metadata. Eligibility/approval storage, epoch and saved-plan
binding, the shared release lease, and the independent pre-Apply recheck remain
unimplemented. Matching reader outputs do not authorize deployment.

**Coverage:** all 42 mocked, plan-only runs in the
[`reader` suite](../modules/application_foundation_contract/tests/reader.tftest.hcl)
passed in the implementation review, including one existing-publisher fixture
run and its reader compatibility check. Cases cover current and legacy v1
documents, exact publication/target matching, selections, malformed or unsupported
documents, reference scopes, GuardDuty metadata and rejected lifecycle eligibility.
Terraform validation, formatting and whitespace checks also passed. The module
and its tracked provider lockfile are included in Terraform Module Tests.
This is offline contract coverage, not live AWS authorization or drift evidence.

Application-root wiring was deferred from this reader checkpoint; its subsequent
implementation is recorded below. Broker concurrency stays zero, both queue
mappings and the completion rule remain disabled, and schedules default to
disabled pending qualification.

#### Application job composition and reference root

**PR #1022 — implemented offline:** `modules/application_jobs` composes the
foundation reader, workload IAM, task definitions, broker infrastructure, and
optional Scheduler schedules for one application/environment. It derives the
bootstrap-compatible prefix, constructs immutable images from selected published
repositories, attaches the exact account-owned boundary for every generated role,
and wires the selected gate and four application job keys. It retains task
revisions and supports retained completion families without implying retention
of removed job roles or log groups.

The additive Scheduler `execution_roles` output exposes ARN, name, and IAM unique
ID directly from the roles. Broker producer authorization consumes that output,
keeping the graph independent of schedule/delivery-policy creation. Derived log
ARNs avoid feeding task outputs back into workload IAM. PR #1022 review passed
10 composition and 14 Scheduler native plan-only cases, including first plans
with unknown resource identities. These are offline results, not AWS qualification.

**Reference-root checkpoint:** `examples/application_jobs` calls the composition
from a separate application root. It uses a partial S3 backend with the existing
`application.tfstate` key, encryption, and native locking, plus the repository's
pinned Terraform/AWS provider and an explicit provider account restriction.
Reviewed state-bootstrap settings supply the backend bucket/Region/CMK; reviewed
account-bootstrap outputs supply runtime boundaries and external deployment-role
selection. The backend configuration example includes its own account restriction.
One application/environment uses one backend and the default workspace.

The root owns no bootstrap or foundation resources and reads neither state.
It forwards typed inputs and seven explicit output groups without duplicating
child validation. The baseline reference uses a relative module source; adopter
roots use a reviewed full module commit SHA. Two root plan-only tests cover
default job composition/output wiring and configured disabled scheduling; the
existing 10 composition cases retain their positive and negative contracts.
The root tests override the provider and AWS reads, so they do not establish
backend access or real credential enforcement. Local inspection also confirms
that incomplete boundary input is rejected by the existing child validation.

No live Plan/Apply workflow is added. The broker Lambda and mappings remain
absent, schedules and completion rule remain disabled, and artifact/catalog
approval, gate initialization, independent publication eligibility, saved-plan
binding, release coordination, and live qualification remain open. The reference
root and its sample configuration do not authorize an AWS deployment.

#### Protected release coordination infrastructure and workflow handoff

**Owner-approved design; offline Terraform reference checkpoint (2026-12-03):**
`modules/release_coordination` supplies per-environment coordination storage and
IAM from the existing `bootstrap/<env>/account` state. It creates a CMK-encrypted,
on-demand DynamoDB table with PITR, deletion protection and disabled TTL, plus a
separate private versioned plan-artifact bucket and CMK. Terraform owns no
eligibility or operation records. No application/foundation resources or state
ownership move; root configuration defaults to absent.

The coordinator's exact GitHub repository/Environment subject is separate from
Terraform execution subjects. Its bounded authority covers exact-table record
operations, read-only current foundation publication, and saved-plan versions.
It cannot deploy infrastructure, write Terraform state, delete coordination
records, or publish the foundation contract. Exact bootstrap/recovery roles
administer the keys and storage; execution roles cannot be configured as those
administrators through the account roots.

Per-application upload/download roles use the existing application's exact
Plan/Apply subjects and isolated artifact prefixes. They acquire separate OIDC
credentials without extending application deployment boundaries or granting
role chaining. The largest existing representative Apply boundary was 6,117
characters against the 6,144-character managed-policy limit. Artifact policy
checks use the separate small policies; larger adopter configurations still
need policy-size review. The bucket requires the dedicated encryption key,
retains versions, and grants download by explicit version only. Approval must
bind independently reviewed target/source/input/publication data to the saved
plan digest and object version; a checksum supplied by the uploader is not
independent authorization.

**Approved handoff:** protected target resolution and Plan precede human
approval. After approval, the coordinator atomically admits one operation against
eligible foundation metadata, reserves the environment, rechecks the current
publication, and authorizes only the exact saved-plan execution. Foundation
mutation participates in the same protocol and blocks eligibility first. An
ambiguous outcome retains ownership until protected reconciliation; elapsed
time, duplicate requests, workflow cancellation, and an `always()` cleanup do
not create new mutation authority. The release coordinator remains separate
from the broker job-admission controller. A DynamoDB reservation alone cannot
revoke already-issued AWS credentials.

**Local reference validation:** 10 module plan-only cases and 11 in each account
root passed (43 total), including the existing root compatibility cases. The
module uses local real-provider policy rendering with AWS reads overridden;
root wiring uses mocks. Validation and formatting passed. Separate local
rendering checked the deferred IAM policy inputs and representative policy
sizes. These checks do not establish AWS effective permissions or runtime
coordination.

**Still required before workflow use:** implement/test controller transitions,
protected initialization/recovery, target registry and manifest handling,
protected Plan/approval/Apply jobs, foundation participation, and independent
IAM/workflow administration controls. The existing broad foundation Apply role
must not be treated as fenced by this storage policy. No live deployment
workflow is introduced here. Artifact/catalog publication, job-gate operations,
monitoring, recovery and live qualification remain open. Broker concurrency,
queue mappings, completion delivery and schedules remain disabled pending
qualification; this checkpoint does not complete M2.

#### Offline release coordinator transitions

**Owner-approved two-record contract; offline implementation (2026-12-04):**
`scripts/deployment/release_coordinator.py` retains one scoped `ENVIRONMENT`
record and one `OPERATION#<id>` record per execution identity. Environment state
holds eligibility, an epoch, approved publication, revision and current owner;
operation history holds the immutable target/backend/source/executor/approval/
versioned-plan binding, digest, state, execution claim and compact outcome evidence.
Timestamps are observational. Records have no expiry or automatic takeover.

The seven commands are `initialize-blocked`, `status`, `reserve`,
`claim-execution`, `record-outcome`, `cancel-before-execution`, and `resolve`.
Transactional snapshots and conditional multi-item writes protect ownership.
Only a freshly acknowledged claim returns `EXECUTION_GRANTED` and
`execution_allowed=true`; duplicate requests, status reads, SDK retries and
ambiguous acknowledgements cannot reconstruct that permission. The injected
DynamoDB client must use one total attempt; each submission has a fresh token.
Terminal history remains, and late completion cannot release a later owner.

Applications bind both publication identity and eligibility epoch. Claim checks
the exact current SSM name/ARN/version and separate raw/NFC SHA-256 hashes.
Foundation reservation blocks eligibility before mutation. Verified foundation
Apply success and acceptance can approve the matching current publication;
foundation Destroy, cancellation, failure and protected recovery remain blocked.
Application failures retain ownership. Recovery requires independently verified
executor fencing and effect reconciliation, not elapsed time or workflow status.

The CLI runs offline fixtures only. Injected AWS adapters are tested with SDK
stubs; there is no live client factory or Apply launcher. `TrustedContext`
represents decisions verified upstream, not authentication by Python type or
caller-supplied evidence. Bootstrap is for independently authorized first use,
never silent reinitialization after lost/restored history. Production target and
manifest verification, protected workflow/foundation integration, bootstrap and
recovery authorization, credential fencing and live qualification remain open.

**Local validation:** 38 focused Python tests pass using Python 3.12 and pinned
boto3/botocore 1.43.118. Coverage includes reservation/claim/cancellation races,
replay and substituted bindings, raw/NFC publication identity, lost acknowledgements,
failed acceptance, protected recovery, retained history and real SDK request shapes.
The Terraform Module Tests workflow includes the offline suite. No Terraform
resources, IAM grants, deployment workflows or runtime delivery settings change.
The 10 existing release-coordination plan-only tests also pass; Terraform
formatting, workflow YAML/shell syntax and whitespace checks pass.
This checkpoint implements controller contracts; it does not establish effective
AWS behavior or complete M2.

#### Protected target and saved-plan manifest contract

**Owner-approved contract; offline implementation reviewed (2026-12-04):**
`scripts/deployment/release_manifest.py` implements protected target resolution,
input preparation, saved-plan manifest creation and verified coordinator binding.
The coordinator status projection exposes approved planning metadata without
granting execution authority. The owner-applied source and regression coverage
have passed local review; CI and live workflow qualification remain separate.

Each protected target fixes the application/environment, admitted source policy and
root, encrypted/locked default-workspace backend, exact deployment/transport roles,
runtime boundaries, publication path and coordination table. Its selected-entry
digest is bound independently of unrelated registry edits. Plan consumes the
coordinator-approved publication and epoch; read-only status exposes scope and
publication without granting execution or changing record schemas.

The helper materializes protected root inputs, hashes effective input bytes and the
provider lockfile, and binds separate application/workflow revisions, run attempt
and intended jobs. It consumes the existing artifact helper's `application` basename
outputs unchanged. The helper uses a ZIP with exactly the binary plan, readable
plan, helper metadata/checksums, generated `release.tfvars.json`, and lockfile;
members must be regular files, with a 64-MiB local compressed/uncompressed safety
bound. This is a local artifact-format guard, not an AWS service constraint.
The manifest remains outside the bundle, so its approved digest can bind the final
bundle digest and exact S3 object version without circular hashing.

Independent approval evidence and the actual executor must match the manifest's
execution binding. Successful verification returns `VERIFIED` with
`execution_allowed=false` and the existing coordinator binding. `VerifiedApproval`
is an injected trust dependency, not authentication by Python type. The future
protected runner must authenticate configuration/source/workflow/approval and
artifact receipts, enforce input precedence, and govern privileged Terraform code.
No live approval verifier, deployment workflow, credentials, AWS mutation or
runtime activation is introduced by this checkpoint.

**Local validation:** 64 tests pass against the owner-applied working tree
(39 coordinator, 25 manifest), including compatibility with the existing artifact
helper through a fake Terraform executable. Tests cover target/backend/source/job
substitution, protected inputs, publication/epoch changes, artifact versions and
bytes, independent approval, archive boundaries, and unchanged-target compatibility.
Python/workflow/shell syntax, Terraform formatting and `git diff --check` pass.
The Terraform Module Tests workflow includes both Python suites. CI has not been
claimed as passed for this checkpoint. No Terraform resources or settings change.

#### Application Plan execution and publication handoff

**Implemented offline (2026-12-04):** the application release Plan workflow supplies
`resolve`, `foundation-status` and `plan` jobs, backed by
`scripts/deployment/application_release_plan.py`. The owner-applied implementation
includes protected configuration under `.github/application-release/`, the optional
artifact-helper input argument, regression tests and CI wiring. AWS jobs remain
disabled; CI and live qualification are not claimed as passed by this record.

The resolver admits an allowed protected branch through GitHub, pins its commit,
and obtains no AWS credentials. Coordinator status runs platform code in its
separate Environment with a read-restricted session; missing or blocked eligibility
stops planning without record initialization or reservation. Application Plan uses
its own role, explicit generated inputs, the exact backend/default workspace,
read-only lockfile handling and an isolated working directory. The helper's new
optional `--var-file` preserves legacy callers. SDK calls verify the expected
account/assumed role and receive explicit temporary credentials without fallback.

After planning, fresh OIDC credentials for the upload role publish the six-file
ZIP and a separate manifest using the dedicated artifact key and Bucket Keys.
Acknowledged object versions/checksums bind the candidate handoff. Ambiguous
uploads stop without issuing a handoff or retrying; they may leave retained object
versions. Detailed Terraform output stays in restricted local files, not Actions
logs. No credentials or plaintext application inputs cross job-output boundaries.

Plan/upload roles retain their shared Environment subject; switching credentials
is not isolation or credential revocation. Protected platform/source governance
and reviewed Terraform/providers/modules remain prerequisites. A scoped GitHub App
installation token supports private source checkout and is revoked before
Terraform. The first runner supports protected branch heads on GitHub.com; tag
admission and private Terraform module transport are not implied.

**Local validation:** 86 offline Python tests pass against the owner-applied working
tree (39 coordinator, 25 manifest, 22 Plan), including the actual artifact helper
with fake Terraform and versioned S3 requests through SDK stubs. Coverage includes
source/role/backend substitution, input precedence, read-only status,
sensitive-output capture, upload uncertainty, configuration paths and disabled AWS
jobs. YAML/Python/shell syntax, focused Terraform formatting and whitespace checks
pass. These establish offline contracts, not effective AWS behavior. No AWS
operations ran.

Both AWS jobs contain literal disabled conditions and the protected inventories
are empty. There is no dispatch activation switch, Apply job, approval verifier,
coordinator mutation or runtime activation. The existing broker delivery settings
remain unchanged. The later protected workflow must independently authenticate
approval, recheck publication/epoch, reserve and claim execution, and integrate
foundation participation and authorized initialization/recovery before live use.

#### Protected application approval and saved-plan Apply

**Implemented and merged in PR #1028 (2026-12-04):** native Environment
review, separate coordinator admission/outcome, exact saved-plan Apply and
fresh-dispatch-only retries are implemented. The owner reported passing checks
and merged the corrected production source. No Terraform resources, state ownership,
IAM grants or two-record coordinator schemas changed.

The credential-free approval job uses the application Apply Environment after
Plan publication. Protected code verifies GitHub run/job/review metadata and
requires human approval, configured reviewers, branch restrictions and disabled
administrator bypass. It binds that review to the exact candidate passed by the
fixed workflow. Both local execution context and GitHub's run metadata must show
attempt 1; retries require a new dispatch, Plan and approval. Approval is not
inferred from uploader checksums or caller-supplied approval JSON.

The admission job reads inputs and the provider lockfile from exact Git objects,
without checking out or executing application code. It verifies the independently
reconstructed manifest and explicit S3 versions before reserving and claiming
execution. The existing coordinator checks current eligibility/publication; only
the freshly acknowledged claim crosses the protected workflow dependency into the
designated Apply job. Lost acknowledgements, existing records and repeated claims
never recreate a grant. There is no unconditional cancellation/unlock handler.

Apply uses separate download and deployment OIDC credentials, never coordinator
credentials. It checks the source, backend, lockfile, toolchain, manifest and claim
binding, then executes the saved binary plan once. Focused checks reject enabled
delivery in the plan and verify application/publication identity and disabled
delivery in the resulting Terraform state. These are infrastructure acceptance
checks, not live runtime qualification. Terraform output, plan JSON, state and
diagnostics remain in private runner files and are not published to Actions logs
or evidence artifacts.

Approval/result snapshots are compact JSON artifacts. Their IDs come directly from
the protected writer's step outputs; API metadata verifies the run association,
while the fixed workflow binds the writer and canonical content digest. GitHub's
artifact API does not independently attest an originating job or this JSON digest.
The coordinator retains the evidence references. GitHub retention/deletion is not
permanent archival storage; required evidence export/retention must be established
before activation. Missing/cancelled/contradictory execution evidence never releases
ownership, and failed Apply/acceptance records require protected recovery.

**Offline validation:** 111 offline tests pass (39 coordinator, 25 manifest,
22 Plan, 25 approval/Apply), using fake Terraform, in-memory records, GitHub
fixtures and SDK stubs. They cover native-review binding, source/object substitution,
fresh-dispatch enforcement, lost claim acknowledgements, exact-plan execution,
disabled posture, cancellation, missing results and failed acceptance. The owner confirmed the corrected branch passed all 111 tests before merge;
these remain offline results, not live AWS qualification.

All AWS jobs stay explicitly disabled, and both configuration inventories remain
empty. Existing Environment subject trust does not identify a workflow file or
revoke issued credentials. Foundation participation, independent administration
controls, authorized initialization/recovery, effective GitHub/IAM/KMS/runner
qualification, artifact/catalog publication and the remaining M2 operations still
precede activation. A later Apply Environment review may be required even after
the approval job; the implementation does not assume reviews carry across jobs.

#### Coordinated normal foundation Apply

**Implemented through PR #1029; owner reports required checks passed and merge:**
normal foundation Apply, scoped artifact transport and guards against unsupported
mutation paths for registered environments. This checkpoint preserves the
existing two-record schema, table/bucket/CMKs and Terraform state ownership.

Account bootstrap optionally creates foundation upload/download roles using the
existing foundation Plan/Apply Environment subjects and `foundation-plans/` in the
existing artifact bucket. Grants double as permissions boundaries. Resource/key
policies include these transport principals; the coordinator gains versioned reads
for this prefix only when configured. Application artifact addresses and defaults
are preserved, including an application literally named `foundation`.

The disabled foundation workflow fixes the platform revision, workload root,
backend, toolchain, non-secret reviewed inputs and publication path. Both target
inventories must agree on the environment's coordinator/publication and artifact
store. The manifest binds the saved plan and exact automation/optional restore
validation Lambda ZIPs; Apply restores those bytes without replanning. Protected
identity, publication revision and non-retirement posture cannot be supplied as
caller input overrides. Optional restore packaging verifies its reviewed CA digest
and runs without AWS/GitHub credentials.

Native Environment review is bound to the candidate and designated executor before
reservation/claim. A foundation reservation immediately blocks eligibility, clears
the approved publication and advances the epoch. Only an initialized, unowned
environment can be reserved; a fresh acknowledged claim is required. Ownership is
held through saved-plan Apply, existing read-only ECS acceptance and comparison of
Terraform output with the exact current SSM name/ARN/version, source revision and
raw UTF-8/NFC hashes. The outcome coordinator independently rereads SSM before
restoring eligibility. Failed, cancelled, missing or uncertain results retain
ownership; retrying requires a fresh dispatch and cannot bypass an unresolved owner.

Legacy normal Apply, retirement-preparation Apply, Destroy and its durable cleanup,
and automatic/standalone account-reconciliation Apply are blocked for environments
registered in either inventory. Each legacy credential step first reads the current
protected default-branch inventory/code. Read-only account reconciliation and
unregistered environments retain existing behavior. Retirement must not use the
normal Apply success path, which would otherwise restore eligibility.

**Reference validation:** 142 offline Python tests (the existing 111 plus 31
foundation integration/guard cases), and 55 native Terraform plan-only tests
(16 module, 13 per account root). Tests cover exact plan/package/approval binding,
identity/input substitution, disabled job delivery, loss of claim acknowledgement,
publication changes, acceptance failure, cancellation, scope mismatch and default
compatibility. These are offline checkpoint results; live AWS enforcement is not yet qualified.

All new AWS jobs remain explicitly disabled and inventories remain empty. Workflow
guards do not revoke issued credentials or fence administrators/local scripts/older
workflow versions. Independent writer controls, authorized initialization/recovery,
evidence retention and live qualification remain prerequisites. Deployment ownership
does not stop broker admissions or running tasks. Coordinated retirement/cleanup,
gate lifecycle operations and the remaining M2 work retain their planned scope.

#### Protected operator initialization and recovery

**Implemented through PR #1030; owner reports tests passed and merge:**
optional bootstrap-owned operator IAM, protected decision/evidence binding and a
disabled operator workflow. PR #1029's coordinated normal foundation Apply is merged. No new table, bucket,
CMK, record type or state ownership is introduced by this checkpoint.

The optional operator uses an exact dedicated GitHub repository/Environment and
its scoped grant as a permissions boundary. It can conditionally update exact-table
coordination records, read the current publication and retain evidence only under
`operator-evidence/` in the existing versioned artifact store. Key/table/bucket
policies admit it without granting administration or deployment/state authority.
The account roots exclude foundation execution subjects even when foundation
transport is disabled. Defaults remain absent and existing addresses are preserved.
Coordinator/operator reads include exact-table Scan for bounded first-use history
inspection; normal Plan inspection retains its existing narrower session policy.

The workflow resolves existing foundation/application registrations, inspects with
a read-only coordinator session, then obtains the operator identity after native
Environment approval. Protected configuration defaults
`require_independent_operator_approval` to true; explicit false permits recorded
self-approval by an authorized GitHub user ID. Required human review, protected refs,
disabled administrator bypass and all mutation/evidence checks remain. The mode and
reviewer are retained. Single-operator mode makes no independent-review claim.
GitHub settings are managed separately from AWS Terraform; mismatches reject.

Approval binds the protected configuration/evidence revision, authenticated actor,
command, exact coordination-table account/Region and incarnation, operation/claim,
record snapshot and decision digest. The controller compares that reviewed snapshot
inside execution before its existing complete-record conditional transaction. Stale
approval and claim/cancellation races reject; retries require a fresh dispatch.
All operator results carry no execution grant.

Initialization requires first-use provenance, absence of environment/history,
a non-restored table and a bounded consistent Scan with no filter. Existing items
or an incomplete scan reject. Empty records cannot prove never-used history;
retained provenance and authorized assessment remain required. Cancellation closes
only an active unclaimed reservation. Recovery requires a protected attestation
covering stale/current/new executor authority, an ongoing independent fence and
reconciled infrastructure/state/downstream AWS effects. Evidence validity is checked
again before mutation; expiry never unlocks or removes a fence. Foundation recovery
stays BLOCKED. Application PRESERVE additionally verifies existing epoch/publication
and rereads current SSM. Operation records remain retained.

Attestations are selected from the protected platform repository, bound to its
exact revision and authenticated requesting operator, then independently reviewed
unless single-operator mode is explicitly configured. Supporting reference digests
bind content, not truth; service-specific fencing/quiescence remains administrator
assessment and live qualification. Decisions are versioned/encrypted before any
record mutation. Results are retained separately. A lost transaction acknowledgement
stays UNCERTAIN with no retry; a failed receipt upload cannot undo a committed
transition and fails the job while retaining the known result/decision reference.

**Offline validation:** 173 offline Python tests (142 existing plus 31 operator
cases) and 74 native Terraform plan-only tests (26 module; 16 per account root).
Coverage targets authority isolation/default compatibility, independent/self-review,
identity/evidence substitution, initialization/history, stale approval, transaction
races, publication changes, uncertain acknowledgement and retention failures.
All AWS jobs stay disabled and the operator inventory remains empty. Independent
writer fencing, effective service behavior, retention and live recovery qualification
remain activation prerequisites. This does not implement regional failover,
coordinated retirement/cleanup, broker gate operations or automatic lost-history
restoration; the remaining M2 scope is unchanged.

#### Protected broker artifact publication and promotion

**Merged through PR #1031:** the owner reports Terraform Module Tests and plan
checks passed, and the merged baseline is `58239c8f50ffda3c2b29a7bc258d971696d4b9b8`.
The offline validation below describes the original reference; no AWS activation
or live qualification is implied.

Account bootstrap retains the existing release-artifact bucket/key and adds an
optional publisher per application. Each exact GitHub publisher subject is separate
from deployment, coordinator, operator and other publisher subjects. Its grant also
serves as its boundary: PutObject/GetObjectVersion in its own broker prefix and
S3-bound GenerateDataKey/Decrypt only. No state, IAM administration, gate writes,
deployment or invocation authority is added. Existing resource addresses and state
ownership are preserved. Optional registration defaults to absent.

Protected release attestations bind a completed successful application operation,
its source and foundation publication/epoch, a narrow inventory of task revisions
and role identities, independent runtime/network approvals, producer permissions,
and generation. The adapter checks GitHub run/Apply/outcome provenance and local
consistency. It does not fetch the coordinator operation or prove inventory origin;
protected administrator review must establish these associations and current AWS
facts. Raw state, plan contents, secrets and PII are excluded from build inputs.

A credential-free build uses reviewed platform source, hash-locked SDK wheels and
existing runtime/catalog schema-v1 contracts. The ZIP is deterministic for those
inputs; install-specific CLI scripts and generated installation records are omitted.
The fixed build job supplies the exact candidate artifact ID and digest to a separate
publisher job. Source/workflow identity and fresh dispatch are required. The publisher
writes/read-verifies encrypted versions of the ZIP and manifest under
`broker-artifacts/<application>/<run>/1/`. The manifest contains the ZIP reference;
a separate receipt identifies the manifest version/digest without self-reference.
An ambiguous/partial publication cannot authorize deployment or automatic cleanup.

Publication produces a candidate only. Platform bootstrap promotion pins the exact
ZIP object/version in application IAM and bucket restrictions and admits key use by
the exact application Plan/Apply readers. Readers remain unable to write; publishers
cannot promote or read another namespace. With Bucket Keys, KMS context remains the
bucket ARN and S3/IAM enforce application/object isolation. Retention preserves prior
versions/keys; storage administrators remain trusted.

Protected application target configuration then carries the reviewed manifest and
receipt. Ordinary application inputs cannot select a package. Fresh Plan preparation
requires the same application source revision, foundation publication/epoch and
admission generation. Apply verifies the exact encrypted ZIP version/digests before
Terraform and checks planned/applied job bindings, known Scheduler producer IDs,
queue/ledger/gate references and package settings. Externally owned on-demand role
IDs require protected review/qualification; only their approved ARNs are compared
to application inputs. Changed/unknown bindings require a new candidate. No old
saved plan is edited and no second state writer is introduced.

The composition/root may create the optional broker using the existing foundation
Lambda environment key. Reserved concurrency stays zero, mappings stay disabled,
and schedules/completion remain disabled. The new publication AWS job and all
existing release AWS jobs stay disabled, with an empty publisher registry.

**Reference validation:** 202 release Python tests (173 existing plus 29 artifact
cases), 204 existing broker Python tests, and 109 native Terraform plan-only tests
(38 release-coordination, 19 per account root, 11 composition, three reference-root).
A real hash-locked SDK package passed local import/bootstrap and reproducibility
checks. Effective AWS service permissions, runtime behavior, independent fencing,
gate lifecycle, monitoring/recovery and live qualification remain prerequisites.

#### Protected job-admission controller

**Implemented and merged in PR #1032 (2026-12-05):** the owner implemented the
approved six-command controller; local regressions and PR review completed.
All AWS jobs and runtime delivery stay disabled.

The controller reuses the foundation gate, application execution ledger and
bootstrap evidence bucket/key. Stable broker-format gate/accounting keys remain
application/environment scoped across releases. No Terraform-managed records,
new storage/key, application-specific policy or runtime identity is added.
Account bootstrap optionally creates a separate bounded controller identity per
registered application. Coordinator inspection receives exact-table/key reads,
metadata access and key-only first-use scans, reduced by a read-only command
session. Controller IAM permits gate Put/Update and accounting Put under transaction
conditions; normal command sessions deny Put and the role never receives ledger
Update/Delete. IAM bounds authority; reviewed code enforces conditional creation
and no-reset semantics. Bootstrap/policy administrators remain trusted.

The gate preserves broker-consumed schema/state/generation/catalog/ledger fields
and adds scope, table incarnations, initialization identity, revision, closure
identity/phase, approved binding and retained decision reference. Accounting gains
scope/initialization identity while retaining unresolved-launch and occupied-slot
counters. The controller never changes those counters after first initialization.

| Command | Approved implementation boundary |
| --- | --- |
| `status` | Read-only observation; missing/invalid records authorize nothing. |
| `initialize-closed` | Reviewed first-use/history/writer-fence evidence, non-restored empty tables, and two absent-key conditional puts in one transaction; CLOSED and unbound. |
| `close` | Conditional gate-only update; already CLOSED preserves its closure. Ledger availability and current publication/approval are not required. |
| `mark-fenced` | Same closure and zero unresolved launches; occupied tasks may remain. |
| `mark-drained` | Same FENCED closure and both counters zero. |
| `open` | DRAINED and both counters zero, protected promoted/deployed package, current eligible/unowned release environment, and reviewed qualification/fencing evidence. |

Gate revision/snapshot, scope/incarnations, protected source/selection, requesting
operator and expiring evidence bind the approval. Counter observations are
informational; live atomic predicates permit completions during review. Opening
also condition-checks the ENVIRONMENT and referenced successful OPERATION, verifies
GitHub Apply/outcome provenance and requires the deployed protected target at its
exact workflow SHA to equal current configuration, including promotion. Source,
publication/epoch, generation and package/catalog identities must agree. SSM is
reread separately; independent writer fencing must cover that race and current
runtime effects. Digests and successful runs cannot prove no drift.

The protected controller Environment is distinct from deployment, coordinator,
operator and publisher trust. Existing approval verification supports these new
job names while preserving existing defaults. Independent review is default;
explicit single-operator mode records self-review, with administrator bypass still
disabled. Decisions are encrypted/versioned and read-verified before mutation;
results are separately retained. Statuses are OBSERVED, COMMITTED, REJECTED,
UNCERTAIN and ERROR, always `execution_allowed: false`. Lost acknowledgements are
never automatically retried; receipt failure cannot undo an acknowledged commit.
A retry requires fresh dispatch and review.

**Reference validation:** 246 release/controller Python tests (202 existing plus
44 admission-control cases), all 204 broker Python tests, and 117 native Terraform
plan-only tests (51 release-coordination; 22 per account root). Focused cases cover
no-reset initialization, closure/fence/drain predicates, stale decisions, table
replacement, deployment/promotion/publication mismatch, unknown acknowledgements,
retention failures, trust isolation and disabled workflow defaults. A separate
local rendering check substitutes synthetic literal KMS ARNs to resolve plan-time
policy dependencies; controller and coordinator policies fit the managed-policy
limit for two registered applications. Shared read actions are grouped while
per-table item-key conditions remain distinct. These checks do not prove effective
AWS permissions, transaction race outcomes or runtime behavior.

The claim covers tracked job obligations only. Independent writer fencing,
coordinated lifecycle integration/retirement, unresolved-launch recovery,
monitoring, evidence retention and live qualification remain within the existing
M2 plan. Missing/deleted/restored history cannot be repaired by initialization.
No AWS activation, broad service-drain assertion or new implementation scope is
approved here. See the [operational contract](../.github/job-admission/README.md).

#### Job conditions for application and foundation releases

**Implemented through PR #1033 (merged):** owner implementation/review completed.
AWS jobs and runtime delivery remain disabled; this is not live qualification or
M2 completion.

Schema-v2 release manifests/operation bindings add the approved affected-job
inventory: application scope, target/policy identity, mode, exact table ARNs and
incarnations, initialization/closure identities, gate revision/digest, and explicit
first-install evidence when applicable. Existing ENVIRONMENT/OPERATION storage
records and broker key formats retain their versions and ownership. Legacy
bindings remain inspectable/cancellable/recoverable, but cannot reserve, claim,
approve a new broker package or authorize gate opening.

For DRAINED scopes, reserve and claim each condition-check the exact CLOSED/DRAINED
gate plus matching accounting initialization and both counters at zero, together
with the existing coordinator writes. Reopening checks unowned ENVIRONMENT, so
conflicting opening/reservation cannot both commit. No partial transaction batches,
automatic unlock, gate write or accounting update is added to the coordinator.
Unknown acknowledgements grant no execution; retries require fresh dispatch.

Application releases cover their own job scope. Foundation conservatively covers
all registered applications in its environment and reconciles explicit gate inputs
with its old/proposed saved-plan gate inventory. Missing registrations, unexpected
gates and ordinary gate/ledger replacement/deletion fail closed. Foundation reads
no application Terraform state. Existing account-owned IAM already permits the
necessary exact-key reads/condition checks; no Terraform resource/address, state,
key, storage or role change is needed. Read-only planning sessions reduce that
existing authority. A disabled foundation job now carries the reviewed snapshot
to Plan/approval/admission; the application status job supplies its own snapshot.

FIRST_INSTALL is an explicit protected policy and release-bound attestation of
first use, intact history and independently fenced writers, with provenance,
references and expiration. Foundation may precede both tables; application requires
an empty non-restored gate and an absent ledger. Only genuine ResourceNotFound
observations mean absent; existing tables receive bounded consistent key-only
scans. Application bootstrap must create the ledger without a broker package and
with delivery disabled. An existing ledger requires initialization/recovery.
Where a gate table exists, the transaction requires its gate key to remain absent.
Absent tables cannot supply an atomic absence proof; independently reviewed writer
fencing/provenance must persist through provisioning. Empty scans cannot establish
lost-history safety. Successful bootstrap cannot qualify package publication/open.

The initial disabled deployment is followed by initialize-closed/fence/drain, a
DRAINED deployment establishing resource inventory, protected package publication/
promotion, and deployment of that package under the same closure. Status exposes
`next_admission_generation`, the digest of a versioned purpose/scope/initialization/
closure object. Application inputs and publication use that exact value. Opening
requires a successful schema-v2 DRAINED deployment for the same gate snapshot and
generation. This fixes the prior controller's ability to reuse a generation after
close/reopen, without new history records. Repeated close on CLOSED preserves the
closure; fresh closures cannot cycle back to prior generations. Durable request
identity and accounting remain independent of generation.

**Reference validation:** 283 release/controller Python tests (246 existing plus
37 focused integration cases), 204 unchanged broker Python tests, and 51 existing
mocked native Terraform tests for `release_coordination`. Coverage includes stale
closures/table identities, counter and reserve/open races, complete multi-application
foundation scope, first-use misuse/history/expiry, disabled planning posture,
legacy recovery, unknown acknowledgements, generation reuse, package provenance,
manifest handoffs and actual SDK request shapes. These do not establish effective
IAM/KMS permissions, live race behavior, no drift or service quiescence. Independent
fencing, unresolved-launch recovery, monitoring, retention, lifecycle/retirement
integration and live qualification retain their existing milestone scope. See the
[operational contract](../.github/job-release/README.md).

#### Protected job recovery

**Merged through PR #1034 (owner confirmed 2026-12-07):** protected job
recovery is implemented. AWS jobs and runtime delivery remain disabled. This
checkpoint does not complete M2 or qualify external fencing.

The five commands are status, cancel-unclaimed, record-launch, resolve-no-launch,
and record-stopped. Cancellation uses an explicit CANCELLED_BEFORE_DISPATCH state
and competes atomically with dispatch claim. Accepted recovery records an immutable
lookup and decrements unresolved launches while retaining occupied capacity.
Conclusive no-launch resolution decrements both counters and releases its matching
slot. STOPPED recording decrements only occupied capacity. All writes bind the
original request/attempt/intent, slot, accounting, same CLOSED gate/closure and an
unowned release ENVIRONMENT in one transaction. Table incarnations are rechecked;
restore or missing history cannot be repaired by resetting counters. Other broker
and completion writers race safely through the existing prior-state conditions.

New admissions persist startedBy equal to attempt_id alongside clientToken; both
remain outside duplicate execution intent. Legacy launch snapshots remain unchanged.
Correlation is not authentication. Original positive launch/rejection/non-dispatch
provenance and safe fencing are required to resolve uncertain launches. Direct ECS
observations corroborate task identity; exact MISSING can use qualified retained
positive evidence, never absence as proof. Missing completion is recoverable after
launch recording; task termination does not establish application success.

Bootstrap adds optional separate per-application inspector/operator roles, each
using its scoped managed policy as boundary and grant. Existing coordinator request
access remains unchanged. Reads cover exact tables/control keys, projected ledger
discovery and an approved ECS cluster. Transactional writes cover existing
request/slot/accounting records and absent task lookups. No gate writes, record
initialization/deletion, task control, IAM or deployment authority is granted.
Account roots pass optional recovery configuration through; existing state ownership
and resource addresses are preserved. No new tables, buckets or keys are needed.

Protected platform administrators populate encrypted, versioned source evidence
under job-recovery-evidence/<application>/sources/. Recovery roles cannot write
sources; the operator writes only decisions/results. Protected configuration pins
a qualification-procedure reference; launch/no-launch sources include exact attempt
bindings and executor-termination/dispatch-resolution references. The workflow
verifies source version/digest/encryption, protected approval, scope and expiry,
retains/read-verifies its full decision before mutation, and retains a separate
receipt afterward. Hashes and references bind reviewed assessments, not the truth
of independent fencing. An unsupported/inconclusive assessment retains obligations.
Independent review remains default; configured single-operator approval remains
supported with administrator bypass disabled.

Results distinguish OBSERVED, COMMITTED, ALREADY_RESOLVED, REJECTED, UNCERTAIN and
ERROR; no automatic retry, relaunch or unlock follows a lost acknowledgement.
Status exposes bounded cross-generation discovery and a continuation cursor; scan
completion never substitutes for accounting. Decision snapshots stay in encrypted
storage; workflow outputs omit raw intent and application request keys.

**Reference validation:** 320 release/controller Python tests (283 existing plus
37 recovery cases), 204 broker Python tests, and 140 native Terraform plan-only
cases (65 release-coordination and 25 per account root). Coverage includes competing claims/
completion, stale scope/closure/owner/table evidence, duplicate/lost acknowledgements,
retained positive outcomes, cross-generation pagination, protected handoff/retention,
scoped IAM and disabled workflows. Offline results do not prove effective AWS
permissions, task visibility/provenance, independent fencing or drift absence.
Monitoring, evidence-production/retention operations, coordinated lifecycle and
retirement, independent fencing and live qualification retain their planned scope.
See the [recovery evidence contract](../.github/job-recovery/README.md).

#### Job observability

**Owner implemented; locally reviewed (2026-12-07):** the implementation on
`feat/job-observability` is ready for owner commit and PR review. No AWS jobs or
runtime delivery are enabled, and no state ownership or execution/accounting
conditions change.

The broker emits best-effort schema-v1 `JOB_BROKER_RESULT` JSON observations into
its existing encrypted log group. The projection contains fixed reasons,
protected scope, opaque correlation identifiers, outcome/write certainty and
minimal bound terminal diagnostics; raw request keys, payloads, commands,
environment values, secrets and free-form service text are excluded. Logging
failure cannot change acknowledgement, retry, admission, launch or slot release.

Four boolean signals feed log metric filters: `LaunchRejected` for a conclusive
no-task launch result (including handled acknowledgements), `RecoveryAttention`
for unresolved/uncertain obligations, `TaskFailure` for a bound startup failure
or named container's nonzero exit, and `BrokerFault` for configuration, IAM,
accounting/integrity, processing or budget faults. Expected admission denials,
resolved duplicates and early completion deferrals are not broker faults.
Completion diagnostics bind to the original immutable launch; duplicate handling
uses retained evidence rather than the current catalog or replacement event.
Each name/exit pair comes from the same container row. Missing exits remain
unknown; neither STOPPED nor zero exits establishes application success.

Application state owns four signal alarms (Sum > 0, one 300-second period),
Lambda Errors/Throttles alarms (Sum > 0, two of three 300-second periods), and
request/completion age alarms (Maximum > threshold, two 60-second periods).
Age thresholds default independently to 900 seconds. Native alarms exist only
for configured resources; existing DLQ alarms remain. All use `notBreaching`
for missing data and notify only the existing foundation-owned alarm topic.
No request/task dimensions are introduced. Metrics count observations and can
repeat or be absent; they are neither complete execution counts nor recovery
or drain evidence. An OK state never authorizes reopening or release.

Account-bootstrap permits Plan/Apply to describe filters on the exact broker
log group; only Apply can put/delete them. Exact alarm grants expand to the
new names with the existing required SNS destination condition. The Apply
boundary compacts filter actions as `logs:*MetricFilter*`; explicit identity
grants, synthetic-signal denials and runtime permissions remain intact. No new
runtime metric-publishing, SNS, KMS or operator authority is introduced.

**Local validation:** 225 broker Python tests (21 new observation cases),
320 release/controller regressions, and 100 native plan-only Terraform cases
(33 broker, 53 application IAM, 11 composition, 3 reference-root). Coverage
includes safe diagnostics on handled rejection, failed writes, duplicates,
terminal binding, malformed completion JSON fault reporting, logging failure,
optional resources, alarm destinations,
scoped filter permissions and managed-policy size. Local validation does not
prove effective CloudWatch delivery/evaluation, IAM/KMS access, notification
receipt or runtime behavior. Those require focused AWS qualification.

Independent fencing, operational evidence production/retention, coordinated
lifecycle/retirement and focused live qualification retain their planned M2
scope. This checkpoint does not activate runtime or complete the milestone.

#### Writer fencing and retained source evidence

**Merged through PR #1036 (owner confirmed 2026-12-08):** writer fencing and
retained source evidence are implemented. AWS workflow jobs and runtime delivery
remain disabled.

Account bootstrap owns three protected roles for read-only inspection, installation
of AWS `AWSDenyAll` on exact registered writers, and separate source publication.
The fencer can neither remove a fence nor edit policy contents/trust. The publisher
has no IAM mutation, job-record repair or task-operation authority. Role IDs bind
incarnations; retained bootstrap/recovery identities remain explicit trusted actors.
Foundation Apply's administrative authority is included in the inventory rather
than left active under an application-only fencing claim. IAM scope may extend
across Regions sharing a role; regional coordination does not narrow that effect.

`inspect`, `fence`, and `publish-source` use protected configuration, fresh dispatch,
exact role sessions, reviewed snapshots and the existing configurable independent
approval model. Intent is retained before mutation. Partial failures keep installed
fences; uncertain replies/results require inspection. Installation observations
always report `effective_quiescence_established: false`; IAM propagation, accepted
operations and safe credential handoff still require live qualification. Reviewed
missing tables allow creator fencing, without proving first use or intact history.

Opt-in broker capture preserves original SDK launch/error responses and positive
non-dispatch observations under the application's capture prefix. Capture failure
never retries ECS or reclassifies the outcome. Exact scope, invocation/dispatch,
request and launch digests bind publication; authenticated known-task observations
support retained STOPPED sources. Existing recovery remains the conditional record
mutation authority and cannot manufacture source objects. A missing task/log, timeout
or expired credential is not non-launch evidence.

The existing encrypted, versioned bootstrap artifact bucket/key retain captures,
sources, decisions and receipts. No additional state bucket, automatic expiration,
ordinary-role version deletion or runtime activation is introduced. Versioning is
not administrator-proof immutability; final bootstrap retirement needs approved
export/retention with usable keys. The promoted runtime capture destination must
match protected registration and the saved application's planned broker output.

**Local verification:** the combined production reference and tests pass 235 broker
Python cases, 351 release/controller cases and 267 distinct native Terraform cases
across release coordination, application IAM, broker, composition, reference root
and the three account roots. Formatting, workflow parsing and patch whitespace
checks pass. Offline results do not prove live IAM, KMS, original-evidence
provenance, eventual consistency or quiescence. Coordinated
lifecycle/retirement and focused live qualification retain their existing M2 scope;
fence removal remains a separately reviewed bootstrap action. No M3–M5 scope change.

#### Lifecycle coordination — application retirement authority

**Implemented locally; wildcard-trust correction reviewed.** On
2026-12-08 the owner approved separate bootstrap-owned retirement execution roles,
with ordinary deployment/runtime writers fenced and fence removal remaining a
separate bootstrap action. This segment implements the application identity and
its supporting resource access. It does not complete coordinated retirement.

`application_github_iam.retirement_environment` optionally creates one separate OIDC
executor per application. It attaches the existing exact Apply grant policies and
reuses the existing Apply permissions boundary, preserving role/resource addresses
and policy-size headroom. A role-local explicit Deny blocks detachment of AWS
`AWSDenyAll`. No additional task-launch, invocation, coordinator mutation, policy
administration or fence-removal authority is introduced.

The application state backend accepts an optional exact retirement role as a state
writer and lock user, with S3-bound KMS delegation. Administration and state/history
deletion remain restricted to the existing administrator set. Account roots enforce
retirement subject separation and explicit retained-authority registration when
fencing is configured. Promoted broker package access admits only the exact optional
retirement role, retaining the existing object/version restrictions and required
Plan/Apply readers. Default configuration creates no retirement identity.

Pre-commit review found that literal subject comparisons did not reject overlap
with foundation Apply's `StringLike` trust. The correction makes retirement opt-in
require wildcard-free foundation owner, repository and Environment identifiers,
including the Apply Environment when that role is enabled. Existing exact-subject
separation remains in force. Branch-based Apply trust and legacy configurations
without retirement retain their behavior; no general IAM pattern matcher is added.

Focused native tests cover opt-in/default behavior, trust isolation, inherited
policy attachments/ceilings, quarantine preservation, backend privilege separation,
package version scope and all six account/state root integrations. The initial
local implementation passed 267 native Terraform runs across nine affected roots.
The wildcard-overlap regression reproduces the review finding before the fix; the
corrected implementation passes 123 account-root tests (41 per environment), including
21 additional cases for wildcard rejection and compatible trust configurations.
The other six roots are unchanged by this correction. The owner implemented the
validated correction in all three account roots and reported all 123 tests passing;
pre-commit review confirmed the logic matches the validated reference. Formatting
and whitespace checks pass. Offline tests do not establish effective AWS behavior.
No Python or workflow activation changes are part of this segment.

Foundation retirement authority and the persistent lifecycle operation/result
contract follow within this checkpoint. That integration must handle missing ledgers
after completed application teardown, retain evidence with usable keys, preserve
application-first ordering, and keep uncertain outcomes blocked. Existing deletion
protection, legacy mutation guards, workflow disablement and runtime disablement
remain in force; this segment grants no assertion of effective AWS quiescence.
Quarantined runtime roles also cannot be deleted until a separate protected cleanup
removes their attachments; the retirement executor cannot perform that unfencing.

#### Lifecycle coordination — foundation retirement authority

**Implemented and reviewed offline (2026-12-09):** [PR #1039](https://github.com/jcub-i0/terraform-secure-baseline/pull/1039)
implements the owner-approved foundation retirement authority contract. Application
retirement authority is merged through PR #1037. This completes the foundation IAM
segment of the existing lifecycle checkpoint; coordinated lifecycle execution and
live AWS qualification remain outstanding.

Account bootstrap optionally creates one foundation retirement executor with exact
repository/Environment trust, separate from ordinary deployment, application retirement
and operational subjects. It has no AdministratorAccess attachment. Fixed capability
groups grant reviewed resource operations; caller-defined IAM actions/policy JSON and
wildcard grant resources are rejected. A compact managed boundary caps API families;
up to nine grant policies retain exact action/resource scope. A protected inline guard
preserves data and retained assets. The boundary denies editing/deleting this authority,
permission expansion, role passing, direct launch/invocation, job/coordinator item
mutation and AWSDenyAll detachment.

The executor has exact foundation state/lock access and S3-bound KMS use without
state/history deletion or backend administration. Guards enforce selected account/Region,
constrain IAM cleanup and disposable bucket administration, and deny unapproved key deletion.
Roots add protection for coordination/artifact storage, known aliases, application backends
and retained authorities. Other snapshot/archive keys and assets require reviewed input.

Separate retirement transports reuse bootstrap storage under `foundation-retirement-plans/`.
They do not reuse the normal uploader, which fencing quarantines. All three identities must
be explicitly retained and cannot be bootstrap administrators or quarantined writers.
Artifact references are not approval; lifecycle code must bind versions/digests. Existing
resource addresses and ordinary artifact outputs are preserved.

Provider/API constraints stay explicit: WAF disassociation targets the load balancer;
EventBridge policy removal needs a regional opt-in because it lacks resource-level
authorization. Account-control opt-ins remain separate from organization-managed controls.
IAM cannot constrain ECS capacity or SQS/SNS policy setters to retirement-only field
values; protected saved-plan checks and live qualification remain required. Workload
log-bucket principal exceptions must admit the executor before approved policy removal;
no state-stack/coordinator administrator exception is granted.

AWS jobs/runtime delivery and existing deletion protections stay disabled/protected.
No regional task-definition deregistration, ECR image purge or Backup recovery-point
deletion is granted. Full retirement still needs durable lifecycle integration,
application-first ordering, retained proof, separate unfencing/task-definition cleanup
and an approved retained-asset/state-ownership handoff.

**Implementation validation:** Review of PR #1039 at `4bcd6b3c` confirmed 246 passing
native plan-only tests: 19 platform IAM, 86 release coordination, and 47 in each of the
dev, staging and prod account roots. Policy rendering uses the real provider locally;
AWS reads are mocked/overridden. Coverage includes trust isolation, exact scope,
retained-key/backend protection, explicit account-control opt-in, policy/attachment budgets,
transport isolation and root wiring. Formatting and PR whitespace checks passed.
These results establish offline contract coverage, not effective AWS authority,
quiescence, zero live drift or successful teardown. Live AWS qualification remains required;
AWS jobs and runtime delivery remain disabled. See the [authority guide](../docs/foundation-retirement-authority.md).

#### Lifecycle coordination — durable operation records

**Implemented and reviewed offline (2026-12-09):** The owner implemented the
approved three-record lifecycle controller. Local review confirmed the production
files match the validated reference and all 387 release/controller tests pass.
The owner subsequently merged PR #1040; this is not deployment or live qualification
evidence. Foundation retirement authority is merged through PR #1039.

`ENVIRONMENT` gains an active lifecycle pointer through explicit schema upgrade.
`LIFECYCLE#<id>` freezes scope, physical table identity, protected configuration,
application inventory, backends, authorities and retained evidence location.
`OPERATION#<id>` binds each preparation Apply or Destroy to one approved saved plan
and fresh execution claim. Existing operation history remains readable. Changed
records and live job conditions share a conditional transaction; ordinary release
and operator recovery paths cannot release lifecycle ownership.

`begin-lifecycle` acquires an idle environment without granting execution.
Successful steps release only their child operation. Foundation eligibility remains
blocked throughout preparation, application-first Destroy and closeout. Every
frozen application needs an accepted retirement receipt before foundation Destroy.
`cancel-lifecycle` is allowed only before any execution claim; `complete-lifecycle`
requires all retirement receipts and approved closeout evidence. Both retain blocked
eligibility, fences and history.

Protected recovery distinguishes verified completion from a retry requirement.
A fresh dispatch/new approved plan can continue a partially completed teardown by
linking the exact reconciled predecessor and its retained pre-teardown proof.
It need not reread an application ledger already deleted by that teardown. Missing
history, an unreviewed missing ledger or generic recovered state does not authorize
continuation or foundation retirement. Never-installed applications require explicit
absence approval and an accepted no-op Destroy receipt. Lost claim acknowledgements
never grant execution through lookup or replay.

The new helper creates no AWS clients and executes no Terraform. `TrustedContext`
remains a protected integration boundary: the future adapter must authenticate
approvals, immutable objects/digests, effective quiescence, accepted results and
retained-asset/state handoffs before supplying decisions. An IAM fence installation
receipt alone is insufficient. Ordinary operator packets reject lifecycle ownership
until that adapter exists. Approval-policy choices remain unchanged.

**Implementation validation:** 387 release/controller Python tests pass: 351 existing
plus 36 lifecycle regressions, including conditional transaction construction with
SDK stubs. Local validation used Python 3.12.7, boto3 1.35.49 and botocore
1.35.99; this workspace could not install the repository's pinned 1.43.118 SDKs,
so validation with the CI dependency set remains outstanding. These tests establish
offline transition behavior, ordering, replay and recovery contracts. Python/YAML parsing,
Terraform formatting and whitespace checks pass. These results do not prove effective
IAM, AWS quiescence, retained-object availability, successful teardown or zero live drift. No Terraform resources,
permissions or AWS workflow activation change in this checkpoint. Protected workflow
integration, cleanup/ownership handoffs and focused AWS qualification remain within
the existing M2 scope. AWS jobs and runtime delivery remain disabled. See the
[lifecycle record contract](../docs/lifecycle-operation-records.md).

#### Lifecycle coordination — protected workflow reference

**Owner-approved reference prepared (2026-12-09):** The workflow integration is
prepared for manual owner implementation. Tests, documentation and offline CI are
provided alongside the full production reference. No AWS job or delivery path is
enabled. The three-record controller remains the transition authority.

The reference introduces optional, separate retirement Plan identities for foundation
and applications. Planners have scope-specific reads and exact backend locking;
executors retain state writes and teardown. Application retirement artifacts receive
isolated prefixes and Plan/execution transports; the existing foundation retirement
uploader may use its own planning Environment without moving resource addresses.
The coordinator receives version-read access to the registered retirement plans and
retained operator/fencing evidence, with no operator-evidence write grant. Bootstrap
owns all these identities and retained storage. Ordinary Plan/Apply writers stay fenced.

One protected execution repository hosts the initial workflow; source repositories
may differ. Registrations, IAM subjects and actual job identity must agree. Dispatch
accepts only registered selectors, never authority/backend overrides. Jobs isolate
inspection, planning, configurable human review, admission, saved-plan execution and
recording. Exact object versions/digests, physical table identity, frozen inventory,
fresh dispatch identity and reviewed snapshots bind the handoffs. Unknown results
hold ownership for protected recovery, with no automatic retry or unlock.

Preparation uses explicit false-by-default retirement inputs to relax only job-table
deletion protection, plus the existing production foundation retirement settings.
Preparation cannot create, replace or destroy resources. Encryption/PITR persist;
admission records and disabled runtime delivery remain unchanged. Accepted application
retirement receipts precede foundation Destroy; continuation after partial teardown
uses a fresh plan and exact reconciled predecessor. Closeout requires the retained
assets/state handoff and does not remove fences or purge retained storage/history.

**Reference validation:** 413 release/controller Python tests pass (387 existing plus
26 workflow/runner regressions), using Python 3.12.7, boto3 1.35.49 and botocore
1.35.99. The pinned CI SDK validation remains outstanding. Native tests render IAM
locally and use mocked/overridden AWS reads for wiring; formatting, YAML/Python
parsing and whitespace checks accompany the package. These tests do not establish
effective IAM/KMS, Environment enforcement, service quiescence, successful live
teardown, retained-object availability or zero drift. Owner implementation review,
CI and focused AWS qualification are still required. See the
[workflow/evidence/handoff guide](../.github/lifecycle/README.md).

#### Focused acceptance cases

| Case | Required outcome |
| --- | --- |
| Unknown producer or unauthorized job | Denied without launch authority |
| Forged body identity or execution override | Cannot grant authority or alter approved execution |
| Matching duplicate request | No additional launch |
| Same request identity with different job or intent | Conflict; no additional launch |
| Stale generation | Rejected without rebinding to current configuration |
| New generation with previously admitted identity | No renewed execution opportunity |
| Gate closure wins the admission race | Admission fails |
| Admission wins the closure race | Registered attempt blocks fence completion until resolved |
| Interrupted executor, lost response, or failed result write | No automatic takeover or relaunch |
| Outstanding attempt from an older release | Included in complete fence accounting |
| Resolved launch with a running task | Job slot remains occupied |
| Accepted launch records a task | Immutable task lookup commits with the accepted result and accounting change |
| Matching trusted task-level `STOPPED` event | Record termination and release only that task's slot atomically; preserve unresolved launches |
| Duplicate completion after slot reuse | No second decrement or release of the new reservation |
| Completion arrives before launch recording or its write acknowledgement is lost | Preserve uncertainty/evidence; later delivery may observe the durable result |
| Forged completion delivery or mismatched task/attempt | No release authority; field consistency alone does not authenticate delivery |
| Admission acknowledgement is lost, then the request is redelivered | Fresh conditional admission under the same durable key; never adopt an existing attempt |
| Conclusive launch refusal or a failed application task is durably handled | Acknowledgement denotes completed message handling, not application success |
| Missing/mismatched packaged scope or unapproved queue | Fail bootstrap without admitting work |
| Launcher assumption fails or credentials are incomplete/expiring | No ECS credential fallback or dispatch; preserve any admitted reservation |
| Insufficient invocation budget between stages | Stop new operations; preserve unresolved work and occupied capacity |
| Current catalog or request-specific configuration is unavailable for completion | Completion can still use common protected configuration and the original stored launch |
| Ledger restore or history removal | No silent restoration of replay authority |

The 225-test suite covers offline parsing, authorization, catalog loading,
key derivation, transaction preparation, supplied-record classification,
executor responses/cancellations, dispatch claim/result and task-lookup
contracts, completion identity/transaction/redelivery behavior, integrated
acknowledgement/retry flows, fixed runtime configuration, attribution consistency,
scoped client construction, budget guards, safe observations, and pinned SDK
request compatibility relevant to these cases.
The full runtime outcomes in this table remain acceptance requirements
for subsequent implementation and qualification; offline coverage does
not establish deployed enforcement.

## Qualification boundary

M2-B1a establishes a reusable Terraform policy contract only.

Subsequent qualification must verify the generated policies and demonstrate positive and negative launch authorization for two independently scoped jobs, including unauthorized revisions, clusters and role passing.

Live AWS authorization and protected network-admission behavior require separate deployment approval.

This contract does not authorize an AWS Apply, a task launch, or completion of the broader M2 milestone.
