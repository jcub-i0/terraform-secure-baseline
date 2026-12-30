# Security Hub Insights

Creates six custom Security Hub insights in the workload account and Region. The sole [input](variables.tf), `environment`, labels each insight's name. **It does not filter findings by environment, account or resource tag.** Review the finding's account, Region and resource before triage.

## What each insight shows

All six [insights](main.tf) require `RecordState = ACTIVE`. The first five exclude `RESOLVED` findings and can include `SUPPRESSED` findings. Failed Controls has no workflow status filter.

| Insight | Additional filters | Group by | Output key |
| --- | --- | --- | --- |
| High and Critical Findings | `HIGH` or `CRITICAL` | `SeverityLabel` | `high_critical` |
| Active GuardDuty Findings | Product `GuardDuty` | `SeverityLabel` | `guardduty` |
| Active Inspector Findings | Product `Inspector` | `SeverityLabel` | `inspector` |
| EC2 Findings | Resource type `AwsEc2Instance` | `SeverityLabel` | `ec2_findings` |
| EC2 High and Critical Findings | `AwsEc2Instance` with `HIGH` or `CRITICAL` severity | `ResourceId` | `ec2_high_critical` |
| Failed Controls | Product `Security Hub` with `FAILED` compliance | `GeneratorId` | `failed_controls` |

The views overlap. Use the EC2 resource grouping to identify affected instances and the failed control grouping to investigate recurring checks. Summing insight counts can double-count findings.

## Ownership and verification

[Baseline](../../baseline/main.tf) always calls this module after [security](../security/README.md). Confirm Security Hub is enabled in the target account and Region, including when [centrally managed](../../docs/architecture-overview.md#centralized-security-governance). These views create no subscriptions, alerts or remediation.

The module returns the [`securityhub_insight_arns` map](outputs.tf). Workload roots do not re-export it. After [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight), set `INSIGHT_ARN` to the exact ARN from the reviewed deployment and inspect each view.

```bash
aws securityhub get-insights \
  --insight-arns "${INSIGHT_ARN:?Set the reviewed insight ARN}" --output json
aws securityhub get-insight-results \
  --insight-arn "$INSIGHT_ARN" --output json
```

Compare the ARN, name, filters and grouping with the table. If results are empty, check finding ingestion, product enablement, workflow status and scope before concluding there are no matching findings.
