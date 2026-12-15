# Access Recovery

Creates a retained IAM role for recovering resource policies after an IAM
Identity Center permission-set role is deleted and recreated.

## Ownership

Instantiate this module from an account-bootstrap root so the role remains
outside foundation and application retirement. The calling root controls
optional creation.

The [dev](../../bootstrap/dev/account/README.md#access-recovery),
[staging](../../bootstrap/staging/account/README.md#access-recovery), and
[prod](../../bootstrap/prod/account/README.md#access-recovery) account roots use
`enable_access_recovery`, defaulting to `false`, and publish
`access_recovery_role_arn`. They pass the configured trust patterns through the
same `access_recovery_trusted_role_arn_patterns` input used by this module.
The role can be enabled independently of GitHub OIDC.

The role has a one-hour maximum session duration and a `prevent_destroy`
guard. That guard protects against Terraform destruction while the resource
configuration remains present; it does not prevent manual IAM deletion or
protect a resource whose configuration has been removed.

## Trust

Trust is restricted to explicitly configured, same-account Identity Center
permission-set role patterns. These are the roles allowed to assume the recovery
role, not ARNs of recovery roles. Only the generated suffix may be wildcarded.

The module supports the regionless Identity Center role path used by
us-east-1 and the regional path used by other Identity Center home regions.

Enforce MFA through Identity Center or its identity provider. This role does
not use an IAM-user MFA condition.

## Permissions

This module creates the recovery identity and its trust policy. It creates
no IAM users, access keys, identity permissions policies, or managed-policy
attachments.

Resource-owning modules must explicitly grant the recovery role the
policy-repair permissions required on their resources. Creating this role
alone does not grant KMS or S3 access.

Policy-writing authority is privileged because it can change resource
access.

## Inputs

| Input | Purpose |
|---|---|
| `name_prefix` | Prefix for the role name |
| `environment` | Environment tag |
| `access_recovery_trusted_role_arn_patterns` | Required non-empty `set(string)` of approved same-account Identity Center role patterns; no module default |

The input was previously named `trusted_identity_center_role_arn_patterns`. Update
direct module callers to `access_recovery_trusted_role_arn_patterns`; the old input
is not an alias. This rename does not change the role name or resource address.

## Outputs

| Output | Value |
|---|---|
| `role_arn` | ARN of the retained access recovery IAM role |
| `role_name` | IAM role name |

## Recovery boundary

This path requires functioning Identity Center authentication. It addresses
permission-set-role ARN replacement. Independent authentication during an
Identity Center or identity-provider outage remains separately managed.

Verify role assumption and effective resource permissions after deployment.
Native tests do not establish live AWS authorization.

## Reference

[AWS guidance on permission-set roles and recovery access](https://docs.aws.amazon.com/singlesignon/latest/userguide/referencingpermissionsets.html)
