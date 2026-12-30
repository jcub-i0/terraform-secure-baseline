# Security Module

Manages workload KMS keys, AWS Config, Inspector, tamper alerts and the SSM setting that disables public document sharing. Three switches determine who manages GuardDuty and Security Hub.

## Service ownership

The dev, staging and prod roots default all three switches to **false** for [central management](../../docs/architecture-overview.md#centralized-security-governance). Direct calls to [baseline](../../baseline/variables.tf) or this module default them to **true**.

| [Input](variables.tf) | Resources managed locally when true |
| --- | --- |
| `manage_guardduty_locally` | Detector with 15-minute finding publication and the features in `guardduty_features`. Terraform ignores subsequent changes to feature status and additional configuration. |
| `manage_securityhub_cspm_locally` | Security Hub CSPM account with default standards enabled, plus explicit AWS Foundational Security Best Practices 1.0.0 and CIS AWS Foundations Benchmark 5.0.0 subscriptions. |
| `manage_securityhub_v2_locally` | Security Hub V2 account enablement, independent of CSPM. |

**Review ownership changes before applying.** Switching a flag off can plan deletion of local resources. Confirm central enrollment and review existing state first. The switches do not transfer ownership or configure the organization.

## Workload controls

[Baseline](../../baseline/locals.tf) enables Config recording and Inspector by default in `development` and `production`. Both default to off in `minimal`. Direct callers of this module provide both flags.

- [Config](config_baseline/README.md) uses `enable_config` for recording, managed rules and automatic S3 remediation. `enable_rules` selects eight optional families, all on except IAM by default. The recorder and delivery channel remain defined when disabled.
- `inspector_enabled` controls the Inspector v2 enabler. The Security Hub Inspector product subscription is always declared. `inspector_resource_types` defaults to `["EC2"]` and must be nonempty when enabled. Baseline adds `ECR` when repositories exist. The input also accepts `LAMBDA`, `LAMBDA_CODE` and `CODE_REPOSITORY`. The baseline leaves Lambda scanning off because its functions use customer-managed keys.
- [Tamper detection](tamper_detection/README.md) sends selected CloudTrail API events to SecOps. The module exports `tamper_detection_rule_name` and `tamper_detection_rule_arn`. [Security Hub insights](../security_dashboard/README.md) belong to a separate module.

## Workload keys

[All seven keys](main.tf) have rotation enabled and a 30-day deletion window. Aliases start with `alias/<name_prefix>/`. The [outputs](outputs.tf) expose every key ARN and four alias ARNs.

| Alias suffix | Key ARN | Alias ARN |
| --- | --- | --- |
| `logs-cmk` | `logs_cmk_arn` | — |
| `ebs-cmk` | `ebs_cmk_arn` | `ebs_cmk_alias_arn` |
| `lambda-cmk` | `lambda_cmk_arn` | — |
| `secrets-cmk` | `secrets_manager_cmk_arn` | `secrets_manager_cmk_alias_arn` |
| `backup-cmk` | `backup_vault_cmk_arn` | `backup_vault_cmk_alias_arn` |
| `ecr-cmk` | `ecr_cmk_arn` | `ecr_cmk_alias_arn` |
| `rds-performance-insights-cmk` | `rds_performance_insights_cmk_arn` | — |

The logs key also serves the centralized bucket and encrypted notification paths. The RDS key protects Performance Insights data. The [database](../database/README.md) configures storage encryption separately. The Backup key exists even when scheduling is disabled, although the [KMS validator](../../scripts/validation/validate-kms.sh) treats it as optional in that case.

**Preserve access before retirement.** No workload key has a production destruction guard. A key pending deletion is unavailable for cryptographic use during the waiting period. Review [retained data and keys](../../docs/production-retirement.md#decide-what-to-retain) before teardown.

## Integration and verification

Follow the [baseline call](../../baseline/main.tf). Match `account_id` and `primary_region` to the provider. Supply `name_prefix`, `environment`, `cloud_name`, `guardduty_features` and the following dependencies.

- [Storage](../storage/README.md) supplies `centralized_logs_bucket_name`. The logs key policy references the existing `AWSServiceRoleForConfig`.
- [Monitoring](../monitoring/README.md) supplies `compliance_topic_arn`, `secops_topic_arn` and `sec_notifs_eventbridge_dlq_arn`. The required `secops_event_bus_name` input is unused. Tamper alerts use the default bus.

Follow the [central and workload checks](../../docs/validation-checklist.md#separate-central-and-workload-checks). Compare effective ownership, service enrollment, scan types and recorder status. Verify [key identity and rotation](../../docs/validation-checklist.md#inspect-delivery-and-encryption) separately from access by each consumer.
