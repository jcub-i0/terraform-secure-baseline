# IAM Identity Center

Creates a group and permission set for each enabled role, configures its permissions and assigns the group to one AWS account. The [control-plane root](../../bootstrap/control_plane/identity_center/main.tf) calls this module once per configured workload and once for security operations. Customers manage users, group membership, MFA and identity provider integration.

Use the administrative account and Identity Center Region. [Terraform](main.tf) selects the first returned instance ARN and identity store ID. Verify the intended instance before deployment. The required `account_id` selects the assignment target. The required `environment` supplies the permission set suffix.

## Access and defaults

The three [switches](variables.tf) are independent. Supply a nonblank group name for every enabled role. Group names and `secops_event_bus_arn` default to `null`.

| Permission set | Switch and default | Required group input | Session and permissions |
| --- | --- | --- | --- |
| `AccountAdministrator-<environment>` | `enable_account_admin = false` | `account_admin_group_name` | 1 hour, account-wide `AdministratorAccess` |
| `SecOps-Operator-<environment>` | `enable_secops_operator = true` | `secops_operator_group_name` | 2 hours, EventBridge discovery and publication |
| `SecOps-Administrator-<environment>` | `enable_secops_administrator = false` | `secops_administrator_group_name` | 2 hours, account-wide `AdministratorAccess` |

**Operator access defaults on.** Supply the workload bus ARN or disable the Operator explicitly for an administrator-only call. The control plane enables Operators in workloads and the SecOps Administrator in the security-operations account.

### Workload rollback

Operators can list event buses account-wide and call `events:DescribeEventBus` and `events:PutEvents` on `secops_event_bus_arn`. The policy grants no direct EC2 changes or Lambda invocation. The root constructs the ARN for `<cloud_name>-<environment>-secops-bus` using the workload account and Region. The bus can be created later.

The [workload bus policy](../automation/README.md#approved-rollback) separately restricts `custom.rollback` to the matching Operator role. Check the deployed ARN, membership and publisher permissions. Verify the approver and ticket independently.

## Review access changes

- The root's `enable_account_admin` applies to **all configured workloads**. Omitting it or setting it to `null` or `false` after enablement plans removal of those groups, permission sets, policy attachments and assignments.
- Older state may still contain `SecOps-Analyst` or `SecOps-Engineer` resources. Their removal revokes access. Inventory affected principals and arrange customer-managed replacements before applying. [Shared log policies](../iam/README.md#shared-log-access) remain available separately.
- Preserve the shared Identity Center root when retiring one workload. For both administrator roles Terraform orders policy detachment before assignment removal.

## Verify assignments

[`permission_set_arns`](outputs.tf) contains the enabled keys `account-administrator`, `secops-operator` and `secops-administrator`. For IAM trust, use the provisioned role ARN in the target account.

Follow the [Identity Center checklist](../../docs/validation-checklist.md#organizations-and-identity-center). With `STRICT_IDENTITY_CENTER_ASSIGNMENTS=true`, the [validator](../../scripts/validation/validate-control-plane.sh) fails on missing assignments. Check the exact assigned group IDs, optional administrator groups, membership and effective access separately.
