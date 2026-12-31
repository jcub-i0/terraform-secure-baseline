# Security Automation

Three Lambda functions handle EC2 isolation, approved rollback and IP enrichment. [EventBridge](main.tf) routes events as follows. Function names start with `<name_prefix>-`.

| Function | Event | Placement | Reserved concurrency |
| --- | --- | --- | --- |
| `ec2-isolation` | New, active HIGH or CRITICAL GuardDuty EC2 finding imported through Security Hub | Private subnets | 5 |
| `ec2-rollback` | `custom.rollback` on `<name_prefix>-secops-bus` | Private subnets | 1 |
| `ip-enrichment` | Any new HIGH or CRITICAL Security Hub finding | Outside the VPC for HTTPS access to AbuseIPDB | 2 |

Both finding rules use the default bus. [Monitoring](../monitoring/README.md#eventbridge-to-secops) also sends the broader rule's findings directly to SNS. A notification can arrive even when neither enrichment nor isolation completes.

## EC2 isolation

The [handler](lambda/ec2_isolation.py) rechecks the regional GuardDuty product ARN, `NEW` workflow, `ACTIVE` record and `AwsEc2Instance` resource. [Baseline](../../baseline/variables.tf) defaults `ec2_auto_isolation_severities` to **CRITICAL only**. HIGH can reach Lambda but requires explicit inclusion to trigger isolation.

1. The instance must be running or stopped with `IsolationAllowed=true`. The handler skips instances marked isolated or already attached solely to `quarantine_sg_id`. It deduplicates IDs within one invocation.
2. It requests a tagged snapshot of each attached EBS volume. A failed request stops that isolation attempt. Earlier requests remain. Verify completion separately.
3. It replaces the instance's groups with the quarantine group, writes `Isolated=true`, `OriginalSecurityGroups` and incident tags, then notifies SecOps.

**Group replacement and tagging are separate calls.** Check both after a failure. An instance can be quarantined without the metadata needed for rollback. [Compute](../compute/README.md#isolation-and-recovery) preserves in-place group and incident tag changes. It still manages `IsolationAllowed`. The `isolation_allowed` input defaults to false in baseline and true in the three workload roots.

## Approved rollback

Verify the approval, ticket, reason, operator and target independently. The [SecOps bus policy](main.tf) restricts `custom.rollback` publication to the account's Identity Center `SecOps-Operator-<environment>` role and explicitly denies other principals. The rule matches the event source. Review direct Lambda invocation permissions separately.

The [handler](lambda/ec2_rollback.py) requires four nonblank strings in `detail`. Supply the target `instance_id` and three release tag values (`approved_by`, `ticket_id` and `reason`). Each tag value can contain up to 256 characters. The handler checks these requirements before contacting EC2.

With `Isolated` exactly `"true"` and `OriginalSecurityGroups` present, the handler describes and restores the recorded groups, writes release tags and notifies SecOps. It sets `IsolationAllowed=true` and leaves snapshots and prior incident metadata in place. Verify group membership, release tags, intended opt-in and notification separately. A retry can skip an instance already tagged `Isolated=false`.

## IP enrichment

The [handler](lambda/ip_enrichment.py) processes findings in event order. Within each finding it prefers explicit `Network` source and destination addresses, then `ProductFields`, then other eligible fields. It skips addresses already enriched for that finding. Duplicates use no extra capacity. Once the extraction limit is full, later findings can still be associated with retained addresses.

The handler filters the retained candidates for public IPs and queries AbuseIPDB in sorted order. Each query sends the address, age filter and API credential. Review external disclosure and access to findings, logs and notification content.

| [Baseline input](../../baseline/variables.tf) | Default | Effect |
| --- | --- | --- |
| `ip_enrich_max_ips_extracted` | `"200"` | Maximum unique IP candidates retained across the entire event before public-IP filtering. |
| `ip_enrich_max_ips_per_event` | `"25"` | Limit sequential lookups. Each request has a ten-second timeout within the 60-second invocation. |
| `ip_enrich_abuseipdb_max_age` | `"90"` | Report lookback in days. |
| `ip_enrichment_write_to_securityhub` | `true` | Attempt finding notes for valid identifiers after the SNS summary. |

The sensitive `abuseipdb_api_key` is stored as `ABUSEIPDB_API_KEY` in Secrets Manager using `secrets_manager_cmk_arn`. Terraform writes `secret_string`, so protect state and saved plans. Warm Lambda environments cache the key without an expiry timer.

## Execution IAM

[Each function](iam.tf) has its own role, logging and X-Ray permissions, access to `secops_topic_arn`, the logs key and its failure queue. The two VPC functions also have network interface permissions.

- EC2 modification permissions cover instance ARNs in the workload account and Region. The handler enforces isolation eligibility. Isolation limits tag keys and can create snapshots. Rollback can describe groups and write instance tags.
- Enrichment can read the threat intelligence secret, use its key and call `securityhub:BatchUpdateFindings` on the account's default hub. Disabling writeback leaves the IAM grant in place.

### EventBridge to SecOps bus role

`<name_prefix>-EventBridgePutEventsToSecopsBus` trusts `events.amazonaws.com` and permits `events:PutEvents` on the local bus. No target references this role. The [Identity Center operator policy](../../bootstrap/control_plane/identity_center/main.tf) and bus policy govern rollback publication.

## Deployment and outputs

[Baseline](../../baseline/main.tf) supplies all [inputs](variables.tf), including `cloud_name`, `name_prefix`, `environment`, `account_id` and `primary_region`. All three functions run Python 3.12 with 256 MiB, a 60-second timeout and active tracing. `lambda_cmk_arn` protects environment variables. `logs_cmk_arn` protects queues and log groups with `cloudwatch_retention_days` controlling log retention.

Isolation and rollback use `vpc_id` and `serverless_private_subnet_ids`. [Security policy](../networking/security_policy/README.md#foundation-traffic) connects both groups to interface endpoints. The automation module's required `interface_endpoints_sg_id` is unused locally.

Terraform packages each handler during planning. [Terraform Apply](../../.github/workflows/terraform-apply.yml) verifies the saved plan's checksum manifest and restores the same ZIPs. Keep generated archives out of version control.

**Upgrading older state?** Automation IAM resources now belong to `module.baseline.module.automation`. If state still lists them under `module.baseline.module.iam`, check for unintended replacements. There are no automatic state moves for these resources.

| [Output group](outputs.tf) | Names |
| --- | --- |
| Routing | `secops_event_bus_name`, `secops_event_bus_arn`, `securityhub_high_critical_rule_name`, `securityhub_high_critical_rule_arn` |
| EC2 | `lambda_ec2_isolation_sg_id`, `lambda_ec2_rollback_sg_id` |
| Enrichment | `threat_intel_api_keys_arn`, `lambda_ip_enrichment_log_group_arn` |
| Failure queues | `lambda_ec2_isolation_dlq_arn`, `lambda_ec2_rollback_dlq_arn`, `lambda_ip_enrichment_dlq_arn` |

## Failure handling

Each function shares one encrypted 14-day dead-letter queue (DLQ) with its EventBridge target. EventBridge retries delivery up to three times. Lambda retries asynchronous function errors up to twice. Both use a one-hour event age limit. Any visible message in a five-minute period alerts SecOps. There is no automatic replay.

For deployment failures, check IAM attachment timing. Function creation and asynchronous destination setup do not explicitly wait for execution policies to attach.

**Handled errors can leave the queue empty.** Isolation returns an error count, some rollback failures return early and enrichment can log a failed lookup, publish or writeback without raising. Inspect [delivery and queue evidence](../../docs/validation-checklist.md#notifications-and-queues) and the actual resource state before considering a retry. Use the [approved live procedures](../../docs/validation-checklist.md#ec2-isolation-rollback-and-ip-enrichment) for end-to-end verification.
