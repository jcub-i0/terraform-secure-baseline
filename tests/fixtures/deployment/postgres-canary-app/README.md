# PostgreSQL canary for staging

This disposable HTTP service was used for v1.14.0 recovery exercises. It stores a SHA-256 digest for each synthetic value in `public.m3_canary`. Use it to check whether a committed row survives RDS failover or appears in an isolated restore.

The [staging foundation](../../../../environments/staging/container-workloads.auto.tfvars.json) owns the `test` service. This fixture is separate from the [dev application](../../../../applications/synthetic/dev/README.md) and the [Restore Testing SQL validator](../../../../modules/restore_validation/README.md), which reads `restore_validation.canary`.

## HTTP contract

| Route | Authentication | Result |
| --- | --- | --- |
| `GET /health` | None | `200` while the process is alive. Use for ECS and ALB health checks so a database outage does not trigger task replacement. |
| `GET /ready` | None | `200` when a fresh TLS-verified connection runs `SELECT 1`, otherwise `503`. This does not check the canary table. |
| `PUT /canary/<id>` | Bearer token | `201` for a new row, `200` for the same value, `409` for a conflicting value |
| `GET /canary/<id>` | Bearer token | `200` with `id` and `sha256`, or `404` for a missing row |

Use `Authorization: Bearer <token>` on both canary routes. Invalid credentials return `401` and database errors return `503`. IDs accept 1–64 ASCII letters, digits, periods, underscores or hyphens.

Send `PUT` with `Content-Type: application/json` and a fixed `Content-Length` up to 2,048 bytes. The body takes one field, for example `{"value":"before-failover-001"}`. Supply a synthetic string of 1–1,024 UTF-8 bytes. The [handler](app.py) stores only the ID and digest and opens a fresh connection for each database operation.

## Prepare staging

1. **Review the saved foundation plan.** For the original recovery scenario, use `us-east-1`, `deployment_profile = "production"` and `production_retirement_mode = false`. Verify three AZs, Network Firewall, Multi-AZ RDS, AWS Backup, logging and deletion protection. The [staging example](../../../../environments/staging/terraform.tfvars.example) selects `development`. GitHub Actions reads `DEPLOYMENT_PROFILE` from `staging-plan`.
2. **Keep the service unreleased.** The tracked `test` registration already has `image_digest = null`, port `8080`, three desired tasks, fixed capacity and `/health` ingress. An approved initial Apply creates the ECR repository and RDS without launching `test` or creating its ALB route. Leave the digest null until publication.
3. **Create a restricted login.** Read `rds_address`, `rds_port` and `rds_database_name` from the current [outputs](../../../../environments/staging/outputs.tf). From an authorized private session, create `m3_canary_app` with `CREATE ROLE m3_canary_app LOGIN` and set its password interactively with `\password m3_canary_app` in `psql`. Have the database owner run [schema.sql](sql/schema.sql) for schema usage and table `SELECT` and `INSERT`. Keep master credentials out of the task.
4. **Prepare startup values.** Put the RDS DNS name in an SSM String parameter. Create two raw-string Secrets Manager secrets for the login password and a random bearer token of at least 32 characters. The [image](Dockerfile) downloads the `us-east-1` RDS CA bundle at build time. Review it before publishing and keep `sslmode=verify-full`.

## Configure and release

Merge these fields into `ecs_services.test` in a reviewed change. Keep the rest of the inventory intact. Replace the example port and database name with the applied values and supply full ARNs. Keep hostnames, passwords and tokens out of Git and logs.

```json
{
  "database_access": true,
  "environment_variables": {
    "M3_DB_PORT": "5432",
    "M3_DB_NAME": "appdb",
    "M3_DB_USER": "m3_canary_app"
  },
  "ssm_parameters": {
    "M3_DB_HOST": "<SSM parameter ARN>"
  },
  "secrets_manager_secrets": {
    "M3_DB_PASSWORD": "<password secret ARN>",
    "M3_CANARY_TOKEN": "<token secret ARN>"
  },
  "task_execution_kms_key_arns": [],
  "health_check": {
    "command": ["CMD-SHELL", "python -c \"from urllib.request import urlopen; assert urlopen('http://127.0.0.1:8080/health',timeout=2).status == 200\""],
    "start_period": 30
  }
}
```

- Add only the [customer-managed keys required for startup](../../../../docs/ecs-runtime-design.md#iam-ownership) to `task_execution_kms_key_arns`. Verify execution-role and key-policy access.
- Configure `ALB_CERTIFICATE_ARN` and restrict `ALB_INGRESS_CIDRS` to approved clients in `staging-plan`. The [ALB terminates TLS](../../../../docs/ecs-runtime-design.md#application-load-balancer) and forwards HTTP to the task. Use synthetic data and a disposable token.
- Once ECR exists, run [Deploy Application](../../../../scripts/deployment/README.md#publish-a-foundation-service-through-actions) from an authorized branch with `environment=staging`, `service=test`, `build_context=tests/fixtures/deployment/postgres-canary-app` and `dockerfile=Dockerfile`. Review and merge the digest PR, then separately approve the saved Terraform Apply plan.

## Verify recovery and retire

1. Check [release acceptance](../../../../scripts/deployment/README.md#ecs-release-acceptance), [baseline validation](../../../../docs/validation-checklist.md#deployed-workload-preflight), actual task placement across AZs and HTTPS readiness.
2. From an approved HTTPS client, send `PUT /canary/<id>` with a unique ID, then `GET` the same path. Record the ID, digest and successful write time before the exercise. Keep the token out of shell history and evidence.
3. After failover, check readiness and read the same ID again. For an isolated restore, compare only rows committed before the recovery point. Record timing, integrity and cleanup [separately](../../../../docs/assurance/validation-report-template.md#recovery-record).
4. Inventory both secrets and the SSM parameter for separate retention or removal. For any production-profile foundation, follow [production retirement](../../../../docs/production-retirement.md). Keep the profile and released digest intact while draining.

## Offline tests

Run the existing [Terraform Static Analysis](../../../../.github/workflows/tf-scans.yml) fixture checks from the repository root.

```bash
python3 -m unittest discover \
  -s tests/fixtures/deployment/postgres-canary-app/tests \
  -p 'test_*.py' -v
```

The tests use an in-memory store and stub PostgreSQL module. They cover HTTP behavior, authentication, errors and TLS options. Live RDS connectivity and recovery require separate evidence.
