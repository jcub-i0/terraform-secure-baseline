# Staging state

[This root](main.tf) provisions `anchorplane-staging-state` and `alias/anchorplane-staging/state-cmk` with the [example settings](terraform.tfvars.example). The [backend template](backend.tf.migrated.example) uses `bootstrap/backend.tfstate` in `us-east-1`.

## Setup

- Use [state setup](../../README.md#state-setup) with migration target `staging`. Confirm `environment = "staging"`, the [provider Region](providers.tf) and the approved bucket administrators. Replace the example principals.
- For an existing migration, use [verification mode](../../../scripts/bootstrap/README.md#verify-an-existing-migration) with `staging --verify-only`. Match `AWS_REGION` to the backend Region and supply the verified `TF_VAR_tf_state_bucket_cmk_arn`.

Give the [staging account root](../account/README.md) this root's [bucket and key ARNs](outputs.tf). The [staging foundation](../../../environments/staging/backend.tf) uses `foundation.tfstate`. Follow [workload reconciliation and evidence](../../README.md#reconciliation-and-evidence) after deployment or teardown.

**Keep the bucket and key while any root depends on them.** Review [version retention](../../../modules/state/README.md#noncurrent-version-retention) across all keys before changing it.
