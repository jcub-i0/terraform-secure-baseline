# Private network access for `synthetic-http`

The [synthetic dev application](../main.tf) creates `module.service_network[0]` when `var.service` is set. Its three [security group rules](main.tf) let ECS tasks reach interface VPC endpoints and Amazon S3 over HTTPS.

The application state owns all three rules. The foundation owns the shared endpoint security group. The [application deployer](../SERVICE.md#ownership-and-prerequisites) needs permission to create and revoke the service's ingress rule on that group.

## Rules to expect in the application plan

| Rule | Direction and security group | Peer | Protocol and port |
| --- | --- | --- | --- |
| `task_to_endpoints` | Egress from the task group | Interface endpoint group | TCP 443 |
| `endpoints_from_task` | Ingress to the interface endpoint group | Task group | TCP 443 |
| `task_to_s3` | Egress from the task group | AWS-managed S3 prefix list | TCP 443 |

The first two rules allow the same connection at both ends. The service checks its own health at `http://127.0.0.1:8080/health`, so it needs no inbound rule on the task group. This module grants no database access or general internet egress.

## How the service starts

The [ECS service module](../../../../modules/ecs_service/outputs.tf) exposes `task_security_group_ids["synthetic-http"]` before Terraform creates the service. The application passes that ID as `task_security_group_id` and takes `interface_endpoints_sg_id` and `s3_prefix_list_id` from the [foundation handoff](../SERVICE.md#obtain-the-foundation-references).

The application passes the three [`rule_ids`](outputs.tf) to `security_policy_rule_ids["synthetic-http"]` in the ECS service module. Terraform waits for all three rules before creating the service.

## Scale-down and removal

Setting `desired_count = 0` keeps the rules in place. After [retiring the service](../SERVICE.md#retire-the-service), [verify that all three rules are gone](../SERVICE.md#verify-service-removal) and that the shared endpoint group and its other rules remain intact.
