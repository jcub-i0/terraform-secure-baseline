# GitHub Actions IAM

Creates the account's GitHub OIDC provider and Plan role. Apply and Image Publisher are independent opt-ins. The five [account roots](../../bootstrap/dev/account/main.tf) default `enable_github_oidc` to `false`. Only the workload roots expose Image Publisher.

**Review existing ownership first.** Disabling OIDC in an account root can remove the provider and all its managed roles. Keep independent administrative access available when changing repository identity or trust.

## OIDC trust selection

[Each role](main.tf) trusts the account's `token.actions.githubusercontent.com` provider for `sts:AssumeRoleWithWebIdentity` with audience `sts.amazonaws.com`. The GitHub `sub` claim starts with the same repository identity for all roles.

```text
repo:<owner>@<owner-id>/<repo>@<repo-id>
```

Supply `owner_github` and `repo_github` with the matching `owner_id_github` and `repo_id_github`. Use the repository owner's ID, even when someone else starts the run. Both IDs must be positive decimal strings without leading zeros. Verify the [repository metadata](../../docs/quickstart.md#github-oidc-prerequisites) and confirm GitHub issues the expected subject. A rename changes the subject even if the IDs stay the same.

| Role | Suffix appended to the prefix | IAM comparison |
| --- | --- | --- |
| Plan | `:environment:<environment>-plan` | `StringLike` |
| Apply with `environment_apply_github` set | `:environment:<environment_apply_github>` | `StringLike` |
| Apply with `environment_apply_github = null` (default) | `:ref:refs/heads/<branch>` per `branches_apply_github` entry | `StringLike` |
| Image Publisher | `:ref:refs/heads/<branch>` per `branches_image_publisher_github` entry | `StringEquals` |

Both branch lists default to `["main"]`. Use literal names without wildcards. These subjects do not restrict access to a specific workflow file.

The [Apply workflow](../../.github/workflows/terraform-apply.yml) expects the workload Environment. Set `environment_apply_github` to its name, for example `"dev"`. This ignores the Apply branch list, so configure branch restrictions and reviewers in GitHub. The [publication job](../../.github/workflows/deploy-application.yml) omits an Environment to preserve its branch subject.

## Role permissions

### Plan authority

Plan attaches AWS-managed `ReadOnlyAccess` plus the following custom grants.

| Scope | Custom permissions |
| --- | --- |
| `tf_state_bucket_arn` and all its objects | List the bucket and read any object. Only `*.tflock` keys get write and delete access. |
| `tf_state_bucket_cmk_arn` | Decrypt, describe, encrypt and generate data keys for state and native locks. |
| Secrets Manager | Read secret values under `<name_prefix>/*` in the configured account and Region. Generate random passwords on `*`. |
| `lambda_cmk_arn`, `secrets_manager_cmk_arn` | Decrypt and describe each supplied key. Both default to `null`. |

State and secret reads can expose sensitive data. Separate backend object keys keep roots independent but do not isolate their read permissions.

### Apply authority

`enable_apply_role_github` defaults to `false`. Clearing a previously enabled flag plans role removal. Apply's custom policy adds writes and deletes across the entire state bucket and includes the same key and secret grants as Plan.

**Apply also has `AdministratorAccess`.** Approval and saved-plan verification are [workflow controls](../../docs/architecture-overview.md#infrastructure-delivery). The custom policy does not limit administrator authority to a plan.

### Image Publisher authority

`enable_image_publisher_role_github` defaults to `false`. The publisher can get an ECR authorization token on `*`, inspect repositories and images, check and upload layers, and publish images within this scope.

```text
arn:<partition>:ecr:<primary_region>:<account_id>:repository/<name_prefix>-*
```

Every matching repository is in scope, even when a job selects one service. The policy excludes repository creation and deletion, Terraform state access, ECS and IAM. The [release PR job](../../docs/architecture-overview.md#image-publication-and-application-delivery) handles GitHub writes separately.

## Integration and verification

- [Account roots](../../bootstrap/dev/account/main.tf) derive `name_prefix` from `cloud_name` and `environment`, and `account_id` from the caller. The [module](variables.tf) requires all four and `primary_region`. The account and Region inputs shape policy ARNs.
- Supply the [state bucket and key ARNs](../state/README.md#inputs-and-outputs) even for Plan alone. Use the full state key ARN from the **backend Region** for `kms_key_id`. Configure each backend separately.
- [Outputs](outputs.tf) include `plan_role_github_arn` and, when enabled, `apply_role_github_arn` and `image_publisher_role_github_arn`. Disabled roles return `null`.
- Compare [deployed trust and attachments](../../docs/validation-checklist.md#github-oidc-and-role-authority) with the approved repository and subjects. Use [strict publisher checks](../../scripts/validation/README.md#strict-publisher-enabled-release-validation) when enabled. Verify the STS identity for each role independently. A successful Plan verifies only the Plan path.
