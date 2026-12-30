# Prod GitHub access

[This account root](main.tf) manages GitHub Actions access to `prod` independently of the [foundation](../../../environments/prod/main.tf). Its [backend](backend.tf) uses `anchorplane-prod-state/bootstrap/account.tfstate` in `us-east-1`.

Complete [prod state setup](../state/README.md), then follow [account setup](../../README.md#account-setup). The [example](terraform.tfvars.example) enables all three roles. Replace its repository identity and state ARNs with verified values.

| [Role output](outputs.tf) | Example trust | GitHub configuration |
| --- | --- | --- |
| `plan_role_github_arn` | `prod-plan` Environment | `PLAN_ROLE_GITHUB_ARN` in `prod-plan` |
| `apply_role_github_arn` | `prod` Environment | `APPLY_ROLE_GITHUB_ARN` in `prod` |
| `image_publisher_role_github_arn` | Exact `main` branch | Publisher ARN and branch list in `prod-plan` |

Review [role permissions](../../../modules/platform_github_iam/README.md#role-permissions) and [workload settings](../../README.md#workload-accounts) before enabling access. Keep this root through foundation retirement. [Reconcile workload key grants](../../README.md#reconciliation-and-evidence) after creation, rebuild or confirmed destruction.
