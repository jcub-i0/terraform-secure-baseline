# Application Foundation Contract

Reads the foundation's non-secret SSM publication without accessing foundation
Terraform state. It checks the publication against independently supplied
expectations and returns the references selected by the application.

This module creates no AWS resources or IAM grants. Account bootstrap must grant
the Application Plan role `ssm:GetParameter` on the exact parameter through
`application_github_iam.foundation_contract_parameter_name`. All reader inputs
must be known during Plan; avoid dependencies on resources changing in that plan.

## Inputs

| Input | Purpose |
| --- | --- |
| `account_id`, `primary_region`, `environment` | Expected deployment target from protected configuration |
| `expected_publication` | Required object with `name`, `arn`, AWS `version`, `value_sha256`, and full `foundation_revision` commit SHA |
| `ecr_repository_keys` | Exact repository selections; defaults to an empty set |
| `job_application_id` | Application whose admission gate and four job keys are required; defaults to `null` |

Supply approval metadata independently of the parameter being checked. The reader
reads the current unqualified name with decryption disabled and requires a `String`
parameter. A changed version or digest fails; it does not retrieve historical
versions or labels to reuse an obsolete approval.

Schema v1 is supported, including documents that omit `application_job_keys` when
jobs are not selected. Unknown fields require a reviewed reader update. Missing
selected entries fail without fallback. Selecting jobs requires that application's
admission gate and all four dedicated keys. Database lifecycle eligibility flags
must remain `false` for this reader version.

## Outputs

| Output | Contents |
| --- | --- |
| `foundation` | Target identity and explicit network, database, ECS, shared security, logging, monitoring, and capability fields |
| `ecr_repositories` | Only requested entries, retaining name, ARN, repository URL, and foundation ownership |
| `job_infrastructure` | `null`, or `application_id`, `admission_gate`, and `keys` for the selected application |
| `publication` | Observed name, ARN, AWS version, schema version, foundation revision, and `terraform_value_sha256` |

Subnet maps preserve Availability Zone keys. Foundation ARN references must stay
in the expected account and Region; the exact regional GuardDuty agent repository
is the explicit cross-account exception. References do not grant access or prove
live health or connectivity. Output selection is not field-level confidentiality:
the whole non-secret SSM value is read and can appear in application state.

## Protected Release Requirements

The digest is computed over the provider-returned Terraform string before JSON
decoding or reserialization. Terraform normalizes Unicode, so this output is named
`terraform_value_sha256`. The protected release process must independently hash
the exact UTF-8 Value bytes returned by SSM and verify publication eligibility.

The reader does not implement the approval epoch, application source/plan binding,
shared environment release lease, or independent pre-Apply recheck. The protected
workflow must reject deferred reads and unknown publication metadata. These
controls remain required before deployment; matching data alone is not approval.
Keep broker delivery and schedules disabled pending qualification.

## Tests

The native Terraform tests use mocked providers and plan-only runs to cover
publisher compatibility, publication matching, selected outputs, supported schema,
and security-relevant rejection cases. They do not establish effective AWS IAM,
live resource state, or release coordination behavior.
