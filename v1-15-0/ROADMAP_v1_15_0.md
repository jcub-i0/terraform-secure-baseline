# v1.15.0 roadmap — Secure SaaS application hosting

Build a reusable AWS foundation that can host ReconoSense and other SaaS applications. An operator should be able to deploy, recover and remove an application independently, with private PostgreSQL connectivity, long-running services, scheduled and on-demand tasks, and scoped permissions.

**Current checkpoint — R3-R5, Terraform state encryption.** The owner approved the R3 recovery sequence through R3-R10. Implementation choices remain subject to review. Earlier milestone plans and architecture records are historical references.

## Ownership

Dependencies flow from **Bootstrap → Foundation → Application**. Each resource has one Terraform state owner. Preserve backend locations, resource addresses and existing consumers.

- **Bootstrap** owns account setup, state buckets and keys, and platform deployment identities.
- **Foundation** owns shared infrastructure and publishes only the references an application needs. Prefer native Terraform, AWS and GitHub capabilities with predictable costs.
- **Application** owns its independent deployment, application-specific resources and grants, business logic, identity choices, data model, SQL, migrations and release order. Separate state keys allow independent lifecycles. S3, KMS and IAM permissions determine access.

## Milestones

### Completed recovery

- **R3-R1 — Bootstrap compatibility.** Restored platform GitHub IAM module naming and Identity Center workload administration. The state address moves are complete.
- **R3-R2 — State reconciliation.** Reconciled bootstrap roots across five accounts and checked the workload foundations. Object encryption remains a separate question.
- **R3-R3 — PostgreSQL version selection.** The [database module](../modules/database/README.md) owns the default. Workload roots, baseline and workflows pass through an optional override.
- **R3-R4 — Standalone Fargate deployment.** The [synthetic application](../applications/synthetic/dev/README.md) owns its task definition, roles and logs in separate state. It connects privately to PostgreSQL over verified TLS and can be removed independently.

### Approved sequence

| Checkpoint | Intended outcome | Details to review |
| --- | --- | --- |
| **R3-R5** | [Use each account’s existing state key](https://github.com/jcub-i0/terraform-secure-baseline/issues/979) across local and CI backends without silent fallback. | Preserve local bootstrap and migration. Review any corrective writes separately and assess historical versions. |
| **R3-R6** | Support multiple standalone jobs, optional entry-point overrides and native EventBridge Scheduler. Preserve the image entry point by default. | Evaluate disabled schedules, separate activation, private networking, scoped `RunTask` and `PassRole`, retries and dead-letter delivery. Distinguish failed invocation from unsuccessful task exit. |
| **R3-R7** | Deploy and retire an application-owned service independently while preserving foundation-managed services. | Review state access, deployment permissions and application task grants. Avoid circular dependencies and duplicate ownership. |
| **R3-R8** | Demonstrate worker publication → successful one-off migration → API promotion. | Cover first install, failed migrations, recovery and safe shutdown using existing platform capabilities. |
| **R3-R9** | Assess ReconoSense hosting through a proof of concept. | Compare storage, messaging, identity, observability and recovery requirements. Separate demonstrated reusable gaps from application work. Obtain approval before live execution. |
| **R3-R10** | Prepare upgrade guidance and qualify the release candidate. | Document supported interfaces, state and IAM effects, operating responsibilities and remaining risks. Present a release recommendation to the owner. |

Before the next live workload deployment, evaluate [workload-account IAM reconciliation after Destroy](https://github.com/jcub-i0/terraform-secure-baseline/issues/978) separately from state encryption. Obsolete workload key grants can survive teardown.

## Release criteria

- Verify SSE-KMS with the intended key on every active state object. Confirm operator and CI access and lock-file handling. Preserve locations, workspaces, lineage, tracked resources and ownership. Document setup, troubleshooting, recovery and historical encryption limits.
- Demonstrate the supported application lifecycle and compatibility with existing consumers. Review security group access, least privilege and failure visibility. Stop scheduled and running work and remove the application before foundation teardown. Preserve [production retirement protections](../docs/production-retirement.md).
- Obtain spending, licensing and data-use approvals before the activities they cover. Retain required evidence and access to its encryption keys before teardown. Sanitize shared evidence and record gaps and residual costs.
- Review applicable plans, existing checks and separately authorized live results at the release candidate. Resolve blockers and document limitations. Regression coverage remains frozen unless the owner approves an exception.

The owner decides whether to release. Tagging, publication, production qualification and customer onboarding require separate decisions.

## Historical references

- [R3 refactor closeout and deferred work](./v1_15_0_R3_REFACTOR_CLOSEOUT.md)
- [M0 inventory](./v1_15_0_M0_ARCHITECTURE_OWNERSHIP.md), [state ownership](./v1_15_0_M0_B_ARCHITECTURE_AND_TF_OWNERSHIP.md), [foundation outputs](./v1_15_0_M0_C_REUSABLE_MODULE_INTERFACES.md), [interface designs](./v1_15_0_M0_C2_C4_CONSOLIDATED_INTERFACE_DESIGN.md) and [compatibility review](./v1_15_0_M0_C5_DEPENDENCY_AND_COMPATIBILITY_REVIEW.md)
- [M0 security, evidence, cost and licensing decisions](./v1_15_0_M0_D_E_F_CONSOLIDATED_CLOSEOUT.md) and [M1 multi-container scope and evidence limits](./v1_15_0_M1_IMPLEMENTATION_STATUS.md)
