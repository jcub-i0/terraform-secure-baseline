# Validation scripts

Use a validator to inspect deployed infrastructure or an exporter to rerun the checks and save evidence. These commands read Terraform and AWS. They can create local files. For deployment acceptance and separately authorized live checks, follow the [validation checklist](../../docs/validation-checklist.md).

## Choose the scope

Run from the repository root. Prefix each command with `./scripts/validation/`. Substitute `dev`, `staging` or `prod` for `<env>`.

| Account and layer | Inspect | Export | Terraform roots to initialize |
| --- | --- | --- | --- |
| [Management](#control-plane-validation) | [validate-control-plane.sh](validate-control-plane.sh) | [export-control-plane.sh](export-control-plane.sh) | Control-plane state, account, Organizations and Identity Center |
| [Security operations](#security-operations-validation) | [validate-security-operations.sh](validate-security-operations.sh) | [export-security-operations.sh](export-security-operations.sh) | Security services |
| [Workload bootstrap](#workload-bootstrap-validation) | [validate-bootstrap.sh](validate-bootstrap.sh) `<env>` | [export-bootstrap.sh](export-bootstrap.sh) `<env>` | Workload state, account and foundation |
| [Deployed foundation](#workload-baseline-validation) | [validate-baseline.sh](validate-baseline.sh) `<env>` | [export-baseline.sh](export-baseline.sh) `<env>` | `environments/<env>` |

### Before running a command

1. Use Bash, Git, AWS CLI v2, `jq` and Terraform `1.17.3` with the committed lockfiles. Use a fresh shell for each account and restrict access to local reports.
2. [Select the account](../../docs/validation-checklist.md#select-one-account). Set `EXPECTED_ACCOUNT_ID` independently and verify the actual STS account and caller ARN. Use `AWS_PROFILE` for local profiles. Leave it unset with GitHub OIDC. `CLOUD_NAME` defaults to `anchorplane` and workload `NAME_PREFIX` to `<cloud-name>-<env>`.
3. [Initialize each backend](../bootstrap/README.md#initialize-an-existing-s3-backend) with the full state key ARN in the `default` workspace. For migrated state roots, [verify the active backend](../bootstrap/README.md#verify-an-existing-migration). Set `REQUIRE_STATE_STACK_REMOTE=true` for control-plane and workload bootstrap evidence. Direct runs default to advisory remote-state checks. The corresponding evidence workflows default to strict checks.
4. Set `AWS_REGION` to the **service Region** for control-plane, security-operations and workload bootstrap checks. Foundation checks use the applied `primary_region`. Either match it or unset `AWS_REGION`. An empty value fails. S3 and state KMS operations use the backend Region.

### GitHub OIDC identity

For local control-plane and workload bootstrap checks, export the [verified repository identity](../../docs/quickstart.md#github-oidc-prerequisites). Replace all three placeholders. Use the owner's ID even when someone else runs the workflow.

```bash
export EXPECTED_GITHUB_REPOSITORY="<owner>/<repo>"
export EXPECTED_GITHUB_REPOSITORY_OWNER_ID="<numeric-owner-id>"
export EXPECTED_GITHUB_REPOSITORY_ID="<numeric-repository-id>"
export REQUIRE_STATE_STACK_REMOTE=true
```

In Actions, the [resolver](lib/common.sh) uses the runner's repository and IDs. Explicit expectations must agree. The validators check the provider, web identity action, STS audience and repository subjects. Plan and Apply use `<env>-plan` and `<env>` Environments. Verify actual role assumption, GitHub reviewers and branch restrictions separately.

- Workload-only `EXPECTED_GITHUB_PLAN_SUBJECT` and `EXPECTED_GITHUB_APPLY_SUBJECT` accept exact subjects for that repository. Keep `STRICT_GITHUB_SUBJECT_CHECKS=true` for evidence.
- For deployments without OIDC, `REQUIRE_BOOTSTRAP_GITHUB_OIDC=false` skips workload role checks. `REQUIRE_CONTROL_PLANE_GITHUB_OIDC=false` tolerates incomplete role outputs. A complete control-plane role pair still requires verification. Account backends must remain readable.

## Control-plane validation

Use the management account and the [control-plane inputs](../../bootstrap/control_plane/README.md#validation). Supply the approved [Identity Center configuration](../../bootstrap/control_plane/identity_center/README.md#inputs) as raw JSON.

| Variable | Required content |
| --- | --- |
| `IDENTITY_CENTER_WORKLOADS` | Map with `dev`, `staging` and `prod`, each with a 12-digit `account_id` string and `primary_region`. |
| `IDENTITY_CENTER_SECOPS` | Object containing the security-operations `account_id` string. |

The scripts also accept `TF_VAR_identity_center_workloads` and `TF_VAR_identity_center_secops`. Keep `STRICT_ACCOUNT_OU_CHECKS=true` and `STRICT_IDENTITY_CENTER_ASSIGNMENTS=true` for acceptance.

Review account placement, delegation, state, GitHub trust, permission sets and assignments. The assignment check looks for an assignment for each reported permission set in its target account. Verify the intended group IDs, memberships, effective permissions and Operator access to the workload rollback bus separately.

## Security-operations validation

Use the delegated account and the Security Hub home Region. The [direct validator](validate-security-operations.sh) compares the caller with the applied security-services account ID. Check STS against your independent record first. The exporter also checks `EXPECTED_ACCOUNT_ID` when supplied.

Review [central security services](../../bootstrap/security_operations/security_services/README.md) against the enabled settings.

- Security Hub CSPM administrator, finding aggregator, central policies and associations.
- GuardDuty detector and organization features. Additional unmanaged features must remain disabled when checking the organization configuration.
- Security Hub V2 administrator and, when enabled, the organization policy ID, OU attachment and effective workload policies.

`WORKLOADS_OU_NAME` defaults to `Workloads` and `WORKLOAD_ACCOUNT_NAMES` to `dev staging prod`. This scope excludes the security-operations state and account roots. Check workload-local controls in the foundation account.

## Workload bootstrap validation

After a foundation deployment or rebuild, [reconcile the workload account](../bootstrap/README.md#workload-account-reconciliation) before collecting acceptance evidence. Run with the target account and [OIDC identity](#github-oidc-identity) selected.

```bash
REQUIRE_STATE_STACK_REMOTE=true STRICT_WORKLOAD_CMK_POLICY_CHECKS=true \
  ./scripts/validation/validate-bootstrap.sh dev
```

### Workload CMK policy validation

The validator checks the attached Plan and Apply policies. Plan reads state and can write and delete lockfiles. Apply can also write and delete state objects. Both need the state key. Inspect other attached policies separately for effective access.

| `EXPECTED_WORKLOAD_STATE` | Required key permissions |
| --- | --- |
| `deployed` (default) | `LambdaKmsDecrypt` and `SecretsManagerKmsDecrypt` each grant decrypt and describe access to the corresponding current foundation key. |
| `destroyed` | Both grants are absent. Only state KMS access remains in the checked policies. |

`STRICT_WORKLOAD_CMK_POLICY_CHECKS` defaults to `true`. In deployed mode, `false` permits advisory workload key findings. Required policy attachment, readability and state access still need to pass.

### Strict publisher-enabled release validation

With workload OIDC enabled, a present Image Publisher role is checked. To require the role, supply the approved branch list and run the stricter check. Replace `["main"]` if your allowlist differs.

```bash
REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true \
EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES='["main"]' \
REQUIRE_STATE_STACK_REMOTE=true STRICT_WORKLOAD_CMK_POLICY_CHECKS=true \
  ./scripts/validation/validate-bootstrap.sh dev
```

The expected list falls back to `BRANCHES_IMAGE_PUBLISHER_GITHUB`, then `["main"]`. Review exact branch subjects and ECR permissions. A trust-policy check alone cannot establish successful image publication.

### Verify a destroyed foundation

Use this after [confirmed destruction and account cleanup](../bootstrap/README.md#after-a-foundation-destroy) or to diagnose incomplete permission cleanup. Keep all three backends initialized and supply the verified account ID and repository identity.

```bash
EXPECTED_WORKLOAD_STATE=destroyed REQUIRE_STATE_STACK_REMOTE=true \
REQUIRE_BOOTSTRAP_GITHUB_OIDC=true REQUIRE_BOOTSTRAP_GITHUB_APPLY_ROLE=true \
STRICT_WORKLOAD_CMK_POLICY_CHECKS=true \
  ./scripts/validation/validate-bootstrap.sh dev
```

The foundation object must be readable, versioned, encrypted with the state key and unchanged during validation. Data sources may remain. Managed resources and both workload key outputs must be absent. Confirm `destroyed` in the summary and retain the direct or reconciliation result. The [bootstrap evidence workflow](../../.github/workflows/export-bootstrap-evidence.yml) uses `deployed` and has no mode selector.

## Workload baseline validation

Complete the [deployed workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight). For a shared cluster, supply the [application service inventory](#ecs-runtime-and-iam-validation) first. Choose inspection or export.

```bash
./scripts/validation/validate-baseline.sh dev
```

The runner continues after child failures. A missing, non-executable or failed script fails the suite. Read the final exit status and all 16 results. A successful exit can include warnings and skipped checks.

### Individual workload validation scripts

Run a single check with the same account and workload argument, for example `./scripts/validation/validate-networking.sh dev`.

| Area | Scripts | Inspect |
| --- | --- | --- |
| Environment | [validate-env.sh](validate-env.sh) | Caller, applied Region, profile, egress mode and effective service settings |
| Network | [validate-networking.sh](validate-networking.sh), [validate-vpc-endpoints.sh](validate-vpc-endpoints.sh) | Subnets, routes, egress mode, endpoint placement and access |
| Images | [validate-ecr.sh](validate-ecr.sh) | Repository inventory, encryption, tag immutability, scanning and lifecycle settings |
| Logging and security | [validate-logging.sh](validate-logging.sh), [validate-security-workload.sh](validate-security-workload.sh), [validate-kms.sh](validate-kms.sh) | Logging destinations, Config, Inspector and workload keys |
| Recovery | [validate-backup.sh](validate-backup.sh) | RDS, Backup vault, selection and restore results |
| Notifications | [validate-sns.sh](validate-sns.sh), [validate-sqs.sh](validate-sqs.sh) | Topics, subscriptions, queue encryption, policies and reported message counts |
| Response | [validate-eventbridge.sh](validate-eventbridge.sh), [validate-lambda.sh](validate-lambda.sh) | Rules, targets, failure destinations and function configuration |
| Hosts | [validate-ssm.sh](validate-ssm.sh), [validate-compute.sh](validate-compute.sh) | Systems Manager connectivity, patch configuration, EC2 placement and instance settings |
| Containers and access | [validate-ecs-runtime.sh](validate-ecs-runtime.sh), [validate-iam.sh](validate-iam.sh) | ECS inventory, task definitions, health, scaling, ingress, alarms and IAM |

Review [queue depth and delivery](../../docs/validation-checklist.md#notifications-and-queues) and [per-instance patch results](../../docs/validation-checklist.md#ec2-patching-and-private-access) separately. A reported count or maintenance window alone cannot establish successful processing.

### ECS runtime and IAM validation

The expected service inventory combines foundation service ARNs with `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON`. Supply a JSON array of unique application-owned service ARNs from reviewed application outputs. For GitHub evidence, set it only in the matching `<env>-plan` Environment.

- Include drained services until removal. Exclude foundation ARNs and standalone jobs. With no application services, unset the variable or use `[]`.
- Missing, extra or overlapping services fail validation. Inventory checks still run when the foundation service map is empty. Never populate expectations from live discovery.
- Foundation checks cover the primary container and configured sidecars, pinned images, roles, logging, networking and enabled [GuardDuty coverage](../../docs/validation-checklist.md#guardduty-fargate-coverage). Check task policy contents separately. Application owners verify their own runtime and job outcomes.

For native health checks, `ECS_NATIVE_HEALTH_MAX_ATTEMPTS` defaults to 13 and `ECS_NATIVE_HEALTH_POLL_INTERVAL_SECONDS` to 5. Zero capacity skips live health checks. The [post-Apply release check](../deployment/README.md#ecs-release-acceptance) has its own timeout and narrower scope.

### Backup and restore qualification

Routine validation fails on a failed or aborted restore job. Missing execution, unsuccessful SQL validation or incomplete cleanup can produce warnings. For a foundation with Restore Testing and SQL validation enabled, require the latest job to pass all three checks.

```bash
REQUIRE_RESTORE_QUALIFICATION=true ./scripts/validation/validate-backup.sh dev
```

Strict mode checks job identity, completed restore, successful SQL validation and successful cleanup. Retain the [recovery record](../../docs/validation-checklist.md#restore-execution-and-cleanup-record) and verify application data and recovery objectives independently.

## Exporting validation evidence

For example, `./scripts/validation/export-baseline.sh dev` reruns the 16 checks. Each exporter writes logs, `summary.json` and `summary.md` under `validation-results/` in a timestamped directory.

| GitHub workflow | Local directory under `validation-results/` |
| --- | --- |
| [Control plane](../../.github/workflows/export-control-plane-evidence.yml) | `control-plane/<timestamp>/` |
| [Security operations](../../.github/workflows/export-security-operations-evidence.yml) | `security-operations/security-services/<timestamp>/` |
| [Workload bootstrap](../../.github/workflows/export-bootstrap-evidence.yml) | `<env>/bootstrap/<timestamp>/` |
| [Workload baseline](../../.github/workflows/export-baseline-evidence.yml) | `<env>/baseline/<timestamp>/` |

The workflows attempt artifact upload even after failure and request 30-day retention. Check completeness, logs and exit status before using a report. Record the actual revision, caller, inputs, warnings and exclusions. Protect the results and [record separately approved live checks](../../docs/validation-checklist.md#approved-live-checks), including notification receipt and recovery behavior.

## Troubleshooting

| Symptom | Next check |
| --- | --- |
| Backend changed, missing outputs or Region mismatch | Verify caller, workspace, bucket, key, backend Region, state key ARN and applied service Region. [Reinitialize only the confirmed backend](../bootstrap/README.md#initialize-an-existing-s3-backend). |
| Workload key grants differ | Confirm the last Apply or Destroy result and [recover reconciliation](../bootstrap/README.md#recover-an-incomplete-reconciliation). |
| Service inventory mismatch | Compare approved application outputs with the [shared cluster](../../docs/validation-checklist.md#shared-cluster-inventory). Check for a drained service or an incomplete removal. |
| Normal checks fail during retirement | Use the [retirement checks](../deployment/README.md#production-retirement-helpers) for the applied profile. Preserve the original failure evidence. |
