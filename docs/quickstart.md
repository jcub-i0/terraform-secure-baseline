# Anchorplane quickstart

Start with one dev foundation. The first deployment creates the network, database, security controls and container infrastructure. You can validate it before publishing an image or deploying an application.

## Deployment order summary

1. [Prepare the accounts and checkout](#prerequisites).
2. [Bootstrap state and access](#bootstrap-each-account) in the control plane.
3. [Configure Organizations and Identity Center, then bootstrap security operations](#set-up-central-services) and enable central policies.
4. Bootstrap dev. If using Actions, [configure GitHub Environments](#configure-github-environments).
5. [Deploy dev](#deploy-the-dev-foundation), then [reconcile and verify](#reconcile-and-verify).
6. [Deploy an application](#deploy-an-application) when ready. Repeat the workload steps independently for staging and prod.

Already deployed? Keep the selected revision, backend and effective inputs until you review an upgrade. For removal, follow the [retirement procedure](#retire-a-foundation).

## Prerequisites

- Confirm [authorization](../LICENSE) and administrative access to five AWS accounts. Use `control-plane` for Organizations management, `security-operations` for delegated administration, and `dev`, `staging` and `prod` for workloads.
- Verify account names, IDs, active membership and the IAM Identity Center instance Region. The account owner handles account creation, invitations and OU moves.
- Use [IAM Identity Center](#sign-in-with-iam-identity-center) for routine human access. Keep independent administrative access throughout bootstrap. Never use root access keys.
- Install Bash, Git, `jq`, AWS CLI v2 and Terraform `1.17.3`. Image publication also uses Docker and `docker-credential-ecr-login`.
- Keep each root's committed lockfile. Bootstrap and workload roots use AWS `6.75.0`. Workloads also lock Random `3.9.1`, Time `0.14.2` and Archive `2.8.1`.

### Select a release

For a new deployment, review the [latest official stable release](https://github.com/jcub-i0/anchorplane/releases/latest). Set `RELEASE_TAG` to its exact tag and use a fresh destination. Stop if the release or tag is unavailable.

```bash
(
  : "${RELEASE_TAG:?Set the reviewed stable release tag}"
  [[ ! -e anchorplane && ! -L anchorplane ]] || exit 1
  git clone --no-checkout https://github.com/jcub-i0/anchorplane.git anchorplane || exit 1
  git -C anchorplane show-ref --verify --quiet "refs/tags/$RELEASE_TAG" || exit 1
  git -C anchorplane checkout --detach "refs/tags/$RELEASE_TAG" || exit 1
  git -C anchorplane rev-parse HEAD
) && cd anchorplane
```

Record the tag and commit. Run the remaining examples from the repository root using that revision's documentation.

### Sign in with IAM Identity Center

For console access, sign in to your organization's AWS access portal and select the target account and approved role. For the AWS CLI and local Terraform, use a named profile for each account and permission set you need. The profile supplies temporary role credentials without long-lived access keys.

**Initial bootstrap.** Start with an approved administrative role in the management account. Your organization provides that access. The [Identity Center root](../bootstrap/control_plane/identity_center/README.md) manages assignments only in the workload and security operations accounts.

**Configure a profile once.** If you already have an approved profile, reuse it. Otherwise, follow the [AWS CLI v2 wizard](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-sso.html). This example names the management account profile `control-plane`.

```bash
aws configure sso --profile control-plane
```

Enter the SSO session name, access portal start URL and Identity Center Region. Choose the account and assigned role for the task. Set the default CLI Region to the service Region, which can differ from the Identity Center Region.

**Start a session.** In a fresh shell without conflicting AWS credentials, select the profile and sign in. Repeat the login when the session expires.

```bash
export AWS_PROFILE="control-plane"
aws sso login --profile "$AWS_PROFILE" || exit 1
aws sts get-caller-identity --query '{Account:Account,Arn:Arn}' --output json || exit 1
```

[Verify the account and assumed role](validation-checklist.md#select-one-account) before running Terraform in the same shell. Repeat for each target account using its own profile.

### GitHub OIDC prerequisites

Skip GitHub setup for a local-only deployment. Otherwise, verify that GitHub issues [immutable OIDC subjects](../modules/platform_github_iam/README.md#oidc-trust-selection) such as `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:dev-plan`. Use the same repository identity in each enabled account root.

| Terraform input | Value | Actions source |
| --- | --- | --- |
| `owner_github` | Exact owner login | `github.repository_owner` |
| `owner_id_github` | Quoted numeric owner ID | `github.repository_owner_id` |
| `repo_github` | Repository name | `github.event.repository.name` |
| `repo_id_github` | Quoted numeric repository ID | `github.repository_id` |

Configure required reviewers and branch restrictions on protected Environments before granting access. Coordinate IAM trust changes before renaming or transferring the repository.

## Bootstrap each account

Start with the control plane in the [bootstrap directory](../bootstrap/README.md). Use a fresh shell for each account and clear conflicting credentials.

1. [Select the profile and Region](validation-checklist.md#select-one-account). Compare the STS account with an independently recorded `EXPECTED_ACCOUNT_ID` and inspect the caller ARN before initialization and each change.
2. Review each root's `terraform.tfvars.example`. Create a private `terraform.tfvars` only if absent. Replace sample identities, Regions and addresses. File values override `TF_VAR_*`. Keep inputs, plans, state and backups private.
3. Check the bucket, object key and Region in each backend. The supplied backends use `us-east-1`. Changing `cloud_name`, `environment` or `state_region` leaves those files unchanged.

### Establish the state backend

**New account state.** Match the derived `<cloud_name>-<environment>-state` bucket to `backend.tf.migrated.example`. Include the authorized administrator's IAM principal in `bucket_admin_principals`. These exceptions to bucket restrictions grant no permissions themselves.

1. In the account's `state` root, leave `backend.tf` absent for the first local initialization. Use the default workspace. Review a saved plan for the state bucket and KMS key and apply only that approved plan.
2. Record `account_id`, `tf_state_bucket_name`, `tf_state_bucket_arn` and `tf_state_bucket_cmk_arn`.
3. Follow the [migration procedure](../scripts/bootstrap/README.md#state-stack-migration) with `AWS_REGION` set to `state_region`. Use `control-plane` and `security-operations` as script targets for the `control_plane` and `security_operations` directories. The helper backs up local state, writes the ignored `backend.tf` and migrates to `bootstrap/backend.tfstate`.

**Existing account state.** A missing `backend.tf` is normal on a fresh checkout. Confirm the authoritative state first. [Restore and verify the migration](../bootstrap/README.md#existing-state-and-dependent-roots) with the full state key ARN and `--verify-only`. Stop on conflicting state, an unexpected migration prompt or an empty state for an existing deployment.

### Configure access and subsequent roots

Export the account's full key ARN as `TF_VAR_tf_state_bucket_cmk_arn`. Switch back to the service Region for providers and validators. [Initialize each remote root](../bootstrap/README.md#review-a-remote-root) with that `kms_key_id` and its own object key. Verify [state and lock encryption](terraform-state-encryption.md#verify-an-existing-backend).

For Actions, configure the [account root](../bootstrap/README.md#account-setup) locally. Supply both state ARNs and the four repository inputs. Check ownership of existing providers and roles before setting `enable_github_oidc = true`. Review and apply the approved account plan before relying on these roles.

- **Plan** uses `<env>-plan`. Security operations uses Plan only.
- **Apply** grants **AdministratorAccess**. The workload workflows and default control-plane validation expect `enable_apply_role_github = true`. Set `environment_apply_github` to the protected Environment name (`control-plane`, `dev`, `staging` or `prod`). Leaving it null selects branch trust.
- **Image Publisher** uses exact branch subjects without a GitHub Environment. The workload reconciliation workflow enables this role. Match `enable_image_publisher_role_github` and `branches_image_publisher_github` to the reviewed configuration.

## Set up central services

Use separately reviewed local plans for these roots. If the Organization, OUs or policies already exist, confirm ownership and import resources where needed before applying changes.

### Control plane

Set `AWS_REGION` and `AWS_DEFAULT_REGION` to the intended service Region for [Organizations](../bootstrap/control_plane/organizations/README.md#delegation-settings). The example file is empty and all three switches default to `false`. For the full central deployment, set these explicitly.

```hcl
enable_securityhub_delegated_administrator    = true
enable_guardduty_delegated_administrator      = true
enable_securityhub_v2_organization_management = true
```

Review the entire enabled policy list and Organizations resource policy. Verify the `ALL` feature set, delegated account ID, trusted access and `SECURITYHUB_POLICY`. Confirm `dev` and `staging` under `Workloads/NonProd`, `prod` under `Workloads/Prod` and `security-operations` under `Security`.

Switch both Region variables to the existing [Identity Center](../bootstrap/control_plane/identity_center/README.md#inputs) instance Region. Supply `identity_center_workloads` with each workload's account ID and service Region, and `identity_center_secops` with the security account ID. Match `cloud_name` to the workload event buses.

Operators can publish rollback requests once the buses exist. Manage users and memberships separately. Clearing `enable_account_admin` after enabling it plans to revoke administrator assignments across all configured workloads.

### Security operations

Bootstrap the security-operations account and confirm an enabled, readable GuardDuty detector in the Security Hub home Region. In [security services](../bootstrap/security_operations/security_services/README.md), verify `account_id` and `primary_region`. For the full deployment, enable these separate controls.

```hcl
enable_securityhub_organization_configuration = true
enable_guardduty_organization_configuration   = true
enable_securityhub_v2_organization_policy     = true
```

Key `securityhub_cspm_account_policies` by exact account name. Review `create_policy` first, then `associate_policy` for each uniquely matched active account. Resolve account or detector check warnings even if planning continues. Verify GuardDuty settings and the V2 policy on `Workloads`. Recheck pending CSPM associations after workload Config is running.

<a id="phase-9---configure-github-environment-variables-skip-if-not-using-github-oidc"></a>

## Configure GitHub Environments

For Actions, set `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME` and the full `TF_STATE_BUCKET_CMK_ARN` for the intended account. Use `PLAN_ROLE_GITHUB_ARN` in each Plan Environment.

| GitHub Environment | Additional settings |
| --- | --- |
| `control-plane-plan` | All three [Organizations switches](../bootstrap/control_plane/organizations/README.md#delegation-settings) as literal `true` or `false`. Set `IDENTITY_CENTER_WORKLOADS` for all three workloads and `IDENTITY_CENTER_SECOPS` as raw JSON. Match `ENABLE_ACCOUNT_ADMIN` to local inputs. |
| `security-operations-plan` | `ENVIRONMENT=security-operations`, the three security-services switches in uppercase and `SECURITYHUB_CSPM_ACCOUNT_POLICIES` as raw JSON. |
| `dev-plan`, `staging-plan`, `prod-plan` | `ENVIRONMENT`, `DEPLOYMENT_PROFILE`, `ISOLATION_ALLOWED` and JSON arrays for `BUCKET_ADMIN_PRINCIPALS`, `BREAK_GLASS_TRUSTED_PRINCIPAL_ARNS` and `SECOPS_EMAILS`. Supply `ABUSEIPDB_API_KEY` as a secret for enrichment. |
| Protected `dev`, `staging`, `prod` | `APPLY_ROLE_GITHUB_ARN`. Match account, Region, cloud name, `TF_STATE_BUCKET_ARN` and `TF_STATE_BUCKET_CMK_ARN` on both sides of each workload pair. |

In `<env>-plan`, set `BACKUP_ENABLED` and `RESTORE_TESTING_ENABLED` to `true` or `false` to override the [profile defaults](../modules/backup/README.md#profile-defaults). Leave either variable unset to inherit its default. Restore Testing requires AWS Backup.

For scheduled restores without SQL checks, use `RESTORE_TESTING_ENABLED=true` and `RESTORE_VALIDATION_ENABLED=false`. Standalone Plan reads `RESTORE_VALIDATION_ENABLED` from `<env>-plan` and defaults it to `false`. To enable [SQL restore validation](../modules/restore_validation/README.md#enablement-prerequisites), complete the prerequisites and set the variable to `true`. Match the `restore_validation_enabled` dispatch input on Apply and Destroy.

For [image publication](../bootstrap/README.md#workload-accounts), set `IMAGE_PUBLISHER_ROLE_GITHUB_ARN` and `BRANCHES_IMAGE_PUBLISHER_GITHUB` (for example, `["main"]`) in the workload Plan Environment.

[Terraform Plan](../.github/workflows/terraform-plan.yml) is informational. The full matrix covers six targets across five accounts. Compare each printed STS account and role with your records. Verify Apply and Image Publisher identities separately.

## Deploy the dev foundation

[Bootstrap dev](../bootstrap/dev/state/README.md) and [prepare its inputs](../environments/README.md#prepare-a-foundation-plan). Verify the dev account and `foundation.tfstate` backend. The workload root derives its account ID from the caller.

- **Profile.** For a new dev deployment, start with `development` (two AZs, NAT). `minimal` defaults to endpoints only, with no general internet access. `production` defaults to three AZs, Network Firewall, Multi-AZ RDS and scheduled backups. Check [profile defaults](../baseline/README.md#inputs-and-effective-settings) and estimate costs. Staging defaults to `production` but its example selects `development`.
- **Access.** Include the actual bucket administrators, including the Apply role if used. Review break-glass trust, notification addresses and `isolation_allowed`. Workload roots default to `true` for automated EC2 quarantine. Actions requires an explicit `true` or `false` through Destroy.
- **Network and containers.** Check the [VPC range and AZ order](architecture-overview.md#cidr-and-availability-zone-contract). Preserve the complete [dev inventory](../environments/dev/container-workloads.auto.tfvars.json). The `test` entry has a null digest, so it creates a repository without launching a service or ALB.

### PostgreSQL version override

The [database default](../modules/database/README.md#postgresql-version-selection) is PostgreSQL `17.10`. For a new PostgreSQL 16 database, set `rds_engine_version = "16"` locally or `RDS_ENGINE_VERSION` to `16` in the target `<env>-plan` Environment. Verify availability for the Region and instance class. Keep the override through retirement. Moving an existing database from 17 to 16 requires a data migration.

### Choose one deployment path

**GitHub Actions.** Run [Terraform Apply](../.github/workflows/terraform-apply.yml) for `dev` with `production_retirement_mode=false`. Review its own Plan job in `dev-plan`, including the commit, caller, inputs, resource changes and artifact metadata. Approval in `dev` authorizes that exact saved plan. Local overrides do not carry into Actions.

**Local.** Use the verified dev shell with the service Region and full dev state key ARN. Check the caller ARN before continuing.

```bash
(
  set -euo pipefail
  umask 077
  : "${AWS_PROFILE:?Select the dev profile}" "${AWS_REGION:?Set the service Region}"
  export AWS_DEFAULT_REGION="$AWS_REGION"
  caller=$(aws sts get-caller-identity --query Account --output text)
  [[ "$caller" == "${EXPECTED_ACCOUNT_ID:?Set the approved dev account ID}" ]] || exit 1
  terraform -chdir=environments/dev init -input=false -lockfile=readonly \
    -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Set the dev state key ARN}"
  [[ "$(terraform -chdir=environments/dev workspace show)" == default ]] || exit 1
  plan_dir=$(mktemp -d)
  terraform -chdir=environments/dev plan -input=false -out="$plan_dir/dev.tfplan"
  printf 'Saved plan %s\n' "$plan_dir/dev.tfplan"
)
```

Stop on unexpected replacements, deletions or changes in access. After approval, recheck the caller, revision and workspace. Set `PLAN_FILE` to the printed absolute path and apply the reviewed plan.

```bash
terraform -chdir=environments/dev apply "${PLAN_FILE:?Select the approved dev plan}"
```

## Reconcile and verify

1. **If using GitHub roles**, [reconcile the workload account](../scripts/bootstrap/README.md#workload-account-reconciliation) in `deployed` mode after creation or rebuild. Match the Lambda and Secrets Manager key ARNs in both Plan and Apply policies. Set `reconcile_workload_account=true` during Apply to request a separately approved account plan, or follow the [local procedure](../scripts/bootstrap/README.md#local-saved-plan-procedure).
2. **Check each layer.** Follow the [validation checklist](validation-checklist.md#four-validation-layers) for the control plane, security operations, workload bootstrap and deployed foundation. Verify remote state. For OIDC, keep `STRICT_WORKLOAD_CMK_POLICY_CHECKS=true`. For local-only deployments, follow the [validator settings for disabled OIDC](../scripts/validation/README.md#github-oidc-identity).
3. **Inspect dev.** Complete the [workload preflight](validation-checklist.md#deployed-workload-preflight), then run `./scripts/validation/validate-baseline.sh dev`. Review all results, confirm notification subscriptions and compare effective settings with the plan. Check [restore evidence](validation-checklist.md#restore-execution-and-cleanup-record) separately when enabled.
4. **Confirm convergence.** [Replan with the deployed inputs](validation-checklist.md#final-convergence-and-qualification-record). Resolve unexplained changes before repeating the rollout in another account.

## Deploy an application

Choose [one owner per workload](../baseline/README.md#choose-one-owner-for-each-workload).

- **Foundation-managed service.** [Publish the image and review the release PR](ecs-runtime-design.md#application-publication-and-release-lifecycle). Check all required digests. For ingress, verify the TLS certificate and allowed CIDRs. After merge, apply the foundation separately and verify service and target health.
- **Application-owned runtime.** Pass only the selected `ecs_job_foundations` or `ecs_service_foundations` entries. The [synthetic jobs](../applications/synthetic/dev/README.md) and [HTTP service](../applications/synthetic/dev/SERVICE.md) share `applications/synthetic.tfstate`. Preserve every job, schedule and service you intend to keep in each application plan.

For [shared-cluster validation](validation-checklist.md#shared-cluster-inventory), supply approved application service ARNs in `EXPECTED_APPLICATION_ECS_SERVICE_ARNS_JSON` locally or in `<env>-plan` for evidence exports. Include drained services until removed and exclude standalone tasks.

## Optional settings

<a id="v1120-opt-in-configuration-and-upgrade"></a>

### Task permissions, health and private access

Merge only the fields you need into an existing `ecs_services` entry. Replace the policy ARN and use a health command present in the image.

```json
{
  "task_role_managed_policy_arns": ["arn:aws:iam::123456789012:policy/application/ApprovedAccess"],
  "health_check": { "command": ["CMD", "/app/healthcheck"] }
}
```

For [private Bedrock access](ecs-runtime-design.md#optional-private-aws-service-access), set `additional_interface_endpoint_services = ["bedrock-runtime"]` at the workload root or `ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` to the same JSON array in `<env>-plan`. Review endpoint costs and grant model permissions separately.

<a id="v1130-opt-in-configuration-and-upgrade"></a>

### Recovery and edge protection

For a development foundation with an ingress ALB, these root inputs enable access logs and WAF observation.

```hcl
alb_access_logs_enabled = true
waf_enabled             = true
waf_mode                = "count"
```

Review [ALB defaults](../modules/application_load_balancer/README.md) before changing an existing deployment. Preserve `"enforce"` where blocking is required. For scheduled RDS restores outside production, enable both `backup_enabled` and `restore_testing_enabled`. [SQL validation](../modules/restore_validation/README.md) requires a separate opt-in and read-only credentials.

## Retire a foundation

Choose by **applied profile**. Preserve required data and keys. [Retire dependent applications first](production-retirement.md#retire-dependent-applications). Disable schedules, drain tasks and services, and remove application resources through their own state. Keep the workload roles, backend and shared Identity Center assignments in place.

For GitHub Actions, preserve the deployed backup and restore overrides in `<env>-plan`. Match the `restore_validation_enabled` dispatch input to the last deployment. If enabled, retain the [validation secret ARN and CA checksum](../modules/restore_validation/README.md#packaging-and-deployment).

### Development and minimal profiles

**Destruction can permanently delete logs, images and recovery points. RDS skips the final snapshot and deletes automated backups.**

Verify the target account, backend and deployed inputs, including CIDR, database version and isolation settings.

- **GitHub Actions.** In [Terraform Destroy](../.github/workflows/terraform-destroy.yml), select the workload and enter `confirm=DESTROY`. Leave `delete_durable_retirement_data` and `confirm_audit_log_disposition` false and the audit reference empty. Review the saved destroy plan before approval.
- **Local.** In the same initialized workload root, set `DESTROY_PLAN` to a new private path and run `terraform plan -destroy -out="$DESTROY_PLAN"`. Review every deletion and apply only that approved plan.

### Production profile

Follow the [production retirement runbook](production-retirement.md), including for production-profile staging. Prepare with `production_retirement_mode=true` and verify zero capacity. Review audit-log disposition and approve durable cleanup separately. **Cleanup deletes data before the final destroy plan exists.**

### After a successful Destroy

If GitHub roles are enabled, [reconcile in `destroyed` mode](../scripts/bootstrap/README.md#after-a-foundation-destroy) to remove obsolete workload key grants. Preserve bootstrap access and state. If destruction was partial or uncertain, stop and establish what remains before changing permissions.
