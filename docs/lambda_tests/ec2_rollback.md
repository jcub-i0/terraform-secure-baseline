# Release an isolated EC2 instance

Rollback restores the instance's recorded security groups. **Verify the release decision, approver, ticket, reason and exact target independently.** The [handler](../../modules/automation/lambda/ec2_rollback.py) trusts the supplied approval details and recorded groups. A submitted event alone cannot establish authorization.

Complete the [shared preflight](README.md#shared-preflight) with `WORKFLOW="ec2-rollback"` and an observer profile. Obtain the original `instance-before.json` from [before quarantine](ec2_isolation.md#check-the-route-and-target). Stop and escalate if it is unavailable or conflicts with live metadata.

## Verify the Operator and route

Use the workload account's [Identity Center assignment](../../bootstrap/control_plane/identity_center/README.md) for `SecOps-Operator-<environment>`. Configure the named profile using the Identity Center Region. Use the workload Region for EventBridge.

The [Operator policy](../../modules/identity_center/main.tf) grants bus discovery and submission. Keep EC2, Lambda, state and log inspection under the observer profile. Verify effective group membership and the actual session ARN.

```bash
[[ "$WORKFLOW" == ec2-rollback && "$BUS_NAME" == "$NAME_PREFIX-secops-bus" ]]
OPERATOR_PROFILE="operator"
aws sso login --profile "$OPERATOR_PROFILE"
aws sts get-caller-identity --profile "$OPERATOR_PROFILE" --region "$AWS_REGION" \
  --output json > "$EVIDENCE_DIR/operator.json"
ROLE_PREFIX="arn:$PARTITION:sts::$EXPECTED_ACCOUNT_ID:assumed-role/AWSReservedSSO_SecOps-Operator-${ENVIRONMENT}_"
jq -e --arg account "$EXPECTED_ACCOUNT_ID" --arg role "$ROLE_PREFIX" \
  'select(.Account == $account and (.Arn | startswith($role)))' "$EVIDENCE_DIR/operator.json"
aws events describe-event-bus "${AWS_ARGS[@]}" --name "$BUS_NAME" > "$EVIDENCE_DIR/bus.json"
BUS_ARN="arn:$PARTITION:events:$AWS_REGION:$EXPECTED_ACCOUNT_ID:event-bus/$BUS_NAME"
jq -e --arg arn "$BUS_ARN" 'select(.Arn == $arn) | .Policy | fromjson' "$EVIDENCE_DIR/bus.json"
```

Check the [bus policy and rule](../../modules/automation/main.tf). The policy explicitly denies `custom.rollback` publication by non-Operators. Retain any separately authorized denial evidence with the caller and bus ARN. Check that the rule targets `Ec2RollbackLambda`.

**The rule matches source alone.** A different detail type can still release an instance. To check this safely, compare the pattern without publishing an event.

```bash
jq -er '.EventPattern' "$EVIDENCE_DIR/rule.json" > "$EVIDENCE_DIR/pattern.json"
jq -n --arg account "$EXPECTED_ACCOUNT_ID" --arg region "$AWS_REGION" \
  --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
  {version:"0",id:"pattern-only",account:$account,region:$region,time:$time,
   source:"custom.rollback","detail-type":"InvalidRollbackType",resources:[],detail:{}}
' > "$EVIDENCE_DIR/pattern-event.json"
aws events test-event-pattern "${AWS_ARGS[@]}" --event-pattern "file://$EVIDENCE_DIR/pattern.json" \
  --event "file://$EVIDENCE_DIR/pattern-event.json" | tee "$EVIDENCE_DIR/pattern-result.json"
jq -e '.Result == true' "$EVIDENCE_DIR/pattern-result.json"
```

Expect `Result=true`. This checks pattern matching only. Investigate a mismatch before continuing.

## Compare the original and quarantined instance

Use the quarantine group verified during isolation. Confirm the original groups still exist in the same VPC and their current rules are approved for release. Never reconstruct the original record from the instance tags.

```bash
INSTANCE_ID="<TARGET-INSTANCE-ID>"
APPROVED_INSTANCE_ID="<INSTANCE-ID-FROM-APPROVAL>"
QUARANTINE="<VERIFIED-QUARANTINE-SG-ID>"
PRE_ISOLATION_RECORD="/path/to/original/instance-before.json"
[[ "$INSTANCE_ID" =~ ^i-([0-9a-f]{8}|[0-9a-f]{17})$ && "$INSTANCE_ID" == "$APPROVED_INSTANCE_ID" ]]
cp "$PRE_ISOLATION_RECORD" "$EVIDENCE_DIR/original.json"
aws ec2 describe-instances "${AWS_ARGS[@]}" --instance-ids "$INSTANCE_ID" \
  > "$EVIDENCE_DIR/instance-before.json"
jq -es --arg id "$INSTANCE_ID" --arg vpc "$VPC_ID" --arg quarantine "$QUARANTINE" '
  map([.Reservations[].Instances[]]) |
  select(length == 2 and all(.[]; length == 1 and .[0].InstanceId == $id and .[0].VpcId == $vpc)) |
  (.[0][0].SecurityGroups | map(.GroupId) | sort) as $original |
  .[1][0] | (.Tags | from_entries) as $tags |
  select(($original | length) > 0 and ($original | index($quarantine)) == null and
         [.SecurityGroups[].GroupId] == [$quarantine] and $tags.Isolated == "true" and
         ($tags.OriginalSecurityGroups | split(",") | sort) == $original) |
  {InstanceId,SecurityGroups,Tags,originalGroups:$original}
' "$EVIDENCE_DIR/original.json" "$EVIDENCE_DIR/instance-before.json"
```

## Submit the approved event once

Enter the approver, ticket ID and release reason from the approval record. Each must be a nonblank string of at most 256 characters. The handler checks these values before looking up the instance. Keep secrets out of events, tags, logs and notifications. Review the exact bus and detail before sending.

```bash
APPROVED_BY=""
TICKET_ID=""
ROLLBACK_REASON=""
jq -n --arg bus "$BUS_NAME" --arg id "$INSTANCE_ID" \
  --arg approver "${APPROVED_BY:?Enter the approver}" --arg ticket "${TICKET_ID:?Enter the ticket}" \
  --arg reason "${ROLLBACK_REASON:?Enter the release reason}" '
  [{Source:"custom.rollback", DetailType:"Ec2Rollback", EventBusName:$bus,
    Detail:({instance_id:$id,approved_by:$approver,ticket_id:$ticket,reason:$reason} | tojson)}]
' > "$EVIDENCE_DIR/entries.json"
jq '.[0] | .Detail |= fromjson' "$EVIDENCE_DIR/entries.json"
```

Choose **one** submission method. For the console, use the same Operator session and verified bus, select **Send events** and copy the displayed source, detail type and decoded `Detail` object. For the CLI, submit the saved entry.

```bash
aws events put-events --profile "$OPERATOR_PROFILE" --region "$AWS_REGION" \
  --entries "file://$EVIDENCE_DIR/entries.json" --output json > "$EVIDENCE_DIR/submission.json"
jq -e 'select(.FailedEntryCount == 0 and (.Entries | length) == 1) |
  .Entries[0] | select(has("ErrorCode") | not) | .EventId | strings | select(length > 0)
' "$EVIDENCE_DIR/submission.json"
```

Record the event ID. Acceptance confirms submission only. For a rejected entry, check the error code, active Operator role and `events:PutEvents` on the exact bus ARN. Inspect the target even if the request times out.

## Verify release

Find the event ID in the [Lambda logs](README.md#collect-evidence-after-the-action). Match the notification by instance, ticket and time. Use the observer to inspect the instance after processing.

```bash
aws ec2 describe-instances "${AWS_ARGS[@]}" --instance-ids "$INSTANCE_ID" \
  > "$EVIDENCE_DIR/instance-after.json"
jq '.Reservations[].Instances[] | {InstanceId,Groups:([.SecurityGroups[].GroupId] | sort),Tags}' \
  "$EVIDENCE_DIR/original.json" "$EVIDENCE_DIR/instance-after.json"
```

| Outcome | Evidence |
| --- | --- |
| Networking | The complete group set matches the independent original. Confirm intended connectivity and application health separately. |
| Release metadata | `Isolated=false`, `IsolationReleased=true`, `ReleaseTime`, `ReleaseApprovedBy`, `ReleaseTicket` and `ReleaseReason` match the approved action. Prior incident tags can remain. |
| Notification | The intended subscriber received `EC2 QUARANTINE RELEASED` for this instance and ticket. |
| Follow-up | Rollback sets `IsolationAllowed=true`. Compare with [Terraform's intended opt-in](../../modules/compute/README.md#isolation-and-recovery) and review a same-input plan. Snapshots remain subject to retention approval. |

**Check each outcome before any retry.** The function restores groups, writes tags, then publishes to SNS. A later failure can leave networking restored. Once `Isolated=false`, another invocation can skip notification. Record partial recovery and escalate outstanding work.

For existing malformed-event checks, a missing `instance_id` logs a missing-field error and `invalid-instance-id` causes a handled lookup failure. Verify no group or tag change and no release notification. These paths can return without a DLQ entry.
