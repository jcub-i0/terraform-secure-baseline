# Lambda operational runbooks

Use these procedures for [approved live checks](../validation-checklist.md#approved-live-checks) in a deployed workload account. Start with the shared preflight below, then follow **one** runbook.

| Workflow | Runbook | Live effects |
| --- | --- | --- |
| `ec2-isolation` | [Verify EC2 isolation](ec2_isolation.md) | Request EBS snapshots, replace security groups, tag the instance and notify SecOps |
| `ec2-rollback` | [Release an isolated instance](ec2_rollback.md) | Publish an approved event, restore security groups, update tags and notify SecOps |
| `ip-enrichment` | [Verify IP enrichment](ip_enrichment.md) | Send selected IP addresses to AbuseIPDB, notify SecOps and optionally replace finding notes |

Direct invocation bypasses Security Hub and EventBridge. It still runs the deployed function with its execution role. For configuration review alone, use the [notification and queue checks](../validation-checklist.md#notifications-and-queues).

## Shared preflight

Use a disposable dev target unless another target has been explicitly approved. Agree on the operator, scope, time window, recovery and evidence retention first. Avoid concurrent changes to the target.

1. Verify the [workload account and initialized foundation backend](../validation-checklist.md#target-and-backend). Obtain the expected account, Region and prefix independently of the active credentials.
2. Use a named profile with the required inspection and state access. Direct invocation also requires explicit `lambda:InvokeFunction` on the selected function. For rollback, use this profile for observation and a separate Operator profile for submission.
3. Start a fresh Bash shell at the repository root for each case. Use AWS CLI v2, Terraform, Git and `jq`. Replace the examples and select the workflow from the table. **Stop on any failed check.** The shell exits on errors.

```bash
set -euo pipefail
umask 077
export AWS_PAGER="" AWS_PROFILE="dev" AWS_REGION="us-east-1"
export AWS_DEFAULT_REGION="$AWS_REGION"
ENVIRONMENT="dev"
EXPECTED_ACCOUNT_ID="<12-DIGIT-WORKLOAD-ACCOUNT-ID>"
NAME_PREFIX="anchorplane-$ENVIRONMENT"
WORKFLOW="<WORKFLOW>"

[[ "$ENVIRONMENT" =~ ^(dev|staging|prod)$ ]]
[[ "$EXPECTED_ACCOUNT_ID" =~ ^[0-9]{12}$ ]]
BUS_NAME="default"
case "$WORKFLOW" in
  ec2-isolation) RULE_NAME="$NAME_PREFIX-securityhub-ec2-high-critical" ;;
  ec2-rollback) RULE_NAME="$NAME_PREFIX-ec2-rollback"; BUS_NAME="$NAME_PREFIX-secops-bus" ;;
  ip-enrichment) RULE_NAME="$NAME_PREFIX-securityhub-high-critical" ;;
  *) exit 1 ;;
esac
FUNCTION_NAME="$NAME_PREFIX-$WORKFLOW"
ROOT="environments/$ENVIRONMENT"
AWS_ARGS=(--profile "$AWS_PROFILE" --region "$AWS_REGION" --output json)
EVIDENCE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/$WORKFLOW.XXXXXX")
printf 'Evidence directory: %s\n' "$EVIDENCE_DIR"
git rev-parse HEAD > "$EVIDENCE_DIR/checkout.txt"
aws sts get-caller-identity "${AWS_ARGS[@]}" > "$EVIDENCE_DIR/caller.json"
jq -e --arg id "$EXPECTED_ACCOUNT_ID" 'select(.Account == $id)' "$EVIDENCE_DIR/caller.json"
PARTITION=$(jq -er '.Arn | split(":")[1]' "$EVIDENCE_DIR/caller.json")
[[ "$(terraform -chdir="$ROOT" output -raw primary_region)" == "$AWS_REGION" ]]
[[ "$(terraform -chdir="$ROOT" output -raw name_prefix)" == "$NAME_PREFIX" ]]
TOPIC_ARN=$(terraform -chdir="$ROOT" output -raw secops_topic_arn)
VPC_ID=""
if [[ "$WORKFLOW" != ip-enrichment ]]; then
  VPC_ID=$(terraform -chdir="$ROOT" output -raw vpc_id)
fi
```

Confirm the displayed caller ARN. The EC2 functions run in the workload VPC. Enrichment runs outside it. Inspect the deployed settings and route without retrieving secret values.

```bash
aws lambda get-function-configuration "${AWS_ARGS[@]}" --function-name "$FUNCTION_NAME" \
  --query '{
    Arn:FunctionArn, Hash:CodeSha256, Revision:RevisionId, State:State, Vpc:VpcConfig.VpcId,
    Topic:Environment.Variables.SNS_TOPIC_ARN, Partition:Environment.Variables.AWS_PARTITION,
    Severities:Environment.Variables.AUTO_ISOLATION_SEVERITIES,
    Quarantine:Environment.Variables.QUARANTINE_SG_ID, Cloud:Environment.Variables.CLOUD_NAME,
    Writeback:Environment.Variables.WRITE_TO_SECURITYHUB, Extract:Environment.Variables.MAX_IPS_EXTRACTED,
    Lookups:Environment.Variables.MAX_IPS_PER_EVENT, Days:Environment.Variables.ABUSEIPDB_MAX_AGE_DAYS
  }' > "$EVIDENCE_DIR/function.json"
FUNCTION_ARN="arn:$PARTITION:lambda:$AWS_REGION:$EXPECTED_ACCOUNT_ID:function:$FUNCTION_NAME"
jq -e --arg arn "$FUNCTION_ARN" --arg topic "$TOPIC_ARN" --arg vpc "$VPC_ID" '
  select(.Arn == $arn and .State == "Active" and .Topic == $topic and (.Vpc // "") == $vpc)
' "$EVIDENCE_DIR/function.json"
aws events describe-rule "${AWS_ARGS[@]}" --event-bus-name "$BUS_NAME" \
  --name "$RULE_NAME" > "$EVIDENCE_DIR/rule.json"
jq -e 'select(.State == "ENABLED") | .EventPattern | fromjson' "$EVIDENCE_DIR/rule.json"
aws events list-targets-by-rule "${AWS_ARGS[@]}" --event-bus-name "$BUS_NAME" \
  --rule "$RULE_NAME" > "$EVIDENCE_DIR/targets.json"
jq -e --arg arn "$FUNCTION_ARN" '.Targets[] | select(.Arn == $arn)' "$EVIDENCE_DIR/targets.json"
```

Compare the code hash with the approved deployment package. The checkout commit alone cannot identify deployed code. Verify the rule pattern in the selected runbook and the target's [retry and failure destination settings](../../modules/automation/README.md#failure-handling). Repeat preflight if the session, deployment or target changes.

## Collect evidence after the action

Use the same observer profile. Capture the relevant interval and correlate the request or event ID with the exact instance or finding. Restrict access to payloads, tags, logs and notifications.

```bash
aws logs tail "/aws/lambda/$FUNCTION_NAME" --profile "$AWS_PROFILE" \
  --region "$AWS_REGION" --since 15m > "$EVIDENCE_DIR/lambda.log"
```

- **Direct invocation.** Check the CLI exit status, Lambda `StatusCode`, any `FunctionError` and the handler response. Synchronous calls cannot verify event delivery, asynchronous retries or the dead-letter queue (DLQ).
- **Event delivery.** Trace the original event through the rule and target to the function logs and resulting state. If invocation is missing, check the rule, target, Lambda resource policy and workflow DLQ. Handled failures can leave the queue empty.
- **Notification.** Confirm receipt with the intended subscriber. The [separate Security Hub alert](../../modules/monitoring/README.md#eventbridge-to-secops) can arrive independently of isolation or enrichment. For missing messages, check subscription confirmation, publish permissions, topic policy and KMS access.

**If the shell exits after submission**, keep the printed evidence directory. Reconfirm the observer identity and inspect live state, logs and pending retries before considering another action. A missing response file leaves the outcome unknown.

Preserve the approval, timestamps, before and after records, outcomes, cleanup and unresolved findings in the [incident exercise record](../assurance/validation-report-template.md#companion-records). Move evidence to approved storage and handle local copies under the agreed retention policy.
