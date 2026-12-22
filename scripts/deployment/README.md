# Deployment and Lifecycle Scripts

## Purpose

`scripts/deployment` contains the ECS/Fargate image-publication and immutable digest-promotion tooling, the exact-plan artifact helper, and the production retirement/cleanup gates. Terraform owns ECR repositories and ECS infrastructure; the image-publication scripts build and publish images outside Terraform, resolve the digest recorded by ECR, and prepare the one-field configuration change that selects a release.

| Script | Responsibility | Mutation boundary |
|---|---|---|
| `deploy-application.sh` | Build and publish an image; resolve its authoritative digest | Writes ECR images and optional local metadata; does not deploy ECS |
| `update-application-digest.sh` | Select one service image digest | Changes one canonical JSON field locally; does not commit, push, or apply |
| `terraform-plan-artifact.sh` | Create/verify a saved Terraform plan artifact | Creates local plan files; never applies Terraform |
| `validate-production-retirement-plan.sh` | Check a saved retirement Stage-1 plan, including ALB log lifecycle posture | Reads the plan; does not apply it |
| `cleanup-retirement-durable-data.sh` | Inventory or explicitly delete production ECR/Backup contents | `plan` inventories; `apply` first checks the live S3 policy/Apply role, then deletes approved durable data |
| `validate-retirement-readiness.sh` | Check converged retirement state and live AWS readiness | Read-only AWS checks; does not clean up or apply |
| `validate-log-bucket-destroy-principal.sh` | Check centralized and conditional ALB log-bucket deny-policy exceptions for the assumed Apply role | Read-only; does not prove IAM authorization or actual S3 teardown |

The canonical production lifecycle procedure is [Production Retirement](../../docs/production-retirement.md). The image-publication flow below is separate from that destructive lifecycle.

The canonical workload configuration is tracked at:

```text
environments/<env>/container-workloads.auto.tfvars.json
```

Operators maintain one `ecs_services` map in that file. A service may initially use `image_digest = null`. In this registered-but-unreleased state, Terraform keeps the required ECR repository but creates no task definition, ECS service, per-service IAM roles, task security group, or per-service runtime log group.

## Release Flow

```text
registered ecs_services entry
  -> Deploy Application workflow
  -> resolve repository and CPU architecture from canonical configuration
  -> Docker build
  -> publish through the short-lived AWS image-publisher role
  -> resolve and verify the authoritative ECR sha256 digest
  -> release job changes only ecs_services.<service>.image_digest
  -> automated release PR
  -> informational Terraform Plan on the PR
  -> human review and merge
  -> self-contained Terraform Apply workflow and protected approval
  -> verify and apply the exact saved plan
  -> ECS convergence
  -> separate workload validation/evidence
```

The `Deploy Application` workflow publishes an image and opens a release PR. It does not merge the PR, run Terraform Apply, or directly deploy the ECS service.

## Immutable Image Contract

The runtime accepts only exact image digests:

```text
<repository_url>@sha256:<64 lowercase hexadecimal characters>
```

`deploy-application.sh` publishes with an immutable ECR tag, then queries ECR for the authoritative digest. Terraform consumes that digest after the release PR is reviewed and merged. Terraform never resolves `latest`, builds an image, or pushes an image.

Any digest that remains active or deployable must retain at least one tag so it is not eligible for the untagged-image lifecycle policy. Publication or cleanup automation must not leave an active/deployable digest untagged.

## `deploy-application.sh`

The `publish` operation:

1. validates the environment, service, repository key, build context, Dockerfile, platform, and optional expected AWS account;
2. confirms that the Terraform-named ECR repository already exists in the active account;
3. refuses to reuse an existing immutable image tag;
4. builds one `linux/amd64` or `linux/arm64` image;
5. authenticates Docker and pushes the tagged image to ECR;
6. queries ECR for a valid authoritative `sha256` digest; and
7. optionally writes machine-readable publication metadata.

The default image tag is `sha-<source-commit>`. When that default is used, the build context must be a clean Git working tree. An explicitly supplied tag can be used when the source commit is unavailable or the source tree is dirty, but the tag must still be unused and valid for the immutable repository.

Representative local use:

```bash
AWS_PROFILE=dev \
AWS_REGION=us-east-1 \
EXPECTED_ACCOUNT_ID="<DEV-ACCOUNT-ID>" \
./scripts/deployment/deploy-application.sh publish \
  --environment dev \
  --service api \
  --repository-name api \
  --build-context ../my-application \
  --platform linux/amd64 \
  --metadata-file /tmp/api-image.json
```

The local script requires `aws`, `docker`, `jq`, and `docker-credential-ecr-login` (the Amazon ECR Docker Credential Helper). Git is used for source provenance and the default tag when the build context is a Git working tree. Supply `--region` or `AWS_REGION` explicitly; the example's `us-east-1` is not a fallback. Supplying `EXPECTED_ACCOUNT_ID` is strongly recommended so a publication cannot silently target the wrong workload account.

`--profile` or `AWS_PROFILE` selects a local AWS CLI profile. When non-empty, the script also exports `AWS_PROFILE` for the credential helper. The helper must be available on `PATH` before local publication; the script fails if it is absent rather than falling back to password-file login.

When requested, the metadata JSON records:

- environment and service;
- cloud name and repository key;
- resolved ECR repository name, URI, registry ID, and AWS Region;
- source commit and dirty-state indicator;
- build context, Dockerfile, and platform;
- immutable image tag and authoritative image digest;
- tagged and digest-pinned image URIs; and
- publication timestamp.

The metadata contains no ECR authorization token or AWS credentials.

### ECR authentication and temporary Docker configuration

The publication script does not call `docker login` or `aws ecr get-login-password`. After the image build, it creates a temporary directory with permissions `0700` and a `config.json` with permissions `0600`. That JSON contains only a registry-specific `credHelpers` mapping to `ecr-login`; it contains no embedded authorization token.

The push uses that directory through a command-scoped `DOCKER_CONFIG` override. The script sets `AWS_ECR_DISABLE_CACHE=true` so the helper's ECR authorization-token file cache is disabled. The helper obtains authorization through the active AWS credential chain. The script installs an `EXIT` trap and explicitly removes the temporary directory after a successful push. Cleanup is best-effort on normal shell exit; an uncatchable process/runner termination cannot execute a shell trap.

The preceding `docker build` uses the caller's existing Docker configuration. This change does not erase credentials previously stored in the caller's ordinary Docker configuration, and it does not claim that AWS credentials or ECR tokens never exist in process memory. Publication metadata does not contain those credentials.

## `update-application-digest.sh`

This script updates only:

```text
ecs_services.<service>.image_digest
```

in the selected tracked workload configuration. It requires:

```bash
./scripts/deployment/update-application-digest.sh \
  --environment dev \
  --service api \
  --image-digest "sha256:<64-lowercase-hex-characters>"
```

The script requires a clean repository working tree, validates the existing JSON and service registration, rejects an invalid or already-selected digest, and proves that removing the target `image_digest` leaves the before/after JSON semantically identical. It then runs `git diff --check` for the tracked file. It receives the authoritative digest as an input; it does not discover or resolve the digest itself. It does not commit, push, open a PR, plan Terraform, or apply Terraform.

The GitHub release/PR job calls this script with the digest resolved and re-checked by the separate publisher job. Because the mutation is restricted to `image_digest`, releases do not rewrite a service's `scaling`, `deployment`, `health_check`, `task_role_managed_policy_arns`, ingress, or other canonical runtime configuration.

## GitHub `Deploy Application` Workflow

The manual workflow accepts:

- workload environment (`dev`, `staging`, or `prod`);
- canonical service key;
- build context relative to the checked-out repository root;
- Dockerfile path relative to that context; and
- an optional immutable image tag.

The publisher job installs the Ubuntu package `amazon-ecr-credential-helper` when `docker-credential-ecr-login` is not already on `PATH`, and verifies that the helper is available before invoking the publication script. It does not pin a package version.

The workflow build context must resolve inside the repository checkout. The workflow reads `repository_name` and `cpu_architecture` from the selected canonical service entry and maps `X86_64` to `linux/amd64` or `ARM64` to `linux/arm64`; operators do not enter a parallel repository or platform value.

The matching `<env>-plan` GitHub Environment supplies:

```text
ACCOUNT_ID
PRIMARY_REGION
CLOUD_NAME
IMAGE_PUBLISHER_ROLE_GITHUB_ARN
BRANCHES_IMAGE_PUBLISHER_GITHUB
```

`BRANCHES_IMAGE_PUBLISHER_GITHUB` defaults in the workflow to `["main"]` when unset, but the configured value must be a non-empty JSON array and must include the branch from which publication runs. The account-stack Terraform output `image_publisher_role_github_arn` supplies the role ARN after the optional image publisher role is enabled and applied.

### Publisher job authority

The image-publisher job:

- requests a GitHub OIDC token and assumes the branch-trusted, environment-specific AWS image-publisher role;
- has GitHub `contents: read` but not `contents: write`;
- can obtain an ECR authorization token and query/publish images only to repositories matching the workload name prefix; and
- has no broad Terraform state, ECS, IAM, or general AWS administration authority.

The publisher job intentionally has no GitHub Environment assignment. Its IAM trust uses branch-based GitHub OIDC subjects; assigning an environment would change the token subject and break that trust contract.

### Release/PR job authority

The release job:

- has GitHub `contents: write` and `pull-requests: write` so it can create a release branch, commit the canonical configuration change, and open a PR;
- receives no AWS credentials and has no `id-token` permission;
- checks out the exact publication source commit;
- requires exactly one tracked file to change; and
- verifies that the selected service's `image_digest` equals the digest resolved from ECR.

This separation keeps AWS image-publishing authority out of the repository mutation job and GitHub repository write authority out of the AWS publisher job.

## Failure and Safety Behavior

The tooling fails closed for invalid service/repository syntax, unsupported platforms, account mismatches, missing or inaccessible repositories, tag reuse, invalid or unresolved digests, missing canonical configuration, unregistered services, dirty release checkouts, and configuration mutations outside the selected digest field.

Successful publication does not imply deployment. Operators must review the release PR and its standalone informational Terraform Plan, merge the PR, run the protected `Terraform Apply` workflow, and confirm ECS convergence with the workload validation suite. For autoscaled services, Terraform applies runtime changes without reasserting the configured bootstrap `desired_count`; Application Auto Scaling retains ownership of the live desired count within the configured bounds.

## Ownership Boundary

v1.12.0 configuration opt-ins require their own reviewed configuration changes.
Before selecting a digest, provision/review any referenced application managed
policies and ensure the image includes its configured health command. A null
digest still withholds task roles/attachments and application runtime. The
workload-level optional endpoint is independent of digest publication.

Terraform Plan and Terraform Apply's internal Plan job read
`ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` from the variables visible in `<env>-plan`,
forwarding it as `TF_VAR_additional_interface_endpoint_services` with `[]` fallback.
Use JSON `["bedrock-runtime"]` to opt in and keep local inputs consistent; the
protected Apply job consumes the reviewed saved plan. This workflow addition is
specific to Plan/Apply and does not add an endpoint input to image-publication
scripts. Review endpoint removal if a previously enabled value is omitted.

The image-publication scripts and `Deploy Application` workflow own image publication metadata and digest handoff. They do not own ECR repository provisioning, ECS runtime resources, task IAM roles, security groups, schema migrations, application tests, release approval policy, or Terraform state. Those concerns remain with their existing platform, application, and organizational owners.

## Exact Terraform Plan Artifacts

For workload Apply runs, the Plan job also bundles the three Terraform-generated Lambda
ZIPs (`ec2_isolation`, `ec2_rollback`, and `ip_enrichment`) under `lambda/` inside
the saved-plan artifact. Their SHA-256 checksums are appended to the existing saved-plan
checksum manifest. Apply verifies that expanded manifest before restoring the ZIPs to
`modules/automation/lambda/` and applying the exact reviewed plan. It does not rerun
`terraform plan` or rebuild the ZIPs as a separate workflow step. The source files
inside the archives use Terraform-managed `0644` permissions for deterministic ZIP hashes.

`terraform-plan-artifact.sh` supports `create` and `verify`, with `--mode apply` or `--mode destroy`. Callers supply `--working-directory`, `--artifact-directory`, `--artifact-basename`, and a non-secret `--context-json` object. Workflows own the AWS identity, policy, approval, and eventual Terraform apply.

For a basename such as `baseline-destroy`, the helper produces:

```text
baseline-destroy.tfplan
baseline-destroy-plan.txt
baseline-destroy-plan-metadata.json
baseline-destroy-plan.sha256
```

Creation refuses to overwrite existing artifact files. The checksum manifest covers the binary plan, readable plan, and metadata. Verification checks the manifest, exact metadata/context, Terraform CLI version, and supported destroy-plan actions. Destroy mode requires at least one deletion and permits only `delete`, `no-op`, and `read` resource actions. This is artifact/context validation, not an independent security approval or proof that every resource deletion is appropriate.

The helper requires GitHub Actions identity variables, including `GITHUB_SHA`, `GITHUB_REPOSITORY`, `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`, `GITHUB_REF`, `GITHUB_ACTOR`, and `GITHUB_WORKFLOW_REF`. It is not a general local helper that runs unchanged outside Actions. Do not invent workflow identity variables to label a local plan as CI evidence.

Workload Apply and Destroy use separate saved-plan artifacts, retained for one day in the current workflows. Protect these artifacts and their logs: checksums are not encryption, and plan files can contain sensitive configuration.

## Offline Release Coordinator

[`release_coordinator.py`](release_coordinator.py) implements the protected release
record transitions for one environment. Its command-line interface uses synthetic
fixtures only. It does not acquire AWS credentials, run Terraform, or enable job
delivery. The injectable DynamoDB/SSM adapters are available for later protected
workflow integration.

Ordinary releases use two record types in the bootstrap-owned coordination table:

- `ENVIRONMENT`: account/Region/environment/table scope, revision, foundation
  eligibility and epoch, approved publication identity, and the active operation ID.
- `OPERATION#<id>`: immutable execution binding and digest, state, one execution
  claim ID, terminal outcome, compact evidence reference/decision, and timestamps.

The binding includes the exact target and backend (default workspace), operation
kind/mode, repository/workflow/run/attempt/job, source revision, independent approval
reference/digest, saved-plan object version and bundle/plan digests, and—for
applications—the approved foundation epoch/publication. Operation IDs derive from
scope, target, kind/mode, repository, run and attempt. Changing the plan for that
identity conflicts with retained history. A new attempt needs its own approval.

The publication identity contains its exact SSM name/ARN/version and foundation
revision, plus separate hashes of the raw UTF-8 value and Terraform's NFC-normalized
value. Hashes do not reserialize the JSON document.

| Command | Contract |
| --- | --- |
| `initialize-blocked` | Protected first bootstrap creates a blocked environment; never resets existing state or substitutes for lost-history recovery. |
| `status` | Observes state without granting execution or releasing ownership. |
| `reserve` | Atomically reserves the environment and creates operation history. Application reservations require matching eligible foundation metadata; foundation reservations block eligibility first. |
| `claim-execution` | Rechecks current publication for applications, then conditionally claims the reserved operation once. Only a fresh acknowledged write grants execution. |
| `record-outcome` | Ordinary success completes the operation and releases ownership atomically. Protected stage success retains ownership in `STAGE_SUCCEEDED`. Failure or uncertainty requires recovery. Foundation Apply verifies the current accepted publication before restoring eligibility. |
| `claim-stage` | After successful worker registration, conditionally claim a separately approved launcher promotion under the same owner. Only a fresh acknowledged write grants execution. |
| `accept-release` | After successful launcher promotion, record separate verified acceptance and release ownership together. Job admission stays closed. |
| `cancel-before-execution` | Releases only an unclaimed reservation. Foundation eligibility remains blocked. |
| `resolve` | Requires protected evidence that the executor is fenced and effects reconciled. Foundation recovery remains blocked pending a new qualified foundation operation. |

Protected launcher releases cover one drained application on the first workflow
attempt. They can start at `promote-launcher` or at `register-worker` followed by
`promote-launcher`. The protected runner must verify these job identities. The
schema 3 operation retains the registration binding, claim and evidence when
promotion takes over. Both stages use schema 2 application bindings. The source,
workflow run, backend, foundation and drained closure stay fixed. Promotion needs
a new approval, saved plan and versioned bundle in the same bucket.

`claim-stage` and `accept-release` require the current claim ID and a reviewed
digest of the environment and operation. Successful stage outcomes, handoff and
acceptance recheck the publication and condition the write on the drained gate
and accounting records. The separate `release-acceptance` decision binds the
operation, promotion binding, claim and a `stages_sha256` digest over the retained
registration record (or null) and promotion evidence. If final acceptance is
unavailable, a reviewed, fenced `resolve` records `RECOVERED` and confers no
execution or admission authority.

`TrustedContext` is an integration boundary, not an authentication mechanism. A
protected runner must independently verify command authority, target/backend,
approval/manifest/artifact bindings, executor identity and outcome/recovery evidence
before constructing it. Ordinary caller input must never supply its own trusted
context. Evidence holds references and decisions, not plans, credentials, logs or
application data. No approval verifier or production workflow is introduced here.

Results include `schema_version`, `command`, `status`, `reason`, `operation_id`,
and `execution_allowed`, with available state/revision/claim metadata. Status is
`COMMITTED`, `EXECUTION_GRANTED`, `ALREADY_RECORDED`, `OBSERVED`, `REJECTED`,
`UNCERTAIN`, or `ERROR`. Only `EXECUTION_GRANTED` sets `execution_allowed=true`.
For `claim-execution` and `claim-stage`, only that fresh result exits zero. Duplicate
claims and status observations never recover a permit. Other commands exit zero for
committed, already-recorded, or observed results. A zero exit code from
`record-outcome` means the outcome was recorded. Inspect its state because
`STAGE_SUCCEEDED` and `RECOVERY_REQUIRED` both retain ownership.

DynamoDB reads use a transactional snapshot and writes condition the changed records on
their prior contents. Configure the injected client with `dynamodb_client_config()`:
SDK retries are disabled, and each submission gets a fresh transaction token.
Timeouts, lost acknowledgements and retried success responses confer no execution
authority. There is no automatic retry, time-based expiry, takeover, record deletion,
or unconditional unlock. Workflow cancellation and credential expiry do not prove
that an executor has stopped; fencing must be established outside this controller.

Run the synthetic bootstrap example (standard library only):

```bash
python3 scripts/deployment/release_coordinator.py initialize-blocked \
  --offline-fixture scripts/deployment/examples/release-coordinator-bootstrap.json
```

Fixtures contain `trusted`, `request`, optional initial `records`, and an optional
`publication` SSM response. Results always carry `offline_only: true`.
`--records-output <new-file>` optionally exports the resulting synthetic records
without overwriting an existing file. The example grants no live authority.

Run the offline regression suite with Python 3.12 in a virtual environment:

```bash
python -m pip install -r scripts/deployment/requirements-coordinator.txt
PYTHONDONTWRITEBYTECODE=1 python -m unittest \
  scripts/tests/test-release-coordinator.py \
  scripts/tests/test-lifecycle-operation-records.py \
  scripts/tests/test-release-manifest.py \
  scripts/tests/test-application-release-plan.py \
  scripts/tests/test-application-release-apply.py \
  scripts/tests/test-foundation-release.py -v
```

Tests use atomic in-memory fixtures and SDK stubs with dummy credentials. They
exercise ownership, replay, cancellation, recovery and uncertain outcomes; effective
IAM, cross-service behavior and workflow fencing still require live qualification.

## Lifecycle Retirement Records

[`lifecycle_records.py`](lifecycle_records.py) adds a `LIFECYCLE#<id>` record so
retirement holds the environment across preparation, application Destroy,
foundation Destroy and protected closeout. Ordinary deployments remain blocked
between steps. Foundation teardown requires accepted retirement results for every
registered application; preparation Apply never restores deployment eligibility.

A partially completed teardown requires protected reconciliation and a fresh
approved dispatch linked to the original operation. Retained evidence supports
continuation after an application ledger has been deleted. Missing resources alone
do not prove retirement. Cancellation and completion keep eligibility blocked and
do not remove fences or delete retained assets.

These transitions are offline-only pending protected workflow integration and AWS
qualification. The ordinary operator adapter rejects lifecycle recovery packets.
See [the lifecycle record contract](../../docs/lifecycle-operation-records.md) for
commands, evidence requirements and ownership boundaries.

## Protected Target and Saved-Plan Manifest Contract

[`release_manifest.py`](release_manifest.py) provides offline target resolution,
input preparation, manifest creation and verification. It returns a binding for
the release coordinator; it does not authenticate approvals or run Terraform.

Protected platform configuration selects each application/environment's repository,
Terraform root, exact backend, deployment and transport roles, foundation publication
path and coordination table. Bootstrap outputs supply those reviewed references;
application deployment does not read bootstrap state. Requests select a registered
target and admitted source revision, with no arbitrary backend or role overrides.

The manifest binds the selected target configuration, separate
application/workflow revisions, run attempt and jobs, effective input digests,
Terraform version/provider lockfile, approved foundation publication/epoch, and
exact saved-plan object version and bytes. The raw publication hash stays separate
from the normalized hash supplied to Terraform. Routine coordination-record revision
changes and unrelated target edits do not invalidate an otherwise unchanged plan.

Store the manifest outside the plan bundle and bind independent approval to the
manifest's exact bytes and intended executor. Artifact checksums alone are not
approval. Verification produces a coordinator binding with no execution grant;
the coordinator still owns reservation and the final publication recheck. Protected
workflow integration must authenticate approval, source, execution and storage
receipts, control backend/input precedence, and admit reviewed Terraform/provider
code. Offline contracts do not establish those live protections or enable delivery.

## Protected Application Releases

The application Plan workflow resolves an allowed protected application branch to
an exact commit, reads approved foundation status in a separate coordinator job,
and creates a saved plan with the application's Plan role. It then obtains fresh
OIDC credentials for the upload role and publishes a versioned encrypted bundle
and separate manifest. The handoff identifies the exact object versions and
manifest digest; it grants no approval or execution authority.

Protected target and coordinator configuration lives under
`.github/application-release/` and defaults to empty. Application roots supply
`application-inputs.json` and a reviewed provider lockfile; automatic variable
files are rejected so the generated explicit inputs control planning. Private
source repositories can use a repository-scoped GitHub App read token, revoked
before Terraform runs. Detailed plans and inputs stay out of Actions outputs/logs.

After Plan, a credential-free job verifies the Apply Environment's human review
and binds it to the candidate. Separate coordinator jobs reserve/claim execution
and record its outcome. Apply downloads the approved object versions, verifies
the saved plan, and uses only application deployment credentials. Post-Apply checks
cover application/publication identity and disabled delivery in Terraform state;
they do not establish effective AWS behavior.

Retries require a fresh workflow dispatch, Plan and approval. Partial and full
reruns are rejected. Cancellation, missing evidence or failed acceptance after a
claim retains ownership for protected recovery; there is no automatic unlock.
Compact approval/result snapshots use GitHub artifacts; sensitive plans, inputs,
state and Terraform logs stay out of those artifacts. Preserve required evidence
before its GitHub retention period expires or its workflow run is deleted.

All AWS jobs remain disabled in source. Protected foundation coordination, authorized
initialization/recovery, independent writer controls, evidence retention and live
qualification remain prerequisites for activation. Plan/upload roles share a Plan Environment;
Apply/download roles share an Apply Environment. Separate credentials do not provide
process isolation or revoke issued sessions. Admitted Terraform/providers/modules
and independently protected workflow/Environment administration remain trusted.

## Coordinated Foundation Releases

The foundation release workflow supports normal Apply for registered environments.
Protected configuration selects `environments/<env>`, its exact backend, deployment
and artifact roles, and the same coordination table/publication used by applications.
The dispatched protected platform revision supplies both workflow code and Terraform.
Reviewed, non-secret `foundation-inputs.json` and the committed provider lockfile
supply inputs; the adapter injects environment identity, normal lifecycle posture
and the exact foundation revision. Ordinary Terraform variable constraints remain
with Terraform/providers. Existing auto-loaded variable files must be consolidated
before registering a root. Optional restore validation also requires a reviewed CA digest.

Plan stores its binary plan and exact Lambda packages under `foundation-plans/` in
the existing encrypted artifact bucket. Human Environment review precedes a separate
coordinator reservation/claim. Apply uses separate transport/deployment credentials
and retains ownership through ECS acceptance and an independent SSM publication
read. Only a verified successful outcome restores application eligibility. Retries
require a fresh dispatch; failures or uncertainty require protected recovery.

Legacy Apply, retirement preparation, Destroy/durable cleanup and account reconciliation
Apply are blocked for environments in either protected target inventory. Guards read
the current default-branch inventories before credentials are issued. Read-only account
reconciliation and unregistered environments retain their existing paths. This does
not fence administrators, local scripts, already-issued sessions or older workflows;
those controls remain activation prerequisites. The release owner is not a job-runtime
fence and does not stop running ECS tasks.

The foundation workflow remains disabled and its target inventory empty pending
qualification. The protected operator path below covers initialization/recovery; coordinated retirement remains separate work.

### Protected release operator

`release_operator.py` connects the existing controller to a protected three-job
workflow: target resolution, read-only inspection, then approved mutation. It
supports `status`, `initialize-blocked`, `cancel-before-execution` and `resolve`.
AWS jobs remain disabled and the operator inventory is empty.

Decisions bind the exact coordination-table account/Region and incarnation,
reviewed records, protected source, evidence and approval. Changed records reject
an old approval. First initialization checks for existing history and creates only
`BLOCKED`; cancellation requires an unclaimed reservation. Recovery requires a
reviewed fencing/reconciliation attestation and preserves the operation record.
Foundation recovery stays blocked; no command grants execution or resumes a run.

`require_independent_operator_approval` defaults to true in protected operator
configuration. Explicit false permits a recorded approval by the requester;
required human approval and all recovery checks remain. Administrator bypass is
rejected in both modes. Decisions/results are retained under `operator-evidence/`
in the existing versioned encrypted artifact bucket. Read the [operator configuration
and recovery contract](../../.github/release-operator/README.md) before activation.

### Broker artifact publication

`broker_artifact.py` builds an approved-source candidate without AWS credentials,
then publishes and verifies encrypted object versions under a separate publisher
identity. Its AWS job remains disabled. The package contains the broker modules,
hash-locked SDK dependencies and trusted runtime configuration. The v2 manifest
retains the reviewed catalog as build evidence outside the ZIP.

A protected release attestation supplies reviewed resource identities and policy.
Publication produces a manifest and receipt, not deployment approval. Account
bootstrap promotes the exact object version; a fresh application Plan/Apply binds
it to the source, foundation publication/epoch, generation and resource inventory.
For v2 packages, `job_launchers.py` verifies independently selected revisions,
the registered task family, role bindings and rendered launcher permissions
during Plan, before Apply and after deployment. Read the
[input, ownership and promotion contract](../../.github/broker-artifacts/README.md).

### Protected launcher request mediation

`launcher_mediation.py` handles a single proposed IAM `PutRolePolicy` exchange.
Ordinary Apply still refuses launcher updates. The mediator has no listener,
deployment workflow or Terraform subprocess. A protected host must isolate it
from the application, Terraform, providers and backend credentials.

Only the IAM Query body may come from the provider. The host supplies the
remaining inputs through independent trusted channels.

- Authenticate the parent run and the commit-pinned reusable Promotion workflow
  and Environment. Obtain a separate `promote-launcher` approval. Its reference
  identifies the exact decision bytes, binding the executor, manifest, reviewed
  plan JSON, prior registration if present, controls and expiry in Unix seconds.
  Render the JSON from the verified saved plan outside the credential holder.
- Supply the reviewed coordinator snapshot and independently observe the current
  approved binding, target, backend lock owner, state version, lineage, serial,
  digest, catalog and exclusive writer fence. Keep the fence in force throughout
  execution and reconciliation. IAM cannot condition this write on the previous
  policy or a stable role ID. A read immediately before the write cannot exclude
  a competing writer.
- Use separate Plan credentials for IAM reads. Acquire Promotion credentials
  only after the mediator consumes a fresh claim and rechecks the controls.
  Never send either session to the provider. The mediator checks both identities
  with STS and rebuilds the one permitted request from the reviewed plan.

`WRITE_VERIFIED` means IAM acknowledged one write and independent readback
matched. The coordinator still owns the release in `EXECUTION_CLAIMED`. State
persistence, stage outcome and independent release acceptance remain separate.
An uncertain claim or any failure after claiming returns `RECOVERY_REQUIRED`.
That response does not change the coordinator record. After an interruption,
inspect the operation by ID. It can still show `EXECUTION_CLAIMED` even when
IAM applied the policy. A recorded unknown outcome changes the state to
`RECOVERY_REQUIRED`. Both states retain the owner and block a second claim.

Keep admission closed and fence the executor before reconciling the live role,
inline policy and persisted Terraform state against the reviewed change. A
fenced operator can use `resolve` with current evidence to close the operation
as `RECOVERED`. If the recovery acknowledgment is lost, read the operation again.
Never replay a write or release a newer owner using an earlier review.

### Protected job-admission control

`job_admission.py` implements conditional gate/accounting transitions;
`job_admission_control.py` supplies protected selection, inspection, approval and
retained evidence. The six commands are `status`, `initialize-closed`, `close`,
`mark-fenced`, `mark-drained` and `open`. They reuse existing tables and evidence
storage; counters remain owned by the broker after first-use initialization.

Opening binds the promoted package, the latest claimed and accepted application
deployment and the current foundation publication/epoch. The gate transaction
checks the independent catalog on the same gate table. These runners have no
catalog publication authority. Fence/drain observations cover tracked job
obligations; they do not authorize deployment, stop tasks or replace independent
writer fencing. AWS jobs remain disabled and the target registry stays empty.
Read the [configuration and evidence contract](../../.github/job-admission/README.md).

### Job conditions for releases

`job_release.py` connects the existing gate/accounting controller to both release
paths. Schema-v2 manifests bind the reviewed job inventory; reserve and claim
condition-check it with the existing coordinator writes. Foundation also checks
the old/new gate inventory in its saved plan. The protected first-install path
creates disabled infrastructure before record initialization. Controller status
supplies the closure-derived generation used by subsequent deployments, publication
and opening. Existing records remain readable for recovery; legacy bindings cannot
issue new execution grants. No gate or counter ownership moves to Terraform.

See the [registration and first-install guide](../../.github/job-release/README.md).
AWS jobs and runtime delivery remain disabled pending qualification.

## Production Retirement Helpers

Use the [runbook](../../docs/production-retirement.md) for the complete order and approvals. These helpers must not be treated as interchangeable:

- `validate-production-retirement-plan.sh` accepts `--working-directory` and `--plan-file`. It checks Stage-1 allowed actions and the planned production, centralized/ALB log-bucket lifecycle, and zero-capacity outputs. It does not inspect individual ALB bucket-policy statements or whitelist every in-place attribute change; review the full plan.
- `cleanup-retirement-durable-data.sh` accepts `dev`, `staging`, or `prod` **only with applied `deployment_profile=production`** and complete retirement posture. `--mode plan` inventories; `--mode apply --confirm DELETE-DURABLE-DATA --expected-apply-role-arn <role-arn>` re-inventories, checks both live logging bucket policies when applicable under the same AWS CLI profile, then deletes scoped ECR images and Backup recovery points. The policy check also applies to direct calls. The inventory is not an immutable saved-plan approval artifact; active Backup jobs block deletion.
- `validate-retirement-readiness.sh` accepts any workload root with an applied production profile; it checks production lifecycle outputs, actual log-bucket state (`force_destroy=true` when the ALB bucket exists), live ALB logging attributes, other deletion protections, ECS quiescence, empty ECR repositories, and an empty Backup vault without active jobs. It is read-only and must pass before final Destroy.

The cleanup and readiness helpers derive the service region from deployed `primary_region` and reject conflicting explicit region inputs. Their optional `--region`/`--profile` inputs are unrelated to the Terraform state backend. Production-profile retirement is available for `dev`, `staging`, and `prod` workload roots; required reviewers must be configured for the selected Plan and Apply GitHub Environments.

Production retirement mode does not enable ECR/ECS force deletion or Backup vault force destruction. The Destroy workflow requires explicit durable-data authorization, audit-log disposition confirmation/reference, and protected durable-cleanup and final-destroy approvals. The cleanup helper and final Destroy job check the centralized and, when present, ALB log-bucket policy/Apply-role exceptions. These checks do not verify external archives, effective IAM permissions, or successful bucket teardown. Identity Center remains separate; cancellation does not undo earlier approved deletions.

## Implementation References

This page does not assert a new live publication or retirement test. Test claims depend on the tested commit, effective configuration, and retained evidence.

- [Image publisher](deploy-application.sh) and [digest update](update-application-digest.sh)
- [Publication workflow](../../.github/workflows/deploy-application.yml)
- [Plan artifact helper](terraform-plan-artifact.sh)
- [Retirement plan guard](validate-production-retirement-plan.sh)
- [Durable-data cleanup](cleanup-retirement-durable-data.sh)
- [Retirement readiness](validate-retirement-readiness.sh)
- [Log-bucket destroy principal preflight](validate-log-bucket-destroy-principal.sh)
- [Terraform Apply](../../.github/workflows/terraform-apply.yml) and [Terraform Destroy](../../.github/workflows/terraform-destroy.yml)
