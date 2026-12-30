# ECS Workload IAM Module

Creates two roles per [service](../ecs_service/README.md) or [standalone job](../ecs_task/README.md). ECS uses the **execution role** to pull images, write logs and retrieve startup secrets. Containers use the **task role** for application calls. The task role starts with no policies.

Call this module in the state that owns the workload. If the shared `iam` module previously managed your ECS roles, review the [address change](#address-change) before applying.

## Configure a workload

Supply `name_prefix`, `environment`, `account_id` and `primary_region`. The [`workloads` map](variables.tf) defaults to `{}`. Use the same prefix and keys as the consuming module. Role names follow `<name_prefix>-<workload>-ecs-execution` and `<name_prefix>-<workload>-ecs-task`. Choose distinct keys for jobs and services sharing a prefix.

This example assumes a caller one directory below the repository root with the `ecs_job_foundations["report"]` entry in `var.job`.

```hcl
data "aws_partition" "current" {}

module "job_iam" {
  source = "../modules/ecs_workload_iam"

  name_prefix    = var.job.name_prefix
  environment    = var.job.environment
  account_id     = var.job.account_id
  primary_region = var.job.primary_region

  workloads = {
    report = {
      ecr_repository_arns                 = [var.job.repository.arn]
      guardduty_agent_ecr_repository_arns = var.job.guardduty_agent_ecr_repository_arn[*]
      log_cmk_arn                         = var.job.logging.kms_key_arn
      log_group_arns = [
        "arn:${data.aws_partition.current.partition}:logs:${var.job.primary_region}:${var.job.account_id}:log-group:/aws/ecs/${var.job.name_prefix}/jobs/report"
      ]
    }
  }
}
```

Derive log-group ARNs from the names below. Passing log-group outputs back into IAM creates a dependency cycle because the task definitions already consume the roles.

| Workload | Group name |
| --- | --- |
| Service | `/aws/ecs/<name_prefix>/<service>` |
| Job | `/aws/ecs/<name_prefix>/jobs/<job>` |

## Trust and permissions

[Both roles](main.tf) trust `ecs-tasks.amazonaws.com`. `aws:SourceAccount` must match `account_id` and `aws:SourceArn` must match `arn:<partition>:ecs:<primary_region>:<account_id>:*`. This trust covers ECS across the account and Region. Scope the launcher's `iam:PassRole` separately.

The execution role uses a custom inline policy. Only `ecr:GetAuthorizationToken` uses `*` as its resource. Supply exact ARNs for the following grants. Optional sets default to empty.

| Workload field | Grant |
| --- | --- |
| `ecr_repository_arns` (required) | Pull images from the primary and sidecar repositories. |
| `guardduty_agent_ecr_repository_arns` | Pull from the regional GuardDuty agent repository when [monitoring is enabled](../../docs/ecs-runtime-design.md#deployment-profile-policy). |
| `log_group_arns` (required) | Create streams and write events. Omit the `:*` suffix. The module adds it for stream access. |
| `execution_secret_arns` | `secretsmanager:GetSecretValue` on full secret ARNs including the six-character suffix. Remove ECS key and version selectors. |
| `execution_ssm_parameter_arns` | `ssm:GetParameters` on full parameter ARNs. Resolve names and paths first. |
| `task_execution_kms_key_arns` | `kms:Decrypt` on keys needed for startup secrets and parameters. Use key ARNs and omit unrelated keys, including the ECR key. |
| `log_cmk_arn` | Optional CloudWatch Logs key, default `null`. Conditions below. |

`task_role_managed_policy_arns` attaches existing policies **only to the application task role**. Supply plan-time-known AWS-managed or same-account customer-managed policy ARNs in the current partition. Removing an ARN detaches the policy. Review policy contents, versions and effective access independently.

### Encrypted CloudWatch Logs

The [synthetic jobs and service](../../applications/synthetic/dev/main.tf) pass the same key to `log_cmk_arn` here and `logs_cmk_arn` on the task or service module. Foundation services omit `log_cmk_arn`. The optional grant requires an exact key ARN and at least one exact log-group ARN in the same account, Region and partition.

Both statements require `kms:ViaService = logs.<primary_region>.amazonaws.com` and `kms:CallerAccount = <account_id>`.

- `AllowLogKeyUse` permits `kms:Encrypt`, `kms:Decrypt`, `kms:ReEncrypt*` and `kms:GenerateDataKey*` only when `kms:EncryptionContext:aws:logs:arn` matches a supplied group ARN.
- `AllowLogKeyDescription` permits `kms:DescribeKey` without an encryption context.

The module rejects a logging key listed in `task_execution_kms_key_arns` because that grant would bypass the Logs conditions. The key policy must permit access. The deployer associating the key with the group also needs its own `kms:DescribeKey` permission.

## Outputs and launch order

[`execution_roles` and `task_roles`](outputs.tf) return each role's name and ARN by workload key. Pass both ARNs to the task definition.

For services, also pass `execution_policy_ids` and `task_role_policy_attachment_ids` to `ecs_service`. The first map includes every workload's inline policy ID. The second contains attachment ID sets only for workloads with managed policies. For jobs, wait for the policies before launching or activating a [schedule](../ecs_schedule/README.md).

## Address Change

The module path changed from `module.baseline.module.iam` to `module.baseline.module.ecs_workload_iam`. Instance keys and AWS names stay the same. There are no automatic state moves. **Stop if the plan proposes deleting and recreating existing roles.** New deployments need no migration.

| Before | After |
| --- | --- |
| `module.baseline.module.iam.aws_iam_role.ecs_task_execution_roles["<service>"]` | `module.baseline.module.ecs_workload_iam.aws_iam_role.ecs_task_execution_roles["<service>"]` |
| `module.baseline.module.iam.aws_iam_role.ecs_task_roles["<service>"]` | `module.baseline.module.ecs_workload_iam.aws_iam_role.ecs_task_roles["<service>"]` |
| `module.baseline.module.iam.aws_iam_role_policy.ecs_task_execution_policies["<service>"]` | `module.baseline.module.ecs_workload_iam.aws_iam_role_policy.ecs_task_execution_policies["<service>"]` |
| `module.baseline.module.iam.aws_iam_role_policy_attachment.ecs_task_managed_policies["<service>\|<arn>"]` | `module.baseline.module.ecs_workload_iam.aws_iam_role_policy_attachment.ecs_task_managed_policies["<service>\|<arn>"]` |

## Validation

Run the [existing plan checks](tests/ecs_execution_policy.tftest.hcl) from the repository root with the locked provider available.

```sh
terraform -chdir=modules/ecs_workload_iam init -backend=false -lockfile=readonly
terraform -chdir=modules/ecs_workload_iam test
```

[`validate-iam.sh`](../../scripts/validation/validate-iam.sh) checks deployed foundation roles, execution policies and task-role attachments. Application owners verify their own roles and effective permissions.
