# Security Control Tamper Detection

Sends selected CloudTrail API events from the **default EventBridge bus** to the workload SecOps SNS topic. The rule alerts operators. It neither blocks calls nor rolls back changes.

## What triggers an alert

The [event pattern](main.tf) matches `AWS API Call via CloudTrail` with a listed `detail.eventSource` and a name from one shared `detail.eventName` list. It accepts successful and failed calls, including planned maintenance. The table groups the names by service for reference.

| Service | API names |
| --- | --- |
| CloudTrail | `StopLogging`, `DeleteTrail`, `UpdateTrail`, `PutEventSelectors`, `PutInsightSelectors` |
| GuardDuty | `DeleteDetector`, `UpdateDetector`, `DisassociateFromMasterAccount`, `DisassociateMembers` |
| Security Hub | `DisableSecurityHub`, `DeleteMembers`, `DisassociateFromMasterAccount` |
| KMS | `ScheduleKeyDeletion`, `DisableKey`, `PutKeyPolicy`, `UpdateKeyDescription` |
| AWS Config | `StopConfigurationRecorder`, `DeleteConfigurationRecorder`, `PutConfigurationRecorder`, `DeleteDeliveryChannel`, `PutDeliveryChannel`, `DeleteConfigRule`, `PutConfigRule`, `DeleteRemediationConfiguration`, `PutRemediationConfigurations` |

The notification includes the service, action, time, account, Region, actor ARN, source IP and MFA context where available. Check the original CloudTrail event for the outcome, affected resource and session details before deciding whether the activity was authorized.

## Routing and verification

[Security](../main.tf) supplies all five [inputs](variables.tf). `name_prefix` sets the rule name `<name_prefix>-tamper-detection` and `environment` supplies the tag. `cloud_name` is required but unused.

- The `TamperAlertsToSNS` target publishes to `secops_topic_arn` with up to three retries and a one-hour event age limit. Failed deliveries go to `sec_notifs_eventbridge_dlq_arn`, shared with other [security notifications](../../monitoring/README.md).
- [Outputs](outputs.tf) expose `tamper_detection_rule_name` and `tamper_detection_rule_arn` through the parent. Monitoring uses the rule ARN in its delivery policies.
- Follow the [notification checks](../../../docs/validation-checklist.md#notifications-and-queues). Compare the live rule pattern, target, permissions, retries and queue. Confirm the SNS subscription and match an approved event to the alert. An empty queue alone cannot establish receipt.
