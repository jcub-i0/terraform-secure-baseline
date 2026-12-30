# Quickstart - Anchorplane

## Purpose

This guide describes the deployment path for Anchorplane.

Examples are for an authorized deployment with reviewed account-specific configuration. Public source visibility is not deployment permission; see [LICENSE](../LICENSE). This guide does not change the license or resolve ownership notices.

It is intended to help users deploy the platform in the correct order and understand which stacks must be applied locally before GitHub Actions can manage the rest of the environment.

This guide covers:

- Initial AWS account setup
- Local bootstrap deployment
- Terraform backend creation
- GitHub OIDC role creation
- Environment baseline deployment
- Deployment profile and egress mode selection
- IAM Identity Center deployment
- Post-deployment validation
- Production retirement and destruction

For a deeper explanation of the architecture, see:

```text
docs/architecture-overview.md
```

---

## Deployment Model

Anchorplane uses a multi-account deployment model.

Expected AWS accounts:

```text
control-plane
security-operations
dev
staging
prod
```

The repository separates bootstrap, workload foundations and applications into these deployment areas.

```text
bootstrap/control_plane
bootstrap/security_operations
bootstrap/<env>
environments/<env>
applications/synthetic/dev
```

At a high level:

| Area | Purpose |
| ------ | --------- |
| `bootstrap/control_plane` | AWS Organizations, Identity Center, control-plane state, and control-plane OIDC resources |
| `bootstrap/security_operations` | Security-operations state/OIDC resources and centralized Security Hub, GuardDuty, and Security Hub V2 administration |
| `bootstrap/<env>/state` | Two-phase bootstrap stack that creates its state bucket and CMK locally, then migrates its own state to S3 |
| `bootstrap/<env>/account` | Creates GitHub OIDC roles for a workload environment |
| `environments/<env>` | Deploys the workload-local security baseline |
| [`applications/synthetic/dev`](../applications/synthetic/dev/README.md) | Owns standalone Fargate jobs, optional EventBridge schedules and an optional [long-running HTTP service](../applications/synthetic/dev/SERVICE.md) in application state separate from the foundation |

The `state` stacks are applied locally first because they create the remote backend resources that later Terraform stacks depend on. After each initial apply, its state is migrated to S3 with `scripts/bootstrap/migrate-state-stack.sh`.

---

## Deployment Profiles and Egress Modes

Before deploying an environment baseline, decide which deployment profile and egress mode should be used.

Deployment profiles provide cost/security defaults and production resilience policy. The table below shows defaults, not proof of live controls or a complete compliance program. Inspect effective Terraform outputs and the supported overrides before relying on any setting.

| `deployment_profile` | Default `egress_mode` | AWS Config | Backup scheduling | Inspector | GuardDuty Fargate Runtime Monitoring | CloudWatch retention | Intended use |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| `production` | `network_firewall` | Enabled | Enabled | Enabled | Enabled | 90 days | Full security baseline for sensitive workloads |
| `development` | `nat_only` | Enabled | Disabled | Enabled | Enabled | 30 days | Lower-cost development and testing with production-aligned runtime detection |
| `minimal` | `vpc_endpoints_only` | Disabled | Disabled | Disabled | Disabled | 14 days | Lowest-cost/private AWS-only testing |

In `dev`, `staging`, or `prod`, omit `enable_fargate_runtime_monitoring` or set it to `null` to keep the defaults above. Set it to `true` to enable monitoring even on `minimal`, or `false` to disable it even on `production`. The override applies to the entire shared ECS cluster.

The Backup column refers to scheduled AWS Backup behavior. The encrypted environment backup vault and backup CMK are retained even when scheduling is disabled. When backups are disabled, the effective schedule and retention outputs are `null`, the backup plan/selection are absent, and workload EC2/RDS resources use `Backup=false`. Production defaults to `cron(0 5 * * ? *)` with 30-day retention. If backups are explicitly enabled for a non-production profile, the same default schedule is used with 7-day retention unless overridden.

The `egress_mode` controls private compute subnet outbound routing.

| `egress_mode` | Network Firewall | NAT Gateway | Compute private default route |
| --- | ---: | ---: | --- |
| `network_firewall` | Yes | Yes | Network Firewall endpoint |
| `nat_only` | No | Yes | NAT Gateway |
| `vpc_endpoints_only` | No | No | No default route |

Recommended starting values:

| Environment | Recommended `deployment_profile` | Recommended `egress_mode` |
| --- | --- | --- |
| `dev` | `development` | `auto` |
| `staging` | `development` for this quickstart; review retirement limitations before choosing `production` | `auto` |
| `prod` | `production` | `auto` |

Omitting `egress_mode` or setting it to `null` uses the baseline default of `"auto"`. In that mode, the deployment profile determines the effective egress mode.

Example:

```hcl
deployment_profile = "development"
egress_mode        = "auto"
```

This resolves to:

```text
effective_egress_mode = nat_only
```

Important:

When `egress_mode = "vpc_endpoints_only"`, NAT Gateways and Network Firewall are not deployed, and private compute subnets do not receive a default internet route. This mode is intended for AWS-private testing or workloads that do not require external package repositories or third-party internet access. EC2 user data package installation may fail unless package access is provided another way.

---

## Topology, Regions, and Resilience

### Service region versus Terraform state region

These are distinct contracts:

| Setting | Authority and effect |
| --- | --- |
| Workload/account `primary_region` | AWS service/provider region; provider-backed assertions reject a mismatch where implemented |
| State-root `state_region` | Region used to create the state S3 bucket and CMK; default `us-east-1` |
| S3 backend `region` | Explicit backend configuration; it is not automatically rewritten when either Terraform variable changes |
| Validator/reconciliation `AWS_REGION` | Service region for those operations; state checks use independently resolved backend context |
| Migration helper `AWS_REGION` | Backend-region context; when supplied, it must match the tracked migration template |

All five state templates use `us-east-1`. A service-region change does not move state, the bucket, or the CMK. State/account/workload roots must use their intended backend bucket with distinct keys. See the [state module](../modules/state/README.md) and [bootstrap helper reference](../scripts/bootstrap/README.md).

In the commands below, `SERVICE_REGION` and `STATE_REGION` are **shell example variables**, not additional GitHub settings. Set them for the account/stack in the current terminal. `us-east-1` is the example used here, not evidence of alternate-region or multi-region disaster-recovery qualification:

```bash
export SERVICE_REGION="us-east-1"
export STATE_REGION="us-east-1"
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$SERVICE_REGION"
umask 077
```

Set `primary_region` in each service/account root's actual Terraform inputs and `state_region` in each state root's inputs. Keep them consistent with the intended provider/backend context. Setting a shell variable alone does not rewrite an existing `terraform.tfvars` or backend file. Review inherited `TF_VAR_*` values when switching accounts.

### Workload CIDR and Availability Zones

The workload roots defer a null `main_vpc_cidr` to the baseline's `10.0.0.0/16` default. The baseline accepts a canonical IPv4 **/16** and derives seven **/24** subnet families when `subnet_cidrs=null`:

```text
ingress_public       ALB placement and VPC-local traffic to targets
egress_public        NAT placement and same-AZ firewall return routing
compute_private      EC2 and ECS/Fargate tasks
data_private         RDS DB subnet group
serverless_private   VPC-attached response Lambdas
firewall_private     Network Firewall endpoints
endpoint_private     Interface VPC Endpoints
```

Production defaults to three AZs (21 subnets); development/minimal default to two (14 subnets). Baseline sorts the provider's standard AZ names filtered by `opt-in-status=opt-in-not-required`, then selects the profile count. Explicit AZs must be unique and belong to that eligible set. Additional AZs require matching explicit subnet CIDRs for all seven families.

For a new development portability deployment, a valid input excerpt is:

```hcl
primary_region     = "us-east-1"
deployment_profile = "development"
main_vpc_cidr      = "172.16.0.0/16"
azs                = null
subnet_cidrs       = null
```

Apply it through the actual effective variable inputs, not a second conflicting service map. All explicit subnet CIDRs must remain unique canonical /24s inside the chosen /16. Changing CIDRs, subnet roles, or AZ ordering in an existing environment is not a guaranteed non-disruptive migration; review replacements before applying.

In `network_firewall` mode the compute default route and egress-public return route use the same-AZ firewall endpoint, with same-AZ NAT. The ALB uses the separate ingress-public tier and reaches tasks over VPC-local routing. The baseline does not claim all private-tier or AWS-service traffic traverses Network Firewall. See the [networking reference](../modules/networking/README.md).

### Production behavior and limits

Normal production resolves RDS Multi-AZ and enables native RDS/ALB/Network Firewall deletion protection where those resources exist; ECR/ECS force deletion and Backup vault force destruction resolve to `false`. RDS remains a PostgreSQL DB instance, not Aurora or a Multi-AZ DB cluster. RDS-native automated-backup retention remains 14 days; AWS Backup scheduling/retention is a separate contract.

Restore Testing defaults on for the production profile when effective AWS Backup is enabled. Development/minimal profiles default it off but may explicitly enable it when AWS Backup is enabled. The configured test restores privately with `multiAz=false`, using the source RDS subnet group and a dedicated restore-test DB security group; this does not change the source database's production Multi-AZ posture. A configured restore plan is not evidence of an executed restore or application-data correctness. See [Backup](../modules/backup/README.md).

Deployable production ECS services require at least **two** fixed tasks or an autoscaling minimum of two outside retirement. The shipped production sample chooses three. Baseline enables service AZ rebalancing; one live task in every AZ must be checked separately. Normal runtime validation requires deployment-health settings `100` minimum and at least `200` maximum.

The production profile does not enable every possible protection. In particular, the logs bucket has `force_destroy=false` in normal production and `true` after retirement preparation, while `prevent_destroy=false` and Object Lock remain unchanged; Network Firewall policy/subnet change protections remain disabled. See [storage limits](../modules/storage/README.md) and [firewall limits](../modules/firewall/README.md).

**Retirement scope:** protected retirement and durable cleanup support `dev`, `staging`, and `prod` when the deployed `deployment_profile` is `production` and all guards and approvals are satisfied. Configure the matching `<env>-plan` and `<env>` GitHub Environments with the required access controls and reviewers. Development/minimal profiles follow their separate destruction rules. Do not change the deployed profile to bypass retirement safeguards.

## Prerequisites

This configuration requires **five AWS accounts**: `control-plane`, `security-operations`, `dev`, `staging`, and `prod`.

Initial bootstrap needs an authorized AWS credential chain with sufficient administrative permissions in each target account. A dedicated IAM user with long-lived keys is **not** a repository requirement: an existing federated/assumed-role profile can be used. Do not use root access keys. Access through an Identity Center instance that has not yet been established cannot be assumed for the first bootstrap.

> Use the credential method approved by your organization and verify the actual caller before every stack change. Naming a profile does not prove its account or permissions.

Install and configure:

- Terraform **1.17.3**, matching root constraints and workflow tooling
- The committed provider lockfile for each root. All roots pin AWS **6.75.0**. The dev, staging and prod workload roots also pin Random **3.9.1** and Time **0.14.2**.
- Git CLI
- `jq`
- A GitHub account with the following environments, if using `GitHub OIDC`:
  - control-plane
  - control-plane-plan
  - security-operations-plan
  - dev
  - dev-plan
  - staging
  - staging-plan
  - prod
  - prod-plan
- AWS CLI
- Administrative authority appropriate to each bootstrap root
- For application image publication: Docker and `docker-credential-ecr-login`, in addition to AWS CLI and `jq`

Configure required reviewers and applicable branch restrictions on the protected GitHub Environments. A workflow’s `environment:` assignment selects an environment; the YAML alone does not prove human approval is required in repository settings. Keep lockfiles tracked and do not use `terraform init -upgrade` as a routine bootstrap step.

---

### GitHub OIDC prerequisites

Before enabling OIDC in any `bootstrap/*/account` root, verify that GitHub issues the [immutable subject format](../modules/platform_github_iam/README.md#oidc-trust-selection) for the repository. Use the same verified repository metadata in each OIDC-enabled account root. The [reconciliation workflow](../.github/workflows/reconcile-workload-account.yml) reads the corresponding GitHub context fields automatically. For local bootstrap, replace all four example values.

| Terraform input | GitHub repository metadata | Actions context | Example |
| --- | --- | --- | --- |
| `owner_github` | Owner login (organization or user) | `github.repository_owner` | `"example-org"` |
| `owner_id_github` | Numeric owner ID | `github.repository_owner_id` | `"12345678"` |
| `repo_github` | Repository name | `github.event.repository.name` | `"anchorplane"` |
| `repo_id_github` | Numeric repository ID | `github.repository_id` | `"1234567890"` |

Use exact names and quote both positive decimal IDs. The owner ID belongs to the repository owner, irrespective of who runs a workflow. The AWS account ID and `cloud_name` are separate inputs. An owner or repository rename changes the required subject even if the IDs are unchanged. Retain independent administrative access and coordinate IAM trust changes before relying on Actions.

## Clone Repository

For a new deployment, select the latest official stable release from this repository's [latest release page](https://github.com/jcub-i0/terraform-secure-baseline/releases/latest), review its release notes, and copy its exact tag into `RELEASE_TAG` below. Do not substitute a draft, prerelease, or the tip of `main`. If no official stable release is available, stop rather than silently choosing another revision. Use the source and documentation included in the selected release checkout.

Run this from the parent directory where you want a new checkout. Replace `<official-stable-release-tag>` with the selected tag. `RELEASE_TAG` is a shell variable used only by this example, not a Terraform input or GitHub setting. The destination must not already exist. This procedure creates a new checkout; it does not switch or overwrite an existing working tree.

```bash
RELEASE_TAG="<official-stable-release-tag>"

(
  if [[ -z "$RELEASE_TAG" || "$RELEASE_TAG" == "<official-stable-release-tag>" ]]; then
    printf '%s\n' 'Set RELEASE_TAG to the official stable release tag you selected.' >&2
    exit 1
  fi

  if [[ -e terraform-secure-baseline || -L terraform-secure-baseline ]]; then
    printf '%s\n' 'Destination already exists; use a separate directory without overwriting existing work.' >&2
    exit 1
  fi

  git clone --no-checkout \
    https://github.com/jcub-i0/terraform-secure-baseline.git \
    terraform-secure-baseline || exit 1

  git -C terraform-secure-baseline show-ref --verify --quiet \
    "refs/tags/${RELEASE_TAG}" || {
      printf '%s\n' 'The selected release tag was not found in the clone; stop rather than selecting another revision.' >&2
      exit 1
    }

  git -C terraform-secure-baseline checkout --detach "refs/tags/${RELEASE_TAG}" || exit 1
  release_commit="$(git -C terraform-secure-baseline rev-parse --verify HEAD)" || exit 1
  printf 'Selected release tag: %s\nResolved commit: %s\n' "$RELEASE_TAG" "$release_commit"
) && cd terraform-secure-baseline
```

Only a successful checkout changes this terminal into the new repository directory. Record the printed release tag and resolved commit with your deployment records. The commands verify that the selected tag exists locally and check out its commit; they do not inspect GitHub release status or verify publisher identity, signatures, deployment authorization, security, or completed qualification. Select the official stable release from the release page before running them. If cloning, tag lookup, or checkout fails, stop; a partial clone may remain and must be inspected separately rather than automatically deleted or reused. A missing tag is not permission to fall back to `main`, another tag, or a prerelease.

"Latest stable" guides initial selection, not every later Terraform operation. Keep an existing deployment on its selected release until an upgrade is deliberately reviewed. Do not automatically resolve a newer release during routine planning, validation, or deployment. Use the documentation, required toolchain, backend coordinates, and deployment inputs belonging to the selected release. Preserve tags and record any local modifications separately. Historical test evidence must still identify the actual implementation/validator commits and configuration that were tested; selecting a release does not rerun or re-date earlier qualification.

---

## Create Local Terraform Variable Files

The repository tracks `terraform.tfvars.example` templates instead of runtime `terraform.tfvars` files. Before running Terraform locally in a root that provides a template, copy it to `terraform.tfvars` and replace the example values with the correct deployment-specific configuration:

```bash
if [[ ! -e environments/dev/terraform.tfvars ]]; then
  cp environments/dev/terraform.tfvars.example environments/dev/terraform.tfvars
else
  printf '%s\n' 'Existing dev Terraform inputs retained; review them instead of overwriting.'
fi
```

Repeat this for each Terraform root you plan to deploy. The resulting `terraform.tfvars` files are ignored by Git and must not be committed. GitHub Actions receives its values separately through workflow matrices, GitHub variables, and GitHub secrets.

For local workload deployment, set `isolation_allowed` explicitly according to the approved environment policy. Do not infer a universal value from the profile or old instructions: the reusable baseline defaults to `false`, but the production environment root defaults to `true`. Workflow planning requires an explicit `ISOLATION_ALLOWED=true` or `false`.

If you omit `ec2_auto_isolation_severities` or set it to `null`, baseline uses `["CRITICAL"]`. An override must include `HIGH`, `CRITICAL`, or both. Review the response-automation contract before enabling automatic containment.

Templates contain example account IDs and names, not credentials or permission to use those accounts. Review existing backend files as well as `terraform.tfvars.example`; naming inputs do not automatically rewrite tracked backends. Preserve the one canonical `container-workloads.auto.tfvars.json` per workload and do not introduce a conflicting `ecs_services` value in another input source.

---

## Configure AWS CLI Profiles

Create or configure AWS CLI profiles for each AWS account.

Because this deployment requires switching between multiple AWS accounts, it is recommended to use **five separate terminals**, each dedicated to a specific AWS account.

This reduces the chance of applying Terraform in the wrong account and also makes environment-specific variables easier to manage.

Whenever this guide says:

```bash
export AWS_PROFILE="dev"  # Substitute the intended account profile.
```

interpret it as:

> Run the following commands from the terminal dedicated to that environment.

Set `AWS_PROFILE`, `AWS_REGION`, and `AWS_DEFAULT_REGION` explicitly in that terminal, and verify the caller with STS. Separate terminals reduce accidental context reuse but are not an authorization control.

Example profile names:

```text
control-plane
security-operations
dev
staging
prod
```

---

### Create a Profile

Use an existing organization-approved AWS CLI profile or configure the appropriate federation/assumed-role method for that account. This guide does not require new IAM user keys.

For an account whose approved bootstrap process specifically uses IAM user keys, the CLI configuration command is:

```bash
aws configure --profile dev
```

Supply the authorized account's credentials and intended default region, not root keys. For federated credentials, use that profile's supported login process instead. The rest of this guide relies on the resulting credential chain, not one particular credential source.

---

### Verify Profiles

Verify each profile before deploying:

```bash
aws sts get-caller-identity --profile control-plane
aws sts get-caller-identity --profile security-operations
aws sts get-caller-identity --profile dev
aws sts get-caller-identity --profile staging
aws sts get-caller-identity --profile prod
```

Confirm each command returns the expected AWS account ID and caller ARN. Stop on a mismatch. `EXPECTED_ACCOUNT_ID` is enforced by scripts that consume it; exporting that variable alone does not add an account assertion to every direct Terraform command.

Unless a section explicitly says migration/backend context, local examples use `AWS_REGION="$SERVICE_REGION"` and Terraform inputs with the same `primary_region`. State-root provisioning uses its own `state_region`. Plain interactive `terraform apply` below creates a fresh plan and asks for approval; it does not apply a separate earlier unsaved `terraform plan`. GitHub Actions is the supported reviewed saved-plan path described later.

---

# Phase 1 - Deploy and Migrate Control Plane State

The control-plane `state` stack creates the S3 bucket and KMS CMK used by the control-plane Terraform roots.

The initial apply must run without an active `bootstrap/control_plane/state/backend.tf`, because the backend does not exist yet. The repository instead tracks the intended post-migration configuration as:

```text
bootstrap/control_plane/state/backend.tf.migrated.example
```

Review that template before deployment and confirm its bucket, key, and region match the intended control-plane backend.

It is strongly recommended to include both the administrative Terraform IAM principal and the account root principal in `bucket_admin_principals`.

This variable identifies principals exempted from the state bucket’s policy/versioning/encryption-change denies; it does not itself grant their IAM permissions. Include the actual administrative principal. A root principal in a bucket policy is not a request to create or use root access keys. The root input rejects an empty list.

From the repository root:

```bash
export AWS_PROFILE=control-plane
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_bucket_admin_principals='["arn:aws:iam::<control-plane-account-id>:user/baseline-admin","arn:aws:iam::<control-plane-account-id>:root"]'

terraform -chdir=bootstrap/control_plane/state init
terraform -chdir=bootstrap/control_plane/state apply
```

Record the outputs, especially:

```text
tf_state_bucket_name
tf_state_bucket_arn
tf_state_bucket_cmk_arn
```

The first migration reads `tf_state_bucket_cmk_arn` from local state and passes it as `kms_key_id` for migration and immediate verification. No key export is needed for this first migration.

```bash
AWS_PROFILE=control-plane \
EXPECTED_ACCOUNT_ID="<CONTROL-PLANE-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh control-plane
```

The helper validates the AWS identity and template, creates external backups, checks the destination key, runs interactive `terraform init -migrate-state`, and verifies remote state/resource addresses. It refuses a destination object that `head-object` can read, but an access error is not independent proof that the key is unused; resolve permission ambiguity before approving migration. It requires the default workspace and compares the active backend file with the tracked template. See [state migration details](../scripts/bootstrap/README.md).

For subsequent local commands, replace each `<...-STATE-CMK-ARN>` placeholder with the full `tf_state_bucket_cmk_arn` from the selected account's state stack in the backend Region. Switch the key whenever you switch accounts. The shell passes it explicitly to `terraform init` because Terraform variable files cannot configure the backend. See [initializing an existing S3 backend](../scripts/bootstrap/README.md#initialize-an-existing-s3-backend) for a fresh checkout or a cached backend configuration change.

For an existing deployment, [prepare all writers and check object encryption](terraform-state-encryption.md) before applying the state bucket policy. An older client can fail while creating a lock even when it can still read the state.

To verify an existing control-plane migration, run the following from the repository root.

```bash
AWS_PROFILE=control-plane \
EXPECTED_ACCOUNT_ID="<CONTROL-PLANE-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
TF_VAR_tf_state_bucket_cmk_arn="<CONTROL-PLANE-STATE-CMK-ARN>" \
./scripts/bootstrap/migrate-state-stack.sh control-plane --verify-only
```

Keep the migration backups until control-plane validation and the evidence workflow both succeed.

---

# Phase 2 - Deploy Control Plane Account Stack (Skip if not using `GitHub OIDC`)

The control-plane `account` stack creates `GitHub OIDC` roles for managing control-plane resources.

The account root defaults `enable_github_oidc` to `false`. To follow the control-plane example, enable OIDC and Apply, supply the [GitHub identity inputs](#github-oidc-prerequisites) and state bucket/CMK ARNs, and use `control-plane-plan` for Plan and `control-plane` for Apply.

For more information regarding the `account` stack and `GitHub OIDC` integration, refer to the `README.md` documents, located at `bootstrap/<env>/account/README.md` and `modules/platform_github_iam/README.md`.

From the repository root:

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<CONTROL-PLANE-STATE-CMK-ARN>"
terraform -chdir=bootstrap/control_plane/account init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/control_plane/account apply
```

Record the outputs:

```text
plan_role_github_arn
apply_role_github_arn
```

Add these values to the appropriate GitHub environment variables for:

```text
control-plane-plan
control-plane
```

The control-plane `account` stack should generally be treated as manual/local-only because it creates the roles GitHub Actions uses to access the control plane.

---

# Phase 3 - Deploy AWS Organizations Structure

The `organizations` stack defines the AWS Organizations structure and centralized-security prerequisites.

The intended OU/account placement is:

```text
Root
├── Workloads
│   ├── NonProd
│   │   ├── dev
│   │   └── staging
│   └── Prod
│       └── prod
└── Security
    └── security-operations
```

Before applying this stack, ensure:

- AWS Organizations is enabled in all-features mode in the `control-plane` management account
- `security-operations`, `dev`, `staging`, and `prod` are active organization member accounts
- the intended account IDs and account names are configured correctly

This stack owns the Organization resource, OUs, and organization-level prerequisites for centralized security, including Security Hub and GuardDuty trusted access/delegated administration, GuardDuty Malware Protection trusted access, and Security Hub V2 prerequisites. It does **not** declare member-account creation or account-move resources. Arrange the existing accounts under the intended OUs and verify placement through control-plane validation.

If the Organization, OUs, or other managed resources already exist outside this Terraform state, establish the appropriate reviewed adoption/import plan first. The stack is not a discovery-only wrapper around an existing Organization, and its Organization resource has `prevent_destroy=true`. Do not blindly apply or destroy it as part of a workload deployment.

From the repository root:

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<CONTROL-PLANE-STATE-CMK-ARN>"
terraform -chdir=bootstrap/control_plane/organizations init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/control_plane/organizations apply
```

---

# Phase 4 - Deploy and Migrate Security-Operations State

The `security-operations` account uses its own two-phase state bootstrap.

Review:

```text
bootstrap/security_operations/state/backend.tf.migrated.example
```

Then apply and migrate the state stack:

```bash
export AWS_PROFILE=security-operations
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_bucket_admin_principals='["arn:aws:iam::<security-operations-account-id>:user/baseline-admin","arn:aws:iam::<security-operations-account-id>:root"]'

terraform -chdir=bootstrap/security_operations/state init
terraform -chdir=bootstrap/security_operations/state apply

EXPECTED_ACCOUNT_ID="<SECURITY-OPERATIONS-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh security-operations
```

Record:

```text
tf_state_bucket_name
tf_state_bucket_arn
tf_state_bucket_cmk_arn
```

---

# Phase 5 - Deploy Security-Operations Account Stack (Skip if not using `GitHub OIDC`)

With the [GitHub identity inputs](#github-oidc-prerequisites) and `enable_github_oidc = true`, the Security Operations example creates the GitHub OIDC provider and Plan role. Leave `enable_apply_role_github = false`. This root has no Image Publisher role. Keeping the account root separate from `security_services` protects the Plan role from routine service changes.

```bash
export AWS_PROFILE=security-operations
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<SECURITY-OPERATIONS-STATE-CMK-ARN>"
terraform -chdir=bootstrap/security_operations/account init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/security_operations/account apply
```

Record the Plan role ARN. The current Terraform Plan and Export Security Operations Evidence workflows use the `security-operations-plan` GitHub Environment.

The general-purpose Terraform Apply and Terraform Destroy workflows remain workload-scoped; centralized security services are not part of routine workload lifecycle automation.

---

# Phase 6 - Deploy Centralized Security Services

The `bootstrap/security_operations/security_services` stack configures the delegated-administrator side of the centralized security model established by the control plane.

Before applying, copy and review its variable template and confirm the centralized rollout settings. The intended centralized deployment enables:

```text
enable_securityhub_organization_configuration = true
enable_guardduty_organization_configuration    = true
enable_securityhub_v2_organization_policy      = true
```

Also configure `securityhub_cspm_account_policies` for the workload accounts that should receive central Security Hub CSPM policies. The centralized GuardDuty contract is:

```text
RUNTIME_MONITORING           = ALL
ECS_FARGATE_AGENT_MANAGEMENT = ALL
EC2_AGENT_MANAGEMENT         = ALL
EKS_ADDON_MANAGEMENT         = NONE
```

These organization settings are owned by the `security-operations` stack. Workload Terraform does not recreate them; workload stacks express cluster participation, task-execution IAM, networking, and validation expectations. Override the GuardDuty organization feature map only when the deployment intentionally requires a different organization policy.

Apply locally:

```bash
export AWS_PROFILE=security-operations
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<SECURITY-OPERATIONS-STATE-CMK-ARN>"
terraform -chdir=bootstrap/security_operations/security_services init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/security_operations/security_services plan
terraform -chdir=bootstrap/security_operations/security_services apply
```

At this stage, central Security Hub CSPM policy associations can exist before workload-local AWS Config has been deployed. AWS may report an association as pending or failed because standards cannot be enabled until Config is recording in the target account. Treat final association health as a post-workload validation condition rather than changing the deployment order.

The workload environment roots are configured to defer local Security Hub CSPM, GuardDuty, and Security Hub V2 ownership to this centralized layer.

---

# Phase 7 - Deploy and Migrate Environment State Stacks

Each workload account needs its own Terraform backend resources.

Each state stack is applied locally first, without an active `backend.tf`, and then migrated into the S3 backend it created.

Before applying, review the tracked template for each environment:

```text
bootstrap/<env>/state/backend.tf.migrated.example
```

Check the [bucket and object keys](terraform-state-encryption.md#verify-an-existing-backend) and the backend Region before migration. Each workload account has its own bucket. The state root uses `bootstrap/backend.tfstate`, the account root uses `bootstrap/account.tfstate` and the foundation uses `foundation.tfstate`. The migration helper stops if the template bucket differs from the state root's `tf_state_bucket_name` output.

It is highly recommended to add the ARNs of the administrative Terraform IAM user or role and the account root principal to `bucket_admin_principals`. Otherwise, **the ability to modify protected S3 bucket controls may be lost**.

Run these commands from the repository root.

## Dev

```bash
export AWS_PROFILE=dev
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_bucket_admin_principals='["arn:aws:iam::<dev-account-id>:user/baseline-admin","arn:aws:iam::<dev-account-id>:root"]'

terraform -chdir=bootstrap/dev/state init
terraform -chdir=bootstrap/dev/state apply

EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh dev
```

## Staging

```bash
export AWS_PROFILE=staging
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_bucket_admin_principals='["arn:aws:iam::<staging-account-id>:user/baseline-admin","arn:aws:iam::<staging-account-id>:root"]'

terraform -chdir=bootstrap/staging/state init
terraform -chdir=bootstrap/staging/state apply

EXPECTED_ACCOUNT_ID="<STAGING-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh staging
```

## Prod

```bash
export AWS_PROFILE=prod
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_bucket_admin_principals='["arn:aws:iam::<prod-account-id>:user/baseline-admin","arn:aws:iam::<prod-account-id>:root"]'

terraform -chdir=bootstrap/prod/state init
terraform -chdir=bootstrap/prod/state apply

EXPECTED_ACCOUNT_ID="<PROD-ACCOUNT-ID>" \
AWS_REGION="${STATE_REGION}" \
./scripts/bootstrap/migrate-state-stack.sh prod
```

Record each environment's state outputs:

```text
tf_state_bucket_name
tf_state_bucket_arn
tf_state_bucket_cmk_arn
```

The generated active `bootstrap/<env>/state/backend.tf` files are ignored by Git. The tracked `backend.tf.migrated.example` files remain the source templates for new deployments and clean GitHub runners.

---

# Phase 8 - Deploy Environment Account Stacks (Skip if not using `GitHub OIDC`)

Each workload `account` stack creates the GitHub OIDC execution roles used by GitHub Actions for that environment. When image publication is enabled, the stack creates three distinct authorities: a Plan role, an Apply role, and an Image Publisher role.

Supply the [GitHub identity inputs](#github-oidc-prerequisites) in each workload account root. The standard workflows use these subjects.

| Role | Primary purpose | Trust model |
| --- | --- | --- |
| Plan role | Terraform planning and validation/evidence operations | `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<env>-plan` |
| Apply role | Apply reviewed workload plans | `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<env>` |
| Image Publisher role | Publish/query application images in the environment ECR registry | `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/<branch>` |

Configure `environment_apply_github` to match `<env>`. If it is null, the module uses branch subjects instead, which do not match the protected Apply job.

The Image Publisher role is not an application deployment role. It does not receive broad ECS, IAM, Terraform state, or administrator permissions.

Run the account stack from the repository root for each workload environment:

## Dev

```bash
export AWS_PROFILE=dev
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"
terraform -chdir=bootstrap/dev/account init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/dev/account apply
```

## Staging

```bash
export AWS_PROFILE=staging
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_tf_state_bucket_cmk_arn="<STAGING-STATE-CMK-ARN>"
terraform -chdir=bootstrap/staging/account init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/staging/account apply
```

## Prod

```bash
export AWS_PROFILE=prod
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"
export TF_VAR_tf_state_bucket_cmk_arn="<PROD-STATE-CMK-ARN>"
terraform -chdir=bootstrap/prod/account init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/prod/account apply
```

Record the role outputs:

```text
plan_role_github_arn
apply_role_github_arn
image_publisher_role_github_arn
```

The Plan and Apply role ARNs belong in the corresponding GitHub Environments. The Image Publisher role ARN belongs in the matching `*-plan` environment because `Deploy Application` uses that environment only to resolve configuration before its publisher job assumes the branch-trusted role.

For more detail, see `bootstrap/<env>/account/README.md` and `modules/platform_github_iam/README.md`.

# Phase 9 - Configure GitHub Environment Variables (Skip if not using `GitHub OIDC`)

Workload Terraform uses paired GitHub Environments for Plan and Apply:

| Plan environment | Apply environment |
| --- | --- |
| `dev-plan` | `dev` |
| `staging-plan` | `staging` |
| `prod-plan` | `prod` |

Set the GitHub Environment variable `TF_STATE_BUCKET_CMK_ARN` to the full `tf_state_bucket_cmk_arn` output for the account in each row above, on **both** sides of the pair. Set it separately in `control-plane-plan` and `security-operations-plan` for their respective administrative accounts. Plan and evidence jobs need the correct key even when no Apply job runs.

At minimum, each workload `*-plan` environment must provide the values required by the workload plan path, including `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME`, `PLAN_ROLE_GITHUB_ARN`, `DEPLOYMENT_PROFILE`, and the other Terraform inputs used by that environment. `DEPLOYMENT_PROFILE` is required and must resolve to one of `production`, `development`, or `minimal`; the Plan path fails closed when it is missing or invalid.

Each protected Apply environment provides the Apply-specific values including `APPLY_ROLE_GITHUB_ARN`. Shared values such as `ACCOUNT_ID`, `PRIMARY_REGION`, `CLOUD_NAME`, `TF_STATE_BUCKET_ARN`, and `TF_STATE_BUCKET_CMK_ARN` must remain synchronized across each Plan/Apply pair.

For strict post-apply validation, the [reconciliation Apply job](../.github/workflows/reconcile-workload-account.yml) reads the state root's object key and backend Region from `bootstrap/<env>/state/backend.tf.migrated.example`. It uses `TF_STATE_BUCKET_ARN` and `TF_STATE_BUCKET_CMK_ARN` from the protected Apply environment. Neither the object key nor the backend Region needs a separate GitHub variable. `PRIMARY_REGION` selects the service Region.

Apply, Destroy and workload-account reconciliation compare the state CMK ARN with the saved plan's metadata. If the key changes or the comparison fails, correct the environment settings and generate a fresh plan for review. Never edit the artifact to match the new settings.

For application image publication, configure these variables in the matching workload `*-plan` environment:

```text
ACCOUNT_ID
PRIMARY_REGION
CLOUD_NAME
IMAGE_PUBLISHER_ROLE_GITHUB_ARN
BRANCHES_IMAGE_PUBLISHER_GITHUB
```

`BRANCHES_IMAGE_PUBLISHER_GITHUB` is a JSON array of allowed branch names, for example:

```json
["main"]
```

The `Deploy Application` publisher job deliberately does **not** declare a GitHub `environment:`. The Image Publisher IAM trust policy uses branch-based OIDC subjects such as `repo:<owner>@<owner-id>/<repo>@<repo-id>:ref:refs/heads/main`; attaching a GitHub Environment to that job would change the OIDC subject and break the trust contract.

The release/PR job is a separate authority. It receives GitHub repository write permissions (`contents: write` and `pull-requests: write`) but no AWS credentials and no `id-token`. The repository must allow GitHub Actions to create pull requests if automatic release-PR creation is desired.

Workload Plan environments also require an explicit `ISOLATION_ALLOWED` value of exactly `true` or `false`. Select this value deliberately for each deployment; repository documentation is not evidence of the live GitHub Environment variable settings. The protected Apply job consumes the reviewed saved plan and does not re-resolve this input.

For v1.12.0, workload `<env>-plan` settings also support
`ADDITIONAL_INTERFACE_ENDPOINT_SERVICES`: JSON `[]` by default, or
`["bedrock-runtime"]` to add the approved private service endpoint. Both Terraform
Plan and Apply's internal Plan job forward this value; protected Apply uses its
saved plan. See [opt-in configuration and upgrade](#v1120-opt-in-configuration-and-upgrade)
for usage, cost and configuration precedence.

Workload plan-producing jobs also read optional `MAIN_VPC_CIDR`, `RDS_INSTANCE_CLASS`, [`RDS_ENGINE_VERSION`](#postgresql-version-override), `ALB_CERTIFICATE_ARN`, and `ALB_INGRESS_CIDRS`. The workflow exports the supplied values to the corresponding Terraform inputs. Keep these consistent across normal Apply, standalone Plan, and Destroy; in particular, a custom-CIDR deployment must not be destroyed using a reconstructed default configuration. `ALB_INGRESS_CIDRS` is a JSON array, not a shell list. With no supplied CIDR override, the baseline default is `10.0.0.0/16`.

Secrets may include `ABUSEIPDB_API_KEY`. Keep all account IDs, role ARNs, region values, state settings, and deployment-profile choices aligned with the target environment. Do not publish secret input values or binary plans as public documentation evidence.

# Phase 10 - Deploy Environment Baseline

After setting necessary variables for the workload environments (see `environments/<env>/variables.tf`), deploy each environment from the `environments/<env>` directory.

> If using `GitHub OIDC`, be sure to add the `apply_role_github_arn` output value to each environment's `bucket_admin_principals` variable.

You can deploy through GitHub Actions once OIDC roles and GitHub environment variables are configured or you can deploy locally if not.

When the `Terraform Apply` workflow is used, it does not immediately run `terraform apply`. It first:

1. runs the Plan job through `<env>-plan` and the Plan role;
2. publishes the readable plan and uploads the saved plan artifact;
3. waits for approval on the protected `<env>` environment;
4. verifies the plan metadata and checksum; and
5. applies the exact saved plan through the Apply role.

The optional `reconcile_workload_account` input starts the plan-first reconciliation workflow after a successful baseline apply.

Normal production operation must keep `production_retirement_mode = false`. Intentional production teardown uses a separate staged retirement procedure before the Destroy workflow is allowed to remove the workload. Do not switch a production workload to a cheaper deployment profile in order to bypass lifecycle protection.

For the canonical production retirement procedure, see:

```text
docs/production-retirement.md
```

Before applying, review the environment's profile settings:

```hcl
deployment_profile = "development"
egress_mode        = "auto"
```

The effective settings are exposed as Terraform outputs after deployment.

## PostgreSQL version override

Leave the version unset to use the [database module's default](../modules/database/README.md#postgresql-version-selection) of PostgreSQL `17.10` in any profile. To create a PostgreSQL 16 instance and let RDS choose the minor release, use the setting for your deployment method.

| Deployment method | PostgreSQL 16 example |
| --- | --- |
| Local workload `.tfvars` file | `rds_engine_version = "16"` |
| Local shell | `export TF_VAR_rds_engine_version="16"` |
| GitHub Actions | Set the GitHub Environment variable `RDS_ENGINE_VERSION` to `16` in `dev-plan`, `staging-plan`, or `prod-plan` for the target workload. Enter a single line without quotes. |

Standalone Plan, the Plan job in Apply, and both Destroy planning jobs export `TF_VAR_rds_engine_version` only when `RDS_ENGINE_VERSION` is nonempty. Protected Apply uses the saved plan. Local shell settings do not carry over to Actions. Keep the same override through retirement and destroy.

For a local deployment, run the commands for your environment from the repository root.

## Dev

```bash
export AWS_PROFILE=dev
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"
terraform -chdir=environments/dev init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=environments/dev plan
terraform -chdir=environments/dev apply
```

## Staging

```bash
export AWS_PROFILE=staging
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<STAGING-STATE-CMK-ARN>"
terraform -chdir=environments/staging init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=environments/staging plan
terraform -chdir=environments/staging apply
```

## Prod

```bash
export AWS_PROFILE=prod
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<PROD-STATE-CMK-ARN>"
terraform -chdir=environments/prod init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=environments/prod plan
terraform -chdir=environments/prod apply
```

Workload outputs include log-read policy names for optional customer-managed workforce access, but the baseline's Identity Center stack no longer consumes those outputs.

If using GitHub OIDC, the account reconciliation helper later reads `lambda_cmk_arn` and `secrets_manager_cmk_arn` directly from the workload Terraform state. Those CMK values do not need to be copied manually.

Also confirm the effective profile outputs:

```text
deployment_profile
egress_mode
effective_egress_mode
effective_cloudwatch_retention_days
effective_enable_config
effective_enable_rules
effective_backup_enabled
effective_backup_schedule
effective_delete_backups_after_days
effective_inspector_enabled
effective_manage_securityhub_cspm_locally
effective_manage_guardduty_locally
effective_manage_securityhub_v2_locally
ecs_cluster
guardduty_ecs_runtime_coverage_notification
primary_region
network_topology
rds_configuration
backup_vault_configuration
restore_testing
lifecycle_protection
```

These outputs confirm how profile defaults and explicit overrides resolved for the environment. In the centralized deployment, the three `effective_manage_*_locally` security-service outputs should be `false`.

This command shows the engine and full version recorded in the dev workload's Terraform state after deployment.

```bash
terraform -chdir=environments/dev output -json rds_configuration | jq '{engine, engine_version_actual}'
```

For a PostgreSQL 16 deployment, expect `engine` to be `postgres` and `engine_version_actual` to start with `16.`. To compare state with the running instance, see [scoped read-only RDS inspection](validation-checklist.md#scoped-read-only-rds-inspection).

### v1.12.0 opt-in configuration and upgrade

v1.12.0 preserved the opt-out defaults for existing
v1.11.1 configurations. No new settings are required unless an application needs
one of the following capabilities. Review your actual state-backed plan; this
compatibility contract does not promise a no-change plan for every deployment.
Historical test results and exceptions are recorded in the
[v1.12.0 release notes](../CHANGELOG.md#v1120--application-runtime-extensibility).

For task IAM and container health, add either or both optional fields to the
existing service entry in `environments/<env>/container-workloads.auto.tfvars.json`.
This JSON is a **service-object fragment**, not a replacement for the full file:

```json
{
  "task_role_managed_policy_arns": [
    "arn:aws:iam::123456789012:policy/application/ApprovedAccess"
  ],
  "health_check": {
    "command": ["CMD", "/app/healthcheck"],
    "interval": 30,
    "timeout": 5,
    "retries": 3,
    "start_period": 10
  }
}
```

- Replace the policy ARN with an existing approved AWS-managed or same-account
  customer-managed policy in the active partition. Terraform attaches it only to
  the application task role. Application owners provision/review policy documents,
  resource grants and effective authorization separately; the IAM validator checks
  exact attachment inventory. Leave the set empty if no application AWS access is needed.
- Replace `/app/healthcheck` with an executable actually included in the image,
  returning 0 for the intended healthy state. `CMD` requires an executable and
  optional arguments; `CMD-SHELL` requires exactly one nonempty shell command after
  the marker, and a usable shell in the image. All elements must be nonempty.
  Whole-number limits/defaults are interval 5–300/30 seconds, timeout 2–60/5
  seconds, retries 1–10/3, and start period 0–300/0 seconds.
- `health_check = null` (or omission) omits task-definition `healthCheck`. Enabling
  or changing it creates a task-definition change. It does not replace ALB checks,
  service deployment grace, or GuardDuty status. The tracked dev sample includes
  a `busybox wget` check for its example image; adapt it before selecting your image.
- `image_digest = null` still creates neither task-role attachments nor the service
  runtime. Select a published immutable digest through the existing release flow
  when ready; adding these fields alone does not deploy an application.

Optional endpoints are a separate **workload-root input**, not a service field.
For a local planning session, with the correct initialized root and credentials:

```bash
export TF_VAR_additional_interface_endpoint_services='["bedrock-runtime"]'
terraform -chdir=environments/dev plan
```

Persist the approved choice in your normal environment configuration or supply
it consistently for every plan. For GitHub workflows set
`ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` to the JSON text `["bedrock-runtime"]`
where the workload `<env>-plan` Environment resolves its variables. Both standalone
Terraform Plan and Terraform Apply's internal Plan job pass that setting as
`TF_VAR_additional_interface_endpoint_services`, defaulting to `[]`.
The protected Apply job uses the saved plan. Terraform tfvars and explicit CLI
arguments can override `TF_VAR_*`; avoid conflicting sources and verify the plan.

`bedrock-runtime` is the only approved addition: default inventory is 16 mandatory
Interface Endpoints, enabled inventory is 17. Private DNS, endpoint-private subnets,
shared endpoint SG and TLS access reuse the existing network controls. Enabling
it adds endpoint/AZ hourly and data-processing costs. It grants no model/API
permissions and supplies no application-specific endpoint policy. Private DNS/TLS
success is not successful model inference. Review regional service availability
and the network and application authorization requirements independently.

When upgrading or changing opt-ins:

1. Keep the selected revision, backend and effective inputs consistent with the
   reviewed plan. No feature-specific state move is required by these additions.
2. Review policy attachment additions/removals and health-driven task-definition
   changes. Removing a policy revokes its attachment; changes to an external
   managed policy's contents are not detected by attachment inventory equality.
3. Review the endpoint set: changing `["bedrock-runtime"]` to `[]` removes the
   optional endpoint. Do not omit a previously enabled CI variable unintentionally.
4. After an authorized deployment, run the existing IAM, ECS runtime and endpoint
   validators plus the full baseline suite. Retain healthy-task and zero-capacity
   skip counts separately. New customer authorization and application behavior
   need evidence from the deployed policy and application.

### v1.13.0 opt-in configuration and upgrade

The [v1.13.0 release notes](../CHANGELOG.md#v1130--recovery-assurance--edge-protection)
describe recovery assurance and edge protection. The new options below are workload-root Terraform inputs
(`environments/<env>`), **not** fields within `ecs_services`. Each enabled
ingress ALB still requires a deployed digest-pinned service, an ACM certificate,
and allowed HTTPS CIDRs.

For example, a reviewed **non-production** environment may explicitly opt into
ALB access logs and Count-mode WAF:

```hcl
alb_access_logs_enabled        = true
alb_access_logs_retention_days = 30
waf_enabled                    = true
waf_mode                       = "count"
waf_rate_limit_requests        = null
waf_sampled_requests_enabled   = false
```

For a deployable ingress ALB, access logging defaults **on** in production and
**off** in development and minimal profiles. Log delivery is best-effort, and
S3 Lifecycle expiration is not immutable retention.

WAF adds charges and requires an ALB. If you omit `waf_enabled` or set it to
`null`, the [ALB module](../modules/application_load_balancer/README.md) uses
`false` in every profile. **If WAF was enabled, Terraform then plans to remove
the managed web ACL and its association.**

With WAF enabled, omitting `waf_mode` or setting it to `null` selects `"count"`,
even if you previously used `"enforce"`. Count mode observes managed-rule matches
without group-level blocking. Switch to `"enforce"` only after reviewed traffic
tests. The module disables request sampling if you omit
`waf_sampled_requests_enabled` or set it to `null`.

Private RDS Restore Testing runs automatically when effective AWS Backup is
enabled under the production profile. Non-production opt-in requires both
`backup_enabled=true` and `restore_testing_enabled=true`; scheduled restores
can incur ongoing costs. Optional synthetic SQL qualification additionally
requires `restore_validation_enabled=true`, a reviewed read-only Secrets
Manager credential ARN, and its Lambda packaging prerequisites. It is **off**
by default and is not proof of application-level recoverability. See the
[Backup module](../modules/backup/README.md) and the
[Restore Validation module](../modules/restore_validation/README.md).

The `environments/dev` root's implicit `deployment_profile` default changed
from `production` in v1.12.0 to `development` in v1.13.0. This
is intentional for new dev environments. An existing dev deployment that
relied on the previous default must explicitly choose its prior profile before
planning: otherwise AZ topology, egress, Backup, RDS resilience, and deletion
protections can change. Workload GitHub Actions Plan already requires an explicit
`DEPLOYMENT_PROFILE` setting.

Before upgrading, review a saved plan for newly enabled resources, permissions,
schedule/cost changes, log bucket lifecycle, and WAF protection settings. No
feature-specific state migration is intended. After deployment, run the workload
validation suite and review the recovery, log delivery and WAF settings you enabled.

### Optional ECS/Fargate Application Runtime

Choose the deployment path that matches how the application runs.

- **Standalone jobs.** Follow the [synthetic application runbook](../applications/synthetic/dev/README.md). The dev inventory declares separate private job networks and one shared repository. After foundation deployment, pass the selected `ecs_job_foundations` entries as `foundations` with one image digest. Start with `synthetic-version` to check the client without credentials. Include a restricted secret ARN only if deploying `synthetic-db` for the TLS query. Review one `ecs_job_launches` entry and submit its `run_task` object to ECS. Neither job needs a service release PR.
- **Application-owned long-running service.** Follow the [independent HTTP service runbook](../applications/synthetic/dev/SERVICE.md). Pass the selected `ecs_service_foundations` entry, publish a separate HTTP image and deploy through application Terraform. Include the reviewed service ARN in the expected application inventory for baseline validation.
- **Foundation-managed long-running service.** Follow the canonical configuration and release instructions below when the foundation owns the service lifecycle. EC2 remains available for host-based workloads.

The foundation reads the shared workload configuration from the tracked inventory. For scheduled runs, [set `job_schedules` in the application](../applications/synthetic/dev/README.md#choose-schedules-for-deployed-jobs). It defaults to `{}`. Provision each schedule disabled, verify the manual run, then [activate and observe the schedule](../applications/synthetic/dev/README.md#activate-and-verify-one-schedule). Keep every desired schedule key on subsequent plans, even while disabled.

```text
environments/<env>/container-workloads.auto.tfvars.json
```

Keep all foundation-managed long-running services in one `ecs_services` map. Baseline derives the ECR, IAM, ALB, security policy and ECS service inputs. Merge the examples below into your inventory, preserving existing repositories, services, `ecs_job_networks`, `ecs_job_handoffs` and the optional `ecs_job_handoff`.

A service can be **registered but unreleased** by setting its digest to `null`:

```json
{
  "repositories": {},
  "ecs_services": {
    "api": {
      "repository_name": "api",
      "image_digest": null,
      "container_port": 8080,
      "cpu": 256,
      "memory": 512,
      "desired_count": 3
    }
  }
}
```

With `image_digest = null`, Terraform retains/creates the service-required ECR repository but does not create the per-service ECS runtime: no ECS service, task definition, per-service task/execution roles, task security group, application log group, Application Auto Scaling target/policy, or ECS operational alarm is materialized. This allows ECR to exist before the first application image is published without introducing a separate Terraform state or a second service map.

**Application task-role policies are optional.** The baseline creates an ECS application task role for each deployable service, but it does **not** create arbitrary application-specific IAM managed policies. The user does not need a policy ARN for the first baseline apply: `task_role_managed_policy_arns` defaults to `[]`, and `image_digest = null` creates neither an ECS task role nor any policy attachments.

When an application needs AWS API permissions, the application owner first defines and provisions a least-privilege customer-managed policy (for example, in application-owned Terraform), or selects an appropriate AWS-managed policy. The owner then supplies its ARN in the **same** `ecs_services` entry, alongside the published non-null image digest, and reviews the resulting Terraform plan. For example: `"task_role_managed_policy_arns": ["arn:aws:iam::<workload-account-id>:policy/<application-policy>"]`. Customer-managed policies must belong to the workload account; ARNs must be known at plan time, and policies must exist by attachment time. The baseline only attaches the explicitly selected ARNs to the **application task role**, not the ECS execution role. Its IAM validator checks the exact attachment inventory, not effective policy permissions.

**ECS startup-secret KMS permissions are separate.** Leave `task_execution_kms_key_arns` unset (default `[]`) unless an ECS-native `secrets_manager_secrets` or `ssm_parameters` reference needs the **execution role** to decrypt data encrypted with a customer-managed KMS key. Do not list every CMK created by the baseline. Image pulls and normal CloudWatch log delivery do not require this field; AWS SDK calls made by the running application use its **task role** instead. For a Secrets Manager reference, identify the secret's configured key using the read-only CLI command below, then resolve a returned key ID or alias to its ARN when necessary:

```bash
aws secretsmanager describe-secret \
  --secret-id "<secret-arn>" \
  --query 'KmsKeyId' --output text --no-cli-pager

aws kms describe-key \
  --key-id "<customer-managed-key-id-or-alias>" \
  --query 'KeyMetadata.Arn' --output text --no-cli-pager
```

Use the intended account/profile and Region. For SSM SecureString, inspect the parameter's configured KMS key instead. If no customer-managed key is used for startup secret retrieval, leave the set empty. A `kms:Decrypt` IAM grant does not override the key policy or guarantee successful decryption.

The shipped `test` entries are registered-but-unreleased with `image_digest=null`, including production. The production sample retains `desired_count=3` for a later release, but a fresh baseline apply does not start those tasks. Select an actual published digest through the reviewed application release path before claiming live ECS/ALB coverage.

### GuardDuty Fargate Runtime Monitoring

Set `enable_fargate_runtime_monitoring` at the workload root. For example, to monitor Fargate services and standalone jobs while keeping the other `minimal` defaults, use these Terraform inputs.

```hcl
deployment_profile                = "minimal"
enable_fargate_runtime_monitoring = true
```

The supplied GitHub Plan and Apply workflows pass `deployment_profile` but do not forward a dedicated GitHub variable for this override.

Check `ecs_cluster.guardduty_fargate_runtime_monitoring_enabled` for the effective value. With `true`, expect `GuardDutyManaged=true` and a pull grant for the regional `aws-guardduty-agent-fargate` repository on each foundation-managed service execution role. With `false`, expect `GuardDutyManaged=false` and no agent grant. Application image grants and centralized GuardDuty settings remain unchanged.

After changing enrollment, refresh the [foundation handoffs](ecs-runtime-design.md#cluster-enrollment-intent) for independently managed jobs and services so application owners can update their execution roles.

The private prerequisites remain Terraform-owned:

```text
ECS task SG
  +-- HTTPS -> ecr.api / ecr.dkr Interface Endpoints
  +-- HTTPS -> S3 prefix-list path through the S3 Gateway Endpoint
  +-- HTTPS -> guardduty-data Interface Endpoint
```

The Terraform task definition remains application-only. GuardDuty service-manages the runtime agent injected into protected tasks. Live ECS may report that container as `aws-gd-agent` or an AWS-generated `aws-guardduty-agent-<suffix>` name.

A new protected service deployment should receive Runtime Monitoring instrumentation once the centralized GuardDuty policy, task execution IAM, networking, and cluster tag are in place. Existing tasks are not silently retrofitted, so adopting Runtime Monitoring for an already-running service requires one deliberate new deployment. Terraform does not permanently force a deployment on every apply.

After deployment, `validate-ecs-runtime.sh` checks the live cluster tag. For protected running tasks in foundation-managed services, it verifies the injected agent, application container, and `AUTO_MANAGED`, `HEALTHY` coverage with no unresolved issues. When monitoring is disabled, the validator accepts an absent coverage record or a matching record with Fargate management type `DISABLED`.

### Optional ECS scaling and deployment health

A deployable service remains fixed-count when `scaling` is omitted or `null`; Terraform owns `desired_count` exactly. To enable Application Auto Scaling, add a `scaling` object. The configured `desired_count` then becomes bootstrap capacity and must be within the configured min/max range; Application Auto Scaling owns subsequent live desired-count changes.

Example **development** scaling configuration. Replace the digest placeholder with an actual published 64-character lowercase hexadecimal digest. For production, use at least two for the fixed count or scaling minimum, with bootstrap capacity inside the bounds:

```json
{
  "repositories": {},
  "ecs_services": {
    "api": {
      "repository_name": "api",
      "image_digest": "sha256:<64-lowercase-hex-characters>",
      "container_port": 8080,
      "cpu": 256,
      "memory": 512,
      "desired_count": 1,
      "scaling": {
        "min_capacity": 1,
        "max_capacity": 2,
        "cpu_target_percent": 50,
        "memory_target_percent": 60,
        "scale_in_cooldown_seconds": 60,
        "scale_out_cooldown_seconds": 60
      },
      "deployment": {
        "minimum_healthy_percent": 100,
        "maximum_percent": 200,
        "health_check_grace_period_seconds": 120
      }
    }
  }
}
```

At least one target-tracking metric must be configured when `scaling` is non-null. CPU and memory targets may be used independently or together. `alb_requests_per_target` is also supported, but only for a service that configures `ingress`; its resource label is derived from Terraform-owned ALB/target-group identities. The baseline retains the target-tracking-only scaling contract.

Terraform-owned operational alarms are separate from AWS-managed target-tracking alarms. When Container Insights is enabled, each deployable foundation-managed service receives a task-deficit alarm. Each deployable foundation-managed ingress service receives an ALB unhealthy-target alarm. Both notify the SecOps SNS topic on ALARM and OK transitions.

For a foundation-managed long-running service, release a new image in this order.

```text
registered ecs_services entry (image_digest = null or previous digest)
  -> Deploy Application
  -> resolve repository + platform from tracked canonical config
  -> build image
  -> push to ECR with the dedicated Image Publisher OIDC role
  -> resolve and re-check authoritative ECR sha256 digest
  -> release/PR job updates only ecs_services.<service>.image_digest
  -> automated release PR
  -> human review and merge
  -> run Terraform Apply separately
  -> internal Apply-workflow Plan creates the saved binary plan
  -> protected approval
  -> verify checksum/metadata and apply the exact reviewed plan
  -> ECS convergence
  -> workload validation/evidence
```

`Deploy Application` does **not** merge the release PR, invoke Terraform Apply, wait for ECS convergence, or run the workload evidence workflow. Those remain separate reviewed stages.

Terraform never builds or pushes application images. The deployed task definition uses only an immutable digest reference:

```text
<repository_url>@sha256:<digest>
```

The publisher job has AWS OIDC/ECR authority and only `contents: read`. The release/PR job has GitHub repository write authority but no AWS credentials or OIDC token. This keeps image publication authority separate from source-control mutation authority.

Build contexts supplied to `Deploy Application` must resolve inside the checkout. The workflow installs the Amazon ECR Docker credential helper in the publisher job. The publication script uses a temporary helper-only Docker configuration for the push, disables the helper’s token-file cache, and removes that temporary directory on normal exit/failure. It does not use `docker login`; this does not erase unrelated credentials already present in a local Docker configuration, and abrupt process/host termination is not guaranteed to execute cleanup.

Local publication requires `docker-credential-ecr-login` and an explicit `--region` or `AWS_REGION`; a named `--profile` is exported for helper use. See [deployment scripts](../scripts/deployment/README.md) for the supported inputs and boundaries. Publication success is not proof of ECS deployment.

For a deployable service, Fargate tasks run in compute-private subnets with `awsvpc`, no public IP, per-service task security groups, separate task execution/application task roles, deployment circuit breaking, and automatic rollback. Per-service application log groups use `/aws/ecs/<name-prefix>/<service>`. The cluster module owns `/aws/ecs/containerinsights/<cluster-name>/performance` when Container Insights is enabled; both log types use the effective CloudWatch retention policy and workload logs CMK where applicable.

When ingress is configured, also provide `alb_certificate_arn` and at least one `alb_ingress_cidrs` value. Each deployable ingress service supplies a unique listener-rule priority and at least one host-header or path-pattern condition. The shared ALB’s client listener is HTTPS-only and defaults to `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09` unless overridden. Its target groups and health checks use **HTTP** to tasks; this is not end-to-end TLS. The certificate must be in `primary_region`, and baseline supplies the exact ingress-public subnet set.

# Phase 11 - Reconcile Environment Account Stacks (Skip if not using `GitHub OIDC`)

After applying or rebuilding the foundation, use `workload_state=deployed` (the default). Reconcile the current Lambda and Secrets Manager CMKs into the GitHub Plan and Apply policies in `bootstrap/<env>/account`. If the foundation has already been destroyed, use the [post-destroy procedure](../scripts/bootstrap/README.md#after-a-foundation-destroy) instead.

## GitHub Actions

The `Reconcile Workload Account` workflow supports:

```text
plan-only
plan-and-apply
```

`plan-only` generates the reconciliation plan, publishes the readable output, and uploads the saved plan artifact without starting an Apply job.

`plan-and-apply` generates the plan first, then pauses on the protected `dev`, `staging`, or `prod` environment. After approval, the Apply job downloads and verifies the exact saved plan, applies it through the GitHub Apply role, and runs strict workload bootstrap validation.

The plan is generated through the matching `*-plan` environment. Both the Plan and Apply environments must contain the same generic `ACCOUNT_ID` for the target AWS account.

Selecting `reconcile_workload_account=true` on `Terraform Apply` requests `plan-and-apply` in deployed mode. A standalone `plan-only` run cannot be promoted to Apply in a later run. Review the new plan generated by `plan-and-apply`.

## Local Execution

Both reconciliation commands initialize the foundation and account backends with the exported state CMK ARN. Use the same ARN for plan and apply. Regenerate and review any plan created before a backend change.

The helper uses Terraform's normal variable-loading behavior for the account stack, including `terraform.tfvars`, `*.auto.tfvars`, exported `TF_VAR_*` variables, defaults, and optional `--var` or `--var-file` arguments. In deployed mode it overrides only `lambda_cmk_arn` and `secrets_manager_cmk_arn` with the current workload outputs.

For an exact plan review across two local invocations, save the plan explicitly with `--plan-file`, then apply that same file with `--apply-plan`. `AWS_REGION` is required and must match the planned service `primary_region`; it need not match the separately resolved state backend region.

For [workload account reconciliation](../scripts/bootstrap/README.md#github-identity-for-reconciliation), Actions provides the four GitHub identity inputs and checks the saved plan against the runner. Locally, keep the account Terraform inputs in place and export these independent checks before both commands for your environment.

```bash
export EXPECTED_GITHUB_REPOSITORY="<owner>/<repo>"
export EXPECTED_GITHUB_REPOSITORY_OWNER_ID="<owner-id>"
export EXPECTED_GITHUB_REPOSITORY_ID="<repo-id>"
```

Preserve the account’s existing role enablement and branch inputs, especially `enable_image_publisher_role_github` and `branches_image_publisher_github`. The GitHub reconciliation workflow supplies publisher settings explicitly; a local run uses the actual local Terraform inputs. It must not accidentally disable the publisher role. The strict bootstrap validator checks publisher trust and ECR policy when the role is present; the old manual-only limitation no longer applies.

### Dev

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>"
umask 077
DEV_RECONCILIATION_DIR="$(mktemp -d)"
DEV_RECONCILIATION_PLAN="${DEV_RECONCILIATION_DIR}/account-reconciliation.tfplan"

AWS_PROFILE=dev \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh dev \
  --plan-file="${DEV_RECONCILIATION_PLAN}"

AWS_PROFILE=dev \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh dev \
  --apply-plan="${DEV_RECONCILIATION_PLAN}"
```

### Staging

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<STAGING-STATE-CMK-ARN>"
umask 077
STAGING_RECONCILIATION_DIR="$(mktemp -d)"
STAGING_RECONCILIATION_PLAN="${STAGING_RECONCILIATION_DIR}/account-reconciliation.tfplan"

AWS_PROFILE=staging \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<STAGING-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh staging \
  --plan-file="${STAGING_RECONCILIATION_PLAN}"

AWS_PROFILE=staging \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<STAGING-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh staging \
  --apply-plan="${STAGING_RECONCILIATION_PLAN}"
```

### Prod

```bash
export TF_VAR_tf_state_bucket_cmk_arn="<PROD-STATE-CMK-ARN>"
umask 077
PROD_RECONCILIATION_DIR="$(mktemp -d)"
PROD_RECONCILIATION_PLAN="${PROD_RECONCILIATION_DIR}/account-reconciliation.tfplan"

AWS_PROFILE=prod \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<PROD-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh prod \
  --plan-file="${PROD_RECONCILIATION_PLAN}"

AWS_PROFILE=prod \
AWS_REGION="${SERVICE_REGION}" \
EXPECTED_ACCOUNT_ID="<PROD-ACCOUNT-ID>" \
./scripts/bootstrap/reconcile-workload-account.sh prod \
  --apply-plan="${PROD_RECONCILIATION_PLAN}"
```

The simpler `--apply` mode remains available. It generates a plan, displays it, asks for confirmation, and applies that plan within the same invocation. A separate earlier plan-only run is not reused unless `--plan-file` and `--apply-plan` are used.

Use `--var-file <path>` when account inputs are stored in a custom variable file that Terraform would not auto-load. Relative paths are resolved from the selected `bootstrap/<env>/account` directory. Do not combine `--apply-plan` with `--var` or `--var-file`; the reviewed saved plan already contains the resolved input values.

Saved Terraform plan files may contain sensitive configuration values. Store local plan files securely and remove them after the apply and validation complete.

---

# Phase 12 - Deploy IAM Identity Center

The Identity Center stack is deployed from the control plane and manages workforce access to both workload accounts and the centralized security-operations account.

The stack requires two Terraform inputs.

```text
identity_center_workloads
identity_center_secops
```

The workload map contains `dev`, `staging`, and `prod`. Each workload receives `SecOps-Operator` access for the approved rollback workflow. The security-operations object enables `SecOps-Administrator`. Customers manage users and group membership.

The Identity Center root defaults `enable_account_admin` to `null`, which the module treats as `false`. Set it to `true` in private inputs to grant or retain [workload administration](../bootstrap/control_plane/identity_center/README.md#enable_account_admin). Each configured workload then receives a separate administrator group with account-wide `AdministratorAccess` and one-hour sessions. Omitting a previously enabled flag or setting it to `null` or `false` plans removal of that access.

For the standalone Plan workflow, keep the `control-plane-plan` GitHub Environment variables consistent with the deployment inputs. `ENABLE_ACCOUNT_ADMIN` falls back to `false` when unset.

```text
IDENTITY_CENTER_WORKLOADS
IDENTITY_CENTER_SECOPS
ENABLE_ACCOUNT_ADMIN
```

For local deployment, create `bootstrap/control_plane/identity_center/terraform.tfvars` from its example only when no local file already exists. Review `cloud_name` (default `anchorplane`) and set it explicitly if needed to match the workload roots; populate the workload account IDs and Regions and the security-operations account ID. Review rather than overwrite an existing configuration.

Then apply:

```bash
export AWS_PROFILE=control-plane
export AWS_REGION="$SERVICE_REGION"
export AWS_DEFAULT_REGION="$AWS_REGION"

export TF_VAR_tf_state_bucket_cmk_arn="<CONTROL-PLANE-STATE-CMK-ARN>"
terraform -chdir=bootstrap/control_plane/identity_center init \
  -backend-config="kms_key_id=${TF_VAR_tf_state_bucket_cmk_arn:?Missing state CMK ARN}"
terraform -chdir=bootstrap/control_plane/identity_center plan
terraform -chdir=bootstrap/control_plane/identity_center apply
```

Required groups include:

```text
SecOps-Operator-Dev
SecOps-Operator-Staging
SecOps-Operator-Prod
SecOps-Administrator
```

The baseline does not attach workload-created log policies to customer workforce groups through this Identity Center root. Customers are responsible for any such attachments in their own access-management configuration.

---

# Phase 13 - Validate Deployment

After deployment completes, run the validation checklist:

```text
docs/validation-checklist.md
```

For release or client-readiness evidence, use `REQUIRE_STATE_STACK_REMOTE=true` for direct bootstrap and control-plane validation. The GitHub evidence workflows set this requirement to `true` by default.

Recommended validation order:

1. Verify each migrated state stack. Repeat the example for `control-plane`, `security-operations`, `dev`, `staging` and `prod`, selecting the matching profile, expected account ID, state Region and state key together.
   ```bash
   target=dev
   AWS_PROFILE="${target}" \
   EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
   AWS_REGION="${STATE_REGION}" \
   TF_VAR_tf_state_bucket_cmk_arn="<DEV-STATE-CMK-ARN>" \
   ./scripts/bootstrap/migrate-state-stack.sh "${target}" --verify-only
   ```
2. Run the **Export Control Plane Evidence** workflow and confirm Organizations topology, account placement, delegated-administrator prerequisites, and Identity Center are green.
3. Run the **Export Security Operations Evidence** workflow and confirm Security Hub CSPM, Security Hub V2, and the centralized GuardDuty contract are green, including `RUNTIME_MONITORING = ALL`, `ECS_FARGATE_AGENT_MANAGEMENT = ALL`, `EC2_AGENT_MANAGEMENT = ALL`, and `EKS_ADDON_MANAGEMENT = NONE`.
4. Run **Export Bootstrap Evidence** and **Export Baseline Evidence** for each workload environment.
5. Confirm GitHub OIDC roles can be assumed by the applicable workflows.
6. Confirm the effective outputs reflect the profile and any explicit overrides, including nullable Backup schedule/retention and `ecs_cluster.guardduty_fargate_runtime_monitoring_enabled`.
7. Confirm egress mode behavior:
   - `network_firewall`: Network Firewall and NAT Gateway are deployed, compute private default route points to firewall endpoints.
   - `nat_only`: Network Firewall is not deployed, NAT Gateway is deployed, compute private default route points to NAT.
   - `vpc_endpoints_only`: Network Firewall and NAT Gateway are not deployed, compute private subnets have no default route.
8. Confirm dedicated endpoint private subnets exist.
9. Confirm all Terraform-managed Interface VPC Endpoints, including `guardduty-data`, are deployed into endpoint private subnets.
10. Confirm the live Interface Endpoint IDs exactly match Terraform output and exactly one `guardduty-data` endpoint exists; Runtime Monitoring must reuse it rather than introduce a duplicate endpoint/security group.
11. Confirm the S3 Gateway Endpoint is associated with the expected private route tables.
12. Confirm workload-local AWS Config and Inspector are active where expected by profile, and confirm the exact enabled/disabled AWS Backup contract with `validate-backup.sh`.
13. Confirm centralized Security Hub CSPM policy associations and effective Security Hub V2 workload policies are healthy after workload deployment.
14. Run the full 16-validator workload baseline suite, including `validate-ecr.sh`, `validate-ecs-runtime.sh`, `validate-eventbridge.sh`, and the ECS-aware `validate-iam.sh`; empty repository/service maps are valid and the environment cluster is still checked.
15. Check the [Fargate Runtime Monitoring](#guardduty-fargate-runtime-monitoring) tag and execution-role permissions against the effective setting. When enabled, confirm one `RUNNING` agent per protected running task, a valid application container, and healthy coverage. When disabled, confirm absent or `DISABLED` coverage where checked. Verify the EventBridge notification path in either case.
16. When ECS services are configured, also confirm steady state with digest-pinned images, private task networking, exact logging encryption, declared database/ALB relationships, fixed-versus-autoscaled desired-count ownership, exact scaling/deployment settings, and expected ECS operational alarms.
17. Confirm SNS subscriptions are confirmed.
18. Run separately approved Lambda behavioral tests in an appropriate test context; they are not the read-only validation suite:
    - `docs/lambda_tests/ec2_isolation.md`
    - `docs/lambda_tests/ec2_rollback.md`
    - `docs/lambda_tests/ip_enrichment.md`

---

## Review the deployment

Review each validation layer separately for the control plane, centralized security operations, workload bootstrap and workload baseline. Check warnings and skipped operations against your deployed configuration.

For a running service, check the deployed image, task placement and any load balancer targets. For the application-owned HTTP service, [verify the revision and container health](../applications/synthetic/dev/SERVICE.md#verify-the-running-service) separately from shared-cluster inventory. For a standalone job, [inspect the application container and its log stream](../applications/synthetic/dev/README.md#check-completion-and-logs). For scheduled runs, [check delivery separately](../applications/synthetic/dev/README.md#diagnose-a-missed-or-failed-run). The service inventory can be empty while a job runs.

`validate-backup.sh` can pass with warnings when a fresh environment has no restore-test jobs or no current recovery points. Check the restore schedule, completed jobs and cleanup of temporary resources separately. Verify recovered data against the application's requirements.

Use the same effective configuration for the final no-change plan as for deployment. Retirement and destructive operations require separate approval.

## Deployment Order Summary

```text
1. Bootstrap control-plane state
2. Deploy control-plane account and Organizations stacks
3. Bootstrap security-operations state and account stacks
4. Deploy security-operations/security_services
5. Bootstrap workload state and account stacks
6. Deploy workload environments
7. Reconcile workload account stacks when GitHub OIDC is enabled
8. Deploy or re-apply control-plane Identity Center
9. Run control-plane, security-operations, bootstrap, and baseline evidence workflows
```

Architecturally:

```text
control-plane -> security-operations -> bootstrap-workloads -> workloads
```

---

## GitHub Actions

After GitHub OIDC roles and environment variables are configured, CI/CD can manage normal plan/apply/destroy operations.

Expected workflows:

| Workflow | Purpose |
| --------- | --------- |
| Terraform Static Analysis | Runs static Terraform validation and scanning |
| Docs Validation | Runs documentation linting and link checks |
| Terraform Plan | Runs independent informational/review plans for workload, selected control-plane, and security-operations security-services stacks; this plan is not consumed by Terraform Apply |
| Terraform Apply | Generates its own saved binary workload plan, readable plan, metadata, and checksum; waits for protected-environment approval; verifies and applies that exact plan without replanning |
| Deploy Application | Builds/publishes an application image with the dedicated Image Publisher role, resolves the authoritative digest, and creates a one-field release PR; it does not run Terraform Apply |
| Reconcile Workload Account | Select `deployed` or `destroyed`. Use `plan-only` to inspect, or `plan-and-apply` to review, approve, apply the saved plan and validate bootstrap. |
| Terraform Destroy | Runs preflight, applicable production retirement gates and approved workload destruction. Optional account reconciliation has its own plan and approval after success. |
| Export Bootstrap Evidence | Materializes the state backend, initializes workload roots, and exports bootstrap evidence |
| Export Baseline Evidence | Exports the 16-script workload baseline evidence package |
| Export Control Plane Evidence | Materializes the control-plane state backend, initializes control-plane roots, and exports control-plane evidence |
| Export Security Operations Evidence | Validates centralized Security Hub CSPM, GuardDuty, and Security Hub V2 governance from `security-operations-plan` |

The standalone `Terraform Plan` workflow remains useful for pull requests, pushes, and independent review. `Terraform Apply` generates its own plan in the same workflow run so the protected Apply job can consume the exact artifact that was presented for approval.

Workload Plan jobs use `dev-plan`, `staging-plan`, or `prod-plan`; Apply jobs use the matching protected `dev`, `staging`, or `prod` environment. The standalone Plan workflow also uses `control-plane-plan` and `security-operations-plan` for their supported stacks. Configure `ACCOUNT_ID` in both members of each pair and configure `ISOLATION_ALLOWED` in the workload Plan environment. The workflows validate the role ARN account, the active AWS caller account, the expected account stored in saved-plan metadata, and the isolation value before planning.

Saved binary plans are short-lived artifacts because Terraform plans can contain sensitive values. Keep repository and workflow-run access limited to trusted operators.

The Destroy workflow follows the same reviewed-plan principle as Apply: it generates a readable saved destroy plan, records metadata/checksum evidence, pauses on the protected environment, verifies the exact artifact after approval, and applies that exact destroy plan without replanning.

For `prod` with `deployment_profile=production`, Destroy first requires converged Stage-1 retirement and explicit `delete_durable_retirement_data=true`. It inventories durable data, obtains the protected cleanup approval, deletes the scoped ECR images/Backup recovery points, and verifies readiness before producing the workload destroy plan.

The subsequent dependency order is:

```text
saved workload destroy plan
  -> workload destroy approval
  -> artifact verification and production readiness recheck
  -> exact workload destroy apply
```

No Identity Center cleanup job is included in the workload Destroy workflow. A later rejection does not undo prior durable-data deletion. The durable-data cleanup re-inventories its scope; it does not replay the preflight item list as a checksummed deletion artifact. The [retirement runbook](production-retirement.md) describes the complete boundaries and abort behavior.

Development/minimal teardown sets `delete_durable_retirement_data=false` and does not require production retirement mode.

Evidence jobs use Plan-role credentials and read-only validation commands. That description does not imply the IAM role has no write permissions whatsoever: Terraform planning/backend operations have their own state/lock permissions. On clean runners the relevant state/backend files must be materialized before initialization; bootstrap/control-plane evidence requires remote-state proof by default.

---

## Important Notes

### State Stacks Use a Two-Phase Bootstrap Lifecycle

The first state-stack apply is local because the S3 backend does not exist yet.

After that initial apply, run:

```bash
AWS_REGION="$STATE_REGION" ./scripts/bootstrap/migrate-state-stack.sh dev
# Other supported targets: staging, prod, control-plane, security-operations.
```

The helper creates the ignored runtime `backend.tf`, migrates the local state, and verifies the remote object.

The tracked `backend.tf.migrated.example` files are templates, not proof that migration occurred. Use `--verify-only` or validation with `REQUIRE_STATE_STACK_REMOTE=true` to prove that the state is remotely readable.

State stacks are not normal GitHub apply targets. GitHub evidence workflows may initialize and read them, but the guarded initial migration remains a local administrative action.

---

### Account Stacks Should Be Modified Carefully

The `account` substacks create GitHub OIDC roles.

If these roles are destroyed or misconfigured, GitHub Actions may lose access to AWS.

The `bootstrap/control_plane/account` stack should generally be treated as manual/local-only.

---

### Identity Center Depends on Environment Policies

Some Identity Center permissions depend on IAM policies created by the environment baseline stacks.

This is expected.

The intended flow is:

```text
1. Deploy minimal Identity Center roles
2. Deploy environment baseline
3. Pass baseline-created policy names to Identity Center
4. Re-apply Identity Center
```

---

### Deployment Profiles Affect Resource Creation

Deployment profiles and egress modes affect which resources are created.

Examples:

- `production` with `egress_mode = "auto"` deploys Network Firewall and NAT Gateway.
- `development` with `egress_mode = "auto"` deploys NAT Gateway but not Network Firewall.
- `minimal` with `egress_mode = "auto"` does not deploy Network Firewall or NAT Gateway.

Always review the Terraform plan before applying a profile change, especially when switching between egress modes.

---

### Dedicated Endpoint Subnets

Interface VPC Endpoints are deployed into dedicated endpoint private subnets.

These subnets have their own route tables and do not require a default internet route.

Workloads reach Interface Endpoints over VPC-local routing and security group rules. The Terraform-managed endpoint set includes `guardduty-data`. Compute waits for Interface Endpoint creation before EC2 launches, while each deployable ECS task security group receives HTTPS access to the shared Interface Endpoint security group and S3 prefix-list path. GuardDuty Runtime Monitoring therefore reuses the same Terraform-owned endpoint tier for eligible EC2 and ECS/Fargate workloads.

---

### Minimal Mode Has No General Internet Egress

When `egress_mode = "vpc_endpoints_only"`, private compute subnets do not have a default route to the internet.

This means workloads can reach configured AWS services through VPC endpoints, but they cannot reach:

- Operating system package repositories
- Public container registries
- External SaaS APIs
- Third-party internet services
- AWS services without configured VPC endpoints

Use this mode only when this behavior is acceptable or when another access path is intentionally provided.

---

### Cost Considerations

The baseline includes services that can create meaningful cost, especially when deployed across multiple environments.

Notable cost drivers include:

- AWS Network Firewall
- NAT Gateway
- VPC endpoints
- CloudWatch Logs
- VPC Flow Logs
- GuardDuty, including Runtime Monitoring monitored-vCPU/runtime-agent overhead for protected ECS/Fargate workloads
- Security Hub
- Inspector
- KMS requests
- RDS instance capacity, including production Multi-AZ and temporary Restore Testing databases
- Backup storage
- ECS/Fargate runtime capacity and Application Load Balancers when services are deployed

Deployment profiles and egress modes can reduce cost for non-production environments, but they also change security and connectivity behavior.

Review estimated costs before deploying all environments.

---

## Summary

This quickstart deploys Anchorplane in the intended order:

- Bootstrap control-plane foundations
- Bootstrap and configure the centralized security-operations layer
- Bootstrap workload backends and GitHub OIDC roles
- Deploy workload baselines
- Confirm deployment profile and egress mode behavior
- Deploy centralized Identity Center access
- Validate each architecture layer through its evidence workflow

After completion, the platform provides a multi-account AWS security baseline with centralized identity, delegated security administration, secure CI/CD, logging, configurable GuardDuty ECS/Fargate Runtime Monitoring, configurable egress behavior, private VPC endpoint access, and event-driven response automation.

# Destruction / Cleanup Procedure

Workload retirement, optional account-role removal, and administrative state/platform decommissioning are different operations. Do not treat one successful workload destroy as permission or proof that the entire platform can be removed safely.

Destroying stacks out of order can leave IAM dependencies, remove the GitHub roles needed for cleanup, or orphan active state. Preserve required application data, images, audit logs, recovery artifacts, keys, and external state backups before authorizing deletion.

A state root must never destroy the S3 bucket holding its own active state. Moving that state to an independent backend is necessary but **not sufficient**: [modules/state](../modules/state/README.md) has literal `prevent_destroy=true` on both its bucket and CMK. Workload `production_retirement_mode` does not disable those guards.

---

## Workload Environment Destruction

First [disable schedules and drain jobs](../applications/synthetic/dev/README.md#disable-schedules-and-drain-tasks) and [scale down application-owned services](../applications/synthetic/dev/SERVICE.md#retire-the-service) where applicable. Preserve required logs and dead-letter messages. [Remove dependent application resources](../applications/synthetic/dev/README.md#remove-only-the-application) and verify their retirement before destroying the foundation. The workload workflow cannot remove resources in a separate application state. Review externally managed images, database logins and secrets before withdrawing access or scheduling key deletion.

For any profile using GitHub OIDC, leave the workload grants in place until the foundation Destroy succeeds. Select `reconcile_workload_account=true` on `Terraform Destroy` to request a separate IAM cleanup plan afterward. The default is `false`. This choice does not authorize durable-data deletion or change the retirement checks below.

### Development and minimal profiles

These profiles allow deletion of nonempty ECR repositories, Backup vaults and centralized log buckets. RDS skips the final snapshot and deletes automated backups. Preserve any required data, images, logs and usable encryption keys outside the deletion scope before approval.

Use the reviewed `Terraform Destroy` workflow with the intended environment, `confirm=DESTROY`, and `delete_durable_retirement_data=false`. Keep the exact deployed inputs, including any `MAIN_VPC_CIDR` and `RDS_ENGINE_VERSION` overrides, aligned with the plan path.

Local teardown is a separate operator-controlled path. Resolve the intended AWS caller and Terraform root, remove only the relevant optional Identity Center policy dependencies, and review the full destroy plan before approving. A conceptual local command after those prerequisites is:

```bash
ENV_NAME="dev"  # Substitute the reviewed development/minimal target.
AWS_PROFILE="$ENV_NAME" AWS_REGION="$SERVICE_REGION" \
  terraform -chdir="environments/${ENV_NAME}" destroy
```

This command is not a substitute for the protected GitHub workflow or production retirement. Do not remove the workload account/OIDC stack first.

### Production profile

The complete automated retirement path supports **`dev`, `staging`, and `prod` with the deployed production profile**, subject to all retirement guards and protected approvals. Its order is:

```text
normal production (production_retirement_mode=false)
  -> Terraform Apply with production_retirement_mode=true
  -> exact Stage-1 plan and non-destructive plan guard
  -> protected approval and exact Stage-1 apply
  -> read-only durable-data inventory
  -> Terraform Destroy preflight and convergence check
  -> separately approved durable cleanup
  -> readiness validation
  -> saved workload destroy plan
  -> final workload-destroy approval
  -> artifact verification and readiness recheck
  -> exact saved destroy-plan apply
  -> optional account cleanup plan, separate approval and strict validation
```

Use [docs/production-retirement.md](production-retirement.md) as the canonical runbook. It documents the separate approval points and current helper scope.

Stage 1 derives service capacity zero while keeping the canonical image selection and service definition. It relaxes the native RDS/ALB/Network Firewall deletion protections but keeps ECR/ECS force deletion and Backup vault force destruction disabled. RDS final snapshots and automated-backup retention remain required.

The production Destroy request requires:

```text
environment                     = prod
# Select the same production-profile dev, staging, or prod workload prepared in Stage 1.
confirm                         = DESTROY
delete_durable_retirement_data  = true
confirm_audit_log_disposition   = true
audit_log_disposition_reference = CHG-123456
```

That explicit cleanup authorization is required even when the scoped repositories/vault are already empty. Replace `CHG-123456` with the approved, non-secret audit-log disposition record ID (4–200 characters, starting with a letter/digit and containing only letters/digits and `._:/#-`; no placeholders). The reference records approval, not proof of archival. Development/minimal-profile destroys must leave `delete_durable_retirement_data` and `confirm_audit_log_disposition` false and `audit_log_disposition_reference` empty. The cleanup helper permanently deletes the current scoped inventory; it does not archive assets for you. Decide retention and perform separately approved preservation first.

Do not change the deployment profile, delete the service entry, or set its digest to `null` merely to bypass retirement. Do not claim the cleanup is covered by the later Terraform destroy-plan approval. Rejecting a later job does not restore assets already deleted by an earlier approved job.

### After a successful Destroy

Review the two GitHub policies for removal of `LambdaKmsDecrypt` and `SecretsManagerKmsDecrypt` only. Keep state access and bootstrap roles intact. If cleanup was skipped or declined, use `Reconcile Workload Account` with the same environment, `workload_state=destroyed` and `operation=plan-and-apply`. Follow the [review and recovery instructions](../scripts/bootstrap/README.md#after-a-foundation-destroy) before approving. If Destroy failed, investigate the workload first. Removing only an application does not qualify the foundation for cleanup.

---

## Identity Center Dependency

For one workload, do not destroy the entire Identity Center stack. It also manages Operator access for other workload accounts and Administrator access for the security-operations account.

The workload Destroy workflow no longer plans or applies any Identity Center changes: customer workforce permission sets are not managed by this baseline. If upgrading a legacy deployment with old optional permissions attached to workload-owned IAM policies, review and apply the Identity Center migration plan **before** retiring the dependent workload. Customer-owned account assignments must be retired through the customer's access governance.

Retain the shared Identity Center stack and its backend while the remaining workloads or operational access paths depend on them.

## Workload Account and State Teardown

After a workload has been destroyed and all uses of its OIDC roles have ended, review the account-stack removal separately. Do not delete those roles while a workflow still needs them.

Before any state-root decommissioning, retain a private external state backup. For example, from the correct account context:

```bash
ENV_NAME="dev"  # Substitute the reviewed target.
STATE_DIR="bootstrap/${ENV_NAME}/state"
umask 077
STATE_BACKUP_DIR="$(mktemp -d "${HOME}/tf-state-backup.XXXXXX")"
terraform -chdir="$STATE_DIR" state pull > "$STATE_BACKUP_DIR/state.json"
test -s "$STATE_BACKUP_DIR/state.json"
printf 'Private state backup: %s\n' "$STATE_BACKUP_DIR"
```

This is **only a backup**, not an instruction to migrate or destroy the backend. It can contain sensitive information; retain it under the approved access/retention policy.

An approved state teardown must independently establish that dependent roots are handled, active state has moved off the bucket, the independent state is verified, the literal Terraform guards and AWS policy/versioned-object constraints are deliberately addressed, and retained data/keys remain recoverable. The baseline has no generic “retire state” toggle or reverse-migration/decommissioning helper that automates that whole process. See the relevant state-root README and [state module reference](../modules/state/README.md).

---

## Full Platform Teardown

This is a dependency checklist, **not** a fully qualified one-command platform destruction procedure. Workload lifecycle qualification does not establish that Organization, delegated-administrator, Identity Center, account-role, and state-resource teardown has been exercised as one complete platform operation.

### 0. Prepare Identity Center

Keep the shared Identity Center stack available while baseline-managed Operator and Administrator access is required. Migrate any legacy optional personas and separately review customer-owned access before the associated workload IAM policies are deleted. Do not assume the workload Destroy workflow cleans up customer identities.

### 1. Dev

Complete reviewed workload destruction, then separately assess whether its account roles or state backend should be retained. Do not remove a backend still used by another root.

### 2. Staging

Apply the same dependency rule. If the deployed staging profile is `production`, follow the [production retirement runbook](production-retirement.md) with all guards and approvals satisfied. Development/minimal-profile staging follows the separate nonproduction-profile destruction rules.

### 3. Prod

Complete the [production retirement runbook](production-retirement.md), including explicit durable-data disposition. Retained RDS recovery artifacts, audit logs, state backups, and encryption/access dependencies need separate post-destroy review.

### 4. Security Operations

Retiring centralized security governance is not part of workload destroy. Review organization/delegated-administrator dependencies and workforce access before planning changes to `security_services`, then its account roles and state backend.

### 5. Control Plane

Keep shared identity and governance available while dependent operations require them. The Organization resource itself has `prevent_destroy=true`; a routine `terraform destroy` is not an implemented Organization-retirement procedure. State bucket and CMK guards remain separate. Plan any final decommissioning as an explicitly approved administrative operation, not as an automatic extension of workload retirement.

---

## Important Destruction Notes

- Keep workload OIDC roles until the workload workflows are finished; keep backend resources until every dependent root and active state has been handled.
- Retain the shared Identity Center stack while Operator/Administrator access is required; workload Destroy does not clean up legacy or customer-owned assignments.
- Preserve state externally before backend changes. Moving state does not relax the state module’s literal guards or empty a versioned bucket.
- Production native deletion protection, provider force-deletion flags, and explicitly approved data cleanup are separate mechanisms.
- The centralized logs bucket has `force_destroy=false` for normal production and `true` only after the reviewed retirement Apply. The final production destroy can purge logs, but the scoped ECR/Backup cleanup helper does not inventory or archive them. Explicitly preserve required logs and their KMS access before retirement. Object Lock remains disabled.
- A failed or cancelled later approval does not undo earlier approved cleanup. Inspect current state and re-plan through the reviewed path rather than applying stale artifacts.

## Source and Further Reading

- [Baseline defaults](../baseline/locals.tf) and [canonical validation](../baseline/variables.tf)
- [Workload inputs](../environments/prod/variables.tf), [Terraform and provider requirements](../environments/prod/terraform.tf), and [AWS provider configuration](../environments/prod/providers.tf)
- [GitHub OIDC trust](../modules/platform_github_iam/main.tf)
- [Terraform Apply](../.github/workflows/terraform-apply.yml) and [Terraform Destroy](../.github/workflows/terraform-destroy.yml)
- [Bootstrap scripts](../scripts/bootstrap/README.md) and [deployment scripts](../scripts/deployment/README.md)
- [State module](../modules/state/README.md), [storage module](../modules/storage/README.md), and [Backup](../modules/backup/README.md)
