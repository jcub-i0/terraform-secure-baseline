# Verify EC2 isolation

**A synthetic finding can quarantine a real instance.** Complete the [shared preflight](README.md#shared-preflight) with `WORKFLOW="ec2-isolation"`. Confirm an approved recovery operator and [rollback path](ec2_rollback.md) before invoking Lambda. Avoid patch windows and concurrent response work.

## Check the route and target

The [default-bus rule](../../modules/automation/main.tf) selects `aws.securityhub` events of type `Security Hub Findings - Imported` with a regional GuardDuty product ARN, `HIGH` or `CRITICAL` severity, `NEW` workflow, `ACTIVE` record and an `AwsEc2Instance` resource. Check the `Ec2IsolationLambda` target.

The [handler](../../modules/automation/lambda/ec2_isolation.py) checks each finding and applies `AUTO_ISOLATION_SEVERITIES`. **HIGH can isolate** if explicitly enabled. The examples below require the default `CRITICAL` only. Direct calls can supply the product ARN and the handler extracts the instance ID from the resource suffix. Verify the actual account, Region and VPC before proceeding.

```bash
[[ "$WORKFLOW" == ec2-isolation ]]
INSTANCE_ID="<TARGET-INSTANCE-ID>"
APPROVED_INSTANCE_ID="<INSTANCE-ID-FROM-APPROVAL>"
[[ "$INSTANCE_ID" =~ ^i-([0-9a-f]{8}|[0-9a-f]{17})$ && "$INSTANCE_ID" == "$APPROVED_INSTANCE_ID" ]]
QUARANTINE=$(jq -er --arg partition "$PARTITION" '
  select(.Partition == $partition and .Severities == "CRITICAL") | .Quarantine
' "$EVIDENCE_DIR/function.json")
aws ec2 describe-security-groups "${AWS_ARGS[@]}" --group-ids "$QUARANTINE" \
  | jq -e --arg vpc "$VPC_ID" '.SecurityGroups[] | select(.VpcId == $vpc)'
aws ec2 describe-instances "${AWS_ARGS[@]}" --instance-ids "$INSTANCE_ID" \
  > "$EVIDENCE_DIR/instance-before.json"
jq -e --arg id "$INSTANCE_ID" --arg vpc "$VPC_ID" '
  [.Reservations[].Instances[]] | select(length == 1) | .[0] |
  select(.InstanceId == $id and .VpcId == $vpc) |
  {InstanceId,VpcId,SubnetId,State,SecurityGroups,Tags,BlockDeviceMappings}
' "$EVIDENCE_DIR/instance-before.json"
```

Verify the quarantine group's identity and [restricted traffic](../../modules/compute/README.md#isolation-and-recovery). Retain the full **pre-isolation** file independently for rollback. Confirm the expected normal groups, subnet, attached volume IDs and tags. A positive case needs a running or stopped instance with `IsolationAllowed=true` and no active isolation. All three workload roots default the opt-in to true. Check the live tag and leave the authorization policy intact.

## Prepare one direct invocation

The example uses HIGH. For another approved case, change the indicated finding fields before generating the event. Set `EXPECTED_ISOLATED=1` only for the approved quarantine case. Use a fresh preflight for each case and run checks expecting no change before quarantine.

| Finding in `detail.findings[0]` | Expected result with CRITICAL-only isolation |
| --- | --- |
| HIGH as shown, MEDIUM or LOW | No instance evaluation |
| CRITICAL with an Inspector product ARN, missing or archived `RecordState`, or `Workflow.Status` set to `RESOLVED` | No instance evaluation |
| CRITICAL with an `AwsS3Bucket` resource and corresponding bucket ARN | No instance evaluation |
| CRITICAL with the eligible EC2 target | One evaluation and one isolation. **Requires approval to interrupt connectivity.** |

```bash
EXPECTED_ISOLATED=0
INSTANCE_ARN="arn:$PARTITION:ec2:$AWS_REGION:$EXPECTED_ACCOUNT_ID:instance/$INSTANCE_ID"
PRODUCT_ARN="arn:$PARTITION:securityhub:$AWS_REGION::product/aws/guardduty"
FINDING_ID="manual-isolation-$(date -u +%Y%m%dT%H%M%SZ)-$$"
jq -n --arg id "$FINDING_ID" --arg product "$PRODUCT_ARN" --arg arn "$INSTANCE_ARN" \
  --arg account "$EXPECTED_ACCOUNT_ID" --arg region "$AWS_REGION" '
  {source:"aws.securityhub", "detail-type":"Security Hub Findings - Imported",
   account:$account, region:$region, detail:{findings:[{
     Id:$id, ProductArn:$product, Severity:{Label:"HIGH"},
     Workflow:{Status:"NEW"}, RecordState:"ACTIVE",
     Resources:[{Type:"AwsEc2Instance",Id:$arn}]
   }]}}
' > "$EVIDENCE_DIR/event.json"
jq -e --arg arn "$INSTANCE_ARN" '
  select(all(.detail.findings[].Resources[]; .Type != "AwsEc2Instance" or .Id == $arn))
' "$EVIDENCE_DIR/event.json"
```

Review the displayed payload and expected effect against the approval. `EXPECTED_ISOLATED` checks the result **after** invocation. It cannot prevent quarantine. Stop if the configuration, target or recovery arrangements have changed.

```bash
aws lambda invoke "${AWS_ARGS[@]}" --function-name "$FUNCTION_NAME" \
  --invocation-type RequestResponse --cli-read-timeout 120 \
  --payload "fileb://$EVIDENCE_DIR/event.json" "$EVIDENCE_DIR/response.json" \
  > "$EVIDENCE_DIR/invocation.json"
aws ec2 describe-instances "${AWS_ARGS[@]}" --instance-ids "$INSTANCE_ID" \
  > "$EVIDENCE_DIR/instance-after.json"
jq -e 'select(.StatusCode == 200 and (has("FunctionError") | not))' "$EVIDENCE_DIR/invocation.json"
jq -e --argjson expected "$EXPECTED_ISOLATED" '
  select(.findings_received == 1 and .errors == 0 and .instances_skipped == 0 and
         .instances_evaluated == $expected and .instances_isolated == $expected)
' "$EVIDENCE_DIR/response.json"
```

## Verify the result and recover

If the counts differ, inspect `response.json` and the live instance before proceeding. Findings filtered before evaluation leave all instance counts at zero. A missing or false opt-in, ineligible state, `Isolated=true` or sole quarantine group increases `instances_skipped` after evaluation. Duplicate IDs count as one evaluation per invocation.

```bash
jq '.Reservations[].Instances[] | {InstanceId,SecurityGroups,Tags}' \
  "$EVIDENCE_DIR/instance-after.json"
aws ec2 describe-snapshots "${AWS_ARGS[@]}" --owner-ids self \
  --filters "Name=tag:InstanceId,Values=$INSTANCE_ID" "Name=tag:IsolationFinding,Values=$FINDING_ID" \
  --query 'Snapshots[].{ID:SnapshotId,Volume:VolumeId,State:State,Time:StartTime,Tags:Tags}' \
  | tee "$EVIDENCE_DIR/snapshots.json"
```

| Evidence | What to verify |
| --- | --- |
| No isolation expected | No new snapshots, group changes, incident tags or isolation notification. Check logs for the expected gate. |
| Snapshots | Match a request for each attached EBS volume before group replacement. Verify each snapshot reaches `completed` separately. A failed request stops that attempt and can leave earlier snapshots. Check the request logs if the tag search returns nothing. |
| Quarantine | Only the verified quarantine group remains. Check `Isolated=true`, `IsolatedBy=LambdaAutoResponse`, `IsolationTime`, `IsolationFinding` and the exact original group set in `OriginalSecurityGroups`. |
| Delivery | [Collect logs and subscriber evidence](README.md#collect-evidence-after-the-action) for `EC2 automatic isolation triggered`. To establish end-to-end delivery, trace an approved imported finding through the dedicated rule using its actual ID. |

**Group replacement precedes tagging.** Even after a timeout or handler error, inspect live groups and tags. If recovery metadata is missing or inconsistent, withhold the rollback event and escalate with the original record. The handler stores only the first 256 characters of the finding ID in `IsolationFinding`.

Review a same-input plan for preservation of quarantine and any proposed replacement. Use the [approved rollback procedure](ec2_rollback.md) for release. Record any alternative authorized recovery separately. Preserve snapshots by ID until their disposition is approved.
