# Security Policy Module

[Baseline](../../../baseline/main.tf) calls this module alongside [networking](../README.md) to add rules to existing security groups. When upgrading older state, review changes to rule addresses. Moving to `aws_vpc_security_group_ingress_rule` and `aws_vpc_security_group_egress_rule` can replace rules even when permissions match.

## Foundation traffic

The [rules](main.tf) below use TCP. For group-to-group paths the module creates source egress and matching destination ingress. S3 uses the AWS-managed prefix list.

| Source | Destination and port | Condition |
| --- | --- | --- |
| EC2 compute | Interface endpoints on 443 and workload database on `db_port` | Always |
| Quarantined EC2 | Interface endpoints on 443 | Always provisioned, used during isolation |
| EC2 isolation and rollback Lambdas | Interface endpoints on 443 | Always |
| EC2 compute and foundation ECS services | `0.0.0.0/0` on 443 | `nat_only` or `network_firewall` |
| Interface endpoint group | `0.0.0.0/0` on 443 | All modes. Endpoint subnets have no internet default route. |
| Restore validation worker | Temporary database on `db_port` and interface endpoints on 443 | `restore_validation_enabled = true` |

Pass the resolved `egress_mode`. Only the exact string `vpc_endpoints_only` suppresses general compute and service HTTPS egress. A direct call with `auto` or an unknown value would create those rules. The [network routes](../README.md#routing-by-egress-mode) determine where traffic can go.

The quarantine group has no inbound, general internet, database or S3 prefix-list rule here. Its HTTPS path reaches **all services sharing the endpoint group**, including optional endpoints. IAM still governs API access.

## ECS Task Rules

Both `ecs_security_policy_services` and `ecs_security_policy_jobs` default to `{}`. Each entry needs `task_sg_id`. Supply `s3_prefix_list_id` whenever either map is populated.

Each entry gets three TCP 443 rules for private image pulls and AWS API access. Two pair task egress with ingress on the shared interface endpoint group. The third permits task egress to the S3 prefix list. Setting `database_access = true` adds the workload database path on `db_port`. It defaults to false.

| Workload | Additional behavior |
| --- | --- |
| Foundation service | Baseline includes only digest-selected services. Supply `container_port`. Set `alb_access` (default false) and provide `alb_sg_id` for ALB-to-task traffic on that port. Use the plan-time ingress choice to select rules because the group ID may still be unknown. |
| [Standalone job](../README.md#standalone-ecs-job-security-groups) | A job network can exist before the job is released. No inbound job rules or general internet egress in any mode. |
| [Synthetic HTTP service](../../../applications/synthetic/dev/service_network/README.md) | Application state owns its three private access rules, including ingress on the foundation endpoint group. Keep them out of the foundation service map. |

## Group inputs and restore isolation

[Required IDs](variables.tf) are `compute_sg_id`, `quarantine_sg_id`, `data_sg_id`, `interface_endpoints_sg_id`, `lambda_ec2_isolation_sg_id` and `lambda_ec2_rollback_sg_id`. Pass the database listener port as a string in `db_port`.

The [database module](../../database/main.tf) creates a dedicated group when Restore Testing is enabled. [SQL validation](../../restore_validation/README.md) is a separate opt-in. When `restore_validation_enabled` is true, supply both `restore_test_db_sg_id` and `restore_validation_worker_sg_id`. The four worker rules pair egress and ingress for the restored database and the shared endpoints. They leave the source database group unchanged.

## Launch dependencies

The [outputs](outputs.tf) let callers create security groups first and wait for the resulting rules before launch.

- `compute_sg_rule_ids` passes both endpoint rules, database egress and optional internet HTTPS egress to [compute](../../compute/README.md). The internet rule ID is `null` in endpoint-only mode.
- `ecs_sg_rule_ids` contains service entries only. [Baseline](../../../baseline/locals.tf) removes null IDs and passes each set to [`ecs_service`](../../ecs_service/README.md#module-inputs-and-launch-order) as `security_policy_rule_ids`.

Verify connectivity from the [actual workload security group](../../../docs/validation-checklist.md#ec2-patching-and-private-access). Rule IDs establish Terraform ordering. DNS, routes, TLS and authorization need separate checks.
