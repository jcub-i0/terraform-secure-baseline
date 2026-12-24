# v1.15.0 roadmap — Secure SaaS application hosting

Build a reusable AWS foundation that can host ReconoSense and other SaaS applications. An operator should be able to deploy, recover and remove an application independently, with private PostgreSQL connectivity, long-running services, scheduled and on-demand tasks, and scoped permissions.

**Current checkpoint — R3-R6, standalone Fargate jobs and EventBridge Scheduler.** The owner approved the R3 recovery sequence through R3-R10. This sequence supersedes earlier milestone plans. Implementation choices remain subject to review.

## Ownership

Dependencies flow from **Bootstrap → Foundation → Application**. Each resource has one Terraform state owner. Preserve backend locations, resource addresses and existing consumers.

- **Bootstrap** owns account setup, state buckets and keys, and platform deployment identities.
- **Foundation** owns shared infrastructure and publishes only the references an application needs. Prefer native Terraform, AWS and GitHub capabilities with predictable costs.
- **Application** owns its independent deployment, application-specific resources and grants, business logic, identity choices, data model, SQL, migrations and release order. Separate state keys allow independent lifecycles. S3, KMS and IAM permissions determine access.

## Milestones

### Completed recovery

- **R3-R1 — Bootstrap compatibility.** Restored platform GitHub IAM module naming and Identity Center workload administration. The state address moves are complete.
- **R3-R2 — State reconciliation.** Reconciled bootstrap roots across five accounts and checked the workload foundations.
- **R3-R3 — PostgreSQL version selection.** The [database module](../modules/database/README.md) owns the default. Workload roots, baseline and workflows pass through an optional override.
- **R3-R4 — Standalone Fargate deployment.** The [synthetic application](../applications/synthetic/dev/README.md) owns its task definition, roles and logs in separate state. It connects privately to PostgreSQL over verified TLS and can be removed independently.
- **R3-R5 — [Terraform state encryption](https://github.com/jcub-i0/terraform-secure-baseline/issues/979).** Local and CI backends use each account’s dedicated state key. Bucket policies enforce SSE-KMS with that key for state and lock writes. The [operator guide](../docs/terraform-state-encryption.md) covers verification, recovery and historical encryption limits.

### Approved sequence

| Checkpoint | Intended outcome | Details to review |
| --- | --- | --- |
| **R3-R6** | Support multiple standalone jobs, optional primary-container entry-point overrides and native EventBridge Scheduler. Preserve on-demand launches and the image entry point by default. | Evaluate schedules disabled by default, independent activation, private networking, scoped `ecs:RunTask` and `iam:PassRole`, retries and dead-letter delivery. Distinguish invocation failures, startup failures and unsuccessful task exits. |
| **R3-R7** | Deploy and retire an application-owned service independently while preserving foundation-managed services. | Review state access, deployment permissions and application task grants. Avoid circular dependencies and duplicate ownership. |
| **R3-R8** | Demonstrate worker publication → successful one-off migration → API promotion. | Cover first install, failed migrations, recovery and safe shutdown using existing platform capabilities. |
| **R3-R9** | Assess ReconoSense hosting through a proof of concept. | Compare storage, messaging, identity, observability and recovery requirements. Separate demonstrated reusable gaps from application work. Obtain approval before live execution. |
| **R3-R10** | Prepare upgrade guidance and qualify the release candidate. | Document supported interfaces, state and IAM effects, operating responsibilities and remaining risks. Present a release recommendation to the owner. |

[State retention and legacy key retirement](https://github.com/jcub-i0/terraform-secure-baseline/issues/1069) remain separate maintenance work and do not block R3-R6.

Before the next live workload deployment, evaluate [workload-account IAM reconciliation after Destroy](https://github.com/jcub-i0/terraform-secure-baseline/issues/978) separately from state encryption. Obsolete workload key grants can survive teardown.

## Release criteria

- Verify SSE-KMS with the intended key on every active state object. Confirm operator and CI access and lock-file handling. Preserve locations, workspaces, lineage, tracked resources and ownership. Document setup, troubleshooting, recovery and historical encryption limits.
- Demonstrate the supported application lifecycle and compatibility with existing consumers. Review security group access, least privilege and failure visibility. Stop scheduled and running work and remove the application before foundation teardown. Preserve [production retirement protections](../docs/production-retirement.md).
- Obtain spending, licensing and data-use approvals before the activities they cover. Retain required evidence and access to its encryption keys before teardown. Sanitize shared evidence and record gaps and residual costs.
- Review applicable plans, existing checks and separately authorized live results at the release candidate. Resolve blockers and document limitations. Regression coverage remains frozen unless the owner approves an exception.

The owner decides whether to release. Tagging, publication, production qualification and customer onboarding require separate decisions.
