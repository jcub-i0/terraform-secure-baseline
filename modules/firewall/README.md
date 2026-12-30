# AWS Network Firewall Module

[Baseline](../../baseline/main.tf) creates a firewall in the workload VPC only when `effective_egress_mode = "network_firewall"`. This is the `production` default. `nat_only` and `vpc_endpoints_only` create no firewall and report an empty domain set.

## Inspected traffic

[Networking](../networking/README.md#routing-by-egress-mode) sends compute-private internet traffic through the same-AZ firewall endpoint, then through the NAT gateway to the internet gateway. The egress-public route table sends return traffic for that compute subnet back through the same endpoint.

ALB-to-task traffic stays local to the VPC. Interface endpoints and the S3 gateway use separate paths. Adding a domain cannot open a route or grant [security group egress](../networking/security_policy/README.md). Standalone jobs receive no general internet egress in any mode.

## Configure allowed domains

At the workload root, supply only approved application destinations. Use an exact hostname for a single host or a leading dot for the domain and its subdomains.

```hcl
allowed_egress_domains = ["api.example.com", ".packages.example.org"]
```

[Baseline](../../baseline/locals.tf) merges these entries with the platform's Ubuntu domains. Direct module callers must supply the complete target set. The module defaults to `[]` and adds no domains itself. Omit URLs, paths, ports, wildcards, whitespace, IP addresses and CIDRs.

The [policy](main.tf) matches TLS server names (`TLS_SNI`) and HTTP host headers (`HTTP_HOST`). It does not decrypt TLS or filter URL paths. An allowed host still needs a permitted port. Foundation compute and services use TCP 443 for general internet egress.

| Policy setting | Value |
| --- | --- |
| Stateless packets and fragments | `aws:forward_to_sfe` |
| Stateful engine and domain group | `STRICT_ORDER`, one `ALLOWLIST` group at priority 1 with capacity 1000 |
| Stateful defaults | `aws:drop_established` and `aws:alert_established` |

## Inputs and logging

Supply `name_prefix`, `environment`, `vpc_id` and `firewall_private_subnet_ids_map` with one dedicated subnet per AZ. The [remaining inputs](variables.tf) control delivery and deletion protection.

| Log type | Destination and inputs |
| --- | --- |
| `FLOW` | S3 bucket `centralized_logs_bucket_name` under `<cloud_name>/firewall/flow`. Supply `cloud_name` to match the [bucket policy](../storage/main.tf). `centralized_logs_bucket_arn` is required for compatibility. |
| `ALERT` | CloudWatch log group `network_firewall_log_group_name` (default `/aws/firewall/egress`) with `logs_cmk_arn` and `cloudwatch_retention_days` (string). |

Delivery is asynchronous. Flow records describe connections. Alert records depend on the configured rules and actions. Verify actual delivery to both destinations before drawing conclusions from missing events.

## Deletion protection

`delete_protection` is required. Baseline enables it for normal `production` and disables it in other profiles. Keep the production profile during [retirement](../../docs/production-retirement.md#actual-workflow-and-approval-order). The reviewed Stage 1 Apply disables deletion protection before Destroy.

Policy-change and subnet-change protection are always disabled. Terraform uses `create_before_destroy` for the firewall. Review any proposed replacement and its effect on routing.

## Outputs and verification

[Outputs](outputs.tf) include `firewall_name`, `firewall_arn`, `firewall_status`, `sync_states`, `firewall_endpoint_ids_by_az` for routing and `effective_allowed_egress_domains` from the deployed rule group.

[Network validation](../../scripts/validation/validate-networking.sh) checks placement, endpoint readiness, deletion protection, domain targets and routing. For [approved live checks](../../docs/validation-checklist.md#ec2-patching-and-private-access), correlate allowed and blocked requests with the firewall logs. A timeout alone cannot establish that the firewall blocked a request.
