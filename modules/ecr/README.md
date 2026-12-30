# ECR Module

Creates one private ECR repository and one lifecycle policy per key in `repositories`. The foundation owns the repositories. Each application selects the image digest it deploys.

## Configure repositories

```hcl
repositories = {
  api    = {}
  worker = {}
}
```

With `name_prefix = "anchorplane-dev"`, the example creates `anchorplane-dev-api` and `anchorplane-dev-worker`. Each key identifies both the Terraform instance and the repository name. Review renames as potential replacements.

| [Input](variables.tf) | Requirement |
| --- | --- |
| `name_prefix` | Use lowercase letters and digits with single `.`, `_` or `-` separators. |
| `repositories` | Map of empty objects, default `{}`. Keys follow the prefix rules. The complete `<name_prefix>-<key>` must fit in 256 characters. |
| `environment` | Required environment tag, nonempty with no surrounding whitespace. |
| `kms_key_arn` | Required customer-managed key ARN. The [security module](../security/README.md) supplies the dedicated ECR key. Encryption is fixed at creation. |
| `force_delete` | Required boolean for the entire map. Allows Terraform to delete nonempty repositories when true. |

The [`repositories` output](outputs.tf) returns `arn`, `name`, `repository_url`, `registry_id` and `force_delete` per key. Workload roots expose `ecr_repositories` and `ecr_cmk_arn`.

## Keep shared repositories available

[Baseline](../../baseline/locals.tf) merges explicit `repositories` with the primary and sidecar repository keys of **all** registered `ecs_services`. A null primary `image_digest` defers the service while retaining its repositories.

Keep explicit keys for independently managed services. [`ecs_service_foundations`](../../baseline/outputs.tf) uses only those keys. Removing one can remove the application handoff even when a foundation service still keeps the repository alive. Check job handoffs and other consumers before removing the last reference.

[Workload IAM](../ecs_workload_iam/README.md) grants pull access. The [release workflow](../../docs/ecs-runtime-design.md#application-publication-and-release-lifecycle) publishes images for foundation services. This module creates no repository policies or publishing permissions.

## Retain and verify images

**Keep at least one tag on every digest needed for deployment or rollback.** Tags are immutable, but they can be deleted. The [lifecycle rule](main.tf) expires only untagged images more than 30 days **after push**. Removing the last tag from an older image can make it eligible immediately.

[Repository validation](../../docs/validation-checklist.md#repositories-and-releases) checks identity, encryption, immutable tags and lifecycle policy. Baseline adds ECR to Inspector's resource types when repositories exist. With Inspector enabled, verify regional `ENHANCED` scanning and effective `CONTINUOUS_SCAN` for every repository. Disabled Inspector or an empty inventory provides no scanning evidence.

## Deletion and retirement

The applied profile controls `force_delete`. Baseline sets it to `true` for `development` and `minimal`, and `false` for `production`, including retirement. This is Terraform deletion behavior. It does not prevent authorized image deletion.

For a `production` foundation in `dev`, `staging` or `prod`, [review durable cleanup](../../docs/production-retirement.md#actual-workflow-and-approval-order) before Destroy. Preserve required images elsewhere and retire dependent applications first. Approved cleanup deletes **every digest in every listed repository**, including tagged and application-owned images. Even an empty inventory requires explicit cleanup authorization and recorded audit-log disposition.
