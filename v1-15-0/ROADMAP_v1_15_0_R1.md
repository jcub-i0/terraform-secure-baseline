# v1.15.0 roadmap R1 — Secure SaaS application hosting

**December 18, 2026 · M2 in progress · [PR #1052](https://github.com/jcub-i0/terraform-secure-baseline/pull/1052) merged at `fc52b583`**

**Prove that a customer can ship a second release independently.** Deploy
ReconoSense with synthetic data, process a document, revoke Nano Nexus access
and have the customer upgrade the application and recover an interrupted
migration. A simpler application must be able to use the same baseline
without installing the job infrastructure.

Use R1 for the revised work order and milestone responsibilities. Keep the
[original roadmap](./ROADMAP_v1_15_0.md) and existing design, implementation
and evidence records intact. New files in this directory for this revision
use `_R1` immediately before the extension, for example
`v1_15_0_M2_IMPLEMENTATION_STATUS_R1.md`. Milestone IDs stay M0–M5.

## Where to resume

**Next — check the complete deployment permissions and the second release.**
Use synthetic inputs to account for the actual workload grants, API, ingress,
storage, identity, secrets, networking, retirement and recovery access. Check
each policy and boundary, role names, attachment capacity including quarantine,
and the foundation publication size. Identify which identity can change each
resource during a routine image update. A customer must be able to complete
that update without editing bootstrap IAM or granting new privileges.

Stop and revise the affected permission or release design if the full case
does not fit, a publisher can substitute trusted code, or an interrupted
migration cannot be recovered safely. Resolve that issue before expanding
the workflow suite.

### M2-B1 evidence from PR #1052

The [seven-job regression](../modules/application_github_iam/tests/runtime_authority.tftest.hcl)
uses five schedules, 27 runtime roles, a 24-character synthetic prefix and
no additional workload managed policies. The local provider rendered these
sizes against the 6,144-character managed policy limit.

| Managed policy | Before | After |
| --- | ---: | ---: |
| Runtime IAM for Apply | 7,679 | 4,605 |
| Runtime IAM for Plan | 5,640 | 2,566 |
| Shared runtime policy reads | Included above | 3,112 |
| Apply permissions boundary | 5,764 | 5,764 |
| Plan permissions boundary | 4,189 | 4,189 |

The [shared read policy](../modules/application_github_iam/runtime_role_management_policies.tf)
preserves the exact read actions and resources. Apply and retirement execution
each use 14 attachments in this fixture. Plan and retirement planning each use
seven. The Apply boundary has **380 characters remaining**. The passing case
establishes offline sizing for this inventory only. Effective AWS permissions,
drift and the full application configuration remain unverified.

## What the customer adopts

Nano Nexus maintains versioned modules, secure defaults, reference procedures
and tests. The customer controls the installation, accounts, keys, state,
operations and recovery. The customer can grant scoped, revocable access for
implementation or ongoing engineering and operate independently after handover.

Start with **one independently released application per workload account and
environment**. An application can include multiple services, jobs and tenants.
Defer coordinated releases across independent applications sharing a foundation.
Preserve existing isolation checks and protect every affected application
during foundation changes.

| Owner | Responsibility |
| --- | --- |
| Customer bootstrap administrators | Backend administration, identity federation, deployment trust, permissions boundaries and emergency access |
| Foundation Terraform state | Networking, security controls, shared keys, cluster, image repositories, database infrastructure, master credential and job admission gate |
| Application Terraform state | Services, ingress, tasks, scoped runtime roles, application storage, identity integration and optional broker, ledger and schedules |
| Customer release and operations teams | Protected execution, approvals, release ownership, recovery decisions, evidence and retirement |
| Application developers | Images, commands, SQL, tenant operations, migration compatibility, application verification and data policies |

Keep [one-way state ownership](./v1_15_0_M0_B_ARCHITECTURE_AND_TF_OWNERSHIP.md).
Each resource has one owner. The application consumes a pinned, non-secret
SSM publication and verifies its scope, version, digest and eligibility.
Neither root reads the other's state. Preserve existing resource addresses,
defaults and single-container callers.

Keep `minimal`, `development` and `production` as infrastructure profiles.
Assign responsibilities through permission sets and repository governance
without adding an operator profile. One engineer can hold multiple assignments.
Independent review requires another authorized person. Preserve separate
machine identities and verify repository protections before relying on them.

## Milestones and acceptance

Bring forward the minimum M3 and M4 prerequisites for the first integrated
exercise. Each milestone retains its own acceptance criteria. Keep unqualified
delivery disabled.

| Milestone | Status | Required outcome |
| --- | --- | --- |
| M0 — Architecture and ownership | Open decisions | Retain the [accepted foundations](./v1_15_0_M0_D_E_F_CONSOLIDATED_CLOSEOUT.md). Resolve deployment authority, network attachment control, release ownership, recovery, retained evidence, cost and licensing. |
| M1 — Multi-container ECS services | Accepted November 13, 2026 | Preserve the [scoped acceptance](./v1_15_0_M1_IMPLEMENTATION_STATUS.md). Recheck affected callers when shared behavior changes. Standalone tasks need separate coverage. |
| M2 — Standalone workloads and scheduling | In progress | Qualify optional tasks, authorized execution, concurrency, scheduling, completion, failure reporting and evidence-based job repair. |
| M3 — Hosting interfaces | Integration pending | Qualify fresh PostgreSQL 16, credentials, private connectivity, HTTPS, upload handling and application-owned identity and storage. Preserve the existing database default and [state addresses](./v1_15_0_R3_REFACTOR_CLOSEOUT.md). |
| M4 — Protected delivery and operations | Existing controls available, integration pending | Prove protected first and subsequent releases, migration, promotion, interruption, recovery, pause, resume and application-first retirement. |
| M5 — Reference applications and handover | Pending | Qualify independent adopters, the completed ReconoSense revision and production controls. Demonstrate customer-only operation and recovery. |

### M2 and M4 responsibilities

- **Keep in M2** the [bounded launch contract](./v1_15_0_M2_B1_LAUNCH_AUTHORIZATION.md)
  and optional SQS, Lambda and DynamoDB broker. Require fixed entry points,
  healthy sidecars, private networking, per-job roles and exact revision and
  service restrictions. Authenticate producers, reject
  overrides and reserve the request and job slot atomically. Retain uncertain
  attempts across retries and releases. Keep one active execution per job.
- **Qualify in M2** individually disabled schedules, encrypted failure queues,
  failed starts, nonzero exits and late completion. Test slow overlapping
  sweeps separately from explicit requests. Diagnose current and retained
  obligations by job slot and request ID. Counters remain authoritative.
  Historical scans cannot prove drain.
- **Move to M4** protected release coordination, exact saved-plan approval,
  artifact promotion, closure and reopening decisions, operator authorization,
  writer fencing and [retirement orchestration](../.github/lifecycle/README.md).
  M2 enforces admission and performs bounded repairs. M4 authorizes the
  operation and verifies that competing writers have stopped. Reuse existing
  controls and move their acceptance tests with them. No state ownership moves.
- **Remove from customer setup** synthetic fixture registration, manual
  synchronization of duplicate registries and routine administrator promotion
  of application image changes. Derive bindings from reviewed target
  configuration. Reject drift, caller-selected authority and stale approvals.
  Keep the existing protections until replacements pass denial tests.

## Build and exercise in this order

1. **Establish the minimum hosting path.** After the permissions check, prove
   a protected database administrator can delegate limited owner access on
   fresh PostgreSQL 16. ReconoSense creates the runtime login and tenant roles.
   Test grants, required extensions, credential injection and rotation without
   exposing the master secret or writing plaintext secrets into state or logs.
   Prove private image pulls, approved outbound access and denied network
   attachments. Preserve the standalone installation and existing databases.
2. **Install with admission closed.** Follow the [first-use checks](../.github/job-release/README.md#first-installation).
   Fence competing writers, create the ledger with delivery off and no broker
   package, initialize closed and prove drain. Establish the worker inventory
   and approved broker. Keep API capacity at zero and schedules off. Prove
   completion and alarms can operate while ordinary requests remain blocked.
   The [current composition](../modules/application_jobs/README.md) has no
   activation input. A bounded qualification path still needs approval.
3. **Run migration and scan first.** Use the controlled migration and
   promotion sequence below. Serve two populated synthetic tenants over HTTPS,
   deny cross-tenant access and scan a document. Verify scanner readiness and
   failure after startup. This early exercise cannot close M2 or M5.
4. **Repeat and interrupt.** Release new worker and API images with unchanged
   privileges. Interrupt a subsequent release after migration dispatch.
   Demonstrate recovery under the same owner before adding the other jobs.
5. **Expand and hand over.** Exercise all seven tasks and five schedules,
   including separately authorized extraction and authenticated administrative
   operations. Repeat the operating procedures after revoking Nano Nexus access.

### Release and recovery contract to prove

One durable release owner spans worker deployment, migration, verification and
API promotion. Bind each mutation to its own freshly reviewed plan, exact
artifact versions and current foundation publication. A competing release or
stale approval must fail. Today's [coordinator](../scripts/deployment/release_coordinator.py)
clears ownership after an individual successful Apply.

Close ordinary admission, block retries and keep completion processing
available during drain. Leave the old API serving only with established schema
compatibility. For incompatible changes, suspend scaling, drain the API and
jobs, and block concurrent tenant provisioning before migration.

Separate trusted broker updates from routine workload changes. The current
[package procedure](../.github/broker-artifacts/README.md#publication-and-protected-promotion)
requires bootstrap promotion for each fresh package. Prove a protected release
can bind an approved immutable catalog to the closure, application, task
revision, roles and network. Allow an exact launcher revision update within
approved limits. Changes to trust, privileges or destinations require
infrastructure review.

The [broker](../modules/ecs_job_broker/lambda/admission.py) requires open
admission today. [Ordinary recovery](../.github/job-recovery/README.md) requires
an unowned environment. Preserve those checks for ordinary work. During
maintenance, consume a single-use migration authorization atomically with
its reservation. Bind it to the release, closure, request, task revision and
credential class. Count the obligation until resolved. Only an authorized
recovery operator may reconcile that exact attempt with independent evidence.

| Failure drill | Required result |
| --- | --- |
| Launch acknowledgement is lost | Find the existing attempt. Block duplicate launch, promotion and automatic unlock until reconciled. |
| One tenant commits and another fails | Keep ordinary work closed. Verify tenant inventory, migration history, checksums and grants. Authorize forward repair or a verified restore. |
| Repair races completion | Release the slot and update accounting once. Reject stale evidence. |
| Migration succeeds and API promotion fails | Keep maintenance controls. Require a fresh plan and demonstrated schema compatibility before rollback. |

Require exit zero from the intended migration container, successful
application verification for every expected tenant and fresh proof of drain.
Verify the promoted digest and HTTP 200 at `/ready`. Accept the release before
separately authorizing reopening and enabling approved schedules.

## Qualification and release gates

- **Before live work**, confirm account, profile, pinned inputs, license,
  spending ceiling, end time, cleanup owner and independent evidence storage.
  Use synthetic data and an isolated application backend. The planned two-AZ,
  24–48 hour development exercise requires separate approval. Qualify production
  separately, including Multi-AZ database failover and measured restore objectives.
- **Demonstrate reuse** with a simple API without job infrastructure, a generic
  document processor and ReconoSense on the same pinned baseline. Keep those
  fixtures out of customer installations. Verify a second engineer can receive
  and lose scoped access without moving state or redeploying the application.
- **Qualify ReconoSense** against all 17 integration requirements and the
  intended v1.0.0 design. Pin the available revision for early exercises.
  Before M5, pin the completed application and runtime contract alongside the
  baseline candidate. Record synthetic substitutes as unverified application
  behavior. Production adoption, customer onboarding and real-data authorization
  remain separate decisions.
- **Exercise sensitive-data controls** including both 50 MiB upload routes,
  narrow WAF handling, quarantine, mandatory interactive TOTP, tenant isolation,
  audit completeness and recovery, independently recoverable invoice artifacts,
  offboarding and safe restore. Test authorized extraction, correction isolation
  and manual continuity during outages. Verify hosting region, Bedrock source
  and inference destinations independently. Keep business rules in the adopter.
- **Prove handover and retirement.** Test pause and resume only for an eligible
  dedicated staging database. Verify customer-only release, diagnosis, recovery,
  application-first teardown, interrupted retirement and foundation cleanup.
  Check residual tasks, schedules, network interfaces and costs. Retrieve and
  decrypt retained evidence after ledger removal. Keep cleanup and restoration
  of writer access separately authorized.
- **Measure customer effort** including environments, identities, registrations,
  approvals, dispatches, hands-on time, support, subscriptions and AWS costs.
  Count generated configuration. Compare a second adoption with the delivery
  allowance and document any remaining administrator dependencies.

Retain the [original release gates](./ROADMAP_v1_15_0.md#release-gates).
Close M0–M5 with no release blockers, repeat compatibility tests, reviewed
plans, static analysis and documentation checks at the candidate commit,
and retain live positive and negative evidence with its limits. Supply upgrade,
recovery and retirement instructions. Preserve historical evidence gaps.
This roadmap authorizes no deployment, teardown, data processing or release.
