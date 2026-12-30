# Monitoring Module

Routes workload compliance and security notifications, watches CloudTrail activity and creates operational alarms for foundation-managed ECS services. [Baseline](../../baseline/main.tf) supplies `name_prefix`, `environment` and `account_id`. All topics and queues use `logs_cmk_arn`. Queues retain messages for 14 days.

## Notification paths

Resource names below start with `<name_prefix>-`. The [topic and queue policies](main.tf) allow each subscribed queue to receive messages from its corresponding SNS topic.

| Source | SNS topic | Subscribers |
| --- | --- | --- |
| [AWS Config](../security/config_baseline/README.md) | `compliance-notifications` | `compliance-queue` with the SNS envelope. No consumer dead-letter queue. |
| Security events, automation and alarms | `security-notifications` | `security-notifications-queue` with raw delivery and one email subscription per distinct address in `secops_emails`. Confirm each address. |

The [outputs](outputs.tf) expose `compliance_topic_arn` and `secops_topic_arn`. The SecOps policy includes a general EventBridge publish allowance for the workload account alongside rule-specific grants.

### EventBridge to SecOps

Four routes use the same EventBridge dead-letter queue (DLQ), up to three retries and a one-hour event age limit.

| Event | What to check |
| --- | --- |
| New HIGH or CRITICAL Security Hub finding | [Automation](../automation/README.md) supplies `securityhub_high_critical_rule_name` and `securityhub_high_critical_rule_arn`. Monitoring sends the first finding and first resource details to SNS independently of IP enrichment. |
| Break-glass access | The rule matches an STS `AssumeRole` request for `break_glass_admin_role_arn`. Check CloudTrail for success or denial. |
| [Control tampering](../security/tamper_detection/README.md) | The security module owns the rule and target. Monitoring uses `tamper_detection_rule_arn` for delivery permissions. |
| GuardDuty ECS runtime coverage | Healthy and unhealthy changes for ECS in `account_id`. The rule covers the account's clusters regardless of the foundation's monitoring setting. Inspect `guardduty_ecs_runtime_coverage_notification` for the rule, target and DLQ. |

### Which queue to investigate

- `security-notifications-eventbridge-dlq` receives failed EventBridge deliveries to SNS from those four rules. Its ARN is `sec_notifs_eventbridge_dlq_arn`.
- `security-notifications-dlq` receives messages from the security queue after repeated consumer failures (`maxReceiveCount = 5`). It does not capture email delivery failures.

Both DLQs alert SecOps on any visible message in one five-minute period. Only the EventBridge DLQ also sends recovery notifications. [Lambda failures](../automation/README.md#failure-handling) use separate queues.

**Check the primary queues too.** This module creates no consumers. Unread messages can expire without reaching a DLQ. Receiving messages changes their visibility and requires approval.

## CloudTrail alarms

Four metric filters on `cloudtrail_logs_group_name` notify SecOps when the five-minute sum reaches one. These filters depend on [CloudTrail delivery](../logging/README.md).

| Metric | Match |
| --- | --- |
| `RootActivityCount` | Identity type `Root` |
| `UnauthorizedAPICallCount` | Exact error code `UnauthorizedOperation` or `AccessDenied` |
| `CloudTrailDisabled` | `StopLogging` or `DeleteTrail` |
| `IamPolicyChanges` | IAM `CreatePolicy`, `DeletePolicy`, `PutRolePolicy`, `AttachRolePolicy`, `DetachRolePolicy` or `UpdateAssumeRolePolicy` |

## ECS operational health alarms

Both [service maps](variables.tf) default to empty. [Baseline](../../baseline/locals.tf) populates them from foundation services with an image digest. Applications that own their ECS services manage their own monitoring.

| Input and dimensions | Condition | Output by service |
| --- | --- | --- |
| `ecs_task_deficit_services` with cluster and service names when Container Insights is enabled | Average `DesiredTaskCount` minus average `RunningTaskCount` exceeds zero. | `ecs_task_deficit_alarms` |
| `ecs_ingress_services` with load balancer and target group ARN suffixes for ingress services | Maximum `UnHealthyHostCount` exceeds zero. | `ecs_ingress_unhealthy_target_alarms` |

Each alarm requires three consecutive one-minute breaches and sends both ALARM and OK transitions to SecOps. Missing data counts as nonbreaching. Verify metric publication and target registration separately. AWS manages [target-tracking alarms](../../docs/ecs-runtime-design.md#application-auto-scaling) independently.

## Verify delivery

Follow the [notification checklist](../../docs/validation-checklist.md#notifications-and-queues) and [ECS runtime checks](../../scripts/validation/README.md#ecs-runtime-and-iam-validation). Trace an approved event through the rule, target and subscription. For failures, [inspect the relevant queue](../../docs/validation-checklist.md#investigate-a-dead-letter-queue) and confirm delivery before closing the incident.
