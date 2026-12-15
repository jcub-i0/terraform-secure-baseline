# Identity Center Module

## Purpose and ownership boundary

The `modules/identity_center` module manages three IAM Identity Center personas: optional account-wide `AccountAdministrator`, workload `SecOps-Operator`, and security-operations `SecOps-Administrator`. A caller enables the appropriate personas, supplies their group display names, and selects the target AWS account. Account administration is not limited to bootstrap operations; bootstrap is where its Terraform state is owned.

**Customer identities and access governance remain customer-managed.** This module does not create users or manage group membership, MFA, or recovery access. It also does not create generic security-analyst or security-engineer groups, permission sets, attachments, or account assignments. Organizations should grant investigative and response access through their own identity governance and access reviews. The module introduces no IAM-user or access-key requirement.

The control-plane caller in [`bootstrap/control_plane/identity_center`](../../bootstrap/control_plane/identity_center/README.md) creates Operator access for configured `dev`, `staging`, and `prod` accounts, optionally adds account administration to each of them, and creates SecOps Administrator access for the dedicated `security-operations` account.

## Resources and prerequisites

For enabled personas, this module manages Identity Center groups (`aws_identitystore_group`), permission sets (`aws_ssoadmin_permission_set`), policy attachments/inline policy, and account assignments (`aws_ssoadmin_account_assignment`). It does not manage users, group membership, external IdP/SCIM configuration, the Identity Center instance, Organizations, AWS accounts, workload EventBridge buses, or customer workforce roles.

The module discovers an existing Identity Center instance through `aws_ssoadmin_instances` and selects the first ARN and identity-store ID. It does not provide an instance selector or reject multiple results; verify the administrative account and Identity Center Region before deployment. `account_id` identifies the assignment destination, not an AWS provider role switch.

## Baseline-managed personas

| Persona | Default | Session | Managed authority |
|---|---|---|---|
| `AccountAdministrator` | Disabled | 1 hour | AWS-managed `AdministratorAccess` for the selected account |
| `SecOps-Operator` | Enabled | 2 hours | EventBridge bus discovery and event publication on the configured workload SecOps bus |
| `SecOps-Administrator` | Disabled | 2 hours | AWS-managed `AdministratorAccess` for the security-operations account |

### AccountAdministrator

When `enable_account_admin = true`, the module creates the supplied `account_admin_group_name` group, an `AccountAdministrator-${environment}` permission set, an AWS-managed `AdministratorAccess` attachment, and a group assignment to `account_id`. The session duration is fixed at one hour. The group name must be nonblank when this persona is enabled.

This persona is independent of both SecOps personas. An account-administrator-only caller sets `enable_secops_operator = false` and needs no SecOps group or event-bus configuration. The module default remains `false` so existing callers do not acquire broad permissions implicitly; deployments choosing this access model enable it explicitly.

### SecOps-Operator

When enabled, the module creates the supplied Operator group, a `SecOps-Operator-${environment}` permission set, its inline policy, and an account assignment.

The inline policy permits `events:ListEventBuses` with `Resource = "*"` and scopes `events:DescribeEventBus` / `events:PutEvents` to the supplied `secops_event_bus_arn`. The bus ARN is required for Operator access. The module accepts this ARN without verifying its existence or matching the workload bus resource policy.

The control-plane root constructs the bus ARN using the provider's AWS partition, the workload account ID, Region, `cloud_name`, and environment. The workload bus policy separately restricts `custom.rollback` publication to matching Identity Center Operator role ARNs and explicitly denies nonmatching publishers. Neither the Operator policy nor the Lambda independently authenticates caller-supplied approver/ticket metadata. Validate both successful authorized publication and denied unauthorized publication before relying on rollback.

### SecOps-Administrator

When enabled, the module creates the supplied Administrator group, a `SecOps-Administrator-${environment}` permission set, an `AdministratorAccess` attachment, and an account assignment. The control-plane root enables it for the dedicated security-operations account only and sets `enable_secops_operator = false` there.

Administrator access is broad, including delegated-administration consequences. Assignment and group membership must be separately reviewed.

### Administrator resource lifecycle

The two administrator personas retain separate groups, permission sets, policy attachments, and account assignments. Each managed-policy attachment depends on its matching account assignment. This ordering lets the provider detach and reprovision the permission set before deleting that assignment. The existing Operator inline-policy dependency is unchanged.

## Inputs

| Input | Type | Default | Meaning |
|---|---|---|---|
| `environment` | `string` | required | Permission-set naming suffix |
| `account_id` | `string` | required | Target account receiving the assignment |
| `secops_event_bus_arn` | `string` | `null` | Required if Operator is enabled |
| `enable_account_admin` | `bool` | `false` | Manage account-wide administrator access |
| `account_admin_group_name` | `string` | `null` | Required, nonblank if account administration is enabled |
| `enable_secops_operator` | `bool` | `true` | Manage the workload rollback Operator persona |
| `secops_operator_group_name` | `string` | `null` | Required, nonblank if Operator is enabled |
| `enable_secops_administrator` | `bool` | `false` | Manage the SecOps Administrator persona |
| `secops_administrator_group_name` | `string` | `null` | Required, nonblank if SecOps Administrator is enabled |

The three persona flags are independent; an administrator-only caller must explicitly disable Operator. The module validates the dependent group-name and bus-ARN inputs but does not validate the account ID's length, the environment's spelling, or existence/ownership of the event bus. A bare call with only `environment` and `account_id` is insufficient because Operator defaults to enabled.

## Example usage

An account-administrator-only caller using a synthetic account ID:

```hcl
module "identity_center_account_admin" {
  source = "../../../modules/identity_center"

  account_id  = "333333333333"
  environment = "dev"

  enable_account_admin     = true
  account_admin_group_name = "Dev-Administrators"
  enable_secops_operator   = false
}
```

A workload caller:

```hcl
module "identity_center_workload" {
  source = "../../../modules/identity_center"

  account_id  = "333333333333"
  environment = "dev"

  enable_secops_operator     = true
  secops_operator_group_name = "SecOps-Operator-Dev"
  secops_event_bus_arn       = "arn:aws:events:us-east-1:333333333333:event-bus/tf-secure-baseline-dev-secops-bus"
}
```

A security-operations caller:

```hcl
module "identity_center_secops" {
  source = "../../../modules/identity_center"

  account_id  = "222222222222"
  environment = "secops"

  enable_secops_administrator     = true
  secops_administrator_group_name = "SecOps-Administrator"
  enable_secops_operator          = false
}
```

## Outputs and validation

`permission_set_arns` is the sole module output. It contains `account-administrator`, `secops-operator`, and/or `secops-administrator` keys only when the corresponding persona is enabled. It does not return group principals, membership, policies, assignment principal IDs, or session evidence.

These values are Identity Center **permission-set ARNs**, not the IAM role ARNs provisioned in target accounts. Inputs such as backend or KMS administrator principals need the actual target-account `AWSReservedSSO_*` IAM role ARN, including its path and suffix; do not pass a permission-set ARN or an STS assumed-role session ARN. Verify the role and the intended user's SSO session separately. Recovery access remains separately managed.

The [control-plane validator](../../scripts/validation/validate-control-plane.sh) checks the fixed SecOps group names, output-backed permission-set existence, and the presence of account assignments. The output traversal also covers enabled `account-administrator` permission sets, but the named-group checks do not include the optional administrator groups. It does not check group membership, exact assignment principals, complete effective permissions, user login, or the live bus ARN/policy pairing. `STRICT_IDENTITY_CENTER_ASSIGNMENTS=true` makes absent assignments a failure but is not a full authorization audit.

Workload Operator permission sets can be deployed before the actual workload EventBridge buses because the ARN is used as a policy resource without live lookup. Verify the deployed bus and actual authorized session afterward. Access should not be represented as operationally qualified solely because Terraform provisioned a permission set.

## Tests

The module regression tests live in [`bootstrap/control_plane/identity_center/tests/module.tftest.hcl`](../../bootstrap/control_plane/identity_center/tests/module.tftest.hcl), alongside the root tests, so both use the root's pinned provider and lockfile. Every run uses a mocked AWS provider and `command = plan`; no AWS credentials or live resources are needed.

Run both suites from the repository root:

```bash
terraform -chdir=bootstrap/control_plane/identity_center init -backend=false -input=false -lockfile=readonly
terraform -chdir=bootstrap/control_plane/identity_center test
```

Coverage includes default access, disabling all personas, independent and combined administrator access, missing/blank account administrator group names, the Operator bus requirement, and root opt-in across dev, staging, and prod. These tests do not establish live group membership, effective access, or absence of drift.

## Breaking-change and migration boundary

Adding the optional AccountAdministrator persona preserves existing SecOps resource addresses. No state migration is required for this addition or the administrator attachment dependency correction. Enabling it adds a separate group, permission set, managed-policy attachment, and assignment per module instance; disabling it later plans their removal. Changing input names to `enable_account_admin` and `account_admin_group_name` does not rename the resource labels or the `account-administrator` output key.

Previous module versions optionally managed `SecOps-Analyst` and `SecOps-Engineer` workforce personas. Their Terraform resources, configuration inputs, and output keys have been removed. If those personas were enabled in an existing state, a normal Terraform plan will propose removing their groups, assignments, and permission sets. This is **access revocation**, not a documentation-only change.

Before applying a removal plan, inventory live assignments and principals, arrange replacement customer-owned access if required, and review the complete control-plane plan. Do not destroy the shared Identity Center root when retiring one workload. Workload-created centralized-log read and decrypt IAM policies remain available for separately governed customer access; they are no longer attached here.

This module does not enforce MFA, privileged session approval, conditional access, or membership provisioning. Identity Center configuration does not replace the organization's access-governance procedures.
