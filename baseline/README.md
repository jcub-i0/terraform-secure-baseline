# Workload baseline

The [workload roots](../environments/README.md) call this module once per account to build a shared AWS foundation. Run Terraform from the chosen root. It owns the provider, backend and state for `module.baseline`.

Under [Principle 27](../docs/design-principles.md#27-application-agnostic-saas-hosting), a foundation can deploy before any application image exists. Each resource has one state owner. An application can consume selected outputs and manage its own deployment without granting the foundation access to application state.

## How the foundation fits together

| Area | What [the module](main.tf) connects |
| --- | --- |
| Network | [VPC and subnets](../modules/networking/README.md), [endpoints](../modules/vpc_endpoints/README.md), optional [Network Firewall](../modules/firewall/README.md) and [security group rules](../modules/networking/security_policy/README.md) |
| Compute and data | [EC2](../modules/compute/README.md), patching, [PostgreSQL](../modules/database/README.md), storage, [Backup](../modules/backup/README.md) and optional [restore validation](../modules/restore_validation/README.md) |
| Containers | [ECR](../modules/ecr/README.md), a shared [ECS cluster](../modules/ecs_cluster/README.md), workload IAM, foundation-managed [services](../modules/ecs_service/README.md) and an [ALB](../modules/application_load_balancer/README.md) for released services with ingress |
| Security | Workload IAM and keys, [local security controls](../modules/security/README.md), logging, monitoring, dashboards and [incident response](../modules/automation/README.md). [Security operations](../bootstrap/security_operations/README.md) manages central policies. |

## Inputs and effective settings

See the [dev root](../environments/dev/main.tf) for a complete example. It derives `account_id` from the AWS caller, keeps a stable `random_id` in state and supplies `bucket_admin_principals` and the sensitive `abuseipdb_api_key` input. Each root exposes a subset of the [module inputs](variables.tf) and can override defaults. For example, `isolation_allowed` defaults to `false` here and `true` in all three workload roots.

[Profile defaults](locals.tf) apply when the caller leaves the corresponding overrides unset.

| `deployment_profile` | Default AZs | Automatic egress | Log retention | Config, Inspector and Fargate monitoring | Scheduled Backup and RDS Restore Testing |
| --- | ---: | --- | ---: | --- | --- |
| `production` | 3 | `network_firewall` | 90 days | On | On |
| `development` | 2 | `nat_only` | 30 days | On | Off |
| `minimal` | 2 | `vpc_endpoints_only` | 14 days | Off | Off |

- Match `primary_region` to the provider. Review [subnet placement](../docs/architecture-overview.md#cidr-and-availability-zone-contract) before changing the profile, VPC CIDR or AZ order.
- Disabling Config disables its rule groups. Restore Testing requires Backup. SQL validation is separately enabled and requires Restore Testing and a restricted credential.
- Production enforces RDS Multi-AZ. Outside retirement, released production services require at least two tasks or an autoscaling minimum of two.

## Choose one owner for each workload

| Intended runtime | Foundation inputs | [Outputs](outputs.tf) to use |
| --- | --- | --- |
| Foundation-managed service | `ecs_services` registers primary and sidecar repositories. A non-null primary `image_digest` enables deployment and requires all sidecar digests. | `ecs_services`, `ecs_service_configuration`, `ecs_task_definition_arns` |
| Application-owned job | `ecs_job_networks` creates a dedicated group per job. `ecs_job_handoffs` maps job names to repository keys. Only `database_access = true` includes database connectivity and references. | `ecs_job_foundations[job]` |
| Application-owned service | Declare an explicit `repositories` entry. The application owns its service, roles, task group and connectivity rules. | `ecs_service_foundations[repository_key]` |

The singular `ecs_job_handoff` still provides `ecs_job_foundation`. Both selectors must agree on shared jobs. Repositories inferred only from `ecs_services` do not produce service handoffs.

Use [effective settings and live evidence](../docs/validation-checklist.md#compare-applied-settings) to check the result. Review `lifecycle_protection` and [retire dependent applications](../docs/production-retirement.md#retire-dependent-applications) before removing shared resources.
