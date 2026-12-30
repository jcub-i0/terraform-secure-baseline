# Central security services

This [Terraform root](main.tf) runs in the delegated security-operations account. Its [backend](backend.tf) uses `anchorplane-security-operations-state/bootstrap/security-services.tfstate` in `us-east-1`.

## Before planning

1. [Verify the caller](../../README.md#before-you-start) against the intended 12-digit `account_id`. Set `cloud_name`, `environment = "security-operations"` and `primary_region` (the Security Hub home Region). The provider Region must match.
2. Confirm [Organizations prerequisites](../../control_plane/organizations/README.md) and an enabled, readable GuardDuty detector in the home Region. Terraform reads the detector, Organization and root-level OUs even with all three switches off.
3. [Review the plan](../../README.md#review-a-remote-root). This root always enables Security Hub CSPM and V2 in the administrator account and manages a finding aggregator with no linked Regions (`NO_REGIONS`). CSPM default standards and automatic control enablement are off.

**Resolve Terraform check warnings before proceeding.** The account and detector checks can warn while planning continues.

## Organization settings

The three [switches](variables.tf) default to `false`. The [example](terraform.tfvars.example) enables all three. Turning them off after rollout can remove policies, associations and central configuration for multiple accounts. Keep shared governance in place when retiring a single workload.

| Terraform input | Effect when enabled |
| --- | --- |
| `enable_securityhub_organization_configuration` | Uses `CENTRAL` CSPM configuration with automatic enrollment and default standards off. |
| `enable_guardduty_organization_configuration` | Enrolls `ALL` members and manages the selected protection plans. |
| `enable_securityhub_v2_organization_policy` | Attaches a `SECURITYHUB_POLICY` to the single root-level `Workloads` OU. It enables `primary_region` and lists no disabled Regions. |

### CSPM policies by account

Key `securityhub_cspm_account_policies` by exact Organizations account name. The map defaults to `{}`. Roll out each entry in two steps.

1. Set `create_policy = true` with central configuration enabled. The default `enabled_standards` are `aws_fsbp` and `cis_5_0`. Other choices are `aws_tagging`, `cis_1_2`, `nist_800_53` and `pci_dss`. Review exceptions in `disabled_control_identifiers` (default `[]`).
2. Set `associate_policy = true` to target the account. This requires policy creation, at least one standard and exactly one `ACTIVE` account with that name. Both flags default to `false`.

### GuardDuty protection plans

`guardduty_organization_features` defaults to `ALL` for `S3_DATA_EVENTS`, `EBS_MALWARE_PROTECTION`, `LAMBDA_NETWORK_LOGS` and `RUNTIME_MONITORING`. Runtime Monitoring uses `ALL` for ECS Fargate and EC2 agent management and `NONE` for the EKS add-on.

A custom map replaces the defaults. Use `ALL`, `NEW` or `NONE` for `auto_enable`. Supply `additional_configuration` as an ordered list of `name` and `auto_enable` pairs. Validation checks the runtime settings above and rejects additional enabled features outside the managed configuration.

## Plan and verify

[GitHub Plan](../../../.github/workflows/terraform-plan.yml) reads `CLOUD_NAME`, `ENVIRONMENT`, `PRIMARY_REGION`, `ACCOUNT_ID`, `PLAN_ROLE_GITHUB_ARN` and `TF_STATE_BUCKET_CMK_ARN` from `security-operations-plan`. Set each switch using its uppercase name and provide `SECURITYHUB_CSPM_ACCOUNT_POLICIES` as raw JSON. The workflow uses the default GuardDuty map. Compare any local overrides with the planned configuration.

After an approved change, run [security-operations validation](../README.md#validation). Compare live settings with the [applied outputs](outputs.tf).

| Scope | Outputs |
| --- | --- |
| Account and Region | `security_operations_account_id`, `securityhub_home_region`, `central_security_features_enabled` |
| CSPM | `securityhub_finding_aggregator_arn`, `securityhub_cspm_configuration_policy_ids`, `securityhub_cspm_policy_association_target_ids` |
| GuardDuty | `guardduty_detector_id`, `guardduty_organization_features` |
| V2 policy, when enabled | `securityhub_v2_organization_policy_id` |

Check the OU attachment and effective V2 policy in each workload account when enabled. Validation defaults to `WORKLOADS_OU_NAME=Workloads` and `WORKLOAD_ACCOUNT_NAMES="dev staging prod"`. These settings only select validation targets.
