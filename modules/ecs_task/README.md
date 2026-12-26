# ECS Task Module

## Overview

`ecs_task` registers standalone Linux/Fargate task definitions for application jobs. Each entry in `tasks` defines one independent job with its own task family, log group, and supplied IAM role references. An empty map creates no resources.

Unlike [`ecs_service`](../ecs_service/README.md), this module creates no ECS service or continuously maintained task count. It does not launch tasks. A separate authorized launcher must select the task-definition revision, cluster, network configuration, and Fargate platform version.

## Resources Created

For each job key, the module creates:

| Resource | Configuration |
| --- | --- |
| `aws_ecs_task_definition.jobs[job]` | Family `${name_prefix}-job-${job}`, `FARGATE` compatibility, `awsvpc` networking, Linux runtime, and the configured CPU, memory, architecture, and roles. |
| `aws_cloudwatch_log_group.job_logs[job]` | Name `/aws/ecs/${name_prefix}/jobs/${job}`, configured retention, and the supplied KMS key association. |

Both resources receive `Name`, `Environment`, and `Terraform = "true"` tags. All containers in a job use that job's log group, the `awslogs` driver, and stream prefix `ecs`.

## Inputs

| Input | Type | Default | Description |
| --- | --- | --- | --- |
| `name_prefix` | `string` | Required | Prefix for task families and log-group names. |
| `environment` | `string` | Required | Value of the `Environment` tag. |
| `primary_region` | `string` | Required | Region written into container logging options; does not configure the AWS provider. |
| `logs_cmk_arn` | `string` | Required | Existing customer-managed KMS key ARN for job log groups. |
| `cloudwatch_retention_days` | `number` | Required | Log retention in days. |
| `tasks` | `map(object(...))` | `{}` | Jobs keyed by stable job name; fields below. |

### Job configuration

The job key also names the primary container, which is always `essential = true`.

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `image` | `string` | Required | Primary image as `repository@sha256:<64 lowercase hexadecimal characters>`. |
| `cpu` | `number` | Required | CPU units for the whole task. |
| `memory` | `number` | Required | Memory in MiB for the whole task. |
| `execution_role_arn` | `string` | Required | Externally managed execution role for ECS image pulls, logging, and secret retrieval. |
| `task_role_arn` | `string` | Required | Externally managed application role used by the job containers. |
| `cpu_architecture` | `string` | `"X86_64"` | Task architecture; use an architecture supported by Fargate and the images, such as `ARM64`. |
| `entry_point` | `list(string)` | `null` | Primary executable and any fixed arguments, rendered as ECS `entryPoint`. Null omits the field. |
| `command` | `list(string)` | `null` | Primary command or arguments, rendered as ECS `command`. Null omits the field. |
| `environment_variables` | `map(string)` | `{}` | Primary plaintext environment variables. |
| `secrets` | `map(string)` | `{}` | Primary environment names mapped to ECS secret `valueFrom` references, such as Secrets Manager or SSM Parameter Store ARNs. |
| `task_volumes` | `set(string)` | `[]` | Names of task-local volumes; no EFS or host-path configuration. |
| `mount_points` | `list(object(...))` | `[]` | Primary-container mounts; schema below. |
| `ephemeral_storage_gib` | `number` | `null` | Task storage override in GiB; null omits the block and uses the platform default. |
| `sidecars` | `map(object(...))` | `{}` | Companion containers keyed by name; schema below. |
| `depends_on` | `list(object(...))` | `[]` | Primary-container startup prerequisites; schema below. |

The two overrides are independent. Omit both to use the image's `ENTRYPOINT` and `CMD`. To run a different executable, set `entry_point` and pass arguments as separate `command` elements. Setting only `command` leaves the image's entry point in place.

Each `mount_points` entry requires `source_volume` and `container_path` strings, with optional `read_only` boolean defaulting to `false`. Every `source_volume` must be declared in the job's `task_volumes`. Mounts are currently exposed only for the primary container.

### Sidecars and startup dependencies

Each `sidecars.<name>` object supports:

| Field | Type | Default | Description |
| --- | --- | --- | --- |
| `image` | `string` | Required | Digest-pinned image, using the same rule as the primary. |
| `essential` | `bool` | `false` | Set explicitly to `true` for a companion whose continued operation is required. |
| `command` | `list(string)` | `null` | Optional command override. |
| `environment_variables` | `map(string)` | `{}` | Sidecar plaintext environment variables. |
| `secrets` | `map(string)` | `{}` | Sidecar environment names mapped to secret references. |

Sidecar names must differ from the primary job key. All containers share task-level CPU/memory allocation and IAM role references; there are no per-container roles or resource-budget inputs.

Each job-level `depends_on` entry requires two strings: `container_name`, naming an existing sidecar, and `condition`:

- `START`: wait for the sidecar to start.
- `COMPLETE`: wait for the sidecar to finish, regardless of exit status.
- `SUCCESS`: wait for the sidecar to finish with exit status zero.

`COMPLETE` and `SUCCESS` require a nonessential sidecar. Only the primary can declare dependencies. Sidecars support `command` but have no `entry_point` or mount inputs. The module provides no health checks, startup or shutdown timeouts, sidecar-to-sidecar graphs or `HEALTHY` dependencies. A nonessential sidecar is not an ongoing readiness guarantee.

## Outputs

Both outputs are maps keyed by job name:

| Output | Per-job fields |
| --- | --- |
| `task_definitions` | `arn`, `family`, `revision`, `execution_role_arn`, `task_role_arn` |
| `log_groups` | `arn`, `name` |

The task-definition ARN identifies the registered revision. These outputs expose resource metadata, not launch authorization or IAM/network readiness attestations.

## Usage

This complete module call assumes a repository-root caller with an AWS provider configured for `us-east-1`. In an application repository, use a version-pinned source for this module. Replace the illustrative image digests, existing role ARNs, and KMS key ARN with your application resources.

```hcl
module "jobs" {
  source = "./modules/ecs_task"

  name_prefix               = "example-dev"
  environment               = "dev"
  primary_region            = "us-east-1"
  cloudwatch_retention_days = 14
  logs_cmk_arn              = "arn:aws:kms:us-east-1:123456789012:key/00000000-0000-0000-0000-000000000000"

  tasks = {
    archive = {
      image              = "123456789012.dkr.ecr.us-east-1.amazonaws.com/archive@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      cpu                = 256
      memory             = 512
      execution_role_arn = "arn:aws:iam::123456789012:role/archive-execution"
      task_role_arn      = "arn:aws:iam::123456789012:role/archive-task"
    }
    report = {
      image              = "123456789012.dkr.ecr.us-east-1.amazonaws.com/report@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
      cpu                = 256
      memory             = 512
      execution_role_arn = "arn:aws:iam::123456789012:role/report-execution"
      task_role_arn      = "arn:aws:iam::123456789012:role/report-task"
      entry_point        = ["/usr/local/bin/report"]
      command            = ["--format", "csv"]
    }
  }
}
```

## Security and Ownership

- **Images:** Custom validation requires digest pinning for every primary and sidecar image. It does not establish image provenance, availability, or safety.
- **IAM:** Roles, policies, trust, permissions boundaries, and `iam:PassRole` authorization are owned outside this module. [`ecs_workload_iam`](../ecs_workload_iam/README.md) provides reusable per-job execution and task roles; build its log-group ARNs from this module's `/aws/ecs/<name_prefix>/jobs/<job>` naming instead of consuming `log_groups`, which would create a dependency cycle. Role ARNs are passed through; the module does not enforce distinct roles or prove least privilege. Use separate execution/application roles and appropriate per-job scopes. Secret references are passed through without creating secrets or granting access.
- **Logs:** The module associates each log group with `logs_cmk_arn`. When using [`ecs_workload_iam`](../ecs_workload_iam/README.md#encrypted-cloudwatch-logs), pass the same key ARN as each job's `log_cmk_arn` to scope execution-role access to its log groups. The key policy must allow log delivery. Keep secret values out of plaintext environment variables and Terraform configuration.
- **State:** Instantiate this module in application-owned Terraform state. The calling root selects the backend and controls state separation. The foundation retains ownership of the cluster, network, and shared keys.

## Validation

The [native test file](tests/task_definitions.tftest.hcl) contains eight mocked-provider plan runs covering empty input, two independent jobs and role references, command/log/KMS rendering, task storage, sidecar defaults and `SUCCESS` rendering, plus rejection of mutable primary/sidecar images, undeclared volumes, and missing dependencies.

From the repository root, with Terraform supporting `mock_provider` and the locked AWS provider available:

```sh
terraform -chdir=modules/ecs_task init -backend=false -lockfile=readonly
terraform -chdir=modules/ecs_task validate
terraform -chdir=modules/ecs_task test -filter=tests/task_definitions.tftest.hcl
```

Initialization may download providers; use a prepopulated provider mirror/cache for offline execution. The tests use `mock_provider "aws"` and `command = plan`. They check Terraform configuration and generated values, not real task startup, dependency timing, image pulls, effective IAM permissions, secret retrieval, or log delivery.

## Launch responsibilities

This module registers task definitions and creates log groups. The launcher needs `ecs:RunTask` for the intended task definition and `iam:PassRole` for its roles. For a private launch, select the cluster, private subnets, approved security groups, and a compatible Fargate platform version. Disable public IP assignment.

The caller manages scheduling, retries, deadlines, and failure alerts. For a migration job, check that the migration container exited successfully before promoting the release. The provider and AWS enforce supported CPU and memory combinations and other service limits.
