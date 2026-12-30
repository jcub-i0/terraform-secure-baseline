# Workload IAM

[Baseline](../../baseline/main.tf) calls this module in every workload profile. It creates an emergency administrator role, two reusable log access policies and an account-level IAM Access Analyzer.

## Break-glass access

Use `<name_prefix>-BreakGlass-Admin` only for approved emergencies when Identity Center is unavailable. The [role](break_glass.tf) has **AdministratorAccess**. Its trust allows `sts:AssumeRole` for `break_glass_trusted_principal_arns` with `aws:MultiFactorAuthPresent = true`.

The workload roots default the principal list to `[]`. Configure and verify the intended principals before relying on emergency access. The organization manages their credentials, MFA devices, permissions and incident approval.

1. Switch roles from an approved MFA session in the console or use an MFA role profile. For the CLI, adapt this example in `~/.aws/config` using your secured source profile, account, role, device and Region.

   ```ini
   [profile breakglass-incident]
   role_arn = arn:aws:iam::123456789012:role/example-prod-BreakGlass-Admin
   source_profile = emergency-user
   mfa_serial = arn:aws:iam::123456789012:mfa/emergency-user
   role_session_name = breakglass-incident
   region = us-east-1
   ```

2. Verify the account and assumed-role ARN before taking action.

   ```bash
   aws sts get-caller-identity --profile breakglass-incident \
     --query '{Account:Account,Arn:Arn}' --output json
   ```

3. Confirm the CloudTrail outcome and [SecOps alert](../../docs/validation-checklist.md#break-glass-monitoring). Protect cached credentials and follow incident procedures for session revocation and cleanup.

## Shared log access

The [managed policies](shared_policies.tf) are available for separately approved attachments. The module attaches neither policy to a reader.

| Policy suffix | Access granted |
| --- | --- |
| `CentralizedLogsS3ReadOnly` | List and locate each included bucket. Read objects, versions and their tags. No writes or deletes. |
| `LogsKmsDecrypt` | `kms:Decrypt` and `kms:DescribeKey` on `logs_cmk_arn`, without service or encryption-context restrictions. |

Object reads cover all keys in `centralized_logs_bucket_arn` and only `alb/*` in the optional `alb_access_logs_bucket_arn` (default `null`). Listing covers each whole bucket. [Centralized logs](../storage/README.md) use SSE-KMS. [ALB logs](../application_load_balancer/README.md) use SSE-S3.

## Integration and verification

- All [inputs](variables.tf) except the ALB bucket ARN are required. `name_prefix` sets resource names and `environment` tags the role. `cloud_name`, `account_id` and `primary_region` are required but unused here.
- [Outputs](outputs.tf) expose `logs_s3_readonly_policy_name`, `logs_cmk_decrypt_policy_name` and `break_glass_admin_role_arn`. [Monitoring](../monitoring/README.md#eventbridge-to-secops) uses the role ARN to match assumption requests.
- After [workload preflight](../../docs/validation-checklist.md#deployed-workload-preflight), run [`validate-iam.sh`](../../scripts/validation/validate-iam.sh) with the workload name. It compares the S3 policy with deployed buckets and checks that the KMS policy exists. A missing MFA condition only triggers a warning. Review the exact trust and attachments independently.
- Check the status and findings of [`<name_prefix>-account-access-analyzer`](security_integrations.tf). Its scope is `ACCOUNT`.

## Other IAM owners

Service modules own their roles and attachments. If older state still tracks them under `module.baseline.module.iam`, review the plan for unexpected replacements.

| Responsibility | Owner |
| --- | --- |
| Instance profile and maintenance window | [Compute](../compute/README.md#ec2-iam-and-instance-profile) and [patch management](../patch_management/README.md#service-iam) |
| Task, execution and Scheduler roles | [ECS workload IAM](../ecs_workload_iam/README.md#address-change) and [ECS schedules](../ecs_schedule/README.md) |
| Lambda response, log delivery and Config remediation | [Automation](../automation/README.md#execution-iam), [logging](../logging/README.md#delivery-iam) and [Config](../security/config_baseline/README.md#config-iam) |
| RDS monitoring, backup and restore checks | [Database](../database/README.md#credentials-and-monitoring), [backup](../backup/README.md#service-iam) and [restore validation](../restore_validation/README.md) |
| Human access and CI federation | [Identity Center](../identity_center/README.md) and [GitHub OIDC](../platform_github_iam/README.md) |
