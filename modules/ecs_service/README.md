# ECS Service Module

Runs long-lived Linux Fargate services on an existing [ECS cluster](../ecs_cluster/README.md). Each `services` key creates a service, task definition, task security group and encrypted log group. Use [`ecs_task`](../ecs_task/README.md) for jobs that run to completion.

## Choose the owner

| Caller | Configuration |
| --- | --- |
| [Foundation](../../baseline/locals.tf) | Configure [`ecs_services`](../../docs/ecs-runtime-design.md#canonical-service-interface). Baseline resolves repository URLs, digests, IAM roles, secret references and optional ingress. A null primary `image_digest` keeps the repositories but defers the runtime. All sidecars need digests before deployment. |
| [Independent application](../../applications/synthetic/dev/main.tf) | Read the selected `ecs_service_foundations` entry, supply the application digest and call this module from application state. The application owns its service, roles, connectivity rules and rollout. Keep its service key distinct from other workloads sharing the prefix. |

Both callers pass resolved `services` objects. This example shows a fixed-count service entry using an existing repository URL, reviewed digest and role pair. The caller also supplies the module inputs and readiness maps below.

```hcl
services = {
  api = {
    image              = "${var.repository_url}@${var.image_digest}"
    container_port     = 8080
    cpu                = 512
    memory             = 1024
    desired_count      = 2
    execution_role_arn = module.ecs_workload_iam.execution_roles["api"].arn
    task_role_arn      = module.ecs_workload_iam.task_roles["api"].arn

    health_check = {
      command = ["CMD", "/app/healthcheck"]
    }
  }
}
```

## Module inputs and launch order

| [Input](variables.tf) | Requirement or default |
| --- | --- |
| `name_prefix`, `environment`, `primary_region` | Required for naming, tagging and log delivery. |
| `cluster_arn`, `cluster_name` | Supply both from the same cluster. Scaling IDs use the name. |
| `vpc_id`, `compute_private_subnet_ids` | Required VPC and private subnet set. Tasks use `awsvpc` with public IP assignment disabled. |
| `logs_cmk_arn`, `cloudwatch_retention_days` | Required key ARN and retention for `/aws/ecs/<name_prefix>/<service>`. All containers use non-blocking `awslogs` with stream prefix `ecs`. |
| `platform_version`, `availability_zone_rebalancing` | `LATEST` and `null`. Rebalancing also accepts `ENABLED` or `DISABLED`. |
| `force_delete` | Required boolean controlling forced service deletion. |
| `services` | Map keyed by service name, default `{}`. |
| `execution_policy_ids`, `security_policy_rule_ids` | Maps default to `{}`. Supply an execution policy ID and a set of rule IDs for every service key. |
| `task_role_policy_attachment_ids` | Map of attachment ID sets, default `{}`. Include only configured services with task-role attachments. |

Pass the readiness outputs from [workload IAM](../ecs_workload_iam/README.md) and the network rule owner. The [service resources](main.tf) wait for those policies, attachments and rules. Role ARNs alone cannot establish that ordering. With no services, only the two `terraform_data` resources for execution policies and security rules remain.

The module creates the task security groups independently so the rule owner can consume `task_security_group_ids` and return rule IDs without a dependency cycle. [Foundation rules](../networking/security_policy/main.tf) cover endpoints, S3 and applicable HTTPS, database and ALB paths. The [synthetic service](../../applications/synthetic/dev/service_network/main.tf) owns its endpoint and S3 rules separately.

## Service configuration

The service key names the essential primary container. Supply `container_port` for its TCP host and container port, `cpu` in units and `memory` in MiB for the **whole task**, plus `execution_role_arn` and `task_role_arn`. `cpu_architecture` defaults to `X86_64`. Choose a compatible image and platform for `ARM64`.

Every `image` must end in `@sha256:` followed by exactly 64 lowercase hexadecimal characters. Use a nonempty repository reference without whitespace or extra `@` characters. A tag alone fails validation.

For each container, `environment_variables` and `secrets` default to empty maps. Keep names distinct. Use plaintext only for non-sensitive values. Map secret names to ECS `valueFrom` references. Baseline merges `secrets_manager_secrets` and `ssm_parameters` after checking for collisions. Give IAM the full secret ARN without selectors and the exact SSM parameter ARN.

### Multi-container configuration

`sidecars` defaults to `{}`. Use up to nine sidecars with names distinct from the primary. All containers share networking, roles and the task budget. Size the task for the full workload and any GuardDuty agent, which AWS injects separately.

| Field | Default and behavior |
| --- | --- |
| `sidecars.<name>.image`, `essential` | A pinned image is required. Service sidecars default to `essential = true`. |
| `cpu_units`, `memory_limit_mib`, `memory_reservation_mib` | Optional sidecar CPU shares, hard memory limit and soft reservation. All default to `null`. |
| `command`, `entry_point`, `read_only_root_filesystem` | Sidecar-only overrides. Null omits the field. |
| `port_mappings` | Sidecar list, default `[]`. Each `container_port` (1–65535) maps to the same host port. `protocol` defaults to `tcp` and also supports `udp`. Port numbers must be unique across the task. |
| `task_volumes`, `ephemeral_storage_gib` | Task-level volume names (default `[]`) and optional storage override (21–200 GiB). No EFS or host paths. |
| `mount_points` | Per-container list, default `[]`. Use a declared `source_volume`, `container_path` and optional `read_only` (default `false`). |
| `start_timeout_seconds`, `stop_timeout_seconds` | Optional per-container timeouts of 2–120 seconds. |
| `depends_on`, `dependency_rank` | Per-container dependency list (default `[]`) and sidecar-only numeric rank (default `0`). |

Use 1–255 letters, digits, underscores or hyphens for sidecar and volume names. Mount destinations must be unique per container and absolute. Avoid root, empty components, `.` or `..`, trailing slashes and surrounding whitespace.

Each dependency names a distinct prerequisite via `container_name` and `condition`. The primary can depend on any sidecar. Sidecars can depend only on sidecars of **lower rank**. Rank alone sets no startup order.

- `START` waits for startup. `HEALTHY` requires a configured health check on the prerequisite.
- `COMPLETE` waits for any exit. `SUCCESS` requires exit code zero. Both require a nonessential prerequisite.

See the [multi-container example](tests/multi_container.tftest.hcl) and [validation boundaries](../../docs/ecs-runtime-design.md#validation-ownership). The provider and ECS enforce task sizing, platform support and ordinary service limits.

## Deployment and health

Both service modes enable the deployment circuit breaker with automatic rollback. The `deployment` defaults are `minimum_healthy_percent = 100`, `maximum_percent = 200` and `health_check_grace_period_seconds = 0`. Baseline requires the maximum to be at least 100 and at least the minimum. The grace period tells ECS how long to ignore unhealthy checks after task startup.

A primary or sidecar `health_check` defaults to `null`. Supply a `command` using `CMD` with an executable and arguments, or `CMD-SHELL` with one shell command. The image must provide the probe and return zero for healthy. Defaults are `interval = 30`, `timeout = 5`, `retries = 3` and `start_period = 0`. Times are in seconds.

[Foundation validation](../../docs/validation-checklist.md#foundation-service-acceptance) compares all health definitions and polls live primary health when configured and running. Verify ALB target health and application responses separately. Application owners [verify their own services](../../applications/synthetic/dev/SERVICE.md#verify-the-running-service) even when shared-cluster inventory passes.

## Capacity and ingress

`desired_count` defaults to one. **Switching modes changes the Terraform address.** Review the plan for replacement. The module has no automatic state move.

| `scaling` | Resource | Who manages desired count |
| --- | --- | --- |
| `null` (default) | `aws_ecs_service.services` | Terraform reconciles the configured count. |
| Object | `aws_ecs_service.autoscaled_services` | Terraform sets the initial count and ignores subsequent changes. Application Auto Scaling manages capacity. |

For autoscaling, supply `min_capacity` and `max_capacity`. Baseline requires an initial count within those bounds, a minimum of at least one outside retirement and at least one metric. Each configured `cpu_target_percent`, `memory_target_percent` or `alb_requests_per_target` creates a target-tracking policy. Both `scale_in_cooldown_seconds` and `scale_out_cooldown_seconds` default to 300. AWS manages the target-tracking alarms.

Optional `target_group_arn` attaches only the primary container. Request-count scaling requires both that ARN and `alb_request_resource_label` built from [ALB outputs](../application_load_balancer/README.md) as `<load_balancer_arn_suffix>/<target_group_arn_suffix>`. Baseline requires ingress for this metric.

## Production and retirement

In normal `production`, baseline requires a fixed count or scaling minimum of at least two and enables AZ rebalancing. Runtime validation also requires 100% minimum healthy and at least 200% maximum. Verify [live placement](../../docs/validation-checklist.md#live-placement-and-target-health) separately.

Baseline sets `force_delete = true` for `development` and `minimal`. It stays false for `production`, including retirement in `dev`, `staging` or `prod`.

1. [Remove dependent applications](../../docs/production-retirement.md#retire-dependent-applications) through their own states.
2. **Keep foundation service entries and selected digests in place.** Retirement mode derives zero desired counts and scaling bounds. Clearing a digest would remove the service.
3. Autoscaled services still ignore desired-count changes. Use [retirement readiness](../../scripts/deployment/validate-retirement-readiness.sh) to verify zero desired, running and pending tasks, zero live bounds and no scheduled scaling actions before [reviewed cleanup and Destroy](../../docs/production-retirement.md#actual-workflow-and-approval-order).

## Outputs

[Outputs](outputs.tf) use the service key. `services` combines both modes and reports identity, platform, rollout settings and rebalancing. `task_definition_arns`, `task_security_group_ids` and `log_groups` identify the runtime resources.

`autoscaling_targets` reports registered targets and bounds. `autoscaling_cpu_policies`, `autoscaling_memory_policies` and `autoscaling_alb_request_policies` include only services using the corresponding metric.
