# Protected broker artifacts

Build and publish a broker candidate from reviewed platform source and a protected
release attestation. Publication grants no deployment approval. The AWS publication
job is disabled and `targets.json` is empty pending qualification.

## Ownership and registration

Account bootstrap owns the existing `release_coordination` artifact bucket/key and
optional per-application publisher. Register `release_coordination.broker_artifact_publishers`
as a map of application IDs to exact GitHub `repository`/`environment` objects.
The publisher Environment must differ from deployment, coordinator, operator, and
other publisher subjects. Protect its source refs and review access in GitHub.
The module does not manage GitHub settings.

A protected publisher target refers to an existing application-release target:

```json
{
  "schema_version": 1,
  "targets": {
    "reports-dev": {
      "application_target": "reports-dev",
      "publisher_environment": "reports-dev-broker-publish",
      "publisher_role_arn": "arn:aws:iam::123456789012:role/release-artifacts/unit-dev-reports-broker-publisher"
    }
  }
}
```

This is synthetic configuration, not an active registration. The application target
supplies the account, Region, source policy and existing release-artifact storage.
The publisher may write/read versions only under `broker-artifacts/<application>/`.
It cannot access Terraform state, change IAM, deploy/invoke functions, submit work,
or modify gates. Bootstrap administrators retain storage and promotion authority.

## Reviewed release input

Prepare `.github/broker-artifacts/releases/<release_id>.json` in protected source.
The [synthetic example](release.example.json) documents the complete shape:

- `source_release`: the completed, successful application coordinator operation,
  including its immutable binding, source revision, foundation publication/epoch,
  and originating workflow execution.
- `inventory`: exact task/role bindings by job and producer role ARN-to-unique-ID
  mappings. Extract only these non-secret references through authorized review;
  never give the builder state credentials or copy raw Terraform state.
- `runtime`: schema-v1 broker scope, queue/ledger/gate references and independently
  reviewed cluster/subnet/per-job security-group approvals.
- `catalog`: the existing schema-v1 jobs, producer permissions and admission
  generation. Initial execution limits remain one.
- `approval`: a retained protected review reference (`uri`, SHA-256).

This file is a protected administrator attestation. The adapter verifies the
referenced GitHub run, successful Apply/outcome jobs, scope and inventory/catalog
consistency; it does not independently fetch the DynamoDB operation or prove the
inventory came from a particular job. Review must establish those associations,
resource identity, network approvals and producer ownership. A matching digest is
not proof of live AWS configuration. References are not fetched automatically.
Do not include PII, credentials, secret values, plan contents or raw state.

The builder packages approved Python source, hash-locked binary SDK dependencies
and canonical `runtime.json`. The ZIP excludes `catalog.json`. The schema-v2
manifest retains the reviewed `build_catalog`, its canonical SHA-256 and the
complete recipe digest as build evidence. Publication and Apply reconstruct
and validate that recipe against the ZIP. The runtime never consumes the
manifest as an approved catalog. The builder has no AWS/OIDC authority.

## Publication and protected promotion

The publisher uploads and reads back exact encrypted versions at:

```text
broker-artifacts/<application>/<workflow-run-id>/1/broker.zip
broker-artifacts/<application>/<workflow-run-id>/1/manifest.json
```

The manifest binds package/configuration/dependency digests, source/release evidence,
protected selection and build execution. It includes the ZIP version. The returned
receipt identifies the manifest's own version/digest without self-reference.

Before a fresh application release, authorized platform review must:

1. Verify the receipt, exact manifest version/digest and package contents under
   bootstrap/recovery authority. Publication alone is not approval.
2. Promote the exact ZIP object ARN, version and artifact CMK in account bootstrap's
   `application_deployments[application].broker_lambda.artifact`; supply the approved
   foundation Lambda environment key separately. Bootstrap updates the existing
   identity/boundary grants and the bucket/key reader restrictions.
3. Put `{ "manifest": <published manifest>, "receipt": <publication receipt> }`
   in the protected application target's optional `broker_artifact` field. For a
   v2 manifest, review and supply the launcher selection below in the same target.
4. Use a fresh reviewed application Plan/Apply. The runner checks package bytes
   and deployed/planned job and producer identities. Scheduler role IDs are
   checked against Terraform outputs. Externally owned on-demand role IDs still
   require current protected review and qualification.

### Reusing a promoted ZIP

For v2, keep the exact approved object version when only application source or
the drained closure changes. The foundation publication and eligibility epoch,
application scope, job policy, table incarnations and initialization must still
match. Plan requires the original drained proof or a later closure with a higher
gate revision, and the generation derived from the current proof. The release
manifest binds the current source and proof independently of the package build.
Changing worker revisions leaves ZIP bytes stable.

### Selecting launcher revisions

For a v2 package, add this field **beside** `broker_artifact` in the protected
application-release target. Keep it out of application-supplied inputs.

```json
{
  "approved_launcher_task_definition_arns": {
    "archive": "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-reports-job-archive:17",
    "report": "arn:aws:ecs:us-east-1:123456789012:task-definition/unit-dev-reports-job-report:17"
  }
}
```

Pin each current job to its independently reviewed, exact revision. Exclude
retired families. Keep the selection unchanged while registering a new worker.
After verifying the registered definition, image digests, roles and runtime
settings, promote it by changing that job's pin in a fresh reviewed release.
To roll back, select a retained, verified revision and repeat the review.
Both operations reuse the approved ZIP version and change the saved-plan inputs.

Plan, saved-plan verification and applied-state acceptance check the launcher
output and rendered inline policy against the protected selection, cluster and
approved roles. Terraform may mark the new registration ARN unknown during Plan.
The applied state must contain an exact revision in the same family. A newly
registered revision grants no automatic launcher permission. Legacy packages
keep their original registration checks and omit the selection field.

For v2, every standalone inline policy must have a known target role during
Plan. Role names are compared without regard to case. Each launcher must have
one approved inline policy. Terraform can also report it on the role itself.
The verifier accepts the same named grant or, during promotion and rollback,
the previous revision only when the saved plan proves the role is unchanged
and that exact policy is being updated in place. The standalone grant must
always match the selected revision. Extra grants block the release.

**Keep delivery disabled.** Both formats require [independent catalog approval](../job-admission/README.md#independent-catalog-approval)
before opening. The gate controller checks the approval against the current
deployment. The updated broker verifies it at request time and ignores any
embedded catalog. Existing ZIPs retain their original code. Promote the updated
executable through the protected package procedure before relying on these checks.
Independent publication and effective runtime enforcement still need qualification.
Legacy v1 ZIPs retain their embedded catalog and exact source, foundation and
generation checks. The two formats cannot be interchanged.

Application inputs cannot select their own package. An approved package may create
the Lambda and its mappings, but concurrency remains zero, mappings and schedules
remain disabled, and the completion rule remains disabled. Activation and admission
initialization are separate authorized work. No workflow automatically promotes
IAM or updates protected configuration.

Each fresh package version requires the protected bootstrap promotion. Retain prior
versions and keys while releases or recovery need them. Versioning does not provide
immutability against storage administrators. An interrupted upload may leave a ZIP
or manifest version; no receipt means no promotion. Inspect it before a fresh
dispatch; the publisher performs no cleanup or automatic retry.

The source deployment must now carry schema-v2 DRAINED job evidence, and the
catalog generation must match that closure. A first-install deployment cannot
approve a package. Follow the [staged installation sequence](../job-release/README.md)
before publication; promotion and runtime qualification remain separate decisions.

### Optional evidence capture

A protected recipe may include `runtime.evidence_capture` with `bucket`,
`kms_key_id` and `prefix`. The destination must match the registered artifact bucket
and key, use `job-recovery-evidence/<application>/captures/`, and match the
application root's planned `evidence_capture` output. Omission preserves
existing packages. Enabling capture requires matching bootstrap storage permissions
and the broker's independently approved runtime ceiling; publication alone does not
activate the function or its mappings.
