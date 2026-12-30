# Control-plane GitHub access

[This root](main.tf) manages GitHub OIDC in the Organizations management account. Its [backend](backend.tf) uses `anchorplane-control-plane-state/bootstrap/account.tfstate` in `us-east-1`.

Complete [control-plane state setup](../state/README.md), then follow [account setup](../../README.md#account-setup). Verify `environment = "control-plane"`, `primary_region`, the repository identity and both state ARNs. The [example](terraform.tfvars.example) enables Plan and Apply. This root has no Image Publisher.

| [Output](outputs.tf) | Example GitHub Environment | Use |
| --- | --- | --- |
| `plan_role_github_arn` | `control-plane-plan` | Organizations and Identity Center plans and control-plane evidence |
| `apply_role_github_arn` | `control-plane` | Optional management-account administrator |

**Review Apply access separately.** The [role](../../../modules/platform_github_iam/README.md#apply-authority) has `AdministratorAccess`. The workload Apply and Destroy workflows do not manage these roots.

[Control-plane validation](../README.md#validation) expects Plan and Apply by default. Check both trust subjects, attachments and GitHub protections before relying on this access. Maintain independent management-account recovery access.
