# Anchorplane mapping to selected SOC 2 criteria

Use this crosswalk to select evidence for a defined system and review period. It relates infrastructure to selected Security criteria in the [AICPA Trust Services Criteria](https://www.aicpa-cima.com/resources/download/2017-trust-services-criteria-with-revised-points-of-focus-2022). The themes below are interpretive. Confirm the applicable criteria, system boundary and examination scope with the responsible organization and assessor.

**No criterion is marked satisfied.** The [control narratives](control-narratives.md) describe the implementation. The control owner must establish which features were enabled, how they operated and who reviewed exceptions. Governance, workforce processes, supplier assurance and application controls require their own evidence.

## CC6 · Logical access and network protection

| Reference and focus | Anchorplane evidence to inspect | Additional evidence from the owner |
| --- | --- | --- |
| CC6.1 · Access boundaries | [Account placement](control-narratives.md#account-boundaries), separate state objects, IAM trust, KMS grants and Secrets Manager access | Approved access model, effective permissions across roots, tenant isolation and application authorization |
| CC6.2 · Access lifecycle | [Identity Center](control-narratives.md#human-access) assignments, identity provider configuration and GitHub OIDC repository identity | Joiner, transfer and departure records, identity verification, credential revocation and periodic review |
| CC6.3 · Duties and privileges | Workload Operator, security administrator and optional workload administrator assignments. [Plan, Apply and publisher roles](control-narratives.md#automated-changes) and break-glass sessions | Authorized duties, actual group membership, independent approvals, emergency access review and removal of excess grants |
| CC6.6 · Exposure | [Private networking and ingress](control-narratives.md#traffic-boundaries), security groups, endpoint access, S3 public access settings, ALB and optional WAF | Approved public paths, reachability observations, WAF action and exceptions for uninspected traffic |
| CC6.7 · Data movement | TLS listener, HTTP target path, endpoint and egress routes, encrypted destinations and key use | Approved transfers and recipients, client and database TLS, protection beyond the load balancer, export controls and third-party disclosures |

Plan has state and selected secret reads plus lockfile writes. Apply has `AdministratorAccess`. Review GitHub Environment protections independently of role names. For data movement, also review the [external IP enrichment path](control-narratives.md#incident-actions), which bypasses workload VPC egress.

## CC7 · Detection, response and recovery

| Reference and focus | Anchorplane evidence to inspect | Additional evidence from the owner |
| --- | --- | --- |
| CC7.1 · Configuration and vulnerability exposure | [AWS Config](../../modules/security/config_baseline/README.md) recording, selected rules, Inspector coverage, ECR scanning and patch execution | Asset population, coverage gaps, remediation deadlines, exceptions and closure records |
| CC7.2 · Monitoring | [CloudTrail and log delivery](control-narratives.md#logging-and-detection), GuardDuty coverage, Security Hub associations, tamper events, alarms and notification paths | Expected event sources, missing data, alert receipt, queue handling and escalation during the period |
| CC7.3 · Event assessment | Time-correlated findings, enrichment results and affected resource records | Triage decisions, impact assessment, incident classification and reviewer disposition |
| CC7.4 · Incident response | [Isolation and rollback](control-narratives.md#incident-actions) records, snapshot outcomes, restored groups and notifications | Authorized responders, authenticated ticket approvals, containment effectiveness, partial failures and communications |
| CC7.5 · Recovery | [Restore execution and cleanup](../validation-checklist.md#restore-execution-and-cleanup-record), workload restart, failover and recovery records | Application integrity checks, measured downtime and data loss, incident closure and follow-up actions |

For ECS, compare the [shared-cluster inventory](../validation-checklist.md#shared-cluster-inventory) with approved service ARNs. Foundation validation checks application service membership. Obtain health, runtime coverage and transaction evidence from the application owner. Scheduled jobs need execution results even when Scheduler delivered the request successfully.

## CC8 · Change management

For **CC8.1**, follow a sampled change from authorization through verification. Identify the state owner and retain the actual revision at each step.

| Change | Evidence chain |
| --- | --- |
| Infrastructure or policy | Change record, reviewed diff, effective inputs, target account, saved plan and approval, exact Apply result, live checks and subsequent plan. Include changes to KMS access, Config remediation and logging protections. |
| Foundation-managed service | [Publisher identity and ECR digest](../../scripts/deployment/README.md#publish-a-foundation-service-through-actions), release PR, approved merge, separate foundation Apply, intended ECS revision and observed health. |
| Application-owned service or job | Selected foundation references, application digest and plan, application approval, deployed task revision, service health or job outcome, and recovery decision. |
| Retirement | [Asset disposition and removal evidence](validation-evidence-guide.md#production-retirement-evidence), separate approvals, actual deletions, retained access and any outstanding reconciliation. |

An informational Plan, approved PR or published image establishes only its own step. Review failed and emergency changes as well as successful releases.

## Availability considerations

If Availability is in scope, agree on the service commitments and relevant criteria separately. Review actual capacity and placement, dependencies, patch interruptions, backup selection, completed restores and application recovery against those commitments. Multi-AZ RDS provides regional resilience. The foundation supplies no cross-Region failover or automatic replacement group for standalone EC2.

Use the [evidence guide](validation-evidence-guide.md) to distinguish a point-in-time observation from operation over a period. Record each conclusion, exception and accountable reviewer in the [report template](validation-report-template.md).
