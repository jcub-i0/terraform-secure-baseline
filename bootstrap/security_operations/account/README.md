# Security-operations GitHub access

[This root](main.tf) manages GitHub OIDC in the delegated administrator account. Its [backend](backend.tf) uses `anchorplane-security-operations-state/bootstrap/account.tfstate` in `us-east-1`.

Complete [state setup](../state/README.md), then follow [account setup](../../README.md#account-setup). Verify `environment = "security-operations"`, `primary_region`, the repository identity and both state ARNs.

- The [example](terraform.tfvars.example) enables OIDC and leaves Apply disabled. Set `PLAN_ROLE_GITHUB_ARN` in `security-operations-plan` from [`plan_role_github_arn`](outputs.tf). Both the security-services plan and evidence workflow use this role.
- `apply_role_github_arn` is null unless explicitly enabled. Enabling Apply grants `AdministratorAccess`. Neither workflow needs it. This root has no Image Publisher.

Review [OIDC trust and permissions](../../../modules/platform_github_iam/README.md#oidc-trust-selection) separately. [Security-operations validation](../README.md#validation) checks the central services and their applied state. It does not audit this root's roles or GitHub Environment settings.
