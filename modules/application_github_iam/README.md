# Application GitHub IAM Module

This module creates separate GitHub OIDC Plan and Apply roles for one
application/environment. Account-bootstrap owns these identities and their
permission boundaries; they are separate from the application workload state.
The module reuses the account's existing GitHub OIDC provider.

**Current scope:** dedicated backend access, with optional broker infrastructure,
runtime-role management, broker Lambda deployment, completion-delivery and
Scheduler infrastructure permissions. Account-bootstrap also owns the runtime-role
boundaries, including mandatory broker invocation and launcher-assumption
restrictions. Protected artifact publication,
application composition and the remaining deployment/invocation controls are still
pending; these roles do not yet provide a complete application deployment workflow.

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
When `runtime_roles` is nonempty, or `broker_completion_delivery` or
`scheduler_infrastructure` is configured, a separate deployment boundary limits
the combined grants; it is never attached as a permission grant. Otherwise, each
role's existing managed policy serves as both its grant and permissions boundary.
All policies remain under account-bootstrap control. The separate boundary uses
compact action families for Plan and Apply to conserve policy space; identity
grants retain explicit actions, exact resources and conditions. Additional actions
matching a boundary family receive no permission from the boundary alone.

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
`name_prefix`. Within this infrastructure policy, only log-group metadata discovery
uses an Allow with `Resource = "*"`, restricted to the configured Region. Ledger
cryptographic operations require its table/account encryption context; grant creation requires
DynamoDB acting for an AWS resource. Key policies must separately permit the
required service access; this module does not create keys or manage key policies.

With this option enabled, both deployment roles explicitly deny direct ECS
launches and ECS Exec, Lambda invocation, role assumption, SQS message operations,
and DynamoDB item access, including transactional and PartiQL paths. Queue-policy
changes and infrastructure deletion remain privileged Apply operations; these
denials do not replace protected deployment and lifecycle sequencing.

When `runtime_roles` is nonempty, Plan can read the approved roles and policies.
Apply can manage those exact roles, including trust and inline policies. Role
creation and trust/inline-policy changes require the role's paired account-owned
boundary; managed-policy attachments are limited to its approved list. Apply may
pass the broker role to Lambda, workload roles to ECS tasks, and Scheduler roles
to Scheduler; launcher roles receive no deployment `PassRole` grant. Boundary
removal and managed-policy administration are explicitly denied.

Each generated runtime boundary preserves the supplied ceiling's statements and
adds a Deny on direct broker invocation, including its versions and aliases.
It also denies assumption of registered launcher roles. Only the broker execution
role can avoid that launcher Deny, using the expected unqualified broker function
ARN in `lambda:SourceFunctionArn`; missing or different context is denied.
Matching context still requires the existing permissions and launcher trust.
These restrictions protect roles registered in `runtime_roles` when their generated
boundaries are attached. The function-context check applies only to launcher
assumption and does not authenticate incoming events.

The optional `broker_lambda` scope adds configuration reads for Plan and deployment
permissions for Apply on the named broker function and its event-source mappings.
Mapping creation uses `Resource = "*"` with an exact function condition; mapping
tag reads cover mapping ARNs in the account and Region. Both roles may read one
approved S3 artifact version. KMS use is restricted to the approved keys and
Lambda/S3 service paths. This scope grants no artifact publishing, Lambda
invocation or Lambda resource-policy administration.

The optional `broker_completion_delivery` scope lets Plan read the completion
EventBridge rule, its targets and the four broker failure alarms. Apply can also
manage those resources. The exact grants restrict target writes to the broker's
completion queue and alarm actions to the approved SNS topic, rejecting missing
destination context. Both roles explicitly deny `events:PutEvents`,
`cloudwatch:PutMetricData` and `cloudwatch:SetAlarmState`.

These permissions cover the existing rule and alarms; the SNS topic is managed
separately. Protected deployment must preserve the event pattern, DLQ, complete
event payload, alarm configuration and disabled activation settings. The target
ARN condition does not constrain the DLQ or input transformation.

The optional `scheduler_infrastructure` scope lets Plan read the application
schedule group, approved schedules, their failure queues and alarms. Apply can
manage those same resources, with alarm actions restricted to the approved SNS
topic and missing destination context rejected. Both roles deny metric publishing
and manual alarm-state changes. Existing registered-role management and Scheduler
`PassRole` permissions are reused.

Scheduler IAM conditions do not restrict target ARN, input payload or enabled
state. Protected configuration must preserve the broker request target, payload,
execution role and disabled schedules pending qualification. Approved execution-role
boundaries must separately constrain delivery and encryption permissions.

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
    # Optional broker infrastructure permissions.
    broker_infrastructure = {
      execution_ledger_cmk_arn = "arn:aws:kms:us-east-1:123456789012:key/22222222-2222-2222-2222-222222222222"
      broker_log_cmk_arn       = "arn:aws:kms:us-east-1:123456789012:key/33333333-3333-3333-3333-333333333333"
    }
    # Optional; requires broker_infrastructure above.
    broker_completion_delivery = {
      alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:example-dev-reports-alarms"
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

For runtime authority, supply `runtime_roles` keyed by each exact module-generated
role name, with independently approved `boundary_policy_json` and an optional
`managed_policy_arns` allowlist. Define those ceilings in protected account-bootstrap
configuration using `aws_iam_policy_document`; they must not come from application
state or ordinary application CI. Runtime authority requires `broker_infrastructure`.
Pass the returned boundary ARNs into the workload, broker, launcher and Scheduler
modules' boundary inputs when composing the application.

`broker_lambda` additionally requires the broker execution role in `runtime_roles`,
an environment CMK and an exact artifact object/version outside the state bucket.
An artifact CMK is optional. These CMKs must be in the same account and Region and
distinct from the backend key. The artifact-read restriction does not replace
protected workflow approval of the code actually supplied to Lambda.

`broker_completion_delivery` requires `broker_infrastructure` and an exact
`alarm_topic_arn` in the same account and Region. It can be configured before
runtime roles or Lambda deployment permissions. Its default `null` adds no
completion-delivery grants.

`scheduler_infrastructure` requires `broker_infrastructure`, a nonempty set of
exact `schedule_keys` and an exact `alarm_topic_arn` in the same account and Region.
Each key must have a `<name_prefix>-<key>-scheduler-execution` entry in
`runtime_roles`. Keys identify entries in the
[Scheduler module's](../ecs_job_scheduler/README.md) `schedules` map and can differ
from the job keys in request payloads. Its default
`null` adds no Scheduler grants; completion-delivery scope is not required.

For an application entry with the `nightly` execution role already registered:

```hcl
scheduler_infrastructure = {
  schedule_keys   = ["nightly"]
  alarm_topic_arn = "arn:aws:sns:us-east-1:123456789012:example-dev-reports-alarms"
}
```

## Module Interface

All inputs except `broker_infrastructure`, `runtime_roles`, `broker_lambda`,
`broker_completion_delivery` and `scheduler_infrastructure` are required;
see [variables.tf](variables.tf).

| Input | Purpose |
| --- | --- |
| `name_prefix` | Unique application/environment prefix; roles are named `<name_prefix>-plan` and `<name_prefix>-apply` under `/application-deployment/` |
| `environment` | Environment tag |
| `oidc_provider_arn` | Existing GitHub OIDC provider in the current AWS account |
| `github` | Exact repository subject segment and distinct Plan/Apply GitHub Environment names |
| `backend` | Exact dedicated bucket, state object, lock object and regional CMK ARNs |
| `broker_infrastructure` | Optional approved `execution_ledger_cmk_arn` and `broker_log_cmk_arn`; defaults to `null` |
| `runtime_roles` | Exact runtime role names mapped to approved `boundary_policy_json` and optional `managed_policy_arns`; defaults to `{}` |
| `broker_lambda` | Optional `environment_cmk_arn` and `artifact` containing `object_arn`, `version_id` and optional `cmk_arn`; defaults to `null` |
| `broker_completion_delivery` | Optional approved `alarm_topic_arn` for completion-rule and broker failure-alarm permissions; defaults to `null` |
| `scheduler_infrastructure` | Optional approved `schedule_keys` and `alarm_topic_arn` for Scheduler, failure-queue and alarm deployment; defaults to `null` |

The [outputs](outputs.tf) are `roles`, containing `plan_role_arn` and
`apply_role_arn`; `permissions_boundary_arns`, keyed by `plan` and `apply`; and
`runtime_permissions_boundary_arns`, keyed by exact runtime role name.
Account roots expose the role ARNs through `application_deployment_roles`, keyed
by application, and runtime ceilings through
`application_runtime_permissions_boundary_arns`, keyed by application and role name.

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
roles when broker permissions are enabled. Runtime ceilings must be reviewed for
each application; controls protecting the broker, launchers and admission gates
from other identities still require integration and qualification. Broker activation
remains disabled pending qualification; deployment permissions alone do not enforce
the disabled state.

## Tests

Coverage comprises **55 offline Terraform tests**: 40 module cases across
[deployment](tests/deployment.tftest.hcl),
[runtime authority](tests/runtime_authority.tftest.hcl),
[completion delivery](tests/completion_delivery.tftest.hcl) and
[Scheduler infrastructure](tests/scheduler_infrastructure.tftest.hcl), plus five wiring tests
in each account root. They cover trust, backend/broker scope, exact role/boundary
pairings, service-scoped `PassRole`, Lambda/artifact/KMS restrictions, separate
ceilings and grants, policy size and rejected inputs. Coverage also checks invocation
and launcher restrictions, preservation of caller statements, optional-scope
compatibility, exact delivery resources and required queue/SNS destination conditions.
Scheduler cases cover approved resources and roles, Plan reads, alarm restrictions
and rejected scope inputs; the combined policy-size case includes Scheduler.
Module tests render policy JSON locally with fixed AWS identity data; account
tests use mocked AWS. All runs are plan-only and included in the Terraform Module
Tests workflow. They do not establish effective authorization in a deployed AWS account.
