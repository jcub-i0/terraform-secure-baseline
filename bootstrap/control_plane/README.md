# Control plane

Run these four independent roots in the AWS Organizations management account. Use [bootstrap setup](../README.md#before-you-start) to verify the caller. The tracked backends share `anchorplane-control-plane-state` in `us-east-1`.

| Root | Owner and Region |
| --- | --- |
| [State](state/README.md) | Creates the bucket and key in `state_region`. Migrate this root first. |
| [Account](account/README.md) | Manages GitHub OIDC and roles using `primary_region`. |
| [Organizations](organizations/README.md) | Owns the Organization, OUs and delegation prerequisites. Select the intended service Region through the AWS environment. |
| [Identity Center](identity_center/README.md) | Manages group assignments and permission sets. Select the existing Identity Center instance Region. |

Organizations and Identity Center use the default AWS provider configuration. Set `AWS_REGION` and `AWS_DEFAULT_REGION` consistently for each. Neither root declares `primary_region`. The [security-operations account](../security_operations/README.md) manages central security policies after delegation.

[Terraform Plan](../../.github/workflows/terraform-plan.yml) uses `control-plane-plan` for Organizations and Identity Center. Set `PRIMARY_REGION`, `PLAN_ROLE_GITHUB_ARN` and `TF_STATE_BUCKET_CMK_ARN` there alongside each root's inputs. Both plans are informational. Use a [separately reviewed local plan](../README.md#review-a-remote-root) for administrative changes. Workload Apply and Destroy leave these roots in place.

## Validation

Initialize all four backends and confirm the applied roots are readable. Supply the reviewed [repository identity](../../scripts/validation/README.md#github-oidc-identity) and both [Identity Center JSON objects](identity_center/README.md#inputs). Run from the repository root in the management-account shell.

```bash
AWS_PROFILE="${AWS_PROFILE:?Select the management account profile}" \
AWS_REGION="${AWS_REGION:?Set the control-plane service Region}" \
EXPECTED_ACCOUNT_ID="${EXPECTED_ACCOUNT_ID:?Set the management account ID}" \
EXPECTED_GITHUB_REPOSITORY="${EXPECTED_GITHUB_REPOSITORY:?Set owner/repo}" \
EXPECTED_GITHUB_REPOSITORY_OWNER_ID="${EXPECTED_GITHUB_REPOSITORY_OWNER_ID:?Set the owner ID}" \
EXPECTED_GITHUB_REPOSITORY_ID="${EXPECTED_GITHUB_REPOSITORY_ID:?Set the repository ID}" \
IDENTITY_CENTER_WORKLOADS="${IDENTITY_CENTER_WORKLOADS:?Load the workload JSON}" \
IDENTITY_CENTER_SECOPS="${IDENTITY_CENTER_SECOPS:?Load the security account JSON}" \
REQUIRE_STATE_STACK_REMOTE=true REQUIRE_CONTROL_PLANE_GITHUB_OIDC=true \
STRICT_ACCOUNT_OU_CHECKS=true STRICT_IDENTITY_CENTER_ASSIGNMENTS=true \
./scripts/validation/validate-control-plane.sh
```

Review [placement, delegation and assignment results](../../scripts/validation/README.md#control-plane-validation), including warnings. The [evidence workflow](../../.github/workflows/export-control-plane-evidence.yml) runs its own checks. Verify effective user access and central-service rollout separately.
