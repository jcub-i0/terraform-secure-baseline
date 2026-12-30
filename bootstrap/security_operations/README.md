# Security operations

Use the delegated administrator account in the `Security` OU. The [management account](../control_plane/organizations/README.md) owns trusted access, delegation and policy prerequisites. Confirm those first. Set `environment = "security-operations"` where required.

| Root | Responsibility |
| --- | --- |
| [State](state/README.md) | Creates the bucket and KMS key in `state_region`. Migrate this root first. |
| [Account](account/README.md) | Configures GitHub access for Plan and evidence collection. |
| [Security services](security_services/README.md) | Manages central Security Hub CSPM, GuardDuty and Security Hub V2 in `primary_region`. |

The [Terraform Plan](../../.github/workflows/terraform-plan.yml) target `security-operations-security-services` and [evidence workflow](../../.github/workflows/export-security-operations-evidence.yml) use the Plan role in `security-operations-plan`. Administrative changes require a [separately reviewed plan](../README.md#review-a-remote-root). Workload Apply and Destroy leave these roots in place.

## Validation

Initialize the applied security-services backend. The [validator](../../scripts/validation/README.md#security-operations-validation) compares the live account and Region with applied outputs. Check the account independently against `EXPECTED_ACCOUNT_ID` before invoking it. Run from the repository root.

```bash
(
  set -euo pipefail
  export AWS_PROFILE="${AWS_PROFILE:?Select the security-operations profile}"
  export AWS_REGION="${AWS_REGION:?Set the Security Hub home Region}"
  export AWS_DEFAULT_REGION="$AWS_REGION"
  : "${EXPECTED_ACCOUNT_ID:?Set the reviewed security account ID}"
  [[ "$EXPECTED_ACCOUNT_ID" =~ ^[0-9]{12}$ ]] || exit 1
  actual="$(aws sts get-caller-identity --profile "$AWS_PROFILE" --query Account --output text)"
  [[ "$actual" == "$EXPECTED_ACCOUNT_ID" ]] || { echo "Unexpected AWS account" >&2; exit 1; }
  ./scripts/validation/validate-security-operations.sh
)
```

The [exporter](../../scripts/validation/export-security-operations.sh) checks `EXPECTED_ACCOUNT_ID` when supplied. Verify state migration and GitHub access separately. Before accepting the rollout, check [workload prerequisites](../../docs/validation-checklist.md#separate-central-and-workload-checks), including AWS Config where required by the selected standards.
