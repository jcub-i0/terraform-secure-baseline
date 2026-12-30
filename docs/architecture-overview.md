# Architecture Overview - Anchorplane

## Purpose

This document describes the high-level architecture implemented by Anchorplane and how its components work together to support secure AWS cloud environments.

It focuses on system relationships, trust boundaries and operational flow.

Anchorplane is designed for SaaS companies and engineering teams running workloads that handle PII or other sensitive data and need a secure, repeatable cloud foundation aligned with **SOC 2 / ISO 27001-style** security expectations.

---

## High-Level Architecture

The platform is organized around a **multi-account AWS architecture** with a centralized control plane and isolated workload environments.

Each account has its own state bucket and CMK. The bootstrap sequence below is repeated per account; it does not create one shared bucket containing all five accounts' state.

```text
Manual-First State Bootstrap
    |
    v
Create S3 State Bucket and State CMK
    |
    v
migrate-state-stack.sh
    |
    v
Remote S3 State with Native Lockfiles
    |
    +--> bootstrap/control_plane/state
    +--> bootstrap/security_operations/state
    +--> bootstrap/dev/state
    +--> bootstrap/staging/state
    +--> bootstrap/prod/state

GitHub Actions
    |
    | OIDC
    v
GitHub Plan / Apply IAM Roles
    |
    v
Terraform Stacks
    |
    +--> bootstrap/control_plane
    |       +--> account
    |       +--> organizations
    |       +--> identity_center
    |
    +--> bootstrap/security_operations
    |       +--> account
    |       +--> security_services
    |
    +--> bootstrap/dev/account
    +--> bootstrap/staging/account
    +--> bootstrap/prod/account
    |
    +--> environments/dev
    +--> environments/staging
    +--> environments/prod
```

At a high level:

- The **control plane** manages AWS Organizations structure, centralized identity, and organization-level prerequisites for delegated security administration.
- The dedicated **security-operations account** is the delegated administrator for centralized Security Hub CSPM, GuardDuty, and Security Hub V2 governance.
- Each **state substack** is initialized and applied locally first so it can create its S3 state bucket and KMS key.
- The state-stack migration helper then materializes the ignored active backend configuration from `backend.tf.migrated.example`, migrates the state into S3, and verifies the remote state.
- Each **account substack** creates the GitHub OIDC roles used by CI/CD for that account/environment.
- Each **environment stack** deploys the workload-local security baseline into its dedicated AWS account while deferring centrally governed services to `security-operations`.
- GitHub Actions uses OIDC to assume environment-specific roles.
- Evidence workflows use the applicable Plan role for non-mutating workload checks; the bootstrap/control-plane workflows also materialize local state-stack backend files. A Plan role is not an IAM read-only guarantee.
- IAM Identity Center provides centralized human access to workload and security-operations accounts.
- EventBridge, Security Hub, Lambda, and SNS provide event-driven detection and response.

## Account Model

The architecture separates platform responsibilities across multiple AWS accounts.

```text
control-plane account (AWS Organizations management account)
    |
    +--> AWS Organizations
    +--> IAM Identity Center
    +--> Control-plane Terraform state
    +--> Control-plane GitHub OIDC roles
    +--> Central-security organization prerequisites

Security OU
    |
    +--> security-operations account
            +--> Delegated Security Hub CSPM administration
            +--> Delegated GuardDuty administration
            +--> Security Hub V2 organization policy management
            +--> Security-operations Terraform state and OIDC roles

Workloads OU
    |
    +--> NonProd
    |       +--> dev
    |       +--> staging
    |
    +--> Prod
            +--> prod
```

This model provides:

- Environment isolation
- Reduced blast radius
- A dedicated security administration boundary outside workload accounts
- Separate Terraform state per account/environment
- Cleaner access and governance boundaries
- Production-aligned account segmentation
- Profile-driven Multi-AZ workload topology in one service Region; cross-Region replication and failover are not implemented

---

## Control Plane

The control plane is deployed in the bootstrap/control-plane account and manages organization-wide platform foundations.

Located at:

```text
bootstrap/control_plane
```

The control plane consists of four substacks:

| Substack | Purpose |
| --------- | --------- |
| `state` | Creates the control-plane state bucket and CMK, then stores its own state in that remote backend after migration |
| `account` | Creates GitHub OIDC roles used by CI/CD |
| `organizations` | Manages the Organization/OU structure, delegated-administrator prerequisites, and Security Hub V2 organization-policy prerequisites; existing member-account placement is an adoption prerequisite checked by validation |
| `identity_center` | Manages IAM Identity Center groups, permission sets, and account assignments for workload and security-operations accounts |

The control plane does **not** deploy application or workload infrastructure.

Its purpose is to define:

- How accounts are organized
- Which account is delegated to administer centralized security services
- How humans access workload and security-operations accounts
- How GitHub Actions authenticates to AWS
- How Terraform state is stored for control-plane resources

The control plane owns organization-level prerequisites such as Security Hub and GuardDuty trusted service access, delegated-administrator registration, the `SECURITYHUB_POLICY` policy type, and the management-account resources required for Security Hub V2 organization policy management. The delegated-administrator-side service configuration is intentionally owned by `bootstrap/security_operations/security_services`.

---

## Workload Environments

Workload environments are deployed from:

```text
environments/dev
environments/staging
environments/prod
```

Each environment is deployed into its own AWS account and contains the `baseline` infrastructure.

Depending on the selected `deployment_profile` and `egress_mode`, each environment may deploy different cost/security combinations.

Environment stacks can include:

- VPC and subnet segmentation
- Deployment profile and egress mode resolution
- AWS Network Firewall, when enabled by egress mode
- NAT Gateways, when required by egress mode
- VPC endpoints
- Dedicated VPC endpoint subnets
- EC2 workloads
- One shared ECS cluster for long-running Fargate services and standalone jobs
- Dedicated job security groups with optional private database access
- Configurable GuardDuty Fargate Runtime Monitoring enrollment and live coverage validation
- KMS-encrypted ECR repositories and a conditional shared HTTPS Application Load Balancer
- S3 buckets
- KMS keys
- CloudTrail
- CloudWatch
- AWS Config, when enabled by profile or override
- Workload-local Security Hub CSPM, GuardDuty, and Security Hub V2 resources only when local ownership is explicitly enabled
- Inspector, when enabled by profile
- EventBridge rules
- Lambda automation
- SNS topics
- Backup and patch management resources

In the centralized multi-account deployment, `dev`, `staging`, and `prod` set `manage_securityhub_cspm_locally = false`, `manage_guardduty_locally = false`, and `manage_securityhub_v2_locally = false`. AWS Config, Inspector, workload logging, remediation, and response automation remain workload-local.

Workload environments have separate Terraform roots and state; their ordinary lifecycle does not destroy the centralized security-services root. This is not dependency-free teardown: optional Identity Center attachments must be handled. Protected retirement and durable cleanup support `dev`, `staging`, and `prod` when the deployed profile is `production` and all guards and approvals are satisfied.

---

## Compute Launch and First-Boot Readiness

The compute security group must exist before the standalone `security_policy` module can create rules that reference it. EC2 launch is delayed with resource-level readiness dependencies rather than a broad module dependency:

```text
aws_security_group.compute                 Interface VPC Endpoints
        |                                          |
        v                                          v
security_policy security-group rules       interface_endpoint_ids
        |                                          |
        v                                          v
compute_sg_rule_ids                         compute_vpc_endpoints_ready
        |                                          |
        v                                          |
compute_security_policy_ready                      |
        |                                          |
        +-------------------+----------------------+
                            |
                            v
                    aws_instance.ec2
                            |
                            v
                    cloud-init bootstrap
```

The security-policy readiness object covers endpoint, database, and conditional public HTTPS security-group rule IDs. The endpoint readiness object requires Terraform-managed Interface VPC Endpoints to exist before EC2 launches.

The endpoint set includes `guardduty-data`. Creating that endpoint before eligible EC2 instances allows GuardDuty Runtime Monitoring to use the Terraform-managed endpoint instead of introducing a GuardDuty-managed endpoint and security group outside the workload dependency graph.

## ECS/Fargate Application Runtime

The foundation provides a shared ECS cluster, KMS-encrypted ECR repositories and private networking for two [Fargate deployment patterns](ecs-runtime-design.md#standalone-jobs-and-state-ownership). EC2 remains available for workloads that need a host.

### Standalone jobs

Use a job for work that runs to completion. The foundation creates a security group for each `ecs_job_networks` entry and permits database access only when requested. The `ecs_job_handoffs` map selects repository keys by job name. The foundation exports the selected references in `ecs_job_foundations`, with database metadata only for jobs that have database access.

The [synthetic dev application](../applications/synthetic/dev/README.md) accepts either or both job entries without reading foundation state. Both use one image digest. `synthetic-version` overrides the primary entry point to run `psql --version`. `synthetic-db` uses the image defaults and requires a restricted database secret ARN. One application state owns each job's task definition, role pair, execution policy and encrypted log group.

A trusted operator can submit any deployed job's `ecs_job_launches` request to ECS on demand. The optional [`job_schedules` map](../applications/synthetic/dev/README.md#choose-schedules-for-deployed-jobs) selects deployed jobs for native EventBridge Scheduler. Each entry adds a schedule, dedicated group, invocation role and policy, and encrypted SQS dead-letter queue to application state. Schedules default to disabled. An enabled schedule targets the same cluster, exact revision and private network as the job's manual request.

[Disable schedules and drain tasks](../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks) before removing the application. Keep the foundation's networks, repository, database and keys available until all dependent jobs are retired.

### Long-running services

Use a service when ECS should maintain a desired task count. Choose one [lifecycle owner](design-principles.md#27-application-agnostic-saas-hosting) for each service, even when the same engineer operates both layers.

**Application-owned services** use selected foundation references from `ecs_service_foundations`. The [synthetic HTTP service](../applications/synthetic/dev/SERVICE.md) keeps its service, task definition, IAM roles, log group, task security group and connectivity rules in application state. The application can release and retire the service independently while the foundation retains the shared cluster and ECR repository.

**Foundation-managed services** use the foundation's canonical `ecs_services` map. Registering a service with `image_digest = null` provisions its ECR repository without the runtime. Selecting an immutable digest adds the service resources to foundation state. The following diagram shows this path.

```text
registered service (image_digest = null)
  -> ECR repository exists
  -> no per-service ECS runtime

selected immutable digest
  -> task execution/task IAM roles
  -> task security group
  -> /aws/ecs/<name-prefix>/<service> log group
  -> task definition
  -> ECS service
  -> optional ALB routing
```

Both services and jobs use `awsvpc` in compute-private subnets with no public IP and a dedicated security group per workload. Private ECR API and registry traffic uses the `ecr.api` and `ecr.dkr` Interface Endpoints. ECR image layers use the S3 Gateway Endpoint. Services can receive traffic through a shared internet-facing HTTPS ALB in `ingress_public` subnets. NAT Gateways use the separate `egress_public` subnets.

The ALB terminates frontend TLS. Task target groups and their health checks use HTTP. With an ingress ALB, baseline can enable protected S3 access logging (default on in production) and a regional AWS WAF Web ACL (disabled by default). WAF offers Common/Known Bad Inputs managed groups in reviewed Count/Enforce modes. Applications still need their own authentication.

Service tasks support a primary container and [optional sidecars](../modules/ecs_service/README.md#multi-container-configuration). GuardDuty manages its own agent separately.

Task images are constructed only from the managed repository URL and a reviewed immutable digest:

```text
<repository_url>@sha256:<digest>
```

For foundation-managed services, the `Deploy Application` workflow uses a dedicated Image Publisher OIDC role to publish to ECR and resolve the digest. A separate GitHub-only release job updates the selected service digest and opens a release PR. After merge, apply the reviewed foundation plan and check service convergence. Application-owned services select the published digest in their own application configuration. Terraform never builds or pushes images.

Service launch uses resource-granular readiness instead of broad module dependencies: execution-policy IDs and cross-component security-policy rule IDs feed readiness checkpoints, and only ECS service launch waits on them.

The service module owns service security groups and the networking module owns job security groups. For foundation-managed services and job networks, cross-component rules reside in `modules/networking/security_policy`. Service database and ALB rules follow the deployable service configuration. Job database rules follow each job's `database_access` setting independently. The [synthetic service network](../applications/synthetic/dev/service_network/main.tf) manages its own connectivity rules, including one ingress rule on the foundation-owned endpoint security group.

### ECS scaling and deployment ownership

The canonical `scaling` object defines ownership of ECS desired capacity. With `scaling = null`, Terraform owns the service's `desired_count` exactly. With scaling configured, `desired_count` is bootstrap capacity only; Application Auto Scaling owns subsequent live desired-count changes within the configured minimum and maximum. Separate fixed and autoscaled ECS resources preserve this ownership boundary so Terraform does not undo legitimate runtime scaling.

The runtime retains the target-tracking-only scaling model. Services may target average ECS CPU, average ECS memory, and—when ingress exists—ALB requests per target. The ALB request resource label is constructed from Terraform-owned ALB and target-group ARN suffix outputs instead of being recreated from resource names by validation scripts.

Canonical deployment settings control ECS minimum healthy percentage, maximum percentage, and task-startup health-check grace period. The grace period applies to unhealthy load-balancer, VPC Lattice, and container health checks. Deployment circuit breaking with rollback remains enabled.

Terraform-owned operational notification alarms are separate from AWS-managed target-tracking alarms. For its own deployable services, the foundation configures task-deficit monitoring when Container Insights is enabled and ALB unhealthy-target monitoring for services with ingress. Both use the SecOps notification path for ALARM and OK transitions. Application owners [verify their own services](../applications/synthetic/dev/SERVICE.md#verify-the-running-service) separately.

The ECS cluster also owns its Container Insights performance log group at `/aws/ecs/containerinsights/<cluster-name>/performance` when Container Insights is enabled. Service logs and the performance log group use the effective retention policy and workload logs CMK according to their resource ownership.

Normal production requires each deployable fixed-count service to declare `desired_count >= 2`, or each autoscaled service to declare `min_capacity >= 2`. Production explicitly enables AZ rebalancing. The shipped production `test` registration chooses three tasks, but three AZs do not impose a universal three-task floor or prove one task per AZ. Live placement must be captured separately when that is an acceptance criterion.

The normal runtime validator also requires production deployment minimum healthy percent `100` and maximum percent at least `200`; the general Terraform input validation is broader. During retirement, use the dedicated retirement gates rather than requiring the normal production availability validator to accept zero capacity.

### v1.12.0 application runtime extensions

The canonical service interface includes `task_role_managed_policy_arns = []`
and `health_check = null` as opt-out defaults. Baseline filters null-digest
registrations before creating task roles, managed-policy attachments, or ECS
services. Application-owned approved AWS-managed or same-account policy ARNs
attach only to the task role; execution-role image/log/startup-secret authority
is separate. Both fixed and autoscaled ECS services wait for configured attachment
readiness. The IAM validator compares exact attachment identities, not policy contents.

An enabled health check is rendered into the essential application container's
`healthCheck`. Native-health validation uses bounded polling before strict service
rollout checks and operates independently of ALB ingress and GuardDuty. Zero
capacity is a skip. Existing ALB HTTP target checks and deployment grace remain
separate controls; none proves business transaction correctness.

The optional regional endpoint is shared workload infrastructure, not part of an
individual service's IAM contract. Existing task/compute SG relationships provide
TCP/443 admission to the endpoint tier; private DNS/TLS connectivity does not
prove service authorization or inference. See the [runtime design](ecs-runtime-design.md)
and [validation checklist](validation-checklist.md).

### GuardDuty Fargate Runtime Monitoring

The GuardDuty Runtime Monitoring contract preserves Terraform ownership of workload infrastructure.

The organization-level policy is owned by `bootstrap/security_operations/security_services`:

```text
RUNTIME_MONITORING           = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT         = ALL
EKS_ADDON_MANAGEMENT         = NONE
```

The workload foundation resolves `enable_fargate_runtime_monitoring` once for the shared ECS cluster. An omitted or `null` value uses the [profile defaults](#deployment-profiles). An explicit boolean overrides any profile. The organization policy and EC2 agent management remain unchanged.

| Effective setting | ECS cluster tag | Additional execution-role access |
| --- | --- | --- |
| Enabled | `GuardDutyManaged=true` | Pull from the exact regional GuardDuty agent ECR repository |
| Disabled | `GuardDutyManaged=false` | No GuardDuty agent repository access |

Application image permissions remain independently scoped. The foundation supplies the optional agent repository ARN to independently managed services and jobs through their [foundation outputs](../baseline/outputs.tf).

GuardDuty service-manages the injected runtime agent. Terraform intentionally does not add that container to the canonical application task definition. For protected running tasks, live validation accepts either `aws-gd-agent` or an AWS-generated `aws-guardduty-agent-<suffix>` container name, requires exactly one injected agent, and requires it to be `RUNNING`.

The private runtime path remains Terraform-owned:

```text
ECS task security group
  -> ecr.api / ecr.dkr Interface Endpoints
  -> S3 Gateway Endpoint
  -> guardduty-data Interface Endpoint
```

GuardDuty coverage is validated through the workload detector's coverage API. When protected services have running tasks, the matching cluster record must report `AUTO_MANAGED`, `HEALTHY`, and no unresolved issues. With no deployable services, or no running protected tasks, this health requirement is not exercised; a passing empty-runtime check is not evidence of agent instrumentation.

A Terraform-owned EventBridge rule on the default bus routes both GuardDuty Runtime Protection unhealthy and healthy ECS coverage-state changes to the existing SecOps SNS topic. The target uses the shared EventBridge security-notification DLQ, three retry attempts, and a one-hour maximum event age. This is a visibility/notification path, not automatic Fargate containment.

## Deployment Profiles

The baseline supports deployment profiles that set environment-appropriate defaults.

Profiles are intended to provide a clear cost/security posture while still allowing explicit overrides.

| `deployment_profile` | Default `egress_mode` | AWS Config | Backup | Inspector | GuardDuty Fargate Runtime Monitoring | CloudWatch retention | Intended use |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| `production` | `network_firewall` | Enabled | Enabled | Enabled | Enabled | 90 days | Full security baseline for sensitive workloads |
| `development` | `nat_only` | Enabled | Disabled | Enabled | Enabled | 30 days | Lower-cost development and testing with production-aligned runtime detection |
| `minimal` | `vpc_endpoints_only` | Disabled | Disabled | Disabled | Disabled | 14 days | Lowest-cost/private AWS-only testing |

Profiles combine overridable defaults with enforced policy. Egress, Config, Backup, Inspector, and retention have the overrides exposed by the relevant caller, but production RDS Multi-AZ and production lifecycle rules are not arbitrary cost toggles. All three workload roots forward `enable_fargate_runtime_monitoring` to the baseline. Inspect the selected root's inputs as well as the reusable baseline; not every baseline input is exposed by every root.

For example:

```hcl
deployment_profile = "development"
egress_mode        = "network_firewall"
```

This allows a development environment to use the production-style egress inspection path when needed.

---

## Egress Modes

The baseline supports configurable egress modes for private compute subnet routing.

| `egress_mode` | Network Firewall | NAT Gateway | Compute private default route | Intended use |
| --- | ---: | ---: | --- | --- |
| `network_firewall` | Yes | Yes | `0.0.0.0/0` to Network Firewall endpoint | Production / sensitive workloads |
| `nat_only` | No | Yes | `0.0.0.0/0` to NAT Gateway | Lower-cost dev/staging |
| `vpc_endpoints_only` | No | No | No default route | Private AWS-only / minimal testing |

When `egress_mode = "auto"`, the effective egress mode is selected from the `deployment_profile`.

Important:

When `egress_mode = "vpc_endpoints_only"`, Network Firewall and NAT Gateways are not deployed, and compute private subnets do not receive a default internet route. This mode is intended for AWS-private testing or workloads that do not require external package repositories or third-party internet access. EC2 user data package installation may fail unless package access is provided another way.

---

## Core Design Principles

The `baseline` is designed around the following principles:

- Private-by-default infrastructure
- Multi-account isolation
- Centralized identity
- No long-lived CI/CD credentials
- Centralized visibility
- Detection integrity
- Controlled egress
- Configurable cost/security profiles
- Automated containment
- Human-approved recovery
- Encrypted, versioned logging with explicitly documented retention and deletion limits
- Least-privilege access

These principles guide the structure of the Terraform modules, account layout, IAM model, deployment profiles, egress modes, and security automation workflows.

Automatic containment currently applies to the established EC2 isolation workflow. ECS/Fargate has runtime detection and coverage visibility, but automatic ECS/Fargate containment remains outside the implemented scope.

---

## Networking Architecture

Each workload environment is deployed into a segmented VPC.

### CIDR and Availability Zone contract

The baseline accepts a canonical IPv4 `/16` through `main_vpc_cidr`, defaulting to `10.0.0.0/16`. With `subnet_cidrs = null`, it derives `/24` subnet families using `cidrsubnet(main_vpc_cidr, 8, netnum)` rather than fixed `10.0.*` addresses.

Production defaults to the first three sorted eligible Availability Zones; development/minimal default to two. Eligibility comes from the provider Region's `aws_availability_zones` query filtered to `opt-in-status = opt-in-not-required`. Explicit AZs must be unique and in that queried set. Additional AZs require an explicit seven-family CIDR map with one contained, non-overlapping canonical `/24` per AZ.

| Subnet family | Production netnums | Development/minimal netnums |
| --- | --- | --- |
| `egress_public` | `0, 1, 2` | `0, 1` |
| `ingress_public` | `3, 4, 5` | `2, 3` |
| `compute_private` | `16, 17, 18` | `16, 17` |
| `data_private` | `32, 33, 34` | `32, 33` |
| `serverless_private` | `48, 49, 50` | `48, 49` |
| `firewall_private` | `64, 65, 66` | `64, 65` |
| `endpoint_private` | `128, 129, 130` | `128, 129` |

These rules belong to baseline composition and validation; the lower-level networking module consumes the resolved AZ/CIDR lists. Changing the CIDR, AZ order, or subnet layout of an existing deployment is not a promised in-place migration. Review the real Terraform plan and data-migration requirements before making such a change.

Sources: [baseline variables](../baseline/variables.tf), [baseline locals](../baseline/locals.tf), and [networking reference](../modules/networking/README.md).

The VPC uses seven subnet families:

- Ingress-public subnets for internet-facing ALB placement
- Egress-public subnets for NAT Gateway placement
- Private compute subnets
- Private data subnets
- Private serverless subnets
- Private firewall subnets
- Private VPC endpoint subnets

The two public roles are separate routing domains: ALB ingress must remain VPC-local to private targets, while NAT return routing may traverse Network Firewall in `network_firewall` mode.

Application and compute workloads are placed in private subnets and do not receive public IP addresses.

For production-style inspected egress, the outbound path is AZ-local:

```text
Compute-private subnet
    |
    v
same-AZ Network Firewall endpoint
    |
    v
Firewall-private route table
    |
    v
same-AZ NAT Gateway in egress-public
    |
    v
Internet Gateway
    |
    v
Internet
```

The return path remains symmetric:

```text
Internet
    |
    v
same-AZ NAT Gateway in egress-public
    |
    v
Egress-public route table
    |
    v
same-AZ Network Firewall endpoint
    |
    v
Compute-private subnet
```

ALB ingress uses the separate `ingress_public` route-table family and reaches ECS targets through VPC-local routing; ingress-public route tables do not contain compute-private routes through Network Firewall.

For lower-cost development egress, the typical outbound path is:

```text
Compute-private subnet
    |
    v
same-AZ NAT Gateway in egress-public
    |
    v
Internet Gateway
    |
    v
Internet
```

For private AWS-only operation, compute private subnets do not receive a default internet route and rely on VPC endpoints for supported AWS service access.

---

## Controlled Egress

Outbound access is intentionally restricted and routed through controlled paths.

The baseline supports:

- AWS Network Firewall for egress inspection
- NAT Gateway for address translation on the configured internet path; NAT is not a destination allowlist
- VPC endpoints for AWS service access
- Route table segmentation
- Security group restrictions
- Deployment profile-based cost/security defaults
- Egress mode overrides per environment

Where possible, access to AWS services should occur through VPC endpoints instead of public internet paths.

This reduces unnecessary internet exposure and improves control over workload communication.

### Network Firewall Mode

When the effective egress mode is `network_firewall`, private compute traffic is routed through the same-AZ AWS Network Firewall endpoint before reaching the same-AZ NAT Gateway in `egress_public`; the `egress_public` return route sends the same compute CIDR back through that firewall endpoint.

```text
Compute-private
    |
    v
same-AZ Network Firewall endpoint
    |
    v
Firewall-private
    |
    v
same-AZ NAT Gateway in egress-public
    |
    v
Internet Gateway
```

This provides workload-local HTTP-host/TLS-SNI domain filtering on the configured compute internet-egress path. It does not decrypt TLS or inspect ALB-to-task, VPC-local, or endpoint traffic merely because the firewall exists. Native firewall deletion protection follows production retirement intent; policy-change and subnet-change protection remain `false`.

### NAT-Only Mode

When the effective egress mode is `nat_only`, Network Firewall is not deployed and private compute traffic routes directly to the same-AZ NAT Gateway in `egress_public`.

```text
Compute-private
    |
    v
same-AZ NAT Gateway in egress-public
    |
    v
Internet Gateway
```

This mode is intended for lower-cost development and staging environments where full egress inspection is not required.

### VPC-Endpoints-Only Mode

When the effective egress mode is `vpc_endpoints_only`, neither Network Firewall nor NAT Gateway is deployed.

```text
Private Compute Subnets
    |
    v
VPC Endpoints for supported AWS services
```

This mode is intended for minimal/private testing and workloads that do not require general internet access.

---

## VPC Endpoints

VPC endpoints are used to reduce dependency on public internet access for AWS service communication.

The baseline deploys Interface VPC Endpoints into dedicated private endpoint subnets.

These endpoint subnets:

- Are separate from compute, data, serverless, firewall, ingress-public, and egress-public subnets
- Have their own route tables
- Do not require a default internet route
- Host Interface Endpoint ENIs
- Allow workloads to reach supported AWS services over private VPC-local paths

The current Interface Endpoint set includes:

- STS
- SQS
- CloudWatch Logs
- Systems Manager
- SSM Messages
- Secrets Manager
- KMS
- AWS Config
- SNS
- EC2
- Amazon ECR API (`ecr.api`)
- Amazon ECR Docker Registry (`ecr.dkr`)
- EventBridge
- Security Hub
- Lambda
- GuardDuty Runtime Monitoring (`guardduty-data`)

Interface Endpoints are placed in dedicated endpoint private subnets, while the S3 Gateway Endpoint is associated with the private route tables that need S3 access.

The baseline supplies exactly the endpoint-private, compute-private, and serverless-private route-table sets to the S3 Gateway Endpoint. It does not associate data-private or public route tables. The 16 mandatory Interface Endpoints remain present across profiles, including `guardduty-data` in minimal. In v1.12.0, `additional_interface_endpoint_services` defaults to `[]` and can add only `bedrock-runtime`; this reuses the shared SG and endpoint-private subnets, with private DNS enabled and additional AWS charges. Existing service-keyed endpoint addresses remain unchanged. The baseline does not configure custom endpoint-policy documents; network reachability, security-group admission, and IAM authorization remain distinct.

Private ECR image pulls for the implemented Fargate runtime use the `ecr.api` and `ecr.dkr` Interface Endpoints. ECR image layers use the existing S3 Gateway Endpoint.

The `guardduty-data` endpoint is intentionally Terraform-managed for GuardDuty Runtime Monitoring across eligible EC2 and ECS/Fargate workloads. EC2 launch readiness consumes the Terraform endpoint IDs, and ECS task security policy allows HTTPS to the shared Interface Endpoint security group. Keeping this endpoint pre-created avoids a duplicate GuardDuty-managed endpoint/security group and keeps endpoint placement, validation, and destroy ordering inside the Terraform graph.

---

## Identity and Access Architecture

Human access is managed through IAM Identity Center in the control plane.

The Identity Center stack manages:

- Groups
- Permission sets
- Account assignments

Required groups include:

```text
SecOps-Operator-Dev
SecOps-Operator-Staging
SecOps-Operator-Prod
SecOps-Administrator
```

Additional customer workforce identities and their assignments are managed outside the baseline.

The access model separates operational duties:

| Role | Purpose |
| ----- | --------- |
| SecOps-Operator | Submit approved rollback events in a workload account |
| AccountAdministrator (optional) | Account-wide `AdministratorAccess` in each configured workload account, with one-hour sessions |
| SecOps-Administrator | Administrative access to the centralized security-operations account |
| Break-glass admin | Emergency administrative access |

`SecOps-Operator` submits rollback events without direct EC2 mutation or Lambda invocation authority. The control-plane caller and workload automation use the same prefixed bus identity; the bus policy allows `custom.rollback` from matching IAM Identity Center Operator roles and explicitly denies other publishers. The separate security-operations account requires `SecOps-Administrator` and disables `SecOps-Operator`. The handler does not authenticate approver/ticket metadata.

---

## CI/CD Architecture

GitHub Actions authenticates to AWS with short-lived OIDC credentials. Workload environments have separate Plan and Apply roles, and image publication adds a third Image Publisher role with a narrower ECR-only authority boundary.

```text
<env>-plan  -> workload Plan role
<env>       -> protected workload Apply role
allowed branch -> workload Image Publisher role
```

Each [GitHub OIDC trust policy](../modules/platform_github_iam/README.md#oidc-trust-selection) uses the GitHub owner login and repository name together with their immutable numeric IDs. A rename changes the subject even if the IDs remain stable.

The publisher role uses exact branch-based trust. The `publish-image` job therefore does not declare a GitHub Environment; doing so would change the OIDC subject. That job has `id-token: write` and `contents: read`, while the separate release/PR job has repository write permissions but no AWS credentials or OIDC token.

The standalone `Terraform Plan` workflow is informational/review CI. It does not create the binary plan used by Apply. `Terraform Apply` contains its own internal Plan job, which creates the saved binary plan, readable plan, metadata, and checksum. After protected-environment approval, the Apply job verifies and applies that exact artifact without replanning.

Workload Plan/Apply paths validate `DEPLOYMENT_PROFILE` and fail closed if it is missing or invalid. Workload Plan environments also validate `ISOLATION_ALLOWED` before planning.

The publisher uses the Amazon ECR Docker Credential Helper, a temporary helper-only Docker configuration for `docker push`, and `AWS_ECR_DISABLE_CACHE=true`. It does not run `docker login` in this path. This does not scrub pre-existing Docker credentials or establish that tokens never exist in process memory. See the [deployment tooling reference](../scripts/deployment/README.md).

Layer-specific evidence workflows read deployed workload/control configuration and write local reports. Their Plan roles also have state-object/KMS permissions; the workload Plan policy is not equivalent to a general read-only IAM policy. The Apply role has broad account administration authority. OIDC and protected environments limit authentication and workflow entry, not every permission available after assumption. Required reviewers must be configured in GitHub; `environment:` in YAML does not itself prove a human approval rule exists.

## Production retirement architecture

Normal production retains RDS/ALB/Network Firewall native deletion protection and disables ECR/ECS force deletion and Backup-vault force destruction. `production_retirement_mode=true` derives zero ECS capacity and relaxes only the native deletion protections needed for intentional retirement. RDS final snapshots and retained automated-backup intent remain in force.

The implemented workflow separates the following operations:

```text
Stage-1 saved plan and non-destructive-action guard
  -> protected workload Apply
  -> read-only durable-data inventory
  -> Destroy preflight and retirement convergence
  -> separately approved ECR/Backup data cleanup
  -> live retirement readiness
  -> saved workload destroy plan
  -> final workload-destroy approval
  -> artifact verification, readiness recheck, exact saved-plan apply
```

The complete durable-cleanup path is `prod`-only. Production Destroy requires `delete_durable_retirement_data=true` even when the scoped inventory is empty. Cleanup re-inventories at execution time; its item list is not the exact-plan Terraform artifact. Rejecting a later approval does not undo earlier data deletion. Readiness proves actual ECS desired/running/pending counts and scaling bounds, not just zero-valued Terraform intent.

Apply and Destroy share the workload-scoped concurrency key, but this does not serialize every separate Identity Center, account, publication, or evidence workflow. Coordinate those operations. Account/state decommissioning remains separate and is not automatically authorized by workload retirement.

The [production retirement runbook](production-retirement.md) is the operational authority; the architecture summary is not a substitute for its review and recovery steps.

## Terraform State Architecture

Terraform state is separated by account, environment, and substack.

The `state` substacks are special bootstrap stacks because they create the S3 bucket and KMS key that will ultimately store their own state. They therefore use a two-phase lifecycle.

### Phase 1: Initial local bootstrap

A new state stack has no active `backend.tf`. Terraform is initialized and applied locally so the stack can create:

- the S3 state bucket
- the customer-managed KMS key for state encryption
- the bucket security, versioning, encryption, and access controls

The repository tracks the post-migration backend configuration as:

```text
backend.tf.migrated.example
```

Terraform ignores that filename during the initial local bootstrap.

### Phase 2: Remote-state migration

After the state resources exist, the operator runs:

The following example selects `dev`; use the matching profile/account and one supported target. For this backend-centric helper, unset an inherited service `AWS_REGION` or explicitly set it to the backend template's Region. It rejects a mismatch.

```bash
AWS_PROFILE="<profile>" \
EXPECTED_ACCOUNT_ID="<account-id>" \
./scripts/bootstrap/migrate-state-stack.sh "dev"
```

The helper:

- validates the AWS identity and optional expected account ID
- confirms the backend template bucket matches `tf_state_bucket_name`
- saves pre-migration state backups outside the repository
- refuses a destination object that its lookup identifies as existing; an access-denied lookup is not independent proof that a key is unused
- copies `backend.tf.migrated.example` to the ignored active `backend.tf`
- passes the local `tf_state_bucket_cmk_arn` output as `kms_key_id` during interactive `terraform init -migrate-state`
- verifies the S3 object, `terraform state pull`, outputs, and resource addresses

The active `backend.tf` remains local and ignored by Git. GitHub evidence workflows materialize the same file from the tracked template at runtime.

### Remote state layout

Each account has its own `<cloud_name>-<environment>-state` bucket. For example, the dev foundation uses `anchorplane-dev-state` and the staging foundation uses `anchorplane-staging-state`. Both use `foundation.tfstate` because the bucket already identifies the environment.

| Terraform root | Accounts | Default-workspace object key |
| --- | --- | --- |
| `bootstrap/<target>/state` after migration | All five | `bootstrap/backend.tfstate` |
| `bootstrap/<target>/account` | All five | `bootstrap/account.tfstate` |
| `bootstrap/control_plane/organizations` | Control plane | `bootstrap/organizations.tfstate` |
| `bootstrap/control_plane/identity_center` | Control plane | `bootstrap/identity-center.tfstate` |
| `bootstrap/security_operations/security_services` | Security operations | `bootstrap/security-services.tfstate` |
| `environments/<env>` | Dev, staging, prod | `foundation.tfstate` |
| `applications/synthetic/dev` | Dev | `applications/synthetic.tfstate` |

For `<target>`, use the directory name `control_plane`, `security_operations`, `dev`, `staging` or `prod`. The two administrative bucket names use hyphens. See the [bucket inventory and verification procedure](terraform-state-encryption.md#verify-an-existing-backend).

The dev foundation and synthetic application share the bucket and state CMK. Each root owns its resources, state object and lock independently. Scope backend access to the objects each operator needs.

Each S3 backend receives the full ARN of its account's state CMK during initialization. The [bucket policy](../modules/state/README.md#bucket-policy-controls) requires explicit SSE-KMS with that key on state and lock writes. Existing object versions keep their original encryption until separately updated.

All remote-backed stacks use S3 native locking with:

```hcl
use_lockfile = true
```

Distinct keys prevent collisions within a bucket. IAM permissions and cross-root dependencies still need coordination. The state bucket and CMK have literal `prevent_destroy=true` guards. Move active state to an independent backend before any approved teardown of the state resources. The guards remain in effect after that move and during workload retirement.

### Service Region, state Region, and toolchain

The workload/account providers use `primary_region`; the baseline/account postconditions reject disagreement with the actual provider Region. State-root providers instead use `state_region` for the bucket and CMK. S3 backend `region` is a separate literal backend setting. Changing one does not migrate or rewrite the others.

Workload validators resolve the deployed `primary_region` output and reject a supplied `AWS_REGION` mismatch. Bootstrap/control-plane/security-operations entry points require explicit service `AWS_REGION`; backend-specific checks use the separately resolved state Region. Region authority is not evidence of cross-Region replication, failover, or broad regional qualification.

All deployment roots pin Terraform `1.17.3` and the AWS provider `6.75.0`. The dev, staging and prod workload roots also pin Random `3.9.1` and Time `0.14.2`. Their lockfiles select Archive `2.8.1` for the modules that package Lambda code.

Reusable modules declare minimum supported versions. Use each root's provider requirements and committed `.terraform.lock.hcl` file to reproduce its provider selections and verify package checksums. These pins do not freeze every runner package, action tag, base image, or external service. See the [quickstart](quickstart.md) and [state-module reference](../modules/state/README.md).

## Centralized Logging

Operational and security telemetry includes CloudTrail, AWS Config, VPC Flow Logs, CloudWatch Logs, Lambda logs, Network Firewall flow/alert logs when enabled, ECS application logs, and ECS Container Insights performance logs.

Deployable ECS services use Terraform-owned application log groups under:

```text
/aws/ecs/<name-prefix>/<service>
```

When Container Insights is enabled, `modules/ecs_cluster` owns:

```text
/aws/ecs/containerinsights/<cluster-name>/performance
```

Both ECS log paths follow the effective workload CloudWatch retention policy and use the workload logs CMK where configured. Runtime validation compares the resource-backed expected names, retention, and KMS identity to live AWS state.

CloudWatch retention is profile-aware by default:

| `deployment_profile` | Default CloudWatch retention |
| --- | ---: |
| `production` | 90 days |
| `development` | 30 days |
| `minimal` | 14 days |

ALB access logging uses a distinct protected SSE-S3 bucket when enabled, not the centralized SSE-KMS log bucket. Logs are best-effort and may contain request details; S3 Lifecycle is not Object Lock. Retain retrieved request-correlated log evidence separately.

Long-term centralized log storage remains encrypted, versioned, lifecycle-managed, and access-restricted. These controls support monitoring continuity, incident response, and audit-readiness evidence without representing the platform as independently certified.

Here, centralized log storage is a bucket within each workload account, not a separate cross-account log-archive service. The logs bucket has `object_lock_enabled=false`, `force_destroy=true`, and `prevent_destroy=false` in every profile. The 2555-day lifecycle expiration policy is not WORM retention or a guarantee that logs survive workload destruction. Review retention/export obligations before retirement; the [storage reference](../modules/storage/README.md) documents the actual limits.

## Centralized Security Governance

Organization-wide security ownership is split deliberately between the AWS Organizations management account and the delegated security administrator.

The control-plane `organizations` stack owns the organization-level prerequisites:

- Security Hub and GuardDuty trusted service access
- GuardDuty Malware Protection trusted service access
- Security Hub and GuardDuty delegated-administrator registration
- `SECURITYHUB_POLICY` enablement
- the management-account service-linked and delegation resources required for Security Hub V2 organization policy management

The `bootstrap/security_operations/security_services` stack owns the delegated-administrator-side configuration:

- Security Hub CSPM enablement, finding aggregation, CENTRAL organization configuration, and per-workload configuration policies/associations
- GuardDuty administrator detector discovery, organization member enrollment, and organization protection plans
- GuardDuty Runtime Monitoring with both EC2 and ECS/Fargate automated agent management enabled and EKS add-on management disabled
- Security Hub V2 enablement in `security-operations`
- a Security Hub V2 organization policy attached to the `Workloads` OU for the primary Region

Workload Terraform defers local Security Hub CSPM, GuardDuty, and Security Hub V2 ownership when this centralized model is enabled. AWS Config, Inspector, deterministic remediation, and workload response automation remain local to each workload account.

The current Security Hub V2 design is primary-Region organization policy governance; it does not add a separate Security Hub V2 finding aggregator.

---

## Detection Layer

Continuous monitoring is enabled through AWS-native detection and posture management services.

Core detection services include:

| Service | Purpose | Primary ownership |
| -------- | --------- | ------------------- |
| `GuardDuty` | Threat detection and Runtime Monitoring | Centralized through `security-operations` |
| `Security Hub CSPM` | Findings aggregation and posture policy | Centralized through `security-operations` |
| `Security Hub V2` | Workload enablement policy in the primary Region | Centralized through `security-operations` and AWS Organizations |
| `AWS Config` | Configuration compliance | Workload-local |
| `Inspector` | Vulnerability detection | Workload-local |
| `CloudTrail` | API activity logging | Workload-local logging path |
| `EventBridge` | Event routing and automation trigger | Workload-local response path |

These services provide visibility into:

- Suspicious behavior
- Misconfiguration
- Public exposure
- Vulnerable resources
- Security service tampering
- Policy violations

Some detection and compliance services are profile-aware. AWS Config remains enabled by default for `production` and `development`, while `minimal` disables it by default unless explicitly overridden. Inspector is enabled by default for `production` and `development`, and disabled by default for `minimal`. GuardDuty Fargate Runtime Monitoring has the same profile defaults as Inspector and a separate cluster-wide override.

---

## Monitoring Integrity and Tamper Detection

The baseline includes tamper detection mechanisms that monitor for attempts to modify or disable critical security controls.

Examples include attempts to disable or alter:

- CloudTrail
- GuardDuty
- Security Hub
- AWS Config
- KMS keys
- Logging destinations

Tamper-related events are routed through EventBridge and sent to SNS for notification.

This helps detect attempts to weaken monitoring, logging, or encryption controls.

---

## Event-Driven Security Automation

Security automation is implemented using EventBridge and Lambda.

Common event flow:

```text
Security Event
    |
    v
EventBridge Rule
    |
    v
Lambda Automation
    |
    v
Resource Action / Notification / Enrichment
```

Automation functions include:

| Function | Purpose |
| --------- | --------- |
| `EC2 Isolation` | Quarantines explicitly authorized EC2 instances for eligible GuardDuty findings imported through Security Hub; configured automatic response defaults to CRITICAL |
| `EC2 Rollback` | Restores original security groups after approval |
| `IP Enrichment` | Enriches public IPs from Security Hub findings |
| `Tamper Detection` | Sends alerts for security control changes |
| `Break-glass Detection` | Alerts on emergency admin role usage |

---

## EC2 Isolation Workflow

The `EC2 Isolation` EventBridge rule receives only `HIGH` and `CRITICAL`, `NEW`, `ACTIVE` GuardDuty findings imported through Security Hub whose resource type is `AwsEc2Instance`. The Lambda independently revalidates the GuardDuty product, workflow state, record state, and the canonical `ec2_auto_isolation_severities` policy before containment. The configured severity set defaults to `CRITICAL` and may contain only `HIGH`, `CRITICAL`, or both.

Workflow:

```text
GuardDuty EC2 Finding
(imported through Security Hub)
    |
    v
Default EventBridge Bus
    |
    v
EC2 Isolation Lambda
    |
    v
Snapshot attached EBS volumes
    |
    v
Replace instance security groups with quarantine security group
    |
    v
Tag instance and send SNS notification
```

The isolation Lambda:

- Requires the GuardDuty Security Hub product ARN, a severity allowed by `ec2_auto_isolation_severities`, `NEW` workflow status, and `ACTIVE` record state
- Requires a valid running or stopped EC2 instance with `IsolationAllowed=true`
- Skips duplicate and already-isolated instances
- Requests tagged EBS snapshots after eligibility checks and before quarantine
- Preserves original security groups and the Terraform-managed authorization tag
- Replaces existing security groups with the quarantine security group
- Adds isolation evidence tags and sends a SecOps notification

This enables rapid containment of potentially compromised instances. The separate IP-enrichment EventBridge rule remains broader: it accepts HIGH/CRITICAL Security Hub findings without the GuardDuty/EC2 isolation restriction.

---

## EC2 Rollback Workflow

The `EC2 Rollback` workflow provides controlled recovery after isolation.

An authorized human must review the restoration decision and submit a rollback request through the environment-specific SecOps event bus. Human approval is an operational requirement: the handler treats `approved_by` and `ticket_id` as supplied metadata, not independently verified approval evidence.

Intended operating procedure:

```text
SecOps review / approval
    |
    v
SecOps-Operator sends rollback event
    |
    v
SecOps EventBridge Bus
    |
    v
EC2 Rollback Lambda
    |
    v
Restore original security groups
    |
    v
Send SNS notification
```

EventBridge invokes Lambda, which performs the EC2 mutation using its execution role. The bus policy enforces the configured Operator publisher boundary; actual group membership, human approval, and successful recovery still require separate verification. Development testing is not staging or production qualification.

The procedure distinguishes these steps:

- Human approval
- Event submission
- Automated infrastructure modification

The diagram is not proof of an enforced approval mechanism. Separating event submission from Lambda's EC2 permissions does not independently enforce separation between the approver and submitter.

---

## IP Enrichment Workflow

The `IP Enrichment` workflow enriches public IP addresses found in Security Hub findings.

Workflow:

```text
Security Hub Finding
    |
    v
EventBridge Rule
    |
    v
IP Enrichment Lambda
    |
    v
Secrets Manager retrieves AbuseIPDB API key
    |
    v
AbuseIPDB lookup
    |
    +--> SNS notification
    |
    +--> Optional Security Hub note writeback
```

This provides additional context for investigation and triage.

---

## Configuration Monitoring

AWS Config continuously evaluates infrastructure posture against defined managed rules when enabled.

The configuration baseline supports checks related to:

- S3 security
- CloudTrail configuration
- RDS security
- EBS encryption
- Security group exposure
- IAM posture
- EC2 hardening
- KMS key hygiene

AWS Config enablement is profile-aware:

| `deployment_profile` | AWS Config default |
| --- | ---: |
| `production` | Enabled |
| `development` | Enabled |
| `minimal` | Disabled |

If AWS Config is disabled, Config rule groups are forced off. If AWS Config is explicitly enabled, rule group settings follow the configured `enable_rules` object.

This supports exposure prevention, encryption enforcement, and monitoring consistency while still allowing lower-cost minimal deployments.

---

## Encryption Architecture

The baseline uses KMS-backed encryption for sensitive platform resources.

KMS keys are used for resources such as:

- S3 logs
- Lambda
- EBS
- Backup vaults
- Secrets Manager
- SNS topics
- CloudWatch Logs

This supports confidentiality, integrity, and separation of encryption domains.

---

## RDS resilience

The data plane uses one PostgreSQL `aws_db_instance` with a caller-supplied instance class, encrypted storage, private data-subnet placement, and 14 days of RDS-native automated backups. The subnet group defines the available placement zones. Production enforces Multi-AZ for the DB instance. Other profiles use their default or the caller's override.

The [database module](../modules/database/README.md#postgresql-version-selection) defaults `rds_engine_version` to `"17.10"`. Setting it to `"16"` lets RDS select the starting PostgreSQL 16 minor release. Automatic minor upgrades remain enabled. The workload's `rds_configuration` output exposes the engine name (`engine`) and full version last recorded in state (`engine_version_actual`).

Normal production enables deletion protection, requires a final snapshot, and retains automated backups on deletion. Retirement disables native deletion protection but preserves the final-snapshot and automated-backup intent. The source database's RDS backup policy is independent of AWS Backup scheduling.

The [PostgreSQL listener port](../modules/database/README.md#postgresql-listener-port) defaults to `5432`. Direct baseline callers can override it with `db_port`. Baseline passes the port reported by RDS to compute, security policy, and Restore Validation. EC2 and authorized ECS services and jobs use that port for database access.

The RDS resource leaves the storage encryption key (`kms_key_id`) unset. It does not assign the logs or Secrets Manager key to database storage. Ephemeral and write-only attributes keep the generated password out of Terraform state. They do not rotate the credential.

`validate-backup.sh` checks the live RDS identity/resilience subset and Terraform deletion-time intent. It does not perform SQL recovery verification or compare every engine, class, storage, or parameter setting. See [database](../modules/database/README.md) and [backup](../modules/backup/README.md).

## Backup and Patch Management

The baseline includes support for operational resilience through:

- Strict first-boot Ubuntu patching and package-state logging
- AWS Backup
- A retained, KMS-encrypted backup vault per workload environment
- Tag-based backup selection when scheduled backups are enabled
- Profile-aware backup scheduling and retention
- SSM Patch Manager
- Maintenance windows
- Patch groups

AWS Backup enablement is profile-aware:

| `deployment_profile` | Backup default | Effective schedule when enabled by default | Effective retention when enabled by default |
| --- | ---: | --- | ---: |
| `production` | Enabled | `cron(0 5 * * ? *)` | 30 days |
| `development` | Disabled | `null` | `null` |
| `minimal` | Disabled | `null` | `null` |

If backups are explicitly enabled for a non-production profile, the default schedule remains `cron(0 5 * * ? *)` and the default retention becomes 7 days unless overridden.

The backup vault is retained regardless of `effective_backup_enabled`. The backup plan and tag-based selection exist only while backups are enabled. Workload EC2 and RDS resources receive:

```text
Backup=true   when backups are enabled
Backup=false  when backups are disabled
```

This avoids treating a cost-control toggle as authorization to remove the environment backup vault while still preventing disabled profiles from continuing to schedule backups.

### AWS Backup Restore Testing

Restore Testing defaults on for the production profile when effective AWS Backup is enabled. Development/minimal profiles default it off but may explicitly enable it when AWS Backup is enabled. The plan selects snapshots from the Terraform-managed vault using `LATEST_WITHIN_WINDOW`, a two-day selection window, a two-hour start window, and a one-hour validation window. Scheduling defaults to Sunday `08:00` UTC; workload roots may override it with `restore_testing_schedule`, independently of those derived windows. The selection uses the exact source RDS ARN, Backup role, source RDS private DB subnet group and dedicated restore-test security group. Its temporary restore explicitly uses `publiclyAccessible=false` and `multiAz=false`; this does not change the source production database's Multi-AZ setting.

The validator distinguishes configuration equality from job execution. An absent restore job or pending/running execution produces a warning. Failed/timed-out application validation and cleanup failure are also warning-only in this validator; a failed/aborted restore execution fails. A successful configuration check alone is not proof of a restorable application, achieved recovery objectives, or completed temporary-resource cleanup.

The Backup module does not implement cross-account/cross-Region copies, Vault Lock or SQL validation itself. A separate opt-in baseline Restore Validation worker can validate configured synthetic PostgreSQL canaries using read-only credentials. Neither mechanism establishes full application recovery or an RTO/RPO guarantee. Record behavioral qualification and cleanup separately in the [evidence guide](assurance/validation-evidence-guide.md).
## Break-Glass Monitoring

The baseline includes a break-glass administrative role for emergency access.

Use of this role is monitored through CloudTrail and EventBridge.

When the break-glass role is used, an alert is sent to the configured SecOps notification path.

This provides emergency access while preserving visibility and auditability.

---

## Role Within a Security Program

Anchorplane provides a deployable infrastructure security foundation.

It complements:

- Application security controls
- SDLC and CI/CD controls
- Identity governance
- Organizational policies
- Vulnerability management
- Incident response procedures
- Compliance evidence collection

It does not replace:

- Secure application development
- Formal risk management
- Human incident response
- Governance processes
- Business-specific compliance controls

---

## Cost Considerations

The baseline uses security services that can generate meaningful cost, especially when deployed across multiple environments.

Notable cost drivers include:

- AWS Network Firewall
- AWS Config
- NAT Gateway
- VPC endpoints
- CloudWatch Logs
- VPC Flow Logs
- Security services
- KMS requests
- Backup storage
- GuardDuty Runtime Monitoring monitored-vCPU/runtime overhead when enabled

The default design prioritizes security and production readiness, but deployment profiles and egress modes allow teams to choose different cost/security tradeoffs per environment.

| `deployment_profile` | Cost/security intent |
| --- | --- |
| `production` | Full baseline for sensitive workloads |
| `development` | Lower-cost development baseline with NAT-only egress |
| `minimal` | Lowest-cost AWS-private testing profile |

| `egress_mode` | Cost/security intent |
| --- | --- |
| `network_firewall` | Highest egress control, highest network inspection cost |
| `nat_only` | Lower-cost internet egress without Network Firewall |
| `vpc_endpoints_only` | Lowest egress cost, no general internet route |

These profiles do not replace environment-specific review. Production deployments should still review deletion protection, retention periods, Object Lock, KMS lifecycle protections, backup requirements, and access controls before use.

Three production AZs multiply per-AZ networking resources, and Multi-AZ RDS plus temporary Restore Testing resources add costs beyond an empty ECS service map. A null sample digest avoids per-service runtime/ALB creation, not the cost of the underlying baseline.

---

## Summary

Anchorplane implements a multi-account AWS security baseline with centralized identity and security governance, three-AZ production networking, production RDS/ECS resilience policy, Backup Restore Testing, staged retirement, encrypted logging, GuardDuty ECS/Fargate Runtime Monitoring, and exact-plan OIDC delivery.

The architecture is designed to provide a secure starting point for SaaS companies and teams handling sensitive data while remaining modular enough to adapt to different environments, cost requirements, and organizational security expectations.

## Implementation references

See [baseline inputs](../baseline/variables.tf), [derivation](../baseline/locals.tf), [module composition](../baseline/main.tf), [standalone application](../applications/synthetic/dev/main.tf), [database](../modules/database/main.tf), [log storage](../modules/storage/main.tf), [Backup/Restore Testing](../modules/backup/main.tf), [Apply workflow](../.github/workflows/terraform-apply.yml), and [Destroy workflow](../.github/workflows/terraform-destroy.yml).
