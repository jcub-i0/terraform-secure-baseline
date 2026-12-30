# Control plane state

[This root](main.tf) provisions `anchorplane-control-plane-state` and `alias/anchorplane-control-plane/state-cmk` with the [example settings](terraform.tfvars.example). The [backend template](backend.tf.migrated.example) uses `bootstrap/backend.tfstate` in `us-east-1`.

## Setup

- Use [state setup](../../README.md#state-setup) with migration target `control-plane`. Confirm `environment = "control-plane"`, the [provider Region](providers.tf) and the approved bucket administrators. Replace the example principals.
- For an existing migration, use [verification mode](../../../scripts/bootstrap/README.md#verify-an-existing-migration) with `control-plane --verify-only`. Match `AWS_REGION` to the backend Region and supply the verified `TF_VAR_tf_state_bucket_cmk_arn`.

Give the [control-plane account root](../account/README.md) this root's [bucket and key ARNs](outputs.tf). [Organizations](../organizations/README.md) and [Identity Center](../identity_center/README.md) use separate keys in this bucket. Follow the [control-plane checks](../README.md#validation) with both Identity Center JSON inputs after all four roots are ready.

**Keep the bucket and key while any root depends on them.** Review [version retention](../../../modules/state/README.md#noncurrent-version-retention) across all keys before changing it.
