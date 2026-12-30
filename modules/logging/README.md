# Logging Module

Delivers workload CloudTrail events and VPC Flow Logs to CloudWatch Logs and the workload's [centralized S3 bucket](../storage/README.md). The [logging overview](../../docs/architecture-overview.md#centralized-logging) identifies the owners of AWS Config, Network Firewall, ALB and application logs.

## Delivery paths

| Source | CloudWatch Logs | S3 delivery |
| --- | --- | --- |
| `<name_prefix>-CloudTrail` | `/aws/cloudtrail/<name_prefix>` | CloudTrail writes directly under `CloudTrail/`. |
| VPC Flow Logs for `vpc_id` | `/aws/flowlogs/<name_prefix>` | A subscription forwards all events to `<name_prefix>-flowlogs-to-s3` in Amazon Data Firehose. |

[CloudTrail](main.tf) records read and write management events across Regions, includes global service events and enables log file validation. It enables API call rate and error rate Insights. The selector includes no data events.

VPC Flow Logs records accepted and rejected traffic (`ALL`). Firehose uses GZIP compression and buffering hints of 5 MiB or 300 seconds. It partitions objects by year, month, day and hour under `vpc-flow-logs/`. The error prefix starts with `errors/vpc-flow-logs/` and includes the error type.

## Integration

[Baseline](../../baseline/main.tf) supplies all [required inputs](variables.tf).

- `name_prefix` and `environment` control names and tags. `cloud_name` is required but unused. Match `account_id` and `primary_region` to the provider.
- Supply `vpc_id`, `centralized_logs_bucket_id` for CloudTrail and `centralized_logs_bucket_arn` for Firehose. Both bucket references must identify the same destination.
- `logs_cmk_arn` encrypts the log groups, trail, Firehose stream and its S3 deliveries. `cloudwatch_retention_days` applies to both groups. Profile defaults are 90 days for production, 30 for development and 14 for minimal. S3 lifecycle rules are independent.

The [outputs](outputs.tf) expose `cloudtrail_arn`, `cloudtrail_log_group_arn`, `flowlogs_log_group_arn` and `flowlogs_firehose_delivery_stream_arn`. [Monitoring](../monitoring/README.md) uses `cloudtrail_logs_group_name` for metric filters.

## Delivery IAM

Each delivery resource explicitly depends on its [inline role policy](iam.tf). Role names start with `<name_prefix>-`.

| Role suffix | Trusted service | Access |
| --- | --- | --- |
| `cloudtrail-cloudwatch-role` | `cloudtrail.amazonaws.com` | Create streams and write events in the trail group. |
| `VpcFlowLogsRole` | `vpc-flow-logs.amazonaws.com` | Create streams, write events and describe logs for the flow group. |
| `CloudWatchLogsToFirehose` | `logs.amazonaws.com` | Put records and batches on the stream. Generate data keys and decrypt through regional Firehose. |
| `FirehoseFlowLogsRole` | `firehose.amazonaws.com` | List and locate the bucket, write objects, abort multipart uploads and use the logs key. |

Only the subscription role restricts trust by `aws:SourceArn`, covering Logs resources in the supplied account and Region. The Firehose role's object permissions span the bucket, including both delivery prefixes.

**Upgrading older state?** The four roles and inline policies now belong to `module.baseline.module.logging`. If state still lists them under `module.baseline.module.iam`, review the plan for unintended replacements. There are no automatic state moves for these resources.

## Verify delivery

After [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight), run [the logging validator](../../scripts/validation/validate-logging.sh) and review warnings. It can warn on delivery errors or a mismatched trail bucket.

1. [Match the exact trail and VPC](../../docs/validation-checklist.md#inspect-delivery-and-encryption). Check the trail selectors, logging status, recent S3 objects and events in both log groups.
2. Trace flow events through the subscription and Firehose destination. Allow for buffering, then check fresh objects and the error prefix.
3. If delivery stops, inspect the relevant role, bucket policy and [logs key](../security/README.md#workload-keys). Check each destination independently.
