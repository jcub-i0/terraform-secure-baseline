# ECS/Fargate Application Runtime Design

## Status and purpose

This document describes the implemented ECS/Fargate runtime, including production availability, retirement, GuardDuty Fargate Runtime Monitoring, ownership boundaries, scaling, deployment health, release lifecycle, and validation. The qualification section below records historical results; this document is not proof that those tests were repeated. Qualification claims depend on the tested commit, effective configuration, and retained evidence.

M1 multi-container implementation is merged, with scoped live staging qualification complete: positive readiness, a negative `SUCCESS` prerequisite, and a final 16/16 baseline-validator pass. Staging workload Destroy completed successfully; the owner accepted M1's documented scope on November 13, 2026. The [M1 implementation and acceptance record](../v1-15-0/v1_15_0_M1_IMPLEMENTATION_STATUS.md#e-live-qualification-and-closeout) distinguishes the tested commits, evidence provenance, untested optional interfaces, and remaining closeout work from the historical Runtime Monitoring qualification below.

ECS/Fargate is the preferred modern SaaS/application runtime. EC2 remains a supported host-based workload pattern.

## Implemented module boundaries

The foundation composes the following modules for long-running services.

```text
modules/ecr
modules/ecs_cluster
modules/application_load_balancer
modules/ecs_service
```

`baseline` composes these modules with `modules/ecs_workload_iam`, `modules/networking/security_policy`, `modules/vpc_endpoints`, `modules/security`, and existing workload infrastructure. ECR repositories are N-per-environment, the ECS cluster is one-per-environment, the shared ALB is zero-or-one-per-environment, and ECS services are N-per-environment.

Keep the existing `ecs_services` map and service resources in the foundation state. ECR stays in the foundation so an operator can publish the first image before deploying either kind of workload.

### Standalone jobs and state ownership

The [synthetic dev application](../applications/synthetic/dev/README.md) has an independent deployment and removal lifecycle. Its [root module](../applications/synthetic/dev/main.tf) calls [`ecs_workload_iam`](../modules/ecs_workload_iam/README.md) and [`ecs_task`](../modules/ecs_task/README.md) directly. Both deployment patterns use the same foundation cluster and shared infrastructure.

| Responsibility | Long-running service | Standalone synthetic job |
| --- | --- | --- |
| Declaration | Foundation `ecs_services` entry | Application root with one selected foundation job |
| Task definition, roles, execution policy and log group | Foundation state | Application state |
| Task security group | Foundation `ecs_service` module | Foundation `networking` module |
| Endpoint, S3 and optional database rules | Foundation security policy | Foundation security policy |
| Execution | ECS service maintains desired count | Trusted operator runs one registered revision |
| Removal | Change the service configuration and review its plan | Remove the application resources while retaining the foundation |

1. The foundation creates a group for each `ecs_job_networks` key before image publication. The optional `ecs_job_handoff` selects one job and one repository by key. The [`ecs_job_foundation` output](../environments/dev/outputs.tf) includes database metadata only for a job with `database_access = true`. Omitting the selector leaves the output null.
2. The foundation operator passes only that named output to the application as `foundation`. The application combines those references with an image digest and a restricted database secret ARN. It needs no `terraform_remote_state` data source. Separate state keys in the dev bucket give independent lifecycles. Bucket and key permissions still determine which identities can read each state.
3. Application Terraform registers a task definition and publishes [`ecs_job_launch`](../applications/synthetic/dev/outputs.tf). Its `run_task` object selects the revision ARN, cluster, private subnets and job security group. The operator reviews the request and invokes ECS directly after both applies complete. The output describes the intended launch. ECS callers can submit different network settings or container overrides, so launch authority stays with a trusted operator.

This dev configuration has been validated locally. The historical service qualification below covers a different deployment path. Live qualification of the synthetic job is pending.

## Network placement

Fargate tasks use `awsvpc`, run in `compute_private` subnets, and receive no public IP. An optional shared internet-facing ALB uses only the Terraform-owned `ingress_public` subnet set. NAT Gateways use the separate `egress_public` subnet family, so ALB-to-task traffic remains VPC-local instead of sharing the stateful Network Firewall return-routing domain. Interface VPC Endpoints, including `ecr.api`, `ecr.dkr`, and `guardduty-data`, use `endpoint_private` subnets. ECR image layers use the S3 Gateway Endpoint. GuardDuty Runtime Monitoring telemetry uses the Terraform-owned `guardduty-data` Interface Endpoint rather than a GuardDuty-created duplicate endpoint.

Long-running service HTTPS egress follows the effective workload egress mode. `development` defaults to `nat_only`, `production` defaults to `network_firewall`, and `minimal` defaults to `vpc_endpoints_only`. [Standalone job rules](../modules/networking/security_policy/README.md#ecs-task-rules) allow private endpoint and S3 access, plus optional RDS access on the configured listener port. They grant no general internet HTTPS egress in any mode.

Production defaults to three eligible AZs and development/minimal to two. Default `/24` families derive from the canonical `/16` `main_vpc_cidr`; service `primary_region` is distinct from the state backend Region. Region/topology configurability does not itself prove multi-Region qualification or a safe in-place migration. See the [networking reference](../modules/networking/README.md).

### Optional private AWS service access

v1.12.0 adds workload-level `additional_interface_endpoint_services`, default `[]`,
with `bedrock-runtime` as the sole approved addition to the 16 mandatory Interface
Endpoints. It is independent of `ecs_services`: a null-digest registration does
not prevent an explicitly enabled shared endpoint from being created or billed.
All endpoints reuse private DNS, endpoint-private subnets, and the shared SG with
existing TCP/443 paths. No application-specific endpoint policy or authorization
logic is created. Existing service-keyed Terraform addresses remain stable.

Configure the same input locally and through GitHub
`ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` where `<env>-plan` resolves its variables.
Plan and Apply's internal Plan job default it to `[]`; resetting an enabled set
removes the optional endpoint. Review the exact plan, costs and regional service
availability. Private DNS/TLS/HTTP success proves reachability, not permitted
application API calls or successful inference. The historical M3 Fargate probe
used a temporary task with the compute SG, not the canonical task SG.

## Canonical service interface

Operators maintain exactly one `ecs_services` map. Baseline derives the narrower ECR, IAM, ALB, security-policy, and ECS-runtime maps from it.

The following excerpt shows the service-wide and primary-container settings. M1 also exposes `sidecars`, `depends_on`, `task_volumes`, `mount_points`, `ephemeral_storage_gib`, and container start/stop timeouts. See the [canonical declarations](../baseline/variables.tf) for the complete type and the [module usage reference](../modules/ecs_service/README.md#multi-container-configuration) for these additions.

```hcl
variable "ecs_services" {
  type = map(object({
    repository_name = string
    image_digest    = optional(string)

    container_port = number
    cpu            = number
    memory         = number
    desired_count  = optional(number, 1)

    scaling = optional(object({
      min_capacity               = number
      max_capacity               = number
      cpu_target_percent         = optional(number)
      memory_target_percent      = optional(number)
      alb_requests_per_target    = optional(number)
      scale_in_cooldown_seconds  = optional(number, 300)
      scale_out_cooldown_seconds = optional(number, 300)
    }), null)

    deployment = optional(object({
      minimum_healthy_percent           = optional(number, 100)
      maximum_percent                   = optional(number, 200)
      health_check_grace_period_seconds = optional(number, 0)
    }), {})

    health_check = optional(object({
      command      = list(string)
      interval     = optional(number, 30)
      timeout      = optional(number, 5)
      retries      = optional(number, 3)
      start_period = optional(number, 0)
    }), null)

    cpu_architecture = optional(string, "X86_64")
    database_access = optional(bool, false)

    task_role_managed_policy_arns = optional(set(string), [])

    environment_variables = optional(map(string), {})

    secrets_manager_secrets      = optional(map(string), {})
    ssm_parameters               = optional(map(string), {})
    task_execution_kms_key_arns  = optional(set(string), [])

    ingress = optional(object({
      priority          = number
      host_headers      = optional(set(string), [])
      path_patterns     = optional(set(string), [])
      health_check_path = optional(string, "/health")
    }), null)
  }))

  default = {}
}
```

A non-null digest must match `sha256:` plus 64 lowercase hexadecimal characters. Plain environment-variable names cannot overlap ECS-native secret names, and a secret name cannot be declared in both the Secrets Manager and SSM maps.

Each canonical sidecar selects its own `repository_name` and `image_digest`, with the same separate plaintext, Secrets Manager, and SSM maps. Selecting the primary digest requires every configured sidecar to have a digest. Baseline resolves primary and sidecar images to managed ECR URLs and merges their secret maps for the low-level ECS module.

Outside retirement, a configured `scaling` object requires `min_capacity >= 1`, `max_capacity >= min_capacity`, and bootstrap `desired_count` within that range. A deployable production service additionally requires fixed `desired_count >= 2` or scaling `min_capacity >= 2`. The production floor does not apply to a registered null-digest entry. Retirement has separate derived zero-capacity behavior described below. At least one target-tracking metric must be configured, target values must be positive, cooldowns non-negative, and `alb_requests_per_target` requires `ingress`.

Deployment-health inputs preserve ECS defaults when omitted: `minimum_healthy_percent = 100`, `maximum_percent = 200`, and `health_check_grace_period_seconds = 0`.

### Registered versus deployable services

`image_digest = null` is a valid lifecycle state. It means the service is registered but unreleased.

Baseline derives `deployable_ecs_services` by filtering the canonical map to entries whose `image_digest` is non-null. ECR repository requirements intentionally derive from **all registered services**, while per-service ECS runtime, runtime IAM, task security groups, application log groups, and ALB routing derive only from **deployable services**.

Therefore a registered-but-unreleased service preserves/creates its primary and configured sidecar ECR repositories without creating a task definition or ECS service. Selecting valid digests later materializes the runtime from the same service entry. Registered-but-unreleased services also create no Application Auto Scaling targets or policies and no ECS operational alarms.

All three tracked `test` registrations use `image_digest=null`. The shared ECS cluster and enabled Container Insights performance log group still exist. Earlier live qualification used a selected digest; a fresh baseline apply with those null digests does not reproduce those running tasks or an ALB.

### Fixed versus autoscaled desired-count ownership

`scaling = null` means the service is fixed-count. Terraform owns `desired_count` and the runtime validator requires the live ECS desired count to equal the configured value exactly.

A non-null `scaling` object means the service is autoscaled. The configured `desired_count` is bootstrap capacity used when the ECS service is created; after creation, Application Auto Scaling owns subsequent desired-count changes within `min_capacity` and `max_capacity`. Terraform must not reset a legitimate runtime scaling decision back to the bootstrap count.

`modules/ecs_service` therefore keeps fixed and autoscaled ECS services on separate Terraform resources. Fixed services use `aws_ecs_service.services`; autoscaled services use `aws_ecs_service.autoscaled_services` with `lifecycle.ignore_changes = [desired_count]`. This split is required because Terraform lifecycle behavior cannot be selected conditionally for individual `for_each` instances.

Existing fixed-count services retain the original `aws_ecs_service.services` address when they do not opt into scaling.

Changing an existing service between fixed and autoscaled classes changes the Terraform resource address. The module does not provide an automatic state migration for that transition; review its plan and disruption implications. Similarly, changing a deployed service's digest to `null` removes its deployable declaration; it is not the production retirement procedure.

## Image and repository lifecycle

`modules/ecr` owns private repositories and their lifecycle policies. Repositories use immutable tags, KMS encryption with the dedicated ECR CMK, and a lifecycle rule that expires only untagged images older than 30 days.

The effective repository set merges explicitly configured `repositories` with repository names required by the canonical `ecs_services` map. Explicit repositories remain useful when a repository is needed without a service declaration, but the normal first-image path can register a service with `image_digest = null` and let that service derive the repository.

Any image digest that remains active or deployable must retain at least one tag so it is not eligible for the untagged-image lifecycle policy. Tag immutability prevents reassignment of a tag; it does not protect an intentionally untagged image from lifecycle cleanup.

Terraform never builds, pushes, tests, or chooses application images. A deployable task image is constructed from the resource-backed repository URL and the selected digest:

```text
<repository_url>@sha256:<digest>
```

## ECS cluster and Container Insights

`modules/ecs_cluster` owns one ECS cluster per workload environment, the cluster's Container Insights configuration, and the workload cluster's explicit GuardDuty Runtime Monitoring participation intent.

`container_insights` accepts `enhanced`, `enabled`, or `disabled` and defaults to `enhanced`.

When Container Insights is enabled, the module also owns the performance log group:

```text
/aws/ecs/containerinsights/<cluster-name>/performance
```

Terraform manages that log group's retention, workload logs-CMK encryption, tags, and resource-backed metadata. The workload `ecs_cluster` output includes cluster identity, the resource-backed Container Insights setting, and `container_insights_log_group` metadata; the log-group value is `null` when Container Insights is disabled.

GuardDuty Fargate Runtime Monitoring participation is derived by baseline from `deployment_profile`:

| `deployment_profile` | Runtime Monitoring | ECS cluster tag |
| --- | ---: | --- |
| `production` | Enabled | `GuardDutyManaged=true` |
| `development` | Enabled | `GuardDutyManaged=true` |
| `minimal` | Disabled | `GuardDutyManaged=false` |

`modules/ecs_cluster` receives the already-resolved boolean as `guardduty_fargate_runtime_monitoring_enabled` and writes the AWS-defined `GuardDutyManaged` tag directly on the cluster. The module does not infer deployment profiles itself.

The cluster outputs expose both:

```text
guardduty_fargate_runtime_monitoring_enabled
guardduty_managed_tag_value
```

so validation can compare Terraform intent, live cluster tags, and deployment-profile expectations without reconstructing policy from naming conventions.
## ECS services and task definitions

`modules/ecs_service` receives only deployable services from baseline. For each low-level service entry it owns a task security group, a Terraform-managed service log group, a task definition, and an ECS service.

Task definitions use Fargate, `awsvpc`, Linux, and either `X86_64` or `ARM64`. The module validates supported Fargate CPU/memory combinations. The platform version is explicit, defaults to `LATEST`, and is exposed from the resource as `ecs_services[service].platform_version` for exact validation.

Each task definition uses separate per-service task execution and application task roles, shared by every configured container. It contains one essential primary container named for the stable service key, with one TCP port mapping, plaintext environment values, approved ECS-native secret references, and the `awslogs` driver. M1 adds up to nine Terraform-configured generic sidecars. Omitting the new inputs preserves the legacy single-container definition and service resource addresses.

Sidecars have digest-pinned images, optional resource settings, health checks, command/entry-point overrides, port mappings, root-filesystem mode, mounts, and start/stop timeouts. Primary command/entry-point and per-container resource overrides are not exposed. Task CPU/memory cover all containers; configured sidecar CPU and memory reservations must leave capacity within those task limits. Containers share task networking and the service's encrypted CloudWatch log group, with `awslogs` configured for each container. ALB integration continues to target only the primary.

Primary-container dependencies may target sidecars. Sidecars may target only other sidecars with strictly lower `dependency_rank`; they cannot target the primary. `START`, `HEALTHY`, `COMPLETE`, and `SUCCESS` are supported, with `HEALTHY` requiring a prerequisite health check and `COMPLETE`/`SUCCESS` requiring a nonessential prerequisite. Rank validation prevents cycles and does not itself order containers without a `depends_on` edge. Shared name-only task volumes and canonical absolute mount paths are supported; EFS and host-path configuration are not. The provider and ECS own storage/timeout bounds and platform compatibility. The [module reference](../modules/ecs_service/README.md#multi-container-configuration) lists the exact fields, defaults, and limits.

The optional `ecs_services.<service>.health_check` renders a primary-container `healthCheck` only when configured. Omitting it leaves that field absent and adds no live primary-health polling. When enabled, `validate-ecs-runtime.sh` checks the exact task-definition fields and verifies that running primary containers report `HEALTHY`, independently of GuardDuty and ALB ingress. `UNHEALTHY` fails immediately and `UNKNOWN` receives bounded startup rechecks (13 attempts, five seconds apart by default; configurable through `ECS_NATIVE_HEALTH_MAX_ATTEMPTS` and `ECS_NATIVE_HEALTH_POLL_INTERVAL_SECONDS`). A configured check on a service intentionally at zero desired capacity is reported as **skipped**, not proven healthy. Sidecars accept the same optional health-check object; the validator verifies their definitions but does not independently poll sidecar health or lifecycle. ALB target health remains separate, and neither signal proves database queries or business behavior.

The ECS service runs in compute-private subnets, uses only its task security group, disables public IP assignment, and enables deployment circuit breaking with automatic rollback. Load-balancer attachment exists only for deployable services with ingress configuration.

ECS health checks use `CMD` plus an executable (and optional arguments), or
`CMD-SHELL` plus a shell command. ECS owns command syntax and timing validation;
the image must contain the command and any required shell. Whole-number
limits/defaults are interval 5–300/30 seconds, timeout 2–60/5 seconds, retries
1–10/3 and start period 0–300/0 seconds. Native-health polling accepts 1–60 attempts
and 0–60 seconds between observations. It runs before strict service rollout
convergence; missing/unresolved health fails when its bound is reached.
Summaries distinguish configured checks, healthy tasks, and zero-capacity skips.
The shared task-describe helper batches requests for both native-health and
GuardDuty checks. The [module reference](../modules/ecs_service/README.md) details
rendering and validation; the [quickstart](quickstart.md#v1120-opt-in-configuration-and-upgrade)
provides adoption examples.

## Validation ownership

Terraform defines secure infrastructure and enforces architectural policies; it does not reproduce AWS API validation. New exceptions need a concrete security or composition benefit.

| Responsibility | Owner |
| --- | --- |
| Required attributes and types | Typed Terraform module and environment schemas |
| AWS ranges, naming, formats, CPU/memory sizes and platform features | Provider and AWS APIs |
| Immutable images, dependency integrity, mount safety and IAM scope | Terraform modules |
| Production availability, rollout capacity and retirement | Canonical baseline |
| Generated task definitions, IAM policies and input propagation | Focused native Terraform regressions |
| Live configuration and security | Existing runtime validators |
| Actual readiness and executable behavior | Explicit AWS qualification |

The ECS module retains digest pinning for every container, distinct primary/sidecar identities, sidecar environment/secret collision prevention, ALB scaling prerequisites, and unique task ports. Dependency checks retain existing distinct targets, valid conditions, strictly descending sidecar ranks, health checks for `HEALTHY`, and nonessential prerequisites for `COMPLETE`/`SUCCESS`. Declared volumes and unique canonical non-root mount paths prevent accidental root overlays and ambiguous destinations. Readiness maps still connect services to their IAM and networking dependencies.

The baseline retains scaling/retirement capacity bounds, target-metric presence, ALB ingress coupling, rollout maximum capacity, production minimum capacity, sidecar digest readiness, and collision checks before secret maps are merged. It delegates immutable reference enforcement to ECS and exact execution-policy resource validation to IAM. The IAM module retains exact non-wildcard ECR, Secrets Manager, SSM and KMS scopes and same-account/AWS-managed task-policy restrictions. Existing ECR repository naming validation remains at the ECR module boundary.

Routine scalar and capability checks no longer have parallel HCL validators: [AWS rejects incompatible task CPU/memory](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-cpu-memory-error.html), the locked [provider validates task storage and architecture](https://github.com/hashicorp/terraform-provider-aws/blob/v6.72.0/internal/service/ecs/task_definition.go), and ECS specifies [container](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_ContainerDefinition.html) and [health-check](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_HealthCheck.html) limits. Some errors therefore occur during provider/API operations rather than custom variable validation. Mocked offline plans do not establish API acceptance. Empty command arguments are passed through, and ranks need only be numeric with strictly decreasing dependency edges; neither relaxation changes rendering or executable readiness guarantees.

## Deployment health

Both fixed and autoscaled services apply the canonical `deployment` settings directly to the ECS service:

- `minimum_healthy_percent` controls the lower deployment bound as a percentage of desired tasks;
- `maximum_percent` controls the upper deployment bound; and
- `health_check_grace_period_seconds` tells ECS how long after task startup to ignore unhealthy load-balancer, VPC Lattice, and container health checks.

The existing deployment circuit breaker remains enabled with automatic rollback. The deployment settings are exposed through resource-backed service outputs so `validate-ecs-runtime.sh` can compare the exact live ECS values with Terraform.

## Production availability and retirement

Production explicitly sets service `availability_zone_rebalancing="ENABLED"`; lower-cost profiles pass `null` rather than explicitly forcing `DISABLED`. Outside retirement, the canonical baseline requires at least two fixed tasks or a scaling minimum of two for each deployable production service. The tracked production sample chooses three. Enabled rebalancing and a three-AZ subnet list do not prove one running task in each AZ; record live placement separately when required.

The normal runtime validator additionally requires production deployment minimum healthy percent `100` and maximum percent at least `200`. Those are validator acceptance rules; general Terraform deployment-field validation is less restrictive. Service resource outputs expose rebalancing and deployment settings for live comparison.

`production_retirement_mode=true` derives `desired_count=0` for deployable services and sets both scaling bounds to zero for autoscaled services. Canonical image registrations remain intact. ECR/ECS `force_delete` and Backup-vault `force_destroy` stay `false` for production, including retirement; non-production resolves those booleans to `true`.

The autoscaled resource still ignores `desired_count` changes. Derived zero intent alone is therefore not proof that AWS has reached zero capacity. `validate-retirement-readiness.sh` requires actual desired/running/pending counts of zero and exact live zero scaling bounds, and checks that scheduled actions cannot restore capacity. The normal production availability validator is not the retirement validator.

Retirement uses the separate reviewed Apply, durable cleanup, and saved-destroy-plan sequence in the [runbook](production-retirement.md). The full durable cleanup is `prod`-only and requires explicit deletion authorization even for empty scoped data. Setting a digest to `null`, downgrading the deployment profile, or enabling force deletion is not a substitute.

## Application Auto Scaling

For every deployable service whose canonical `scaling` object is non-null, `modules/ecs_service` creates one `aws_appautoscaling_target` for `ecs:service:DesiredCount` using the configured minimum and maximum capacities. The module retains the target-tracking-only scaling model.

Optional target-tracking policies are materialized from the same scaling object:

| Canonical field | AWS predefined metric |
| --- | --- |
| `cpu_target_percent` | `ECSServiceAverageCPUUtilization` |
| `memory_target_percent` | `ECSServiceAverageMemoryUtilization` |
| `alb_requests_per_target` | `ALBRequestCountPerTarget` |

All configured policies use `scale_in_cooldown_seconds` and `scale_out_cooldown_seconds`. CPU and memory policies do not require ingress. ALB request-count scaling requires an ingress-enabled deployable service.

The `ALBRequestCountPerTarget` resource label is derived from Terraform-owned ALB and target-group resource identities:

```text
<load-balancer-arn-suffix>/<target-group-arn-suffix>
```

Baseline consumes `load_balancer_arn_suffix` and per-target-group `arn_suffix` outputs from `modules/application_load_balancer`; validation does not reconstruct these identities from naming conventions in Bash.

AWS creates and manages the CloudWatch alarms that support target-tracking policies. Those alarms remain AWS-managed and are intentionally separate from Terraform-owned operational notification alarms.

## Logging

When an ingress ALB exists, baseline can deliver its access logs to a separate dedicated SSE-S3 bucket. Logging defaults on for production and off for development/minimal unless overridden. This is separate from the centralized SSE-KMS logs bucket; S3 Lifecycle is not immutable retention, and actual HTTP-request delivery must be verified separately.

Each deployable service receives a Terraform-owned application log group:

```text
/aws/ecs/<name-prefix>/<service>
```

The log group uses the effective profile-driven CloudWatch retention period and the workload logs CMK. Task definitions reference the resource-backed log-group name directly and do not rely on `awslogs-create-group`.

For a standalone job, application state owns `/aws/ecs/<name-prefix>/jobs/<job>`. The application supplies the same foundation logging key to the task module and execution policy. It derives the exact group ARN from the naming convention so IAM can be composed before the task definition consumes its role ARNs.

The cluster-owned Container Insights performance log group uses `/aws/ecs/containerinsights/<cluster-name>/performance` and follows the same effective retention/logs-CMK policy. Service log groups and the cluster performance log group have different resource owners, but both are part of the workload logging contract.

## IAM ownership

Baseline calls [`modules/ecs_workload_iam`](../modules/ecs_workload_iam/README.md) with its derived `ecs_iam_services` map to create separate execution and application task roles for deployable services only. Application roots can call the same module directly for standalone jobs.

The task execution role is used by ECS/Fargate for platform operations. Its custom policy scopes primary and sidecar ECR pulls, CloudWatch Logs writes, declared Secrets Manager/SSM references, and optional KMS decrypt authority required to retrieve startup configuration. Baseline unions the configured containers' repository and secret/parameter resources; Secrets Manager selectors remain in `valueFrom` but are removed from IAM resource ARNs. Explicit startup-secret KMS authorization remains service-wide. The application task role is used by primary and sidecar code for runtime AWS API calls and has no policies by default; M1 does not provide per-container IAM isolation. Optional `task_role_managed_policy_arns` attaches selected AWS-managed or same-account customer-managed IAM policies only to that task role. The baseline creates **the role and attachments**, not the application-specific managed policies: application owners provision and review their policies separately, then provide plan-known ARNs. No policy ARN is needed on first bootstrap. A registered null-digest service creates no task role or attachments, and ECS service launch waits for configured attachments when the digest is selected.

The optional `task_execution_kms_key_arns` field controls **ECS startup-secret decryption**. Its default empty set omits the `AllowExecutionKMSDecrypt` statement. Supply only the customer-managed KMS key ARNs needed to retrieve declared ECS-native Secrets Manager or SSM SecureString references. Resolve each key from the referenced secret or parameter metadata. Direct application SDK operations require application task-role authorization. Key policies and other KMS authorization constraints still apply.

Standalone jobs can independently enable [KMS access through CloudWatch Logs](../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs) with `log_cmk_arn`. The execution role can then use the key for the specified log groups even when the startup-key set is empty. The module rejects a logging key that also appears in that set. Baseline services omit `log_cmk_arn`.

GuardDuty Runtime Monitoring adds one profile-aware execution-role requirement. When Runtime Monitoring is enabled (`production` or `development`), baseline resolves the regional AWS-hosted agent repository ARN:

```text
arn:<partition>:ecr:<region>:<guardduty-agent-account-id>:repository/aws-guardduty-agent-fargate
```

and supplies exactly that ARN through `guardduty_agent_ecr_repository_arns`. The execution policy grants only:

```text
ecr:BatchCheckLayerAvailability
ecr:GetDownloadUrlForLayer
ecr:BatchGetImage
```

against that repository. Registry authorization remains the existing `ecr:GetAuthorizationToken` permission on `*`.

When Runtime Monitoring is disabled (`minimal`), the GuardDuty-agent repository set is empty and no GuardDuty-specific ECR statement is emitted. Application ECR repository scope remains separate and unchanged.

Baseline-generated ECS IAM grants do not include `iam:PassRole`, and the module does not attach the broad AWS-managed `AmazonECSTaskExecutionRolePolicy`. Customer-provided managed policies can grant additional actions, including broad authority. Exact attachment-inventory validation does not certify policy contents or effective permissions.
## Security-group ownership and launch readiness

Security-group ownership remains split by resource owner:

| Object or rule | Owner |
| --- | --- |
| ALB SG object | `modules/application_load_balancer` |
| ECS service task SG objects | `modules/ecs_service` |
| Standalone job SG objects | `modules/networking` |
| RDS/data SG object | `modules/database` |
| Interface Endpoint SG object | `modules/vpc_endpoints` |
| Cross-component SG rules | `modules/networking/security_policy` |

Every deployable service and each configured job receives the required Interface Endpoint and S3 relationships. Database access rules exist only when `database_access = true`. ALB/task rules exist only for deployable ingress services. General service HTTPS egress exists for `nat_only` and `network_firewall` and is absent for `vpc_endpoints_only`.

Launch readiness is resource-granular: IAM execution-policy IDs and security-policy rule IDs feed `terraform_data` readiness checkpoints, and ECS service launch waits on those checkpoints. The task-security-group objects remain independently creatable so cross-component rules can reference them without creating module dependency cycles.

## Application Load Balancer

Baseline conditionally instantiates `modules/application_load_balancer`, yielding zero or one shared internet-facing HTTPS ALB in the exact Terraform-owned `ingress_public` subnet set. It includes a service only when the service is deployable **and** its `ingress` is non-null. Directly instantiating the low-level module with an empty service map still creates the shared ALB resources.

The listener uses a caller-supplied ACM certificate and defaults to `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`. Its default action is a fixed 404 response. Each ingress-enabled deployable service receives an `ip` target group and one explicit listener rule with at least one host-header or path-pattern condition.

The certificate must be in `primary_region` at the baseline interface. Target groups and their health checks use HTTP, so the implementation terminates frontend TLS rather than providing end-to-end TLS. The shared `alb_ingress_cidrs` set is not per-service authorization. Production deletion protection is enabled in normal posture and disabled through retirement intent, not by editing the module for each release.

The ALB module owns optional protected S3 access logging and, when enabled, one regional AWS WAFv2 Web ACL associated with the shared ALB. It does not own Route53, ACM certificate issuance, or application deployment orchestration. WAF is disabled by default; when enabled it starts in group-level Count mode with sampled requests disabled. ECS runtime validation compares the live association, managed rules, mode, metrics and sampling with Terraform, but observed Count/Block HTTP behavior requires separately controlled requests. Its resource-backed ALB and target-group ARN suffix outputs are consumed by both ALB request-count scaling and ingress-health monitoring.

## Operational health monitoring

`modules/monitoring` owns ECS operational notification alarms separately from the AWS-managed target-tracking alarms.

A task-deficit alarm is created for every deployable service when Container Insights is enabled. It evaluates the `ECS/ContainerInsights` expression `DesiredTaskCount - RunningTaskCount` once per minute and alarms when the deficit is greater than zero for three consecutive datapoints. Both ALARM and OK transitions notify the workload SecOps SNS topic, and missing data is treated as not breaching.

An ingress unhealthy-target alarm is created for every deployable ingress service. It evaluates `AWS/ApplicationELB` `UnHealthyHostCount` with `Maximum`, using the resource-backed load-balancer and target-group ARN suffixes, and alarms when the count is greater than zero for three consecutive one-minute datapoints. Both ALARM and OK transitions notify SecOps.

Task-deficit alarms are absent when Container Insights is disabled. Ingress alarms are conditional on ingress and are validated independently of the general ALB validation stage.

The baseline includes a Terraform-owned EventBridge coverage-health signal. The rule lives on the default event bus and matches:

```text
source      = aws.guardduty
detail-type = GuardDuty Runtime Protection Unhealthy
              GuardDuty Runtime Protection Healthy
resource    = ECS
account     = the workload account
```

The rule has exactly one target: the existing workload SecOps SNS topic. Delivery uses the shared security-notification EventBridge DLQ with three retry attempts and a maximum event age of 3600 seconds.

The input transformer preserves the workload account, Region, ECS cluster name, current and previous coverage status, GuardDuty issue text, GuardDuty update time, and EventBridge event time. This is a coverage-health notification path only; it does not implement automatic ECS/Fargate containment.
## Database outputs and secret handling

Database outputs expose non-secret RDS consumer metadata such as address, endpoint, port, database name, master username, master secret ARN, and data security-group ID. Secret values and credential-bearing DSNs are not emitted.

ECS services may reference explicitly approved Secrets Manager and SSM ARNs. The generic runtime does not create application database users, rotate application credentials, run schema migrations, or grant broad application AWS permissions.

## Application publication and release lifecycle

The following release workflow applies to long-running services. The standalone job consumes a separately published digest through the [application runbook](../applications/synthetic/dev/README.md). Service artifact delivery uses `scripts/deployment/` and `.github/workflows/deploy-application.yml`.

The implemented flow is:

```text
registered ecs_services entry
  -> Deploy Application
  -> resolve canonical repository/platform
  -> build image
  -> publish to ECR with branch-trusted Image Publisher OIDC role
  -> resolve + re-check authoritative ECR sha256 digest
  -> separate release/PR job
  -> update only ecs_services.<service>.image_digest
  -> release PR
  -> human review/merge
  -> separate Terraform Apply workflow
  -> internal saved-plan generation
  -> protected approval
  -> exact-plan verification/application
  -> ECS convergence
  -> separate validation/evidence
```

The publisher job has AWS OIDC/ECR authority and `contents: read` only. It intentionally has no GitHub Environment because the IAM trust policy is branch-based. The release/PR job has `contents: write` and `pull-requests: write` but no AWS credentials and no `id-token`.

The publisher script requires `docker-credential-ecr-login`, uses a temporary helper-only Docker configuration for `docker push`, and disables helper token-file caching with `AWS_ECR_DISABLE_CACHE=true`. No explicit `docker login` occurs in this path. The temporary configuration is cleaned on normal completion and EXIT handling; existing Docker credentials are not scrubbed, and uncatchable termination is not a cleanup guarantee. Build configuration is separate from the push-only configuration. See [deployment scripts](../scripts/deployment/README.md).

`update-application-digest.sh` requires the service to exist in the tracked canonical workload file and proves that the target digest is the only semantic service change. Successful image publication is not equivalent to infrastructure deployment; merge, Apply, convergence, and evidence remain separately reviewable stages.

## Plan and Apply semantics

The standalone `.github/workflows/terraform-plan.yml` and the Plan job inside `.github/workflows/terraform-apply.yml` are distinct.

The standalone Plan workflow provides informational/review plans and does not produce the binary plan consumed by Apply. `terraform-apply.yml` is self-contained: its internal Plan job creates the saved binary plan, readable plan, metadata, and checksum; the protected Apply job downloads and verifies that exact artifact and applies it without replanning.

Workload Plan/Apply paths pass and validate `DEPLOYMENT_PROFILE`. Missing or invalid deployment-profile configuration fails closed.

## Validation contract

ECS/Fargate remains inside the existing workload-baseline validation layer. There are four validation/evidence layers total and 16 validators in the workload baseline suite. Retirement helpers are separate deployment gates, not a fifth evidence layer or a seventeenth workload validator.

`validate-ecr.sh` verifies repository identity, immutable tags, KMS encryption against the exact workload ECR CMK, the approved untagged-only lifecycle rule, and Terraform-backed profile lifecycle intent. `force_delete` is a Terraform/provider deletion behavior, not an ECR service attribute that can independently be read back as that flag.

`validate-ecs-runtime.sh` remains the single workload-baseline ECS validator entry point. Its helpers under `scripts/validation/lib/ecs-runtime/` split contract, cluster, service, GuardDuty, autoscaling, ingress, alarm, and summary checks without creating another validation layer.

The runtime validator verifies:

- deployment-profile-derived Runtime Monitoring intent;
- exact live `GuardDutyManaged` cluster tag;
- exact Container Insights setting and performance log-group retention/KMS identity;
- exact live ECS service inventory;
- service steady state and completed primary rollout;
- compatible Fargate platform version;
- canonical task definition matching the Terraform primary and generic sidecar inventory;
- exact optional ECS-native health-check configuration for primary and sidecars, plus running primary-container health (independent of GuardDuty and ALB checks);
- digest-pinned application images, configured logging, exact compute-private task networking, exact ALB `ingress_public` placement, and conditional database/ALB relationships;
- injected GuardDuty agent state on protected running tasks;
- GuardDuty ECS coverage state;
- Application Auto Scaling targets/policies; and
- Terraform-owned ECS operational alarms.

For protected running tasks, the validator accepts the GuardDuty-injected container as either the exact `aws-gd-agent` name or an AWS-generated name beginning with `aws-guardduty-agent-`. It still requires exactly one GuardDuty agent container, requires that agent to be `RUNNING`, requires the configured primary/sidecar inventory to remain valid, and rejects unexpected additional live containers.

### M1 container inventory compatibility

`ecs_service_configuration` retains its existing fields and adds `containers`, a
deterministic map keyed by container name, plus `task_cpu`, `task_memory`,
`cpu_architecture`, `task_volumes`, and `ephemeral_storage_gib`. The primary key
is the service key; registration order is irrelevant. Container metadata uses
ECS API field names for image, essential status, health checks, dependencies,
logging, ports, mounts, resources, commands, entry point, root filesystem mode,
and timeouts. Secret entries contain only `valueFrom` references. Environment
values are represented by individual SHA-256 hashes in `environment_hashes`;
the validator compares hashes without printing the values. Credentials belong
in Secrets Manager/SSM references, not commands, health checks, or environment
literals. Hashes are comparison metadata, not a secret-storage mechanism.

The task-definition validator compares the entire named inventory, exact image
digests and managed-ECR repository URLs, and all exposed container attributes.
It rejects additional container fields as well as missing, extra, and duplicate
containers. Mismatch diagnostics identify field names without dumping commands
or environment data. CloudWatch ARN, KMS key, and retention are still validated
once per service because all its containers use that same log group.

Normalization is deliberately limited:

- Absent optional arrays for environment, secrets, ports, dependencies, mounts,
  `volumesFrom`, `systemControls`, and logging `secretOptions` equal empty arrays.
  Nonempty unsupported capabilities still fail. AWS documents these as optional
  arrays in [ContainerDefinition](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_ContainerDefinition.html)
  and [LogConfiguration](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_LogConfiguration.html),
  and its [CLI response example](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/ECS_AWSCLI_EC2.html)
  includes empty mounts and `volumesFrom`.
- An absent container CPU reservation equals API `cpu: 0`; an absent root
  filesystem flag equals `false`. Other resource settings and configured
  timeouts are compared exactly. See the optional CPU semantics in
  [ContainerDefinition](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_ContainerDefinition.html).
- An omitted health-check `startPeriod` equals zero; all other configured health
  fields remain exact, including command order. AWS defines the default start
  period as off in [HealthCheck](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_HealthCheck.html).
- A name-only task volume may include `host: {}` or `configuredAtLaunch: false`.
  The pinned provider's [volume expansion](https://github.com/hashicorp/terraform-provider-aws/blob/v6.72.0/internal/service/ecs/task_definition.go#L911-L947)
  can explicitly send the latter boolean. `true` is never normalized away.
  A host path, EFS configuration,
  or any other storage capability is rejected. AWS describes the empty host
  volume default in [Volume](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_Volume.html).
- Container names, dependencies, mounts, ports, environment names, secret names,
  and volume names are compared without ordering; duplicates are preserved and
  therefore rejected. Command and entry-point ordering remain significant.

Explicit ephemeral storage must match exactly in `DescribeTaskDefinition`.
An unset value must remain absent/null there; the default storage reported for
a running task by `DescribeTasks` is a separate API representation and is not
used for this comparison.

Protected running tasks must contain exactly the configured inventory plus one
injected GuardDuty agent. A completed nonessential init container may remain
`STOPPED`; this compatibility check does not impose new sidecar lifecycle or
health polling. Existing primary health, ALB, platform, IAM, and GuardDuty
coverage checks remain in place. Single-container configurations use the same
contract with one entry. Old saved outputs without the inventory fail closed
and need to be updated through the owner's normal Terraform workflow.

`scripts/tests/test-ecs-runtime-containers.sh` exercises production validation
functions with mocked AWS responses and verifies each negative mutation's
rejection reason. It runs in `tf-scans.yml`; baseline Terraform tests cover the
output mapping. No live deployment is required by either test suite.

GuardDuty coverage validation uses the workload detector only to call the GuardDuty coverage API. For enabled `production`/`development` clusters it requires exactly one matching ECS coverage record with:

```text
ResourceDetails.ResourceType = ECS
FargateDetails.ManagementType = AUTO_MANAGED
CoverageStatus = HEALTHY
FargateDetails.Issues = []
top-level Issue = empty
```

For `minimal`, healthy coverage is not required. A missing coverage record is valid, or a returned record must identify the expected cluster with Fargate `ManagementType = DISABLED`.

With no deployable services, coverage lookup is not required. With protected services but no running protected tasks, `HEALTHY` coverage is not required until tasks run. The cluster/intent checks still apply. Record the number of services and protected tasks actually checked rather than treating an empty-runtime PASS as evidence of live GuardDuty instrumentation.

`validate-iam.sh` independently verifies exact profile-aware GuardDuty-agent ECR authority, preserves exact execution-role ECR scope, rejects broad or unexpected execution-policy permissions, verifies task/execution trust separation and generated `iam:PassRole` absence, and compares task-role managed attachments with the exact configured ARN set while rejecting inline task policies. It does not inspect effective permissions inside attached managed policies.

`validate-vpc-endpoints.sh` requires the complete Terraform-owned Interface Endpoint inventory, exact Terraform/live endpoint IDs, exactly one `guardduty-data` endpoint, and reuse of that endpoint rather than a duplicate unmanaged GuardDuty endpoint.

`validate-eventbridge.sh` verifies the GuardDuty Runtime coverage rule pattern, exact SecOps SNS target, shared DLQ, retry policy, and required input-transformer evidence fields.

`validate-security-operations.sh` owns the centralized organization contract. It compares the Terraform-managed GuardDuty feature subset exactly with AWS and also fails if AWS reports any additional organization feature or additional configuration as enabled outside the Terraform-managed contract.

### Historical Runtime Monitoring qualification

Development qualification confirmed the implemented enabled-state path with a real Fargate service:

- `deployment_profile = development`;
- `GuardDutyManaged=true` in Terraform and live ECS;
- Fargate platform `1.4.0`;
- one GuardDuty agent injected and `RUNNING`;
- application container still valid and service at steady state;
- GuardDuty management type `AUTO_MANAGED`;
- GuardDuty ECS coverage `HEALTHY`;
- zero unresolved coverage issues;
- the unique Terraform-owned `guardduty-data` endpoint reused;
- exact GuardDuty-agent ECR scope retained; and
- the full workload validation suite passing `16/16`.

The same qualification cycle also corrected the profile-aware AWS Backup contract discovered during live validation: lower-cost disabled profiles retain the encrypted backup vault while omitting the backup plan/selection and applying `Backup=false` to workload EC2/RDS resources.

Generated evidence packages remain the authoritative per-run record. These validation results support deployment and audit readiness; they do not represent SOC 2 or ISO 27001 certification.

### Qualification provenance

Keep the preceding Runtime Monitoring results historical. Each qualification record must identify the tested implementation commit, effective profile/topology, selected application digest, caller identity, workflow/run attempt where applicable, and retained logs. Null-digest sample configurations are intentionally different from qualification configurations with running tasks.

Record live per-AZ task placement and target health separately from subnet inventory and rebalancing intent. Record earlier ECS replacement/RDS failover/Restore Testing exercises separately from later configuration/no-change regressions; do not relabel older tests as executions against a different commit or configuration. A post-helper image-publication smoke test likewise requires its own run evidence, not inference from the script change.

Use the [evidence guide](assurance/validation-evidence-guide.md) and [report template](assurance/validation-report-template.md) to distinguish implemented, configured/live-checked, executed, not run, and not applicable. No new qualification run is asserted by this documentation update.
## Central security boundary

Inspector ECR scanning remains workload-local under `modules/security`. Central GuardDuty organization ownership remains in `bootstrap/security_operations/security_services`.

The centralized GuardDuty organization contract is:

```text
RUNTIME_MONITORING           = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT         = ALL
EKS_ADDON_MANAGEMENT         = NONE
```

In the centralized configuration used by the workload roots, local GuardDuty management is disabled. Workload Terraform expresses cluster participation, task-execution IAM, networking, and runtime validation; the organization contract stays in security operations. The reusable baseline also exposes local-management inputs, so this ownership statement describes the centralized deployment rather than every possible caller configuration.

The security-operations validator treats Terraform's resource-backed feature output as the canonical managed feature set. AWS may return other supported GuardDuty organization features; those additional features are acceptable only when their `auto_enable` value and all additional configurations are `NONE`.
## GuardDuty Fargate Runtime Monitoring contract

GuardDuty Runtime Monitoring for Fargate is a cluster/runtime security
capability, not a per-service application setting. It does not add fields to the
canonical `ecs_services` map.

### Terraform and GuardDuty ownership

Terraform owns the policy and prerequisites that determine whether Runtime
Monitoring operates:

- centralized GuardDuty organization Runtime Monitoring configuration;
- centralized Fargate automated-agent management configuration;
- deployment-profile defaults;
- ECS cluster `GuardDutyManaged` intent;
- task execution IAM;
- ECR/S3/`guardduty-data` networking;
- validation expectations.

GuardDuty service-manages the runtime artifacts produced by that
Terraform-owned policy:

- `aws-gd-agent` injection;
- GuardDuty agent updates;
- runtime telemetry collection.

Those service-managed artifacts intentionally do not have separate Terraform
resource addresses. The model is comparable to Application Auto Scaling:
Terraform owns the scaling policy while AWS directly lifecycle-manages the
target-tracking CloudWatch alarms created from that policy.

### Organization-wide secure default

The centralized GuardDuty contract is:

```text
RUNTIME_MONITORING           = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT         = ALL
EKS_ADDON_MANAGEMENT         = NONE
```

Enabling Fargate automated agent management centrally makes runtime protection
the organization default for existing and future member accounts.

### Deployment-profile policy

Fargate Runtime Monitoring is a cost-sensitive security control and therefore
follows the existing `deployment_profile` model instead of adding a new
standalone top-level enable/disable variable.

The implemented defaults are:

| `deployment_profile` | Fargate Runtime Monitoring | ECS cluster intent |
| --- | ---: | --- |
| `production` | Enabled | `GuardDutyManaged=true` |
| `development` | Enabled | `GuardDutyManaged=true` |
| `minimal` | Disabled | `GuardDutyManaged=false` |

Conceptually:

```hcl
profile_default_guardduty_fargate_runtime_monitoring_enabled = (
  !local.is_minimal_profile
)
```

`development` remains protected because it is the lower-cost qualification
environment for the production security architecture, not an intentionally
insecure sandbox. `minimal` carries the explicit exclusion because that profile
already trades selected security/availability services for the lowest-cost
private AWS-only footprint.

The baseline retains profile-derived enrollment without an independent public
`guardduty_fargate_runtime_monitoring_enabled` override. Such an override would
require a deliberate future interface and validation change; it is not an
existing top-level configuration option.

### Cluster enrollment intent

The Terraform-managed workload ECS cluster expresses the effective
deployment-profile policy explicitly with the AWS-defined `GuardDutyManaged`
tag:

```text
production  -> GuardDutyManaged=true
development -> GuardDutyManaged=true
minimal     -> GuardDutyManaged=false
```

Even though centralized Fargate automated-agent management is `ALL`, explicitly
setting `GuardDutyManaged=true` on protected baseline clusters preserves a
resource-level desired state and avoids relying solely on implicit account-wide
behavior. `GuardDutyManaged=false` is the deliberate minimal-profile exclusion.

The setting applies to the single Terraform-managed ECS cluster and does not
change the canonical `ecs_services` schema, application image ownership,
Application Auto Scaling ownership, or deployment-health semantics.

### Terraform-owned GuardDuty networking

Terraform continues to own workload networking. The existing `guardduty-data`
Interface VPC Endpoint is the authoritative Runtime Monitoring telemetry
endpoint. GuardDuty must reuse that endpoint and must not create a second VPC
endpoint or endpoint security group.

The existing private runtime paths remain:

```text
ECS task SG
  -> ecr.api / ecr.dkr Interface Endpoints
  -> S3 Gateway Endpoint
  -> guardduty-data Interface Endpoint
```

Fargate tasks continue to use `awsvpc`, compute-private subnets, and
`assign_public_ip = false`.

### Task execution IAM

The ECS task execution role remains least privilege. Existing application image
pulls remain scoped to the application's Terraform-owned ECR repositories.

When the effective profile enables Runtime Monitoring (`production` or
`development`), Terraform adds only the additional pull scope required for the
AWS-hosted `aws-guardduty-agent-fargate` repository while preserving the
existing action set:

```text
ecr:GetAuthorizationToken
ecr:BatchCheckLayerAvailability
ecr:GetDownloadUrlForLayer
ecr:BatchGetImage
```

The additional repository-scoped GuardDuty-agent permissions must be absent for
the `minimal` profile.

Baseline implements a Region-to-GuardDuty-agent-account mapping and derives one exact regional repository ARN of the form:

```text
arn:<partition>:ecr:<region>:<guardduty-agent-account-id>:repository/aws-guardduty-agent-fargate
```

Broad ECR administrative authority and repository wildcards are not part of the contract.

### Agent injection and rollout

GuardDuty owns injection and lifecycle of the `aws-gd-agent` sidecar. Terraform
does not add that container to the canonical ECS task definition. It is separate
from the optional generic `sidecars` map and its nine-sidecar limit; callers do
not configure the managed agent as a sidecar or dependency target.

New protected tasks must expose exactly one injected GuardDuty agent container and report it as `RUNNING`. Live ECS responses may use the exact `aws-gd-agent` name or an AWS-generated `aws-guardduty-agent-<suffix>` name; validation accepts both forms while preserving the one-agent requirement. Existing running Fargate tasks are not silently retrofitted, so brownfield adoption requires one deliberate new service deployment after central configuration, IAM, networking, and cluster intent converge.

Terraform must not permanently set forced-deployment behavior merely to obtain
GuardDuty agent injection.

For a fresh baseline deployment with central Fargate agent management already
enabled, the first ECS service deployment should receive GuardDuty
instrumentation from initial task launch.

### Cost-conscious design

GuardDuty Runtime Monitoring adds monitored-vCPU cost and consumes task
resources for the injected security sidecar. The baseline treats that as a
deployment-profile tradeoff rather than a per-service application decision:

- `production`: Runtime Monitoring enabled;
- `development`: Runtime Monitoring enabled so qualification matches the
  production runtime-security architecture;
- `minimal`: Runtime Monitoring disabled to preserve the lowest-cost profile.

The baseline does not automatically inflate application task CPU/memory
settings to compensate for the sidecar. Capture Container Insights measurements
and sizing observations during an actual qualification run; the presence of
metrics alone is not a recorded overhead or capacity measurement.

### Validation ownership

Security-operations validation owns the centralized GuardDuty contract:

```text
RUNTIME_MONITORING = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT = ALL
EKS_ADDON_MANAGEMENT = NONE
```

Workload ECS runtime validation owns the effective profile and cluster/runtime
contract.

For `production` and `development`, the applicable runtime, IAM, endpoint, and EventBridge validators check:

- effective Runtime Monitoring enabled;
- exact `GuardDutyManaged=true`;
- compatible Fargate platform version;
- exact GuardDuty-agent ECR pull scope;
- existing application ECR scope preserved;
- configured ECR, S3, and `guardduty-data` network relationships; this is not an exhaustive active reachability test;
- exactly one Terraform-owned `guardduty-data` endpoint;
- `aws-gd-agent` present on newly deployed tasks;
- `aws-gd-agent` `RUNNING`;
- healthy GuardDuty ECS/Fargate coverage.

For `minimal`, validation proves:

- effective Runtime Monitoring disabled;
- exact `GuardDutyManaged=false`;
- no GuardDuty-agent ECR repository scope;
- absence of injected GuardDuty sidecars is valid;
- healthy GuardDuty ECS/Fargate coverage is not required.

`validate-ecs-runtime.sh` remains the single workload-baseline ECS validator
entry point. The workload suite retains 16 top-level validators and four
validation/evidence layers. Empty or inapplicable branches do not constitute
executed task tests.

### Containment remains separate

Automatic ECS/Fargate task containment remains outside the implemented
contract and requires a separate response design. Runtime detection and coverage
must not be coupled to an unproven containment mechanism.

## Deferred capabilities

The following work remains outside the current implementation and qualification scope.

- fail-closed ECS task containment/remediation
- automated scheduling and retries for standalone tasks
- live qualification of the synthetic job and deployment of the reference application

Other potential extensions include migration-aware releases, first-class Route53/ACM ownership, general-purpose WAF policy authoring, audited ECS Exec, application database-user lifecycle, Windows Fargate, and more sophisticated historical ECR retention. Generic multi-container service support is merged and was owner-accepted on November 13, 2026, for M1's documented qualification scope. Untested optional interfaces remain outside that acceptance.

## Implementation references

Primary sources for the commit being reviewed are [canonical inputs](../baseline/variables.tf), [runtime derivation](../baseline/locals.tf), [ECS services](../modules/ecs_service/main.tf), [ALB](../modules/application_load_balancer/main.tf), [runtime validator entry point](../scripts/validation/validate-ecs-runtime.sh), [service checks](../scripts/validation/lib/ecs-runtime/services.sh), [GuardDuty checks](../scripts/validation/lib/ecs-runtime/guardduty.sh), and [image publication](../scripts/deployment/deploy-application.sh).
