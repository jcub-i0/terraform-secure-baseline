# Deployment and lifecycle scripts

Run local commands from the repository root in Bash. [Verify the AWS caller](../../docs/validation-checklist.md#select-one-account) against an independent account record before publishing or reviewing a deployment. Use the service Region for AWS calls.

## Choose the release path

| Workload | Publish | Select the digest |
| --- | --- | --- |
| Foundation-managed service | [Deploy Application](../../.github/workflows/deploy-application.yml) or the local publisher below | Review the primary `image_digest` change in the foundation inventory, merge it and approve a separate Terraform Apply. |
| Application-owned service or job | Use the local publisher with the application's repository key and build context | Supply the digest to the application root. Follow the [HTTP service](../../applications/synthetic/dev/SERVICE.md#publish-the-http-image) or [job](../../applications/synthetic/dev/README.md#publish-the-reviewed-image-to-ecr) example. |

Terraform provisions the repository before publication. A foundation `ecs_services` entry with a null primary digest creates no running service. Keep at least one tag on every active or rollback image so the untagged-image lifecycle rule cannot expire it.

## Publish a foundation service through Actions

1. In `<env>-plan`, configure `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME`, `IMAGE_PUBLISHER_ROLE_GITHUB_ARN` and `BRANCHES_IMAGE_PUBLISHER_GITHUB`. Use an approved JSON branch list such as `["main"]` and match [IAM trust](../../modules/platform_github_iam/README.md#oidc-trust-selection). Allow GitHub Actions to create release PRs.
2. Run **Deploy Application** from an allowed branch. Select `dev`, `staging` or `prod`, the service key, a build context inside the checkout, a relative Dockerfile and an optional unused image tag. The workflow reads `repository_name` and `cpu_architecture` from `environments/<env>/container-workloads.auto.tfvars.json`.
3. The publisher job uses branch-based OIDC without a GitHub Environment. It builds and pushes the image, then verifies the ECR digest. The separate release job has repository write access without AWS credentials or OIDC permission. It opens a PR against `main`.
4. Review the digest, source revision, sidecar images, health commands and plan. Merge only after approval. Run [Terraform Apply](../../.github/workflows/terraform-apply.yml) separately and review its own [saved plan](#saved-terraform-plans). Check [release acceptance](#ecs-release-acceptance) after Apply.

If publication succeeds and a later step fails, verify the existing tag and digest in ECR before retrying. A failed PR or Apply leaves the published image in place.

## Publish locally

[deploy-application.sh](deploy-application.sh) writes to **ECR**. It requires AWS CLI, Docker, `jq` and `docker-credential-ecr-login`. Use `AWS_PROFILE` or `--profile` for a named local profile. The default `sha-<commit>` tag requires a clean Git checkout for the build context. Otherwise supply an explicit unused `--image-tag`.

This example uses the [dev `test` registration](../../environments/dev/container-workloads.auto.tfvars.json). Set `BUILD_CONTEXT` to your reviewed source directory. Verify the repository key, cloud name and platform yourself. The script resolves `<cloud-name>-<environment>-<repository-name>`. Use `linux/amd64` for `X86_64` and `linux/arm64` for `ARM64`.

```bash
set -euo pipefail
umask 077
release_dir=$(mktemp -d)
./scripts/deployment/deploy-application.sh publish \
  --environment dev --service test --repository-name test \
  --cloud-name "${CLOUD_NAME:?Set the dev cloud name}" \
  --expected-account-id "${EXPECTED_ACCOUNT_ID:?Set the dev account ID}" \
  --region "${AWS_REGION:?Set the service Region}" \
  --build-context "${BUILD_CONTEXT:?Select the source directory}" \
  --dockerfile Dockerfile --platform linux/amd64 \
  --metadata-file "$release_dir/image.json"
jq '{registry_id, aws_region, source_commit, source_dirty, image_tag, digest_image_uri}' "$release_dir/image.json"
```

The build uses your Docker configuration. The push uses a temporary registry-specific credential helper configuration with ECR token caching disabled. The optional metadata file records the source, target and digest. Check these against the intended release.

### Update the foundation inventory

[update-application-digest.sh](update-application-digest.sh) changes **local JSON**. Start with a clean working tree. Use the verified ECR digest from the previous step.

```bash
digest=$(jq -er '.image_digest' "$release_dir/image.json")
./scripts/deployment/update-application-digest.sh \
  --environment dev --service test --image-digest "$digest"
git diff -- environments/dev/container-workloads.auto.tfvars.json
```

The updater accepts `sha256:` followed by 64 lowercase hex characters. It rejects an unknown service or already-selected digest and verifies that only `ecs_services.test.image_digest` changed semantically in this example. It does not query ECR, commit or deploy. Review sidecar digests separately and preserve all other inventory entries.

## Saved Terraform plans

[terraform-plan-artifact.sh](terraform-plan-artifact.sh) runs inside the [Apply](../../.github/workflows/terraform-apply.yml) and [Destroy](../../.github/workflows/terraform-destroy.yml) workflows. Standalone Terraform Plan is informational. Account reconciliation has a [separate artifact](../bootstrap/README.md#github-actions).

- `create` runs a plan and writes the binary, readable text, metadata and checksum manifest. It refuses to overwrite existing artifact files.
- `verify` checks integrity, GitHub run identity, Terraform version and the supplied context. Destroy plans require at least one deletion and allow only `delete`, `no-op` and `read` resource actions.

Both operations take `--mode apply|destroy`, `--working-directory`, `--artifact-directory`, `--artifact-basename` and a non-secret `--context-json` object. The workflow supplies GitHub identity and approval. Apply also bundles the three automation Lambda ZIPs and, when SQL restore validation is enabled, the coordinator and worker ZIPs. It restores the verified files and applies the exact saved plan.

[prepare-workload-recovery.sh](prepare-workload-recovery.sh) exports workload backup and restore settings to Terraform. Standalone [Plan](../../.github/workflows/terraform-plan.yml) reads `RESTORE_VALIDATION_ENABLED` from `<env>-plan`. Apply and Destroy use their `restore_validation_enabled` dispatch inputs. When enabled, the helper verifies the regional CA bundle and stages the Lambda dependencies.

Destroy compares the two planning jobs' settings and records them in the saved plan metadata. The metadata includes a checksum of the validation secret ARN and CA digest so the ARN stays out of job outputs. The protected job verifies the same settings before applying the plan.

Protect plans and logs as sensitive data. Plan artifacts expire after one day. On expiry or a context mismatch, generate a fresh plan for review.

## ECS release acceptance

After a normal foundation Apply, [validate-ecs-release.sh](validate-ecs-release.sh) compares live ECS services with the applied foundation outputs. To inspect an initialized dev deployment independently, run the read-only check.

```bash
./scripts/deployment/validate-ecs-release.sh dev
```

- Expect one completed primary deployment on the intended revision, matching running capacity and no pending tasks. Autoscaled capacity must stay within bounds. The primary container must be running and report `HEALTHY` when a health check is configured. Ingress services need matching healthy targets.
- `ECS_RELEASE_TIMEOUT_SECONDS` defaults to `600` across the run (1–1800). `ECS_RELEASE_POLL_SECONDS` defaults to `10` (0–60).
- Retirement and empty foundation service inventories skip acceptance. A converged zero-count service skips runtime health. Check application-owned workloads separately.

**A failed acceptance check occurs after Terraform has applied changes.** Inspect the live revision, deployment events and target health before deciding on recovery. Use [runtime and IAM validation](../validation/README.md#ecs-runtime-and-iam-validation) for the broader review.

## Production retirement helpers

Follow the [retirement runbook](../../docs/production-retirement.md) for any applied `production` profile, including staging. Retire dependent applications and preserve required images, backups, logs and keys first.

| Helper | When to use it |
| --- | --- |
| [validate-production-retirement-plan.sh](validate-production-retirement-plan.sh) | Before Stage 1 approval. Reads `--working-directory` and `--plan-file`. Checks allowed actions, lifecycle settings and zero capacity. Review all in-place changes. |
| [cleanup-retirement-durable-data.sh](cleanup-retirement-durable-data.sh) | After Stage 1. `--mode plan` inventories ECR images and Backup recovery points. **Approved `--mode apply` inventories again and deletes live data.** It requires `--confirm DELETE-DURABLE-DATA` and `--expected-apply-role-arn`. Active backup jobs block cleanup. |
| [validate-log-bucket-destroy-principal.sh](validate-log-bucket-destroy-principal.sh) | Before cleanup and final destruction. Checks the assumed Apply role against explicit denies on the central and applicable ALB log buckets. This preflight takes `--working-directory`, `--expected-account-id`, `--expected-role-arn` and `--region`. |
| [validate-retirement-readiness.sh](validate-retirement-readiness.sh) | Before final Destroy. Checks the applied retirement settings, live protections, logging, drained ECS services, empty repositories and vault, and active jobs. |

Cleanup and readiness take a workload target and `EXPECTED_ACCOUNT_ID` or `--expected-account-id`. Region overrides must match the deployed `primary_region`. Verify effective permissions and archive preservation separately.

**Declining final Destroy cannot reverse durable cleanup.** Final Destroy can also purge log versions. Confirm audit-log disposition before cleanup and review the final destroy plan separately.
