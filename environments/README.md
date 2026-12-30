# Workload foundations

Dev, staging and prod each call the [baseline module](../baseline/README.md) in a separate AWS account. Choose the root by account and the deployment profile by the required controls. **The applied profile determines the retirement procedure.**

| Root | Terraform profile default | Example profile | State bucket | Container inventory |
| --- | --- | --- | --- | --- |
| [Dev](dev/main.tf) | `development` | [development](dev/terraform.tfvars.example) | `anchorplane-dev-state` | [Dev inventory](dev/container-workloads.auto.tfvars.json) |
| [Staging](staging/main.tf) | `production` | [development](staging/terraform.tfvars.example) | `anchorplane-staging-state` | [Staging inventory](staging/container-workloads.auto.tfvars.json) |
| [Prod](prod/main.tf) | `production` | [production](prod/terraform.tfvars.example) | `anchorplane-prod-state` | [Prod inventory](prod/container-workloads.auto.tfvars.json) |

The staging example overrides its root default. Confirm the intended [profile settings](../baseline/README.md#inputs-and-effective-settings) before copying any example. GitHub requires an explicit `DEPLOYMENT_PROFILE` in `<env>-plan`.

## Prepare a foundation plan

1. Complete [state and account bootstrap](../bootstrap/README.md) for the target. [Verify the caller and backend](../docs/validation-checklist.md#target-and-backend) independently. The root takes its account ID from the current caller. The directory name alone cannot prevent a wrong-account plan.
2. Use Terraform `1.17.3`, the committed lockfile and the default workspace. Each bucket holds `foundation.tfstate` in `us-east-1` with S3 locking. [Initialize with the full state key ARN](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend). The service Region comes from `primary_region`.
3. For local plans, review the selected root's `variables.tf` and private `terraform.tfvars`. Supply `cloud_name` and a nonempty `bucket_admin_principals` list. Replace sample identities and addresses. Check `environment`, Region, network ranges, break-glass access, notification recipients and database settings.
4. Review isolation explicitly. The workload roots default `isolation_allowed` to `true` for automated EC2 quarantine. Workload Plan, Apply and Destroy require `ISOLATION_ALLOWED` to be exactly `true` or `false`.

## Read the inventory

Terraform loads `container-workloads.auto.tfvars.json` automatically. Preserve the complete maps when editing. All three inventories register `test` with `desired_count = 3` and `image_digest = null`. This creates its repository and leaves the service unreleased.

- **Foundation services** use the [image release process](../docs/ecs-runtime-design.md#application-publication-and-release-lifecycle). Review the digest, sidecars and any ALB certificate and ingress requirements before deployment.
- **Independent applications** receive only their [selected outputs](../baseline/README.md#choose-one-owner-for-each-workload). Dev also declares the `synthetic` repository and networks for `synthetic-db` and `synthetic-version`. Their [jobs and HTTP service](../applications/synthetic/dev/README.md) use separate application state.

## Deploy and verify

[Terraform Plan](../.github/workflows/terraform-plan.yml) is informational. [Terraform Apply](../.github/workflows/terraform-apply.yml) creates its own plan in `<env>-plan`. [Verify the identity and plan](../docs/validation-checklist.md#review-workflow-evidence) before approving the exact saved artifact in `<env>`. Local overrides do not carry into GitHub Actions.

After creation or rebuild, [reconcile workload key grants](../bootstrap/README.md#reconciliation-and-evidence) and [validate the foundation](../docs/validation-checklist.md#deployed-workload-preflight). For [shared clusters](../docs/validation-checklist.md#shared-cluster-inventory), supply independently approved application service ARNs in `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON`. Exclude standalone tasks. An empty foundation service map can coexist with running applications.

## Retire a foundation

[Retire dependent applications first](../docs/production-retirement.md#retire-dependent-applications). Check the deployed inputs, retained data and live cluster before authorizing removal. Follow the [production procedure](../docs/production-retirement.md) for any `production` profile, including staging. For other profiles use [development and minimal teardown](../docs/quickstart.md#development-and-minimal-profiles). Keep bootstrap state and access in place, then reconcile the account after confirmed destruction.
