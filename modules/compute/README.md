# Compute Module

Creates one Ubuntu EC2 instance per entry in `compute_private_subnet_ids_map`, plus a shared instance profile and separate compute and quarantine security groups. [Baseline](../../baseline/main.tf) supplies one private subnet per selected Availability Zone (AZ). The default is three instances in `production` and two in `development` or `minimal`.

## Instance configuration

| Setting | [Implementation](main.tf) |
| --- | --- |
| Image | Most recent matching Canonical Ubuntu 24.04 Noble amd64 server AMI, owner `099720109477` |
| Instance | `t3.micro`, EBS optimized, detailed monitoring enabled |
| Network | Compute security group at launch. [Baseline subnets](../networking/README.md) disable automatic public IP assignment. |
| Metadata | IMDSv2 required, response hop limit 2 |
| Root disk | 20 GiB `gp3`, encrypted with `ebs_cmk_arn` |

**Review replacements carefully.** AZ keys identify instance addresses. Changing keys, selecting a newer AMI or changing [user data](user_data/bootstrap.sh) can replace instances. Preserve evidence before replacing an isolated instance.

## EC2 IAM and Instance Profile

[Compute IAM](iam.tf) creates `<name_prefix>-ec2_compute_role` and `<name_prefix>-ec2_compute_instance_profile`, even with an empty subnet map. The role trusts `ec2.amazonaws.com` and attaches `AmazonSSMManagedInstanceCore` and `CloudWatchAgentServerPolicy`. Application permissions and database credentials are separate.

## Launch order

[Security policy](../networking/security_policy/README.md#launch-dependencies) needs the compute group ID before it can create rules. The group can be created independently. Two `terraform_data` resources then gate **instance launch**.

| Input | What EC2 waits for |
| --- | --- |
| `compute_sg_rule_ids` | Compute-to-endpoint egress, reciprocal endpoint ingress, database egress and optional internet HTTPS egress. |
| `interface_endpoint_ids` | The [interface endpoints](../vpc_endpoints/README.md) keyed by service, including `guardduty-data`. |

Pass both outputs directly from their owning modules. A dependency on the entire security policy module would create a cycle. The instance references the profile by name but does not explicitly wait for the two IAM policy attachments. Verify actual connectivity and authorization after launch.

## First boot and patching

The [bootstrap script](user_data/bootstrap.sh) backs up `/etc/apt/sources.list.d/ubuntu.sources` and rewrites HTTP sources to HTTPS when the file exists. It refreshes APT metadata over IPv4 with retries, fails on repository refresh errors, runs `dist-upgrade` and installs `ca-certificates`, `curl` and `jq`. It records selected package versions and flags a required reboot without performing it.

**Endpoint-only deployments cannot reach public Ubuntu repositories.** Check the configured [egress path](../networking/README.md#routing-by-egress-mode) or supply a reachable internal mirror separately. Session Manager can be online even when the upgrade failed.

Check `/var/log/instance-bootstrap.log` and `/var/log/cloud-init-output.log` for errors, the `Bootstrap complete` message and reboot status. [Patch Manager](../patch_management/README.md) handles scheduled updates separately. Its tag selection can still include quarantined instances.

## Isolation and recovery

`isolation_allowed` sets the Terraform-managed `IsolationAllowed` tag. The [isolation handler](../automation/lambda/ec2_isolation.py) requires the tag to read `true` after trimming and case normalization. This controls eligibility for automatic quarantine.

- The compute module and baseline default to `false`. The `dev`, `staging` and `prod` workload roots each default to `true`. Plan, Apply and Destroy require an explicit `ISOLATION_ALLOWED` value of `true` or `false` to reproduce the workload configuration. [Destroy authorization](../../docs/production-retirement.md#actual-workflow-and-approval-order) is separate.
- Quarantine replaces the normal group with one that permits only TCP 443 to the shared interface endpoint group. This includes optional endpoints. It has no inbound, database, general internet or S3 prefix-list rules.
- Terraform ignores changes to `vpc_security_group_ids` and the `Isolated`, `IsolatedBy`, `IsolationFinding`, `IsolationTime` and `OriginalSecurityGroups` tags. This preserves in-place isolation but also leaves unrelated attachment drift uncorrected. It does not prevent replacement or destruction.

Follow the [isolation](../../docs/lambda_tests/ec2_isolation.md) and [rollback](../../docs/lambda_tests/ec2_rollback.md) procedures. Verify restored group membership and reconcile `IsolationAllowed` after rollback, which writes `true`. Terraform continues to manage that tag.

## Module interface

Only `isolation_allowed` has a module default. Alongside the subnet, launch and encryption inputs above, the [module requires](variables.tf) the following values.

| Inputs | Use |
| --- | --- |
| `name_prefix`, `environment`, `vpc_id` | Naming, tags and security group placement. |
| `patch_tag_value`, `backup_enabled` | Set `PatchGroup` and `Backup`. Baseline supplies the resolved backup boolean. Verify actual patch and backup jobs separately. |
| `interface_endpoints_sg_id`, `data_sg_id`, `db_port` | Required for compatibility. Security policy owns the corresponding rules. |

The [outputs](outputs.tf) are `compute_sg_id` and `quarantine_sg_id`. Use the [EC2 and SSM checklist](../../docs/validation-checklist.md#ec2-patching-and-private-access) to verify private placement, metadata, root encryption, tags, registration and first-boot results.
