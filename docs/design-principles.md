# Anchorplane design principles

## Purpose

Anchorplane provides a shared AWS foundation on which teams can deploy, recover and retire SaaS applications independently. Teams can provision the foundation before the first application image exists and keep it running after the last application is removed.

The dependency order is **Bootstrap → Foundation → Application**. Each Terraform resource has one authoritative state owner. [Principle 27](#27-application-agnostic-saas-hosting) explains how ownership, operating responsibility and deployment permissions can differ.

See the [architecture overview](architecture-overview.md) for component relationships, the [quickstart](quickstart.md) for deployment and the [evidence guide](assurance/validation-evidence-guide.md) for how to document what a deployment has demonstrated.

## Target Client Type

Anchorplane is designed for early- to mid-stage SaaS companies and small engineering teams handling personal or other sensitive customer data in AWS. These teams need to operate and adapt their own infrastructure and explain its controls during SOC 2 or ISO 27001 assessments.

## Primary Design Goals

- Isolate environments and separate organization governance from workload administration.
- Keep workloads private by default and make external access explicit.
- Give each application a clear deployment and recovery path without transferring ownership of shared infrastructure.
- Protect state and operational evidence, including the keys needed to recover them.
- Automate narrowly defined responses and reserve recovery and destructive decisions for authorized operators.
- Make the security, availability and cost consequences of each deployment profile visible.

## Core Principles

| Principles | Focus |
| --- | --- |
| [1–5](#1-multi-account-isolation) | Account boundaries, bootstrap and access |
| [6–10](#6-private-first-infrastructure) | Network paths and deployment profiles |
| [11–17](#11-centralized-security-governance-logging-and-evidence-preservation) | Security operations, permissions and state protection |
| [18–24](#18-modular-but-opinionated) | Workload ownership, defaults, recovery and topology |
| [25–27](#25-retirement-is-a-separate-authorization-boundary) | Retirement, evidence and independent SaaS hosting |

## 1. Multi-Account Isolation

The reference deployment uses five AWS accounts. The `control-plane` and `security-operations` accounts administer shared controls. Each of `dev`, `staging` and `prod` has its own workload account, deployment roles, state bucket and state encryption key.

Account boundaries limit the impact of a compromised workload or mistaken deployment. Review cross-account trust and delegated administration separately because those permissions can affect multiple environments.

## 2. Control Plane Separation

Keep organization-wide decisions outside the lifecycle of any one workload.

| Owner | Responsibility |
| --- | --- |
| Control plane | AWS Organizations and organizational units (OUs), IAM Identity Center, trusted service access, delegated administration and Security Hub V2 policy prerequisites |
| Security operations | Centralized Security Hub CSPM configuration, GuardDuty organization settings and protection plans, and Security Hub V2 workload policy |
| Account bootstrap | Each account's state bucket, state encryption key and configured GitHub OIDC identities |
| Workload foundation | Networking, compute, shared application infrastructure, storage, logging, workload-local Config and Inspector, response automation, backup and patching |
| Application | Its own service or job resources, application-specific grants, release order and operational procedures |

Existing member accounts must already be in the intended OUs. The platform checks their placement. The three workload roots default to deferring Security Hub CSPM, GuardDuty and Security Hub V2 administration to security operations. **Configure and verify the central controls separately.** The [security services root](../bootstrap/security_operations/security_services/variables.tf) requires explicit enablement of each organization configuration or policy.

A workload teardown leaves the account, state and central administration stacks in place. Review any customer-managed dependencies before removing resources they reference.

## 3. Bootstrap Before Automation

Each account's `state` root starts with local state because its S3 bucket and customer-managed KMS key (CMK) do not yet exist. Once they exist, the [migration helper](../scripts/bootstrap/migrate-state-stack.sh) creates the Git-ignored `backend.tf` from the tracked `backend.tf.migrated.example` and migrates that root's own state.

Verify the expected AWS account, backend Region, bucket and destination key before migration. The helper backs up local state and refuses a destination it identifies as occupied. A denied or failed lookup cannot establish that a key is unused. After migration, verify that the remote object is readable, `terraform state pull` succeeds, the bucket matches `tf_state_bucket_name` and the resource addresses match the original state.

The account root can then provision the GitHub identities needed for automation. See the [bootstrap procedure](../scripts/bootstrap/README.md#state-stack-migration) and [state safeguards](#17-immutable-and-encrypted-state).

## 4. No Long-Lived CI/CD Credentials

GitHub Actions obtains temporary AWS credentials through OpenID Connect (OIDC). Bind trust to the GitHub owner and repository names and their immutable numeric IDs. Review the trust policies after any rename or transfer.

Account roots default to GitHub OIDC disabled. When enabled, the [GitHub IAM module](../modules/platform_github_iam/README.md#oidc-trust-selection) creates the Plan role. Workload operators enable Apply and Image Publisher separately.

| Role | Trust and use in the workload workflows |
| --- | --- |
| Plan | The `<env>-plan` GitHub Environment can plan and inspect the workload. |
| Apply | The protected `<env>` Environment applies a reviewed saved plan. Configure environment trust for this workflow. The module also supports branch trust when no Apply environment is set. |
| Image Publisher | Approved branches can publish and query ECR images. The job omits a GitHub Environment to preserve the branch-based subject. |

The standalone Terraform Plan workflow is informational. Terraform Apply validates the workload inputs, creates its own binary plan, readable plan, metadata and checksum, then verifies and applies that saved artifact after approval. Configure required reviewers and deployment restrictions in GitHub for the protection to take effect.

For foundation-managed services, the publisher job has `id-token: write` and `contents: read`. It uses the ECR Docker Credential Helper with temporary push configuration and token-file caching disabled. A separate job with repository write access opens the digest-selection PR without AWS credentials or OIDC access. This separates image publication from the decision to deploy it.

## 5. Human Access Through IAM Identity Center

The [control-plane root](../bootstrap/control_plane/identity_center/main.tf) assigns permissions to groups. Customers manage users, group membership, identity-provider integration and any additional investigative or engineering access.

| Persona | Scope and authority | Session |
| --- | --- | --- |
| `SecOps-Operator` | The `SecOps-Operator-Dev`, `SecOps-Operator-Staging` and `SecOps-Operator-Prod` groups are created for their respective configured workloads. Operators can discover buses and submit events to their workload's SecOps bus. | 2 hours |
| `SecOps-Administrator` | The dedicated security-operations group receives `AdministratorAccess` in that account. | 2 hours |
| `AccountAdministrator` | Optional `Dev-Administrators`, `Staging-Administrators` and `Prod-Administrators` groups receive account-wide `AdministratorAccess` in their respective configured workloads. | 1 hour |

Workload administration defaults to disabled. Setting `enable_account_admin = true` enables it for **every configured workload account**, including resources outside Anchorplane. Clearing the flag requests removal of the corresponding groups, permission sets, policy attachments and assignments. Review membership and the planned changes together.

The [break-glass role](../modules/iam/break_glass.tf) provides a separate emergency path for explicitly trusted principals using MFA. EventBridge routes role-assumption alerts to SecOps.

## 6. Private-First Infrastructure

EC2 instances and Fargate tasks use compute-private subnets without public IP addresses. RDS uses private data subnets. An internet-facing Application Load Balancer (ALB) uses separate ingress-public subnets and reaches approved targets through VPC-local routes. Its HTTPS listener terminates TLS. Target traffic and health checks use HTTP, so applications requiring end-to-end encryption must account for that boundary.

**IP enrichment is an intentional exception.** The [enrichment Lambda](../modules/automation/main.tf) runs outside the customer VPC. With a configured API key, it can send selected public IP addresses from findings to [AbuseIPDB over HTTPS](../modules/automation/lambda/ip_enrichment.py). Review this third-party disclosure even when the workload uses `vpc_endpoints_only`. The workload's NAT and firewall routes do not govern that call.

## 7. Controlled Egress

The effective `egress_mode` determines how compute-private subnets reach destinations outside the VPC. With `auto`, the [deployment profile](#8-deployment-profiles-should-provide-safe-defaults) selects the mode.

| Mode | Compute internet path | Security boundary |
| --- | --- | --- |
| `network_firewall` | Same-AZ Network Firewall endpoint → same-AZ NAT Gateway → Internet Gateway | The return path crosses the same firewall endpoint. HTTP host and TLS SNI rules filter domains without decrypting TLS. |
| `nat_only` | Same-AZ NAT Gateway → Internet Gateway | Security groups still restrict traffic. NAT supplies address translation without domain filtering. |
| `vpc_endpoints_only` | No compute default internet route, NAT Gateway or Network Firewall | Workloads rely on supported private paths. Public package repositories and third-party APIs need another access arrangement. |

Separate ingress-public and egress-public route tables keep ALB traffic off the inspected NAT return path. VPC-local and endpoint traffic follow their own routes. A route alone grants no application access.

## 8. Deployment Profiles Should Provide Safe Defaults

Profiles set defaults for a workload. The environment name identifies its account and deployment target. The shipped dev root defaults to `development`, while staging and prod default to `production`. Check the applied profile and explicit overrides when assessing a deployment.

| Profile | Egress with `auto` | AWS Config | AWS Backup | Inspector | GuardDuty Fargate Runtime Monitoring | CloudWatch retention |
| --- | --- | --- | --- | --- | --- | --- |
| `production` | `network_firewall` | Enabled | Enabled | Enabled | Enabled | 90 days |
| `development` | `nat_only` | Enabled | Disabled | Enabled | Enabled | 30 days |
| `minimal` | `vpc_endpoints_only` | Disabled | Disabled | Disabled | Disabled | 14 days |

Callers can override these defaults through the inputs their root exposes. For example, a development workload can select `network_firewall`. The `enable_fargate_runtime_monitoring` override applies to the shared ECS cluster. Security operations retains control of the organization policy and EC2 agent management.

Production RDS Multi-AZ, minimum capacity for deployable foundation services and [retirement safeguards](#25-retirement-is-a-separate-authorization-boundary) remain enforced independently of these cost choices.

## 9. Prefer Private AWS Service Access

Use VPC endpoints for supported AWS APIs so that essential operations can continue without a public internet route. For example, Fargate pulls images through the ECR API and registry Interface Endpoints and retrieves image layers through the S3 Gateway Endpoint.

The [endpoint module](../modules/vpc_endpoints/main.tf) creates 16 mandatory Interface Endpoints across all profiles, including `guardduty-data`. The optional `additional_interface_endpoint_services` input defaults to `[]` and currently accepts only `bedrock-runtime`. It reuses the endpoint subnets and security group and adds endpoint charges.

The S3 Gateway Endpoint serves compute-private, serverless-private and endpoint-private route tables. The baseline leaves endpoint policies at their service defaults. Check network reachability, security group admission and IAM authorization separately.

## 10. Endpoint Subnets Should Be Dedicated

Dedicated endpoint-private subnets reserve address space for Interface Endpoint network interfaces. They keep endpoint growth separate from compute and data capacity and give operators a predictable location for troubleshooting. Workloads reach the endpoints through VPC-local routing and security group rules. These subnets need no default internet route.

## 11. Centralized Security Governance, Logging, and Evidence Preservation

Central security administration and log storage have different scopes. The control plane delegates security administration to `security-operations`. Each workload account retains its own logs bucket, encryption keys and local response capabilities.

CloudTrail, Config, VPC Flow Logs, CloudWatch Logs, Lambda, ECS and Network Firewall supply evidence according to the enabled services. The [workload logs bucket](../modules/storage/main.tf) uses KMS encryption, versioning and restricted bucket policies. Optional ALB access logs use a [separate SSE-S3 bucket](../modules/application_load_balancer/access_logs.tf).

The workload logs bucket has a 2,555-day lifecycle policy, with Object Lock and `prevent_destroy` disabled. Normal production keeps `force_destroy = false` so Terraform cannot automatically empty a nonempty bucket. Development, minimal and approved production retirement allow forced deletion. The ALB logs bucket follows the same force-deletion rule when present.

Preserve required evidence and access to its encryption keys outside the resources scheduled for removal. Lifecycle expiration, versioning and protections on a nonempty bucket provide no immutable retention guarantee.

## 12. Detection Integrity

Monitor changes to the controls that generate and protect security evidence. The [tamper detection rule](../modules/security/tamper_detection/main.tf) matches selected CloudTrail, GuardDuty, Security Hub, KMS and Config API events. Examples include stopping a trail, disabling a key and changing a Config delivery channel.

EventBridge forwards matching events directly to the SecOps SNS topic. Review the configured event list before claiming coverage for a specific action. Bucket policies that restrict deletion or policy changes provide a separate preventive control.

## 13. Event-Driven Security Automation

Route each event to the least powerful action that meets the response need. EventBridge invokes separate Lambda functions for EC2 isolation, rollback and IP enrichment. Tamper alerts, break-glass role assumptions and changes in GuardDuty ECS coverage health go directly to SNS.

An alert about unhealthy GuardDuty coverage calls for investigation. Automatic containment applies to eligible EC2 instances only. When AWS Config is enabled, a separate [automatic remediation](../modules/security/config_baseline/remediations.tf) configures S3 Block Public Access for noncompliant buckets. Verify the resulting resource state before closing an incident.

## 14. Automated Containment, Human-Approved Recovery

The [isolation rule](../modules/automation/main.tf) selects `HIGH` or `CRITICAL` GuardDuty findings imported through Security Hub for `AwsEc2Instance` resources with workflow status `NEW` and record state `ACTIVE`. The [isolation handler](../modules/automation/lambda/ec2_isolation.py) rechecks eligibility, including the configured `ec2_auto_isolation_severities` policy, which defaults to `CRITICAL`, and the instance tag `IsolationAllowed=true`.

**Check the caller before assuming automatic isolation is disabled.** The reusable [baseline](../baseline/variables.tf) defaults `isolation_allowed` to `false`. The [dev](../environments/dev/variables.tf), [staging](../environments/staging/variables.tf) and [prod](../environments/prod/variables.tf) roots all default it to `true`. The GitHub workload planning paths require an explicit `ISOLATION_ALLOWED` value. Review that value alongside local inputs and the effective instance tag.

The handler requests snapshots of attached EBS volumes before replacing security groups with the quarantine group. Verify snapshot completion separately. Terraform [preserves the isolation changes](../modules/compute/main.tf) during routine reconciliation.

Recovery requires human review. The SecOps bus policy restricts `custom.rollback` publication to the matching Identity Center Operator roles. EventBridge invokes the rollback Lambda, whose execution role restores the security groups. The handler checks the format of the caller-supplied `approved_by`, `ticket_id` and `reason` fields. Operators must verify approval, any required separation between approver and submitter, and the recovery outcome.

## 15. Least Privilege by Workflow

Separate access according to what each workflow must do. For example, an Operator submits a rollback event while the Lambda execution role changes EC2 security groups. An ECS execution role pulls images, writes logs and obtains approved startup secrets. Application code uses the task role for its own AWS calls.

Review the broad privileges in the [GitHub IAM policies](../modules/platform_github_iam/main.tf) explicitly.

- Plan has the AWS-managed `ReadOnlyAccess` policy plus permissions to read objects throughout the account's state bucket, write and delete native lockfiles, use the state CMK and access configured workload secrets and keys.
- Apply has `AdministratorAccess` when enabled. A protected workflow controls entry to that role. Its AWS authority extends beyond the reviewed plan.
- Image Publisher has separate ECR permissions. Repository access for changing a service declaration belongs to the release job.

A successful read-only validation describes what that operation did. Inspect the role policies and trust relationships to establish what the caller could do.

## 16. Environment-Specific Permissions

Scope permissions to the intended account, Region, keys, repositories, secrets and event buses. Centralized human access still resolves to permissions in each target account.

Within dev, the foundation and synthetic application use separate state keys and locks in the same bucket under the same CMK. The current Plan policy can therefore read both states. Teams that require independent deployment authorization must also scope deployment identities, S3 and KMS permissions, and approvals. [Principle 27](#27-application-agnostic-saas-hosting) separates those decisions from resource ownership.

## 17. Immutable and Encrypted State

The integrity goal is to prevent unauthorized changes and preserve recovery options as Terraform updates state. Each remote root has its own S3 object key and native lockfile (`use_lockfile = true`). The [state module](../modules/state/main.tf) enables versioning, blocks public access and protects the bucket and CMK with `prevent_destroy`. State remains mutable and S3 Object Lock is absent.

Supply the full ARN of the account's dedicated state CMK as `kms_key_id` during backend initialization. The bucket policy requires explicit SSE-KMS with that key for **both state and lock writes**. The bucket encryption default and `encrypt = true` alone are insufficient. Existing object versions retain their original encryption until separately updated.

Choose a [version retention window](terraform-state-encryption.md#state-version-retention) for each account based on its recovery requirements. The default `noncurrent_version_retention_days = null` leaves completed versions in place. Enabling expiration affects **every key in the bucket**, including application state, former backend paths and lock history. Older noncurrent versions can become eligible immediately. The rule also cleans up expired delete markers and leaves current state and active locks intact.

Keep independent recovery copies where required. Before changing a backend, verify the account, Region, bucket, key, workspace and state lineage using the [state encryption guide](terraform-state-encryption.md).

## 18. Modular but Opinionated

Keep application-specific choices in the root that owns the application. Reusable modules enforce the security and architectural requirements common to their callers. Composition roots enforce relationships across modules and environment policy. Leave ordinary service constraints to the AWS provider.

EC2 and Fargate are independent compute options. The foundation supplies a shared ECS cluster, private subnets and ECR repositories. It exports selected references through `ecs_service_foundations` and `ecs_job_foundations` so a separate application can deploy without reading foundation state.

| Deployment pattern | Foundation owns | Application owns |
| --- | --- | --- |
| [Foundation-managed service](ecs-runtime-design.md#application-publication-and-release-lifecycle) | The `ecs_services` entry, service runtime, IAM, log group, task security group, connectivity and optional ALB routing | Image contents and release decisions |
| [Application-owned service](ecs-runtime-design.md#application-owned-long-running-services) | Shared cluster, repository, endpoints and endpoint security group | Service, task definition, roles, logs, task security group and service connectivity rules |
| [Standalone job](ecs-runtime-design.md#standalone-jobs-and-state-ownership) | Dedicated job security group, endpoint access and optional database rules | Task definition, roles, logs, on-demand launch and optional schedule |

Registering a foundation service with `image_digest = null` lets the repository exist before publication. Selecting a reviewed image digest creates the runtime. With `scaling = null`, Terraform owns `desired_count`. With scaling configured, that count sets initial capacity and Application Auto Scaling subsequently manages it within bounds.

Target tracking supports CPU, memory and, with ingress, ALB requests per target. AWS manages target-tracking alarms. Terraform manages separate operational alarms for task deficits and unhealthy targets where applicable. Each service's deployment settings control minimum healthy capacity, maximum capacity and the startup health-check grace period.

The [synthetic application](../applications/synthetic/dev/main.tf) composes `ecs_workload_iam`, `ecs_service`, `ecs_task` and `ecs_schedule`. Its [service network](../applications/synthetic/dev/service_network/README.md) owns three rules, including one ingress rule on the shared endpoint group. The application deployer needs permission to manage that rule. The foundation retains the group and its other rules.

Keep application-owned services out of the foundation's `ecs_services` map. Build and publish images outside Terraform, then select immutable digests in the owning configuration. Application owners choose task-role policies and container health commands. Verify policy contents, container health, ALB health and GuardDuty coverage independently.

The synthetic application leaves each [EventBridge schedule](../modules/ecs_schedule/README.md) disabled by default. Each schedule has a dedicated group, invocation role and encrypted dead-letter queue. The role can launch the selected task revision on the designated cluster and pass the job's execution and task roles to ECS. Check invocation, task startup and container exit separately.

## 19. Secure Defaults Over Maximum Flexibility

Use defaults for routine choices and enforce the invariants that must survive an override. For example, a production workload can choose its egress mode while its database must still use Multi-AZ. A job receives database network access only when requested. The application must separately obtain an authorized database identity.

Review defaults at the layer being deployed. A reusable module, an environment root and a workflow can supply different inputs. Inspect the resulting plan and validate the effective controls after deployment.

## 20. Cost Controls Should Be Explicit

Choose a profile based on the workload's exposure, availability and recovery needs. Review the effect of each override. Disabling a backup schedule leaves the vault in place. Registering an unreleased ECS service avoids its runtime and routing costs while the cluster, repositories and shared network remain.

Account for per-AZ networking, Interface Endpoints, firewall and NAT usage, security services, logging, backup storage and temporary restore resources. A lower-cost profile can still incur charges with no running application tasks.

## 21. Operational Recoverability

Design recovery around the failure being addressed. EC2 security group rollback restores network access. Recovering database contents requires a usable recovery point, continued key access and application-level verification.

| Recovery control | Behavior |
| --- | --- |
| RDS-native automated backups | The [PostgreSQL instance](../modules/database/main.tf) retains 14 days of automated backups independently of AWS Backup. |
| AWS Backup | Scheduling defaults on for production and off for development and minimal. The encrypted vault remains when scheduling is disabled. |
| [RDS Restore Testing](../modules/backup/README.md) | Requires effective AWS Backup. With Backup enabled, `restore_testing_enabled = null` follows the profile default, on for production and off otherwise. Any profile can explicitly opt in or out. Test restores are private and Single-AZ. |
| SQL validation | A separate opt-in worker checks configured synthetic PostgreSQL canaries with read-only credentials. Application owners verify their own recovery requirements. |

Production defaults to three Availability Zones (AZs), requires Multi-AZ for its RDS instance and enables ECS AZ rebalancing. Outside retirement, a deployable foundation service needs at least two fixed tasks or an autoscaling minimum of two. Verify actual task placement separately.

Record restore execution, application validation and cleanup as separate outcomes. A configured schedule alone cannot establish an achieved recovery time or recovery point. Cross-account and cross-Region recovery require additional design.

## 22. Audit and Assurance Readiness

Record who authorized a change, which resources it affected, what ran and what the operator verified. Preserve the artifacts and key access needed to support later review. Use the [validation evidence guide](assurance/validation-evidence-guide.md) to distinguish configuration, live observations and recovery exercises.

Anchorplane can support SOC 2 and ISO 27001 evidence collection. Customers remain responsible for access reviews, risk management, operating procedures and independent assessment.

## 23. Dependency-Safe and Deterministic First Boot

Delay EC2 creation until the required security group rules and Interface Endpoints exist. The `security_policy` module exports rule IDs to one `terraform_data` readiness resource. The Interface Endpoint IDs feed a second one. The [EC2 instance](../modules/compute/main.tf) depends on both, so Terraform creates `guardduty-data` in the dedicated endpoint subnets before eligible instances launch.

Creation order alone cannot guarantee working routes, DNS or package repositories. The [Ubuntu bootstrap](../modules/compute/user_data/bootstrap.sh) forces APT over IPv4, retries transient failures, fails on repository refresh errors, performs a distribution upgrade and records package and reboot state. User data changes replace the instance. Plan for package access in endpoints-only deployments.

## 24. One Authority for Region and Topology

The service provider uses `primary_region`. The state root uses `state_region` for the bucket and CMK. The S3 backend has its own explicit `region`. Changing one of these values does not migrate state or data.

Workload validation reads the deployed service Region and rejects a conflicting `AWS_REGION`. Administrative validation entry points require the service Region explicitly. The state migration helper checks the backend Region.

The baseline accepts a canonical IPv4 `/16` and derives seven families of `/24` subnets. It discovers eligible AZs in the provider Region and defaults to three for production and two for development and minimal. Larger AZ sets require matching explicit subnet maps. Review the effects of topology changes on existing resources and data before deployment.

## 25. Retirement Is a Separate Authorization Boundary

**Retire dependent applications before the foundation.** Disable schedules, drain jobs and services, and verify application removal while shared networks, images, databases and keys are still available. Foundation retirement controls only the ECS services in foundation state.

The [production retirement procedure](production-retirement.md) applies to `dev`, `staging` or `prod` when the **applied profile** is `production`. Record the approved disposition of audit logs and encryption keys, and preserve required evidence, images and recovery points before authorizing deletion.

1. **Prepare the foundation.** Review and approve the saved retirement plan. It sets foundation service capacity and scaling bounds to zero, relaxes native deletion protection for RDS, ALB and Network Firewall, and allows log buckets to be emptied during final destruction. ECR and ECS force deletion and Backup vault force destruction remain disabled. RDS final-snapshot and automated-backup retention settings remain in force.
2. **Authorize durable-data cleanup.** The Destroy workflow requires explicit authorization for ECR and Backup cleanup and final log deletion, confirmation of the audit-log disposition and a record reference. The cleanup helper takes a fresh inventory at execution time. Rejecting a later step cannot restore previously deleted images or recovery points.
3. **Verify readiness and approve destruction.** Confirm zero desired, running and pending tasks and zero scaling bounds. Autoscaled services ignore subsequent Terraform changes to `desired_count`, so inspect live capacity. Review the exact saved destroy plan separately. The workflow rechecks readiness before applying it.
4. **Reconcile account IAM if requested.** After a successful destroy, [account reconciliation](../scripts/bootstrap/README.md#after-a-foundation-destroy) can plan removal of obsolete workload key grants. Applying that plan requires separate approval.

The preparation guard rejects creates, deletes and replacements. Reviewers still need to inspect every in-place change. The current baseline requires no Identity Center cleanup stage. Coordinate any customer-owned or legacy policy dependencies separately. Account and state teardown also require separate decisions. Moving state leaves the bucket and key `prevent_destroy` guards in force.

## 26. Evidence Must Match the Claim

Use resource-backed outputs and compare them with observations from the intended account and Region. The deployment roots pin Terraform and provider versions and commit provider lockfiles. Record the versions actually used alongside the source commit, effective inputs, image digests, caller identity and run artifacts. See the [toolchain prerequisites](quickstart.md#prerequisites).

- A `16/16` result counts successful top-level workload validation scripts. Review warnings, skips and services that had no running tasks.
- The foundation [checks shared-cluster membership](../scripts/validation/lib/ecs-runtime/cluster.sh) against its own services and independently supplied application service ARNs. Its [GuardDuty task checks](../scripts/validation/lib/ecs-runtime/guardduty.sh) cover foundation-managed services. Application operators [verify their own deployments](../applications/synthetic/dev/SERVICE.md#verify-the-running-service), including task health, logging and agent instrumentation when enabled.
- Successful Plan authentication establishes only the Plan identity used for that run. Apply and Image Publisher use separate trust relationships.
- RDS lifecycle settings record the intended behavior at deletion. Verify that the final snapshot exists and remains usable before relying on it.

Use the [report template](assurance/validation-report-template.md) to record limitations alongside successful results. Carry earlier evidence forward only with its original scope and commit.

## 27. Application-Agnostic SaaS Hosting

### Purpose

Anchorplane shall provide a secure, modular and reusable AWS foundation capable of hosting independently developed SaaS applications.

Demonstrated application requirements shall inform platform capabilities without prescribing their infrastructure implementation. Hosting integration and customization should occur primarily through reusable baseline modules and customer-specific Terraform composition, preserving application business logic, data models, authorization semantics, migrations and operational requirements.

### Modularity and security

Optional infrastructure capabilities should be configurable through well-defined interfaces with secure defaults. Meaningful security and architectural invariants shall remain enforced independently of application preferences.

New capabilities shall address demonstrated requirements, support reasonable reuse across SaaS applications and avoid unnecessary architectural abstraction.

### Independent infrastructure lifecycles

The primary purpose of separate foundation and application Terraform states is to establish independent infrastructure lifecycles.

Foundation infrastructure shall be independently deployable without requiring application images, application state or application deployment.

Applications shall be independently deployable, maintainable, recoverable and removable without unnecessarily modifying, reconstructing or destroying their shared foundation. Routine application releases should minimize infrastructure changes.

Each Terraform-managed resource shall have exactly one authoritative state owner. Dependencies shall remain unidirectional wherever possible, following Bootstrap → Foundation → Application.

These requirements apply regardless of the number of individuals operating the infrastructure.

### Operational responsibility and authorization

Engineering responsibility, state ownership, lifecycle ownership, operational responsibility and authorization are distinct architectural and organizational concerns.

| Concept | Governing question |
| --- | --- |
| Engineering responsibility | Who designs and develops the infrastructure? |
| State ownership | Which Terraform configuration authoritatively manages each resource? |
| Lifecycle ownership | Which layer controls its creation, modification, recovery and retirement? |
| Operational responsibility | Who deploys, maintains and recovers the infrastructure? |
| Authorization | Who is permitted to perform each operation? |

The architecture shall accommodate trusted individual operators, separate engineering teams, contracted infrastructure management and complete customer handoff.

Separate Terraform states enable organizational separation of duties. Enforcing that separation additionally requires appropriately scoped permissions, deployment identities, state and encryption-key access controls, and approval processes.

Independent deployment authorization shall be introduced when justified by demonstrated requirements. The architecture shall preserve that capability without prematurely introducing delegation infrastructure or deployment orchestration.

### Customer independence

Nano Nexus Consulting shall engineer infrastructure that customers can independently understand, operate, maintain and extend.

Operational responsibility shall be determined by customer organizational decisions and contractual agreements. The architecture shall not require Nano Nexus Consulting to retain operational control following delivery.

Application business logic, data models, authorization semantics, tenant isolation, migrations and release sequencing remain under application authority.

## Threat Model Assumptions

The baseline assumes that workload credentials can be compromised, operators can make mistakes and a deployment can fail partway through. An incident can also affect the logs, keys or state needed to investigate and recover. Review which identities can change those controls, which systems depend on them and who can restore access.

## Key Security Controls

| Risk | Baseline controls | What the operator still needs to establish |
| --- | --- | --- |
| Unauthorized access to customer data | Account isolation, private subnets, IAM roles and encryption | Application authorization, tenant isolation and access reviews |
| Credential compromise or unintended deployment | Short-lived OIDC credentials, workflow-specific roles and saved plans | Trusted branches, protected environments, reviewer assignments and actual role permissions |
| Public exposure or data exfiltration | Segmented routing, security groups, endpoints and optional inspection | Approved ingress, permitted destinations and third-party data use |
| Compromised compute | First-boot patching, SSM Patch Manager, runtime monitoring and EC2 isolation | Patch outcomes, actual coverage, response authorization and recovery |
| Lost or altered evidence | Versioned storage, KMS, restricted policies and tamper alerts | Retention periods, independent evidence copies and continued key access |
| Accidental deletion or failed deployment | Separate state, reviewed retirement, backups and restore testing | Recovery exercises, application consistency and a verified return to service |

## Security Priorities

Protect customer data and preserve the ability to detect and recover from incidents. When adapting the baseline, identify who owns each control, what changes if it is disabled and how operators will verify the replacement.

## Cost Tradeoffs

Use the [profile defaults](#8-deployment-profiles-should-provide-safe-defaults) and [egress modes](#7-controlled-egress) to compare configurations. Include retained storage, keys and evidence in the estimate after workloads stop. Document any loss of detection coverage, recovery capability or connectivity when selecting a lower-cost configuration.

## Non-Goals

Anchorplane leaves the following responsibilities to the customer or a separately agreed service.

- **Assurance and operations.** Certification, a staffed 24/7 security operations center, incident response retainers and an organization-wide risk program.
- **Enterprise infrastructure.** Account vending, centralized billing automation, a comprehensive service control policy strategy, enterprise connectivity and centralized SIEM integration.
- **Application security.** Secure development, dependency review, authentication, fine-grained authorization, service-to-service encryption, tenant isolation and application-specific secrets management.
- **Application delivery.** Data models, migrations, transaction recovery, release sequencing and graceful process shutdown.
- **Scale and disaster recovery.** Global active-active architectures, cross-Region failover and specialized high-throughput systems require workload-specific design and qualification.

## Intended Outcomes

An operator should be able to deploy the shared foundation with no application image, add a workload using approved references, verify it in service and remove it while preserving shared resources. A customer taking over operations should be able to identify the state owner, permissions, recovery procedure and evidence for each step.

## Implementation references

- [Baseline inputs](../baseline/variables.tf), [profile and lifecycle decisions](../baseline/locals.tf) and [module composition](../baseline/main.tf)
- [GitHub OIDC and IAM policies](../modules/platform_github_iam/main.tf) and [Identity Center permissions](../modules/identity_center/main.tf)
- [State safeguards](../modules/state/main.tf) and [workload log protection](../modules/storage/main.tf)
- [Application deployment patterns](ecs-runtime-design.md) and [synthetic dev application](../applications/synthetic/dev/README.md)
- [Apply workflow](../.github/workflows/terraform-apply.yml) and [Destroy workflow](../.github/workflows/terraform-destroy.yml)
