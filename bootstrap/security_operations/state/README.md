# Security operations state

[This root](main.tf) provisions `anchorplane-security-operations-state` and `alias/anchorplane-security-operations/state-cmk` with the [example settings](terraform.tfvars.example). The [backend template](backend.tf.migrated.example) uses `bootstrap/backend.tfstate` in `us-east-1`.

## Setup

- Use [state setup](../../README.md#state-setup) with migration target `security-operations`. Confirm `environment = "security-operations"`, the [provider Region](providers.tf) and the approved bucket administrators. Replace the example principals.
- For an existing migration, use [verification mode](../../../scripts/bootstrap/README.md#verify-an-existing-migration) with `security-operations --verify-only`. Match `AWS_REGION` to the backend Region and supply the verified `TF_VAR_tf_state_bucket_cmk_arn`.

Give the [security-operations account root](../account/README.md) this root's [bucket and key ARNs](outputs.tf). [Security services](../security_services/README.md) uses `bootstrap/security-services.tfstate`. Follow the [security-operations account check](../README.md#validation) in the home Region. The service validator does not verify migration of this state root.

**Keep the bucket and key while any root depends on them.** Review [version retention](../../../modules/state/README.md#noncurrent-version-retention) across all keys before changing it.
