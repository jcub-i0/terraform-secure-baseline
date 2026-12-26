# ECS Schedule Module

## Overview

The `ecs_schedule` module configures one native Amazon EventBridge
Scheduler schedule for an existing standalone ECS Fargate task
definition.

Instantiate the module once per scheduled job in application-owned
Terraform state. The calling application controls schedule selection,
execution frequency and activation.

Existing task definitions remain available for independent on-demand
execution. For a worked example, see the [synthetic application runbook](../../applications/synthetic/dev/README.md#choose-schedules-for-deployed-jobs)
for selection, activation, delivery checks and retirement.

## Resources

| Resource | Responsibility |
| --- | --- |
| Scheduler schedule group | Dedicated trust boundary |
| Scheduler schedule | Native ECS RunTask invocation |
| IAM role | Scheduler execution identity |
| Inline IAM policy | Scoped task launch, role passing and DLQ delivery |
| Standard SQS queue | Encrypted dead-letter delivery with 14-day retention |

## Inputs

| Input | Description |
| --- | --- |
| `name` | Unique, stable name for the schedule, group and IAM role |
| `environment` | Environment tag |
| `account_id` | Workload AWS account ID |
| `schedule_expression` | EventBridge Scheduler expression evaluated in UTC |
| `enabled` | Schedule activation, defaults to `false` |
| `cluster_arn` | Exact ECS cluster ARN |
| `task_definition` | Revision ARN, execution role ARN and task role ARN |
| `network` | Private compute subnet IDs and dedicated job security group |
| `platform_version` | Linux Fargate platform version |

The `task_definition` input accepts one entry from the
[ecs_task module](../ecs_task/README.md) task definitions output.

## Output

The `schedule` output exposes the schedule ARN, name, group, configured
state, task definition revision ARN, Scheduler execution role ARN and
dead-letter queue ARN and URL.

## Security and execution

Schedules default to disabled. Each invocation requests one Fargate
task using the supplied private subnets and dedicated security group.
Public IP assignment is disabled.

The Scheduler execution role trusts EventBridge Scheduler within the
workload account and dedicated schedule group. Its permissions cover
the selected task definition revision, cluster, ECS roles and
dead-letter queue.

The calling application owns the task definition, workload permissions,
schedule activation and release sequencing.

## Failure handling

Automatic invocation retries are disabled. The maximum event age is
300 seconds. Failed target invocations can be delivered to the
schedule's encrypted standard SQS dead-letter queue.

Scheduler delivery does not establish successful task startup or
application completion. Inspect ECS task status, the named application
container's exit code and its CloudWatch logs separately.

Disable schedules and confirm outstanding executions have finished
before retiring dependent application resources. Preserve required
dead-letter messages before removing the queue.
