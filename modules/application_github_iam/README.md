# Application GitHub IAM Module

This module creates separate GitHub OIDC Plan and Apply roles for one
application/environment. Account-bootstrap owns these identities and their
permission boundaries; they are separate from the application workload state.
The module reuses the account's existing GitHub OIDC provider.

**Current scope:** backend access only. Scoped application infrastructure
deployment permissions and the remaining broker invocation controls are still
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
KMS encryption/decryption is restricted to the selected account, regional S3
service and bucket ARN encryption context, matching the backend's S3 Bucket Keys.
Each role's managed policy is both attached as its grant and used as its initial
permissions boundary. Both remain under account-bootstrap control.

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
  }
}
```

Supply `backend` from the dedicated backend's reviewed
[`iam_resources` output](../application_state_backend/outputs.tf). The bucket and
CMK remain in state-bootstrap; the roles remain in account-bootstrap. Configure
the backend's Plan/Apply access with the same role ARNs returned by this module.
The backend and this module must use the same AWS account and region.

## Module Interface

All inputs are required; see [variables.tf](variables.tf).

| Input | Purpose |
| --- | --- |
| `name_prefix` | Unique application/environment prefix; roles are named `<name_prefix>-plan` and `<name_prefix>-apply` under `/application-deployment/` |
| `environment` | Environment tag |
| `oidc_provider_arn` | Existing GitHub OIDC provider in the current AWS account |
| `github` | Exact repository subject segment and distinct Plan/Apply GitHub Environment names |
| `backend` | Exact dedicated bucket, state object, lock object and regional CMK ARNs |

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
not configure those protections. The initial boundary limits identity-policy
grants; it does not establish all explicit broker-invocation and bypass denials
required by the broader deployment design.

## Tests

Coverage comprises **14 offline Terraform tests**: eight
[module tests](tests/deployment.tftest.hcl) for trust, backend grants and rejected
inputs, plus two wiring tests in each account root. Module tests render policy
JSON locally with fixed AWS identity data; account tests use mocked AWS. All runs
are plan-only and are included in the Terraform Module Tests workflow. They do
not establish effective authorization in a deployed AWS account.
