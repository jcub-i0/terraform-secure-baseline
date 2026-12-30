# Database Module

Creates one private RDS PostgreSQL instance named `<name_prefix>-saas-db` with an initial `appdb` database. [Baseline](../../baseline/main.tf) supplies the deployment profile's availability and deletion settings. The module owns the subnet group, security groups, master secret, monitoring role and log groups.

## Database configuration

| [Inputs](variables.tf) | Behavior |
| --- | --- |
| `name_prefix`, `environment`, `vpc_id`, `data_private_subnet_ids_list` | Required naming, tags and placement in private data subnets. Public access is disabled. |
| `rds_instance_class`, `rds_multi_az` | Both required. Baseline defaults to `db.t4g.micro`, enforces Multi-AZ in `production` and defaults to Single-AZ elsewhere. |
| `rds_engine_version`, `db_port` | Default to `"17.10"` and `5432` when omitted or null. |
| `backup_enabled` | Required. Sets the `Backup` tag for [AWS Backup](../backup/README.md). Native RDS automated backups retain 14 days independently. |
| `restore_testing_enabled` | Defaults to false. Creates a dedicated security group for temporary restores when enabled. |

[Storage](main.tf) starts at 50 GiB of encrypted `gp3` and can grow to 200 GiB. The instance leaves the storage key ID unset. The native backup window is 03:00–04:00 UTC and maintenance runs Sundays 05:00–06:00 UTC. RDS copies instance tags to snapshots.

### PostgreSQL version selection

For a new database, `rds_engine_version = "16"` lets RDS select the initial PostgreSQL 16 minor version. Specify a major and minor to request a particular starting version. Automatic minor upgrades remain enabled. Check availability for the Region and instance class.

Keep the [version override](../../docs/quickstart.md#postgresql-version-override) consistent through retirement. Review any change on an existing instance. Moving from PostgreSQL 17 to 16 requires a separate data migration.

### PostgreSQL listener port

All three workload roots use 5432. Direct baseline callers can pass a string such as `db_port = "5433"`. Baseline converts it to a number and uses the actual listener port for security rules, compute and restore validation. Workload outputs expose numeric `rds_port` and string `db_port`.

**Review upgrades with a nondefault port.** Earlier versions applied that override only to consumers. Changing the listener restarts the database. Coordinate downtime and client changes.

## Credentials and monitoring

The master username is `<db_username><environment>`. Direct callers supply `db_username`. Baseline defaults it to `dbadmin`.

[Terraform](secrets.tf) generates an ephemeral 20-character password and writes it to RDS and the `password` field of a Secrets Manager secret encrypted with `secrets_manager_cmk_arn`. Write-only arguments keep the plaintext out of plans and state. The version counter is fixed at 1. Rotation is separate.

Use dedicated restricted logins for applications and [restore validation](../restore_validation/README.md). The [outputs](outputs.tf) expose `rds_master_username` and `rds_master_secret_arn` without the password.

[Enhanced Monitoring](iam.tf) runs every 60 seconds using a role trusted by `monitoring.rds.amazonaws.com` with `AmazonRDSEnhancedMonitoringRole`. Performance Insights uses `rds_performance_insights_cmk_arn`. The [PostgreSQL and upgrade logs](logging.tf) use `logs_cmk_arn` and `cloudwatch_retention_days`. Supply all three key ARNs and the retention period.

## Deletion and recovery

| Baseline setting | Normal production | Production retirement | Development and minimal |
| --- | --- | --- | --- |
| `rds_deletion_protection` | `true` | `false` | `false` |
| `rds_skip_final_snapshot` | `false` | `false` | `true` |
| `rds_delete_automated_backups` | `false` | `false` | `true` |

Direct callers supply all three booleans and set `rds_final_snapshot_identifier` (default `null`) when keeping a final snapshot. Production uses `<name_prefix>-saas-db-final-<random_id>` and stays Multi-AZ during [retirement](../../docs/production-retirement.md#decide-what-to-retain). Verify snapshot completion, retention and continued key access separately.

## Connect and verify

- Use `rds_address` and `rds_port` separately or `rds_endpoint` for `address:port`. `rds_database_name` identifies the initial database.
- [Security policy](../networking/security_policy/README.md) keeps `data_sg_id` separate from `restore_test_db_sg_id`. The latter is `null` when Restore Testing is disabled.
- Compare `rds_configuration` with the [deployed database](../../docs/validation-checklist.md#scoped-read-only-rds-inspection). The backup validator skips engine, version and instance class comparisons. `engine_version_actual` is the last version recorded in state and can lag a minor upgrade.
