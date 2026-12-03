# Foundation Application Contract

Publishes selected, non-secret foundation references to AWS Systems Manager
Parameter Store so an application deployment can use them without reading
foundation Terraform state. The foundation owns the parameter and its contents;
application state continues to own workload resources.

## Baseline Configuration

Publication is disabled by default through the baseline's optional
`foundation_application_contract` input. The `dev`, `staging` and `prod` environment
roots forward this input and expose the resulting publication metadata.

To configure publication, select existing foundation repositories, admission
gates, and application job keys, and supply the full reviewed source commit.
Replace the SHA placeholder:

```hcl
foundation_application_contract = {
  foundation_revision         = "<full-reviewed-40-character-commit-sha>"
  ecr_repository_keys         = ["worker"]
  job_admission_applications  = ["reports"]
  job_encryption_applications = ["reports"]
}
```

The selected entries must exist in the foundation's `repositories`,
`job_admission_applications`, and `job_encryption_applications` inputs. Missing
selections fail rather than being silently omitted. All selection sets default
to empty; setting the whole input to `null` creates no publication. Instantiating
this module directly creates one parameter.

## Published Contract

The path is `/<cloud_name>/<environment>/contracts/foundation/v1`. It contains
schema-v1 JSON in a Standard-tier `String` parameter with a hard **4,096-byte
UTF-8 limit**. Oversized payloads fail; they are not truncated or automatically
upgraded to another tier.

The document includes account, Region, environment and source revision; network
and database references; ECS and GuardDuty metadata; selected ECR repositories;
logging and alarm configuration; KMS key ARNs; and selected admission gates.
Subnet maps retain Availability Zone keys. Database engine version reflects the
provider's observation at refresh, and database lifecycle eligibility flags remain
`false`. The exact fields are defined in [variables.tf](variables.tf) and
[locals.tf](locals.tf).

Selected job keys appear under `application_job_keys`, keyed by application ID,
with `request_queue_cmk_arn`, `completion_queue_cmk_arn`, `execution_ledger_cmk_arn`,
and `logs_cmk_arn`. Creating [application job keys](../security/README.md#application-job-keys)
does not automatically publish them. With no selection, this optional schema-v1
field is omitted and existing payload bytes are preserved; the same byte limit applies.

The foundation wiring excludes master credentials and the master-secret ARN.
Do not supply application secrets, credentials or customer data in any field:
the value is deliberately visible in Terraform plans. All authorized readers can
read the complete published document; access is not filtered by application or
JSON field. Published references do not grant resource access or prove live health.

## Module Interface

| Input | Purpose |
| --- | --- |
| `cloud_name`, `environment` | Foundation namespace used in the parameter path |
| `foundation_revision` | Full lowercase 40-character reviewed source commit SHA |
| `foundation` | Typed projection of the non-secret infrastructure fields |

All module inputs are required. The `publication` output contains `name`, `arn`,
AWS `version`, `schema_version` and `value_sha256`. The digest describes the
Terraform-generated JSON; ARN and version can remain unknown until Apply.
Version and digest are metadata outside the JSON payload.

## Reading and Approving a Publication

Account bootstrap can configure
[`application_github_iam.foundation_contract_parameter_name`](../application_github_iam/README.md)
with this parameter's exact path. It grants Application Plan only
`ssm:GetParameter`, without foundation-state access. Apply receives no additional
SSM permission.

Use the [`application_foundation_contract` reader](../application_foundation_contract/README.md)
to check the current publication during Plan against independently supplied
approval metadata and select the references your application needs. Selecting
a job application requires its admission gate and all four dedicated job keys.

Publication is not deployment approval. Terraform can write the parameter before
the rest of Foundation Apply finishes. The protected release process must read
the exact SSM Value bytes after a successful full Apply and validation, then bind
the parameter identity, AWS version, digest, source revision, eligibility epoch
and application saved-plan digest to its approval. It must recheck the current
publication before Apply under the shared environment release lease.

The protected release coordinator and shared lease remain separate work.
Keep workload activation disabled pending qualification; neither this parameter
nor its Terraform output proves deployment eligibility.

## Tests

[Offline tests](tests/publication.tftest.hcl) cover the allowlisted document,
source revision, GuardDuty metadata, optional job-key inventory, exact byte limit
and multibyte overflow. Baseline and environment suites cover optional publication
and wiring. The [reader suite](../application_foundation_contract/tests/reader.tftest.hcl)
has 42 mocked, plan-only runs covering publisher compatibility, publication
matching, reference selection, and rejection cases. These checks are not live
AWS qualification.
