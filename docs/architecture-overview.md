# Anchorplane architecture overview

## High-Level Architecture

Anchorplane provides a shared AWS foundation for independently managed SaaS applications. A team can provision the foundation before publishing its first image, deploy a service or job in application state and later retire it while other workloads keep using the same infrastructure.

![Five AWS accounts showing how the control plane and security operations govern the dev, staging and prod foundations. Only dev has a separate application root.](diagrams/platform-overview.png)

[View the platform overview at full resolution](diagrams/platform-overview.png?raw=1) · [Download the editable draw.io source for all three diagrams](diagrams/architecture.drawio?raw=1)

The dependency order is **Bootstrap → Foundation → Application**. Each layer publishes the information the next layer needs. Each Terraform resource has one authoritative state owner, even when the same person operates all three layers.

```text
Bootstrap     Account governance, human access, state storage and CI identities
    │
    │         Account, Region, backend and deployment identity
    ▼
Foundation    Private network, ECS cluster, ECR, PostgreSQL and shared controls
    │
    │         Selected repository, cluster, network, logging and database references
    ▼
Application   Task definitions, workload IAM, jobs, schedules and services
```

The foundation also supports services managed directly in foundation state. [Choose the owner](#ecsfargate-application-runtime) before registering a service. An application-owned service must stay out of the foundation's `ecs_services` map.

| Question | Where to look |
| --- | --- |
| Who manages each account and security service? | [Account model](#account-model) and [centralized governance](#centralized-security-governance) |
| What gets deployed and how does traffic flow? | [Profiles](#deployment-profiles), [networking](#networking-architecture) and [compute](#compute-launch-and-first-boot-readiness) |
| How do applications use the foundation? | [Fargate deployments](#ecsfargate-application-runtime) and [database access](#rds-resilience) |
| Who can change or inspect infrastructure? | [Human access](#identity-and-access-architecture), [CI/CD](#cicd-architecture) and [state](#terraform-state-architecture) |
| What happens during an incident or retirement? | [Logging](#centralized-logging), [response](#event-driven-security-automation), [recovery](#backup-and-patch-management) and [retirement](#production-retirement-architecture) |

See the [design principles](design-principles.md#27-application-agnostic-saas-hosting) for the rationale and the [quickstart](quickstart.md) for deployment instructions. This overview describes the configuration. Live behavior and recovery results require evidence from the deployment under review.

## Account Model

The reference deployment uses five accounts. The management account owns the AWS Organization. Organizational units (OUs) group the four member accounts by responsibility.

```text
AWS Organization (management account: control-plane)
├── Security
│   └── security-operations
└── Workloads
    ├── NonProd
    │   ├── dev
    │   └── staging
    └── Prod
        └── prod
```

The [Organizations root](../bootstrap/control_plane/organizations/main.tf) manages the organization and OU structure. Operators arrange member-account placement and verify it during adoption. An OU identifies a governance boundary. A deployment profile independently selects workload defaults and protections. For example, staging belongs to `NonProd` and defaults to the `production` profile.

Each account has a `state` root for its S3 bucket and dedicated KMS key, and an `account` root for its configured GitHub OpenID Connect (OIDC) identities. These resources survive workload retirement. [Remote state layout](#remote-state-layout) lists the keys for all 17 deployment roots.

### Control Plane

The `control-plane` account has two additional roots.

- [Organizations](../bootstrap/control_plane/organizations/main.tf) configures trusted service access and delegated administration when enabled. It also owns the management-account prerequisites for Security Hub V2 organization policies, including the `SECURITYHUB_POLICY` type and delegation to the security administrator.
- [Identity Center](../bootstrap/control_plane/identity_center/main.tf) creates groups, permission sets and assignments in an existing IAM Identity Center instance. Workload and security administrators receive access in their respective accounts.

### Workload Environments

The [dev](../environments/dev/main.tf), [staging](../environments/staging/main.tf) and [prod](../environments/prod/main.tf) roots compose the same [baseline](../baseline/main.tf). Each root owns its VPC, EC2 capacity, shared ECS cluster, repositories, PostgreSQL instance, log storage and workload security controls. Deployment inputs determine which optional capabilities run.

The [synthetic dev application](../applications/synthetic/dev/main.tf) is a separate root. Its operator receives selected foundation outputs and supplies them as application inputs. The application can use those references without reading foundation state. The foundation needs no application state or application image to deploy.

## Centralized Security Governance

Central governance requires configuration in both administrative accounts. The workload roots default `manage_securityhub_cspm_locally`, `manage_guardduty_locally` and `manage_securityhub_v2_locally` to `false`. These settings leave administration to the central deployment. They cannot enable it on their own.

| Service | Control-plane prerequisites | [Security operations implementation](../bootstrap/security_operations/security_services/main.tf) |
| --- | --- | --- |
| Security Hub CSPM | Trusted access and delegated administrator | Enables the administrator account and home-Region finding aggregator with `NO_REGIONS`. Central configuration, per-account policies and associations depend on explicit inputs. |
| GuardDuty | Trusted access for GuardDuty and Malware Protection, plus delegated administrator registration | Discovers the administrator detector. When enabled, manages enrollment and organization protection plans, including Runtime Monitoring. |
| Security Hub V2 | Policy type, service-linked role and Organizations delegation | Enables V2 in the administrator account. The optional organization policy targets the `Workloads` OU in the primary Region. It adds no separate finding aggregator. |

The [security services root](../bootstrap/security_operations/security_services/variables.tf) defaults `enable_securityhub_organization_configuration`, `enable_guardduty_organization_configuration` and `enable_securityhub_v2_organization_policy` to `false`. The [centralized example](../bootstrap/security_operations/security_services/terraform.tfvars.example) explicitly enables them. Verify the effective policies and memberships before relying on centralized coverage.

AWS Config, Inspector, logging, remediation and incident response remain in the workload accounts. Removing a workload foundation leaves central governance in place.

## Deployment Profiles

The [baseline](../baseline/locals.tf) resolves profile defaults and explicit inputs. Dev defaults to `development`. Staging and prod default to `production`. Workload Plan and Apply require an explicit `DEPLOYMENT_PROFILE` in the GitHub planning environment.

| Profile | Egress with `auto` | AWS Config | AWS Backup | Inspector | GuardDuty Fargate Runtime Monitoring | CloudWatch retention |
| --- | --- | --- | --- | --- | --- | --- |
| `production` | `network_firewall` | Enabled | Enabled | Enabled | Enabled | 90 days |
| `development` | `nat_only` | Enabled | Disabled | Enabled | Enabled | 30 days |
| `minimal` | `vpc_endpoints_only` | Disabled | Disabled | Disabled | Disabled | 14 days |

These values are defaults. A caller can override the settings exposed by its root. Production still enforces RDS Multi-AZ, minimum capacity for deployable foundation services outside retirement and [production deletion safeguards](#production-retirement-architecture).

## Networking Architecture

The [production example](../environments/prod/terraform.tfvars.example) uses three Availability Zones. The [production inventory](../environments/prod/container-workloads.auto.tfvars.json) leaves `test` without an image digest, so the diagram shows its Fargate tasks and public ingress as optional.

![Production VPC with separate public ingress and egress subnets. Compute traffic to the internet passes through a firewall endpoint and NAT gateway in the same Availability Zone.](diagrams/production-architecture.png)

[View the production architecture at full resolution](diagrams/production-architecture.png?raw=1)

### CIDR and Availability Zone contract

Each workload has a segmented VPC in one service Region. The baseline accepts a canonical IPv4 `/16` in `main_vpc_cidr`, defaulting to `10.0.0.0/16`. It queries Availability Zones (AZs) with `opt-in-status = opt-in-not-required` and selects the first three sorted eligible zones for production or the first two for development and minimal.

With `subnet_cidrs = null`, each number below selects a `/24` using `cidrsubnet(main_vpc_cidr, 8, netnum)`. Columns list subnet numbers in AZ order.

| Subnet family | Production | Development and minimal | Purpose |
| --- | --- | --- | --- |
| `egress_public` | `0, 1, 2` | `0, 1` | NAT Gateways and inspected return traffic |
| `ingress_public` | `3, 4, 5` | `2, 3` | Internet-facing Application Load Balancer (ALB) |
| `compute_private` | `16, 17, 18` | `16, 17` | EC2 instances and Fargate tasks |
| `data_private` | `32, 33, 34` | `32, 33` | RDS placement |
| `serverless_private` | `48, 49, 50` | `48, 49` | VPC-connected Lambda functions |
| `firewall_private` | `64, 65, 66` | `64, 65` | Network Firewall endpoints |
| `endpoint_private` | `128, 129, 130` | `128, 129` | Interface VPC Endpoint network interfaces |

Explicit AZs must be unique and eligible in the provider Region. Larger sets require an explicit seven-family map with one contained, non-overlapping `/24` per AZ in each family. Review [topology inputs](../baseline/variables.tf) and the resulting plan before changing an existing CIDR, AZ order or subnet layout. These changes can replace infrastructure.

### Controlled Egress

EC2 and Fargate tasks have no public IP. The [networking module](../modules/networking/main.tf) selects the compute-private default route from the effective `egress_mode`.

| Mode | Outbound internet path from compute | Return path or limitation |
| --- | --- | --- |
| `network_firewall` | Same-AZ firewall endpoint → firewall-private route table → same-AZ NAT Gateway → Internet Gateway | The egress-public route table sends return traffic for the compute subnet through the same firewall endpoint. |
| `nat_only` | Same-AZ NAT Gateway → Internet Gateway | NAT translates addresses. This path has no firewall domain filter. |
| `vpc_endpoints_only` | No default internet route, NAT Gateway or Network Firewall | Provide a separate solution for public package repositories or third-party APIs if needed. |

The [firewall](../modules/firewall/main.tf) filters HTTP hosts and TLS server names on the inspected egress path without decrypting TLS. The baseline combines platform-required Ubuntu domains with configured application domains. The firewall's native deletion protection follows the production lifecycle. Policy-change and subnet-change protection remain disabled.

Ingress uses separate public subnets. The ALB reaches private targets over VPC-local routes, independent of the NAT return path. VPC-local and endpoint traffic bypass the inspected internet route. The [IP enrichment Lambda](#ip-enrichment-workflow) runs outside the VPC and has a separate outbound path.

### VPC Endpoints

The [endpoint module](../modules/vpc_endpoints/main.tf) creates 16 Interface Endpoints across all profiles, with private DNS and a shared security group in dedicated endpoint-private subnets.

| Purpose | Endpoint service names |
| --- | --- |
| Identity, encryption and secrets | `sts`, `kms`, `secretsmanager` |
| Compute and management | `ec2`, `ssm`, `ssmmessages`, `lambda` |
| Container registry | `ecr.api`, `ecr.dkr` |
| Events, messaging and logs | `events`, `sns`, `sqs`, `logs` |
| Security and configuration | `config`, `securityhub`, `guardduty-data` |

The optional `additional_interface_endpoint_services` input defaults to `[]` and accepts `bedrock-runtime`. It shares the endpoint network and adds endpoint charges. The S3 Gateway Endpoint attaches to the compute-private, serverless-private and endpoint-private route tables. Data-private and public route tables have no such association.

Fargate uses the ECR Interface Endpoints for registry access and the S3 Gateway Endpoint for image layers. Security groups control network admission. The baseline supplies no custom endpoint policies. Workload IAM still determines which API calls the task can make.

## Compute Launch and First-Boot Readiness

The [compute module](../modules/compute/main.tf) creates the EC2 security group before the [network security policy](../modules/networking/security_policy/main.tf) can reference it. Two resource-level dependencies then gate instance launch.

```text
Compute security group → security group rule IDs ─┐
                                                  ├→ EC2 → cloud-init
Interface Endpoint IDs, including guardduty-data ─┘
```

The `compute_security_policy_ready` resource takes the endpoint, database and conditional internet HTTPS rule IDs. The `compute_vpc_endpoints_ready` resource takes the Interface Endpoint IDs. The instance depends on both, avoiding a circular module dependency. Pre-creating `guardduty-data` keeps endpoint placement and security groups under Terraform management.

The [Ubuntu bootstrap](../modules/compute/user_data/bootstrap.sh) forces APT over IPv4, retries transient failures, fails on repository refresh errors, performs a distribution upgrade and records package and reboot state. Changes to user data replace the instance. Terraform dependency ordering alone cannot establish DNS, route or repository availability.

## ECS/Fargate Application Runtime

The foundation supplies a shared ECS cluster, KMS-encrypted ECR repositories and private networking. Services maintain a desired task count. Standalone jobs run to completion on demand or on a schedule. Both use `awsvpc`, compute-private subnets and dedicated security groups with public IP assignment disabled.

The [synthetic dev application](../applications/synthetic/dev/README.md) illustrates how two jobs and a private HTTP service share the foundation while the application team manages their releases in a separate Terraform state.

![The dev foundation supplies the ECS cluster, ECR repository and job networking. The application owns the tasks, optional schedules and HTTP service networking. Only synthetic-db connects to PostgreSQL.](diagrams/application-architecture.png)

[View the application architecture at full resolution](diagrams/application-architecture.png?raw=1)

### Runtime and state ownership

Choose one Terraform state for the lifecycle of each service. The table describes the [implemented deployment patterns](ecs-runtime-design.md#implemented-module-boundaries).

| Resource or decision | Foundation-managed service | Application-owned service | Standalone application job |
| --- | --- | --- | --- |
| Cluster, private subnets and repository | Foundation | Foundation | Foundation |
| Task definition, role pair and log group | Foundation | Application | Application |
| Task security group and connectivity rules | Foundation | Application | Foundation |
| Service or invocation | Foundation ECS service | Application ECS service | Operator or application-owned schedule |
| Release input | Digest in the foundation service entry | Digest in application inputs | Digest in application inputs |

The foundation operator passes selected [non-secret references](../baseline/outputs.tf) to the application operator. The application receives the account, Region, cluster, network, repository, logging settings and optional GuardDuty agent repository ARN.

- `ecs_service_foundations` contains one entry per explicitly configured repository.
- `ecs_job_foundations` contains entries by job name. The `ecs_job_handoffs` map associates each job with a repository. Only jobs with database access receive database metadata. The restricted credential is provisioned separately.

### Long-running services

**Foundation-managed services.** The `ecs_services` map in each environment's `container-workloads.auto.tfvars.json` drives repository and runtime creation. The shipped `test` registrations in [dev](../environments/dev/container-workloads.auto.tfvars.json), [staging](../environments/staging/container-workloads.auto.tfvars.json) and [prod](../environments/prod/container-workloads.auto.tfvars.json) all have `image_digest = null`. Their repositories can exist before the first image is published.

Selecting a digest adds the task definition, service, workload roles, log group, task security group and configured connectivity to foundation state. Ingress, scaling and service alarms depend on the deployable service configuration. A registered service with a null digest has no runtime. A deployed service scaled to zero retains its resources.

**Application-owned services.** The [synthetic HTTP service](../applications/synthetic/dev/SERVICE.md) consumes `ecs_service_foundations["synthetic"]`. Its private `synthetic-http` task checks `http://127.0.0.1:8080/health` inside the container. It needs no inbound task rule, load balancer or database access.

The application creates its task security group through the reusable service module. Its [network module](../applications/synthetic/dev/service_network/README.md) adds HTTPS egress to the endpoint group, matching ingress on that shared group and HTTPS egress to the S3 prefix list. The application owns all three rules. Its operator needs permission to manage the one ingress rule on the foundation-owned group. Removing the service must preserve the group and unrelated rules.

### Standalone jobs

The foundation creates one security group per `ecs_job_networks` entry. The [security policy](../modules/networking/security_policy/main.tf) grants HTTPS access to the endpoint group and S3, plus database connectivity only for jobs with `database_access = true`.

The [synthetic dev root](../applications/synthetic/dev/README.md) can deploy either job, both jobs, the HTTP service or a combination. The two jobs share one digest. The service selects its own digest. They share application state, so each plan must include **every workload and schedule the operator intends to keep**.

| Job | Execution | Database access |
| --- | --- | --- |
| `synthetic-version` | Overrides the primary entry point to run `psql --version` | None |
| `synthetic-db` | Runs the image's default command and a read-only PostgreSQL query over verified TLS | Private database path and a restricted login from Secrets Manager |

For on-demand execution, a trusted operator submits a selected `ecs_job_launches` request. Each optional `job_schedules` entry adds a disabled-by-default [EventBridge Scheduler schedule](../modules/ecs_schedule/main.tf), dedicated group, invocation role, policy and encrypted SQS dead-letter queue. Both launch paths select the same cluster, task revision and private network for that job.

Scheduler can call `ecs:RunTask` for the designated revision on the selected cluster and pass the two job roles only to ECS tasks. The target uses a five-minute maximum event age and zero retries. The dead-letter queue covers failed delivery. Check ECS startup, the named container's exit code and application logs separately to determine whether the job succeeded.

### Task launch and ingress

The execution role pulls images, writes logs and retrieves approved startup secrets. Application code runs with the task role. The foundation service interface defaults `task_role_managed_policy_arns` to `[]` and `health_check` to `null`. Approved AWS-managed or same-account policies attach to the task role. The IAM validator compares attachment identities. Operators review policy contents separately.

The [service module](../modules/ecs_service/main.tf) exposes task security group IDs before service creation. This lets the caller create cross-component rules and pass their IDs back to the module. Fixed and autoscaled services wait for those rules, execution policies and configured task-role policy attachments before launch.

A service task can contain a primary container and [optional sidecars](../modules/ecs_service/README.md#multi-container-configuration) with explicit dependencies and health checks. Image references combine a managed repository URL with the reviewed `sha256` digest. GuardDuty injects its own agent separately when enabled.

A foundation service with ingress receives traffic along this path.

```text
Client → HTTPS listener in ingress-public subnets
       → host/path rule → HTTP target group → private task IP and port
```

The [shared ALB](../modules/application_load_balancer/main.tf) terminates TLS. Target traffic and target health checks use HTTP. ALB access logging defaults on for production when the ALB exists. A regional AWS WAF Web ACL is optional and defaults off. Its Common and Known Bad Inputs groups support count and enforcement modes. The application remains responsible for authentication and authorization.

### ECS scaling and deployment ownership

With `scaling = null`, Terraform manages the fixed service's `desired_count`. When scaling is configured, Terraform sets the initial count. A separate ECS resource ignores subsequent desired-count changes so Application Auto Scaling can operate within its configured minimum and maximum. Target tracking supports CPU, memory and, with ingress, ALB requests per target using resource-backed load balancer and target group ARN suffixes.

Normal production requires a deployable foundation service to have at least two fixed tasks or an autoscaling minimum of two. Production enables AZ rebalancing. The sample specifies three tasks for a future release. Verify actual placement before claiming one task per AZ.

Deployment settings control minimum healthy percentage, maximum percentage and health-check grace period. The deployment circuit breaker and rollback are enabled. Normal production runtime validation requires a 100% minimum healthy percentage and a maximum of at least 200%. The Terraform input contract allows a broader range. Container health, ALB target health and a successful business transaction are separate observations.

AWS owns target-tracking alarms. The foundation manages task-deficit alarms when Container Insights is enabled and unhealthy-target alarms for ingress services. Alarm and recovery transitions use the SecOps notification path.

### GuardDuty Fargate Runtime Monitoring

The centralized GuardDuty configuration selects `ALL` for Runtime Monitoring, EC2 agent management and ECS Fargate agent management, and `NONE` for the EKS add-on. The foundation resolves the shared cluster's `enable_fargate_runtime_monitoring` independently. An omitted or null input uses the [profile default](#deployment-profiles). A boolean overrides it without changing organization policy or EC2 coverage.

| Effective enrollment | Cluster tag | Execution-role access supplied by the foundation |
| --- | --- | --- |
| Enabled | `GuardDutyManaged=true` | Pull from the exact regional GuardDuty agent ECR repository |
| Disabled | `GuardDutyManaged=false` | No additional agent repository grant |

The setting applies to every Fargate workload on the cluster. Refresh application inputs and review their execution policies after a change. Verify coverage on newly launched tasks because an enrollment change alone cannot establish coverage of tasks already running.

**Validation follows ownership.** The [cluster inventory check](../scripts/validation/lib/ecs-runtime/cluster.sh) compares live service ARNs with the foundation inventory plus independently approved `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON`. Missing, unexpected or overlapping identities fail validation. An application service remains in the approved inventory at zero capacity until retirement is confirmed.

- For **foundation services**, the [GuardDuty validator](../scripts/validation/lib/ecs-runtime/guardduty.sh) checks for one running injected agent per protected running task. It accepts `aws-gd-agent` or `aws-guardduty-agent-<suffix>`. When protected foundation tasks are running, the cluster coverage record must report `AUTO_MANAGED` and `HEALTHY` with no unresolved issues.
- For **application services**, the foundation check establishes membership only. The [application operator](../applications/synthetic/dev/SERVICE.md#verify-the-running-service) verifies the revision, task roles, image, health, network, logs and applicable agent coverage. Standalone jobs require their own execution evidence.

With only application workloads running, a passing foundation check provides no evidence of their instrumentation. EventBridge routes healthy and unhealthy GuardDuty ECS coverage changes to SecOps SNS through a target with three retries, a one-hour maximum event age and a shared notification dead-letter queue.

## Identity and Access Architecture

The [Identity Center root](../bootstrap/control_plane/identity_center/main.tf) manages group assignments and permission sets in the control plane. Customers manage users, group membership, identity-provider integration and additional workforce access.

| Persona | Assignment | Authority | Session |
| --- | --- | --- | --- |
| `SecOps-Operator` | `SecOps-Operator-Dev`, `SecOps-Operator-Staging` and `SecOps-Operator-Prod` for configured workloads | Discover buses, inspect the designated SecOps bus and publish events to it | 2 hours |
| `SecOps-Administrator` | Dedicated administrator group in `security-operations` | AWS-managed `AdministratorAccess` | 2 hours |
| `AccountAdministrator` | Optional administrator group per configured workload | AWS-managed `AdministratorAccess` across that workload account | 1 hour |

The `enable_account_admin` flag defaults to disabled and applies to every configured workload at once. Removing an explicit enablement requests removal of the corresponding groups, permission sets, attachments and assignments. The security-operations account has its own administrator assignment and no workload Operator assignment.

The Operator submits rollback events without direct EC2 mutation or Lambda invocation authority. The [emergency IAM role](../modules/iam/break_glass.tf) is a separate access path. It requires an explicitly trusted principal and MFA. A CloudTrail `AssumeRole` event for that role triggers an EventBridge notification to SecOps.

## CI/CD Architecture

All five account roots default `enable_github_oidc` to `false`. Enabling it provisions the GitHub OIDC provider and Plan role. Apply and workload Image Publisher roles each require explicit enablement. The [trust policies](../modules/platform_github_iam/README.md#oidc-trust-selection) use the GitHub owner and repository names together with their immutable numeric IDs. A rename changes the expected subject.

| Workload identity | GitHub trust | AWS authority |
| --- | --- | --- |
| Plan | `<env>-plan` Environment | `ReadOnlyAccess` plus account state reads, lockfile writes and deletes, and scoped KMS and Secrets Manager access |
| Apply | `<env>` Environment for the supplied protected workflows | `AdministratorAccess` and the account's Apply policy |
| Image Publisher | Exact approved branch subjects | ECR token retrieval plus image publication and queries on repositories matching the workload prefix in the configured account and Region |

When `environment_apply_github` is set, the Apply role uses environment trust. With a null value, the module uses configured branch subjects. Configure the matching environment for the supplied workflows, including required reviewers and branch restrictions in GitHub. The AWS module cannot establish those reviewer settings.

### Infrastructure delivery

The [Terraform Plan workflow](../.github/workflows/terraform-plan.yml) has six targets across five accounts. Three plan the workload foundations. Two plan Organizations and Identity Center in the control plane. One plans security services in security operations. This workflow provides review information. Its results do not authorize deployment or demonstrate that the other roles can authenticate.

The [Terraform Apply workflow](../.github/workflows/terraform-apply.yml) operates on a selected workload foundation. Its Plan job validates inputs including `DEPLOYMENT_PROFILE` and `ISOLATION_ALLOWED`, then creates a saved binary plan, readable plan, metadata and checksum. After protected approval the Apply job verifies the artifact and context and applies that exact plan without replanning.

Workload account IAM has a separate [reconciliation workflow](../.github/workflows/reconcile-workload-account.yml). It reviews changes to the bootstrap account state, including grants on workload encryption keys. It can follow a successful foundation Apply or Destroy when requested. Account changes require their own reviewed plan and approval.

### Image publication and application delivery

For a foundation-managed service, [Deploy Application](../.github/workflows/deploy-application.yml) separates three operations.

1. A configuration job reads publication settings through the planning environment.
2. The publisher runs on an approved branch without a GitHub Environment, preserving the branch subject. It has `id-token: write` and `contents: read`. The ECR Docker Credential Helper uses a temporary push configuration with token-file caching disabled.
3. A GitHub-only job with repository and pull request write access proposes the selected digest. It has no AWS credentials or OIDC token permission. After merge, the reviewed foundation Apply deploys the change.

The [application operator](../applications/synthetic/dev/README.md) publishes the synthetic workload images separately and selects digests in the application root. The foundation workflows do not deploy that root. Application owners control migrations, release order, health decisions and recovery.

## Terraform State Architecture

Each account's `state` root creates a versioned S3 bucket and a dedicated customer-managed KMS key (CMK). Roots in the same account share that backend infrastructure. Each root uses a distinct object key and its own native S3 lockfile (`use_lockfile = true`).

### Phase 1: Initial local bootstrap

The state root starts without an active `backend.tf`. Terraform uses local state to create the bucket, CMK, public access block, encryption, versioning and policy controls. The tracked `backend.tf.migrated.example` records the intended remote configuration. Terraform ignores that filename during initial bootstrap.

### Phase 2: Remote-state migration

The [migration helper](../scripts/bootstrap/migrate-state-stack.sh) checks the caller and optional expected account ID, compares the configured bucket with `tf_state_bucket_name` and checks the backend Region. It saves local recovery copies outside the repository and refuses a destination its lookup identifies as occupied. Confirm that the key is unused independently if the lookup fails or access is denied.

The helper copies the template to the Git-ignored `backend.tf` and supplies the full `tf_state_bucket_cmk_arn` as `kms_key_id` during interactive migration. It verifies the remote object, state pull, bucket output and resource addresses. Evidence workflows that inspect state roots materialize the same backend configuration from the tracked template.

### Remote state layout

The bucket name follows `<cloud_name>-<environment>-state`. For example, `anchorplane-dev-state` and `anchorplane-staging-state` both contain a foundation key named `foundation.tfstate` when those foundations are deployed.

| Terraform root | Accounts | Default-workspace object key |
| --- | --- | --- |
| `bootstrap/<target>/state` after migration | All five | `bootstrap/backend.tfstate` |
| `bootstrap/<target>/account` | All five | `bootstrap/account.tfstate` |
| `bootstrap/control_plane/organizations` | Control plane | `bootstrap/organizations.tfstate` |
| `bootstrap/control_plane/identity_center` | Control plane | `bootstrap/identity-center.tfstate` |
| `bootstrap/security_operations/security_services` | Security operations | `bootstrap/security-services.tfstate` |
| `environments/<env>` | Dev, staging, prod | `foundation.tfstate` |
| `applications/synthetic/dev` | Dev | `applications/synthetic.tfstate` |

The five target directories are `control_plane`, `security_operations`, `dev`, `staging` and `prod`. Administrative bucket names use hyphens. The [synthetic backend](../applications/synthetic/dev/backend.tf) takes the dev bucket and state CMK ARN during initialization. The table gives configured locations, independent of which resources currently exist.

**State ownership and access are separate.** The dev foundation and application have independent state objects and locks, so a lock in one root does not serialize changes to the other. The [Plan policy](../modules/platform_github_iam/main.tf) grants `s3:GetObject` across the account's state bucket and allows lock writes and deletes for `*.tflock`. Apply has administrative authority. Independent deployment authorization requires appropriately scoped identities, backend and key permissions, and approvals.

### Encryption and version retention

The [state bucket policy](../modules/state/main.tf) requires explicit SSE-KMS with the account's exact state CMK on both state and lock writes. Supply the full key ARN as `kms_key_id`. Setting `encrypt = true` alone is insufficient. Existing versions retain their original encryption until separately updated.

By default, `noncurrent_version_retention_days = null` leaves completed versions in place. An account can opt into expiration of noncurrent versions and cleanup of expired delete markers. The rule spans **all keys in that bucket**, including former paths, application states and locks. Older versions may qualify immediately. The rule leaves current state and active locks intact. Incomplete multipart uploads have a separate seven-day cleanup rule.

The state bucket and CMK have literal `prevent_destroy` guards. Moving active state to an independent backend leaves those guards in force. Use the [state encryption and recovery guide](terraform-state-encryption.md) before changing backend locations or retention.

### Service Region, state Region, and toolchain

Workload and account providers use `primary_region`. The [baseline](../baseline/main.tf) also checks the actual provider Region with a postcondition. The [account roots](../bootstrap/dev/account/providers.tf) set the provider Region directly. State-root providers use `state_region` for the bucket and key. The S3 backend has a separate literal `region`. Changing any one input does not migrate data.

Workload validators read the deployed `primary_region` and reject a conflicting `AWS_REGION`. Administrative validators require an explicit service Region. The state migration helper checks the backend Region.

Deployment roots pin Terraform and the AWS provider. Workload roots also pin Random and Time and lock the Archive provider used to package Lambda code. Use the [toolchain prerequisites](quickstart.md#prerequisites) and the selected root's `terraform.tf` and `.terraform.lock.hcl` to reproduce the versions and verify checksums.

## Centralized Logging

Each workload account has its own centralized logs bucket. The deployment keeps log storage and encryption keys in the workload account. It creates no cross-account log archive.

| Source | Destination and ownership |
| --- | --- |
| CloudTrail | The [workload trail](../modules/logging/main.tf) records multi-Region management events, includes global service events and enables log file validation. It writes to the workload logs bucket and CloudWatch Logs. |
| VPC Flow Logs | CloudWatch Logs forwards events through Amazon Data Firehose to the workload logs bucket. |
| AWS Config | When enabled, the workload recorder and delivery channel use the workload logging infrastructure. |
| Network Firewall | When deployed, [flow logs go to S3 and alerts to CloudWatch Logs](../modules/firewall/main.tf). |
| Lambda | The owning modules create CloudWatch log groups for the automation and optional restore functions. |
| ALB access logs | A separate protected SSE-S3 bucket receives best-effort access logs when enabled. |

ECS log groups follow the effective [CloudWatch retention](#deployment-profiles) and use the workload logs CMK. The state owner follows the runtime.

| Log group | Owner |
| --- | --- |
| `/aws/ecs/<name-prefix>/<service>` | Foundation or application, according to service ownership |
| `/aws/ecs/<name-prefix>/jobs/<job>` | Application that owns the [standalone task](../modules/ecs_task/main.tf) |
| `/aws/ecs/containerinsights/<cluster-name>/performance` | Foundation cluster module when Container Insights is enabled |

The [centralized logs bucket](../modules/storage/main.tf) uses SSE-KMS, versioning and a 2,555-day lifecycle policy. Object Lock and `prevent_destroy` are disabled. Its bucket policy restricts direct object deletion while attached. The [ALB logs bucket](../modules/application_load_balancer/access_logs.tf) has its own encryption and retention settings.

Both buckets follow the same [force-deletion decision](../baseline/locals.tf). In normal production, `force_destroy = false` prevents Terraform from automatically emptying a nonempty bucket. In development, minimal and approved production retirement, `force_destroy = true` permits emptying during destruction subject to effective permissions. Preserve required evidence and decryption access independently before teardown.

## Event-Driven Security Automation

EventBridge routes workload events to the appropriate response or notification target. The [automation module](../modules/automation/main.tf) owns the isolation, rollback and enrichment functions. [Monitoring](../modules/monitoring/main.tf) and the security module also route selected events directly to SNS.

| Event | Target | Expected action |
| --- | --- | --- |
| Eligible GuardDuty EC2 finding imported through Security Hub | Isolation Lambda | Recheck eligibility, request snapshots and quarantine the instance |
| Authorized `custom.rollback` event on the workload SecOps bus | Rollback Lambda | Restore the recorded security groups and notify SecOps |
| New high or critical Security Hub finding | IP enrichment Lambda | Look up selected public IPs and notify SecOps |
| Selected security-control API events | SecOps SNS | Alert on possible tampering |
| Break-glass role assumption or ECS coverage health change | SecOps SNS | Notify operators for investigation |

Each path has its own evidence requirements. Distinguish EventBridge delivery failures from Lambda execution failures and verify the resulting resource state. A successful notification alone cannot establish containment or recovery.

### Monitoring Integrity and Tamper Detection

The [tamper rule](../modules/security/tamper_detection/main.tf) matches selected CloudTrail API events from CloudTrail, GuardDuty, Security Hub, KMS and AWS Config. Examples include `StopLogging`, `DeleteDetector`, `DisableSecurityHub`, `ScheduleKeyDeletion` and `DeleteDeliveryChannel`. The target sends matching events to SecOps SNS with a dead-letter queue for delivery failures.

This detection covers the configured event sources and names. Restrictions on deleting S3 logs or changing bucket policies are separate preventive controls. Review the event list before claiming notification coverage for a particular logging destination.

### EC2 Isolation Workflow

The default event bus selects GuardDuty findings imported through Security Hub with resource type `AwsEc2Instance`, severity `HIGH` or `CRITICAL`, workflow status `NEW` and record state `ACTIVE`. The [handler](../modules/automation/lambda/ec2_isolation.py) rechecks the product, status and configured severity policy. The default `ec2_auto_isolation_severities` permits `CRITICAL` only.

The instance must be running or stopped and tagged `IsolationAllowed=true`. The reusable baseline defaults `isolation_allowed` to `false`. All three workload roots default it to `true`. CI uses the explicit `ISOLATION_ALLOWED` setting. Confirm the effective tag before relying on automatic response.

The function skips duplicates and already-isolated instances, records the original security groups, requests tagged EBS snapshots before quarantine, replaces the security groups and sends a SecOps notification. Verify snapshot completion separately. The EC2 lifecycle configuration ignores security group changes so that routine Terraform reconciliation preserves quarantine.

### EC2 Rollback Workflow

An authorized reviewer approves recovery. A SecOps Operator submits the event to the workload-specific bus. The bus policy explicitly denies `custom.rollback` publishers outside the matching Identity Center Operator roles. EventBridge invokes the function, whose execution role performs the EC2 change.

Before looking up the instance, the handler checks the target ID and the caller-supplied release metadata (`approved_by`, `ticket_id` and `reason`). Operators must independently verify the approval record, any required separation of duties and the restored security groups.

### IP Enrichment Workflow

The [enrichment function](../modules/automation/lambda/ip_enrichment.py) processes a broader set of findings than EC2 isolation. It retrieves an API key from Secrets Manager, queries AbuseIPDB over HTTPS for selected public IPs, sends an SNS notification and can optionally write a note back to Security Hub.

The function [runs outside the customer VPC](../modules/automation/main.tf). Its calls to AbuseIPDB bypass the workload NAT and firewall path, including when `vpc_endpoints_only` is selected. Review third-party data use and credential handling before enabling the integration.

### Configuration Monitoring

When enabled, [AWS Config](../modules/security/config_baseline/main.tf) records workload configuration. Configurable managed rule groups cover S3, CloudTrail, RDS, EBS, security groups, IAM, EC2 and KMS. Disabling Config forces those groups off. The [S3 public access remediation](../modules/security/config_baseline/remediations.tf) runs through Systems Manager Automation when Config is enabled, independently of the optional rule groups.

Inspector is also workload-local. Its effective enablement follows the profile or override. The [baseline](../baseline/locals.tf) includes ECR in the requested resource types when repositories exist. Verify actual scan coverage for the resources of interest.

## Encryption Architecture

The [security module](../modules/security/main.tf) creates workload keys for logs, EBS, Lambda, Secrets Manager, Backup vaults, ECR and RDS Performance Insights. The [foundation](../baseline/main.tf) passes the appropriate key to each consumer. For example, a task execution role can use the logs key [through CloudWatch Logs](../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs) for its designated log group. Access to a startup secret requires separate Secrets Manager and KMS grants.

The state CMK belongs to account bootstrap and survives workload retirement. Workload keys have their own lifecycle. When preserving encrypted logs, images or recovery assets, identify the key required by each retained copy and verify that the intended recovery identity can still decrypt it.

## RDS resilience

The [database module](../modules/database/main.tf) deploys one private PostgreSQL `aws_db_instance` in a data subnet group. The caller supplies the instance class. Production enforces Multi-AZ. Other profiles use their default or the caller's override. The instance retains 14 days of RDS-native automated backups independently of AWS Backup.

[PostgreSQL version selection](../modules/database/README.md#postgresql-version-selection) defaults to `"17.10"`. A major-only value such as `"16"` lets RDS select the initial minor version. Automatic minor upgrades remain enabled. The `rds_configuration` output reports the engine and the full version last recorded in state as `engine_version_actual`.

The listener defaults to `5432`. Direct baseline callers can override `db_port`. Compute, security group rules and Restore Validation use the port reported by RDS. Network access for a service or job still requires a separate database credential and database grants.

Storage encryption is enabled. The RDS resource leaves its storage `kms_key_id` unset. The Secrets Manager and Performance Insights keys serve separate purposes. Ephemeral password generation and write-only attributes keep the generated master password out of Terraform state. Credential rotation requires its own procedure.

## Backup and Patch Management

AWS Backup scheduling defaults on for production and off for development and minimal. The [encrypted vault](../modules/backup/main.tf) remains in the foundation when scheduling is disabled. The plan and tag-based selection exist only while backups are enabled. Workload EC2 instances and RDS receive `Backup=true` or `Backup=false` accordingly.

When enabled, the default schedule is `cron(0 5 * * ? *)`. Retention defaults to 30 days in production and seven days in the other profiles. Operators can override the schedule and retention. This configuration provides no cross-account or cross-Region copies or Vault Lock.

After the initial Ubuntu bootstrap, [Systems Manager Patch Manager](../modules/patch_management/main.tf) uses a maintenance window, patch group targeting and a maintenance task. Inspect execution results to establish patch status.

### AWS Backup Restore Testing

With AWS Backup enabled, `restore_testing_enabled = null` selects Restore Testing for production only. All profiles support explicit opt-in or opt-out. Enabling Restore Testing requires AWS Backup. The default weekly schedule is Sunday at 08:00 UTC and can be changed with `restore_testing_schedule`.

The selection uses the exact source RDS ARN, managed vault and Backup role. It chooses `LATEST_WITHIN_WINDOW` over two days, with a two-hour start window and one-hour validation window. The temporary instance uses the source private subnet group and a dedicated restore-test security group, with public access and Multi-AZ disabled. The source instance retains its own availability settings.

The optional [Restore Validation module](../modules/restore_validation/README.md) adds a coordinator and a private worker. The coordinator checks the restore job and restored instance. The worker connects to the temporary database over verified TLS with a restricted read-only login and checks synthetic canary records. The coordinator reports conclusive outcomes to AWS Backup.

The [standard backup validator](../scripts/validation/validate-backup.sh) fails on a failed or aborted restore execution. It can report warnings for missing or unfinished jobs, failed or timed-out application validation, and cleanup failures.

With `REQUIRE_RESTORE_QUALIFICATION=true`, the [strict recovery check](../modules/restore_validation/README.md#strict-recovery-qualification-opt-in) requires the latest restore job to have completed with successful SQL validation and cleanup. It verifies the job identity and canary result without starting a restore. Application owners still need to establish data consistency and recovery objectives for their own workloads.

## Production retirement architecture

**Retire dependent applications first.** Disable schedules, drain jobs and services, preserve required logs and verify removal using the owning application state. Keep shared images, networks, databases and keys available until all consumers are retired. Foundation readiness checks cover foundation-managed services. They cannot establish that an independently managed application has stopped.

The [production retirement runbook](production-retirement.md) applies to **any workload root with an applied `production` profile**, including dev and staging. The selected workload's GitHub Environments provide the approval points. The directory name alone cannot determine the procedure.

| Control | Normal production | After approved retirement preparation |
| --- | --- | --- |
| Foundation ECS services | Configured desired count or autoscaling bounds | Desired count and scaling bounds set to zero in configuration |
| RDS, ALB and Network Firewall | Native deletion protection enabled where present | Native deletion protection disabled |
| Centralized and ALB logs buckets | Force deletion disabled | Force deletion enabled for final destruction |
| ECR, ECS and Backup vault | Force deletion or destruction disabled | Remains disabled |
| RDS recovery assets | Final snapshot required and automated backups retained on deletion | Same requirements |

The [Apply](../.github/workflows/terraform-apply.yml) and [Destroy](../.github/workflows/terraform-destroy.yml) workflows separate these decisions.

1. **Preserve evidence and recovery assets.** Record the approved disposition of audit logs and keys. Export required evidence, images and recovery points to locations that will survive teardown.
2. **Prepare the foundation.** Review the saved Apply plan with `production_retirement_mode=true`. The [plan guard](../scripts/deployment/validate-production-retirement-plan.sh) rejects creates, deletes and replacements. Review all in-place changes before approval. Apply then produces a read-only durable-data inventory.
3. **Authorize deletion.** Destroy requires `confirm=DESTROY`, `delete_durable_retirement_data=true`, `confirm_audit_log_disposition=true` and an approved `audit_log_disposition_reference`, even if ECR and Backup are empty. Preflight checks identity, configuration convergence and inventory. A separately approved [cleanup job](../scripts/deployment/cleanup-retirement-durable-data.sh) inventories again and deletes scoped ECR images and Backup recovery points. Log buckets remain for final Terraform destruction.
4. **Verify readiness and review the saved destroy plan.** The [readiness checks](../scripts/deployment/validate-retirement-readiness.sh) verify live desired, running and pending task counts and scaling bounds. This matters because autoscaled services ignore Terraform changes to `desired_count` after creation. The final job verifies the artifact, log-bucket policy exceptions and readiness before applying the exact approved plan.
5. **Reconcile account permissions when requested.** With `reconcile_workload_account=true`, a successful Destroy starts a separate [account plan](../scripts/bootstrap/README.md#after-a-foundation-destroy) to remove obsolete workload key grants. Its Apply requires separate approval.

Rejecting final destruction cannot undo earlier durable-data deletion. The current baseline has no Identity Center cleanup stage. Resolve customer-owned or legacy policy dependencies separately. The workload concurrency key serializes Apply and Destroy for one environment. Coordinate changes to application, bootstrap and publication resources independently.

## Evidence and operating responsibilities

The [validation tools](../scripts/validation/README.md) and [evidence workflows](assurance/validation-evidence-guide.md#github-evidence-workflows) cover account bootstrap, control plane, security operations and workload foundations. Retain the source commit, account, Region, effective inputs, role identity and artifacts with each result. Document which controls were disabled, skipped or reported warnings.

A foundation plan can verify intended changes. A live workload check can verify selected deployed resources. Application owners still need evidence for their image, permissions, task execution, health, data recovery and release decisions. Keep the results separate when making release or assurance claims.

### Cost and operational limits

Three production AZs increase per-AZ networking costs. NAT Gateways, Network Firewall, Interface Endpoints, Multi-AZ RDS, security services, logging, key usage, backup storage and temporary restores can all incur costs before an application runs. GuardDuty instrumentation adds monitored capacity and runtime overhead when enabled. Review retained snapshots, backups, logs and key access after retirement.

The reference deployment uses a single service Region for workload placement. Multi-Region CloudTrail logging provides no application failover. Customers own application security, access reviews, incident response, retention decisions and any additional disaster recovery or assurance requirements. See the [adoption guide](adoption-guide.md) for operating decisions and [design principles](design-principles.md#non-goals) for scope limits.
