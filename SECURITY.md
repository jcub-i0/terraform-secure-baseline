# Security Policy

## Reporting a Vulnerability

**Report suspected vulnerabilities privately.** Keep vulnerability details, exploit payloads, credentials, customer data, Terraform state and sensitive evidence out of public issues and pull requests.

1. In the repository's **Security** area, use [Report a vulnerability](https://docs.github.com/en/code-security/how-tos/report-and-fix-vulnerabilities/report-privately) if available.
2. If the form is unavailable, confirm an established private channel with the maintainer before sharing details. This policy publishes no alternative email address or encryption key.

For an active incident, follow the affected organization's incident-response process immediately. Report any underlying Anchorplane vulnerability separately.

### What to include

- **Affected version and scope.** Give the exact commit, files or modules, relevant non-secret settings, account context and Region.
- **Observed impact.** Compare expected and actual behavior. Identify the affected security boundary and whether you observed the issue in a deployment or inferred it from source.
- **Reproduction.** Describe prerequisites and the smallest authorized reproduction. Include sanitized logs, relevant workflow or validator results and any known mitigation.

Indicate whether the issue concerns code, configuration, documentation or operating procedures. Report new evidence that changes the impact of a known limitation. Never send working secrets or customer data.

## Responsible Disclosure

Coordinate disclosure with the maintainer and allow reasonable time for investigation and mitigation. Retain enough non-sensitive evidence to identify the affected deployment.

Test only systems you have permission to assess. Prefer source review and isolated environments. Disabling logging, changing production access, invoking containment or rollback, and deleting resources require explicit authorization from the resource owner. This policy grants no testing or software-use rights. See the [license](LICENSE).

<a id="supported-versions"></a>

## Maintenance Scope

Maintenance follows `main`. Older branches have no separate maintenance line. Use a commit SHA to identify a deployment. Check whether a specific fix is present before relying on it.

This policy sets no response or remediation deadline, service-level agreement or bounty. Separate written agreements govern any licensing or support commitments.

## Scope

Reports can cover Terraform modules and roots, IAM and resource policies, networking, monitoring, response functions, state handling, deployment workflows and artifacts, validation tooling and operating guidance.

Adopters own their application security and incident procedures. Review the [architecture](docs/architecture-overview.md), [adoption decisions](docs/adoption-guide.md) and [control boundaries](docs/assurance/control-narratives.md) for your deployment. Implement application authorization, tenant isolation, data access and transport protection for each workload.

## Security Best Practices

- Keep credentials, keys, state, saved plans and sensitive evidence out of Git. Review tracked workload inputs for accidental disclosure.
- Before Apply, verify the account, Region, OIDC subjects, GitHub Environment protections, effective privileges and [exact saved plan](scripts/deployment/README.md#saved-terraform-plans). Separate Plan and Apply roles can still have broad access.
- Assign owners for findings, logs, notification delivery, remediation, isolation and rollback. Use the [validation checklist](docs/validation-checklist.md) and [evidence guide](docs/assurance/validation-evidence-guide.md) to verify actual delivery and recovery alongside configuration.
- Agree on backup acceptance, key and log retention, and retirement approvals. Follow the [production retirement procedure](docs/production-retirement.md) for every foundation using the `production` profile.
