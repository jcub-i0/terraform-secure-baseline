# AWS Organizations

This [management-account root](main.tf) owns the Organization in `ALL` features mode, four organizational units (OUs) and the prerequisites for [central security services](../../security_operations/security_services/README.md). The [backend](backend.tf) uses `bootstrap/organizations.tfstate` in the control-plane bucket.

## Organization structure

Terraform creates the OUs. Account creation, invitations and moves belong to the account owner. [Control-plane validation](../README.md#validation) checks the expected placement.

| OU path from the root | Accounts |
| --- | --- |
| `Workloads / NonProd` | `dev`, `staging` |
| `Workloads / Prod` | `prod` |
| `Security` | `security-operations` |

Before adopting an existing organization, reconcile ownership of the Organization, OUs, trusted access, administrator registrations, service-linked role and resource policy. Only the Organization has `prevent_destroy = true`. Review in-place changes as well as deletions.

## Delegation settings

[`security_operations_account_name`](variables.tf) defaults to `"security-operations"`. Verify exactly one matching active account and its ID. The lookup matches names without filtering status. The uniqueness `check` runs only for Security Hub delegation and reports a warning on failure.

All three switches default to `false`. The [example file](terraform.tfvars.example) is empty. For the established central deployment, preserve all three as `true` in local inputs and in `control-plane-plan`.

| Terraform input | GitHub Environment variable | Effect when enabled |
| --- | --- | --- |
| `enable_securityhub_delegated_administrator` | `ENABLE_SECURITYHUB_DELEGATED_ADMINISTRATOR` | Security Hub trusted access and delegated administrator |
| `enable_guardduty_delegated_administrator` | `ENABLE_GUARDDUTY_DELEGATED_ADMINISTRATOR` | GuardDuty trusted access and delegated administrator |
| `enable_securityhub_v2_organization_management` | `ENABLE_SECURITYHUB_V2_ORGANIZATION_MANAGEMENT` | `SECURITYHUB_POLICY`, V2 service-linked role and Organizations resource policy |

The [`control-plane-organizations` Plan target](../../../.github/workflows/terraform-plan.yml) requires each value to be exactly `true` or `false` before authentication. It uses the default account name. GuardDuty Malware Protection trusted access remains enabled independently of these switches.

## Review the plan

- [Verify the management account](../../README.md#before-you-start). This root has no expected-account guard. Use the intended service Region for regional administrator registrations.
- Review the full `enabled_policy_types` list. Terraform sets it to `["SECURITYHUB_POLICY"]` or `[]`. Check for unintended changes to other policy types. Dedicated resources manage trusted access separately.
- The V2 resource policy replaces the whole document. It grants organization reads and delegates policy management across organization roots, OUs, accounts and Security Hub policies. The actual workload attachment belongs to security operations. Check for lost delegation statements and changes beyond `Workloads`.

Compare the [outputs](outputs.tf) with the intended `organization_id`, `organization_root_id`, `organizational_unit_ids` and `security_operations_account_id`. Check `central_security_features_enabled` and `delegated_administrator_account_ids` against live registrations before [continuing rollout](../../security_operations/README.md).
