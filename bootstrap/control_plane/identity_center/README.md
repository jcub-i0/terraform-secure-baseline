# IAM Identity Center assignments

This [control-plane root](main.tf) manages workload Operators, optional workload administrators and the security-operations administrator. Customers manage users, memberships, MFA and additional workforce access. Use the management account and the existing Identity Center instance Region. The [backend](backend.tf) uses `bootstrap/identity-center.tfstate`.

## Inputs

Start with the [example](terraform.tfvars.example). Replace its sample IDs and Regions. For the [`control-plane-identity-center` Plan target](../../../.github/workflows/terraform-plan.yml), store the corresponding variables in `control-plane-plan`. Supply the two objects as raw JSON without shell quotes.

| [Terraform input](variables.tf) | GitHub variable | Value |
| --- | --- | --- |
| `cloud_name` | `CLOUD_NAME` | Workload resource prefix. Local default `"anchorplane"`. |
| `identity_center_workloads` | `IDENTITY_CENTER_WORKLOADS` | Map keyed by workload. Each entry requires a 12-digit `account_id` string and `primary_region`. |
| `identity_center_secops` | `IDENTITY_CENTER_SECOPS` | Object containing the 12-digit security-operations `account_id` string. |
| `enable_account_admin` | `ENABLE_ACCOUNT_ADMIN` | One switch for all configured workloads. |

Terraform accepts a subset of `dev`, `staging` and `prod`. The Plan workflow requires all three with nonempty Regions. Confirm each account ID independently. Workload Regions determine the Operator bus ARNs. Select the Identity Center Region separately.

### `enable_account_admin`

The root defaults to `null`, which the [module](../../../modules/identity_center/README.md) treats as `false`. GitHub Plan also falls back to `false`. Set both inputs to `true` to retain or grant one-hour `AdministratorAccess` for each workload's `<Title>-Administrators` group.

**Clearing a previously enabled setting plans to revoke administrator access across all configured workloads.** Review removal of each group, assignment, permission set and policy attachment. Keep the shared root when retiring one foundation.

## Operator and administrator access

- `SecOps-Operator-Dev`, `SecOps-Operator-Staging` and `SecOps-Operator-Prod` receive two-hour access to discover buses and publish to the matching `<cloud_name>-<environment>-secops-bus`. Check the [rollback policy and approval](../../../modules/automation/README.md#approved-rollback) after the workload bus exists.
- `SecOps-Administrator` receives two-hour `AdministratorAccess` in security operations. The root disables Operator access there.
- Older state may contain retired `SecOps-Analyst` or `SecOps-Engineer` resources. Arrange replacement access before approving removals. Remove obsolete workforce flags and log-policy fields from private inputs and GitHub JSON.

## Verification

[Outputs](outputs.tf) group permission set ARNs under `workload_permission_set_arns` and `secops_permission_set_arns`. Run [control-plane validation](../README.md#validation) with both JSON objects. Check the exact group IDs, memberships, provisioned IAM roles and effective access separately.
