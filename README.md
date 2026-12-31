# Anchorplane

Anchorplane is a Terraform foundation for SaaS teams handling sensitive data on AWS. Provision a private network, an Amazon ECS cluster and a PostgreSQL database, then deploy and retire Fargate services and jobs independently.

[Architecture](docs/architecture-overview.md) · [Adoption guide](docs/adoption-guide.md) · [Quickstart](docs/quickstart.md) · [Changelog](CHANGELOG.md) · [Security](SECURITY.md) · [Proprietary license](LICENSE)

[![Anchorplane’s five AWS accounts and the Terraform layers that connect account governance, workload foundations and the dev application.](docs/diagrams/platform-overview.png)](docs/diagrams/platform-overview.png?raw=1)

[Full-size overview](docs/diagrams/platform-overview.png?raw=1) · [Production](docs/diagrams/production-architecture.png?raw=1) · [Application](docs/diagrams/application-architecture.png?raw=1) · [Editable draw.io source](docs/diagrams/architecture.drawio?raw=1)

## How it works

The reference architecture uses five AWS accounts. `control-plane` manages AWS Organizations and IAM Identity Center assignments. `security-operations` administers GuardDuty and Security Hub policies when enabled. Each workload account (`dev`, `staging` and `prod`) runs its own foundation in one Region, with local logging, monitoring and incident response.

**Use [IAM Identity Center](docs/quickstart.md#sign-in-with-iam-identity-center) for routine human access.** Sign in to the AWS console through the AWS access portal. For the AWS CLI and local Terraform, use a named profile that obtains temporary credentials for your assigned role. GitHub Actions assumes separate roles through OIDC.

Each Terraform resource has [one state owner](docs/design-principles.md#27-application-agnostic-saas-hosting). Deploy the layers in this order.

| Layer | What it manages |
| --- | --- |
| [Bootstrap](bootstrap/README.md) | Account state buckets and KMS keys, GitHub OIDC roles, organizational units, access assignments and central security policies. |
| [Foundation](environments/README.md) | Private subnets, VPC endpoints, standalone EC2 hosts, ECS, ECR repositories, RDS PostgreSQL, backups and workload controls. |
| [Application](applications/synthetic/dev/README.md) | Fargate services and jobs, task definitions, IAM roles, log groups and optional schedules. |

Operators pass selected [foundation outputs](baseline/README.md#choose-one-owner-for-each-workload) to the application, which needs no access to foundation state. IAM, S3 and KMS policies determine who can read or change each state object.

## Choose a deployment profile

The [profile defaults](baseline/README.md#inputs-and-effective-settings) determine how many Availability Zones to use and how private workloads reach other services.

| Profile | Zones | Private compute egress |
| --- | ---: | --- |
| `minimal` | 2 | VPC endpoints only |
| `development` | 2 | NAT gateway |
| `production` | 3 | AWS Network Firewall followed by a NAT gateway in the same zone |

- **Development and production** enable AWS Config, Inspector and GuardDuty Fargate Runtime Monitoring by default. Verify central enrollment and cluster coverage separately.
- **Production** adds scheduled AWS Backup and RDS Restore Testing by default. It requires Multi-AZ PostgreSQL and, outside retirement, a configured minimum of two tasks per deployed foundation-managed ECS service.
- **Staging** defaults to `production`, but its [example configuration](environments/staging/terraform.tfvars.example) selects `development`.

**All profiles incur costs** for EC2, RDS and VPC endpoints before an application runs. With endpoint-only egress, arrange a reachable Ubuntu package source for EC2 first boot.

<a id="release-highlights"></a>

## Get started in dev

Confirm [authorization](LICENSE) and review the [adoption guide](docs/adoption-guide.md). Follow the [quickstart](docs/quickstart.md) at your chosen [release tag](https://github.com/jcub-i0/anchorplane/releases). Before upgrading, check the [changelog](CHANGELOG.md) for state migrations, resource address changes and role trust requirements.

1. **Prepare the accounts.** The account owner handles creation, invitations and placement in organizational units. Verify account IDs, caller identity and the IAM Identity Center Region. Use the [pinned Terraform version](docs/quickstart.md#prerequisites) and committed provider lockfiles.
2. **Bootstrap state and access.** Start with the control plane, then security operations and dev. Configure [central security policies](docs/architecture-overview.md#centralized-security-governance) explicitly. Verify each root’s S3 bucket, object key, backend Region and [full KMS key ARN](docs/terraform-state-encryption.md) for state and lock writes.
3. **Review the dev plan** [locally or in GitHub Actions](docs/quickstart.md#choose-one-deployment-path). Check network ranges, permissions and [automated responses](docs/adoption-guide.md#security-and-recovery), including EC2 isolation and S3 remediation. Investigate unexpectedly empty state, replacements or deletions before approval.
4. **Verify the foundation.** After deployment, [reconcile workload key permissions](bootstrap/README.md#reconciliation-and-evidence) if using GitHub roles. Check deployed resources and review a fresh plan before adding a workload.

> **GitHub Actions access.** The [Plan role](modules/platform_github_iam/README.md#role-permissions) can read account state and selected secrets and modify lockfiles. The Apply role has `AdministratorAccess`. Configure reviewers and branch restrictions before enabling access. Approve the [exact saved plan](scripts/deployment/README.md#saved-terraform-plans) generated by the Apply workflow. Standalone Terraform Plan is informational.

## Run an application

Start with [`synthetic-version`](applications/synthetic/dev/README.md). This dev job needs no database credentials. Check for [exit code `0` and the PostgreSQL client version](applications/synthetic/dev/README.md#check-completion-and-logs) in the application container’s results. Then try `synthetic-db` with a restricted login over verified TLS or deploy the [private HTTP service](applications/synthetic/dev/SERVICE.md).

Choose [one release path per workload](docs/ecs-runtime-design.md).

- **Independent application.** Pass selected foundation outputs and pinned image digests to the application root. Jobs run on demand or through EventBridge Scheduler. Schedules start disabled. The dev jobs and service share one application state. Omitting a workload or schedule from the inputs can delete it.
- **Foundation-managed service.** Register the service in `ecs_services` for integrated scaling, alarms and optional HTTPS ingress. The supplied `test` entry has a null image digest, so it creates a repository without launching tasks or a load balancer. [Publish the image](scripts/deployment/README.md#publish-a-foundation-service-through-actions), review and merge the digest change, then approve the foundation deployment separately.

## Verify, recover and retire

- **Verify the deployment.** Use the [validation checklist](docs/validation-checklist.md) for the control plane, security operations, workload bootstrap and foundation. Review warnings and skipped checks. Retain [evidence](docs/assurance/validation-evidence-guide.md) of service health and job results with the commit, account and Region.
- **Exercise recovery.** Verify the restore job, restored data and temporary resource cleanup. [Synthetic SQL validation](modules/restore_validation/README.md) requires separate opt-in. Measure recovery time and data loss against your own requirements.
- **Retire applications first.** Disable schedules, drain tasks and services, and preserve required data, logs, images and usable keys outside the deletion scope. Remove application resources through their own state before [retiring the foundation](environments/README.md#retire-a-foundation).
- **Follow the applied profile.** For [development and minimal](docs/quickstart.md#development-and-minimal-profiles), RDS skips the final snapshot and deletes automated backups. For [production](docs/production-retirement.md), including production-profile staging, approved cleanup can delete images and recovery points **before the final destroy plan exists**.

<a id="future-roadmap"></a>

## Scope and security

Application teams own authorization, tenant isolation, database migrations and credentials. Cross-Region recovery and automatic replacement of standalone EC2 hosts require separate designs. The [control narratives](docs/assurance/control-narratives.md) describe infrastructure support for SOC 2 and ISO 27001 assessments. Each organization must establish and demonstrate its own controls.

Report suspected vulnerabilities privately through the [security policy](SECURITY.md).

## License

Copyright © 2026 Jacob Molland, doing business as Nano Nexus Holdings LLC. All rights reserved.

This revision is [proprietary](LICENSE). Use, modification, deployment and redistribution require a separate written agreement signed by the copyright owner. Earlier revisions distributed under Apache License 2.0 retain the rights granted under that license.
