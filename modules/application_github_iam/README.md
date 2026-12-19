# Application GitHub IAM Module

This module creates separate GitHub OIDC Plan and Apply roles for one
application/environment, with an optional retirement executor. Account-bootstrap owns these identities and their
permission boundaries; they are separate from the application workload state.
The module reuses the account's existing GitHub OIDC provider.

**Current scope:** dedicated backend access, with optional broker infrastructure,
runtime-role management, broker Lambda deployment, completion-delivery, Scheduler
and ECS task deployment permissions, plus Plan-only foundation-contract reads.
Account-bootstrap also owns the runtime-role boundaries, including mandatory
broker invocation and launcher-assumption restrictions. Protected artifact
publication, privileged deployment workflows and the remaining deployment/invocation
controls are still pending; these roles do not yet provide a complete application
deployment workflow. The [application composition](../application_jobs/README.md)
attaches the account-owned runtime boundaries.

## Protected deployment (opt-in)

Omitting `protected_deployment` keeps the combined Plan/Apply setup described
below. An oversized combined boundary fails planning. The protected option
keeps the existing Plan and Apply resource addresses and assigns three new
roles under `/application-deployment/`. Bootstrap owns all five roles.

| Role | Responsibility | Application backend |
| --- | --- | --- |
| Plan | Inspect the registered configuration and foundation publication | Read and lock |
| Apply | Manage job infrastructure, queues, ledger, alarms, schedules and job task definitions | Read, write and lock |
| Security | Manage bounded runtime IAM and the approved broker Lambda package | Explicitly denied |
| Release | Register task revisions, update approved schedules and optionally promote one ECS service | Read, write and lock |
| Promotion | Read launcher roles and inline policies, then update a launcher policy under its matched boundary | Explicitly denied |

Supply `security`, `release` and `promotion` with distinct GitHub
`environment` names and same-repository `workflow_ref` values ending in a
40-character commit SHA. Each new role requires the exact reusable workflow,
Environment subject and STS audience. Keep the repository and Environments
under independent control. The original Plan and Apply trust is unchanged.

Register an execution role, task role and inline-policy launcher for every
job. The optional `service` object selects one non-job `key`, `cluster_arn`
and set of approved `subnet_ids`. The service name and task family both use
`<name_prefix>-<key>`. Omitting it removes service promotion and the extra ECS
role pair from Release. See the [complete plan-only example](tests/full_deployment.tftest.hcl).
The example uses synthetic runtime policies, including a representative
broker policy for capacity tests. Supply independently reviewed runtime
ceilings for a real installation.

### Sizing a deployment

Choose a concise application ID before provisioning. The prefix appears
in each exact role, task family and schedule ARN. An additional schedule
also adds another execution role. Check the rendered policies with the
intended names, jobs, schedules, subnets and runtime permissions before
onboarding or expanding a deployment. Renaming an existing application
can replace resources and requires separate migration planning.

The seven-job test with five schedules, one API and two subnets uses
5,998 characters for Release and 5,641 for the broker with the prefix
`customer-staging-application`. These are fixture sizes, not a job quota.
The `demo-staging-application` test also fits an eighth unscheduled job.
The 6,144-character limit applies separately to each managed policy.
Keep the exact ARNs and safeguards when resolving a size failure.

### Before enabling protected execution

- Keep release workflows disabled until the protected executor, approval,
  interruption recovery and migration checks are qualified. A workflow pin
  alone cannot validate inputs. IAM cannot check the complete contents of
  `PutRolePolicy`, a task definition or an `UpdateService` request. Require a
  verified revision, role pair, image, network and migration outcome, and
  re-read the result before reopening admission. Never expose raw role
  credentials to application code.
- Treat switching an existing installation as a separate, fenced migration.
  Account roots replace Apply with Security as the broker package reader.
  The package version and authorization conditions remain pinned.
- Security can create a missing registered runtime role with its paired
  boundary. `CreateRole` also sets the initial trust policy. The boundary
  limits the role's permissions but cannot verify who may assume it. Require
  the protected executor to verify the approved trust document before creation
  and read it back afterward. Treat an unexpectedly missing role as a recovery
  event requiring review. Bootstrap handles changes to existing trust.
- Security's boundary and inline guard each deny role deletion, trust updates
  and both writes and deletes of launcher inline policies. Security retains
  policy management on other registered runtime roles. Promotion updates
  launcher policies. Follow the [retirement sequence](#optional-retirement-executor)
  for removal.
- Register only the Release ARN from `protected_role_arns` as the additional
  backend writer via `access.release_role_arn`. No deployment writer may
  delete state. Keep provider credentials isolated from backend credentials.
- Before replacing revisions, enable `retain_task_definitions` in the
  application-owned task and service modules in a separate reviewed change.
  Confirm retention in state first. Cleanup requires separate authorization.
- When fencing is configured, include all five ordinary roles in the writer
  inventory. Verify the actual account quotas and reserve an attachment for
  quarantine. The seven-job example uses 11 managed attachments on Security
  and 15 on the optional retirement executor before quarantine. Longer names
  or additional workloads may exceed the 6,144-character managed policy limit.

## Combined deployment permissions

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
When `runtime_roles` is nonempty, or `broker_completion_delivery`,
`scheduler_infrastructure` or `ecs_task_infrastructure` is configured, a separate
deployment boundary limits the combined grants; it is never attached as a
permission grant. Otherwise, each
role's existing managed policy serves as both its grant and permissions boundary.
All policies remain under account-bootstrap control. The separate boundary uses
compact action families for Plan and Apply to conserve policy space; identity
grants retain explicit actions, exact resources and conditions. Additional actions
matching a boundary family receive no permission from the boundary alone. The
Apply ceiling uses `logs:*MetricFilter*` to fit the managed-policy size limit;
the identity grant keeps `DescribeMetricFilters`, `PutMetricFilter` and
`DeleteMetricFilter` explicit and scoped to the one broker log group.

When `broker_infrastructure` is configured, the combined policy also permits:

| Broker operation | Plan | Apply |
| --- | --- | --- |
| Read configuration for the five broker queues and execution-ledger table | Granted | Granted |
| Create, update, tag and delete those queues and the ledger table | Not granted | Granted |
| Discover regional log-group metadata and read the broker log group's tags | Granted | Granted |
| Manage the broker log group, retention and KMS association | Not granted | Granted |
| Read metric filters on the broker log group | Granted | Granted |
| Create, update and delete those metric filters | Not granted | Granted |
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
Plan and Apply share one account-owned `-runtime-policy-reads` managed policy
per application. It grants only `iam:GetPolicy`, `iam:GetPolicyVersion` and
`iam:ListPolicyVersions` on the exact runtime boundaries and approved managed
policies. This uses one additional attachment on each deployment role and each
configured retirement role. Keep capacity for quarantine when sizing those roles.
With no runtime roles, this policy and its attachments are absent.

Apply can manage those exact roles, including trust and inline policies. Role
creation and trust/inline-policy changes require the role's paired account-owned
boundary; managed-policy attachments are limited to its approved list. Apply may
pass the broker role to Lambda, workload roles to ECS tasks, and Scheduler roles
to Scheduler; launcher roles receive no deployment `PassRole` grant. Boundary
removal and managed-policy administration are explicitly denied.

Each generated runtime boundary preserves the supplied ceiling's statements and
adds a Deny on direct broker invocation, including its versions and aliases.
In protected deployments only the broker boundary omits statement IDs from
the final policy. The source documents keep their labels. Every runtime
boundary is checked for size after adding evidence access and mandatory
denials, so a caller's input can fit while the final policy exceeds the limit.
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
EventBridge rule, its targets and the exact broker failure, job-signal, Lambda-health and queue-age alarms. Apply can also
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

The optional `ecs_task_infrastructure` scope lets Plan read task-definition and
job log-group metadata. Apply can register revisions in the approved task families,
manage their tags, and manage the corresponding job log groups, retention and KMS
associations. Task-definition descriptions require regional access with
`Resource = "*"`, so both roles can also describe other task definitions in that
Region. Store secrets as references, not literal task-definition environment values.

This scope grants no task launch, task-definition deregistration/deletion or log-data
access. Protected application compositions must set
[`ecs_task.retain_task_definitions`](../ecs_task/variables.tf) to `true` from their
first deployment. Replaced or removed revisions remain registered and leave
Terraform management; separate protected platform cleanup owns their retirement.
The module's legacy retention default remains `false`.

The optional `foundation_contract_parameter_name` grants **Plan only**
`ssm:GetParameter` on one exact parameter in the current account and Region.
The read is included in Plan's grant and active permissions boundary; Apply gains
no SSM access. It adds no recursive parameter reads, parameter writes, foundation
state access or KMS decryption. Reading resource references grants no authority
over those resources. The [foundation contract](../foundation_application_contract/README.md)
must be resolved during Plan; an independently authorized release coordinator
must recheck publication eligibility before Apply. That coordinator remains pending.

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
`null` and adds no broker permissions.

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

`ecs_task_infrastructure` requires `broker_infrastructure` and a nonempty set of
`job_keys` matching the [task module's](../ecs_task/README.md) `jobs` map. Each key
requires both `<name_prefix>-<key>-ecs-execution` and
`<name_prefix>-<key>-ecs-task` entries in `runtime_roles`. Existing service-scoped
`PassRole` permissions are reused; protected configuration must bind each job to
its approved role pair. The default `null` adds no task-deployment permissions.

For an application entry with the `archive` role pair already registered:

```hcl
ecs_task_infrastructure = {
  job_keys = ["archive"]
}
```

`foundation_contract_parameter_name` is independent of the broker scopes and
defaults to `null`. Supply the foundation's literal parameter path, for example
`/example/dev/contracts/foundation/v1`, without wildcards, IAM policy variables,
labels or version selectors. Its namespace uses foundation `cloud_name` and
`environment`, not the application-specific `name_prefix`.

## Module Interface

`name_prefix`, `environment`, `oidc_provider_arn`, `github` and `backend` are required.
The deployment scopes below are optional; see [variables.tf](variables.tf).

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
| `ecs_task_infrastructure` | Optional approved `job_keys` for task-family and job log-group deployment; defaults to `null` |
| `foundation_contract_parameter_name` | Optional exact foundation parameter path readable by Plan only; defaults to `null` |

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

The [protected deployment tests](tests/full_deployment.tftest.hcl) check
Security's boundary and inline guard independently. They also verify bounded
role creation, launcher promotion and the exact grants retained for retirement.
Other plan-only tests cover
[deployment](tests/deployment.tftest.hcl),
[runtime authority](tests/runtime_authority.tftest.hcl),
[completion delivery](tests/completion_delivery.tftest.hcl),
[Scheduler infrastructure](tests/scheduler_infrastructure.tftest.hcl),
[ECS task deployment](tests/ecs_task_infrastructure.tftest.hcl) and
[foundation-contract reads](tests/foundation_contract.tftest.hcl), with additional wiring tests
in each account root. They cover trust, backend/broker scope, exact role/boundary
pairings, service-scoped `PassRole`, Lambda/artifact/KMS restrictions, separate
ceilings and grants, policy size and rejected inputs. Coverage also checks invocation
and launcher restrictions, preservation of caller statements, optional-scope
compatibility, exact delivery resources and required queue/SNS destination conditions.
Task cases cover approved families/log groups, required roles, regional reads,
absent launch/retirement grants and rejected job keys. Contract cases cover default
opt-out, exact Plan-only reads and rejected parameter scopes. The combined
policy-size case includes completion, Scheduler, task deployment and contract reads.
Module tests render policy JSON locally with fixed AWS identity data; account
tests use mocked AWS. All runs are plan-only and included in the Terraform Module
Tests workflow. They do not establish effective authorization in a deployed AWS account.

For broker packages published into the shared release-artifact bucket, account
bootstrap must also register the publisher and promote the matching exact object
version in that bucket's reader policy. The deployment grant alone cannot override
the bucket restrictions. Publishing and promotion are separate authorities; see
[the broker artifact guide](../../.github/broker-artifacts/README.md).

Optional `evidence_capture` adds capture-only S3 writes and service-scoped KMS use to
the broker execution role's account-owned ceiling. Launcher, task and Scheduler
ceilings gain no capture access, and application deployment roles gain no evidence
publication authority. Match the destination exported by account bootstrap with the
application's broker configuration; `null` preserves existing ceilings.

## Optional retirement executor

Set `retirement_environment` to a distinct protected GitHub Environment to create
`<name_prefix>-retire`; the default `null` creates no additional identity. The
combined configuration reuses Apply's grants and boundary. Protected deployment
keeps the exact grants behind a dedicated retirement boundary and an independent
role-level denial of ordinary deployment writes. This limits execution to
inspection, backend access, approved preparation and removal. Both configurations
deny detaching AWS `AWSDenyAll` to preserve writer quarantine.

The protected retirement boundary combines the application writer's backend
permissions, mandatory deployment denials and shared discovery, key, mapping
and artifact reads with its own configuration and removal actions. It does
not inherit the completed Plan document. Plan-only foundation contract and
API service resources stay out of the executor's boundary.

For protected retirement, fence ordinary writers, including Security, before
removing any runtime roles. Keep each role registered until Retirement has
removed its inline policies, detached its approved managed policies and deleted
the role. Removing the registration first revokes the required cleanup grants.
While the registration remains, Security could recreate a missing role. Keep
the fence in place through interruptions until bootstrap removes the retired
registrations and boundaries and verifies that the roles and grants are gone.
Without a retirement executor, removal requires separately authorized cleanup.
Security cannot perform it.

Register the executor's `retirement_role_arn` in the application's state backend and, when
fencing is configured, in the retained-authority inventory. Account roots enforce
separate trust from their other registered execution and operational environments.
This identity does not establish drain, approve a saved plan, disable table deletion
protection or provide a complete retirement workflow. Coordinated execution and
safe fence removal require their protected lifecycle procedures; AWS delivery
remains disabled pending qualification.

### Optional retirement planner

`retirement_plan_environment` adds a separate retirement Plan identity when
`retirement_environment` is configured. It reuses the existing Plan grants and
boundary, with backend locking but no state-write or teardown grant. Register
`retirement_plan_role_arn` with the application state backend and retained fencing
authorities. See the [protected lifecycle workflow](../../.github/lifecycle/README.md).
