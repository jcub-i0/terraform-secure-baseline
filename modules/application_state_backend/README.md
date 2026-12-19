# Application state backend

Bootstrap-owned encrypted, versioned application state storage with separate Plan, Apply and administrator access. Workload retirement preserves state history and its encryption key.

Optional `access.release_role_arn` adds the exact application Release role
under `/application-deployment/` to the state writers and S3-mediated key users.
It can delete the lock only. It receives no state deletion, administration or
policy repair rights. Leave it unset for combined deployments. Keep Security
and Promotion out of backend access.

Optional `access.retirement_plan_role_arn` admits a separate retirement planner to
backend reads and locking. It does not receive the state-write exemption held by
Apply, Release and retirement execution, or permission to delete state history.

## Retained access recovery

Optional `access.access_recovery_role_arns` defaults to an empty set. Supply exact,
existing IAM role ARNs in the same account and partition, retained outside
application/foundation retirement. Keep these roles separate from administrators,
Plan, Apply, Release, retirement execution, and retirement planning. The module validates
that separation and the account/partition scope. The role must exist before these
resource policies are applied; do not use a wildcard or an STS session ARN.

Recovery receives direct resource-policy grants for `kms:DescribeKey`,
`kms:GetKeyPolicy`, and `kms:PutKeyPolicy` on this key, and `s3:GetBucketPolicy`
and `s3:PutBucketPolicy` on this bucket. `Resource = "*"` in the key policy means
the key to which that policy is attached. No new identity policy is required for
these same-account grants; other applicable AWS policy controls still apply.

Recovery is admitted through the bucket's principal and policy-operation deny
exceptions, but receives no state-write, state-deletion, or normal key-use
exception. A recovery-specific bucket deny blocks operations other than the two
policy actions, including object reads and writes. TLS remains required.

Policy-editing authority can change those restrictions and is therefore privileged;
it is not a security boundary against the recovery operator. Keep the recovery
role retained and protect who can assume it. Its identity and trust belong to
account bootstrap, while these grants remain owned by this backend module. The
[access recovery module](../access_recovery/README.md) documents role creation and
the Identity Center trust requirements.

The `access_recovery_role_arns` output records the configured recovery identities.
When omitted, existing key and bucket policies retain their previous behavior.
Native tests check policy construction; live qualification must verify role
assumption, effective inspection/repair permissions, and denied data access.
