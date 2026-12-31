# Verify IP enrichment

Complete the [shared preflight](README.md#shared-preflight) with `WORKFLOW="ip-enrichment"`. **Approve external disclosure before using public addresses.** Even with synthetic finding IDs, the function can send addresses to AbuseIPDB and publish results to SecOps. Real finding notes require separate approval.

## Check the route and configuration

The [default-bus rule](../../modules/automation/main.tf) matches `aws.securityhub` events of type `Security Hub Findings - Imported` with `NEW` workflow and `HIGH` or `CRITICAL` severity. It accepts products beyond GuardDuty and has no `ACTIVE` filter. Check `targets.json` for both `IpEnrichmentLambda` and the independent `sec-hub-to-secops-sns` alert.

The [handler](../../modules/automation/lambda/ip_enrichment.py) reads `detail.findings` directly. A direct invocation bypasses the rule's filters. To verify the full route, correlate an approved imported finding with the rule, Lambda logs, enrichment report and any updated note.

- Inspect the deployed extraction limit, lookup limit, lookback, cloud name and `WRITE_TO_SECURITYHUB` in `function.json`. See [defaults and execution permissions](../../modules/automation/README.md#ip-enrichment).
- Confirm the execution role can read the Secrets Manager secret named by `THREAT_INTEL_SECRET_ARN`, use its key and publish to SNS. Never retrieve the AbuseIPDB key into evidence. Warm functions can reuse a cached key.
- Review findings in event order. Within each finding, check explicit `Network` source and destination addresses first, then `ProductFields`, then other eligible fields. Skip IP strings already listed in that finding's `EnrichedIPs:` line from `<cloud_name>/ip-enrichment`.
- Compare the logged `Unique IPs extracted` count with `MAX_IPS_EXTRACTED`. The cap applies to unique candidates across the event, including private addresses. The function logs one warning only if it discards additional candidates. It still records later finding IDs for retained addresses.
- Check AbuseIPDB lookups separately. The function filters the retained addresses for public IPs, sorts them and attempts at most `MAX_IPS_PER_EVENT` lookups.

## Choose one case

Start with the private-address example below. For another case, edit the indicated fields before generating the event. Use only approved public indicators. Start a new preflight for each case.

| Input | Expected observation |
| --- | --- |
| Private IPv4 addresses as shown, or omit both `Network` and `ProductFields` | Zero results, no enrichment report or note |
| CRITICAL with a public `Network.SourceIpV4` and a different public IPv4 in `ProductFields` | Check both addresses in the report |
| HIGH with `Network.SourceIpV6` and a different public IPv6 in `ProductFields` | Check both IPv6 addresses |
| Several distinct public addresses in `ProductFields` only | One result per successful lookup within the configured limits |
| Same public IP in `Network` and `ProductFields` | One lookup for that address |
| Public IP with an invalid finding ID | Enrichment can succeed while writeback skips the invalid pair |
| Empty `detail.findings` array | Handler `statusCode=400` before secret access, no enrichment |

## Select the finding

Use synthetic identifiers by default. They prevent these examples from updating a finding without changing the deployed function's permissions.

```bash
[[ "$WORKFLOW" == ip-enrichment ]]
TEST_FINDING_ID="manual-enrichment-$(date -u +%Y%m%dT%H%M%SZ)-$$"
TEST_PRODUCT_ARN="synthetic-product"
ALLOW_TEST_FINDING_WRITEBACK=false
```

### Optional real finding

**For synthetic cases, [prepare the event](#prepare-the-event) next.** The function attempts to replace the note on every valid pair in the event with the same summary, truncated to 1,024 characters. Use one dedicated test finding. Preserve the original note and agree on its disposition before invocation.

For an approved change, supply the real pair and compare it with the independent approval. The calling profile needs `securityhub:GetFindings`. The function uses `securityhub:BatchUpdateFindings`.

```bash
TEST_FINDING_ID="<TEST-FINDING-ARN>"
TEST_PRODUCT_ARN="<MATCHING-PRODUCT-ARN>"
APPROVED_TEST_FINDING_ID="<FINDING-ARN-FROM-APPROVAL>"
APPROVED_TEST_PRODUCT_ARN="<PRODUCT-ARN-FROM-APPROVAL>"
ALLOW_TEST_FINDING_WRITEBACK=true

inspect_test_finding() (
  set -euo pipefail
  [[ "$TEST_FINDING_ID" == "$APPROVED_TEST_FINDING_ID" && "$TEST_PRODUCT_ARN" == "$APPROVED_TEST_PRODUCT_ARN" ]]
  filters=$(jq -n --arg id "$TEST_FINDING_ID" --arg product "$TEST_PRODUCT_ARN" '
    {Id:[{Value:$id,Comparison:"EQUALS"}],ProductArn:[{Value:$product,Comparison:"EQUALS"}]}')
  aws securityhub get-findings "${AWS_ARGS[@]}" --filters "$filters" |
    jq -e --arg id "$TEST_FINDING_ID" --arg product "$TEST_PRODUCT_ARN" --arg account "$EXPECTED_ACCOUNT_ID" '
      .Findings | select(length == 1) | .[0] |
      select(.Id == $id and .ProductArn == $product and .AwsAccountId == $account) |
      {Id,ProductArn,AwsAccountId,UpdatedAt,Note}'
)
```

## Prepare the event

Review the generated payload, especially the addresses and identifiers. The example supplies its own fields. It does not import the existing finding's note or verify its origin.

```bash
jq -n --arg id "$TEST_FINDING_ID" --arg product "$TEST_PRODUCT_ARN" \
  --arg account "$EXPECTED_ACCOUNT_ID" --arg region "$AWS_REGION" '
  {source:"aws.securityhub","detail-type":"Security Hub Findings - Imported",
   account:$account,region:$region,detail:{findings:[{
     Id:$id,ProductArn:$product,Title:"Approved IP enrichment check",
     AwsAccountId:$account,Region:$region,Severity:{Label:"HIGH"},Workflow:{Status:"NEW"},
     Network:{SourceIpV4:"10.0.1.15"},ProductFields:{connection:"from 172.16.5.10"}
   }]}}
' > "$EVIDENCE_DIR/event.json"
jq . "$EVIDENCE_DIR/event.json"
```

The following check limits real writeback to the approved pair. The handler expects an ARN-like ID containing `/finding/` and a product ARN containing `:product/`. A plausible ARN alone cannot establish that a finding exists.

```bash
if [[ "$ALLOW_TEST_FINDING_WRITEBACK" == true ]]; then
  jq -e '.Writeback == "true"' "$EVIDENCE_DIR/function.json"
  jq -e --arg id "$APPROVED_TEST_FINDING_ID" --arg product "$APPROVED_TEST_PRODUCT_ARN" '
    .detail.findings | length == 1 and .[0].Id == $id and .[0].ProductArn == $product
  ' "$EVIDENCE_DIR/event.json"
  inspect_test_finding | tee "$EVIDENCE_DIR/finding-before.json"
else
  jq -e 'all(.detail.findings[]; .Id | startswith("manual-enrichment-"))' "$EVIDENCE_DIR/event.json"
fi
```

## Invoke and inspect

Invoke the approved payload once. The empty-array case returns a handler status of `400`. Other cases expect `200` with the outcome above.

```bash
aws lambda invoke "${AWS_ARGS[@]}" --function-name "$FUNCTION_NAME" \
  --invocation-type RequestResponse --cli-read-timeout 120 \
  --payload "fileb://$EVIDENCE_DIR/event.json" "$EVIDENCE_DIR/response.json" \
  > "$EVIDENCE_DIR/invocation.json"
jq -e 'select(.StatusCode == 200 and (has("FunctionError") | not))' "$EVIDENCE_DIR/invocation.json"
if [[ "$ALLOW_TEST_FINDING_WRITEBACK" == true ]]; then
  inspect_test_finding | tee "$EVIDENCE_DIR/finding-after.json"
fi
expected=$(jq 'if .detail.findings == [] then 400 else 200 end' "$EVIDENCE_DIR/event.json")
jq -e --argjson expected "$expected" '
  {statusCode,body:(.body | fromjson)} | select(.statusCode == $expected)
' "$EVIDENCE_DIR/response.json"
```

[Collect logs and subscriber evidence](README.md#collect-evidence-after-the-action). Record each outcome separately.

| Outcome | What to verify |
| --- | --- |
| Lookup | A nonempty finding requires a usable API key before filtering. A handled `500` indicates a missing or unavailable key. For zero or partial results, check filtering, limits, provider errors and timeouts. A zero count fails a positive lookup case. |
| Notification | Match the `IP Threat Intel Report` to the selected IPs and finding. With writeback enabled and synthetic IDs, the response can report invalid identifiers and omit `resultCount` after publishing. |
| Writeback | Compare `Note.UpdatedBy`, `Note.UpdatedAt` and `Note.Text` on the exact pair with the saved original, observation window and enriched IPs. Verify an unchanged note for a no-write case. A handler `200` or log message alone cannot confirm the update. |

The function attempts publication before writeback. A failed notification can still leave an updated note. If the call fails or times out, inspect both outcomes before retrying. Resolve concurrent changes with the finding owner and preserve any newer note.
