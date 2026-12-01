# Application GitHub IAM Module

This module creates separate GitHub OIDC Plan and Apply roles for one
application/environment. Account-bootstrap owns these identities and their
permission boundaries; they are separate from the application workload state.
The module reuses the account's existing GitHub OIDC provider.

**Current scope:** dedicated backend access, with optional deployment permissions
for the broker's queues, execution ledger and log group. Runtime-role management,
Lambda deployment and the remaining application deployment controls are still
pending. These roles do not yet provide a complete application deployment workflow.

## Permissions

| Backend operation | Plan | Apply |
| --- | --- | --- |
| List the dedicated bucket and read its location | Granted | Granted |
| Read `application.tfstate` | Granted | Granted |
| Write `application.tfstate` | Not granted | Granted |
| Read, write and delete `application.tfstate.tflock` | Granted | Granted |
| Use the backend CMK through regional S3; describe the key | Granted | Granted |

Neither role receives state-object deletion or backend administration grants.
Backend CMK encryption/decryption is restricted to the selected account, regional S3
service and bucket ARN encryption context, matching the backend's S3 Bucket Keys.
Each role's managed policy is both attached as its grant and used as its
permissions boundary. Both remain under account-bootstrap control.

When `broker_infrastructure` is configured, the combined policy also permits:

| Broker operation | Plan | Apply |
| --- | --- | --- |
| Read configuration for the five broker queues and execution-ledger table | Granted | Granted |
| Create, update, tag and delete those queues and the ledger table | Not granted | Granted |
| Discover regional log-group metadata and read the broker log group's tags | Granted | Granted |
| Manage the broker log group, retention and KMS association | Not granted | Granted |
| Describe the approved ledger and log CMKs | Granted | Granted |
| Use the ledger CMK through DynamoDB and create service-mediated grants | Not granted | Granted |

Resource ARNs follow `ecs_job_broker` naming; both modules must use the same
`name_prefix`. Only log-group metadata discovery uses an Allow with
`Resource = "*"`, restricted to the configured Region. Ledger cryptographic
operations require its table/account encryption context; grant creation requires
DynamoDB acting for an AWS resource. Key policies must separately permit the
required service access; this module does not create keys or manage key policies.

With this option enabled, both deployment roles explicitly deny direct ECS
launches and ECS Exec, Lambda invocation, role assumption, SQS message operations,
and DynamoDB item access, including transactional and PartiQL paths. Queue-policy
changes and infrastructure deletion remain privileged Apply operations; these
denials do not replace protected deployment and lifecycle sequencing.

## Account Configuration

The existing `dev`, `staging` and `prod` account roots call this module through
the `application_deployments` map. Its default `{}` creates no application roles;
configured entries require `enable_github_oidc = true`. The provider comes from
[platform_github_iam](../platform_github_iam/README.md).

Example additions to an account root whose platform GitHub integration is
already configured:

```hcl
application_deployments = {
  reports = {
    github = {
      repository        = "example/platform"
      plan_environment  = "reports-dev-plan"
      apply_environment = "reports-dev-apply"
    }
    backend = {
      bucket_arn       = "arn:aws:s3:::example-dev-reports-state"
      state_object_arn = "arn:aws:s3:::example-dev-reports-state/application.tfstate"
      lock_object_arn  = "arn:aws:s3:::example-dev-reports-state/application.tfstate.tflock"
      cmk_arn          = "arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"
    }
    # Optional; omit to retain backend-only permissions.
    broker_infrastructure = {
      execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    }
  }
}
```

Supply `backend` from the dedicated backend's reviewed
[`iam_resources` output](../application_state_backend/outputs.tf). The bucket and
CMK remain in state-bootstrap; the roles remain in account-bootstrap. Configure
the backend's Plan/Apply access with the same role ARNs returned by this module.
The backend and this module must use the same AWS account and region.

For broker permissions, supply independently approved ledger/log CMKs in that
same account and Region, distinct from the backend CMK. The account roots derive
`name_prefix` as `<cloud_name>-<environment>-<application map key>`; use that
prefix for the broker resources. Omitting `broker_infrastructure` leaves it
`null` and preserves backend-only access.

## Module Interface

All inputs except `broker_infrastructure` are required; see
[variables.tf](variables.tf).

| Input | Purpose |
| --- | --- |
| `name_prefix` | Unique application/environment prefix; roles are named `<name_prefix>-plan` and `<name_prefix>-apply` under `/application-deployment/` |
| `environment` | Environment tag |
| `oidc_provider_arn` | Existing GitHub OIDC provider in the current AWS account |
| `github` | Exact repository subject segment and distinct Plan/Apply GitHub Environment names |
| `backend` | Exact dedicated bucket, state object, lock object and regional CMK ARNs |
| `broker_infrastructure` | Optional approved `execution_ledger_cmk_arn` and `broker_log_cmk_arn`; defaults to `null` |

The [outputs](outputs.tf) are `roles`, containing `plan_role_arn` and
`apply_role_arn`, and `permissions_boundary_arns`, keyed by `plan` and `apply`.
Account roots expose the role ARNs through `application_deployment_roles`, keyed
by application.

## Trust and Deployment Protection

Trust uses `StringEquals` for audience `sts.amazonaws.com` and each exact
repository/environment subject. Supply the repository segment used by the
workflow's OIDC subject: `OWNER/REPO`, or `OWNER@OWNER_ID/REPO@REPO_ID` when using
immutable IDs. Environment colons are encoded as `%3A`; validation rejects
Plan/Apply names that collide after encoding and case folding. Custom subject
templates are outside this interface.

The platform must separately protect the GitHub repository, environments,
deployment branches, approvals and executed code/artifacts. This AWS module does
not configure those protections. The scoped denials above protect the deployment
roles when broker permissions are enabled. Independently governed runtime-role
boundaries and controls protecting the broker from other identities remain
pending. Broker activation remains disabled pending qualification.

## Tests

Coverage comprises **19 offline Terraform tests**: 13
[module tests](tests/deployment.tftest.hcl) covering trust, backend and scoped
broker grants, explicit denials, KMS restrictions, policy size and rejected
inputs, plus two wiring tests in each account root. Module tests render policy
JSON locally with fixed AWS identity data; account tests use mocked AWS. All runs
are plan-only and are included in the Terraform Module Tests workflow. They do
not establish effective authorization in a deployed AWS account.
