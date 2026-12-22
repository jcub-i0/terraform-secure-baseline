# Release coordination

Bootstrap-owned storage and IAM for protected foundation/application releases in one environment. The account root owns these resources so they survive normal foundation and application retirement.

The module creates an encrypted DynamoDB coordination table, a private versioned S3 bucket for sensitive saved-plan bundles, dedicated KMS keys, a coordinator role, and per-application upload/download roles. Reuse the existing account GitHub OIDC provider. Application backend buckets remain separate.

## Authority

| Identity | Access |
| --- | --- |
| Coordinator | Exact coordination table, current foundation SSM parameter, and saved-plan object versions; no infrastructure deployment or state access. |
| Optional operator | Reviewed initialization, cancellation and recovery transitions; exact-table reads/writes and a separate evidence prefix in the existing artifact bucket. No deployment, IAM administration or state access. |
| Optional job-admission controller | One application’s gate transitions, first-use accounting creation, read-only release evidence and its own retained-evidence prefix. No counter updates, deployment or task-launch authority. |
| Optional job-recovery inspector/operator | Separate read-only inspection and protected per-application ledger repair. Neither can launch/stop tasks or open admission; the operator writes decision receipts, not source evidence. |
| Application upload | Write bundles under that application's `plans/<application>/` prefix. |
| Application download | Read explicit object versions under the same application prefix. |
| Optional foundation upload/download | Write bundles or read explicit versions under `foundation-plans/`, using separate foundation Plan/Apply subjects. |
| Explicit administrators | Key and storage administration, including protected reconciliation. Supply the actual account-bootstrap applier. |
| Optional access recovery | Policy inspection/repair on both module-owned KMS keys, the artifact bucket and coordination table. No artifact or record access is granted. |

Each generated role uses its scoped managed policy as both its permission grant and permissions boundary. Artifact roles reuse the corresponding exact Plan/Apply GitHub Environment subjects. They acquire fresh OIDC credentials separately from the existing deployment roles. GitHub Environment and workflow protections must be configured independently; an OIDC Environment subject does not identify a particular workflow file.

## Configuration and outputs

Required inputs are `name_prefix`, `environment`, the existing `oidc_provider_arn`, exact coordinator `github` repository/Environment, `administrator_role_arns`, the unqualified `foundation_contract_parameter_name`, and a dedicated `artifact_bucket_name`. Optional `applications` maps application IDs to exact repository/Plan/Apply Environment subjects. Optional `foundation` supplies the corresponding foundation trust; null creates no foundation transport roles.

Use distinct coordinator, operator, foundation Plan/Apply, and application Plan/Apply subjects. Keep administrators and access recovery separate from all Terraform execution identities. The account roots derive application transport configuration from `application_deployments` and default `release_coordination` to `null`, creating no resources. Set `release_coordination.foundation_artifacts_enabled` only when configuring the protected foundation transport; it defaults to false and requires an explicit foundation Apply Environment.

`coordination` exports the table/key/role and publication references. `artifacts` exports the bucket/key and each application's key prefix and transport roles, plus optional `foundation` transport references. These outputs are infrastructure references, not release approval.

Set `operator_github` to an exact protected repository/Environment to create the optional operator role; the account roots expose it through `release_coordination.operator_github`. Both default to absent. The `operator` output (root: `release_operator`) provides its role and `operator-evidence/` prefix. Existing storage, state ownership and transport identities are reused.

The protected [operator workflow](../../.github/release-operator/README.md) supports independent review by default and an explicit single-operator option. GitHub approval settings are managed separately from this AWS module. Coordinator/operator table reads include `Scan` for the bounded first-use history check. IAM limits authority; protected code and approval enforce the permitted record transitions.

Optional `broker_artifacts` registrations create one candidate publisher per
application under `broker-artifacts/<application>/` in the existing bucket/key.
Account roots expose this through `release_coordination.broker_artifact_publishers`.
The publisher cannot deploy or promote its output. An independently promoted
package admits that application's Plan and Apply roles to the exact object
version. For a protected deployment the account root sets
`broker_artifacts[application].protected_deployment` and replaces Apply with
Security. Release and Promotion cannot read the broker package. See the
[publication and promotion guide](../../.github/broker-artifacts/README.md).

Optional `job_admission_controllers` maps registered application IDs to a separate
protected GitHub repository/Environment and the existing gate/ledger CMK ARNs.
Account roots forward it through `release_coordination.job_admission_controllers`
and export the same-named output. It defaults to `{}`. No new table, bucket or key
is created. The coordinator and application controller can read and condition-check
the gate, its `catalog:v1:current` item and ledger accounting within their scope.
Only the controller performs approved gate transitions. Neither role can publish
catalogs. See the [six-command control guide](../../.github/job-admission/README.md).

Protected releases consume a reviewed CLOSED/DRAINED job snapshot and recheck it
at both reservation and execution claim. First installation uses an explicit
protected policy; successful Apply leaves admission closed. See the
[release conditions](../../.github/job-release/README.md) for registration and order.

## Access recovery

`access_recovery_role_arns` defaults to `[]`. Supply exact existing same-account
IAM role ARNs, separate from administrators and operational identities. The module
creates no recovery role and changes no role trust. The `coordination` output
includes the configured set; account roots expose it through `release_coordination`.

Resource policies grant these roles only:

- Both module-owned KMS keys: `kms:DescribeKey`, `kms:GetKeyPolicy`, `kms:PutKeyPolicy`.
- Artifact bucket: `s3:GetBucketPolicy`, `s3:PutBucketPolicy`.
- Coordination table: `dynamodb:GetResourcePolicy`, `dynamodb:PutResourcePolicy`.

The grants name the roles directly. Applicable SCPs, permissions boundaries,
session policies and explicit denies still constrain effective access. The bucket
and table explicitly deny these roles all other operations on their resources.
Recovery is excluded from ordinary administrators, record access and artifact
readers/writers; the key policies grant it no cryptographic operations. TLS and
artifact-encryption restrictions remain intact.

When fencing is configured, include every access recovery role in
`job_fencing.retained_authority_role_arns` and exclude it from `writer_role_arns`.
Account roots also protect explicitly registered recovery roles from foundation
retirement, including roles created outside those roots. Retention registration
alone grants no access.

Policy repair is privileged: an authorized recovery operator can rewrite the
policies that enforce these restrictions. This is an access-restoration path, not
a security boundary against that operator. Keep trust and resource ARNs in reviewed
private inputs, and preserve the administrator and recovery settings on later
plans. Empty recovery input adds no recovery grants or deny exceptions.

After deployment, verify role assumption, policy reads and denied data access.
Successful reads do not prove policy writes; qualify approved policy-repair writes
separately. Terraform tests do not establish live effective permissions.

## Controller integration

The protected controller must own eligibility and reservation records. Terraform creates no items. Table TTL is disabled, and unresolved operations must not be released merely because a timer or workflow expires. Deletion protection, point-in-time recovery, and Terraform destruction guards preserve the storage; recovery still needs an explicit protocol.

Saved plans can contain sensitive values. Use the upload role for a single-part `PutObject` with explicit `aws:kms` encryption, the returned artifact key ARN, and Bucket Keys enabled. Record the returned object `VersionId` and a content digest; download that exact version. The role does not include multipart cleanup/list permissions. Protect approval and the manifest independently from the uploader. This bucket has no automatic expiration; protected retention must preserve unresolved releases and their keys.

This module supplies infrastructure only. The [offline coordinator](../../scripts/deployment/README.md#offline-release-coordinator) implements conditional eligibility/operation transitions and a synthetic command-line harness. The release/operator workflows remain disabled pending qualification; Terraform initializes no records and application/broker delivery stays disabled. Resource policies do not protect against an administrator who can rewrite the governing IAM policies or trusted workflow; close those authority paths before live use.

## Job recovery

Optional `job_recovery` registers separate inspection/mutation GitHub Environments
and an exact ECS cluster per application, alongside its `job_admission_controllers`
entry. The matching output exports role ARNs, trust configuration and evidence
prefix. The account roots pass this through `release_coordination.job_recovery`;
the default empty map creates no recovery identities.

Recovery reuses the gate, execution ledger, coordination table and encrypted
artifact storage. Protected platform administrators or the separate evidence
publisher supply versioned sources; recovery writes only its own decision/result
receipts. All AWS jobs
remain disabled pending qualification. See the [commands and evidence contract](../../.github/job-recovery/README.md).

## Writer fencing and evidence

Optional `job_fencing` registration creates separate inspection, fence-installation
and source-publication roles. The fencer can attach only AWS `AWSDenyAll` to the
exact registered writer roles; it cannot remove fences, deploy resources or repair
job records. Register retained recovery authorities separately. All three GitHub
Environments must be distinct from deployment and other operator identities.

The fencer shares one exact writer-role list for inspection and attachment, with
a separate read-only grant for retained authorities. An explicit deny on
`iam:AttachRolePolicy` uses `ArnNotEqualsIfExists` to reject any policy other than
AWS `AWSDenyAll`, including a missing `iam:PolicyARN`. The deny covers all resources;
the allow remains limited to registered writers. Inspection and publication roles
keep their inspection scope and gain no attachment permission. The same managed
policy supplies each role's identity grant and permissions boundary.

Native tests cover these scopes and the 6,144-character managed-policy limit with
a synthetic M2 inventory of 15 writers and 18 retained authorities. This is a
regression fixture, not an inventory limit: role-name lengths and optional control
or evidence scopes affect size. Review the complete rendered policies in each
saved bootstrap plan before applying.

`capture_applications` grants each registered broker write-only access to its
`job-recovery-evidence/<application>/captures/` prefix. The source publisher reads
explicit capture versions and writes separately reviewed recovery sources. Recovery
roles retain no source-write permission. The existing encrypted, versioned artifact
bucket and key retain evidence across workload retirement; they have no automatic
expiration. Versioning does not protect against the trusted bootstrap administrator.

Use the [fencing and evidence procedure](../../.github/job-fencing/README.md).
Terraform creates the authorities, not operational fence attachments. Workflow
AWS jobs remain disabled, and installation observations do not establish effective
quiescence or authorize admission reopening.

## Optional retirement package reader

The promoted-package reader list may also include the exact optional application
retirement role (`<name_prefix>-<application>-retire` under
`/application-deployment/`). The two ordinary readers remain required. The retirement
identity receives the same exact object/version read scope, with no artifact
publication or evidence-writing grant. Account bootstrap explicitly registers it
as a retained authority when writer fencing is configured.

## Foundation retirement transport

Optional `foundation_retirement` registers an exact repository/Environment and creates
separate upload/download roles under `foundation-retirement-plans/` in the existing bucket.
`foundation_retirement_artifacts` exports their references. They can be retained while
ordinary uploaders are fenced, but cannot deploy, administer storage or mutate coordination
records. Approved versions and lifecycle decisions remain separate. See the
[retirement authority guide](../../docs/foundation-retirement-authority.md).

## Lifecycle workflow transport

`application_retirement` optionally registers separate Plan/execution Environments
for each application; `application_retirement_artifacts` exports isolated
`application-retirement-plans/<application>/` upload/download references. Set
`foundation_retirement.plan_environment` to separate the existing foundation
retirement uploader from its execution Environment. Existing transport addresses
and defaults are preserved.

With lifecycle planning configured, the coordinator can verify exact retirement
plan, operator-decision and environment fencing-evidence versions. It cannot write
operator evidence. Storage remains bootstrap-owned through workload teardown.
The [lifecycle workflow](../../.github/lifecycle/README.md) is shipped disabled.
