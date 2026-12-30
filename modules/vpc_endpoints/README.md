# VPC Endpoints Module

Creates 16 interface endpoints, their shared security group and an S3 gateway endpoint in every deployment profile. The inventory is independent of the [egress mode](../networking/README.md#routing-by-egress-mode) and deployed application count. Interface endpoint charges still apply in `minimal`.

## Private service paths

Each [interface endpoint](main.tf) spans the supplied `endpoint_private` subnets, uses private DNS and shares one security group. The [VPC](../networking/README.md) enables DNS support and hostnames.

| Purpose | Required service keys |
| --- | --- |
| Identity, keys and secrets | `sts`, `kms`, `secretsmanager` |
| Compute and management | `ec2`, `ssm`, `ssmmessages`, `lambda` |
| Container images | `ecr.api`, `ecr.dkr` |
| Logs, messaging and events | `logs`, `sns`, `sqs`, `events` |
| Security and configuration | `config`, `securityhub`, `guardduty-data` |

Private image pulls require **both ECR endpoints and S3**. ECR serves the API and registry. Image layers use the S3 gateway endpoint. [Baseline](../../baseline/main.tf) associates that gateway with exactly the compute-private, serverless-private and endpoint-private route tables. A client also needs security group egress to S3.

Terraform always provisions `guardduty-data` so [Runtime Monitoring](../../docs/ecs-runtime-design.md#terraform-owned-guardduty-networking) can reuse the managed endpoint. Disabling Fargate monitoring leaves the endpoint in place.

## Optional Bedrock Runtime access

`additional_interface_endpoint_services` defaults to `[]`. Its only supported addition brings the total to 17 interface endpoints.

```hcl
additional_interface_endpoint_services = ["bedrock-runtime"]
```

For GitHub Actions, set `ADDITIONAL_INTERFACE_ENDPOINT_SERVICES` to the same JSON array in the workload's `<env>-plan` Environment. The planning jobs in [Plan](../../.github/workflows/terraform-plan.yml), [Apply](../../.github/workflows/terraform-apply.yml) and [Destroy](../../.github/workflows/terraform-destroy.yml) default to `[]`. Returning to `[]` plans removal of `aws_vpc_endpoint.interface["bedrock-runtime"]`.

Check regional availability, per-AZ costs and every consumer of the shared group before opting in. **All clients admitted to that group gain a network path**, including quarantined EC2 instances. The module sets no custom endpoint policies. IAM and applicable resource policies still govern API calls and model access.

## Who owns connectivity

This module creates the shared group. Other Terraform states can own individual rules on it.

- [Foundation security policy](../networking/security_policy/README.md) pairs client egress with endpoint ingress on TCP 443 for compute, quarantine, isolation and rollback Lambdas, foundation services, standalone job networks and the optional restore worker. It adds S3 prefix-list egress for ECS services and jobs.
- The [synthetic HTTP service](../../applications/synthetic/dev/service_network/README.md) manages endpoint ingress, task egress and S3 egress in application state. Its deployer needs permission to manage that ingress rule on the shared group.

## Module interface

All [inputs](variables.tf) except `additional_interface_endpoint_services` are required.

| Inputs | Use |
| --- | --- |
| `name_prefix`, `environment`, `vpc_id`, `primary_region` | Names, tags, VPC and regional service names. |
| `endpoint_private_subnet_ids_map` | Interface endpoint placement by AZ. |
| `s3_gateway_endpoint_rt_ids_list` | Complete list of route tables associated with S3. |
| `subnet_cidrs`, `endpoint_private_route_table_ids_map` | Topology context. Include the `endpoint_private` CIDRs. The separate S3 list controls associations. |
| `account_id`, `compute_private_subnet_ids_map`, `serverless_private_subnet_ids_map` | Required for compatibility. These inputs do not select endpoint placement. |

[Outputs](outputs.tf) provide `interface_endpoint_ids` by service for [EC2 launch ordering](../compute/README.md#launch-order) and validation, `interface_endpoints_sg_id` for client rules and `s3_prefix_list_id` for S3 egress.

## Verification

[Endpoint validation](../../scripts/validation/validate-vpc-endpoints.sh) compares live IDs, availability, private DNS, subnet and group membership, and S3 associations with applied state. Compare the approved optional service list separately to catch an unapplied change.

From the [intended workload network](../../docs/validation-checklist.md#ec2-patching-and-private-access), match DNS results to endpoint interface addresses, verify TLS with the service hostname and check the authorized API operation separately. Endpoint-only mode provides no internet route for public package repositories or third-party APIs.
