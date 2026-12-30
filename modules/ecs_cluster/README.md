# ECS Cluster Module

Creates the shared `<name_prefix>-ecs` cluster for a workload environment. The foundation keeps the cluster even when `ecs_services = {}`. Independent applications can run [services](../ecs_service/README.md) and [standalone jobs](../ecs_task/README.md) on it from their own Terraform states.

## Configuration

[Baseline](../../baseline/main.tf) supplies the following [inputs](variables.tf). Only `container_insights` has a module default.

| Input | Effect |
| --- | --- |
| `name_prefix`, `environment` | Cluster name prefix and environment tag. |
| `container_insights` | `enhanced` by default. Also accepts `enabled` and `disabled`. |
| `cloudwatch_retention_days`, `logs_cmk_arn` | Retention and customer-managed key for the performance log group. |
| `guardduty_fargate_runtime_monitoring_enabled` | Sets the cluster's `GuardDutyManaged` tag to the string `"true"` or `"false"`. |

With Container Insights enabled, [Terraform creates](main.tf) `/aws/ecs/containerinsights/<name_prefix>-ecs/performance` before the cluster. Disabling Insights removes this group and disables foundation task-deficit alarms. Service and job log groups have separate owners.

The workload input `enable_fargate_runtime_monitoring` defaults to true for `production` and `development` and false for `minimal`. An explicit boolean overrides any profile. The setting affects **all Fargate workloads on the cluster**. Security Operations manages the organization policy. GuardDuty injects and manages the agent on eligible tasks. See [monitoring prerequisites](../../docs/ecs-runtime-design.md#guardduty-fargate-runtime-monitoring-contract).

## Outputs

The workload root combines the [module outputs](outputs.tf) in [`ecs_cluster`](../../baseline/outputs.tf).

| Module outputs | Use |
| --- | --- |
| `cluster_arn`, `cluster_name` | Root fields `arn` and `name`. Use the ARN for placement and the name for scaling IDs and alarm dimensions. |
| `container_insights`, `container_insights_log_group` | Configured mode and log group ARN, name, retention and key. The group is `null` when disabled. |
| `guardduty_fargate_runtime_monitoring_enabled`, `guardduty_managed_tag_value` | Requested participation and the tag recorded by Terraform. Verify live coverage separately. |

## Verify shared workloads

An empty foundation service map does **not** mean the cluster is empty.

1. Set `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON` to a JSON array of unique, independently approved application service ARNs. Use `[]` when there are none. Exclude foundation services and standalone jobs. The [inventory check](../../docs/validation-checklist.md#shared-cluster-inventory) requires an exact match between the combined service list and live ECS membership.
2. Check cluster settings, the performance log group when enabled and the live tag. [GuardDuty coverage checks](../../docs/validation-checklist.md#guardduty-fargate-coverage) skip clusters with no foundation services, even if applications are running.
3. Application owners verify their own rollout, task health, job completion and instrumentation. Before foundation retirement, [drain and remove dependent applications](../../docs/production-retirement.md#retire-dependent-applications) through their owning states.
