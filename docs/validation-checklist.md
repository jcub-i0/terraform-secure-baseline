# Anchorplane validation checklist

Use this checklist after [deployment](quickstart.md). Start with the evidence for the layer you changed. For a full deployment, review all four layers in order. Run workload checks separately for each deployed environment.

| Task | Where to start |
| --- | --- |
| Select an account and check state | [Target and backend](#target-and-backend) |
| Run validators or collect evidence | [Four validation layers](#four-validation-layers) |
| Check access and deployment workflows | [Identity and GitHub Actions](#identity-and-github-actions) |
| Inspect a deployed foundation | [Profiles and networking](#profiles-and-networking) · [ECS and ECR](#ecs-and-ecr) · [Security and logging](#security-and-logging) |
| Investigate alerts or recovery | [Notifications and queues](#notifications-and-queues) · [Backup and recovery](#backup-and-recovery) |
| Verify behavior or close out a deployment | [Approved live checks](#approved-live-checks) · [Convergence and retirement](#convergence-and-retirement) · [Troubleshooting](#troubleshooting) |

**Choose the evidence you need.** A validator PASS covers the checks it ran. Record warnings, skipped checks and unexercised behavior separately. A service registration, an empty queue or a configured restore schedule alone cannot establish runtime behavior.

**Run only the applicable steps.** The inspection scripts read deployed resources. Backend initialization can change local metadata. Sessions, message receipt, role assumption, control interruptions, reconciliation and retirement require separate authorization. For live work, agree on the target, recovery operator, rollback, cleanup and evidence handling first.

## Target and backend

### Select one account

For routine local checks, use an [IAM Identity Center profile](quickstart.md#sign-in-with-iam-identity-center) authorized for the task. Start a fresh Bash shell at the repository root for each account and clear conflicting AWS credentials. Replace the example profile and service Region with approved values. Obtain the expected account ID independently.

Use `control-plane`, `security-operations`, `dev`, `staging` or `prod` for `ENVIRONMENT`. The profile name can differ from the target. In GitHub Actions, skip the local sign-in steps, leave `AWS_PROFILE` unset and omit named-profile arguments so the workflow uses OIDC credentials.

```bash
export AWS_PAGER=""
export ENVIRONMENT="dev"
export AWS_PROFILE="dev"
export EXPECTED_ACCOUNT_ID="<12-DIGIT-ACCOUNT-ID>"
export AWS_REGION="us-east-1"
export AWS_DEFAULT_REGION="$AWS_REGION"
export CLOUD_NAME="anchorplane"
export NAME_PREFIX="$CLOUD_NAME-$ENVIRONMENT"

aws sso login --profile "$AWS_PROFILE" || exit 1
caller=$(aws sts get-caller-identity --output json) || exit 1
jq -e --arg id "$EXPECTED_ACCOUNT_ID" 'select(.Account == $id) | {Account,Arn}' <<< "$caller" || {
  echo "Wrong AWS account" >&2
  exit 1
}
```

For direct Identity Center access, check that the assumed role in `Arn` matches the approved `AWSReservedSSO_<permission-set>_<suffix>` role. **Stop if the account or role differs from the approved target.** Change `NAME_PREFIX` only for a deployment with a different naming convention.

| Scope | Region source |
| --- | --- |
| Control plane, security operations, workload bootstrap | Explicit, nonempty `AWS_REGION` for the service |
| Workload baseline | Applied `primary_region`. An explicit `AWS_REGION` must match. Unset it to let the validator resolve it. An empty string fails. |
| Terraform state | The selected S3 backend's `region`. Verify it separately from the state root's `state_region` provisioning input and the workload Region. |

### Verify an existing backend

1. Confirm the bucket owner, backend Region, exact key, workspace and state CMK with the state owner. For the default workspace, compare the [tracked locations](terraform-state-encryption.md#verify-an-existing-backend) with the deployed configuration. Stop on an unexpected empty state, an inaccessible object or a proposed migration.
2. Follow [existing backend initialization](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) for each root you need. Supply the full state CMK ARN as `kms_key_id`. The ignored state-root `backend.tf` must match the reviewed migration template. The template alone cannot prove a migration.
3. For an already migrated state root, verify it without repeating migration. The helper reads the backend Region from the template and can initialize local Terraform metadata.

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<VERIFIED-STATE-CMK-ARN>"
env -u AWS_REGION ./scripts/bootstrap/migrate-state-stack.sh "$ENVIRONMENT" --verify-only
```

| Account | Roots and S3 keys to check within that account's bucket |
| --- | --- |
| All five | State root `bootstrap/backend.tfstate` and account root `bootstrap/account.tfstate` |
| Control plane | `bootstrap/organizations.tfstate` and `bootstrap/identity-center.tfstate` |
| Security operations | `bootstrap/security-services.tfstate` |
| Each workload | `foundation.tfstate` |
| Dev synthetic application, when initialized | `applications/synthetic.tfstate` in the dev bucket, with a [separate backend initialization](../applications/synthetic/dev/README.md#initialize-the-application-backend) and lock |

For each applicable root, require `use_lockfile = true`, distinct keys and a readable state with the expected resources. Run `terraform -chdir="<ROOT>" state pull >/dev/null` privately. Never attach raw state to evidence. Verify bucket versioning, public access blocks, the enabled customer-managed key and [object and lock encryption](terraform-state-encryption.md#verify-an-existing-backend). Check current versions for `aws:kms` and the exact account CMK. A bucket default alone is insufficient.

State readability does not demonstrate lock contention or write authority. Separate locks allow application and foundation operations to overlap. Check IAM permissions separately before claiming access isolation.

## Four validation layers

Select the matching account and initialize the required roots before each row. Use the validator for inspection **or** the exporter to run the checks and retain a report. From the repository root, prefix each command in the table with [`./scripts/validation/`](../scripts/validation/README.md).

| Order and account | Inspect | Export | Inspect the result for |
| --- | --- | --- | --- |
| 1. Control plane | `validate-control-plane.sh` | `export-control-plane.sh` | State, OIDC, Organizations, delegated administrators and Identity Center |
| 2. Security operations | `validate-security-operations.sh` | `export-security-operations.sh` | Central security policies, member coverage and effective configuration |
| 3. Workload bootstrap | `validate-bootstrap.sh "$ENVIRONMENT"` | `export-bootstrap.sh "$ENVIRONMENT"` | Migrated backend, Plan and Apply authority, workload key grants and optional publisher |
| 4. Deployed workload | `validate-baseline.sh "$ENVIRONMENT"` | `export-baseline.sh "$ENVIRONMENT"` | The [16 workload validators](../scripts/validation/README.md#individual-workload-validation-scripts), including networking, IAM, ECS, security and recovery |

### Control plane and workload bootstrap inputs

For both layers, supply the [verified GitHub repository identity](../scripts/validation/README.md#github-oidc-identity) when checking OIDC. Use numeric IDs from the approved account configuration. GitHub evidence workflows provide these values. Set strict remote-state checks for migration evidence. Direct scripts otherwise treat remote-state findings as warnings by default.

```bash
export EXPECTED_GITHUB_REPOSITORY="<OWNER>/<REPOSITORY>"
export EXPECTED_GITHUB_REPOSITORY_OWNER_ID="<NUMERIC-OWNER-ID>"
export EXPECTED_GITHUB_REPOSITORY_ID="<NUMERIC-REPOSITORY-ID>"
export REQUIRE_STATE_STACK_REMOTE=true
```

In the **control-plane** shell, also export the approved consolidated Identity Center configuration. Keep `STRICT_ACCOUNT_OU_CHECKS` and `STRICT_IDENTITY_CENTER_ASSIGNMENTS` enabled for acceptance.

```bash
export IDENTITY_CENTER_WORKLOADS='<WORKLOAD-CONFIGURATION-JSON>'
export IDENTITY_CENTER_SECOPS='<SECURITY-OPERATIONS-CONFIGURATION-JSON>'
./scripts/validation/validate-control-plane.sh
```

In the **security-operations** shell, run `./scripts/validation/validate-security-operations.sh` with that account's identity and Region. Review [central and workload ownership](#security-and-logging) together.

In each **workload** shell, select the expected state before validating bootstrap. Keep `STRICT_WORKLOAD_CMK_POLICY_CHECKS=true` for acceptance.

| Foundation state | What to do |
| --- | --- |
| Deployed or rebuilt | After [workload account reconciliation](../scripts/bootstrap/README.md#workload-account-reconciliation), run `./scripts/validation/validate-bootstrap.sh "$ENVIRONMENT"`. The default `deployed` mode requires the current Lambda and Secrets Manager CMK grants in both Plan and Apply policies. |
| Successfully destroyed | After [account cleanup](../scripts/bootstrap/README.md#after-a-foundation-destroy), set `EXPECTED_WORKLOAD_STATE=destroyed` for [strict validation](../scripts/validation/README.md#verify-a-destroyed-foundation). Require a stable state version, no managed foundation resources or workload key outputs, removal of both obsolete grants and preserved state access. |
| Partial or uncertain teardown | Stop. Check the account, backend, state version and last successful job. Missing outputs alone cannot establish successful destruction. |

The bootstrap evidence workflow uses the deployed default. Retain the strict reconciliation result or direct validator log for destroyed-mode evidence. A fresh deployment awaiting reconciliation may show missing grants. Resolve these through the account owner before claiming a strict pass.

### Deployed workload preflight

Use the [selected account shell](#select-one-account) with the expected service Region set. Repeat these checks after a deployment or account change.

```bash
case "${ENVIRONMENT:?Select a workload environment}" in
  dev|staging|prod) ;;
  *) echo "Select a workload environment" >&2; exit 1 ;;
esac
ENV_DIR="environments/$ENVIRONMENT"
caller=$(aws sts get-caller-identity --query Account --output text) || exit 1
[[ "$caller" == "${EXPECTED_ACCOUNT_ID:?Set the approved workload account ID}" ]] || exit 1
applied_region=$(terraform -chdir="$ENV_DIR" output -raw primary_region) || exit 1
[[ "$AWS_REGION" == "$applied_region" ]] || { echo "Wrong workload Region" >&2; exit 1; }
VPC_ID=$(terraform -chdir="$ENV_DIR" output -raw vpc_id) || exit 1
CENTRALIZED_LOGS_BUCKET_NAME=$(terraform -chdir="$ENV_DIR" output -raw centralized_logs_bucket_name) || exit 1
terraform -chdir="$ENV_DIR" output -json deployment_profile
terraform -chdir="$ENV_DIR" output -json effective_egress_mode
```

**For a shared ECS cluster**, supply the independently approved application service ARNs [before running the suite](#shared-cluster-inventory). Otherwise leave `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON` unset. Run the validator for inspection.

```bash
./scripts/validation/validate-baseline.sh "$ENVIRONMENT"
```

To generate an evidence package instead, run the exporter.

```bash
./scripts/validation/export-baseline.sh "$ENVIRONMENT"
```

The runner continues after child failures. Check its final exit status and all 16 results. A missing script or failed check fails the suite. Use the individual validator for a focused investigation.

### Review the evidence

Exporters write `summary.md`, `summary.json` and raw logs beneath `validation-results/`. Select the timestamp for the actual invocation.

| Layer | Package path |
| --- | --- |
| Control plane | `control-plane/<timestamp>/` |
| Security operations | `security-operations/security-services/<timestamp>/` |
| Workload bootstrap | `<env>/bootstrap/<timestamp>/` |
| Workload baseline | `<env>/baseline/<timestamp>/` |

- **PASS** — Review the raw logs, including `validate-security-workload.log` for a baseline run. Some warnings and skips never reach the summary. The static list of remaining tests does not track completion.
- **WARN or skipped** — Record the reason, affected scope and reviewer decision. Distinguish disabled features, empty inventories and pending execution.
- **FAIL or incomplete export** — Retain the failure and identify the last completed check. Never substitute a package from an earlier run.

Keep generated files unchanged and access-controlled. Use the [evidence guide](assurance/validation-evidence-guide.md) and [report template](assurance/validation-report-template.md) to record deployment and validator commits, workflow run and attempt, identity, toolchain and lockfiles, Regions, profile, digests, exceptions and acceptance. Attribute reused evidence to its original configuration and explain its relevance.

## Identity and GitHub Actions

### Organizations and Identity Center

Use the [control-plane validator](../scripts/validation/validate-control-plane.sh) in the management account. Confirm Organizations has all features enabled, the management account matches the caller and the active accounts have these parents.

| Parent | Accounts |
| --- | --- |
| `Workloads/NonProd` | `dev`, `staging` |
| `Workloads/Prod` | `prod` |
| `Security` | `security-operations` |

Check trusted access and delegated-administrator registrations for GuardDuty and Security Hub, plus the Security Hub V2 `SECURITYHUB_POLICY` prerequisite. Then compare the [Identity Center configuration](../bootstrap/control_plane/identity_center/main.tf) with the actual permission sets, groups and target accounts.

- Each workload's `SecOps-Operator-Dev`, `SecOps-Operator-Staging` or `SecOps-Operator-Prod` group should have the matching operator assignment. Check event-bus discovery and the scoped describe and event-submission permissions on that workload's SecOps bus.
- Check the `SecOps-Administrator` group and its assignment to security operations. Where `enable_account_admin` is enabled, also review the workload `AccountAdministrator-<env>` assignments.
- Inspect customer-managed permissions separately. Record end-user login and effective access only when exercised by an approved user.

For a disputed assignment, select the exact instance and permission set from the approved identity configuration.

```bash
aws sso-admin list-instances --region "$AWS_REGION"
aws sso-admin list-account-assignments --region "$AWS_REGION" \
  --instance-arn "<INSTANCE-ARN>" --permission-set-arn "<PERMISSION-SET-ARN>" \
  --account-id "<TARGET-ACCOUNT-ID>" --output table
```

### GitHub OIDC and role authority

Check each enabled role's [trust policy](../modules/platform_github_iam/README.md#oidc-trust-selection). Each Allow must bind the account's GitHub provider, `sts:AssumeRoleWithWebIdentity`, audience `sts.amazonaws.com` and the approved subject. Require the exact prefix `repo:<owner>@<owner-id>/<repo>@<repo-id>` with the applicable suffix. Reject name-only or extra repository subjects.

| Role | Subject suffix for the supplied workflows | Authority to review |
| --- | --- | --- |
| Plan | `:environment:<env>-plan` | ReadOnlyAccess plus state reads, lockfile writes and deletes, and scoped KMS and Secrets Manager permissions |
| Apply | `:environment:<env>` | AdministratorAccess, the Apply policy and protected Environment settings |
| Image Publisher | `:ref:refs/heads/<branch>` for each approved branch | Registry token access and publication/query permissions for the intended account, Region and repository prefix |

OIDC is opt-in. Apply and Image Publisher require separate enablement. The bootstrap validator inspects the publisher whenever its role output exists. For [publisher-enabled acceptance](../scripts/validation/README.md#strict-publisher-enabled-release-validation), also set `REQUIRE_BOOTSTRAP_GITHUB_IMAGE_PUBLISHER_ROLE=true`, `STRICT_GITHUB_SUBJECT_CHECKS=true` and `EXPECTED_GITHUB_IMAGE_PUBLISHER_BRANCHES` to the approved JSON array.

### Review workflow evidence

Check the exact commit, run and attempt. For a workload, verify that `<env>-plan` and `<env>` agree on account, Region and state settings. Match each role ARN to the expected account. Inspect branch restrictions and required reviewers in GitHub. Compare the actual STS caller with the intended role for **each** job. A Plan run establishes only the identity it exercised.

| Workflow | Acceptance evidence |
| --- | --- |
| Terraform Static Analysis and Docs Validation | Results for the revision under review |
| [Terraform Plan](../.github/workflows/terraform-plan.yml) | Informational plans for the selected targets. Full scope includes the three foundations, Organizations, Identity Center and security services across five accounts. |
| [Terraform Apply](../.github/workflows/terraform-apply.yml) | Its own Plan job produces the readable plan, binary, metadata and checksums before approval. The protected job verifies account, repository, SHA, run context and Terraform version, then applies that exact artifact without replanning. |
| [Reconcile Workload Account](../.github/workflows/reconcile-workload-account.yml) | `plan-only` publishes and stops. `plan-and-apply` requires a separate review, saved-plan verification and strict bootstrap validation. |
| Evidence exports | Correct Plan Environment and caller, required roots initialized, strict migration checks where applicable, and the matching artifact. A blank profile is normal with OIDC. The report's credential-source label alone cannot prove role assumption. |
| [Terraform Destroy](../.github/workflows/terraform-destroy.yml) | Check the [retirement evidence](#convergence-and-retirement) for the applied profile. |

Check `DEPLOYMENT_PROFILE` and `ISOLATION_ALLOWED` in `<env>-plan`. Workload Plan, Apply planning and [Destroy preflight](../.github/workflows/terraform-destroy.yml) require an explicit `true` or `false` for `ISOLATION_ALLOWED`. Local overrides do not transfer to Actions.

Keep the deployed value during retirement. It sets the [EC2 quarantine eligibility tag](../modules/compute/main.tf). Either value permits destruction. Production runs a normal plan before cleanup and again before creating the destroy plan. A different tag value can produce a pending change and block those checks.

## Profiles and networking

### Compare applied settings

Start with the [workload preflight](#deployed-workload-preflight). Dev defaults to `development`. Staging and prod default to `production`. Compare effective outputs with the intended overrides before using the defaults below.

| `deployment_profile` | Default `effective_egress_mode` | AWS Config | Backup scheduling | Inspector | GuardDuty Fargate Runtime Monitoring | CloudWatch retention |
| --- | --- | --- | --- | --- | --- | --- |
| `production` | `network_firewall` | Enabled | Enabled | Enabled | Enabled | 90 days |
| `development` | `nat_only` | Enabled | Disabled | Enabled | Enabled | 30 days |
| `minimal` | `vpc_endpoints_only` | Disabled | Disabled | Disabled | Disabled | 14 days |

Explicit `enable_fargate_runtime_monitoring` values override every profile. When scheduled backups are off, Terraform can omit the null schedule and retention outputs. Investigate missing required outputs instead of assuming a feature was disabled.

```bash
terraform -chdir="$ENV_DIR" output -json network_topology
terraform -chdir="$ENV_DIR" output -json lifecycle_protection
./scripts/validation/validate-networking.sh "$ENVIRONMENT"
./scripts/validation/validate-vpc-endpoints.sh "$ENVIRONMENT"
```

### VPC, routes and endpoints

Compare the [network topology](../modules/networking/README.md) with the actual VPC and selected AZs.

- Match the available VPC's ID and exact `/16`, including a custom CIDR. Check all subnet IDs, `/24` CIDRs and AZs. The defaults are three AZs in production and two otherwise.
- Require seven families per selected AZ with public IP auto-assignment off. Keep `ingress_public` for the ALB and `egress_public` for NAT separate. Check compute, data, serverless, endpoint and firewall private subnets even when the firewall service is absent.
- Verify same-AZ route targets, associations, internet gateway, firewall protection and NAT availability. A NAT gateway may enter the inventory while still `pending`. Require `available` for live use.

| Effective mode | Compute-private default route | Live expectation |
| --- | --- | --- |
| `network_firewall` | Same-AZ firewall endpoint, then NAT | Verify return routing, allowed destinations and firewall logs. |
| `nat_only` | Same-AZ NAT gateway | No workload Network Firewall. Security groups still limit access. |
| `vpc_endpoints_only` | No internet default route | No workload NAT gateway or firewall. AWS service access uses private paths. |

Use these VPC-scoped queries to investigate differences.

```bash
aws ec2 describe-vpcs --vpc-ids "$VPC_ID" \
  --query 'Vpcs[].[VpcId,CidrBlock,State]' --output table
aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'Subnets[].[SubnetId,AvailabilityZone,CidrBlock,MapPublicIpOnLaunch]' --output table
aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'RouteTables[].{Id:RouteTableId,Subnets:Associations[].SubnetId,Routes:Routes}' --output json
aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'VpcEndpoints[].{Id:VpcEndpointId,Service:ServiceName,State:State,PrivateDNS:PrivateDnsEnabled,Subnets:SubnetIds,Groups:Groups[].GroupId,Tables:RouteTableIds}' --output json
```

Match `interface_endpoint_ids` to the [16 mandatory interface services](../modules/vpc_endpoints/main.tf) and optional `bedrock-runtime` only when configured. Require private DNS, the exact endpoint-private subnets and the shared endpoint security group. Compare the approved `additional_interface_endpoint_services` input separately because live parity with applied IDs cannot detect an unapplied change.

ECR pulls need `ecr.api`, `ecr.dkr` and the S3 gateway endpoint for layers. GuardDuty uses the Terraform-owned `guardduty-data` endpoint. S3 route-table associations must equal the union of compute-private, endpoint-private and serverless-private tables.

### EC2, patching and private access

Run `validate-compute.sh` and `validate-ssm.sh` with the workload argument. Check private placement, no public IP, IMDSv2, encrypted volumes, monitoring, instance profile and the effective `IsolationAllowed` tag. Compare the intended patch baseline, associations and maintenance window. AWS default patch baselines are valid where no custom baseline is configured.

```bash
aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress,PublicIpAddress,Tags[?Key==`IsolationAllowed`].Value|[0]]' \
  --output table
aws ssm describe-instance-information \
  --query 'InstanceInformationList[].[InstanceId,PingStatus,PlatformName,AgentVersion]' --output table
```

Match the instance IDs and require `Online` for managed instances. On a fresh instance, inspect `/var/log/instance-bootstrap.log` and `/var/log/cloud-init-output.log` for successful APT refresh, distribution upgrade, package versions and reboot status. An SSM connection alone cannot show that [first-boot patching](../modules/compute/user_data/bootstrap.sh) succeeded.

**Approved interactive access only.** Start a Session Manager session against the verified private instance with `aws ssm start-session --target "<INSTANCE-ID>"`. No public IP or SSH access is required. Inside that session, set the deployed service Region and check DNS and TCP separately.

```bash
export AWS_REGION="<WORKLOAD-SERVICE-REGION>"
for service in sts ssm secretsmanager logs kms; do
  host="$service.$AWS_REGION.amazonaws.com"
  getent hosts "$host"
  timeout 3 bash -c "cat < /dev/null > /dev/tcp/$host/443" \
    && echo "OK $host:443" || echo "FAIL $host:443"
done
```

For PrivateLink evidence, match DNS answers to the exact endpoint ENI addresses and verify TLS with the service hostname from the intended workload security group. Capture source subnet, security group, endpoint and time. A TCP connection cannot establish IAM authorization, Bedrock inference or connectivity from a different task security group.

For approved firewall qualification, correlate application-layer results for the reviewed allowed and blocked destinations with firewall logs. A timeout alone is inconclusive. Keep the deployed allowlist unchanged. Apply egress expectations to the actual source. The IP-enrichment Lambda runs outside the VPC.

## ECS and ECR

### Shared-cluster inventory

Start with the [runtime design](ecs-runtime-design.md#validation-contract). The three tracked `test` entries have `image_digest = null` and `desired_count = 3`. They register repositories without deploying services. An empty foundation `ecs_services` output can coexist with running application workloads.

The validator compares **all live service ARNs** with the union of the foundation output and independently approved application service ARNs. For a shared cluster, set the JSON array in the selected workload shell before running the ECS validator, baseline suite or exporter.

```bash
export EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON='["<APPROVED-APPLICATION-SERVICE-ARN>"]'
```

Supply unique, nonempty ARNs from the application owners. Exclude foundation ARNs and standalone tasks. Missing, unexpected or overlapping services fail validation. Do not copy the live list into the expected inventory. With no application services, use `[]` or unset the variable. Keep a drained service listed until removal is confirmed.

For [GitHub baseline evidence](../.github/workflows/export-baseline-evidence.yml), set the variable only in the matching `<env>-plan` Environment. Keep it out of repository and organization scope. The workflow defaults to `[]`.

```bash
./scripts/validation/validate-ecr.sh "$ENVIRONMENT"
./scripts/validation/validate-ecs-runtime.sh "$ENVIRONMENT"
./scripts/validation/validate-iam.sh "$ENVIRONMENT"
```

| Workload | Who verifies it | Evidence |
| --- | --- | --- |
| Foundation service | Foundation operator | Applied configuration, actual rollout, task inventory, IAM, networking, logging, alarms and applicable GuardDuty checks below |
| Application service | Application owner | Shared inventory establishes membership only. [Verify the service](../applications/synthetic/dev/SERVICE.md#verify-the-running-service) against its own revision, digest, count, health, roles, connectivity, logs and instrumentation. |
| Standalone job | Application owner | [Check the task and logs](../applications/synthetic/dev/README.md#check-completion-and-logs). Require the expected revision, no ECS failures, the named application container's zero exit and expected log message. A stopped task or the agent's exit code alone is inconclusive. |
| Scheduled job | Application owner | [Inspect the schedule](../applications/synthetic/dev/README.md#inspect-a-provisioned-schedule) for activation, UTC expression, target revision, network, role and DLQ. Check Scheduler delivery and the ECS result independently. [Investigate a missed run](../applications/synthetic/dev/README.md#diagnose-a-missed-or-failed-run) before retrying. |

### Repositories and releases

Match each `ecr_repositories` entry to its live name, ARN, registry and `ecr_cmk_arn`. Require immutable tags and a single lifecycle rule expiring only untagged images older than 30 days. Preserve a tag on each digest needed for deployment or rollback. An empty map skips repository inspection.

With Inspector enabled and repositories present, confirm ECR in the effective scan types, registry `ENHANCED` scanning and `CONTINUOUS_SCAN` on each repository. The legacy `scanOnPush` flag alone cannot establish coverage.

For a [foundation service release](ecs-runtime-design.md#application-publication-and-release-lifecycle), retain the following chain.

1. `Deploy Application` resolves the tracked service's repository and platform. The publisher assumes the approved branch role and uses the ECR credential helper with a temporary push configuration and helper token caching disabled.
2. Match publication metadata to the authoritative ECR digest. Confirm the release job has no AWS credentials and the PR changes only the selected service's digest.
3. Verify review, merge, saved-plan Apply and the running revision separately. Application-owned jobs and services take their digests through application inputs.

### Foundation service acceptance

Compare `ecs_service_configuration` and the resource-backed outputs with the [runtime and IAM checks](../scripts/validation/README.md#ecs-runtime-and-iam-validation). Record skipped branches for null digests, zero counts and absent optional infrastructure.

| Check | Acceptance |
| --- | --- |
| Placement and networking | Fargate in compute-private subnets, no public IP, exact task security group and platform version. Verify endpoint and S3 paths, profile-specific HTTPS egress, and database and ALB rules only where configured. |
| Rollout | Active service, completed primary rollout, circuit breaker with rollback, steady counts, matching deployment percentages and grace period. |
| Fixed and autoscaled capacity | Fixed desired count equals Terraform. Autoscaled capacity stays within live bounds. Match target membership, CPU, memory and conditional ALB request policies, resource labels and cooldowns. |
| Production outside retirement | Fixed count or scaling minimum of at least two, AZ rebalancing `ENABLED`, minimum healthy percent 100 and maximum percent at least 200. Verify actual placement separately. |
| Task definition | Match the essential primary and every configured sidecar by name. Check pinned images, task size and architecture, storage, dependencies, mounts, ports, commands, health checks, environment hashes, secret references and logging. Keep values and credentials out of reports. |
| IAM | Require separate task and execution roles with restricted trust. Match approved managed policies on the task role and the execution policy's repository, log, secret, parameter and startup KMS scope. Check for unexpected inline policies, attachments or `iam:PassRole`. Review external policy versions and effective permissions separately. |
| Logging and alarms | Match service and Container Insights log groups, retention and key ARNs. Review Terraform-managed task-deficit and ingress unhealthy-target alarms. `ALARM` fails, `INSUFFICIENT_DATA` warns. AWS-managed target-tracking alarms have separate ownership. |
| Ingress | Match ALB placement in ingress-public subnets, listener and target membership, access-log configuration and bucket protections. Where WAF is enabled, compare association, managed groups, mode, rate rule, metrics and sampling. Verify delivered logs and actual Count/Block behavior separately. |

**Native health.** The validator compares primary and sidecar definitions and polls the running primary when configured. The default is 13 observations five seconds apart. `ECS_NATIVE_HEALTH_MAX_ATTEMPTS` accepts 1–60 and `ECS_NATIVE_HEALTH_POLL_INTERVAL_SECONDS` accepts 0–60 seconds. `UNHEALTHY` fails, unresolved health at the limit fails, and all-zero counts skip the check. Disabled checks must be absent. Record native health, ALB target health, application responses and rollback behavior independently.

### GuardDuty Fargate coverage

Require a boolean `ecs_cluster.guardduty_fargate_runtime_monitoring_enabled` and the matching Terraform and live `GuardDutyManaged` tag, even with no deployed foundation services. The override affects the shared cluster, including application services and jobs. It leaves the organization policy and EC2 agent management in place.

| Effective setting | Execution role and running foundation tasks | Coverage when checked |
| --- | --- | --- |
| Enabled | Exact regional agent repository pull scope, compatible Linux Fargate platform and exactly one running injected agent per protected task | `AUTO_MANAGED`, `HEALTHY` and no unresolved issues |
| Disabled | No agent repository grant. No agent required. | Absent or `DISABLED` |

GuardDuty injects `aws-gd-agent` or a name beginning with `aws-guardduty-agent-`. Keep it out of the Terraform container inventory. Verify the [network and notification prerequisites](ecs-runtime-design.md#guardduty-fargate-runtime-monitoring-contract) in both modes.

With no foundation services, the validator skips coverage lookup. With monitoring enabled it also skips coverage if no protected foundation tasks are running. Record the actual services and tasks inspected. Application owners check their own instrumentation even when a foundation run passes.

### Live placement and target health

Set `SERVICE_KEY` to a key in the deployed foundation's `ecs_services` output. This inspection batches task requests and stops when no running tasks are found.

```bash
SERVICE_KEY="<DEPLOYED-FOUNDATION-SERVICE-KEY>"
CLUSTER_ARN="$(terraform -chdir="environments/${ENVIRONMENT}" output -json ecs_cluster | jq -er '.arn')" || exit 1
SERVICE_NAME="$(terraform -chdir="environments/${ENVIRONMENT}" output -json ecs_services | jq -er --arg key "${SERVICE_KEY}" '.[$key].name // empty')" || exit 1
TASKS_JSON="$(aws ecs list-tasks \
  --profile "${AWS_PROFILE}" --region "${AWS_REGION}" \
  --cluster "${CLUSTER_ARN}" --service-name "${SERVICE_NAME}" \
  --desired-status RUNNING --output json)" || exit 1
TASK_LIST="$(jq -er '.taskArns | select(length > 0) | .[]' <<<"${TASKS_JSON}")" || {
  echo "No running tasks returned; no live placement evidence" >&2; exit 1;
}
mapfile -t TASK_ARNS <<<"${TASK_LIST}"
for ((i=0; i<${#TASK_ARNS[@]}; i+=100)); do
  aws ecs describe-tasks \
    --profile "${AWS_PROFILE}" --region "${AWS_REGION}" \
    --cluster "${CLUSTER_ARN}" --tasks "${TASK_ARNS[@]:i:100}" \
    --query '{Failures:failures,Tasks:tasks[].{Task:taskArn,Definition:taskDefinitionArn,AZ:availabilityZone,Status:lastStatus,Health:healthStatus,Platform:platformVersion}}' \
    --output json || exit 1
done
```

Require no API failures and the expected task count, revision and status. If three-AZ placement is required, record tasks in all three selected AZs. Subnet count alone cannot prove placement or successful replacement.

For a service with ingress, use the same key to check target health.

```bash
TARGET_GROUP_ARN="$(terraform -chdir="environments/${ENVIRONMENT}" output -json application_load_balancer | jq -er --arg key "${SERVICE_KEY}" '.target_groups[$key].arn // empty')" || exit 1
aws elbv2 describe-target-health \
  --profile "${AWS_PROFILE}" --region "${AWS_REGION}" \
  --target-group-arn "${TARGET_GROUP_ARN}" \
  --query 'TargetHealthDescriptions[].{Target:Target.Id,Port:Target.Port,State:TargetHealth.State,Reason:TargetHealth.Reason}' \
  --output table
```

Require the expected members and healthy count. The frontend uses HTTPS and target health uses HTTP. An `UNKNOWN` container status can be valid when native health is disabled. Record application transactions and database access separately.

## Security and logging

### Separate central and workload checks

| Owner | What to verify |
| --- | --- |
| Security operations | Delegated administrators, Security Hub CSPM finding aggregation and `CENTRAL` configuration, policy associations, GuardDuty detector and member enrollment, Security Hub V2 policy attachment to `Workloads` and effective workload policies |
| GuardDuty organization administrator | Compare the managed protection plans with the applied feature output. Runtime Monitoring, Fargate and EC2 agent management use `ALL` and EKS add-on management uses `NONE`. Inspect any additional feature and its subsettings for unexpected enablement. |
| Workload account | Run `validate-security-workload.sh`. For the central deployment, the three `effective_manage_*_locally` outputs for GuardDuty, Security Hub CSPM and Security Hub V2 are false. Verify the expected member and administrator relationships. |
| AWS Config | When enabled, require the named recorder running with all supported types and global resources, the delivery channel and expected rules. Disabled recording can leave the recorder and channel defined. Verify configuration freshness, evaluation and any remediation separately. |
| Inspector | Compare enabled and disabled resource states with `effective_inspector_resource_types`, including EC2, ECR, Lambda, Lambda code and code repositories. Check repository scanning separately. |

```bash
./scripts/validation/validate-security-workload.sh "$ENVIRONMENT"
./scripts/validation/validate-logging.sh "$ENVIRONMENT"
./scripts/validation/validate-kms.sh "$ENVIRONMENT"
```

### Inspect delivery and encryption

Use the exact workload trail, VPC and bucket from the reviewed deployment. Never choose the first account-wide result. The [logging architecture](architecture-overview.md#centralized-logging) identifies the destination for each source.

```bash
aws cloudtrail describe-trails --no-include-shadow-trails \
  --query 'trailList[].[TrailARN,S3BucketName,IsMultiRegionTrail,LogFileValidationEnabled]' --output table
aws cloudtrail get-trail-status --name "<REVIEWED-WORKLOAD-TRAIL-ARN>"
aws s3api get-bucket-encryption --bucket "$CENTRALIZED_LOGS_BUCKET_NAME"
aws s3api get-bucket-versioning --bucket "$CENTRALIZED_LOGS_BUCKET_NAME"
aws ec2 describe-flow-logs --filter "Name=resource-id,Values=$VPC_ID" \
  --query 'FlowLogs[].[FlowLogId,FlowLogStatus,DeliverLogsStatus,LogDestination]' --output table
```

- **CloudTrail and flow logs.** Require active multi-Region management logging, global service events and log-file validation. Check delivery to the workload bucket and CloudWatch Logs. Verify VPC Flow Logs through CloudWatch Logs and Firehose. Inspect actual recent objects or events when delivery matters.
- **Storage.** The workload logs bucket uses versioning and SSE-KMS with Object Lock disabled. The optional ALB bucket uses SSE-S3. Review `lifecycle_protection` and applied state for `force_destroy`. Normal production keeps it off, retirement preparation enables it, and development and minimal default to on. Preserve required evidence outside the workload before removal.
- **Keys and retention.** Match aliases to the actual key IDs, state, ownership, rotation and encryption settings. Check log-group retention against `effective_cloudwatch_retention_days`. The Backup vault and its CMK remain when scheduling is disabled. Inspect the state key in the backend Region separately.

## Notifications and queues

Run `validate-sns.sh`, `validate-sqs.sh`, `validate-eventbridge.sh` and `validate-lambda.sh` with the selected workload argument. Follow an event from its source to the intended destination. Record delivery evidence separately from configuration.

| Path | Expected configuration |
| --- | --- |
| SNS to SQS or email | The compliance and security notification topics use the logs CMK and have their intended queue subscriptions. Check security email destinations for `PendingConfirmation`. Verify queue source conditions and KMS permissions. |
| EventBridge to SNS | Protected notification targets use the shared `security-notifications-eventbridge-dlq`, three retries and a 3,600-second maximum event age. Check source rule ARNs in topic and DLQ policies. |
| GuardDuty ECS coverage | Healthy and unhealthy changes reach the single `guardduty-ecs-runtime-coverage-to-secops-sns` target. Check the account, Region, cluster, previous and current status, issue and timestamps in the transformed event. |
| Automation | Check default-bus rules and the workload `secops-bus`. Match the isolation, rollback and enrichment targets, function permissions, retry settings and dedicated DLQs. |
| Application schedules | The [Scheduler configuration](../modules/ecs_schedule/README.md#failure-handling) uses a dedicated encrypted queue, a 300-second event age and no automatic invocation retries. Inspect application evidence separately. |

For individual checks, substitute the exact topic ARN and function name. Review the function's role, runtime, memory, timeout, KMS and VPC settings. Require `Active` and a successful update. Keep environment variables and finding payloads out of shared reports.

```bash
aws sns list-subscriptions-by-topic --topic-arn "<WORKLOAD-TOPIC-ARN>" \
  --query 'Subscriptions[].[Protocol,SubscriptionArn]' --output table
aws events list-rules --event-bus-name "$NAME_PREFIX-secops-bus" \
  --query 'Rules[].[Name,State,EventBusName]' --output table
aws events list-targets-by-rule --event-bus-name default \
  --rule "$NAME_PREFIX-securityhub-high-critical" \
  --query 'Targets[].{Id:Id,Arn:Arn,DLQ:DeadLetterConfig.Arn,Retry:RetryPolicy}' --output json
FUNCTION_NAME="<EXACT-WORKLOAD-FUNCTION-NAME>"
aws lambda get-function-configuration \
  --region "${AWS_REGION}" --profile "${AWS_PROFILE}" \
  --function-name "${FUNCTION_NAME}" \
  --query '{Name:FunctionName,Runtime:Runtime,State:State,StateReasonCode:StateReasonCode,LastUpdateStatus:LastUpdateStatus,Role:Role,Timeout:Timeout,MemorySize:MemorySize,KMSKeyArn:KMSKeyArn}' \
  --output json
```

### Investigate a dead-letter queue

Primary queues can accumulate messages when no consumer is configured. A DLQ message signals a failure. Check the relevant visible-message alarm, queue policy, key permissions and recent delivery history. The queues retain failures for review without automatic replay.

| Queue suffix | Investigate first |
| --- | --- |
| `security-notifications-eventbridge-dlq` | Rule and target, retry policy, SNS publish permission, EventBridge send permission and KMS access |
| `security-notifications-dlq` | Primary queue redrive policy, maximum receives, consumer logs, schema, timeouts and permissions |
| `ec2-isolation-dlq`, `ec2-rollback-dlq`, `ip-enrichment-dlq` | Matching workflow, target delivery, invocation errors and function logs |

Resolve the exact DLQ in this account. The example inspects EventBridge delivery failures.

```bash
QUEUE_URL=$(aws sqs get-queue-url --queue-name "$NAME_PREFIX-security-notifications-eventbridge-dlq" \
  --query QueueUrl --output text) || exit 1
aws sqs get-queue-attributes --queue-url "$QUEUE_URL" \
  --attribute-names QueueArn KmsMasterKeyId Policy ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
  --output json
```

Verify the returned ARN before proceeding. For message age, inspect the `AWS/SQS` CloudWatch metric `ApproximateAgeOfOldestMessage` for this queue and time window. Missing samples cannot establish zero age.

**Stateful inspection requires approval.** Receiving a message changes receive state and hides it temporarily. Coordinate with consumers, confirm the intended DLQ URL and protect the body and receipt handle. Inspect at most one message.

```bash
aws sqs receive-message \
  --region "${AWS_REGION}" \
  --profile "${AWS_PROFILE}" \
  --queue-url "${QUEUE_URL}" \
  --max-number-of-messages 1 \
  --visibility-timeout 30 \
  --attribute-names All \
  --message-attribute-names All \
  --output json
```

Preserve the message while investigating. Replay, archival or deletion requires an explicit decision from the responsible operator.

## Backup and recovery

### Check the deployed backup configuration

```bash
./scripts/validation/validate-backup.sh "$ENVIRONMENT"
terraform -chdir="$ENV_DIR" output -json backup_vault_configuration
terraform -chdir="$ENV_DIR" output -json restore_testing
```

The [Backup validator](../scripts/validation/validate-backup.sh) also covers RDS resilience. Compare `effective_backup_enabled`, `backup_vault_configuration`, `rds_configuration`, `restore_testing` and `lifecycle_protection` with the deployment. Treat a missing required object as a failure.

| Configuration | Expected evidence |
| --- | --- |
| Scheduled Backup enabled | Encrypted vault, one environment plan with `daily-backups`, exact schedule and retention, one matching role/tag selection, and EC2 and RDS `Backup=true`. Review recovery points and recent job health. |
| Scheduled Backup disabled | Vault and CMK retained, no environment plan or selection, `Backup=false` on EC2 and RDS, schedule and retention null or omitted. |
| RDS instance | Correct ARN, Multi-AZ setting, DB subnet-group name, exact security groups, deletion protection, native retention, public access, encryption, Enhanced Monitoring interval and role, and Insights settings and key. |
| Restore Testing enabled | Exact plan, selection, protected DB ARN, role, schedule and windows, source vault and private restore metadata. The normal production PostgreSQL instance is Multi-AZ. The temporary restore is Single-AZ. |
| Deletion controls | Compare vault `force_destroy`, RDS final snapshot identifier, `skip_final_snapshot` and `delete_automated_backups` with applied Terraform intent. Live service APIs alone cannot verify all deletion behavior. |

Production defaults to daily Backup at 05:00 UTC with 30-day retention. Development and minimal default to off. Enabling Backup there defaults to the same schedule and seven days. Restore Testing requires Backup and defaults to Sundays at 08:00 UTC for production. Verify effective overrides and keep RDS-native automated backups separate.

### Scoped read-only RDS inspection

Compare the recorded engine, version and instance class with the specific DB instance. The validator does not compare these fields. A live minor version may have advanced since Terraform last recorded it.

```bash
RDS_CONFIG_JSON="$(terraform -chdir="environments/${ENVIRONMENT}" output -json rds_configuration)" || exit 1
jq '{engine, engine_version_actual, instance_class}' <<<"${RDS_CONFIG_JSON}"
RDS_IDENTIFIER="$(jq -er '.identifier' <<<"${RDS_CONFIG_JSON}")" || exit 1
aws rds describe-db-instances \
  --profile "${AWS_PROFILE}" --region "${AWS_REGION}" \
  --db-instance-identifier "${RDS_IDENTIFIER}" \
  --query 'DBInstances[].{Identifier:DBInstanceIdentifier,ARN:DBInstanceArn,Status:DBInstanceStatus,Engine:Engine,Version:EngineVersion,Class:DBInstanceClass,AZ:AvailabilityZone,SecondaryAZ:SecondaryAvailabilityZone,MultiAZ:MultiAZ,SubnetGroup:DBSubnetGroup.DBSubnetGroupName,SecurityGroups:VpcSecurityGroups[].VpcSecurityGroupId,DeletionProtection:DeletionProtection,BackupRetention:BackupRetentionPeriod,Public:PubliclyAccessible,Encrypted:StorageEncrypted}' \
  --output json
```

Normal production requires Multi-AZ and deletion protection. Retirement relaxes deletion protection while preserving final snapshot and automated backup intent. Check exact subnet membership, parameter settings, SQL login and approved failover evidence separately when in scope.

### Restore execution and cleanup record

A routine pass can coexist with an unfinished restore, failed SQL validation or failed cleanup. When Restore Testing is disabled the routine check skips the plan and job checks. It cannot establish the absence of every live restore plan.

| Latest job | Routine validator | Strict recovery acceptance |
| --- | --- | --- |
| Missing, pending or running | Warning | Fails |
| Restore failed or aborted | Fails | Fails |
| Restore completed | Execution succeeded | Also requires verified job identity, SQL success and cleanup |
| Validation failed or timed out, or cleanup failed | Warning | Fails |
| Validation or cleanup absent, unknown or in progress | Information or warning | Fails |

When Restore Testing is enabled, query jobs for the applied plan.

```bash
RESTORE_JSON="$(terraform -chdir="environments/${ENVIRONMENT}" output -json restore_testing)" || exit 1
RESTORE_PLAN_ARN="$(jq -er 'select(.enabled == true) | .plan.arn' <<<"${RESTORE_JSON}")" || {
  echo "No enabled Restore Testing plan in applied output" >&2; exit 1;
}
aws backup list-restore-jobs \
  --profile "${AWS_PROFILE}" --region "${AWS_REGION}" \
  --by-restore-testing-plan-arn "${RESTORE_PLAN_ARN}" \
  --query 'RestoreJobs[].{Job:RestoreJobId,Status:Status,RecoveryPoint:RecoveryPointArn,RestoredResource:CreatedResourceArn,Created:CreationDate,Completed:CompletionDate,Validation:ValidationStatus,Deletion:DeletionStatus}' \
  --output json
```

For **strict restore qualification**, first confirm both Restore Testing and [SQL restore validation](../modules/restore_validation/README.md) are enabled in the deployed foundation. Run the existing read-only check.

```bash
REQUIRE_RESTORE_QUALIFICATION=true ./scripts/validation/validate-backup.sh "$ENVIRONMENT"
```

The flag checks the latest job. It does not launch a restore or run SQL. Require `COMPLETED` execution, `SUCCESSFUL` validation and `SUCCESSFUL` deletion. The validator also checks the account, plan, source DB, distinct restored DB, recovery point, completion time and expected SQL canary message.

Retain the job ID, recovery point, restored ARN, times, SQL result and temporary-resource cleanup. Document application data checks, failover and measured recovery objectives separately. A successful synthetic query covers only that canary.

## Approved live checks

Use an authorized environment and the exact target. Capture expected and observed behavior, timestamps, correlation IDs, cleanup and reviewer acceptance. Keep destructive or privileged operations separate from inspection reports.

### EC2 isolation, rollback and IP enrichment

| Procedure | What to establish |
| --- | --- |
| [EC2 isolation](lambda_tests/ec2_isolation.md) | The rule selects active, new GuardDuty EC2 findings at HIGH or CRITICAL. The handler rechecks eligibility and defaults to CRITICAL only. Verify the actual `IsolationAllowed=true` tag, snapshot requests before quarantine, recorded original groups and isolation tags, quarantine, SNS delivery and preservation by a routine plan. Verify snapshot completion separately. |
| [EC2 rollback](lambda_tests/ec2_rollback.md) | Verify the independent approval and ticket. Confirm the authorized SecOps Operator's `custom.rollback` event on the workload bus, restoration of the original security groups by Lambda and SNS delivery. Caller-supplied approval fields alone cannot prove approval. |
| [IP enrichment](lambda_tests/ip_enrichment.md) | The broader HIGH/CRITICAL Security Hub rule routes to enrichment and SecOps. Check selected public IPv4/IPv6 addresses, approved AbuseIPDB lookup, notification and optional finding writeback. Protect API keys and finding data. |

The reusable baseline defaults `isolation_allowed` to false. All three supplied workload roots default it to true. A false live tag prevents isolation. Verify the deployed tag and configured severities before interpreting an event.

### Controlled CloudTrail test

**This interrupts logging.** Use only an approved non-production target or a separately approved production window. Have a recovery operator ready. Check the [tamper event list](../modules/security/tamper_detection/main.tf) first. It covers selected CloudTrail, GuardDuty, Security Hub, AWS Config and KMS calls. S3 preventive policies have a separate purpose.

Confirm the exact workload trail ARN, account, Region and starting status. Never select the first trail in the account.

```bash
TRAIL_NAME="<EXACT-REVIEWED-BASELINE-TRAIL-ARN>"
: "${AWS_PROFILE:?Set the approved test profile}"
: "${AWS_REGION:?Set the test service Region}"
: "${EXPECTED_ACCOUNT_ID:?Set the approved account ID}"
CALLER_ACCOUNT="$(aws sts get-caller-identity --profile "${AWS_PROFILE}" --query Account --output text)" || exit 1
[[ "${CALLER_ACCOUNT}" == "${EXPECTED_ACCOUNT_ID}" ]] || exit 1
aws cloudtrail get-trail-status \
  --name "${TRAIL_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}"
```

Proceed only with separate authorization and `IsLogging=true`. Restore logging immediately without waiting for an alert.

```bash
(
  set -euo pipefail
  restore_logging() {
    aws cloudtrail start-logging \
      --name "${TRAIL_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}"
  }
  # Best-effort recovery on ordinary shell exit; not a guarantee under SIGKILL,
  # lost connectivity, expired credentials, or an AWS service failure.
  trap restore_logging EXIT
  aws cloudtrail stop-logging \
    --name "${TRAIL_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}"
  restore_logging
  trap - EXIT
  aws cloudtrail get-trail-status \
    --name "${TRAIL_NAME}" --region "${AWS_REGION}" --profile "${AWS_PROFILE}" \
    --query 'IsLogging' --output json
)
```

Verify logging and resumed delivery. If either is uncertain, stop and escalate to the recovery operator. Record the API event, matching EventBridge target and received SNS notification separately. Delivery is asynchronous.

### Break-glass monitoring

For inspection only, review the trusted principals and MFA conditions, management-event logging, EventBridge rule and SNS target. Report actual assumption and alert delivery only if exercised.

**Approved role assumption only.** This example requires a trusted IAM user with a matching MFA device. Use the reviewed target role ARN and the caller's verified device serial. Confirm the account and trust relationship. Keep shell tracing and AWS CLI debug logging off. The CLI obtains temporary credentials even though the query displays only the assumed identity and expiration.

```bash
(
  set -euo pipefail
  BREAK_GLASS_ROLE_ARN="<EXACT-REVIEWED-BREAK-GLASS-ROLE-ARN>"
  MFA_SERIAL="<VERIFIED-MFA-DEVICE-ARN>"
  read -rs -p "MFA code: " mfa_code
  printf '\n'
  aws sts assume-role --role-arn "$BREAK_GLASS_ROLE_ARN" \
    --role-session-name "break-glass-validation-test" \
    --serial-number "$MFA_SERIAL" --token-code "$mfa_code" \
    --query '{AssumedRoleArn:AssumedRoleUser.Arn,Expiration:Credentials.Expiration}' \
    --output json
)
```

Confirm the role assumption in CloudTrail, the EventBridge match and the received break-glass alert. Exclude credentials, MFA codes and raw session material from evidence.

## Convergence and retirement

### Final convergence and qualification record

A normal no-change plan is a separate operation from validation. Use the initialized workload root, approved commit, matching provider lockfiles, tracked workload JSON and exact applied inputs. Preserve a normal result before enabling retirement mode. Protect plan output as sensitive.

```bash
# Existing, initialized workload root; restore the exact applied input context.
(
  set +e
  terraform -chdir="environments/${ENVIRONMENT}" plan -detailed-exitcode
  rc=$?
  case "${rc}" in
    0) echo "No changes" ;;
    2) echo "Changes present; review before acceptance" >&2; exit 2 ;;
    *) echo "Terraform plan failed (${rc})" >&2; exit "${rc}" ;;
  esac
)
```

Record actual placement, replacement, release behavior, custom CIDR deployment, database failover, restore and teardown outcomes only when exercised. Link prior results to their tested revision and scope. Mark any remaining behavior as unverified.

### Destroy safety check

**Retire dependent applications first for every profile.** Application owners pause launches, [disable schedules and drain jobs](../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks), [drain services](../applications/synthetic/dev/SERVICE.md#retire-the-service), preserve logs and dead-letter messages, then remove dependent resources through their own state. Verify that removal and check remaining consumers of images, secrets, data and keys before releasing the foundation.

There is no routine Identity Center cleanup approval. If a legacy or customer-managed permission set still references a workload policy, coordinate the attachment change with its owner before deleting the policy. Preserve unrelated assignments.

Use the applied `deployment_profile` to choose between [development or minimal teardown](quickstart.md#development-and-minimal-profiles) and [production retirement](production-retirement.md). Keep the account and state roots available throughout. Workload retirement excludes Organizations, centralized security and the bootstrap backends.

### Production retirement evidence

Use the [runbook's approval sequence](production-retirement.md#actual-workflow-and-approval-order) for **any** production-profile foundation, including staging. The deployment helpers run separately from the 16 normal validators.

| Decision | Evidence to review |
| --- | --- |
| Retain or dispose | Application removal, approved scope of all images and recovery points, and an independently reviewed audit-log and key disposition record. Verify archive access and match Backup and restore inputs across Apply and Destroy. |
| Prepare | Reviewed saved Apply with `production_retirement_mode=true` and account reconciliation off. Check allowed in-place changes, logging lifecycle flags, RDS final snapshot and automated backup retention, no-change convergence and actual foundation service drainage. Keep deployed digests and the production profile intact. |
| Authorize cleanup | Require `confirm=DESTROY`, `delete_durable_retirement_data=true`, `confirm_audit_log_disposition=true` and an approved `audit_log_disposition_reference` even with empty repositories and vault. Review preflight and the fresh execution inventory. Durable cleanup precedes creation of the final destroy plan. |
| Verify readiness | Check the applied lifecycle settings, final snapshot identifier, zero desired/running/pending counts for **foundation services**, exact cluster scaling targets with zero bounds, no scheduled scaling actions, empty repositories and vault, and no active Backup jobs. The check cannot establish application removal or job completion. |
| Destroy | Review the exact saved destroy plan and separate final approval, including the possible purge of logging bucket versions. Verify artifact, policy checks, repeated readiness and actual deletion. Declining this step cannot recover earlier deletions. |
| Reconcile if requested | After successful Destroy, review the separate saved account plan, approval and strict `destroyed` result. If deferred, record outstanding grants and follow [account recovery](../scripts/bootstrap/README.md#recover-an-incomplete-reconciliation). |

If a run stops partway through, identify the last successful job and actual changes before following [retirement recovery](production-retirement.md#abort--recovery). Keep retained assets, key access and remaining state ownership in the closeout record.

## Troubleshooting

| Symptom | First checks |
| --- | --- |
| Missing outputs, changed backend or wrong Region | Recheck caller, workspace, account, bucket, key, backend Region and CMK. Verify the ignored migrated backend before [initializing an existing root](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend). Compare the service Region with the applied output. |
| State lock error | Identify the exact lock and active writer. A retained old lock version is normal. Never delete an active lock or force-unlock another operation. Use the [state recovery procedure](terraform-state-encryption.md#troubleshooting-and-recovery). |
| Bootstrap or OIDC failure | Check owner and repository IDs, subject, role account, policy versions, current workload grants and expected foundation state. See [bootstrap troubleshooting](../scripts/validation/README.md#troubleshooting). |
| Central policy or assignment missing | Verify the administrative account and Region, trusted access, OU placement, delegated administrator, target policy associations and Identity Center JSON. Check each layer's own logs. |
| SSM, DNS or egress failure | Verify bootstrap logs and instance profile, subnet and route associations, DNS and endpoint ENIs, security groups, S3 route tables and same-AZ firewall/NAT paths. Use the actual workload source. |
| ECS inventory or coverage mismatch | Separate foundation and application ARNs. Check the effective cluster tag, task launch time, execution-role agent grant, ECR/S3 and `guardduty-data` paths and coverage issue details. Verify the owning application's evidence separately. |
| Missing logs or events | Check the exact trail, delivery errors, destination and KMS policies. Trace rule, target, topic, subscription, queue and [DLQ](#investigate-a-dead-letter-queue). |
| Recovery result unclear | Read `validate-backup.log`. Compare plan identity, source DB, latest job, validation and cleanup statuses against the [strict acceptance criteria](#restore-execution-and-cleanup-record). |
| Normal availability checks fail during retirement | Verify the applied retirement mode. Use [retirement readiness](production-retirement.md#production-retirement-exit-criteria) for intentional zero capacity. Keep normal availability checks intact. |
