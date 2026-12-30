# Patch Management Module

Schedules operating system updates for tagged EC2 instances through AWS Systems Manager (SSM). [Compute](../compute/README.md#first-boot-and-patching) handles the initial Ubuntu upgrade. This module manages the recurring maintenance window, target, Run Command task and service role. It exports no Terraform outputs.

## Schedule and targets

[Baseline](../../baseline/main.tf) passes `name_prefix`, `environment` and the same `patch_tag_value` used by compute. The first two are required. Direct callers can override these [module defaults](variables.tf).

| Input | Default | Effect |
| --- | --- | --- |
| `patching_enabled` | `true` | Enables scheduled execution. Setting it to false keeps the window, target, task and role and leaves running commands alone. |
| `patch_schedule` | `cron(0 3 ? * SUN *)` | Sunday at 03:00 in the configured time zone. |
| `schedule_timezone` | `America/New_York` | Local time for the schedule. |
| `patch_tag_key` | `PatchGroup` | Tag key used to select instances. |
| `patch_tag_value` | `weekly-linux` | Exact value required on that key. |

**Review every matching instance in the account and Region.** The target uses only this tag pair. It can include nodes outside the workload VPC, other operating systems and quarantined instances. Keep containment in place if a quarantined node cannot reach a package repository.

## What runs

The [maintenance window](main.tf) is named `<name_prefix>-weekly-patching`. It lasts three hours and stops scheduling new tasks one hour before closing. Only registered targets are allowed.

- The priority 1 task runs `AWS-RunPatchBaseline` with `Operation = Install` and `RebootOption = RebootIfNeeded`. Plan for interruptions. The module performs no application draining or health checks.
- `max_concurrency` and `max_errors` are both `1` for this task. Check which nodes actually ran. The 3,600-second Run Command timeout covers delivery and startup. It does not limit the full patch operation.
- Patch Manager uses the baseline applicable to each node. This module creates no custom patch baseline, patch group registration or State Manager association. A compliant node can still have packages listed by `apt list --upgradable`.

## Service IAM

[`<name_prefix>-patch-mw-role`](iam.tf) trusts `ssm.amazonaws.com` and uses the AWS-managed `AmazonSSMMaintenanceWindowRole` policy. Its tags are `Name=<name_prefix>-PatchMaintenanceWindowRole`, `Environment=<environment>` and `Terraform=true`. The task references the role ARN without explicitly waiting for the policy attachment.

Each node also needs an appropriate [instance profile](../compute/README.md#ec2-iam-and-instance-profile), an online SSM Agent and access to package repositories. An endpoint-only network needs a reachable internal mirror for Ubuntu packages.

## Verify a patch run

Start with [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight) and [EC2 registration](../../docs/validation-checklist.md#ec2-patching-and-private-access). [`validate-ssm.sh`](../../scripts/validation/validate-ssm.sh) reports window and baseline inventory but only warns if no matching window exists.

1. Confirm the exact window, enabled state, schedule, tag target and task. Check the task's registered target ID, service role and invocation parameters.
2. Match the selected window execution to its tasks, per-node invocations and linked Run Command results. Include every expected node.
3. Set `WINDOW_ID` and `INSTANCE_ID` to the reviewed IDs in the verified workload shell. Repeat the patch-state query for each instance.

```bash
aws ssm describe-maintenance-window-executions \
  --window-id "${WINDOW_ID:?Set the reviewed window ID}" \
  --query 'WindowExecutions[].[WindowExecutionId,Status,StartTime,EndTime]' \
  --output table

aws ssm describe-instance-patch-states \
  --instance-ids "${INSTANCE_ID:?Set the reviewed instance ID}" \
  --query 'InstancePatchStates[].[InstanceId,BaselineId,Operation,OperationEndTime,MissingCount,FailedCount,InstalledPendingRebootCount]' \
  --output table
```

Require a matching `Install` operation, timestamp and baseline ID. An empty result means evidence is missing. Review missing patches, failures and pending reboots, then confirm application health.
