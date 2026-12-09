# Foundation retirement authority

Account bootstrap can create a separate foundation retirement executor and saved-plan
upload/download roles. `foundation_retirement` defaults to `null`. This configures
authority; it does not enable retirement workflows, relax deletion protections or
activate job delivery. No new bucket or Terraform state is introduced.

The account root's `foundation_retirement` output contains `executor` and `artifacts`
references. The executor lives under `/foundation-retirement/`; transport roles use
`foundation-retirement-plans/` in the existing bootstrap artifact bucket.

## Configure approved scope

Use an exact protected GitHub Environment in the foundation repository, distinct from
ordinary deployment, application retirement and operational subjects. Configure GitHub
review/deployment protections separately: the OIDC subject does not identify a specific
workflow file. Foundation repository/Environment wildcard patterns are rejected when
retirement is enabled.

The executor has explicit grants, a compact API permissions boundary and a protected
resource/data guard. It does not inherit ordinary Apply's `AdministratorAccess`.

Account input example (partial scope, not a complete teardown authorization):

```hcl
foundation_retirement = {
  github_environment = "dev-foundation-retire"
  resources = {
    ecs = ["arn:aws:ecs:us-east-1:123456789012:service/example-dev/api"]
    gates = ["arn:aws:dynamodb:us-east-1:123456789012:table/example-dev-demo-job-admission-gate"]
  }
  retained_key_arns = ["arn:aws:kms:us-east-1:123456789012:key/11111111-1111-1111-1111-111111111111"]
}
```

Replace example references with the reviewed applied foundation inventory. Bootstrap
configuration is authoritative; appearing in state or a plan does not grant a resource
permission. Existing outputs can supply references for review. No automatic
inventory-to-IAM expansion or application-state read is introduced.

| Input | Purpose |
| --- | --- |
| `github_environment` | Exact protected Environment; required when configured. |
| `resources` | Exact ARNs grouped by the fixed capabilities below. Defaults to empty. |
| `disposable_bucket_arns` | Workload buckets approved for configuration removal and permanent object/version deletion. Defaults to empty. |
| `deletable_key_arns` | Exact keys approved for scheduled deletion. Defaults to empty. |
| `retained_key_arns` | Keys that must survive, including retained snapshot/archive keys; cannot also be deletable. |
| `secret_decrypt_key_arns` | Exact keys needed for managed-secret refresh, restricted to Secrets Manager in this account/Region. |
| `account_controls` | Explicit account/Region opt-ins: `config`, `securityhub`, `inspector`, `event_bus_policy`. Defaults to empty. |
| `protected_resource_arns` | Additional retained assets, aliases and identities. These are denial scopes, not grants. |

The account roots automatically protect coordination/artifact storage, registered
application backends, bootstrap/operational identities and selected application job
resources. They retain backend/coordination/artifact keys and known bootstrap aliases.
Additional retained assets and aliases still require explicit registration.

| Group | Supported `resources` keys |
| --- | --- |
| Network | `network`, `firewall` |
| Workload | `ecs`, `scaling`, `functions` |
| Data | `database`, `gates`, `secrets`, `backup` |
| Ingress | `load_balancing`, `waf` |
| Delivery | `event_delivery`, `queues`, `topics`, `repositories` |
| Observability | `logs`, `alarms`, `trails`, `delivery_streams` |
| Security/support | `parameters`, `maintenance`, `service_settings`, `detectors`, `analyzers`, `insights` |
| IAM/aliases | `iam_roles`, `iam_profiles`, `iam_policies`, `key_aliases` |

The [catalog](../modules/platform_github_iam/retirement_locals.tf) defines each capability's
fixed API grants. Wildcard grant resources, unknown capabilities and foreign-account/Region
ARNs are rejected. S3 account ownership is enforced with `aws:ResourceAccount`.
Discovery reads are broader than individual mutations; secret values and state objects
have separate grants. Supply log-group ARNs without `:*`; the module adds their child
ARN form. WAF disassociation uses the load-balancer scope, SNS subscription removal uses
topic ARNs, and Backup selection removal uses its plan ARN.

## Retained authority and storage

Retirement requires `release_coordination.job_fencing`. Add all three exact IAM role
ARNs to its existing `retained_authority_role_arns`, outside `writer_role_arns` and
`administrator_role_arns`:

```text
role/foundation-retirement/<name-prefix>-foundation-retire
role/release-artifacts/<name-prefix>-foundation-retirement-upload
role/release-artifacts/<name-prefix>-foundation-retirement-download
```

Preserve the existing inventory. Operational fencing records must bind live RoleIds.
Registration does not establish quiescence or authorize lifecycle execution.

The executor reads/writes only `baseline/<environment>.tfstate`, releases its `.tflock`,
and uses the exact backend key through S3. It cannot delete state/history, administer
the backend, or mutate coordination/job records. Separate transports do not inherit
deployment authority. Later lifecycle code must bind approved artifact VersionIds/digests.

Before separately approved live retirement, the **workload's** existing
`bucket_admin_principals` must admit the exact executor if it needs to remove centralized
or ALB log-bucket policies. Preserve existing administrators. Do not add the executor to
state-stack or release-coordination administrators. The workload policy exception is not
an IAM grant: the executor still cannot replace bucket policies, change versioning or
administer an unapproved bucket. Register disposable buckets only after data disposition
approval; that grants permanent object-version deletion, not just empty-bucket removal.

## Remaining lifecycle requirements

IAM does not constrain every retirement-only field value. ECS capacity and SQS/SNS policy
setters require protected saved-plan checks. Account-control opt-ins can affect the whole
selected account/Region; exclude centrally managed/shared controls. EventBridge policy
removal is a separate opt-in because `RemovePermission` lacks resource-level authorization.

The executor cannot remove `AWSDenyAll`. Fenced roles require the protected cleanup handoff
before deletion. It receives no regional ECS task-definition deregistration, ECR image purge
or Backup recovery-point deletion authority. Existing foundation task definitions and
durable-data cleanup must be reconciled through the approved lifecycle/cleanup path before
a complete Destroy can succeed. Retained assets and keys need an approved ownership and
disposition handoff, rather than relying on failed deletes to preserve them.

Policy sizes are checked without widening permissions: one boundary, up to nine grant
attachments and one protected inline guard. Large inventories may need reviewed grouping
changes. Offline tests cover policy scope, trust, budgets and wiring; they do not establish
effective permissions or successful teardown. AWS jobs and runtime delivery remain disabled.
