# Anchorplane control narratives

Use these narratives to identify the infrastructure behind a control, the evidence to request and the decisions that remain with the operator. They describe the [reference architecture](../architecture-overview.md). Apply them only to the accounts, features and period under review.

For a review, choose the relevant [SOC 2](soc2-control-mapping.md) or [ISO 27001](iso27001-control-mapping.md) mapping. Follow the [evidence guide](validation-evidence-guide.md) and record findings in a [validation report](validation-report-template.md). A configured control can still be disabled, untested or ineffective in a specific deployment.

## Governance and access

### Account boundaries

The management account owns Organizations and IAM Identity Center assignments. Security operations administers central security services. Dev, staging and prod have separate accounts, state and workload controls.

- **Verify placement.** Compare active account IDs, management account, organizational units and delegates with the [approved topology](../../bootstrap/control_plane/organizations/README.md#organization-structure). Account creation and moves remain with the account owner.
- **Verify coverage.** Trace trusted access and delegation to [central security configuration](../../bootstrap/security_operations/security_services/README.md). Check Security Hub CSPM policy associations, GuardDuty enrollment and protection plans, and the effective Security Hub V2 policy for each intended workload. The CSPM aggregator uses `NO_REGIONS`. Verify any required coverage outside the home Region separately.

### Human access

[Identity Center](../../bootstrap/control_plane/identity_center/README.md) provides workload Operators and security-operations Administrators. The `enable_account_admin` switch adds or removes administrator assignments across all configured workloads. Review group IDs, membership, MFA, permission sets and effective access against approved duties. Customers manage workforce access and removal.

For [break-glass access](../validation-checklist.md#break-glass-monitoring), inspect trusted principals, MFA conditions and the actual role session. Correlate the CloudTrail event with alert receipt, authorization and follow-up. A configured alert cannot establish that someone responded.

### Automated changes

[GitHub OIDC](../../modules/platform_github_iam/README.md#role-permissions) binds roles to the repository's names and numeric IDs. Compare each trust policy with the actual caller and approved Environment or branch.

| Authority | What to verify |
| --- | --- |
| Plan | Broad read access, state object reads, lockfile writes and deletes, selected secret access and key grants. Treat plans as sensitive. |
| Apply | `AdministratorAccess`, protected Environment reviewers, branch restrictions and the exact saved plan produced in that Apply run. Standalone Plan is informational. |
| Image Publisher | Exact branch trust and ECR scope. The separate release job writes the pull request without AWS credentials. Verify the merged digest and deployed revision independently. |

Review [deployment evidence](../validation-checklist.md#review-workflow-evidence) for each identity exercised. An approved merge and a successful image push leave deployment and runtime acceptance outstanding.

## State and data protection

[Bootstrap](../../bootstrap/README.md#state-setup) provisions versioned S3 storage and a KMS key per account. Each root uses its own object key and native lock. Verify the caller, backend Region, default workspace, readable remote state and [encryption of both state and locks](../terraform-state-encryption.md#verify-an-existing-backend). Review older-version expiry and restrict migration backups.

**Each resource has one authoritative Terraform state.** [Separate lifecycles](../design-principles.md#27-application-agnostic-saas-hosting) let an application change without rebuilding the foundation. Roles with bucket-wide reads can still see multiple roots. Review S3 and KMS access independently of state ownership.

- **Keys and secrets.** Review [workload key policies](../../modules/security/README.md#workload-keys), grants and current resource references. Separate execution-role startup access from application task permissions. Inspect policy contents, rotation and use records.
- **Database.** [PostgreSQL](../../modules/database/README.md) uses private subnets and encrypted storage. The Secrets Manager and Performance Insights keys serve different purposes from storage encryption. Verify database grants, restricted application credentials and client TLS separately.
- **Records.** [Centralized logs](../../modules/storage/README.md#retention-and-deletion) reside in the workload account. Versioning and bucket policies limit loss, but Object Lock is disabled. Keep required records and usable decryption keys outside the retirement scope.

## Network and runtime

### Traffic boundaries

| Path | Control and evidence |
| --- | --- |
| Private compute | Inspect subnet placement, routes, security groups and public IP settings for EC2 and Fargate. Review actual [egress mode](../architecture-overview.md#controlled-egress) and allowed destinations. |
| Internet egress | Network Firewall filters HTTP hosts and TLS server names on the inspected path. NAT alone provides no domain filtering. Endpoint-only compute has no default internet route. Check package and API reachability. |
| AWS services | Verify [interface endpoints](../../modules/vpc_endpoints/README.md), DNS, endpoint security groups and S3 gateway routes. Private connectivity still requires IAM authorization. |
| Application ingress | The [shared ALB](../../modules/application_load_balancer/README.md) terminates HTTPS and forwards HTTP to private targets. Review certificates, allowed sources, access logs and optional WAF behavior. Count mode leaves requests unblocked by the counted rules. |

### Service and job ownership

The foundation can exist without images. A null primary digest registers a repository. A service scaled to zero retains its resources. Neither supplies running-task evidence.

| Runtime | Evidence owner and scope |
| --- | --- |
| [Foundation-managed service](../validation-checklist.md#foundation-service-acceptance) | Foundation operator verifies the task revision, primary and sidecar digests, roles, network, logs, health, alarms, scaling bounds and applicable target health. |
| [Application-owned service](../../applications/synthetic/dev/SERVICE.md#verify-the-running-service) | Foundation validation checks cluster membership. The application owner verifies the release, connectivity rules, running revision, role permissions, health and application behavior. |
| [On-demand or scheduled job](../../applications/synthetic/dev/README.md#check-completion-and-logs) | The application owner links the launch or schedule to the task ARN, revision, named container exit code, logs and expected result. A scheduler delivery record covers invocation only. |

[GuardDuty Fargate enrollment](../validation-checklist.md#guardduty-fargate-coverage) applies to the shared cluster. Compare organization settings, the `GuardDutyManaged` tag and execution-role access to the regional agent repository. For protected running foundation tasks, verify one injected agent per task, `AUTO_MANAGED` management, `HEALTHY` coverage and no unresolved issues. Application owners verify their own instrumentation. Automatic quarantine applies only to EC2.

## Monitoring and response

### Logging and detection

Check [fresh log delivery](../validation-checklist.md#inspect-delivery-and-encryption) and the integrity of representative records. Correlate CloudTrail, workload logs and relevant findings with resource, account, Region and time. Tamper rules cover selected API events.

Compare [profile settings](../../baseline/README.md#inputs-and-effective-settings) with live AWS Config recording, Inspector coverage and patch results. Config's [automatic S3 remediation](../../modules/security/config_baseline/README.md) can change buckets across the account even when the S3 rule family is off. Review actual changes and unresolved findings.

Trace [notifications](../../modules/monitoring/README.md#notification-paths) through EventBridge, SNS, queues and recipients. Verify receipt and escalation. Selected delivery failures reach dead-letter queues. Handled function errors and downstream subscriber failures require separate investigation. Assign queue owners and an independent fallback channel.

### Incident actions

| Action | Operating evidence |
| --- | --- |
| [EC2 isolation](../../modules/automation/README.md#ec2-isolation) | All workload roots default `isolation_allowed` to `true`. The default severity policy permits `CRITICAL` only. Preserve the finding, original security groups, live eligibility tag, completed snapshots and observed quarantine. Group replacement and tagging can succeed independently. |
| [Rollback](../../modules/automation/README.md#approved-rollback) | Verify the matching Operator's bus access and the independent approval record. The handler trusts caller-supplied ticket and approver fields. Confirm restored groups and reassess `IsolationAllowed=true` after recovery. |
| [IP enrichment](../../modules/automation/README.md#ip-enrichment) | Confirm approved third-party disclosure, lookup outcome and delivery. The Lambda sends selected public IPs to AbuseIPDB outside the VPC, including in endpoint-only environments. |

## Recovery and retirement

Production enforces Multi-AZ RDS and minimum capacity for deployed foundation services outside retirement. Verify observed placement and failover against the workload's recovery objectives. The architecture uses one service Region. Standalone EC2 instances have no Auto Scaling group.

[Scheduled Backup](../../modules/backup/README.md) and Restore Testing depend on effective settings. Native RDS automated backups have a separate lifecycle. Record restore completion, optional SQL validation, cleanup and application data checks separately. Compare measured recovery time and data loss with approved limits.

[Retire dependent applications](../production-retirement.md#retire-dependent-applications) before removing the foundation. Choose the procedure by **applied profile**. Production cleanup can delete images and recovery points before final approval. Final Destroy can purge log versions. Verify retained assets, keys and any remaining workload grants. Shared Identity Center, central governance and bootstrap resources have separate lifecycles.
