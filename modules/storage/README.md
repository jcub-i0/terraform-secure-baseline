# Centralized Logs Storage

Creates `<name_prefix>-centralized-logs-<random_id>` in the workload account. The bucket receives CloudTrail and VPC Flow Logs, plus AWS Config and Network Firewall flow logs when enabled. [ALB access logs](../application_load_balancer/README.md) use a separate bucket.

## Access and encryption

The [bucket](main.tf) enables all four public access blocks, `BucketOwnerEnforced` ownership, versioning and default SSE-KMS with `logs_cmk_arn` and S3 Bucket Keys.

- **Uploads must explicitly request `aws:kms`.** The policy denies missing or different encryption headers. It checks the algorithm without requiring a specific key ID in the request. Verify the key on delivered objects.
- `DenyDeleteLogs` denies direct deletion of objects and versions for everyone while the policy is attached, including bucket administrators.
- `bucket_admin_principals` lists IAM principal ARNs exempt from the policy and versioning change denies. Baseline requires a nonempty list. The exceptions grant no permissions by themselves.

| Delivery path | Bucket policy or role scope |
| --- | --- |
| [CloudTrail](../logging/README.md) | `CloudTrail/*` with `aws:SourceAccount` matching `account_id`. |
| [AWS Config](../security/config_baseline/README.md) | `Config/*` with `bucket-owner-full-control`. Config can also check the bucket ACL and list the bucket. |
| [VPC Flow Logs](../logging/README.md#delivery-iam) | The Firehose role writes under `vpc-flow-logs/` and `errors/vpc-flow-logs/`. Its IAM permissions cover the bucket. |
| [Network Firewall](../firewall/README.md) | `<cloud_name>/firewall/flow/AWSLogs/<account_id>/*` with owner control, the workload source account and a Logs source ARN in `primary_region`. |

## Retention and deletion

The lifecycle rule applies across the bucket. It moves eligible current objects to Glacier Instant Retrieval after 30 days and Deep Archive after 180 days. Current objects expire after 2,555 days. Noncurrent versions expire 2,555 days **after becoming noncurrent**. Incomplete multipart uploads are aborted after seven days.

**Object Lock and `prevent_destroy` are disabled.** Versioning and the removable bucket policy do not guarantee immutable retention.

| [Baseline setting](../../baseline/locals.tf) | `centralized_logs_force_destroy` | Effect during Terraform destruction |
| --- | --- | --- |
| Normal production | `false` | Terraform cannot automatically empty the bucket. An empty bucket can still be deleted. |
| Development, minimal or approved production retirement | `true` | Terraform can purge objects and versions if permissions allow. The flag cannot override an explicit deny. |

Before [production retirement](../../docs/production-retirement.md#decide-what-to-retain), preserve required evidence and decryption access elsewhere. Stage 1 must apply `force_destroy = true` to state before final Destroy. The ECR and Backup cleanup job leaves logs in place. **Final Destroy can permanently delete them.**

## Integration and verification

[Baseline](../../baseline/main.tf) supplies all nine [inputs](variables.tf), including `environment` for tagging. The [outputs](outputs.tf) are `centralized_logs_bucket_name`, `centralized_logs_bucket_id` and `centralized_logs_bucket_arn`.

Follow the [delivery and encryption checks](../../docs/validation-checklist.md#inspect-delivery-and-encryption). Inspect the live ownership, public access, lifecycle and policy settings. The [retirement guard](../../scripts/deployment/validate-log-bucket-destroy-principal.sh) checks `DenyDeleteLogs` and the Apply role's `ArnNotEquals` exception in `DenyBucketPolicyChanges` on both log buckets when present.
