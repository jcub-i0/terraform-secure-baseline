# Anchorplane adoption guide

Use this guide to decide whether Anchorplane fits your workload, who will operate it and what evidence you need before production. For deployment steps, follow the [quickstart](quickstart.md).

**Confirm authorization first.** The [license](../LICENSE) for this revision requires a separate written agreement signed by the copyright owner for use, modification, deployment, redistribution or consulting. Confirm the permitted scope, support arrangements and ownership of customer changes. Check the license supplied with any earlier revision separately.

## Assess the fit

Anchorplane suits teams running persistent SaaS workloads in AWS who need private compute, centralized security administration and independent application releases. The [reference architecture](architecture-overview.md#account-model) uses five accounts. The management and security-operations accounts govern separate dev, staging and prod accounts.

- **Plan for ongoing costs.** Even with no application images, the supplied foundation creates a private PostgreSQL instance, one EC2 instance per compute subnet, an ECS cluster, VPC endpoints, keys and logging resources.
- **Identify gaps early.** The foundation runs in one service Region. Cross-Region failover, automatic replacement of standalone EC2 instances and integration with an existing landing zone require separate design.
- **Assign responsibilities.** Decide who approves changes, maintains infrastructure and images, responds to incidents, restores data and pays for retained resources. Agree on customer handoff and emergency access.

For SOC 2 or ISO 27001, use the [control narratives](assurance/control-narratives.md) to identify supporting infrastructure. Assessments also require organizational controls and evidence of operation.

## Choose one owner for each resource

Follow [Principle 27](design-principles.md#27-application-agnostic-saas-hosting) and keep dependencies flowing **Bootstrap → Foundation → Application**. One operator can manage all three layers. Separate state allows independent changes. IAM, backend access, KMS permissions and approvals determine who can make them.

| Layer | What it owns |
| --- | --- |
| [Bootstrap](../bootstrap/README.md) | Account state storage and keys, GitHub access, Organizations, Identity Center assignments and central security policies in their respective roots. |
| [Workload foundation](../environments/README.md) | Network, EC2, RDS, shared ECS cluster, repositories, workload controls and any services explicitly managed here. |
| [Application](../applications/synthetic/dev/README.md) | Independently released services, jobs, schedules and their application resources. The application team owns tenant isolation, authorization, schema changes, credentials and recovery. |

### Choose a release path

Keep each resource in its current state until you approve a migration. For new workloads, choose by release and retirement needs.

- **Independent service.** Declare an explicit foundation repository and pass the selected `ecs_service_foundations` entry. The [HTTP example](../applications/synthetic/dev/SERVICE.md) owns its task security group and rules, including one rule on the shared endpoint group. Review the operator's authority over that group.
- **On-demand or scheduled job.** The foundation supplies job networking and selected `ecs_job_foundations` entries. The application owns task definitions, roles and optional [schedules](../modules/ecs_schedule/README.md), which start disabled. Check the container exit code and application result after launch. For database jobs, arrange a restricted login and verified TLS.
- **Foundation-managed service.** Use `ecs_services` when the service should follow foundation releases. A null primary digest provisions the repository without launching tasks. Review the primary image and [optional sidecars](../modules/ecs_service/README.md#multi-container-configuration), digests, task permissions, health checks, scaling and ingress. [Image publication and PR merge](ecs-runtime-design.md#application-publication-and-release-lifecycle) precede a separately approved foundation Apply.

Pass only the selected references to the application. The synthetic dev jobs and HTTP service share `applications/synthetic.tfstate`. Keep every desired workload and schedule in the application inputs. Terraform can plan to delete an omitted resource.

## Decide before the first Apply

### Accounts, state and access

The account owner handles account creation, invitations and organizational unit placement. Verify each account ID independently. Inventory existing policies, trusted services, delegates, OIDC providers and Config recorders before importing or changing resources. **The [Organizations root](../bootstrap/control_plane/organizations/README.md#review-the-plan) can replace the entire resource policy and change enabled policy types.**

- **Central coverage.** Confirm the existing Identity Center instance Region and the delegated account's GuardDuty detector. Agree on [control-plane delegation and security-operations policies](architecture-overview.md#centralized-security-governance) for each workload.
- **State.** Record the account, bucket, object key, backend Region and full state key ARN separately from the service Region. Changing `cloud_name` leaves backend settings unchanged. Restrict plan and state access, protect migration backups and [verify state and lock encryption](terraform-state-encryption.md#verify-an-existing-backend).
- **Human access.** Review [Identity Center assignments](../bootstrap/control_plane/identity_center/README.md), membership, MFA and break-glass access. The `enable_account_admin` switch adds or removes administrator assignments across all configured workloads. Match local and GitHub settings.
- **GitHub access.** The [Plan role](../modules/platform_github_iam/README.md#role-permissions) can read the account's state objects and selected secrets and modify lockfiles. Apply has `AdministratorAccess`. Configure reviewers and branch restrictions in GitHub. Keep branch-trusted image publication separate from the job that writes the release PR.

### Profile, network and budget

Choose the [profile](../baseline/README.md#inputs-and-effective-settings) by required controls. Staging defaults to `production` in Terraform. The [staging example](../environments/staging/terraform.tfvars.example) selects `development`.

| Profile | Default AZs and compute egress | Default coverage |
| --- | --- | --- |
| `development` | Two, NAT without firewall inspection | Config, Inspector and Fargate Runtime Monitoring. Scheduled Backup off. |
| `minimal` | Two, VPC endpoints only | Config recording, Inspector, Fargate Runtime Monitoring and scheduled Backup off. |
| `production` | Three, Network Firewall and NAT | Config, Inspector, Fargate Runtime Monitoring, scheduled Backup and RDS Restore Testing. |

Production enforces Multi-AZ RDS. Outside retirement, deployed production foundation services require at least two fixed tasks or an autoscaling minimum of two. For overrides, check [which inputs the workload root exposes](../environments/dev/variables.tf) and which values reach the baseline through each workflow.

- Check the [VPC range, AZ order and subnet layout](architecture-overview.md#cidr-and-availability-zone-contract) against existing networks. Changes can replace resources.
- Inventory package sources, image registries and external APIs. Endpoint-only compute has no general internet route. Arrange a reachable Ubuntu package source. Review [private endpoint coverage](../modules/vpc_endpoints/README.md) and application IAM permissions separately.
- Estimate cost per account and Region, including endpoint hours across AZs, traffic, database capacity, logging, backups and temporary restores. Compare actual dev spend with the estimate before expanding.

### Security and recovery

| Decision | What to review |
| --- | --- |
| S3 remediation | Enabling [AWS Config](../modules/security/config_baseline/README.md) enables automatic public access remediation across the account, even with the S3 rule family disabled. Review affected buckets. |
| EC2 containment | Decide whether to allow [automatic isolation](../modules/automation/README.md#ec2-isolation). All workload roots default `isolation_allowed` to `true`. The default severity policy permits only `CRITICAL` findings. Preserve the original security groups and verify snapshot completion. |
| Recovery authority | Verify the workload Operator's bus permissions and the approval record independently of the event's ticket and approver fields. [Rollback](../modules/automation/README.md#approved-rollback) sets `IsolationAllowed=true` again. |
| Notifications and external data | Assign [queue and alert owners](../modules/monitoring/README.md#notification-paths) and arrange fallback notification. [IP enrichment](../modules/automation/README.md#ip-enrichment) sends selected public IPs to AbuseIPDB from outside the VPC, even with endpoint-only compute. |
| Application traffic | The [shared ALB](../modules/application_load_balancer/README.md) terminates HTTPS and uses HTTP to targets. Decide whether this meets transport requirements. Review access logs, WAF mode and sampling. Count mode observes matches without blocking them. |
| Retention and recovery | Define acceptable downtime and data loss. [Workload log storage](../modules/storage/README.md#retention-and-deletion) has Object Lock disabled. Arrange independent preservation of required records, recovery points and usable keys before storing live data. |

## Evaluate in dev and decide on production

Deploy the foundation first, then exercise a representative workload through its chosen release path. Use the [validation checklist](validation-checklist.md#four-validation-layers) to collect separate evidence for the control plane, security operations, workload bootstrap and foundation. Obtain approval for live actions that change resources or send data externally.

- **GitHub delivery, if used.** Check Environment protections and verify Plan, Apply and Image Publisher identities separately. Protected Apply consumes the saved plan from its own run. [Reconcile workload key grants](../bootstrap/README.md#reconciliation-and-evidence) after creation or rebuild.
- **Security coverage.** Confirm Security Hub CSPM associations, GuardDuty enrollment and runtime coverage, and the effective Security Hub V2 policy. Check Config recording, Inspector status, log delivery, patch results and receipt of alerts. Record skipped checks and unresolved warnings.
- **Application behavior.** Use independently approved service ARNs for [shared-cluster validation](validation-checklist.md#shared-cluster-inventory). Exclude standalone jobs. Verify service health, job results and representative transactions separately from infrastructure checks.
- **Recovery.** Review [completed restores and cleanup](validation-checklist.md#restore-execution-and-cleanup-record). Verify application data integrity and compare recovery time and data loss with the agreed limits.

Record the deployment and validation revisions, effective settings, image digests, account, Region, approvals, evidence links and exceptions in the [validation report](assurance/validation-report-template.md). Assign each gap an owner and document the decision to proceed or defer for each target environment.

## Plan retirement before rollout

Retire dependent applications through their own state first. Disable schedules, drain tasks and services, and preserve required assets outside the deletion scope. Keep shared Identity Center assignments, bootstrap roles and backends available.

- **Any `production` profile**, including staging, follows the [production retirement runbook](production-retirement.md). Durable cleanup can delete images and recovery points before the final destroy plan exists. Final Destroy can purge logs.
- **Development and minimal** follow the [non-production procedure](quickstart.md#development-and-minimal-profiles). RDS skips the final snapshot and deletes automated backups.

After confirmed foundation destruction, [remove obsolete workload key grants](../scripts/bootstrap/README.md#after-a-foundation-destroy) if GitHub roles are enabled. If destruction was partial, establish what remains before changing access.
