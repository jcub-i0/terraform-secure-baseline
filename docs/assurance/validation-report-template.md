# Anchorplane validation report

Copy this template for **one evidence package**. Keep the original summaries and logs unchanged. Replace placeholders, retain the applicable scope and add only relevant companion records. Use `Not run`, `Not reviewed`, `Not recorded` or `Not applicable` with a reason for missing or excluded evidence. See the [evidence guide](validation-evidence-guide.md).

## Review summary

| Field | Entry |
| --- | --- |
| Organization, system and report version | _Name, boundary and version_ |
| Prepared by and date | _Name, role and date_ |
| Scope | _Control plane / security operations / workload bootstrap / workload baseline_ |
| Claim and review period | _What is being assessed, for which resources and dates_ |
| Exporter outcome | _Copy the overall result or record an incomplete or absent package_ |
| Reviewer conclusion | _Pending review. State what the evidence supports and excludes._ |
| Open decisions | _Blocking issues, owners and next review date_ |

## Source and execution context

Record the actual run. Identify earlier evidence by its own date, revision and configuration.

| Field | Observed value or protected reference |
| --- | --- |
| Export command or workflow | _Script and arguments, or URL, run ID and attempt_ |
| Collection time | _Start, end and time zone_ |
| Deployment source | _Repository, applied commit, deployment run and approved changes_ |
| Validation source | _Repository, validator commit and local modifications_ |
| Toolchain | _Terraform and provider versions, root lockfile checksums_ |
| Target | _Environment, expected and observed account IDs, service Region and name prefix_ |
| Caller | _Profile or federation evidence, STS ARN and role per job_ |
| Backend per root | _Root, workspace, bucket, object key, backend Region, key ARN and state version_ |
| Effective configuration | _Profile, overrides, input references, strictness flags and excluded features_ |
| Original package | _Restricted location of summary.md, summary.json and logs, checksums and custodian_ |
| Preservation | _Retention deadline, decryption access, approved recipients and redacted-copy location_ |

## Generated results

Copy `scripts_passed` and `scripts_failed` from `summary.json`. Add one row per script from `results`. The [workload baseline](../../scripts/validation/README.md#individual-workload-validation-scripts) expects 16 scripts. The other exporters each run one. Identify missing logs or results. Preserve failures even if a later run succeeds.

| Expected scripts | Passed | Failed | Missing or incomplete | Export exit status |
| --- | --- | --- | --- | --- |
| _Count_ | _Count_ | _Count_ | _List_ | _Status_ |

| Script | Reported result | Log and timestamp | Warnings, skips or coverage limits |
| --- | --- | --- | --- |
| _Name_ | _As generated_ | _Reference_ | _Finding or reason_ |

## Scope review

Use the prompts for the selected scope. Record observations in the table below, one per material claim. Identify controls that were disabled or checked in advisory mode.

### Control plane

- Compare Organization and root IDs, OU placement, account IDs, trusted access, delegated administrators and policy types. Record `STRICT_ACCOUNT_OU_CHECKS`.
- Capture state migration evidence, `REQUIRE_STATE_STACK_REMOTE`, GitHub repository identity, Plan and Apply trust and role checks.
- Compare both Identity Center input objects with permission sets, assignment principals, membership and effective access. Record `STRICT_IDENTITY_CENTER_ASSIGNMENTS` and optional workload administrator settings.

### Security operations

- Identify the delegated account, home Region, selected workload accounts, OU and enabled central features.
- Record Security Hub CSPM aggregation, policy IDs, association targets and status. Record GuardDuty detector, member enrollment and protection plans.
- For Security Hub V2, distinguish administrator enablement from policy management. When enabled, record policy ID, direct attachment and effective member policies. Identify any separate account or state reviews.

### Workload bootstrap

- Record `EXPECTED_WORKLOAD_STATE` from the validator log, caller, migration verification, state and lock encryption, version and lock release. Include `REQUIRE_STATE_STACK_REMOTE`.
- Capture repository names and IDs, role ARNs, exact subjects, policy versions and strictness settings. For Image Publisher, record required or optional status, allowed branches and ECR scope.
- Record `STRICT_WORKLOAD_CMK_POLICY_CHECKS`. For `deployed`, compare both policies with both current workload keys. For `destroyed`, attach [strict verification](../../scripts/validation/README.md#verify-a-destroyed-foundation) of the unchanged state version, absence of managed resources and workload key outputs, removed grants and retained backend access.

### Workload baseline

- Record effective profile, AZs, CIDRs, egress, endpoint inventory, database configuration and lifecycle protections.
- Compare local Config, Inspector, patch status, logging, encryption, alert routes and confirmed delivery with the approved settings.
- Identify foundation services, separately approved application service ARNs and jobs. Record scaling bounds, observed capacity, alarm states, skipped health checks, GuardDuty enrollment and observed agent coverage. Keep application health evidence separate from cluster membership.
- Record effective Backup, Restore Testing and SQL settings. Use the [recovery record](#recovery-record) for the latest job or note why no job is available.
- Identify any ingress ALB, access logs, WAF mode and observed traffic behavior.

### Findings by claim

| Claim or control reference | Expected behavior | Observation and time | Evidence reference | Reviewer assessment |
| --- | --- | --- | --- | --- |
| _Scope and owner_ | _Approved setting or outcome_ | _Actual result_ | _Log, resource or event ID_ | _Decision and limits_ |

## Companion records

Attach only work actually performed. Do not initiate a live operation to fill this form. Keep separately authorized actions distinct from the exporter result.

| Record | Details to capture | Outcome and evidence |
| --- | --- | --- |
| Release | State owner, source, primary and sidecar digests, publisher, PR, saved plan, approval, applied revision and runtime health | _Reference_ |
| Job execution | Schedule or invocation, revision, task ARN, exit code, logs and application result | _Reference_ |
| Incident exercise | Approval, original state, trigger, actual containment or rollback, snapshots, notification receipt, external disclosures and cleanup | _Reference_ |
| Convergence | Same-input plan, changes remaining, disposition and owner | _Reference_ |

### Recovery record

Use one record per restore job. A routine validator pass can include SQL or cleanup warnings. Copy each [observed status](../validation-checklist.md#restore-execution-and-cleanup-record) separately.

| Check | Observed value or decision | Evidence and limits |
| --- | --- | --- |
| Restore source | _Source RDS ARN and recovery point ARN_ | _Backup selection and Restore Testing plan ARN_ |
| Restore execution | _Job ID, `Status` and timestamps_ | _Job details and restored resource ARN_ |
| SQL validation | _`ValidationStatus` and method_ | _Validation message and SQL canary logs_ |
| Temporary resource cleanup | _`DeletionStatus` and observation time_ | _Job record and any remaining resources_ |
| Strict qualification | _`REQUIRE_RESTORE_QUALIFICATION` value and result_ | _Validator log for this job or reason skipped_ |
| Application data integrity | _Checks performed and results_ | _Application evidence and coverage gaps_ |
| Recovery time | _Measured downtime against target_ | _Start and end events_ |
| Data loss | _Measured loss against target_ | _Last verified data before and after recovery_ |
| Reviewer acceptance | _Accepted / conditional / rejected / not reviewed_ | _Reviewer, date, scope, rationale and exceptions_ |

### Production retirement record

Use the [retirement evidence guide](validation-evidence-guide.md#production-retirement-evidence) for a production-profile foundation. Record each decision and its actual outcome, including cancelled or partial work.

| Stage | Decision, approver and time | Result and evidence |
| --- | --- | --- |
| Dependent application removal, asset retention, audit-log disposition reference and key access | _Record_ | _Record_ |
| Stage 1 plan, guard, protected Apply, zero capacity and convergence | _Record_ | _Record_ |
| Durable cleanup inputs and approval, execution-time inventory, actual deletions and readiness | _Record_ | _Record_ |
| Separate final destroy plan, approval, readiness recheck and execution | _Record_ | _Record_ |
| Retained snapshots, backups, logs, keys and remaining resources | _Record_ | _Record_ |
| Account reconciliation, strict `destroyed` result or outstanding grants | _Record_ | _Record_ |

## Exceptions and remaining work

Record each warning, failed or untested claim, accepted risk and coverage gap. Include the reason for any exclusion. A later review can close a finding while preserving its original result.

| Finding and evidence | Impact | Disposition and authorization | Owner and due date | Closure evidence |
| --- | --- | --- | --- | --- |
| _Reference_ | _Affected scope_ | _Action or risk decision_ | _Name and date_ | _Reference or pending_ |

## Review decision

**Decision pending.** Record the decision, scope, conditions, unresolved risks and review date. Distinguish observations at collection time from any claim about ongoing operation. This report alone cannot establish certification, compliance or application recoverability.

| Reviewer | Name and role | Decision and conditions | Date and approval reference |
| --- | --- | --- | --- |
| Technical owner | _Name_ | _Decision_ | _Reference_ |
| Security or risk owner | _Name_ | _Decision_ | _Reference_ |
| Customer or system owner | _Name_ | _Decision_ | _Reference_ |
