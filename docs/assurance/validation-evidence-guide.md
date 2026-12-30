# Validation evidence guide

Start with the claim you need to support. Collect one package per scope and use a separate [validation report](validation-report-template.md) to record the review. The [script reference](../../scripts/validation/README.md) gives commands and inputs. The [validation checklist](../validation-checklist.md) describes what to inspect.

## Match the evidence to the claim

| Claim | Evidence to retain | Limit |
| --- | --- | --- |
| A control is configured | Reviewed revision, root, effective inputs, plan and applied outputs | Stored outputs can differ from live state. |
| A control was present | Dated validator log or live observation for the named account, Region and resources | Only the assertions that ran are covered. |
| A behavior worked | Authorized action, expected result, correlated observations, recovery and cleanup | Applies to the exercised configuration and workload. |
| A control operated over a period | Dated records across the review period, exceptions and owner review | The reviewer determines whether the records support the claim. |

Keep earlier evidence tied to its original date, revision and configuration. A later deployment, documentation change or clean plan cannot extend that result to a different system.

## Collect one package per scope

Choose the account and [initialize the required roots](../../scripts/validation/README.md#choose-the-scope). Compare STS identity with an independent account record. Set `AWS_REGION` explicitly for control-plane, security-operations and bootstrap checks. Workload baseline checks resolve the applied `primary_region`. Verify the backend Region separately.

From the repository root, prefix the command below with `./scripts/validation/`. For workload exports, replace `<env>` with `dev`, `staging` or `prod`. Each exporter **runs the checks again** and creates a new timestamped directory under `validation-results/`.

| Scope | Command | Directory | Review |
| --- | --- | --- | --- |
| Control plane | [export-control-plane.sh](../../scripts/validation/export-control-plane.sh) | `control-plane/<timestamp>/` | Management account, state, OIDC, OU placement, delegates and Identity Center assignments |
| Security operations | [export-security-operations.sh](../../scripts/validation/export-security-operations.sh) | `security-operations/security-services/<timestamp>/` | Delegated security services, policy associations and effective workload coverage |
| Workload bootstrap | [export-bootstrap.sh](../../scripts/validation/export-bootstrap.sh) `<env>` | `<env>/bootstrap/<timestamp>/` | State access, OIDC trust and key grants for the selected workload account |
| Workload baseline | [export-baseline.sh](../../scripts/validation/export-baseline.sh) `<env>` | `<env>/baseline/<timestamp>/` | The [16 foundation checks](../../scripts/validation/README.md#individual-workload-validation-scripts) for one deployed environment |

Security-operations evidence covers the security-services root. Verify its account and state roots separately if required. Application releases, recovery exercises and retirement have their own supporting records.

### GitHub evidence workflows

| Manual workflow | GitHub Environment | Inputs to verify |
| --- | --- | --- |
| [Control plane](../../.github/workflows/export-control-plane-evidence.yml) | `control-plane-plan` | Repository identity, both Identity Center JSON objects, assignment and OU checks |
| [Security operations](../../.github/workflows/export-security-operations-evidence.yml) | `security-operations-plan` | Delegated account, home Region and intended workload accounts |
| [Workload bootstrap](../../.github/workflows/export-bootstrap-evidence.yml) | `<env>-plan` | Account, state key, workload key checks and approved publisher branches |
| [Workload baseline](../../.github/workflows/export-baseline-evidence.yml) | `<env>-plan` | Deployed profile, Region and approved application service inventory |

Retain the workflow URL, run ID, attempt, commit, credential configuration and observed caller. An empty AWS profile is normal with OIDC. The exporter infers the credential-source label from the execution environment. Use STS evidence to confirm the caller.

The workflows use Plan roles, which can read state and selected secrets and modify lockfiles. Verify Apply and Image Publisher access through their own runs.

## Review the generated package

1. Check that the run, account, Region and timestamps match. An early failure can leave missing or partial files. An uploaded artifact can contain failed results.
2. Compare `summary.md` with `summary.json` and each `validate-*.log`. The JSON layouts differ by exporter. Use `overall_result`, `scripts_passed`, `scripts_failed` and `results` for script outcomes. The baseline exporter continues after child failures.
3. Read the underlying logs. `PASS` means a script exited successfully. `FAIL` requires investigation. Warnings, advisory settings and skipped branches can coexist with a pass. Record each separately. `manual_validation_remaining` is static guidance.
4. Preserve the originals. Add the deployment commit, validation commit, local changes, actual toolchain, lockfile checksums, effective inputs, approval references and image digests to the report. Identify anything unavailable.

**Example.** All 16 foundation scripts can pass with an empty foundation service map. Report the cluster inventory result and the absence of foundation task checks. An independently deployed application can still be running.

## Evidence that needs separate review

### Governance, state and roles

- Compare active account IDs and OU placement with the approved design. Check actual assignment principals, membership and Operator access. Record which central features were enabled, including CSPM associations, GuardDuty enrollment and Security Hub V2 policy inheritance where applicable.
- Record `REQUIRE_STATE_STACK_REMOTE=true` for strict control-plane and workload bootstrap evidence. The workflows default to strict remote checks. Local exports default to advisory checks. Retain [migration verification](../../scripts/bootstrap/README.md#verify-an-existing-migration) and separate [object and lock encryption evidence](../terraform-state-encryption.md#verify-an-existing-backend) for each backend.
- Record the [OIDC identity](../../scripts/validation/README.md#github-oidc-identity), subject restrictions and actual GitHub protections. If publication is required, retain [strict publisher validation](../../scripts/validation/README.md#strict-publisher-enabled-release-validation) with the approved branches.
- In `deployed` mode, compare both GitHub policies with current Lambda and Secrets Manager key outputs. Mark relaxed `STRICT_WORKLOAD_CMK_POLICY_CHECKS` results advisory. The GitHub bootstrap exporter uses `deployed`. For `destroyed`, retain the [direct or reconciliation result](../../scripts/validation/README.md#verify-a-destroyed-foundation).

### Application release evidence

Follow the [owning state](../architecture-overview.md#runtime-and-state-ownership) from approved configuration to observed behavior. Keep source commit, repository, tag, digest, task revision and deployment approval together.

| Runtime | Record separately |
| --- | --- |
| Foundation service | Publisher and release jobs, merged PR, exact saved plan, Apply result and [ECS acceptance](../../scripts/deployment/README.md#ecs-release-acceptance). Verify primary and sidecar images, health commands, scaling, task permissions and applicable target health. |
| Application service | Selected foundation references, application plan and deployed task revision, [live health, connectivity and logs](../../applications/synthetic/dev/SERVICE.md#verify-the-running-service). Foundation inventory proves membership only. |
| Standalone job | Launch or schedule, target revision, invocation result, task ARN, [container exit and application result](../../applications/synthetic/dev/README.md#check-completion-and-logs). A successful invocation can still lead to a failed task. |

Supply `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON` from independent application records. Include drained services until removal and exclude standalone jobs. For [GuardDuty Fargate coverage](../validation-checklist.md#guardduty-fargate-coverage), record enrollment, running protected tasks, injected agents and observed coverage. Application owners supply evidence for their own tasks.

For foundation services, compare fixed capacity with the configured count and autoscaled capacity with the approved bounds. At zero capacity, record skipped health checks. The runtime validator fails on an operational alarm in `ALARM` and warns on `INSUFFICIENT_DATA`. An `OK` state alone cannot demonstrate availability.

<a id="v1130-recovery-and-edge-evidence"></a>

### Recovery and edge evidence

- **Recovery.** Record Backup selection, source RDS ARN, recovery point, restore job, temporary database, SQL outcome and cleanup. A failed or aborted restore fails routine validation. Missing execution, unsuccessful SQL or unresolved cleanup can produce warnings. [Strict qualification](../../scripts/validation/README.md#backup-and-restore-qualification) requires a completed restore, successful SQL validation and cleanup. Record application integrity, failover, elapsed recovery time and data loss separately.
- **Ingress.** Retain the listener and target protocols, certificate, allowed sources, target health and recent access-log delivery. Record WAF association, mode, sampling and observed request outcomes. Count-mode observations cannot demonstrate blocking.
- **Response.** For [approved live checks](../validation-checklist.md#approved-live-checks), retain the authorization, pre-change state, trigger, observed changes, alert receipt and cleanup. Verify containment, snapshot completion, rollback approval and restored groups independently. Record any external data disclosure.

### Production retirement evidence

Use the [retirement runbook](../production-retirement.md) whenever the applied profile is `production`, including staging. Retain a companion record only for work actually authorized and performed.

1. Record application removal or confirmed absence, asset owners, audit-log disposition and preservation of required records and usable keys.
2. Retain the Stage 1 plan, guard result, approval, Apply and observed zero capacity. Capture the no-change checks and live inventory.
3. Record `delete_durable_retirement_data=true`, `confirm_audit_log_disposition=true` and the non-secret `audit_log_disposition_reference`, even for empty inventories. Capture cleanup approval, the execution-time inventory, actual ECR and Backup deletions and readiness checks.
4. Retain the distinct final destroy plan, approval, verification, execution and post-destroy observations. **Declining final Destroy cannot restore deleted data.** Verify retained snapshots, backups, logs and key access separately.
5. Record [account reconciliation](../../scripts/bootstrap/README.md#after-a-foundation-destroy), its separate approval and strict `destroyed` result, or the owner of outstanding grants. Shared Identity Center assignments and bootstrap resources remain in place.

For [development and minimal](../quickstart.md#development-and-minimal-profiles), record the applied profile, approved destroy plan, actual removals and preservation decisions. RDS skips the final snapshot and deletes automated backups.

## Retain and hand off

The evidence workflows request 30-day artifact retention. Saved Apply, Destroy and reconciliation plans have a one-day window. Preserve required originals and their access controls before expiry. Record custody, location, retention deadline and any independently calculated checksums.

Share only approved, redacted copies. Keep credentials, state, sensitive plans and customer data out of public reports. Link the [review decision](validation-report-template.md#review-decision) to the evidence period, named owners, unresolved items and any limits on reuse.
