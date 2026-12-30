# ECS/Fargate Application Runtime Design

## Choose a runtime

- Use a long-running ECS service when ECS should maintain a desired count and replace stopped tasks. Choose [application ownership](#application-owned-long-running-services) for independent deployment or the [foundation service interface](#canonical-service-interface) for integrated scaling, monitoring and optional ALB routing.
- Use a [standalone Fargate job](#standalone-jobs-and-state-ownership) for work that runs to completion on demand or on a schedule. Each execution uses a specific task definition revision.
- Use [EC2](../modules/compute/README.md) for a host-based workload.

## Implemented module boundaries

The foundation composes the following modules for long-running services.

```text
modules/ecr
modules/ecs_cluster
modules/application_load_balancer
modules/ecs_service
```

`baseline` composes these modules with `modules/ecs_workload_iam`, `modules/networking/security_policy`, `modules/vpc_endpoints`, `modules/security`, and existing workload infrastructure. ECR repositories are N-per-environment, the ECS cluster is one-per-environment, the shared ALB is zero-or-one-per-environment, and ECS services are N-per-environment.

Keep the existing `ecs_services` map and its service resources in the foundation state. ECR stays in the foundation so an operator can publish the first image before deploying any workload.

### Application-owned long-running services

The [synthetic HTTP service](../applications/synthetic/dev/SERVICE.md) reuses the [ECS service](../modules/ecs_service/README.md) and [workload IAM](../modules/ecs_workload_iam/README.md) modules in application state. Each service has one owner. Leave `synthetic-http` outside the foundation `ecs_services` map and preserve existing foundation service addresses.

The foundation exports [`ecs_service_foundations`](../baseline/outputs.tf) keyed by explicitly configured ECR repository names. Each entry supplies the account, environment, Region, naming prefix, cluster, VPC, private subnets, interface endpoint security group, S3 prefix list, repository, logging settings and optional GuardDuty agent repository.

The [application root](../applications/synthetic/dev/main.tf) takes one entry as `service.foundation` and an independent image digest as `service.image_digest`. It owns the ECS service and fixed desired count, task definition, both roles, execution policy, encrypted log group and task security group.

The [application network module](../applications/synthetic/dev/service_network/main.tf) creates two TCP 443 egress rules to the interface endpoint group and S3 prefix list, plus matching ingress on the foundation-owned endpoint group. The service module exposes the task security group ID independently of service creation. The network module returns the three rule IDs so ECS can wait for the rules and execution policy before launch.

The application exports `ecs_service_runtime` for [deployment verification](../applications/synthetic/dev/SERVICE.md#verify-the-running-service). Setting `service.desired_count = 0` retains the resources during drainage. Omitting `service` while retaining jobs removes the service resources. For the last workload, keep the drained inputs and review a [complete application destroy plan](../applications/synthetic/dev/README.md#remove-the-complete-application).

### Standalone jobs and state ownership

For jobs, the [synthetic dev application](../applications/synthetic/dev/README.md) calls [`ecs_workload_iam`](../modules/ecs_workload_iam/README.md), [`ecs_task`](../modules/ecs_task/README.md) and optionally [`ecs_schedule`](../modules/ecs_schedule/README.md). The jobs share application state with the optional HTTP service. All workloads use the same foundation cluster.

| Responsibility | Foundation-managed long-running service | Standalone synthetic job |
| --- | --- | --- |
| Declaration | Foundation `ecs_services` entry | One key per selected job in the application root |
| Task definition, roles, execution policy and log group | Foundation state | Application state |
| Task security group | Foundation `ecs_service` module | Foundation `networking` module |
| Endpoint, S3 and optional database rules | Foundation security policy | Foundation security policy |
| Execution | ECS service maintains desired count | A trusted operator or EventBridge Scheduler invokes `RunTask` for one registered revision |
| Removal | Change the service configuration and review its plan | Remove the application resources while retaining the foundation |

1. The foundation creates a security group for each `ecs_job_networks` key. The `ecs_job_handoffs` map associates jobs with repository keys. The [`ecs_job_foundations` output](../environments/dev/outputs.tf) includes database metadata only for jobs with `database_access = true`.
2. The foundation operator passes the selected entries as `foundations`. The application uses one image digest, separate security groups and individual IAM roles. `synthetic-version` sets `entry_point = ["psql"]` and `command = ["--version"]`. `synthetic-db` leaves both unset and uses the restricted database credential. The application needs no `terraform_remote_state` data source. Bucket and key permissions still determine access to the two state objects.
3. Application Terraform registers each task definition and publishes [`ecs_job_launches`](../applications/synthetic/dev/outputs.tf). Each `run_task` object selects one revision ARN, the cluster, private subnets and that job's security group. A trusted operator reviews one request and invokes ECS directly. The output describes the intended launch. ECS callers can submit different network settings or container overrides.
4. The [`job_schedules` map](../applications/synthetic/dev/README.md#choose-schedules-for-deployed-jobs) defaults to `{}`. Each entry provisions a dedicated group, schedule, Scheduler role, inline policy and encrypted SQS dead-letter queue in application state. The `ecs_job_schedules` output includes both disabled and enabled schedules. Each target uses the corresponding job's revision, cluster, private subnets and security group. On-demand launches remain available.

For existing callers, `ecs_job_handoff` also contributes to the map and selects the singular `ecs_job_foundation` output. Both selectors must agree on any shared job's repository. At the application boundary, supply either the singular `foundation` for a database job or a nonempty `foundations` map. The singular `ecs_job_launch` is available only when a database job is deployed.

[Check the named container and its log stream](../applications/synthetic/dev/README.md#check-completion-and-logs) after each launch. A normal run reaches `STOPPED` when the essential container exits. Require the expected job-specific message and the application's zero exit code. The GuardDuty agent has its own exit code.

Before [removing a job](../applications/synthetic/dev/README.md#remove-only-the-application), disable its schedule, let active tasks finish and preserve required logs and dead-letter messages. Removing a schedule key deletes its queue. Removing a job key deletes its log group. Keep the foundation until all dependent jobs are retired. Refresh the handoff before deploying against a rebuilt foundation.

## Network placement

Fargate tasks use `awsvpc`, run in `compute_private` subnets, and receive no public IP. An optional shared internet-facing ALB uses only the Terraform-owned `ingress_public` subnet set. NAT Gateways use the separate `egress_public` subnet family, so ALB-to-task traffic remains VPC-local instead of sharing the stateful Network Firewall return-routing domain. Interface VPC Endpoints, including `ecr.api`, `ecr.dkr`, and `guardduty-data`, use `endpoint_private` subnets. ECR image layers use the S3 Gateway Endpoint. GuardDuty Runtime Monitoring telemetry uses the Terraform-owned `guardduty-data` Interface Endpoint rather than a GuardDuty-created duplicate endpoint.

Foundation-managed service HTTPS egress follows the effective workload egress mode. `development` defaults to `nat_only`, `production` defaults to `network_firewall`, and `minimal` defaults to `vpc_endpoints_only`. The synthetic HTTP service permits only private endpoint and S3 access. [Standalone job rules](../modules/networking/security_policy/README.md#ecs-task-rules) allow private endpoint and S3 access, plus optional RDS access on the configured listener port. They grant no general internet HTTPS egress in any mode.

Production defaults to three eligible AZs and development/minimal to two. Default `/24` families derive from the canonical `/16` `main_vpc_cidr`. Configure the service `primary_region` separately from the state backend Region. Review the [networking reference](../modules/networking/README.md) and the replacement actions in the plan before changing either.

### Optional private AWS service access

Use `additional_interface_endpoint_services` to add `bedrock-runtime` to the
mandatory Interface Endpoints. The default is `[]`. An enabled endpoint incurs
charges even if every service has a null digest.
All endpoints reuse private DNS, endpoint-private subnets, and the shared SG with
existing TCP/443 paths. No application-specific endpoint policy or authorization
logic is created. Existing service-keyed Terraform addresses remain stable.

Configure the same input locally and through GitHub
`ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` where `<env>-plan` resolves its variables.
Plan and Apply's internal Plan job default it to `[]`; resetting an enabled set
removes the optional endpoint. Review the exact plan, costs and regional service
availability. When troubleshooting connectivity, use the task's actual security
group and check API permissions separately from DNS and TLS connectivity.

## Canonical service interface

Operators maintain one `ecs_services` map for foundation-managed services. Baseline derives the narrower ECR, IAM, ALB, security-policy, and ECS-runtime maps from it.

The following excerpt shows the service-wide and primary-container settings. The service configuration also supports `sidecars`, `depends_on`, `task_volumes`, `mount_points`, `ephemeral_storage_gib`, and container start/stop timeouts. See the [canonical declarations](../baseline/variables.tf) for the complete type and the [module usage reference](../modules/ecs_service/README.md#multi-container-configuration) for these additions.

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

The `dev`, `staging` and `prod` samples register `test` with `image_digest = null` and `desired_count = 3`. The count takes effect only after a digest is selected and the service is deployed. Even when the foundation's `ecs_services` output is empty, [application-owned services](#application-owned-long-running-services) and [standalone jobs](#standalone-jobs-and-state-ownership) can run on the shared cluster.

### Fixed versus autoscaled desired-count ownership

`scaling = null` means the service is fixed-count. Terraform owns `desired_count` and the runtime validator requires the live ECS desired count to equal the configured value exactly.

A non-null `scaling` object means the service is autoscaled. The configured `desired_count` is bootstrap capacity used when the ECS service is created; after creation, Application Auto Scaling owns subsequent desired-count changes within `min_capacity` and `max_capacity`. Terraform must not reset a legitimate runtime scaling decision back to the bootstrap count.

`modules/ecs_service` therefore keeps fixed and autoscaled ECS services on separate Terraform resources. Fixed services use `aws_ecs_service.services`; autoscaled services use `aws_ecs_service.autoscaled_services` with `lifecycle.ignore_changes = [desired_count]`. This split is required because Terraform lifecycle behavior cannot be selected conditionally for individual `for_each` instances.

Existing fixed-count services retain the original `aws_ecs_service.services` address when they do not opt into scaling.

Changing an existing service between fixed and autoscaled classes changes the Terraform resource address. The module does not provide an automatic state migration for that transition. Review its plan and disruption implications. Clearing a deployed service's digest removes it from the deployable map and can plan resource deletion. Keep the digest in place during [production retirement](#production-availability-and-retirement).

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

Baseline accepts `enhanced`, `enabled`, or `disabled` for `container_insights`. It uses `enhanced` when the workload root omits the input or passes `null`.

When Container Insights is enabled, the module also owns the performance log group:

```text
/aws/ecs/containerinsights/<cluster-name>/performance
```

Terraform manages that log group's retention, workload logs-CMK encryption, tags, and resource-backed metadata. The workload `ecs_cluster` output includes cluster identity, the resource-backed Container Insights setting, and `container_insights_log_group` metadata; the log-group value is `null` when Container Insights is disabled.

The baseline resolves [Fargate Runtime Monitoring enrollment](#deployment-profile-policy) and passes the resulting boolean to `modules/ecs_cluster`. The cluster module writes the `GuardDutyManaged` tag. The workload `ecs_cluster` output exposes two values for validation.

- `guardduty_fargate_runtime_monitoring_enabled` is the effective boolean.
- `guardduty_managed_tag_value` is the tag string from the Terraform-managed cluster.

The runtime validator checks that the tag matches the boolean, then compares both with the live cluster tag.

## ECS services and task definitions

`modules/ecs_service` receives only deployable services from baseline. For each low-level service entry it owns a task security group, a Terraform-managed service log group, a task definition, and an ECS service.

Task definitions use Fargate, `awsvpc`, Linux, and either `X86_64` or `ARM64`. The module validates supported Fargate CPU/memory combinations. The platform version is explicit, defaults to `LATEST`, and is exposed from the resource as `ecs_services[service].platform_version` for exact validation.

Each task definition uses separate per-service task execution and application task roles, shared by every configured container. It contains one essential primary container named for the stable service key, with one TCP port mapping, plaintext environment values, approved ECS-native secret references, and the `awslogs` driver. A service can include up to nine sidecars. Omit `sidecars` for a single application container.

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

Routine scalar and capability checks no longer have parallel HCL validators: [AWS rejects incompatible task CPU/memory](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task-cpu-memory-error.html), the locked [provider validates task storage and architecture](https://github.com/hashicorp/terraform-provider-aws/blob/v6.75.0/internal/service/ecs/task_definition.go), and ECS specifies [container](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_ContainerDefinition.html) and [health-check](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_HealthCheck.html) limits. Some errors therefore occur during provider/API operations rather than custom variable validation. Mocked offline plans do not establish API acceptance. Empty command arguments are passed through, and ranks need only be numeric with strictly decreasing dependency edges; neither relaxation changes rendering or executable readiness guarantees.

## Deployment health

Both fixed and autoscaled services apply the canonical `deployment` settings directly to the ECS service:

- `minimum_healthy_percent` controls the lower deployment bound as a percentage of desired tasks;
- `maximum_percent` controls the upper deployment bound; and
- `health_check_grace_period_seconds` tells ECS how long after task startup to ignore unhealthy load-balancer, VPC Lattice, and container health checks.

The existing deployment circuit breaker remains enabled with automatic rollback. The deployment settings are exposed through resource-backed service outputs so `validate-ecs-runtime.sh` can compare the exact live ECS values with Terraform.

## Production availability and retirement

The [production retirement procedure](production-retirement.md) applies to `dev`, `staging` or `prod` when the foundation's applied `deployment_profile` is `production`.

### Normal operation

For each deployable foundation service, the `production` profile requires a fixed `desired_count >= 2` or an autoscaling `min_capacity >= 2`. It sets `availability_zone_rebalancing = "ENABLED"`. The other profiles pass `null`, leaving rebalancing unspecified.

The [runtime validator](../scripts/validation/lib/ecs-runtime/services.sh) also requires `minimum_healthy_percent = 100` and `maximum_percent >= 200` for production. The [baseline input checks](../baseline/variables.tf) accept a wider range. If the deployment requires one running task in each of three AZs, verify live task placement even when rebalancing is enabled.

### Retirement order

1. **Retire dependent applications first.** Application owners [disable schedules and drain jobs](../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks), [drain services](../applications/synthetic/dev/SERVICE.md#retire-the-service) and preserve required logs and dead-letter messages. Remove the dependent resources through their [application state](../applications/synthetic/dev/README.md#remove-the-complete-application) and verify removal before retiring the foundation.
2. **Prepare the foundation.** Keep the production profile, image digests and normal capacity settings in place. Review and apply the plan with `production_retirement_mode = true`. The [baseline](../baseline/locals.tf) derives a desired count of zero for deployable foundation services and sets both autoscaling bounds to zero. It leaves application-owned services, jobs and schedules unchanged.
3. **Verify live capacity.** Terraform ignores subsequent `desired_count` changes for autoscaled services. Confirm zero desired, running and pending tasks for every foundation service. Check that live scaling bounds are zero and that no scheduled scaling actions remain on those targets.
4. **Authorize durable cleanup.** The [Destroy workflow](../.github/workflows/terraform-destroy.yml) requires `delete_durable_retirement_data = true` even when the ECR repositories and Backup vault are empty. Follow the [runbook](production-retirement.md#actual-workflow-and-approval-order) for audit-log disposition and separate cleanup and destroy approvals.
5. **Review the saved foundation destroy plan.** After cleanup, the workflow [checks readiness](../scripts/deployment/validate-retirement-readiness.sh) before generating the plan and again before applying it. The ECS checks cover foundation services only. Application owners verify their own workloads have stopped.

ECR and ECS `force_delete` and Backup vault `force_destroy` remain `false` throughout production retirement. The `development` and `minimal` profiles set these flags to `true`.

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

Baseline calls [`modules/ecs_workload_iam`](../modules/ecs_workload_iam/README.md) with its derived `ecs_iam_services` map to create separate execution and application task roles for deployable foundation services. The synthetic application calls the same module separately for jobs and its HTTP service.

The task execution role is used by ECS/Fargate for platform operations. Its custom policy scopes primary and sidecar ECR pulls, CloudWatch Logs writes, declared Secrets Manager/SSM references, and optional KMS decrypt authority required to retrieve startup configuration. Baseline unions the configured containers' repository and secret/parameter resources; Secrets Manager selectors remain in `valueFrom` but are removed from IAM resource ARNs. Explicit startup-secret KMS authorization remains service-wide. The application task role is used by primary and sidecar code for runtime AWS API calls and has no policies by default. All containers in the task share its permissions. Optional `task_role_managed_policy_arns` attaches selected AWS-managed or same-account customer-managed IAM policies only to that task role. The baseline creates **the role and attachments**, not the application-specific managed policies: application owners provision and review their policies separately, then provide plan-known ARNs. No policy ARN is needed on first bootstrap. A registered null-digest service creates no task role or attachments, and ECS service launch waits for configured attachments when the digest is selected.

The optional `task_execution_kms_key_arns` field controls **ECS startup-secret decryption**. Its default empty set omits the `AllowExecutionKMSDecrypt` statement. Supply only the customer-managed KMS key ARNs needed to retrieve declared ECS-native Secrets Manager or SSM SecureString references. Resolve each key from the referenced secret or parameter metadata. Direct application SDK operations require application task-role authorization. Key policies and other KMS authorization constraints still apply.

The synthetic jobs and HTTP service enable [KMS access through CloudWatch Logs](../modules/ecs_workload_iam/README.md#encrypted-cloudwatch-logs) with `log_cmk_arn`. The execution role can then use the key for the specified log groups even when the startup-key set is empty. The module rejects a logging key that also appears in that set. Baseline services omit `log_cmk_arn`.

When Fargate Runtime Monitoring is enabled, the baseline resolves the regional AWS-hosted agent repository ARN shown below.

```text
arn:<partition>:ecr:<region>:<guardduty-agent-account-id>:repository/aws-guardduty-agent-fargate
```

The baseline supplies exactly this ARN through `guardduty_agent_ecr_repository_arns`. The agent grant allows only the following pull actions on that repository.

```text
ecr:BatchCheckLayerAvailability
ecr:GetDownloadUrlForLayer
ecr:BatchGetImage
```

Registry authorization remains the existing `ecr:GetAuthorizationToken` permission on `*`.

When Runtime Monitoring is disabled, the GuardDuty-agent repository set is empty and no GuardDuty-specific ECR statement is emitted. Application ECR repository scope remains separate and unchanged.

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
| Foundation service and job connectivity rules | `modules/networking/security_policy` |
| Synthetic HTTP service connectivity rules | [Application network module](../applications/synthetic/dev/service_network/main.tf) |

Every deployable service and each configured job receives the required Interface Endpoint and S3 relationships. Database access rules exist only when `database_access = true`. ALB/task rules exist only for deployable ingress services. General HTTPS egress for foundation-managed services exists for `nat_only` and `network_firewall` and is absent for `vpc_endpoints_only`.

Launch readiness is resource-granular: IAM execution-policy IDs and security-policy rule IDs feed `terraform_data` readiness checkpoints, and ECS service launch waits on those checkpoints. The task-security-group objects remain independently creatable so cross-component rules can reference them without creating module dependency cycles.

## Application Load Balancer

Baseline conditionally instantiates `modules/application_load_balancer`, yielding zero or one shared internet-facing HTTPS ALB in the exact Terraform-owned `ingress_public` subnet set. It includes a service only when the service is deployable **and** its `ingress` is non-null. Directly instantiating the low-level module with an empty service map still creates the shared ALB resources.

The listener uses a caller-supplied ACM certificate. If you omit `alb_ssl_policy` or set it to `null`, the ALB module uses `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`. The listener's default action is a fixed 404 response. Each ingress-enabled deployable service receives an `ip` target group and one explicit listener rule with at least one host-header or path-pattern condition.

The certificate must be in `primary_region` at the baseline interface. Target groups and their health checks use HTTP, so the implementation terminates frontend TLS rather than providing end-to-end TLS. The shared `alb_ingress_cidrs` set is not per-service authorization. Production deletion protection is enabled in normal posture and disabled through retirement intent, not by editing the module for each release.

The ALB module owns optional protected S3 access logging and, when enabled, one regional AWS WAFv2 Web ACL associated with the shared ALB. It does not own Route53, ACM certificate issuance, or application deployment orchestration. WAF is disabled by default; when enabled it starts in group-level Count mode with sampled requests disabled. ECS runtime validation compares the live association, managed rules, mode, metrics and sampling with Terraform, but observed Count/Block HTTP behavior requires separately controlled requests. Its resource-backed ALB and target-group ARN suffix outputs are consumed by both ALB request-count scaling and ingress-health monitoring.

## Operational health monitoring

`modules/monitoring` owns ECS operational notification alarms separately from the AWS-managed target-tracking alarms.

A task-deficit alarm is created for every deployable foundation-managed service when Container Insights is enabled. It evaluates the `ECS/ContainerInsights` expression `DesiredTaskCount - RunningTaskCount` once per minute and alarms when the deficit is greater than zero for three consecutive datapoints. Both ALARM and OK transitions notify the workload SecOps SNS topic, and missing data is treated as not breaching.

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

For `synthetic-db`, `ecs_job_foundations["synthetic-db"].database` supplies the address, port, database name and Secrets Manager key ARN. The database operator [provisions a restricted login and separate secret](../applications/synthetic/dev/README.md#provision-the-restricted-database-credential). Pass the full secret ARN to the application. The database job's execution role reads that secret and ECS injects its JSON fields at startup. Start a new task to pick up a changed credential. The version job receives no database settings, secret references or secret-key permissions.

## Application publication and release lifecycle

The following release workflow applies to foundation-managed services. The [synthetic application](../applications/synthetic/dev/README.md) supplies its job and HTTP digests directly to application Terraform. Use [distinct immutable tags](../applications/synthetic/dev/SERVICE.md#publish-the-http-image) when publishing both images from one commit to the same repository. The foundation release workflow updates only canonical `ecs_services` entries.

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

The [shared-cluster inventory](../scripts/validation/README.md#ecs-runtime-and-iam-validation) combines the foundation `ecs_services` output with independently approved application ARNs supplied through `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON`. Missing, unexpected and overlapping service identities fail validation.

Per-service configuration, IAM, health and instrumentation checks cover foundation-managed services. Application owners [verify their running services](../applications/synthetic/dev/SERVICE.md#verify-the-running-service) separately. For standalone jobs, [check the individual task and its logs](../applications/synthetic/dev/README.md#check-completion-and-logs). Service inventory cannot establish job completion.

`validate-ecr.sh` verifies repository identity, immutable tags, KMS encryption against the exact workload ECR CMK, the approved untagged-only lifecycle rule, and Terraform-backed profile lifecycle intent. `force_delete` is a Terraform/provider deletion behavior, not an ECR service attribute that can independently be read back as that flag.

`validate-ecs-runtime.sh` remains the single workload-baseline ECS validator entry point. Its helpers under `scripts/validation/lib/ecs-runtime/` split contract, cluster, service, GuardDuty, autoscaling, ingress, alarm, and summary checks without creating another validation layer.

For the cluster and its foundation-managed services, the runtime validator checks the following.

- the effective `ecs_cluster.guardduty_fargate_runtime_monitoring_enabled` boolean and the corresponding Terraform tag value,
- exact live `GuardDutyManaged` cluster tag;
- exact Container Insights setting and performance log-group retention/KMS identity;
- exact live ECS service inventory;
- service steady state and completed primary rollout;
- Fargate platform compatibility with GuardDuty when monitoring is enabled,
- canonical task definition matching the Terraform primary and generic sidecar inventory;
- exact optional ECS-native health-check configuration for primary and sidecars, plus running primary-container health (independent of GuardDuty and ALB checks);
- digest-pinned application images, configured logging, exact compute-private task networking, exact ALB `ingress_public` placement, and conditional database/ALB relationships;
- injected GuardDuty agent state on protected running tasks;
- GuardDuty ECS coverage state;
- Application Auto Scaling targets/policies; and
- Terraform-owned ECS operational alarms.

For protected running tasks, the validator accepts the GuardDuty-injected container as either the exact `aws-gd-agent` name or an AWS-generated name beginning with `aws-guardduty-agent-`. It still requires exactly one GuardDuty agent container, requires that agent to be `RUNNING`, requires the configured primary/sidecar inventory to remain valid, and rejects unexpected additional live containers.

### Container inventory compatibility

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
  The pinned provider's [volume expansion](https://github.com/hashicorp/terraform-provider-aws/blob/v6.75.0/internal/service/ecs/task_definition.go#L948-L988)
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

When monitoring is enabled and foundation-managed tasks are running, the validator queries GuardDuty through the workload detector. It requires exactly one matching ECS coverage record with the following values.

```text
ResourceDetails.ResourceType = ECS
FargateDetails.ManagementType = AUTO_MANAGED
CoverageStatus = HEALTHY
FargateDetails.Issues = []
top-level Issue = empty
```

When monitoring is disabled, the validator accepts no coverage record or one record for the expected detector, account, and ECS cluster with Fargate `ManagementType = DISABLED`.

The foundation validator skips coverage lookup when it has no deployable services or when protected foundation services have no running tasks. Cluster enrollment checks still apply. Record the services and protected tasks actually checked. Application owners must verify instrumentation for their own running tasks.

`validate-iam.sh` reads the effective cluster boolean to determine whether the execution role needs the GuardDuty agent repository grant. It verifies exact execution-role ECR scope, rejects broad or unexpected execution-policy permissions, verifies task/execution trust separation and generated `iam:PassRole` absence, and compares task-role managed attachments with the exact configured ARN set while rejecting inline task policies. It does not inspect effective permissions inside attached managed policies.

`validate-vpc-endpoints.sh` requires the complete Terraform-owned Interface Endpoint inventory, exact Terraform/live endpoint IDs, exactly one `guardduty-data` endpoint, and reuse of that endpoint rather than a duplicate unmanaged GuardDuty endpoint.

`validate-eventbridge.sh` verifies the GuardDuty Runtime coverage rule pattern, exact SecOps SNS target, shared DLQ, retry policy, and required input-transformer evidence fields.

`validate-security-operations.sh` owns the centralized organization contract. It compares the Terraform-managed GuardDuty feature subset exactly with AWS and also fails if AWS reports any additional organization feature or additional configuration as enabled outside the Terraform-managed contract.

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
- profile defaults and the workload override,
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

The `dev`, `staging`, and `prod` roots pass the nullable boolean
`enable_fargate_runtime_monitoring` to the [baseline](../baseline/variables.tf).
The [baseline](../baseline/locals.tf) resolves the setting once. Omitting the
input or passing `null` selects the `deployment_profile` default. Explicit
`true` and `false` override that default on every profile.

| `deployment_profile` | Omitted or `null` | `true` | `false` |
| --- | --- | --- | --- |
| `production` | Enabled | Enabled | Disabled |
| `development` | Enabled | Enabled | Disabled |
| `minimal` | Disabled | Enabled | Disabled |

The setting covers every Fargate service and standalone job on the shared
cluster. Disabling it removes Fargate runtime detection for that cluster.
The GuardDuty detector, organization policy, EC2 agent management, shared
endpoints, and coverage notifications remain in place.

### Cluster enrollment intent

Terraform sets `GuardDutyManaged=true` for an enrolled cluster and
`GuardDutyManaged=false` to exclude it from centralized Fargate agent management.
The choice applies across the cluster regardless of which state owns a task.

The foundation supplies `guardduty_agent_ecr_repository_arn` in the service and
job handoffs. It contains the regional agent repository ARN when monitoring is
enabled and `null` when disabled. After changing enrollment, refresh the
handoffs for existing workloads. Application owners update their own execution
roles and verify their tasks. The foundation retains ownership of the cluster.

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

When monitoring is enabled, the baseline requires a supported regional agent
repository mapping. Execution roles use the AWS-hosted `aws-guardduty-agent-fargate`
repository for agent pulls. The existing ECR actions are unchanged.

```text
ecr:GetAuthorizationToken
ecr:BatchCheckLayerAvailability
ecr:GetDownloadUrlForLayer
ecr:BatchGetImage
```

When monitoring is disabled, execution roles must have no agent repository grant.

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

For a new enrolled cluster with central Fargate agent management already
enabled and prerequisites in place, the first service deployment should
receive GuardDuty instrumentation at task launch.

### Cost-conscious design

GuardDuty Runtime Monitoring adds monitored-vCPU cost and consumes task
resources for the injected security sidecar. The baseline leaves task CPU
and memory settings unchanged. Use Container Insights under representative
load to size tasks with the agent running.

### Validation ownership

Security-operations validation owns the centralized GuardDuty contract:

```text
RUNTIME_MONITORING = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT = ALL
EKS_ADDON_MANAGEMENT = NONE
```

`validate-ecs-runtime.sh` and `validate-iam.sh` both read
`ecs_cluster.guardduty_fargate_runtime_monitoring_enabled`. A missing or
non-boolean value fails validation. In either mode, workload validators check
application image permissions, private ECR and S3 access configuration,
exactly one Terraform-owned `guardduty-data` endpoint, and the coverage
notification rule. Network configuration checks do not prove reachability.

| Check | Monitoring enabled | Monitoring disabled |
| --- | --- | --- |
| Terraform and live cluster tag | `GuardDutyManaged=true` | `GuardDutyManaged=false` |
| Agent image pull permissions | Exact regional repository | No agent repository grant |
| Fargate platform | Linux 1.4.0 or later | No GuardDuty-specific version check |
| Running tasks | Exactly one `RUNNING` GuardDuty agent per task | Agent not required |
| Coverage when checked | `AUTO_MANAGED`, `HEALTHY`, no unresolved issues | Absent or `DISABLED` |

Cluster tag checks apply even with no foundation-managed services. In that
case the validator skips live coverage. With monitoring enabled, it also skips
coverage if no protected foundation-managed tasks are running. Application
owners verify their own service and job instrumentation separately.

## Operational boundaries

The application owner controls each schedule's UTC expression and activation. The invocation role trusts EventBridge Scheduler for the workload account and the dedicated schedule group. It can launch the selected revision on the approved cluster, pass the two job roles to ECS tasks and send failed invocations to its queue. Review both the target and the role policy when changing revisions.

Automatic invocation retries are disabled. [Check Scheduler delivery and ECS results separately](../applications/synthetic/dev/README.md#diagnose-a-missed-or-failed-run) before deciding whether to rerun a job. Executions can overlap. The application owner manages database logins and schema migrations. The baseline supplies no automated ECS task containment.

Plan separately for application-specific DNS and certificates, custom WAF policies, ECS Exec access and long-term image retention. The supplied task definitions target Linux Fargate.

## Implementation references

See [canonical inputs](../baseline/variables.tf), [runtime derivation](../baseline/locals.tf), [ECS services](../modules/ecs_service/main.tf), [standalone tasks](../modules/ecs_task/main.tf), [EventBridge schedules](../modules/ecs_schedule/main.tf), [workload IAM](../modules/ecs_workload_iam/main.tf), [ALB](../modules/application_load_balancer/main.tf), [runtime validator entry point](../scripts/validation/validate-ecs-runtime.sh), [service checks](../scripts/validation/lib/ecs-runtime/services.sh), [GuardDuty checks](../scripts/validation/lib/ecs-runtime/guardduty.sh), and [image publication](../scripts/deployment/deploy-application.sh).
