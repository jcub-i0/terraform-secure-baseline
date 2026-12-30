# Staging GitHub access

[This account root](main.tf) manages GitHub Actions access to `staging` independently of the [foundation](../../../environments/staging/main.tf). Its [backend](backend.tf) uses `anchorplane-staging-state/bootstrap/account.tfstate` in `us-east-1`.

Complete [staging state setup](../state/README.md), then follow [account setup](../../README.md#account-setup). The [example](terraform.tfvars.example) enables all three roles. Replace its repository identity and state ARNs with verified values.

| [Role output](outputs.tf) | Example trust | GitHub configuration |
| --- | --- | --- |
| `plan_role_github_arn` | `staging-plan` Environment | `PLAN_ROLE_GITHUB_ARN` in `staging-plan` |
| `apply_role_github_arn` | `staging` Environment | `APPLY_ROLE_GITHUB_ARN` in `staging` |
| `image_publisher_role_github_arn` | Exact `main` branch | Publisher ARN and branch list in `staging-plan` |

Review [role permissions](../../../modules/platform_github_iam/README.md#role-permissions) and [workload settings](../../README.md#workload-accounts) before enabling access. Keep this root through foundation retirement. [Reconcile workload key grants](../../README.md#reconciliation-and-evidence) after creation, rebuild or confirmed destruction.
