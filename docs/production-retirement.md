# Production Retirement

## Purpose and Supported Scope

Use this runbook to retire a foundation in `environments/dev`, `environments/staging` or `environments/prod` when its **applied** `deployment_profile` is `production`. For `development` and `minimal`, follow the [ordinary teardown procedure](quickstart.md#development-and-minimal-profiles).

**Retire dependent applications first.** The workload Apply and Destroy workflows operate on the foundation state. Application owners must remove their workloads while the shared cluster, networking, images, database and keys are still available. The account and state backends remain in place after foundation destruction. See the [state ownership boundaries](architecture-overview.md#remote-state-layout).

Use the [exit criteria](#production-retirement-exit-criteria) to record what happened in each deployment. The procedure alone provides no evidence of a successful retirement.

## Safety Model

Normal production uses `production_retirement_mode = false`. The reviewed Stage 1 Apply sets it to `true` for the selected foundation.

| Control | Normal production | Retirement preparation |
| --- | --- | --- |
| RDS deletion protection | Enabled | Disabled |
| ALB deletion protection, when present | Enabled | Disabled |
| Network Firewall delete protection, when present | Enabled | Disabled |
| ECR `force_delete` | `false` | Remains `false` |
| Foundation ECS service `force_delete` | `false` | Remains `false` |
| Backup vault `force_destroy` | `false` | Remains `false` |
| Centralized logs S3 `force_destroy` | `false` | `true` after Stage-1 Apply |
| ALB access-log S3 `force_destroy`, when logging is enabled | `false` | `true` after Stage-1 Apply |
| RDS `skip_final_snapshot` | `false` | Remains `false` |
| RDS `delete_automated_backups` | `false` | Remains `false` |
| Foundation ECS desired count in configuration | Normal configured capacity | `0` |
| Foundation ECS autoscaling bounds, when configured | Normal min/max | `0` / `0` |

Keep the production profile and existing logging configuration. Stage 1 changes the logging buckets' `force_destroy` settings. The buckets remain available until final Destroy. ECR images and AWS Backup recovery points are subject to a separate cleanup approval.

Keep each deployed foundation service's `image_digest`, ordinary `desired_count` and scaling limits intact. [Retirement mode derives zero capacity](ecs-runtime-design.md#production-availability-and-retirement) for those services. Clearing a digest can plan resource deletions that the Stage 1 guard rejects. Retirement mode leaves application-owned services, jobs and schedules unchanged.

## Actual Workflow and Approval Order

Before dispatch, verify the access controls and required reviewers on the selected `<env>-plan` and `<env>` GitHub Environments. The workflows reference these environments. Repository settings determine whether a human review is enforced.

```text
Stage 0 — outside the foundation workflows
  preserve required assets and evidence
    -> application owners drain workloads, remove them and verify removal
    -> resolve any remaining dependencies on foundation resources

Terraform Apply (production_retirement_mode=true, reconcile_workload_account=false)
  internal saved retirement plan
    -> Stage-1 plan validation
    -> workload-environment approval
    -> verify and apply exact saved plan
    -> read-only durable-data inventory

Terraform Destroy (use all Stage 2 authorization inputs)
  preflight: identity, inputs, retirement no-change plan, inventory
    -> workload-environment approval for durable cleanup
    -> inventory again and delete scoped durable data
    -> retirement-readiness validation
    -> reconfirm no change and readiness
    -> create saved workload destroy plan
    -> workload-environment approval for final destroy
    -> verify saved destroy artifact and recheck readiness
    -> apply exact saved workload destroy plan

Optional account reconciliation after successful Destroy
  review account IAM cleanup plan
    -> separate workload-environment approval, saved account Apply and validation
```

**Durable cleanup deletes data before the final destroy plan exists.** Rejecting the final plan cannot restore deleted images or recovery points.

## Stage 0 — Decide Durable Asset Disposition

### Decide what to retain

Identify retention obligations with the application, backup and security owners. Preserve required assets outside the resources being retired. The workflows do not archive or copy them. **Stop if required data or the keys needed to read it would be lost.**

| Asset | What retirement does | What to verify before approval |
| --- | --- | --- |
| ECR images | Durable cleanup deletes **every digest** in every repository listed by the foundation, including images used by independent applications. | Preserve required images and check for other consumers of each repository. |
| AWS Backup recovery points | Durable cleanup deletes **all recovery points** in the foundation's Backup vault. | Preserve required recovery points elsewhere and verify continued key access. |
| Centralized logs and optional ALB access logs | Final Terraform Destroy can permanently purge objects and versions in both buckets after Stage 1 enables `force_destroy`. The ECR/Backup helper leaves both buckets alone. | Check each bucket separately. Centralized logs use SSE-KMS and require decrypt access. ALB access logs use SSE-S3. |
| RDS final snapshot and automated backups | RDS requires a final snapshot and retains automated backups on deletion. These are separate from the AWS Backup vault. | Assign responsibility for retention and access to the encryption keys. `delete_automated_backups = false` does not provide indefinite retention. |

Record the reviewed audit-log and key disposition in a ticket or evidence record that survives retirement. For each logging bucket, identify the versions to retain, archive destination, integrity and completeness checks, and any required KMS access. For approved disposal without preservation, document the authority and rationale.

The Destroy preflight checks the acknowledgment and record reference. Reviewers must independently verify the record, archive copies and key access. The `delete_durable_retirement_data=true` authorization covers ECR and Backup cleanup **and** the potential deletion of both logging buckets during the separately approved final Destroy.

### Retire dependent applications

Work with application owners to inventory every consumer of the foundation. Include independently managed services, scheduled and on-demand jobs, and consumers of shared repositories, databases, secrets and keys. The foundation's `ecs_services` output can be empty while these workloads are running.

For each dependent application, use its own deployment and approval process. The linked steps show the synthetic dev application as an example.

1. Pause manual launches and image publication. [Disable schedules and drain running jobs](../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks). [Scale down services and verify drainage](../applications/synthetic/dev/SERVICE.md#retire-the-service).
2. Preserve required application logs and dead-letter messages before removing log groups and queues. Confirm that retained secrets and data will remain readable after foundation keys are retired.
3. Review and apply the [application removal plan](../applications/synthetic/dev/README.md#remove-the-complete-application) against the owning application state. Verify removal in that state and [check the live service inventory](../applications/synthetic/dev/SERVICE.md#verify-service-removal). Confirm no dependent jobs are running or scheduled.
4. Record the owner's verification for each application. Keep launches and publication paused. **Stop before Stage 1 if any dependency is unresolved.**

### Resolve external dependencies

There is no Identity Center cleanup job or approval in the foundation workflows. If a legacy Analyst or Engineer permission set or a customer-managed permission set still references a workload IAM policy, have its owner review and migrate or remove that attachment separately before retirement. Leave unrelated access assignments in place.

Coordinate with backup operators. Retirement mode leaves Backup and Restore Testing schedules in place. Review active jobs and preserve required recovery assets. Do not disable mandatory production backup policy to make a check pass.

## Stage 1 — Prepare Production for Retirement

### 1. Verify the configuration used for the deployment

Use the reviewed source revision and the effective configuration of the deployed foundation. Confirm the account, service Region, state bucket, backend Region, state CMK and `foundation.tfstate` key against the [deployed backend](terraform-state-encryption.md#verify-an-existing-backend). Check that the applied `deployment_profile` and `DEPLOYMENT_PROFILE` in `<env>-plan` both say `production`.

Verify `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME`, the Plan and Apply role ARNs and the other settings in the `<env>-plan` and `<env>` environments. Preserve the deployed values for `MAIN_VPC_CIDR`, `ADDITIONAL_INTERFACE_ENDPOINT_SERVICES`, `RDS_INSTANCE_CLASS`, ALB certificate and ingress settings, optional `ALB_ACCESS_LOGS_ENABLED` and `ALB_ACCESS_LOGS_RETENTION_DAYS`, and WAF settings. Local `TF_VAR_*` overrides do not carry over to Actions.

Preserve any [`RDS_ENGINE_VERSION` override](quickstart.md#postgresql-version-override) in `<env>-plan` through retirement preparation, Destroy preflight, and the final Destroy plan. For example, if the deployment requested `16`, keep `16` even when `rds_configuration.engine_version_actual` reports a specific minor release.

**Preserve the deployed recovery settings through both stages.** [Apply](../.github/workflows/terraform-apply.yml) and [Destroy](../.github/workflows/terraform-destroy.yml) read `BACKUP_ENABLED` and `RESTORE_TESTING_ENABLED` from `<env>-plan`. Each accepts `true` or `false`. Leaving a variable unset preserves its profile default. Compare the settings with the deployed `effective_backup_enabled` and `restore_testing.enabled` outputs before dispatch.

[SQL restore validation](../modules/restore_validation/README.md#packaging-and-deployment) is a separate opt-in. If the deployed `restore_validation.enabled` output is `true`, select `restore_validation_enabled=true` in both workflows. Keep the same `RESTORE_VALIDATION_SECRET_ARN` and reviewed `RDS_CA_SHA256` in `<env>-plan`. Each planning job verifies the regional CA bundle and stages the Lambda dependencies when enabled. Do not disable recovery controls to obtain a clean plan.

The workflows pin Terraform `1.17.3`. Use the committed provider lockfiles and root requirements. This procedure does not authorize provider upgrades or topology changes.

### 2. Start Terraform Apply with retirement enabled

For a production-profile staging foundation with SQL restore validation disabled, dispatch **Terraform Apply** with these inputs.

```text
environment                = staging
production_retirement_mode = true
reconcile_workload_account = false
restore_validation_enabled = false
```

Select the actual workload environment and preserve its deployed restore validation setting. Apply rejects `reconcile_workload_account = true` during retirement preparation. Optional account reconciliation belongs after successful Destroy.

The workflow creates a saved plan using `terraform-plan-artifact.sh` and runs `validate-production-retirement-plan.sh` against that same binary plan before the protected Apply job.

### 3. Review the Stage-1 plan and guard result

The [Stage 1 guard](../scripts/deployment/validate-production-retirement-plan.sh) permits only `read`, `no-op` and `update` resource actions. It checks the production profile, retirement mode, native deletion protections, ECR/ECS/Backup force-deletion flags and zero capacity in the planned foundation `ecs_service_configuration` output. It checks both logging `force_destroy` lifecycle outputs, even if the optional ALB log bucket is absent. When that bucket exists, the later readiness check verifies its applied state and live ALB logging settings.

Review the full readable plan for unrelated updates, credential or security-policy changes, individual ALB bucket-policy statements and values deferred until Apply. The guard does not validate every in-place change. Verify that RDS final-snapshot and automated-backup behavior remain intact.

To inspect a separately generated saved Stage 1 plan, run the guard from the repository root.

```bash
bash scripts/deployment/validate-production-retirement-plan.sh \
  --working-directory environments/staging \
  --plan-file /absolute/path/to/reviewed-stage1.tfplan
```

Replace `staging` with the selected workload root (`dev`, `staging` or `prod`). The guard reads the saved plan without applying it. Do not substitute a new plan after approval.

### 4. Approve and apply that exact plan

Review before approving the workload environment. The Apply job verifies artifact checksums, metadata, workflow context, and Terraform version, then applies the saved binary plan without replanning.

The retirement Apply skips normal ECS release acceptance because the foundation is draining. Its subsequent inventory job reads the ECR repositories and Backup vault without emptying them.

### 5. Establish retirement convergence

A normal plan with the same inputs and `production_retirement_mode=true` must report no changes. The Destroy workflow enforces this using `-detailed-exitcode`:

```text
0 -> no changes; retirement configuration is converged
2 -> pending changes; stop and complete/review Stage 1
other nonzero -> Terraform failure; stop
```

Before authorizing cleanup, confirm that the foundation services have drained. Terraform ignores changes to `desired_count` on existing autoscaled services, so a no-change plan alone cannot establish live capacity.

- Each service in the foundation `ecs_services` output must be `ACTIVE` with live `desiredCount`, `runningCount` and `pendingCount` all zero.
- The cluster's live ECS scalable targets must exactly match the foundation inventory. Terraform and live minimum and maximum capacities must be zero, with no scheduled scaling actions on those targets.
- Reconfirm the Stage 0 application evidence. The [readiness script](../scripts/deployment/validate-retirement-readiness.sh) checks service counts only for foundation service ARNs. It does not inventory standalone tasks or EventBridge Scheduler schedules. An empty foundation service map skips the service-count checks.

The full readiness check also requires empty repositories and an empty vault. The workflow runs it after approved cleanup. Review any other readiness failure before proceeding.

## Stage 2 — Reviewed Production Destroy

### 1. Supply explicit destroy and cleanup authorization

Use the same production-profile foundation and `restore_validation_enabled` selection as Stage 1. This example assumes SQL validation is disabled. Replace the example record ID with the approved audit-log disposition reference when dispatching **Terraform Destroy**.

```text
environment                     = staging
confirm                         = DESTROY
delete_durable_retirement_data  = true
confirm_audit_log_disposition   = true
audit_log_disposition_reference = CHG-123456
restore_validation_enabled      = false
reconcile_workload_account      = false
```

`delete_durable_retirement_data=true` is mandatory for a production-profile destroy **even when the repositories and vault are already empty**. Production also requires `confirm_audit_log_disposition=true` and a non-secret `audit_log_disposition_reference`. Use a real record ID of 4–200 characters starting with a letter or digit and containing only letters, digits and `._:/#-`. For development and minimal profiles, keep both flags false and the reference empty.

Set `reconcile_workload_account=true` only if you want a separate IAM cleanup plan after successful destruction. It defaults to `false` and grants no permission to delete durable data. Leave the Plan and Apply policies intact through all retirement checks and the final destroy-plan Apply.

The Destroy workflow evaluates retirement mode as true for production and checks that the prior retirement Apply has already converged. It does not apply Stage-1 changes on the operator's behalf.

### 2. Review the read-only preflight inventory

`terraform-destroy-preflight` uses the workload Plan environment. It validates identity/input context, **fails closed on missing audit-log disposition acknowledgment/reference**, initializes and validates Terraform, requires a no-change retirement plan, and calls the cleanup helper in `--mode plan`.

Review all listed repositories, image digests, vault recovery points and active backup jobs against the approved disposition decision. Check for images used by applications that share a foundation repository. Stop if any consumer still needs those images or if the application removal evidence is incomplete. The workflow does not check application state before deleting data.

### 3. Approve durable-data cleanup

`production-durable-cleanup` uses the selected workload Apply environment and its Apply role. Before any ECR/Backup deletions, the cleanup helper verifies the current assumed-role caller and checks the live `DenyBucketPolicyChanges` Apply-role exception and `DenyDeleteLogs` on **the centralized logs bucket and the ALB access-log bucket when present**. This also guards direct script invocations. The exception must use `ArnNotEquals`, not the obsolete `ForAnyValue:ArnNotEquals` form.

The policy check cannot guarantee effective `s3:DeleteBucketPolicy` permission, deletion order or successful deletion of every object version. IAM policies, service control policies and permissions boundaries can still deny the request. Account for this risk before approving cleanup. The saved destroy plan becomes available only after cleanup.

The cleanup job runs the following command; the helper performs its policy check before deleting durable data:

```text
cleanup-retirement-durable-data.sh
  --environment staging
  --mode apply
  --confirm DELETE-DURABLE-DATA
  --region <workload-service-region>
  --expected-account-id <workload-account-id>
  --expected-apply-role-arn <workload-apply-iam-role-arn>
```

The helper re-reads Terraform outputs, checks the production retirement posture and AWS identity, and re-inventories the scoped repositories/vault. It refuses mutation while active Backup jobs are present, deletes the inventoried image digests and recovery points, verifies emptiness, and checks again for active Backup jobs.

**Approval covers the entire cleanup scope.** The helper inventories again at execution time. An image or recovery point added after preflight can be deleted. Keep writers coordinated and retain the cleanup job's actual inventory.

The workflow then runs `validate-retirement-readiness.sh`.

### 4. Reconfirm readiness and generate the workload destroy plan

`terraform-destroy-plan` compares the recovery inputs with preflight and stops on a mismatch. Keep the settings unchanged while approvals are pending. This check runs **after** durable cleanup and cannot reverse deletions. For production, the job repeats the no-change convergence check and readiness validation before creating the saved destroy artifact.

Readiness checks include:

- Terraform's production retirement posture, including both logging lifecycle flags, and disabled force-delete controls;
- applied ALB access-log bucket/policy state and `force_destroy=true` when logging is enabled (or no leftover bucket resources when absent), plus live ALB logging attributes;
- resource-backed RDS final-snapshot/automated-backup intent;
- live RDS, ALB, and Network Firewall deletion protection, as applicable;
- availability of the selected final RDS snapshot identifier;
- zero desired, running and pending task counts for foundation-managed ECS services;
- exact cluster scalable-target membership, zero scaling bounds and no scheduled scaling actions on those targets;
- empty Terraform-owned ECR repositories and Backup vault; and
- absence of active Backup jobs.

It is read-only with respect to AWS infrastructure, but reads Terraform state and uses temporary local files. It does not perform cleanup.

For an operator check after cleanup:

```bash
AWS_PROFILE="<workload-aws-profile>" \
AWS_REGION="<workload-service-region>" \
EXPECTED_ACCOUNT_ID="<workload-account-id>" \
bash scripts/deployment/validate-retirement-readiness.sh \
  --environment staging
```

Replace `staging` with the selected workload root and supply the actual AWS profile, Region, and account ID. Use the actual service Region. A supplied Region that disagrees with Terraform's `primary_region` output is rejected.

The artifact helper creates:

```text
baseline-destroy.tfplan
baseline-destroy-plan.txt
baseline-destroy-plan-metadata.json
baseline-destroy-plan.sha256
```

Destroy-mode validation permits only delete/no-op/read resource actions and requires at least one deletion. The workflow retains this artifact for one day. Treat the binary and readable plans as sensitive; checksums do not encrypt them.

### 5. Approve and apply the workload destroy plan

When `terraform-destroy-plan` succeeds, review the saved plan and the referenced audit-log and key disposition evidence before separately approving `terraform-destroy-apply`. Confirm the intended foundation resources, including any logging buckets and keys that will be deleted. Verify that retained assets will remain accessible.

The job downloads the artifact, rechecks the live Apply-role exceptions on the centralized and applicable ALB log buckets, verifies the saved plan checksums and context, rechecks readiness and applies the exact `.tfplan` without replanning.

Do not replace the approved saved-plan step with `terraform destroy -auto-approve` or a newly generated unreviewed plan. If state or resources change and the saved plan becomes unusable, investigate and obtain a new reviewed plan; do not bypass verification.

## Artifact and Approval Boundaries

`terraform-plan-artifact.sh` handles saved-plan files, readable text, metadata, and checksums. It requires GitHub Actions context including commit, repository, run ID/attempt, ref, actor, and workflow ref. It verifies the context object supplied by its calling workflow and the Terraform CLI version. It never applies Terraform and does not itself enforce AWS identity or configure GitHub approval rules.

Do not describe the checksums as cryptographic approval signatures or immutable approval of the durable cleanup inventory. Those are different mechanisms.

## Workflow Concurrency

Workload Apply and Destroy use the shared key:

```yaml
concurrency:
  group: terraform-workload-${{ inputs.environment }}
  cancel-in-progress: false
```

Standalone `Reconcile Workload Account` uses this same group. When called from `Terraform Apply` or `Terraform Destroy`, the parent keeps the workload group while the child uses [`reconcile-workload-account-<env>`](../.github/workflows/reconcile-workload-account.yml).

Application and foundation states have independent locks. Neither the foundation lock nor the workflow group prevents application deployments, manual task launches, image publication or external changes. Coordinate those writers through final destruction.

## Post-Destroy Steps

Record application removal evidence separately from the foundation workflow runs, source commit, plan artifacts, readiness results and actual deletions. Confirm the disposition of retained snapshots, backups, audit logs and key access with their owners. A successful foundation destroy leaves the bootstrap roots and state backends in place.

If requested, review the [post-destroy account plan](../scripts/bootstrap/README.md#after-a-foundation-destroy) before its separate approval. Allow only removal of the two obsolete workload CMK grants from the Plan and Apply policies or a no-change result. Preserve state access and the bootstrap roles. Record strict `destroyed` validation separately from durable cleanup, workload destruction and retained-asset checks.

Only consider removing `bootstrap/<env>/account` for the selected workload after its roles and access are no longer required. Its state root (`bootstrap/<env>/state`) is handled last and only from independent state with retained external backups. Its bucket and CMK remain guarded by literal `prevent_destroy = true`; workload retirement does not remove these guards or supply a turnkey state teardown.

See the matching workload state procedure (for example, [prod state](../bootstrap/prod/state/README.md)) and the [state module](../modules/state/README.md) for those boundaries.

## Abort / Recovery

If Stage 1 has been applied and durable cleanup has **not started**, cancel foundation retirement through a reviewed Apply with `production_retirement_mode=false`. Verify normal deletion protections and actual foundation service capacity, especially for autoscaled services.

If cleanup started, inspect the actual deletions even when the job failed. Changing retirement mode cannot recreate deleted images or recovery points. Confirm the remaining assets and key access before attempting recovery.

Restoring the foundation does not redeploy applications removed in Stage 0. Once the foundation is ready, application owners refresh their foundation references, verify images, data and credentials, and review redeployment in their own state. Verify service health and job behavior before resuming schedules or manual launches. Recover any separately changed identity assignments through their owner.

If final destruction fails part-way, inspect the failed resource and Terraform state, preserve evidence, and generate/review a new plan for the remaining work. Do not enable force-delete flags or manually remove unrelated resources simply to turn the workflow green. Previously applied cleanup is not rolled back by a failed or rejected final destroy.

If workload destruction succeeded but reconciliation was skipped, rejected or failed, keep bootstrap available and follow [account recovery](../scripts/bootstrap/README.md#recover-an-incomplete-reconciliation). Inspect the last successful job before retrying. A failed account check does not roll back workload destruction or justify repeating durable cleanup.

## Production Retirement Exit Criteria

| Stage | Evidence to retain |
| --- | --- |
| 0 — Dependencies and retention | Application owners verified removal or confirmed no dependencies. Any legacy or customer-managed policy dependencies are resolved. Reviewers accepted the asset, audit-log and key disposition record. |
| 1 — Foundation preparation | The saved plan passed the Stage 1 guard and was approved and applied. The retirement plan now shows no changes. Logging lifecycle settings are in state, foundation services have drained, scaling bounds are zero and the read-only inventory is recorded. |
| 2 — Cleanup and destruction | Reviewers separately approved durable cleanup and final destruction. Retain the execution-time inventory, verified cleanup result, readiness results, exact saved destroy plan and successful Apply. Record retained assets and ownership of remaining state and account resources. |
| Optional account reconciliation | Record the separate account plan, approval and strict `destroyed` result, or document outstanding grants and their owner if deferred. |

## Implementation References

- [Baseline lifecycle and capacity derivation](../baseline/locals.tf)
- [Terraform Apply](../.github/workflows/terraform-apply.yml)
- [Terraform Destroy](../.github/workflows/terraform-destroy.yml)
- [Saved-plan artifact helper](../scripts/deployment/terraform-plan-artifact.sh)
- [Stage-1 plan validator](../scripts/deployment/validate-production-retirement-plan.sh)
- [Durable-data cleanup](../scripts/deployment/cleanup-retirement-durable-data.sh)
- [Read-only log-bucket policy/role guard](../scripts/deployment/validate-log-bucket-destroy-principal.sh)
- [Retirement readiness](../scripts/deployment/validate-retirement-readiness.sh)
- [Deployment script reference](../scripts/deployment/README.md)
