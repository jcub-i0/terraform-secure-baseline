# ECS Schedule Module

Creates one EventBridge Scheduler schedule per module call in application state. Each invocation requests one private Fargate task at an exact revision. **Schedules start disabled.** The same revision remains available for on-demand launches.

## Configure a schedule

Use one instance per scheduled job. The [synthetic application](../../applications/synthetic/dev/main.tf) passes a [task definition](../ecs_task/README.md) and the corresponding job network from the foundation.

| [Input](variables.tf) | Requirement |
| --- | --- |
| `name`, `environment`, `account_id` | Stable name for the schedule, group and IAM role, environment tag and 12-digit workload account ID. |
| `schedule_expression`, `enabled` | UTC expression with no flexible window. `enabled` defaults to `false`. |
| `cluster_arn`, `platform_version` | Exact cluster ARN in the workload account and provider Region, plus a compatible Linux Fargate version. |
| `task_definition` | One `task_definitions[job]` entry with the revision `arn`, `execution_role_arn` and `task_role_arn`. |
| `network` | `compute_private_subnet_ids` and a dedicated `security_group_id`. Public IP assignment is disabled. |

The [Scheduler role](main.tf) trusts Scheduler only for the supplied account and dedicated schedule group. It can run the selected revision on the specified cluster, pass the two roles to ECS tasks and send messages to its own dead-letter queue (DLQ).

The schedule waits for its invocation policy. The application must also ensure task policies and connectivity are ready before [activation](../../applications/synthetic/dev/README.md#activate-and-verify-one-schedule).

## Failure handling

Scheduler allows a **300-second event age and zero retries**. Failed invocations can reach the dedicated, SQS-encrypted standard DLQ. Messages expire after 14 days.

1. [Inspect the schedule](../../applications/synthetic/dev/README.md#inspect-a-provisioned-schedule) using the [`schedule` output](outputs.tf). It includes the ARN, name, group, state, target revision, Scheduler role ARN and DLQ ARN and URL.
2. Check delivery and the [ECS result](../../applications/synthetic/dev/README.md#check-completion-and-logs) separately. Successful delivery can still lead to startup failure or a nonzero application exit. [Investigate missed runs](../../applications/synthetic/dev/README.md#diagnose-a-missed-or-failed-run) before retrying.
3. [Disable schedules and drain tasks](../../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks) before removing dependencies. Preserve required DLQ messages before deleting the queue.
