# Application Jobs Reference Root

A generic root configuration for one application's jobs in one environment.
It calls [application_jobs](../../modules/application_jobs/README.md) and owns
its backend and AWS provider configuration. Real adopter roots belong in the
adopter's repository and use a separate application state. Foundation resources
and bootstrap administration retain their existing owners.

This root keeps runtime delivery disabled. The broker Lambda and mappings are
absent by default; a protected `broker_lambda_package` can create them with
concurrency zero and mappings disabled. Schedules and the completion rule remain
disabled. Use the [protected release workflows](../../scripts/deployment/README.md)
and [artifact promotion procedure](../../.github/broker-artifacts/README.md);
gate initialization and live qualification remain prerequisites for activation.

## Configuration

Use the following independently reviewed inputs for the same application/environment:

| Input | Source |
| --- | --- |
| Backend bucket, key, Region, CMK, encryption and locking settings | `application_state_backends[application].backend` from state-bootstrap |
| Plan/Apply role selection | `application_deployment_roles[application]` from account-bootstrap |
| Runtime boundary map | `application_runtime_permissions_boundary_arns[application]` from account-bootstrap |
| Expected publication identity and digest | Protected approval metadata, independently of the SSM value being checked |
| `approved_launcher_task_definition_arns` for a v2 broker | [Protected application target](../../.github/broker-artifacts/README.md#selecting-launcher-revisions) |
| Job images, commands, permissions, and schedules | Reviewed application configuration |

The `jobs` output describes registered tasks. The separate
`launcher_task_definition_arns` output reports the revisions selected for the
launcher policies. A protected release can register a new image while keeping
launchers pinned to approved revisions. Without a selection, the underlying
module follows registration. The protected v2 release workflow requires a
complete selection and rejects application-supplied overrides.

Bootstrap outputs are handed off as reviewed configuration; the application root
does not read bootstrap or foundation Terraform state. Referenced boundary policies,
deployment scopes, foundation gates/keys, repositories, and any Scheduler DLQ key
grants must already be configured by their owners.

[backend.hcl.example](backend.hcl.example) shows the backend configuration shape.
Use the exact `application.tfstate` key and the **default Terraform workspace**.
Each application/environment gets its own backend and working directory; do not
use workspaces to multiplex applications or reuse a cached backend across targets.

Backend configuration is separate from Terraform input variables. The protected
runner must supply reviewed settings at initialization and bind the effective
backend to the intended application/environment. Native S3 locking protects that
state; it does not provide the cross-state foundation/application release lease.

[terraform.tfvars.example](terraform.tfvars.example) illustrates job inputs with
synthetic, non-deployable values. Replace them with independently approved values.
Optional inputs and their shapes are documented in
[variables.tf](variables.tf) and the composition module. Optional `queue_age_alarm_threshold_seconds` tunes request/completion age alarms;
`broker.observability` exposes their namespace and alarm references. Security validations stay
in the composition and its children; this root forwards their inputs unchanged.

Supply credentials externally for both backend and provider. The provider restricts
the account with `allowed_account_ids`; the backend example has its own account
restriction because it initializes separately. Neither configuration assumes a
role or embeds credentials. The protected runner chooses the application Plan or
Apply identity; account checks alone do not establish that role's authorization.

The local module source supports testing this repository at one revision. When
copying the root into an adopter repository, replace it with a reviewed full commit
SHA, for example the merged composition revision:

```hcl
source = "git::https://github.com/jcub-i0/terraform-secure-baseline.git//modules/application_jobs?ref=019007e9ed2de5962a6bfa2634c8d4ba7624e3b9"
```

## Outputs and deployment boundary

The root exposes `name_prefix`, `foundation_publication`, `foundation`,
`job_infrastructure`, `jobs`, `broker`, and `scheduler`. These preserve the module's
resource identities and `terraform_value_sha256` for protected release preparation.
They do not approve a runtime catalog or prove effective permissions/connectivity.

All reader inputs must be known during Plan. Plan has the exact foundation SSM read
grant; Apply does not. An independently authorized coordinator must recheck the
current publication and eligibility before a reviewed saved plan is applied and
hold the required release coordination. The protected release workflow supplies that coordination.
The existing image-publishing workflow is not the application-state writer.

## Offline checks

From a fresh checkout, without initializing a real backend:

```bash
terraform -chdir=examples/application_jobs init -backend=false -input=false -lockfile=readonly
terraform -chdir=examples/application_jobs validate
terraform -chdir=examples/application_jobs test
```

The root tests override the provider and AWS reads, leave new resource identities
unknown, and use plan-only runs. They cover output wiring, optional scheduling,
and disabled runtime. The composition suite owns the existing rejection tests.
These checks do not contact S3 or qualify real provider credentials, backend
policies, or deployed AWS behavior. Do not add this root to a live Apply workflow
until the protected deployment controls and deployment authorization are in place.

`retirement_mode` is reserved for protected lifecycle preparation and defaults to
false. It prepares the application ledger for a later coordinated Destroy while
keeping delivery disabled; ordinary release inputs cannot select this mode.
