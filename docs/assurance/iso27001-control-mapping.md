# Anchorplane mapping to ISO/IEC 27001:2022

This crosswalk relates Anchorplane to selected Annex A themes. Use the [ISO/IEC 27001:2022 overview](https://www.iso.org/standard/27001) for context and the applicable standard, risk assessment and Statement of Applicability for control selection. The short labels below describe the review topic. They do not reproduce the requirements or establish conformity.

For each applicable row, name the owner, identify the system and period, and compare the [implemented control](control-narratives.md) with actual operation. The last column identifies evidence the organization still needs. Document exclusions and exceptions in the [validation report](validation-report-template.md). People controls (A.6) and physical controls (A.7) require separate organizational and supplier evidence.

## A.5 · Organizational controls

### Access and cloud governance

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.5.15 · Access policy | [Account and role boundaries](control-narratives.md#governance-and-access), state permissions, security groups | Approved access rules, exceptions and application authorization |
| A.5.16 · Identity lifecycle | Identity Center groups, permission sets, GitHub repository identity and role trust | Creation, verification, transfer and removal of users and service identities |
| A.5.17 · Authentication information | OIDC trust, Secrets Manager references and KMS permissions | Credential issuance, MFA, rotation, emergency recovery and revocation |
| A.5.18 · Access rights | Account assignments, task policies, administrator and break-glass grants | Approval records, effective rights, periodic reviews and timely removal |
| A.5.23 · Cloud services | [Account ownership and adoption decisions](../adoption-guide.md), deployment boundaries and retirement procedures | Supplier responsibilities, licensing, service risks, costs, incident obligations and exit terms |

### Incident handling and recovery

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.5.24 · Incident preparation | [Notification routes](../../modules/monitoring/README.md#notification-paths), Operator assignments and response functions | Named responders, escalation paths, fallback channels and exercises |
| A.5.25 · Event assessment | Security Hub findings, GuardDuty events, enrichment and correlated logs | Classification, severity decisions, affected data and escalation records |
| A.5.26 · Incident response | [Quarantine and rollback](control-narratives.md#incident-actions), completed snapshots, original and restored groups | Verified approvals, observed containment, partial failures and communications |
| A.5.27 · Lessons learned | Event timelines, response logs and subsequent configuration changes | Incident review, corrective action owners and evidence of closure |
| A.5.28 · Evidence collection | [Exported reports](validation-evidence-guide.md#review-the-generated-package), CloudTrail records and snapshot identifiers | Collection authority, provenance, integrity checks, custody and restricted access |
| A.5.30 · Continuity readiness | RDS placement, ECS capacity, backup and restore job records | Recovery objectives, failover exercises, application integrity and dependency recovery |

### Records and operating procedures

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.5.33 · Records | [Log storage](../../modules/storage/README.md#retention-and-deletion), versioning, lifecycle and key access | Required retention, holds, independent preservation, retrieval and authorized disposal |
| A.5.34 · Personal information | Private paths, encryption, log destinations, WAF sampling and external IP lookups | Data inventory, permitted processing and recipients, minimization, redaction and deletion |
| A.5.36 · Policy review | Config evaluations, effective organization policies and validation findings | Review against applicable policy, exceptions, remediation and approval |
| A.5.37 · Operating procedures | [Quickstart](../quickstart.md), [validation checklist](../validation-checklist.md) and [retirement runbook](../production-retirement.md) | Procedure ownership, training, approval history and execution records |

## A.8 · Technological controls

### Access and system management

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.8.2 · Privileged access | Apply's `AdministratorAccess`, optional workload administrators, emergency role trust and use | Justification, separation of duties, session review and removal |
| A.8.3 · Information access | State bucket policies, secret grants, database paths and task roles | Effective data access, application roles, tenant isolation and database grants |
| A.8.5 · Authentication | Federation subjects, role trust and break-glass conditions | Identity provider controls, MFA enforcement, session lifecycle and application sign-in |
| A.8.8 · Vulnerabilities | Inspector and image scanning coverage, maintenance windows and host patch results | Asset coverage, application dependencies, remediation deadlines and verified fixes |
| A.8.9 · Configuration | Versioned Terraform inputs, provider locks, plans, Config rules and S3 remediation | Authorized defaults, actual drift, remediation scope and change history |
| A.8.12 · Data leakage | [Outbound routing](control-narratives.md#traffic-boundaries), endpoint access and destination permissions | Data classification, content inspection and external disclosures. Domain filtering alone cannot detect sensitive content. |

### Resilience and monitoring

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.8.13 · Backup | [Vault, selection and recovery points](../../modules/backup/README.md), RDS backups, restored resource and cleanup | Required copies, key recovery, measured data loss and application restore results |
| A.8.15 · Logging | CloudTrail, flow logs, ECS logs, applicable ALB access logs and delivery records | Source completeness, access history, integrity, retention and retrieval |
| A.8.16 · Monitoring | Security Hub policies, GuardDuty enrollment and runtime coverage, alarms, queue and delivery status | Alert handling, missing data, continuous coverage and application-owned workload evidence |

### Networks and encryption

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.8.20 · Network boundaries | Private compute placement, security groups, firewall and NAT routes | Approved traffic paths and actual reachability |
| A.8.21 · Network services | [VPC endpoints](../../modules/vpc_endpoints/README.md), DNS, S3 routes, load balancer listeners and certificates | Service requirements, IAM access, availability and end-to-end transport |
| A.8.22 · Segregation | Separate accounts, VPCs, subnet groups and job or service rules | Cross-account permissions, shared endpoint access and tenant boundaries |
| A.8.23 · Web filtering | [Firewall](../../modules/firewall/README.md) HTTP host and TLS server-name rules on inspected routes | Approved domains, observed outcomes and bypass paths. NAT alone supplies no filtering. |
| A.8.24 · Cryptography | [State and lock encryption](../terraform-state-encryption.md#verify-an-existing-backend), workload keys, database encryption and TLS termination | Key administration and retention, plaintext segments, client TLS and recovery access |

### Engineering and change

| Reference and focus | Infrastructure evidence | Organization review |
| --- | --- | --- |
| A.8.27 · Architecture | [Design principles](../design-principles.md#27-application-agnostic-saas-hosting), resource ownership and one-way dependencies | Threat model, design review and accepted deviations |
| A.8.28 · Secure coding | Infrastructure review, task permissions and digest-pinned images | Application code review, dependency handling, build provenance and vulnerability response |
| A.8.31 · Environment separation | Workload accounts, backend keys, deployment roles and GitHub Environments | Actual cross-environment access, data use and reviewer restrictions |
| A.8.32 · Change control | [Saved plans](../../scripts/deployment/README.md#saved-terraform-plans), release PRs, independent application changes and retirement approvals | Trace authorization to the deployed revision, outcome, exceptions and recovery decisions |

Follow the [evidence guide](validation-evidence-guide.md) for collection and review. A passing exporter covers the observations made during that run. Use dated operating records to assess the review period.
