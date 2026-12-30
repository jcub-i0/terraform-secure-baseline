# ECS Task Module

Registers standalone Linux Fargate jobs in application state. Each `tasks` key creates a task definition and an encrypted CloudWatch log group. Registration launches nothing. Use [EventBridge Scheduler](../ecs_schedule/README.md) or an authorized on-demand launcher to run a revision. For a continuously maintained task count, use [`ecs_service`](../ecs_service/README.md).

## Define a job

This `tasks` input uses the role pair from the [workload IAM example](../ecs_workload_iam/README.md#configure-a-workload). The application supplies the reviewed digest, including `sha256:`, and an image containing the executable.

```hcl
tasks = {
  report = {
    image              = "${var.job.repository.repository_url}@${var.image_digest}"
    cpu                = 256
    memory             = 512
    execution_role_arn = module.job_iam.execution_roles["report"].arn
    task_role_arn      = module.job_iam.task_roles["report"].arn
    entry_point        = ["/usr/local/bin/report"]
    command            = ["--format", "csv"]
  }
}
```

The module also requires `name_prefix`, `environment`, `primary_region`, `logs_cmk_arn` and `cloudwatch_retention_days`. Configure the provider for the intended Region. `primary_region` sets the logging destination. [`tasks`](variables.tf) defaults to `{}`, which creates no jobs.

### Job configuration

The job key names the essential primary container. Each job uses `awsvpc` networking. All containers share the task budget, roles and log group.

| Field | Requirement or default |
| --- | --- |
| `image` | Required for every container. Use `repository@sha256:<64 lowercase hexadecimal characters>`. |
| `cpu`, `memory`, `cpu_architecture` | Required task CPU units and memory in MiB. Architecture defaults to `X86_64`. |
| `execution_role_arn`, `task_role_arn` | Supply separate roles for ECS startup and application code. |
| `entry_point`, `command` | Optional string lists. Omit both to use image defaults. Setting only `command` keeps the image entry point. |
| `environment_variables`, `secrets` | Empty maps by default. Keep sensitive values out of plaintext. Pass Secrets Manager or SSM references in `secrets`. |
| `task_volumes`, `mount_points` | Empty by default. Primary mounts require a declared `source_volume` and `container_path`. `read_only` defaults to false. Volumes are task-local. |
| `ephemeral_storage_gib` | Defaults to `null`, leaving task storage at the platform default. |
| `sidecars`, `depends_on` | Optional companion map and primary startup dependency list. Both default to empty. |

### Sidecars and startup dependencies

Give each sidecar a name distinct from the primary and a pinned `image`. Job sidecars default to **`essential = false`**. They also accept `command`, `environment_variables` and `secrets` with the same defaults as the primary. Only the primary accepts mounts, `entry_point` and dependencies.

Each `depends_on` entry specifies a sidecar `container_name` and a `condition`. `START` waits for startup. `COMPLETE` waits for any exit and `SUCCESS` requires exit code zero. Both exit conditions require a nonessential sidecar. Jobs have no `HEALTHY` condition or sidecar dependency chains.

## Wire IAM and logs

[Terraform](main.tf) creates family `<name_prefix>-job-<job>` and log group `/aws/ecs/<name_prefix>/jobs/<job>`. All containers use `awslogs` with stream prefix `ecs`.

Derive the exact log-group ARN from that name before creating IAM roles. Feeding the task module's outputs back into IAM creates a dependency cycle. Pass `logs_cmk_arn` as the workload's [`log_cmk_arn`](../ecs_workload_iam/README.md#encrypted-cloudwatch-logs). Grant startup access to each required repository, secret, parameter and decryption key separately.

## Launch and verify

The [outputs](outputs.tf) are keyed by job. `task_definitions` includes the revision ARN, family, revision and both role ARNs. `log_groups` includes the ARN and name.

1. Confirm policies and network rules are ready. The launcher needs `ecs:RunTask` on the selected revision and `iam:PassRole` for both roles. Select the cluster, private subnets, dedicated job security group and compatible platform. Disable public IP assignment.
2. [Verify the execution](../../applications/synthetic/dev/README.md#check-completion-and-logs). Check for ECS failures, confirm the revision and require a zero exit from the named application container and the expected log output.
3. Before removal, [disable schedules and drain tasks](../../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks). Preserve required logs and dead-letter messages.

## Local validation

The [existing checks](tests/task_definitions.tftest.hcl) cover task configuration with a mocked provider. Run them from the repository root with the locked provider available.

```sh
terraform -chdir=modules/ecs_task init -backend=false -lockfile=readonly
terraform -chdir=modules/ecs_task validate
terraform -chdir=modules/ecs_task test -filter=tests/task_definitions.tftest.hcl
```
