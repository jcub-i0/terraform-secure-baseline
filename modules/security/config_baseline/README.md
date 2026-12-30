# AWS Config Baseline

Config records workload resources, evaluates selected rules and automatically remediates S3 bucket public access settings. [Security](../main.tf) calls this module in every profile.

**Review bucket scope before enabling Config.** The remediation can change public access settings on buckets across the account. It has no workload tag or name filter and stays active even when `enable_rules.s3_baseline = false`.

## Recording and delivery

| `enable_config` | [Recorder and channel](main.tf) | Rules and remediation |
| --- | --- | --- |
| `false` (direct default) | Recorder stopped. Channel and remediation IAM remain. | No catalog rules, S3 remediation rule or automatic remediation configuration. |
| `true` | Recorder running. | Selected catalog rules plus the separate S3 rule and automatic remediation. |

[Baseline](../../../baseline/locals.tf) defaults recording on in `development` and `production`, off in `minimal`. Disabling recording also sets all eight effective family flags to false in baseline.

- Supply `name_prefix` for the recorder and rule names, `environment` for tagging and `account_id` for IAM. The recorder includes all supported resource types and global IAM resources, independently of the IAM rule toggle.
- The deployment uses `us-east-1` for global IAM recording. Review regional support, duplicate recording and costs before expanding coverage.
- The delivery channel uses `centralized_logs_bucket_name` under `Config/`, `logs_cmk_arn` and `compliance_topic_arn`. Terraform waits 20 seconds after channel creation before setting recorder status. Verify actual delivery separately.

## Rule families

Supply the complete [`enable_rules` object](variables.tf) to override defaults. The [catalog](rules.tf) applies `tags` (default `Terraform = "true"`) to the selected rules.

| Family | Default | Checks |
| --- | --- | --- |
| `s3_baseline` | On | Public read and write, encryption, versioning |
| `cloudtrail_baseline` | On | Trail enabled, multi-Region coverage, log file validation |
| `rds_baseline` | On | Storage encryption and public access |
| `ebs_baseline` | On | Encrypted volumes |
| `sg_baseline` | On | Incoming SSH |
| `iam_baseline` | Off | Root MFA and IAM password policy |
| `ec2_baseline` | On | EBS optimization, IMDSv2, volume use, public IPs |
| `kms_baseline` | On | Rotation, pending deletion, public key policies, tags |

## Config IAM

The recorder needs the existing `AWSServiceRoleForConfig` service-linked role. [Terraform](iam.tf) constructs its ARN without creating or looking up the role.

The separate `<name_prefix>-ConfigRemediationRole` trusts `ssm.amazonaws.com` with `aws:SourceAccount` restricted to `account_id`. Its inline policy permits only `s3:GetBucketPublicAccessBlock` and `s3:PutBucketPublicAccessBlock` on buckets owned by that account through `s3:ResourceAccount`.

The [remediation](remediations.tf) pairs `S3_BUCKET_LEVEL_PUBLIC_ACCESS_PROHIBITED` with `AWSConfigRemediation-ConfigureS3BucketPublicAccessBlock`. It passes the role ARN and evaluated bucket ID, with up to three automatic attempts and a 60-second retry setting. Check the actual SSM execution and resulting bucket settings.

## Existing-state transition

When upgrading a deployment with the old duplicate rule, only `aws_config_config_rule.managed["s3_bucket_level_public_access_prohibited"]` should be removed for this change. Its evaluation history is lost. **Stop if the plan deletes or replaces** `aws_config_config_rule.s3_public_access_block[0]` or `aws_config_remediation_configuration.s3_public_access_block[0]`. Preserve the existing `<name_prefix>-s3-bucket-public-read-block` rule.

## Verify coverage

Use the [workload checks](../../../docs/validation-checklist.md#separate-central-and-workload-checks) to compare recording status, channel and expected rules. Inspect recent configuration items, rule evaluations and remediation outcomes separately.

The [module outputs](outputs.tf) identify `config_recorder_name`, `managed_config_rule_names`, `managed_config_rule_arns` and `s3_public_access_remediation_rule_name` (null when disabled). `enabled_rule_families` echoes the supplied switches even if a direct caller disables recording.
