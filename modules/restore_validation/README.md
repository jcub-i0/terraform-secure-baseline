# RDS Restore Validation

[Restore Testing](../backup/README.md#rds-restore-testing) creates a temporary RDS instance. This optional module verifies its isolation and reads three synthetic PostgreSQL records from the restore. It defaults off in every profile. AWS Backup owns cleanup.

## Enablement prerequisites

1. Enable AWS Backup and Restore Testing. On the **source** database, have a database operator run [`seed_canary.sql`](sql/seed_canary.sql).
2. Create a dedicated, unprivileged PostgreSQL login. For the foundation's `appdb` and a login named `restore_validation_reader`, grant only the required access.

   ```sql
   GRANT CONNECT ON DATABASE appdb TO restore_validation_reader;
   GRANT USAGE ON SCHEMA restore_validation TO restore_validation_reader;
   GRANT SELECT ON restore_validation.canary TO restore_validation_reader;
   ```

3. Store the login in a dedicated Secrets Manager secret encrypted with the foundation's Secrets Manager key. Use a JSON string with `username` and `password` fields. Supply only the exact secret ARN to Terraform. Never use the master credential.
4. Wait for a **new recovery point** containing both the canary and the reader role. Confirm that the secret matches the credential in that snapshot.

## Packaging and deployment

To enable SQL checks, set `RESTORE_VALIDATION_SECRET_ARN` and `RDS_CA_SHA256` in the protected `<env>-plan` GitHub Environment. The hash must be the independently reviewed SHA-256 of the regional RDS CA bundle, in lowercase hexadecimal.

| Workflow | SQL validation setting |
| --- | --- |
| [Terraform Plan](../../.github/workflows/terraform-plan.yml) | Set `RESTORE_VALIDATION_ENABLED=true` in `<env>-plan` for pull requests, pushes to `main` and manual workload plans. An unset variable defaults to `false`. |
| [Terraform Apply](../../.github/workflows/terraform-apply.yml) | Select `restore_validation_enabled=true` on every dispatch that should enable or retain validation. |
| [Terraform Destroy](../../.github/workflows/terraform-destroy.yml) | Match `restore_validation_enabled` to the deployed setting. Preserve the [backup and restore settings](../backup/README.md#production-retirement) through teardown. |

Both dispatch inputs default to `false` independently of the Plan variable. Keep them aligned so the informational plan reflects the intended deployment. When SQL validation is enabled, each planning job verifies the regional CA bundle and stages the Lambda dependencies. Apply also verifies the saved-plan manifest and restores the exact Lambda ZIPs before applying.

For local enabled planning, independently verify the CA bundle first. From the repository root, replace the example path and run the [packaging script](prepare.py).

```bash
python3 modules/restore_validation/prepare.py --rds-ca-bundle /path/to/region-bundle.pem
```

## How it works

1. [EventBridge](main.tf) selects completed RDS restore jobs for the configured account, Region and plan. The [coordinator](lambda/coordinator.py) checks AWS Backup job metadata, including the source ARN and a distinct restored instance ARN.
2. The coordinator verifies an available, encrypted, private Single-AZ PostgreSQL instance in the expected VPC with only the dedicated restore group. It invokes the worker synchronously.
3. The [private worker](lambda/worker.py) checks the RDS hostname and port, retrieves the reader secret and connects over verified TLS. A read-only transaction compares the full table with the [canary records](lambda/canary_contract.json). The check fails if the reader has elevated role flags or can write to the table.
4. The coordinator submits conclusive success or failure to AWS Backup. It leaves terminal results intact and retries transient errors through Lambda.

## Module interface

[Baseline](../../baseline/main.tf) supplies all [required inputs](variables.tf) when enabled.

| Inputs | Purpose |
| --- | --- |
| `name_prefix`, `environment`, `account_id`, `primary_region` | Resource naming, tags and expected workload identity. |
| `restore_testing_plan_arn`, `source_rds_arn` | Identify the authorized plan and source database. |
| `vpc_id`, `worker_subnet_ids`, `restore_test_db_sg_id` | Place the worker in serverless-private subnets. [Security policy](../networking/security_policy/README.md#group-inputs-and-restore-isolation) connects it to the restored database and interface endpoints. |
| `db_name`, `db_port`, `restore_validation_secret_arn`, `secrets_manager_cmk_arn` | Database settings and [restricted credential access](iam.tf). |
| `lambda_cmk_arn`, `logs_cmk_arn`, `cloudwatch_retention_days`, `secops_topic_arn` | Encryption, log retention and alarm delivery. |

Baseline groups the [module outputs](outputs.tf) under [`restore_validation`](../../baseline/outputs.tf), which is null when disabled.

- Functions and network — `coordinator_lambda_arn`, `worker_lambda_arn`, `restore_validation_worker_sg_id`.
- Events and alerts — `event_rule_arn`, `validation_dlq_arn`, `alarm_names`.
- Logs — `restore_validation_coordinator_log_group_name` and `restore_validation_worker_log_group_name`. Baseline drops the `restore_validation_` prefix on these two fields.

## Verification

Run the existing [packaging](tests/test_packaging.py), [deployment](tests/test_deployment.py) and [runtime](tests/test_runtime.py) checks offline from the repository root.

```bash
python3 -m unittest discover -s modules/restore_validation/tests -p 'test_*.py' -v
```

### Strict recovery qualification (opt-in)

After [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight), use the read-only validator to check the **latest** job. It starts no restore and invokes no Lambda.

```bash
REQUIRE_RESTORE_QUALIFICATION=true ./scripts/validation/validate-backup.sh "$ENVIRONMENT"
```

The flag accepts `true` or `false` and defaults to false. Strict mode requires all three features enabled, `Status=COMPLETED`, `ValidationStatus=SUCCESSFUL` and `DeletionStatus=SUCCESSFUL`. The validator rechecks job identity, recovery point, distinct restored ARN, completion time and the exact message `RDS restore isolation and synthetic SQL canary verified`.

Retain the [job and cleanup evidence](../../docs/validation-checklist.md#restore-execution-and-cleanup-record) with the source revision. Strict mode has no maximum evidence age. Check application data and recovery objectives separately.

### Failure monitoring

EventBridge delivery allows three retries and asynchronous coordinator execution allows one, each with a 30-minute event age. Both failure paths use the same encrypted SQS dead-letter queue with 14-day retention.

[Four alarms](alarms.tf) notify the existing SecOps topic about visible queue messages, errors in either function and submitted `FAILED` results. A conclusive SQL failure can leave Lambda error counts at zero. Check missed schedules, timeouts, cleanup and notification delivery separately.
