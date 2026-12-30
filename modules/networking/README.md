# Networking Module

Creates one workload VPC with DNS support and hostnames enabled, an internet gateway, and seven subnet families per Availability Zone (AZ). Every subnet has its own route table and disables automatic public IPv4 assignment. Terraform adopts the VPC's default security group and removes its ingress and egress rules.

## Choose the topology

[Baseline](../../baseline/locals.tf) resolves the topology before calling this module. For example, these workload inputs create 14 subnets across two AZs, with one NAT gateway per AZ.

```hcl
deployment_profile = "development"
main_vpc_cidr      = "172.16.0.0/16"
egress_mode        = "auto"
```

The [baseline input checks](../../baseline/variables.tf) require a canonical IPv4 `/16` (default `10.0.0.0/16`). By default, baseline selects the first three sorted standard AZs for `production` and the first two for `development` or `minimal`. It derives one `/24` per family per AZ. In the example, compute uses `172.16.16.0/24` and `172.16.17.0/24`. See the [full allocation table](../../docs/architecture-overview.md#cidr-and-availability-zone-contract).

For explicit `azs`, select at least three distinct standard zones for production or two for the other profiles, all in the service Region. Adding zones beyond the profile default requires explicit `subnet_cidrs` for all seven families. Supply one unique, in-VPC `/24` per AZ in each list.

**AZ order matters.** [Terraform](main.tf) keys resources by AZ name but selects CIDRs by list position. Reordering zones or changing the VPC or subnet CIDRs can replace resources. Review the plan for dependent instances, endpoints and databases.

## Routing by egress mode

Baseline resolves `auto` from the deployment profile. An explicit mode overrides the profile default. Pass only the resolved value to this module and [security policy](security_policy/README.md).

| `egress_mode` | Default for | Compute-private internet path |
| --- | --- | --- |
| `network_firewall` | `production` | Same-AZ firewall endpoint → same-AZ NAT gateway → internet gateway |
| `nat_only` | `development` | Same-AZ NAT gateway → internet gateway |
| `vpc_endpoints_only` | `minimal` | No default internet route, NAT gateway or firewall |

Both public families route `0.0.0.0/0` to the internet gateway in every mode. Keeping them separate lets the [ALB](../application_load_balancer/README.md) reach private targets over VPC-local routes.

- **`ingress_public`** hosts the optional ALB. It has no explicit compute return route.
- **`egress_public`** hosts a NAT gateway and Elastic IP per AZ when NAT is enabled. In firewall mode, each route table sends its own AZ's compute CIDR back through the same firewall endpoint. The corresponding `firewall_private` table routes outbound traffic to that AZ's NAT gateway.
- **`data_private`, `serverless_private` and `endpoint_private`** have no internet default route. [VPC endpoints](../vpc_endpoints/README.md) associate the S3 gateway with compute, serverless and endpoint route tables.

## Standalone ECS job security groups

Each workload `ecs_job_networks` key creates a dedicated security group independently of image publication or job deployment. In this example, only `migration` receives a network path to the database.

```hcl
ecs_job_networks = {
  migration = { database_access = true }
  report    = {}
}
```

[Baseline](../../baseline/main.tf) passes the keys as `ecs_job_names`. [Security policy](security_policy/README.md#ecs-task-rules) owns the rules. Application state owns the [job definitions](../ecs_task/README.md) and schedules.

## Module interface

The [required inputs](variables.tf) are `name_prefix`, `environment`, `cloud_name`, `main_vpc_cidr`, ordered `azs`, `subnet_cidrs` and `egress_mode`. `cloud_name` remains for compatibility. `ecs_job_names` defaults to an empty set. `firewall_endpoint_ids_by_az` defaults to `{}` and must include every selected AZ in firewall mode. The [firewall module](../firewall/README.md) supplies these IDs.

[Outputs](outputs.tf) include `vpc_id`, `main_vpc_cidr`, `internet_gateway_id`, `subnet_cidrs_by_az`, `ecs_job_security_group_ids` by job and `nat_gateway_ids_map` by AZ (empty without NAT).

| Family | Subnet IDs by AZ | Subnet ID list |
| --- | --- | --- |
| `ingress_public` | `ingress_public_subnet_ids_map` | `ingress_public_subnet_ids_list` |
| `egress_public` | `egress_public_subnet_ids_map` | — |
| `compute_private` | `compute_private_subnet_ids_map` | `compute_private_subnet_ids_list` |
| `data_private` | `data_private_subnet_ids_map` | `data_private_subnet_ids_list` |
| `serverless_private` | `serverless_private_subnet_ids_map` | `serverless_private_subnet_ids_list` |
| `firewall_private` | `firewall_private_subnet_ids_map` | — |
| `endpoint_private` | `endpoint_private_subnet_ids_map` | — |

Use the maps when AZ identity matters. Route table IDs are available as `compute_private_route_table_ids_map`, `serverless_private_route_table_ids_map` and `endpoint_private_route_table_ids_map`.

## Verification

Compare the workload's [`network_topology` and `effective_egress_mode`](../../baseline/outputs.tf) with the [live VPC, routes and endpoints](../../docs/validation-checklist.md#vpc-routes-and-endpoints). Verify subnet associations, same-AZ targets and return routes. Require NAT gateways to be `available` before relying on them.
