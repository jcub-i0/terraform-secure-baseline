# Backup Module

Creates an encrypted AWS Backup vault and service role for each workload. Two switches control the [scheduled resources](main.tf).

- `backup_enabled` creates the backup plan and tag-based selection.
- `restore_testing_enabled` creates a separate plan and selection for temporary RDS restores. [Baseline](../../baseline/variables.tf) requires Backup to be enabled first.

Disabling both leaves the vault and IAM role in place. [RDS native backups](../database/README.md) continue independently.

## Profile defaults

[Baseline](../../baseline/locals.tf) resolves the following defaults before calling the module. An explicit boolean overrides the corresponding profile default.

| Profile | Scheduled Backup | Retention when enabled | RDS Restore Testing | Vault `force_destroy` |
| --- | --- | --- | --- | --- |
| `production` | On | 30 days | On when Backup is enabled | `false`, including retirement |
| `development`, `minimal` | Off | 7 days | Off | `true` |

Backups default to 05:00 UTC daily (`cron(0 5 * * ? *)`). The `daily-backups` rule writes to `<name_prefix>-backup-vault`. The selection matches the string `"true"` on `backup_tag_key` (default `Backup`). Baseline tags [EC2](../compute/README.md) and RDS accordingly. Check other resources sharing that tag in the account and Region.

The workload roots expose both switches and `restore_testing_schedule`. Only direct baseline callers can override `backup_schedule` and `delete_backups_after_days`, and only with Backup enabled.

To enable daily backups and weekly restore tests on a development foundation, set both inputs.

```hcl
backup_enabled          = true
restore_testing_enabled = true
```

## RDS Restore Testing

The default schedule is Sunday at 08:00 UTC (`cron(0 8 ? * SUN *)`). AWS Backup selects the latest eligible `SNAPSHOT` from this vault using `LATEST_WITHIN_WINDOW`. The selection targets the exact source RDS ARN.

The temporary instance uses the source DB subnet group and only the dedicated restore-test security group. It is private and Single-AZ even when the source is Multi-AZ. AWS Backup manages cleanup. [SQL validation](../restore_validation/README.md) is a separate opt-in that checks isolation and three synthetic records.

## Module interface

Direct callers supply all [inputs](variables.tf) except `backup_tag_key`. Follow the [baseline call](../../baseline/main.tf) for disabled settings.

| Inputs | What to supply |
| --- | --- |
| `name_prefix`, `environment`, `backup_vault_cmk_arn`, `force_destroy` | Workload identity, vault key ARN and permission for Terraform to empty the vault during destruction. |
| `backup_enabled`, `backup_schedule`, `delete_backups_after_days` | Resolved flag, schedule and retention. Baseline passes null schedule and retention when disabled. |
| `restore_testing_enabled`, `restore_testing_schedule` | Resolved flag and six-field AWS cron expression, or null schedule when disabled. |
| `restore_testing_start_window_hours`, `restore_testing_selection_window_days`, `restore_testing_validation_window_hours` | Baseline allows two hours to start, selects from two days of recovery points and allows one hour for validation. Disabled windows are null. |
| `restore_testing_rds_arn`, `restore_testing_db_subnet_group_name`, `restore_testing_vpc_security_group_ids` | Source ARN, subnet group and dedicated restore group ID list. Baseline passes an empty list when disabled. |

[Outputs](outputs.tf) include `backup_vault_name` and `backup_vault_configuration`. `backup_plan_id` is null without scheduled backups. `restore_testing_plan` and `restore_testing_selection` are null without Restore Testing. The [workload outputs](../../baseline/outputs.tf) combine both restore objects under `restore_testing`.

## Service IAM

[`<name_prefix>-backup-role`](iam.tf) trusts `backup.amazonaws.com`. Both `AWSBackupServiceRolePolicyForBackup` and `AWSBackupServiceRolePolicyForRestores` stay attached when scheduling is disabled. Both selections reference the role ARN without explicitly waiting for the policy attachments.

## Verify recovery

[Routine validation](../../docs/validation-checklist.md#check-the-deployed-backup-configuration) fails if a resource's latest backup job failed, aborted or expired, or if the latest restore failed or aborted. Missing recovery points or restore jobs, failed SQL checks and failed cleanup can produce warnings without failing validation.

For [strict recovery qualification](../restore_validation/README.md#strict-recovery-qualification-opt-in), run the read-only check after [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight).

```bash
REQUIRE_RESTORE_QUALIFICATION=true ./scripts/validation/validate-backup.sh "$ENVIRONMENT"
```

The latest restore must have verifiable identity, completed execution, successful SQL validation and successful deletion. This module provides no cross-account copies, cross-Region copies or Vault Lock.

## Production retirement

**Preserve required recovery points first.** Approved [durable cleanup](../../docs/production-retirement.md#decide-what-to-retain) deletes every recovery point in the listed vault. RDS final snapshots and native automated backups are outside that cleanup.

[Apply](../../.github/workflows/terraform-apply.yml) and [Destroy](../../.github/workflows/terraform-destroy.yml) share the `BACKUP_ENABLED` and `RESTORE_TESTING_ENABLED` overrides from `<env>-plan`. Keep the [deployed inputs](../../docs/production-retirement.md#1-verify-the-configuration-used-for-the-deployment) unchanged and match the `restore_validation_enabled` dispatch setting in both workflows. Production preflight requires a no-change plan before durable cleanup.
