# Private network access for `synthetic-http`

The [dev application](../main.tf) creates `module.service_network[0]` when `service` is configured. **Application state owns all three TCP 443 rules**, including ingress on the foundation's shared endpoint group. The [deployer](../SERVICE.md#ownership-and-prerequisites) must be able to create and revoke that rule.

## Rules to expect in the application plan

| [Rule](main.tf) | Direction | Peer |
| --- | --- | --- |
| `task_to_endpoints` | Task group egress | Interface endpoint group |
| `endpoints_from_task` | Endpoint group ingress | Task group |
| `task_to_s3` | Task group egress | AWS-managed S3 prefix list |

The first two rules allow the same HTTPS connection at both ends. The service checks `http://127.0.0.1:8080/health` locally. It needs no task ingress, database access or general internet egress.

## How the service starts

1. [ECS service](../../../../modules/ecs_service/outputs.tf) supplies `task_security_group_ids["synthetic-http"]` as `task_security_group_id`. The [foundation handoff](../SERVICE.md#obtain-the-foundation-references) supplies the other [inputs](variables.tf), `interface_endpoints_sg_id` and `s3_prefix_list_id`.
2. The application passes [`rule_ids`](outputs.tf) back as `security_policy_rule_ids["synthetic-http"]`. Terraform waits for all three rules before creating the service.

## Scale-down and removal

`desired_count = 0` keeps the rules. After [retiring the service](../SERVICE.md#retire-the-service), [verify removal](../SERVICE.md#verify-service-removal) of all three rules. The shared endpoint group and its other rules must remain intact.
