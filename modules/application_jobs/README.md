# Application Jobs

Composes standalone ECS jobs, workload IAM, a protected job broker, and optional
Scheduler schedules for one application/environment in application-owned state.
It reads approved foundation references through `application_foundation_contract`;
the foundation continues to own the cluster, repositories, admission gate, and keys.
See the [reference root](../../examples/application_jobs/README.md) for backend,
provider, and application input wiring.

Runtime delivery is disabled. By default the broker Lambda and mappings are absent.
An optional protected `broker_lambda_package` creates them with concurrency zero
and mappings disabled; schedules and the completion rule remain disabled.
There is no activation input. Follow the [protected artifact promotion guide](../../.github/broker-artifacts/README.md)
before selecting a package; live qualification is required before activation.

## Inputs

| Input | Purpose |
| --- | --- |
| `cloud_name`, `environment`, `application_id` | Derive the account-bootstrap naming scope `<cloud>-<environment>-<application>` |
| `account_id`, `primary_region` | Expected deployment target |
| `expected_publication` | Independently approved parameter name, ARN, version, value SHA-256, and foundation revision |
| `runtime_permissions_boundary_arns` | Account-bootstrap output map keyed by exact runtime role name |
| `jobs` | Required nonempty map of job configurations |
| `approved_launcher_task_definition_arns` | Optional map of exact approved revision ARNs for all current jobs. Defaults to `null`. |
| `schedules` | Optional map targeting declared job keys; defaults to `{}` |
| `broker_lambda_package` | Optional approved S3 `{bucket, key, version_id}`; defaults to null and never enables delivery |
| `admission_generation` | Protected catalog generation; required when schedules are configured |
| `on_demand_producer_role_arns` | Additional exact queue producer identities; defaults to `[]` |
| `queue_age_alarm_threshold_seconds` | Optional independent request/completion thresholds; both default to 900 seconds |
| `retained_completion_job_keys` | Previous job families whose completion events still need coverage; defaults to `[]` |

The expected parameter path is `/<cloud_name>/<environment>/contracts/foundation/v1`.
Supply release inputs independently of the parameter being checked and keep them
known during Plan. The reader's protected-release requirements still apply.

Each job specifies `repository_key`, `image_digest`, `cpu`, and `memory`. Images
are constructed from the selected foundation repository URL and immutable digest.
Sidecars use the same repository-key/digest model. Optional task settings include
architecture, command, environment, secret references, volumes, mounts, ephemeral
storage, and container dependencies. See [variables.tf](variables.tf) for the shape.

Secret references do not grant IAM access. Set `execution_secret_arns`,
`execution_ssm_parameter_arns`, and `task_execution_kms_key_arns` explicitly for
startup access; `task_role_managed_policy_arns` controls application task policies.
Supply secret references, not secret values, in configuration.

Every generated role must have its exact account-owned
`application-runtime/<role-name>-boundary` policy. Account bootstrap owns these
policies and the deployer's scope; this module only attaches them. Extra boundary
entries are ignored. There is no shared-boundary fallback.

Scheduler roles are added to the request queue's producer allowlist alongside
explicit on-demand roles. With neither, all request submissions are denied.
On-demand producers still need separate SQS/KMS identity grants and approved broker
catalog entries. Queue authorization alone does not authorize a job.

The application request key encrypts the request queue, processing DLQ, and
Scheduler DLQs; separate completion, ledger, and log keys protect those resources.
Foundation configuration must approve each Scheduler DLQ in its key policy.

Broker signals, Lambda health, and queue-age alarms use the foundation alarm
topic. See [broker observability](../ecs_job_broker/README.md#job-observability)
for thresholds and interpretation; alarms do not establish application success
or authorize recovery.

## Registering and promoting worker revisions

Omitting `approved_launcher_task_definition_arns` or setting it to `null` keeps
each launcher on the task definition registered by this module. A protected
caller can instead pin every launcher to a previously approved revision.
Supply exactly the keys in `jobs`. Each value must be the full ARN of a positive
revision of `<name_prefix>-job-<job_key>` in this deployment. Retained completion
families do not receive launcher permissions.

For example, keep the launcher on revision 17 while registering revision 18.
The registered inventory then reports 18, and the launcher still permits 17.
After verifying the new definition, change only the approved selection in a
separately reviewed plan. Completion filters cover current and retained families
even while the new revision is unknown.

Before adoption, verify the current launcher policies and pin those exact
revisions without changing the images. Review the plan for unexpected changes.
The module checks ARN scope and inventory coverage. Protected automation must
verify the approval, image digests, roles and catalog, and reject missing or
unknown selections once enrolled. Keep these controls outside developer release
inputs. Selecting a revision leaves admission and delivery controls unchanged.

## Outputs

| Output | Contents |
| --- | --- |
| `name_prefix` | Derived application naming scope |
| `foundation_publication` | Observed publication identity, including `terraform_value_sha256` |
| `foundation`, `job_infrastructure` | Reviewed shared references, selected gate, and four job keys |
| `jobs` | Per-job registered task definition, execution/task/launcher roles, and log group |
| `launcher_task_definition_arns` | Task revision selected for each launcher policy |
| `broker` | Optional Lambda identity, execution role, request queue, processing DLQ, ledger, logs, completion transport, and `observability` namespace/alarm references |
| `scheduler` | Group, disabled schedules, and execution roles with IAM unique IDs |

These outputs support release preparation; they are not catalog approval or proof
of effective IAM, networking, or runtime health. The publication digest describes
the Terraform string, not an independently verified raw-byte approval.

Task-definition revisions are retained for protected platform cleanup.
`retained_completion_job_keys` preserves event-filter coverage only: it does not
retain removed job roles or log groups. Drain jobs before removing their support
resources, and retire old families only after pending tasks and events are resolved.

## Testing

Native plan-only tests cover composition, disabled delivery, first plans with
unknown resource identities, and security-relevant input relationships. AWS reads
are overridden; tests do not create AWS resources. Effective IAM/KMS permissions,
delivery, lifecycle coordination, and application behavior require live qualification.

After initializing this module with the backend disabled, run
`python3 scripts/tests/test-job-revision-registration.py -v` from the repository
root to inspect the rendered launcher policies and completion patterns.

Optional `evidence_capture` forwards the account-bootstrap capture destination to
the broker and exposes it in the `broker` and standalone `evidence_capture` outputs. Its prefix must belong to this
application and its key must match this account and Region. Supply the same values
when preparing the protected broker package; the saved-plan check rejects a different
destination. This input does not enable delivery.

`retirement_mode` defaults to false. Protected retirement preparation may set it to true
to permit subsequent deletion of the application-owned job ledger; encryption and PITR remain
configured. This does not change admission records or enable runtime delivery.
Use it through the [coordinated lifecycle workflow](../../.github/lifecycle/README.md).
