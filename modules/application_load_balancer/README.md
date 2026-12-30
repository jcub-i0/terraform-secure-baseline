# Application Load Balancer Module

Creates one internet-facing Application Load Balancer (ALB), a security group and an HTTPS listener. Each `services` entry adds an IP target group and a forwarding rule.

[Baseline](../../baseline/locals.tf) includes only foundation services with both an `image_digest` and `ingress`. If none qualify, the workload output `application_load_balancer` is `null` and no ALB, access-log bucket or Web ACL is created. **A direct module call still creates the ALB with `services = {}`.**

## Route traffic

Configure `ingress` on the [foundation service](../../docs/ecs-runtime-design.md#canonical-service-interface). Baseline combines it with the primary container port to produce a module input like this one.

```hcl
services = {
  api = {
    container_port    = 8080
    priority          = 100
    host_headers      = ["api.example.com"]
    path_patterns     = ["/v1/*"]
    health_check_path = "/health"
  }
}
```

- Use a unique `priority` from 1 to 50000 and a `container_port` from 1 to 65535. Supply at least one host or path condition. Both sets default to empty. When both are present, the request must match both conditions.
- The [HTTPS listener](main.tf) accepts TCP 443, drops invalid header fields at the ALB and returns a fixed JSON 404 for unmatched requests. There is no port 80 listener.
- TLS terminates at the ALB. The target group forwards HTTP to private task IPs on the primary container port. HTTP health checks use `health_check_path` (default `/health`) and accept 200–399. Check [container health](../ecs_service/README.md#deployment-and-health) separately.

## Required inputs and network access

| [Input](variables.tf) | Purpose |
| --- | --- |
| `name_prefix`, `environment`, `vpc_id` | Naming, tagging and VPC placement. Both `<name_prefix>-alb` and `<name_prefix>-<service>` must fit in 32 characters. |
| `ingress_public_subnet_ids` | Supply at least two ingress-public subnet IDs. Baseline uses the full ingress subnet set, separate from NAT egress subnets. |
| `certificate_arn`, `ingress_cidrs` | Existing ACM certificate and allowed IPv4 client CIDRs. Baseline requires a certificate in `primary_region` and a nonempty CIDR set when ingress is active. |
| `enable_deletion_protection` | Baseline enables protection in normal `production` and disables it during retirement and in other profiles. |
| `account_id`, `random_id`, `bucket_admin_principals` | Owning account, workload bucket suffix and approved bucket administrator ARNs. Required even with logging disabled. |

The optional `ssl_policy` defaults to `ELBSecurityPolicy-TLS13-1-2-Res-PQ-2025-09`. Certificate issuance and DNS are external.

**The CIDR allowlist applies to every route.** Host and path rules cannot isolate clients by service. This module creates one HTTPS ingress rule per CIDR. [Foundation security policy](../networking/security_policy/main.tf) permits ALB egress and task ingress on each service port. Direct callers must arrange both rules.

## Access logs and retirement

[Access logging](access_logs.tf) uses a dedicated versioned S3 bucket with SSE-S3, bucket-owner-enforced ownership, all public access blocked and HTTPS required. Baseline permits `alb_access_logs_enabled` and `alb_access_logs_retention_days` overrides.

| Setting | Module default | Production | Development | Minimal |
| --- | --- | --- | --- | --- |
| `access_logs_enabled` | `false` | `true` | `false` | `false` |
| `access_logs_retention_days` | 14 | 90 | 30 | 14 |
| `access_logs_force_destroy` | `true` | `false` until retirement | `true` | `true` |

The delivery grant covers load balancers in the configured account and Region writing under `alb/AWSLogs/<account_id>/`. The bucket policy denies direct object and version deletion and restricts configuration changes to approved administrators. Lifecycle expires current logs under `alb/` after the configured positive number of days and noncurrent versions after one day.

[Production retirement](../../docs/production-retirement.md#decide-what-to-retain) disables ALB deletion protection and enables bucket `force_destroy` during Stage 1. Preserve required log versions before approving final Destroy. The ECR and Backup cleanup step leaves this bucket alone.

## Optional AWS WAF

`waf_enabled` defaults to `false`. Enabling it associates one [regional Web ACL](waf.tf) with the ALB. The default action allows requests. `AWSManagedRulesCommonRuleSet` runs at priority 10 and `AWSManagedRulesKnownBadInputsRuleSet` at 20.

| Input | Behavior |
| --- | --- |
| `waf_mode` | `count` (default) overrides each managed group's result and counts rate matches. `enforce` uses the managed rules' actions and blocks rate matches. |
| `waf_rate_limit_requests` | `null` omits the rule. An integer from 10 to 2,000,000,000 enables an approximate per-IP limit over 300 seconds at priority 30. |
| `waf_sampled_requests_enabled` | `false` by default. Samples can expose sensitive paths, query strings and headers. Metrics stay enabled. |

Count mode leaves individual rule actions in place. A terminating match can stop evaluation within a group. Review observed traffic before enforcement. The module does not configure full WAF request logging.

## Outputs and verification

[Outputs](outputs.tf) include `load_balancer_arn`, `load_balancer_arn_suffix`, `dns_name`, `security_group_id`, `https_listener`, `target_groups`, `access_logs` and `waf`. Use each target group's ARN for service attachment. Baseline combines its `arn_suffix` with the ALB suffix for request-count scaling and uses both as alarm dimensions.

[Runtime validation](../../docs/validation-checklist.md#foundation-service-acceptance) checks placement, deletion protection, listener and target configuration, network paths, logging protections and enabled WAF rules. Verify live target health, delivered logs and actual WAF behavior separately.
